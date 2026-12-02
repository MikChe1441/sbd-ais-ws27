## 1. Decision: architecture B (alert early, correct later)

I use one stream with a 30 s watermark and output mode update.

- Watermark 30 s: the latest records are 30 s late, so Spark keeps the
  counters of an interval for 30 s after it ends. Late crashes can still be
  counted.
- Mode update: Spark does not wait for the interval to close. As soon as a
  user has more than 2 severe crashes in a 10 s interval, it writes an alert. If a
  late crash arrives and the count changes, it writes a new message with the same
  key and the new count.

Why B and not A or C:
- A (watermark 30 s, append) is correct, but an alert is only written when the
  interval closes, about 30 s after its end. That is too slow for the on-call
  engineer (20 s).
- C (stream + batch from the lake) would work too, but needs a second code path
  and the alerts and the report could disagree.


## 2. The query in Spark

Micro-batches. Spark reads the topic logs continuously in small batches of
about 0.6 s (ui-delay.png). It keeps up with the input (about 2,000 records/s in
and out), so the alert delay does not come from slow processing. It comes from the
design: with update, an alert is written when the third crash is seen, often
before the interval has ended (p50 = -1.1 s). The alert is only late when the third
crash itself arrives late (p95 = 17.6 s).

State and watermark. The query counts crashes per (10 s interval, user). These
counters are the state. They are kept until the watermark passes the end of the
interval, about 30 s later (watermark gap about 30 s in `ui-delay.png`). Then Spark
removes them. In `ui-state.png` the number of state rows grows to about 2,500 and
drops about every 10 s (removed state rows). So the query keeps the last ~30 s of
intervals and forgets older ones. A record that is more than 30 s late would be
lost.

Checkpoint and restart The checkpoint stores how far the query has read in
Kafka and the state (the counters). After the simulated crash, the query restarted
with the same query ID and continued from the checkpoint instead of starting from
zero (`ui-runs.png`). The crash happens after the alerts are written to Kafka but
before the checkpoint is updated, so that micro-batch is processed again and its
alerts are written a second time. 

## 3. The pager

In my run crash_alerts contained 855 messages, but there were only 659 problems.
The pager ignored 196 messages:
- 5 repeats: alerts written again after the restart 
- 191 updates: a new count for a problem that was already paged 

architecture produces them because of updates 


## 4. Output of check_all

  1 s  query started; writing 2,000 live records/s into `logs`
         watch it in the Spark UI (http://localhost:4040 -> Structured Streaming) and the topic crash_alerts in Kafka UI
   46 s  the query stopped right after writing alerts (simulated crash)
   48 s  query restarted from its checkpoint
  131 s  260,000 records written (13,014 late); waiting until the query has processed them

THE CHECK: 260,000 log records in 130 s, 13,014 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 659 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 -1.1 s · p95 17.6 s       MET
    (negative: paged before the interval was over)
  problems paged                                        659 of 659 (100.0 %)
  messages in crash_alerts → pages                      855 → 659
    ignored: repeats (written again after the restart)  5
    ignored: updates (a new count, same problem)        191

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             659 of 659 (100.0 %)          MET
    missing: a problem not in the report                0
    wrong count                                         0
    extra: in the report, but not a problem             0
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 17.6 s, needs ≤ 20 s) · operations team served (100.0 % correct, needs ≥ 99 %)