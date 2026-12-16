#!/usr/bin/env bash
set -e

docker volume create pgdata18 || true

docker run -d \
  --name postgres-order \
  -e POSTGRES_DB=order \
  -e POSTGRES_USER=docker \
  -e POSTGRES_PASSWORD=docker \
  -e PGPORT=5432 \
  -p 5432:5432 \
  -v pgdata18:/var/lib/postgresql/18/docker \
  postgres:18 || docker start postgres-order

docker build -t my_orderservice .

docker run --rm \
  --name orderservice \
  --network host \
  --env-file debug.env \
  my_orderservice

