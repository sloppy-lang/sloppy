#!/usr/bin/env bash
# Runs the programs in tests/sql against a real PostgreSQL, under ASan and UBSan with leak checks.
# Uses DATABASE_URL, which they will write to, or runs again under tests/script_fixtures/postgres.slop, which starts a throwaway server.
#
#   ./test_sql.sh                                   every program, then `sql pull` and `sql verify`, and examples/events
#   ./test_sql.sh tests/sql/constraint_names ...    just those programs
#   POSTGRES_IMAGE=postgres:18-alpine ./test_sql.sh ...    on another version than 17, when there's no DATABASE_URL
set -euo pipefail
guard_seconds=900
. "$(dirname "$0")/tests/guard.sh"
cd "$(dirname "$0")"
mkdir -p build
if [ -z "${SLOPPY_UNDER_FIXTURE:-}" ]; then
  sql/deps.sh
  odin build src -out:build/sloppy -debug
  kit/build.sh >build/kit.log 2>&1 || { cat build/kit.log; exit 1; }
fi

if [ -z "${DATABASE_URL:-}" ]; then
  run_under_fixture build/sloppy tests/script_fixtures/postgres.slop "$@"
fi

status=0
programs=(tests/sql/*.slop tests/sql/split_program tests/sql/split_package tests/sql/two_engines tests/sql/databases tests/sql/queue_crash tests/sql/queue_run tests/sql/migrate_packages tests/sql/constraint_names)
[ $# -gt 0 ] && programs=("$@")
for program in "${programs[@]}"; do
  expected="$(grep -rho '// expect: .*' "$program" | sed 's|// expect: ||')"
  # The programs that count round trips read what libpq says it sent and heard, in a file of their own.
  trace=
  case $program in */trips*) trace=$PWD/build/$(basename "$program" .slop).trace; rm -f "$trace" ;; esac
  # The one that writes a zone with no key has one the list hasn't got as the system's.
  zone=()
  case $program in */zone_keys.slop) zone=(TZ=:Mars/Olympus) ;; esac
  if actual="$(env ${zone[@]+"${zone[@]}"} SLOPPY_PG_TRACE=$trace SLOPPY_CHECK_LEAKS=1 build/sloppy run --sanitize "$program" 2>&1)" && [ "$actual" = "$expected" ]; then
    echo "ok   $program"
  else
    echo "FAIL $program"
    diff <(echo "$expected") <(echo "$actual") || true
    status=1
  fi
done

