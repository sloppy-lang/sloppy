#!/usr/bin/env bash
# `import std/container` against a fake `docker` on PATH, which says what it was asked and does as it's told, so this needs no Docker and can make it go wrong. test_containers.sh is the real thing.
guard_seconds=120
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="container"
ulimit -c 0
sloppy=$PWD/build/sloppy
here=$PWD/tests/container
work=$PWD/build/container_tests
rm -rf "$work"
mkdir -p "$work/bin" "$work/fake"
export FAKE_DOCKER=$work/fake
export PATH=$work/bin:$PATH

cat >"$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DOCKER/calls"
count() { # how many times this has been asked for, and whether that's enough to be ready
    local n=$(($(cat "$FAKE_DOCKER/count" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$FAKE_DOCKER/count"
    [ "$n" -ge "$(cat "$FAKE_DOCKER/ready-after" 2>/dev/null || echo 1)" ]
}
case $1 in
version) [ ! -e "$FAKE_DOCKER/no-server" ] && echo 27.0 ;;
run) if [ -e "$FAKE_DOCKER/cant-run" ]; then echo "no such image" >&2; exit 125; fi; echo fakeid ;;
port) echo "127.0.0.1:49999" ;;
inspect) if [ -e "$FAKE_DOCKER/exited" ]; then echo false; else echo true; fi ;;
logs) if count; then echo "server is ready"; else echo "starting"; fi ;;
exec) count ;;
ps) cat "$FAKE_DOCKER/ps" 2>/dev/null ;;
rm) ;;
network) case $2 in ls) cat "$FAKE_DOCKER/networks" 2>/dev/null ;; create) echo fakenet ;; esac ;;
esac
EOF
chmod +x "$work/bin/docker"

SLOPPY_CHECK_LEAKS=1 "$sloppy" test --sanitize "$here/fake_test.slop" >"$work/out" 2>&1
code=$?
is "every case against the fake" 0 "$code"
[ "$code" = 0 ] || cat "$work/out"
check "nothing was skipped" sh -c "! grep -q '^SKIP' \"$work/out\""

rm -rf "$work"
finish_tests
