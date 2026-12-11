#!/usr/bin/env bash
# `sloppy sql pull` and `sloppy sql verify` on a SQLite file, which needs nothing running. test_sql.sh does the same against PostgreSQL.
set -u
guard_seconds=120
. "$(dirname "$0")/../guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.." || exit 1
sloppy=$PWD/build/sloppy
work=$PWD/build/sql_pull
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}

PULL_DB=$work/app.db "$sloppy" run "$here/make.slop" || fail "making the database"
out=$("$sloppy" sql verify "$here/same.slop" "$work/app.db" 2>&1) && [ "$out" = "Db: the database matches its schema" ] && pass "a database that matches" || fail "a database that matches: $out"
out=$("$sloppy" sql verify "$here/drifted.slop" "Lite=$work/app.db" 2>&1)
code=$?
[ "$code" -eq 1 ] && [ "$out" = "$(cat "$here/drifted.expected")" ] && pass "one that doesn't, line by line" || { fail "one that doesn't, which gave $code:"; diff "$here/drifted.expected" <(echo "$out"); }
out=$("$sloppy" sql verify "$here/drifted.slop" "$work/app.db" 2>&1)
[ $? -eq 1 ] && [ "$out" = "$(cat "$here/drifted.expected")" ] && pass "a source without a name is for the only database" || fail "a source without a name: $out"

# A package's database, verified from a program that imports it: what the program names on it is compared too. A check renamed by hand
# that only the importer names, and a key behind an index made by hand that SQLite checks first, so its violation never comes.
PULL_DB=$work/renamed.db "$sloppy" run "$here/two_renamed.slop" || fail "making the renamed database"
PULL_DB=$work/covered.db "$sloppy" run "$here/two_covered.slop" || fail "making the covered database"
out=$(cd "$here/two" && "$sloppy" sql verify . "Shop=$work/renamed.db" 2>&1)
[ $? -eq 1 ] && [ "$out" = "Shop: the database differs from its schema
  \`check orders positive\` is \`positive\`, which the database doesn't have" ] && pass "an imported package's database, with what the importer names" || fail "an imported package's database: $out"
out=$(cd "$here/two" && "$sloppy" sql verify . "$work/covered.db" 2>&1)
[ $? -eq 1 ] && [ "$out" = "Shop: the database differs from its schema
  \`unique orders (customer)\` is \`orders.customer\`, which the database has, but there SQLite checks the index \`orders_lower\`, on an expression of (customer), before it, and a row that breaks this one breaks that one too, so its violation, \`index 'orders_lower'\`, is the one that comes" ] && pass "a key there that's never said, and the only database without a name" || fail "a key there that's never said: $out"

# Two checks called what the importer names, both on a column the schema has, so nothing else differs.
PULL_DB=$work/twice.db "$sloppy" run "$here/two_twice.slop" || fail "making the database with two checks of a name"
out=$(cd "$here/two" && "$sloppy" sql verify . "Shop=$work/twice.db" 2>&1)
[ $? -eq 1 ] && [ "$out" = "Shop: the database differs from its schema
  \`check orders positive\` is \`positive\`, which 2 checks of \`orders\` in the database are called, so a guard can't tell which broke" ] && pass "two checks of the name a program uses" || fail "two checks of the name a program uses: $out"

# What's pulled is what a `schema` reads, and it matches what it came from.
"$sloppy" sql pull "$work/app.db" > "$work/pulled.sql" || fail "pulling"
grep -q 'CREATE TABLE people' "$work/pulled.sql" && grep -q 'CREATE VIEW named' "$work/pulled.sql" && pass "pulled tables and views" || fail "pulled tables and views: $(cat "$work/pulled.sql")"
grep -q 'amount text(10, 2) collate decimal not null unique' "$work/pulled.sql" && pass "a decimal column keeps its collation" || fail "a decimal column keeps its collation: $(cat "$work/pulled.sql")"
printf 'import std/sql { Db }\n\nschema sqlite "pulled.sql"\n\nfn names(db: Db) {\n  return db.sql { select name from named }\n}\n\nfn main() {}\n' > "$work/pulled.slop"
"$sloppy" check "$work/pulled.slop" && pass "a pulled schema checks" || fail "a pulled schema checks"
out=$("$sloppy" sql verify "$work/pulled.slop" "$work/app.db" 2>&1) && pass "and matches" || fail "and matches: $out"

out=$("$sloppy" sql pull "$work/nothing.db" 2>&1) && fail "pulling a file that isn't there" || { case "$out" in *"there's no file at"*) pass "a file that isn't there" ;; *) fail "a file that isn't there: $out" ;; esac; }
[ ! -e "$work/nothing.db" ] && pass "and nothing's made" || fail "pulling made a file"
finish_tests
