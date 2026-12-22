#!/usr/bin/env bash
# `import std/session`: the tests in tests/session/session.slop, in memory and in SQLite, under ASan and UBSan with leak checking, and then with --release, whose
# free lists ASan bypasses. Then what a program pays for it. Its store in PostgreSQL is tests/sql/session.slop, which test_sql.sh runs.
# SLOPPY_SESSION_FLAVOURS says which builds, as a mutation run needs only one.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/session
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="session"

for flavour in ${SLOPPY_SESSION_FLAVOURS:-sanitize release}; do
    SESSION_DB=$work/$flavour.db timeout -k 5 300 build/sloppy test "--$flavour" tests/session/session.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "--$flavour: $(tail -1 "$work/out")"
    else
        fail "--$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | sed 's/^/  | /' | tail -40
    fi
done

# What a program pays. One that doesn't import it has none of it, and one that keeps its sessions in memory has no database.
carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'session' '$work/plain.carries'"
cat >"$work/memory.slop" <<'EOF'
import std/http
import std/session

type User = { name: string }

fn main(): Result<void> {
  let sessions = session.sessions<User>(session.memory())
  return http.api().guard(req => sessions.require(req)).get("/me", req => Ok(req.ctx)).listen("127.0.0.1", 0)
}
EOF
carried build/sloppy "$work/memory.slop" "$work/memory.carries" || fail "a program with its sessions in memory doesn't build: $(head -5 "$work/memory.carries.err")"
check "sessions in memory bring no database with them" sh -c "! grep -q 'sl_sqlite_\|sl_pg_\|session_row' '$work/memory.carries'"
build/sloppy build --release -o "$work/memory" "$work/memory.slop" || fail "a program with its sessions in memory doesn't build"
if ldd "$work/memory" | grep -qE 'libpq|libsqlite3|libcrypto|libssl'; then fail "sessions in memory link $(ldd "$work/memory" | grep -oE 'libpq|libsqlite3|libcrypto|libssl' | tr '\n' ' ')"; else pass "and link no database and no OpenSSL"; fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/session: $failures"
    exit 1
fi
echo "ok tests/session"