[ $# -gt 0 ] && exit "$status"

# `sloppy sql pull` and `verify`, on a database of their own, so what other programs here made isn't counted as drift. tests/sql_pull does SQLite.
if command -v pg_dump >/dev/null && command -v psql >/dev/null; then
  pull_url=$(echo "$DATABASE_URL" | sed -E 's|/[^/?]*(\?.*)?$|/sloppy_pull\1|')
  check() { if [ "$2" = "$3" ]; then echo "ok   sql pull: $1"; else echo "FAIL sql pull: $1"; diff <(echo "$2") <(echo "$3"); status=1; fi; }
  psql "$DATABASE_URL" -qc 'drop database if exists sloppy_pull' -c 'create database sloppy_pull' 2>/dev/null
  for migration in tests/sql/migrations/*.sql; do psql "$pull_url" -q -v ON_ERROR_STOP=1 -f "$migration" || status=1; done
  check "migrated as the schema says" "Db: the database matches its schema" "$(build/sloppy sql verify tests/sql/migrations.slop "$pull_url" 2>&1)"
  # And each constraint a program names on it, by the name it was built with: a table renamed keeps its key's name.
  printf 'import std/sql { Db }\n\nschema "../tests/sql/migrations"\n\nfn main() {\n  print(Db.sql { primary key users })\n  print(Db.sql { foreign key pets (owner) })\n}\n' > build/verify_names.slop
  check "the constraints a program names" "Db: the database matches its schema" "$(build/sloppy sql verify build/verify_names.slop "$pull_url" 2>&1)"
  psql "$pull_url" -qc 'alter table users rename constraint people_pkey to users_pkey'
  check "and one renamed by hand" "Db: the database differs from its schema
  \`primary key users\` is \`people_pkey\`, which the database doesn't have
exit 1" "$(build/sloppy sql verify build/verify_names.slop "$pull_url" 2>&1; echo "exit $?")"
  psql "$pull_url" -qc 'alter table users rename constraint users_pkey to people_pkey'
  psql "$pull_url" -qc 'alter table users add column extra text' -c 'alter table users alter column nick drop not null'
  check "and then changed" "Db: the database differs from its schema
  \`users.nick\` can't be NULL in the schema, and can in the database
  the database has \`users.extra\`, which the schema doesn't
exit 1" "$(build/sloppy sql verify tests/sql/migrations.slop "$pull_url" 2>&1; echo "exit $?")"
  build/sloppy sql pull "$pull_url" > build/pulled_pg.sql || status=1
  printf 'import std/sql { Db }\n\nschema "pulled_pg.sql"\n\nfn extra(db: Db, id: i32) {\n  return db.sql { select extra, nick from users where id = ${id} }\n}\n\nfn main() {}\n' > build/pulled_pg.slop
  check "what's pulled checks" "" "$(build/sloppy check build/pulled_pg.slop 2>&1)"
  check "and matches" "Db: the database matches its schema" "$(build/sloppy sql verify build/pulled_pg.slop "$pull_url" 2>&1)"
  psql "$DATABASE_URL" -qc 'drop database sloppy_pull' 2>/dev/null

  # What `import std/money` and `import std/time` make, as the schema names them: verify compares it with what this build makes, and pull leaves it out.
  library_url=$(echo "$DATABASE_URL" | sed -E 's|/[^/?]*(\?.*)?$|/sloppy_library\1|')
  psql "$DATABASE_URL" -qc 'drop database if exists sloppy_library' -c 'create database sloppy_library' 2>/dev/null
  DATABASE_URL=$library_url build/sloppy run tests/sql/verify_library || status=1
  check "a library's part as it's made" "Db: the database matches its schema" "$(build/sloppy sql verify tests/sql/verify_library "$library_url" 2>&1)"
  psql "$library_url" -q -c "update money_currency set places = 3 where code = 'NOK'" -c "delete from money_currency where code = 'SLE'" \
    -c "update money_currency set code = 'ANG' where number = 532" -c "insert into money_currency values (191, 'HRK', 2)" \
    -c 'create or replace function sloppy_currency_places(code text) returns int language sql immutable as $$ select 2 $$' \
    -c 'alter table vl_orders drop constraint vl_orders_due_zone_check' -c 'drop function sloppy_is_zone' \
    -c "update time_zone set name = 'Europe/Olso' where key = 464" -c 'delete from time_zone where key = 1' -c "insert into time_zone values (900, 'Mars/Olympus')"
  check "and changed" "Db: the database differs from its schema
  \`vl_orders\` has a check \`vl_orders_due_zone_check\` in the schema, and not in the database
  \`sloppy_currency_places(text)\` in the database isn't what \`import std/money\` makes
  \`sloppy_is_zone(text)\` is \`import std/time\`'s, and the database hasn't got it
  \`money_currency\` gives NOK 3 places, and \`import std/money\` gives it 2
  \`money_currency\` has no row for SLE (925), which \`import std/money\` has
  \`money_currency\` has 532 as ANG, and \`import std/money\` has it as XCG
  \`time_zone\` has no row for Africa/Abidjan (1), which \`import std/time\` has
  \`time_zone\` has 464 as Europe/Olso, and \`import std/time\` has it as Europe/Oslo
exit 1" "$(build/sloppy sql verify tests/sql/verify_library "$library_url" 2>&1; echo "exit $?")"
  build/sloppy sql pull "$library_url" > build/pulled_library.sql || status=1
  check "pull leaves out what the libraries make" "0" "$(grep -c 'TABLE public.money_currency\|TABLE public.time_zone\|FUNCTION public.sloppy_\|AGGREGATE public.sloppy_\|TYPE public.sloppy_' build/pulled_library.sql)"
  printf 'import std/money { Money }\n\nschema "pulled_library.sql"\n\ncolumn vl_orders.total: Money\n\nfn main() {}\n' > build/pulled_library.slop
  check "and what's pulled checks, naming them" "" "$(build/sloppy check build/pulled_library.slop 2>&1)"
  psql "$DATABASE_URL" -qc 'drop database sloppy_library' 2>/dev/null
else
  skip "sql pull: it needs pg_dump and psql"
fi

# The example library that's PostgreSQL's own, on databases of its own on this server.
SLOPPY="$PWD/build/sloppy" ../examples/events/test.sh || status=1
exit "$status"
