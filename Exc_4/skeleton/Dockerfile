  # todo
FROM golang:1.27 AS builder

WORKDIR /app
COPY . /app

RUN chmod +x /app/scripts/build-application.sh && /app/scripts/build-application.sh

FROM alpine:latest

WORKDIR /app
COPY --from=builder /app/ordersystem /app/ordersystem

CMD ["/app/ordersystem"]

