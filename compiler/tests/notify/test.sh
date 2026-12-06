#!/usr/bin/env bash
# `import std/notify` without a server: on SQLite, where a note goes to the hubs of the same process when its transaction commits. tests/run/notify_sqlite.slop
# as known answers, under ASan and UBSan with leak checking and then with --release, and the simulated tests in notify.slop, where a seed picks the order the
# hub, its subscribers and the publishers run in. What's particular to PostgreSQL's connection is tests/sql/notify.slop, which test_sql.sh runs.
#
#   tests/notify/test.sh --seeds 2000    that many orders of each simulated test, where 200 is the usual
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/notify
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
unset SLOPPY_SIM_SEED SLOPPY_SIM_SEEDS
seeds=200
[ "${1:-}" = "--seeds" ] && seeds=${2:-200}

test_area="notify"
no_reports() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

says_what_it_should() { # a flavour
    timeout -k 5 300 build/sloppy run "$1" tests/run/notify_sqlite.slop >"$work/said" 2>"$work/said.err" || return 1
    grep -o '// expect: .*' tests/run/notify_sqlite.slop | sed 's,^// expect: ,,' | diff - "$work/said" >"$work/said.diff" && no_reports "$work/said.err"
}

for flavour in --sanitize --release; do
    check "$flavour: what's heard and what isn't, as known answers" says_what_it_should "$flavour"
    [ -s "$work/said.diff" ] && sed 's/^/  | /' "$work/said.diff" | head -20
    timeout -k 5 600 build/sloppy test "$flavour" --seeds "$seeds" tests/notify/notify.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && no_reports "$work/out"; then
        pass "$flavour, $seeds orders: $(tail -1 "$work/out")"
    else
        fail "$flavour, $seeds orders: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | tail -40
    fi
done
finish_tests
