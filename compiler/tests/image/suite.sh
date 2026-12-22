#!/usr/bin/env bash
# The compiler's tests on musl, inside the image `compiler/test_alpine.sh --suite` builds. It's ./test.sh without the Gooey examples, which need no Alpine support, and with
# `--sanitize` standing for what musl can do, as tests/image/musl_cc.sh says. So nothing here looks for leaks in C, or for use after free. The language's own leak check does run.
set -u
guard_seconds=4400
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
# goes with the C path: that every program is compiled by this. A strict build takes SLOPPY_CC for a program's own C alone, and refuses one that isn't a clang.
export SLOPPY_CC=$PWD/tests/image/musl_cc.sh
# Tests that choose clang or gcc themselves need the same sanitizer flags.
mkdir -p build/musl-cc
ln -sf "$SLOPPY_CC" build/musl-cc/clang
ln -sf "$SLOPPY_CC" build/musl-cc/gcc
export PATH=$PWD/build/musl-cc:$PATH
ulimit -c 0
status=0
odin build src -out:build/sloppy -debug || exit 1
odin test sql -out:build/sql_tests -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false -debug || status=1
# Without the broken-code sweeps, which only look at what the parser and checker make of bad code, so musl has no say in it. They were most of this suite's time.
odin test src -out:build/tests -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false -define:SLOPPY_TEST_TIER=swept -debug "$@" || status=1
# A script that can't run here exits with 77, which isn't a failure, as in ./test.sh.
# The image has a kit beside the compiler, so what they build is strict, but for the two held on the C path below.
step() {
    "$@"
    local code=$?
    [ "$code" -eq 0 ] || [ "$code" -eq 77 ] || status=1
}
step tests/processes/test.sh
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
# goes with the C path: `SLOPPY_BACKEND=c`, which holds it there. ./test.sh runs it strictly.
SLOPPY_BACKEND=c step tests/loops/test.sh
step tests/vector/test.sh
step tests/stall/test.sh
# goes with the C path: `SLOPPY_BACKEND=c`, which holds it there.
if [ -n "${DATABASE_URL:-}" ]; then SLOPPY_BACKEND=c step ./test_sql.sh; fi
exit "$status"
