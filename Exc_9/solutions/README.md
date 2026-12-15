# Exercise 9 — solution

## 1. Design

**Idea:** move the counting work from query time to write time with a **rollup table** (`logs_rollup`).
Pinot reads the same topic `logs` into two tables:

- `logs` — the raw records, unchanged (needed for the two new questions);
- `logs_rollup` — one row per `(interval_start, status, crash_user)` with a precomputed `records = COUNT(*)`.
  `interval_start = round(timestamp, 10000)` and `crash_user = user_id` for a severe crash
  (`content` matches `crash` and `severity` is `High`/`Critical`), otherwise `''`.

Both panels only read `logs_rollup` and add up the stored counts with `SUM(records)`:

- **Crash report:** `WHERE crash_user != '' GROUP BY interval_start, crash_user HAVING SUM(records) > 2`.
  Work happens **at write time** (ingestion transform + rollup aggregation). The query reads ~14–27k
  rollup rows instead of 2M+ raw records.
- **Error rate:** `GROUP BY interval_start, status`. Same: **write time**, in `logs_rollup`;
  the query reads ~14k rollup rows instead of every raw record.

Why: there are very few groups per 10-second interval (3 statuses, a handful of crash users), so many
raw records become few rollup rows. The expensive counting is done once, when the record arrives;
every dashboard refresh is then a tiny `SUM` over the rollup table.

**Alternative I rejected:** the star-tree design on the raw `logs` table (transforms + `STAR_TREE`).
I did not need to test it because the rollup table already met every requirement with ~14k rows per
query and 4–13 ms p95. My argument: a star-tree is built only when a segment is sealed, so the consuming
segments (all live records) are still read record by record, and it helps only queries that filter and
group on its exact dimensions. The rollup table is simpler and its whole table is already tiny.
I also rejected indexes on the raw records (design A): an index finds rows but does not count them, so
the error rate would still read/count every record.

**Cost:** `logs` stores all raw records (2,360,000 rows, 445 MB of sealed segments in the final run);
`logs_rollup` stores 17,681 rows (tiny, still in consuming segments, no sealed segments yet).
Pinot reads the Kafka topic **twice** (one consumer per table), which doubles ingestion work.
If the operations team wanted a new panel (e.g. crashes of *any* severity): answer it from the raw
`logs` table (as the two new questions show, ~0.6–0.8 s), or add a new rollup table/column and re-read
the topic. Changing `crash_user` in place would not fix old rows, because ingestion transforms are fixed
and records already read keep the old value.

## 2. Inside Pinot

- **How much less work:** the example crash report touched **2,183,680** records per query
  (2,173,008 scanned to find rows + 10,672 read) and took **1,040 ms alone**; my crash report touches
  **27,450** records (13,869 + 13,581) and takes **8 ms alone** (p95 **13 ms** under the 50 screens).
  That is ~**80× fewer records** and ~**130× faster** (measured in separate `check_all` runs: example on
  2.12M preloaded records, solution on 2.24M). Error rate: example **2,120,000** touched / 61 ms alone,
  mine **13,869** touched / 4 ms alone (~150× fewer).
- **Which operator:** the plan no longer has the expensive `FILTER_FULL_SCAN(regexp_like(content))` /
  `FILTER_FULL_SCAN(severity IN ...)` over raw records. It scans the small `logs_rollup` table
  (`FILTER_FULL_SCAN(crash_user != '')`, `FILTER_MATCH_ENTIRE_SEGMENT` for error rate) and the
  **`GROUP_BY(... aggregations:sum(records))`** operator just adds the precomputed counts. The work was
  moved to write time by the rollup ingestion (`COUNT(*)`), not to a query-time index.
- **Where Pinot remembers how far it read the topic:** in the **segments themselves** — each segment's
  metadata stores its Kafka offsets (`segment.realtime.startOffset` / `segment.realtime.endOffset`), e.g.
  `logs__0__0__...` holds `0 – 100000`. This is architecture **B** of Exercise 7: the storage (the lake /
  segments) is the truth, no separate state file or consumer group. After a restart Pinot continues after
  the last sealed segment and re-reads the consuming part.
- **Late records without a watermark:** Pinot has no watermark; every query simply reads all segments,
  sealed and consuming. A late record is one more row and is counted in its event-time interval at the
  next query. Compared with Exercise 8 this costs: the dashboard may show a result that later changes
  (an interval's count can grow when a late record arrives), and every refresh recomputes the answer.
  What it saves: no waiting for an interval to be "complete", no state/checkpoint to finalize, and
  correctness is immediate (100 % of rows right in the check, late records included).

### Screenshots

- `ui-stats.png`: Query Console, my crash report on `logs_rollup` (`timeUsedMs 7`,
  `numDocsScanned 17309`, `numEntriesScannedInFilter 17681`, `numEntriesScannedPostFilter 51927`).
- `ui-plan.png`: `EXPLAIN PLAN FOR` the crash report — `FILTER_FULL_SCAN` + `GROUP_BY(sum(records))`
  over the small rollup table.
- `ui-segment.png`: sealed segment `logs__0__0__20261215T1515Z` — metadata shows
  `segment.realtime.startOffset = 0`, `segment.realtime.endOffset = 100000`.

## 3. Output of `check_all`

```
tables logs, logs_rollup created; Pinot reads the topic `logs` (2,240,000 records) into them
  ... all of the topic read after 39 s
   43 s  writing 2,000 live records/s into `logs` for 60 s; from 5 s on, 50 screens refresh the dashboard every 5 s (10 refreshes/s, both panels)
   93 s  450 dashboard refreshes done; waiting for the last answers
  103 s  120,000 live records written (6,019 late); waiting until Pinot has read them

THE CHECK: Pinot read the topic (2,240,000 records before the check) into logs, logs_rollup in 39 s;
           then 120,000 live records in 60 s, 6,019 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           143 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 8 ms · p95 13 ms              MET
    time per answer alone (one query, nothing else running) 8 ms
  error rate: time per answer, 50 screens refreshing        p50 3 ms · p95 6 ms               MET
    time per answer alone (one query, nothing else running) 4 ms

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   27,450                            MET
    values scanned to find the rows (filter)                13,869
    records read (the rows found)                           13,581
    values read to count them (aggregate)                   40,743
  error rate: records touched per query                     13,869                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           13,869
    values read to count them (aggregate)                   41,607

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.1 s · p95 0.1 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  143 of 143 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       7 ms                              MET
  which IP addresses caused the most vulnerability alerts?  590 ms                            MET

COST: what the tables store
  logs: rows                                                2,360,000
  logs: size of its sealed segments                         445 MB
  logs_rollup: rows                                         17,681
  logs_rollup: size of its sealed segments                  none sealed yet

RESULT: fast · scales · fresh · correct · new questions answered
```
