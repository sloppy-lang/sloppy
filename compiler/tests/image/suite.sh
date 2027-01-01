#!/usr/bin/env bash
# The compiler's tests on musl, inside the image `compiler/test_alpine.sh --suite` builds, with the kit the image has beside the compiler. It's
# ./test.sh without the Gooey examples, which need no Alpine support, and without the sanitizers.
#
# musl has no ASan, LSan or TSan runtime, so the image's kit has none and the compiler refuses `--sanitize` and `--tsan` there. What the tests
# build with `--sanitize` is built here without it, by the script below in the compiler's place, and still has to do and print the same. The
# language's own leak check (SLOPPY_CHECK_LEAKS) runs as it does anywhere. So nothing here looks for undefined behaviour, use after free or leaks
# in C, and the parts under TSan say SKIPPED themselves.
set -u
guard_seconds=4400
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
# The clang that compiles the C tests have, and a program's own: tests/image/musl_cc.sh says what it does with sanitizers.
mkdir -p build/musl-cc
ln -sf "$PWD/tests/image/musl_cc.sh" build/musl-cc/clang
export PATH=$PWD/build/musl-cc:$PATH
ulimit -c 0
status=0
[ -e build/kit/runtime/runtime.id ] || { echo "FAILED there's no kit in build/kit, which the image builds: kit/build.sh --no-sanitizers" >&2; exit 1; }
odin build src -out:build/sloppy -debug || exit 1
# A script that can't run here exits with 77, which isn't a failure, as in ./test.sh.
step() {
    "$@"
    local code=$?
    [ "$code" -eq 0 ] || [ "$code" -eq 77 ] || status=1
}
# With the compiler itself, as this looks at which processes are it. It builds nothing with --sanitize.
step tests/processes/test.sh
mv -f build/sloppy build/sloppy-musl
cat >build/sloppy <<EOF
#!/bin/sh
# build/sloppy-musl without \`--sanitize\`, from tests/image/suite.sh.
real=$PWD/build/sloppy-musl
# Some tests run it with next to nothing on the PATH.
self=\$(PATH=/usr/bin:/bin; readlink -f "\$0")
if [ "\$self" != "$PWD/build/sloppy" ]; then
    # A copy, as a test makes to have a compiler with no kit beside it: that's the compiler too.
    (PATH=/usr/bin:/bin; cp "\$real" "\$self.\$\$" && mv -f "\$self.\$\$" "\$self") && exec "\$self" "\$@"
    exit 1
fi
# A test that names a kit is about what that kit has.
if [ -z "\${SLOPPY_KIT:-}" ]; then
    for arg; do
        shift
        [ "\$arg" = --sanitize ] || set -- "\$@" "\$arg"
    done
fi
exec "\$real" "\$@"
EOF
chmod +x build/sloppy
echo "SKIPPED what --sanitize checks, everywhere below: musl has no ASan, so those programs are built without it, and have to do the same"
odin test sql -out:build/sql_tests -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false -debug || status=1
# Without the broken-code sweeps, which only look at what the parser and checker make of bad code, so musl has no say in it. They were most of this suite's time.
SLOPPY_TEST_TIER=swept odin test src -out:build/tests -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false -debug "$@" || status=1
step rt/test.sh
# For the scripts, which ask less of a clang that's named. Some of the tests above put a clang of their own on the PATH, which this would hide.
export SLOPPY_CC=$PWD/build/musl-cc/clang
step tests/workers/test.sh
step tests/parallel/test.sh
step tests/log/test.sh
step tests/term/test.sh
step tests/sim/test.sh
step tests/sse/test.sh
step tests/json_array/test.sh
step tests/multipart/test.sh
step tests/chunked/test.sh
step tests/sendfile/test.sh
step tests/websocket/test.sh
step tests/shutdown/test.sh
step tests/tls/test.sh
step tests/net/test.sh
step tests/dns/test.sh
step tests/fetch/test.sh
step tests/otel/test.sh
step tests/jwt/test.sh
step tests/session/test.sh
step tests/oidc_library/test.sh
step tests/crypto/test.sh
step tests/sql_pull/test.sh
step tests/csv/test.sh
step tests/url/test.sh
step tests/paths/test.sh
step tests/system/test.sh
step tests/random/test.sh
step tests/xml/test.sh
step tests/xsd/test.sh
step tests/xml/shape.sh
step tests/yaml/test.sh
step tests/toml/test.sh
step tests/cache/test.sh
step tests/deflate/test.sh
step tests/binary/test.sh
step tests/zip/test.sh
step tests/tar/test.sh
step tests/zstd/test.sh
step tests/brotli/test.sh
step tests/semver/test.sh
step tests/money/test.sh
step tests/unicode/test.sh
step tests/proto/test.sh
step tests/grpc/test.sh
step tests/html/test.sh
step tests/s3/test.sh
step tests/drops/test.sh
step tests/bytes/test.sh
step tests/counters/test.sh
step tests/loops/test.sh
step tests/vector/test.sh
step tests/stall/test.sh
# With the compiler and the kit above, and not ones it builds itself, which it does unless it's told they're there.
if [ -n "${DATABASE_URL:-}" ]; then step env SLOPPY_UNDER_FIXTURE=1 ./test_sql.sh; fi
exit "$status"
