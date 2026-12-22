#!/usr/bin/env bash
# `net.lookup`: the tests in tests/dns/dns.slop, against fake name servers on 127.0.0.1 that the tests start, with the resolver reading only the settings file
# SLOPPY_RESOLV_CONF names, under build/dns. Nothing asks a real server. All under ASan and UBSan with leak checking, then with --release, whose free lists ASan
# bypasses, with five times as many mutated answers. Then that a program that doesn't call `lookup` has none of it.
#
#   DNS_FUZZ=N             mutated answers to read under the sanitizers (20000)
#   SLOPPY_DNS_FLAVOURS    the builds to test in (--sanitize --release)
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/dns
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
export SLOPPY_RESOLV_CONF=$work/resolv.conf
test_area="dns"
no_reports() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

fuzz=${DNS_FUZZ:-20000}
for flavour in ${SLOPPY_DNS_FLAVOURS:---sanitize --release}; do
    DNS_FUZZ=$fuzz timeout -k 5 900 build/sloppy test "$flavour" tests/dns/dns.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && no_reports "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out"); $(grep -o '[0-9][0-9]* mutated answers:.*' "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | tail -40
    fi
    fuzz=$((fuzz * 5))
done

# A program with `net` that doesn't call `lookup` has none of it, and one with no `net` has none of `net`.
printf 'import std/net\n\nfn main(): Result<void> {\n  let u = try net.udp()\n  try u.sendTo("x", "127.0.0.1", 9)\n  return Ok()\n}\n' >"$work/udp.slop"
carried build/sloppy "$work/udp.slop" "$work/udp.carries"
check "a program with \`net\` and no \`lookup\` has none of it" sh -c "[ -s '$work/udp.carries' ] && ! grep -q 'in-addr\\|sl_net_random\\|SLOPPY_RESOLV_CONF' '$work/udp.carries'"
carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "and one without \`net\` has none of \`net\`" sh -c "[ -s '$work/plain.carries' ] && ! grep -q 'sl_net_\\|resolv' '$work/plain.carries'"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/dns: $failures"
    exit 1
fi
echo "ok tests/dns"
