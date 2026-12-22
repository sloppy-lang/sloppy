#!/usr/bin/env bash
# `import std/s3`, needing no network beyond loopback and no container: tests/s3/s3.slop checks the signing against AWS's published examples, then runs everything
# against a store in the same program that checks each signature. Under ASan and UBSan with leak checking, and again with --release, whose free lists ASan
# bypasses. The AWS_ variables are the documentation's example keys, never this machine's, and once more with none set. MinIO is in ../test_containers.sh.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/s3
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
# Nothing here may find real credentials, or a profile that names them.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_ENDPOINT_URL AWS_ENDPOINT_URL_S3

test_area="s3"
passed() { [ "$1" -eq 0 ] && grep -q ', 0 failed' "$2" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$2"; }

for flavour in sanitize release; do
    AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY AWS_REGION=us-east-1 \
        timeout -k 5 400 build/sloppy test --timeout 300 "--$flavour" tests/s3/s3.slop >"$work/out" 2>&1
    code=$?
    if passed "$code" "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-600 | sed 's/^/  | /' | head -40
    fi
done

timeout -k 5 300 build/sloppy test --only "the environment" tests/s3/s3.slop >"$work/out" 2>&1
code=$?
if passed "$code" "$work/out" && grep -q '1 passed' "$work/out"; then
    pass "with no AWS_ variables, fromEnv says which is missing"
else
    fail "with no AWS_ variables: exit code $code"
    grep -v '^ok ' "$work/out" | cut -c1-600 | sed 's/^/  | /' | head -20
fi

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -q 's3:\|UNSIGNED-PAYLOAD\|AWS4-HMAC' '$work/plain.carries'"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/s3: $failures"
    exit 1
fi
echo "ok tests/s3"
