#!/bin/sh
# Kills real processes and checks that nothing is lost and nothing is done twice. Run it from the workspace root.
# SQLite always. PostgreSQL too when TRANSFUSION_PG_URL names a server, like in test_pg.sh. It creates and drops
# the databases transfusion_crash_*.
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
blood build crash_tests.main -o "$dir/app" > "$dir/build" 2>&1 || { cat "$dir/build"; exit 1; }
bad=0
app() { env "$@" "$dir/app" 2>> "$dir/log"; }
# expect <what> <wanted> <got>
expect() { if [ "$2" = "$3" ]; then echo "ok   $kind: $1"; else echo "FAIL $kind: $1"; echo "  wanted: $2"; echo "  got:    $3"; echo 1 > "$dir/bad"; fi; }
new() {
  db="$dir/$kind.$1.db"
  if [ $kind = postgres ]; then
    app DB="$TRANSFUSION_PG_URL/postgres" DO=create NAME="transfusion_crash_$1"
    db="$TRANSFUSION_PG_URL/transfusion_crash_$1"
  fi
  app DB="$db" DO=setup
}
drop() { [ $kind = postgres ] && app DB="$TRANSFUSION_PG_URL/postgres" DO=drop NAME="transfusion_crash_$1"; }

after_commit() {
  new commit
  app DB="$db" DO="publish and serve" JOBS=1 CRASH_AT="after commit"; code=$?
  expect "killed after the commit, before the dispatch" "137 first=0 second=0 jobs=0 workers=0 | 1 PUBLISHED attempts=0" "$code $(app DB="$db")"
  app DB="$db" DO=serve NAME=next
  expect "  the next start delivers it" "first=1 second=1 jobs=1 workers=1 | 1 COMPLETED attempts=1" "$(app DB="$db")"
  drop commit
}
in_listener() { # name, place
  new "$1"
  app DB="$db" DO=publish JOBS=1 > /dev/null
  app DB="$db" DO=serve CRASH_AT="$2"; code=$?
  expect "killed in the listener, $2" "137 first=0 second=0 jobs=0 workers=0 | 1 PROCESSING attempts=1" "$code $(app DB="$db")"
  app DB="$db" DO=serve NAME=next
  expect "  delivered once after the lease" "first=1 second=1 jobs=1 workers=1 | 1 COMPLETED attempts=2 events.LeaseExpired" "$(app DB="$db")"
  drop "$1"
}
outside() {
  new call
  app DB="$db" DO=publish CALLS=1 > /dev/null
  out="$(app DB="$db" DO=serve CRASH_AT="after the call")"
  expect "killed without a transaction, after an external call" "called 0, first=0 second=0 jobs=0 workers=0 | 1 PROCESSING attempts=1" "$out, $(app DB="$db")"
  out="$(app DB="$db" DO=serve)"
  expect "  the call happens again" "called 0, first=0 second=0 jobs=0 workers=0 | 1 COMPLETED attempts=2 events.LeaseExpired" "$out, $(app DB="$db")"
  drop call
}
answering() { # name, place, state after the kill, end state
  new "$1"
  app DB="$db" DO=publish ASKS=1 > /dev/null
  out="$(app DB="$db" DO=serve CRASH_AT="$2")"
  expect "killed without a transaction, $2" "asked 0, $3" "$out, $(app DB="$db")"
  out="$(app DB="$db" DO=serve)"
  expect "  the call happens again, $5" "asked 0, $4" "$out, $(app DB="$db")"
  drop "$1"
}
trapping() {
  new trap
  app DB="$db" DO=publish JOBS=2 POISON=1 > /dev/null
  crashes=0; code=1
  while [ $code != 0 ] && [ $crashes -lt 10 ]; do app DB="$db" DO=serve NAME=next; code=$?; [ $code = 0 ] || crashes=$((crashes + 1)); done
  expect "a listener that always traps is abandoned, the others are delivered" "3 crashes, first=2 second=2 jobs=2 workers=1 | 1 ABANDONED attempts=3 events.LeaseExpired | 2 COMPLETED attempts=1" "$crashes crashes, $(app DB="$db")"
  drop trap
}
two_processes() {
  new pair
  app DB="$db" DO=publish JOBS=300 > /dev/null
  app DB="$db" DO=serve NAME=a & a=$!; app DB="$db" DO=serve NAME=b & b=$!; wait $a $b
  expect "two processes share 300 publications, each one done once" "first=300 second=300 jobs=300 workers=2 | 300 COMPLETED attempts=1" "$(app DB="$db")"
  drop pair
}
one_dies() {
  new dies
  app DB="$db" DO=publish JOBS=300 > /dev/null
  app DB="$db" DO=serve NAME=b & b=$!
  # Dies in its first listener, while the other one is working.
  app DB="$db" DO=serve NAME=a CRASH_AT="after work"; code=$?; wait $b
  expect "one of two processes is killed, the other one finishes" "137 first=300 second=300 jobs=300 workers=1 | 299 COMPLETED attempts=1 | 1 COMPLETED attempts=2 events.LeaseExpired" "$code $(app DB="$db")"
  drop dies
}
all() {
  # Independent databases, so at the same time.
  after_commit > "$dir/$kind.1" & in_listener during during > "$dir/$kind.2" & in_listener work "after work" > "$dir/$kind.3" & trapping > "$dir/$kind.4" & outside > "$dir/$kind.7" &
  answering ask "before the answer" "first=0 second=0 jobs=0 workers=0 | 1 PROCESSING attempts=1" "first=1 second=0 jobs=0 workers=0 | 1 COMPLETED attempts=1 | 1 COMPLETED attempts=2 events.LeaseExpired" "and its answer is published once" > "$dir/$kind.8" &
  answering answer "after the answer" "first=0 second=0 jobs=0 workers=0 | 1 PROCESSING attempts=1 | 1 PUBLISHED attempts=0" "first=2 second=0 jobs=0 workers=0 | 2 COMPLETED attempts=1 | 1 COMPLETED attempts=2 events.LeaseExpired" "and its answer is published again" > "$dir/$kind.9" &
  [ $kind = postgres ] && { two_processes > "$dir/$kind.5" & one_dies > "$dir/$kind.6" & }
  wait; cat "$dir/$kind".[1-9]
}
kind=sqlite; all
if [ -n "$TRANSFUSION_PG_URL" ]; then kind=postgres; all; fi
[ -f "$dir/bad" ] && { echo "--- log"; grep -v '^ *#' "$dir/log" | sort | uniq -c | tail -40; exit 1; }
exit 0
