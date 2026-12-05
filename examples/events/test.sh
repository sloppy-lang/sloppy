#!/usr/bin/env bash
# Tests the `events` library on a real PostgreSQL, under ASan and UBSan with leak checks. Its tests start their own server in a fixture, so `sloppy test tests` is all they need.
# The demo is a program with its own database, `sloppy_events_demo`, on the server DATABASE_URL names. Without DATABASE_URL, this reruns under demo_server.slop, which starts a throwaway server.
set -euo pipefail
guard_seconds=300
. "$(dirname "$0")/../../compiler/tests/guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
compiler=$(cd "$here/../../compiler" && pwd)
sloppy=${SLOPPY:-$compiler/build/sloppy}

named_server=${DATABASE_URL:-}
if [ -z "$named_server" ] && [ -z "${EVENTS_DEMO_SERVER:-}" ]; then
  run_under_fixture "$sloppy" "$here/demo_server.slop" "$@"
fi
server=${DATABASE_URL:-$EVENTS_DEMO_SERVER}
on() { echo "$server" | sed -E "s|/[^/?]*(\?.*)?$|/$1\1|"; } # the same server, another database
for database in sloppy_events_demo; do
  psql "$server" -qc "drop database if exists $database" -c "create database $database" 2>/dev/null
done

cd "$here"
status=0

# What the demo prints. One worker sends the receipts, one at a time.
expected="receipt for order 1
receipt for order 2
receipt for order 3
invoiced 600 cents, 3 parcels booked"
if actual="$(DATABASE_URL=$(on sloppy_events_demo) SLOPPY_CHECK_LEAKS=1 "$sloppy" run --sanitize demo 2>&1)" && [ "$actual" = "$expected" ]; then
  echo "ok   events: demo"
else
  echo "FAIL events: demo"
  diff <(echo "$expected") <(echo "$actual") || true
  status=1
fi

# The tests use a named server if there is one, as where there's no Docker. Otherwise they start their own, which is part of what's tested.
if [ -n "$named_server" ]; then
  psql "$server" -qc "drop database if exists sloppy_events" -c "create database sloppy_events" 2>/dev/null
  export DATABASE_URL=$(on sloppy_events)
else
  unset DATABASE_URL
fi

# The tests are `test` blocks, so they can see what `events` has only for tests.
if actual="$(SLOPPY_CHECK_LEAKS=1 "$sloppy" test --sanitize --jobs 2 tests 2>&1)"; then
  echo "ok   events: tests"
else
  echo "FAIL events: tests"
  echo "$actual"
  status=1
fi
exit "$status"
