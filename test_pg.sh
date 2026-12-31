#!/bin/sh
# Runs the PostgreSQL tests against a temporary PostgreSQL container, which it removes at the end.
# With TRANSFUSION_PG_URL set (no database name), it uses that server instead. The tests create
# and drop databases called transfusion_test_* and transfusion_review_*.
if [ -z "$TRANSFUSION_PG_URL" ]; then
  id=$(docker run -d --rm -e POSTGRES_PASSWORD=postgres -p 127.0.0.1::5432 postgres:16.3) || exit 1
  trap 'docker kill "$id" > /dev/null' EXIT
  export TRANSFUSION_PG_URL="postgres://postgres:postgres@$(docker port "$id" 5432 | head -n 1)"
  ready=0
  for _ in $(seq 60); do docker exec "$id" pg_isready -q -h 127.0.0.1 -U postgres && ready=1 && break; sleep 1; done
  [ $ready = 1 ] || { echo "PostgreSQL did not start"; exit 1; }
fi
blood test --tag postgres
