#!/usr/bin/env bash
# Runs a program for a while and says whether what it holds keeps growing. Usage: soak.sh MINUTES [PROGRAM ARGS...], and with no program, soak.slop built for release.
#
# A long-running program leaks in ways no short test sees. This samples resident memory and open descriptors, throws away the first fifth as warm-up, and compares
# the rest's first and last quarters, so a program that has grown to its working size isn't blamed for it. Memory is capped, so that a real leak can't take the machine with it.
set -u
minutes=${1:-1}
shift || true
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"; [ -z "${pid:-}" ] || kill "$pid" 2>/dev/null' EXIT
limit_mb=${SOAK_MEMORY_MB:-1024}
ulimit -v $((limit_mb * 1024 * 4))
ulimit -c 0

if [ $# -eq 0 ]; then
    sloppy=${SLOPPY:-$here/../../compiler/build/sloppy}
    "$sloppy" build --release -o "$work/soak" "$here/soak.slop" || exit 1
    set -- "$work/soak" "$work/files"
fi

"$@" >"$work/out" 2>"$work/err" &
pid=$!
interval=$(( minutes * 60 / 60 ))
[ "$interval" -ge 1 ] || interval=1
end=$(( SECONDS + minutes * 60 ))
samples=$work/samples
while [ "$SECONDS" -lt "$end" ]; do
    sleep "$interval"
    if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid"
        echo "FAILED soak: it stopped by itself after ${SECONDS}s, with exit $?"
        tail -5 "$work/err"
        exit 1
    fi
    rss=$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status")
    fds=$(find "/proc/$pid/fd" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
    echo "$SECONDS $rss $fds" >>"$samples"
done
kill -TERM "$pid" 2>/dev/null
for _ in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
done
if kill -0 "$pid" 2>/dev/null; then
    echo "FAILED soak: it didn't stop within 5s of SIGTERM"
    exit 1
fi
wait "$pid"
code=$?
pid=
[ -s "$work/err" ] && { echo "what it said on stderr:"; tail -5 "$work/err"; }

# Memory that doesn't grow is also what a program stuck on its first round looks like, so it has to have said something, and the last thing it said is how far it got.
if [ ! -s "$work/out" ]; then
    echo "FAILED soak: it never said it had done anything"
    exit 1
fi
echo "got as far as: $(tail -1 "$work/out")"

awk -v code="$code" '
    { rss[NR] = $2; fds[NR] = $3 }
    function mean(a, from, to,    s, i) { for (i = from; i <= to; i++) s += a[i]; return s / (to - from + 1) }
    END {
        warm = int(NR / 5) + 1
        rest = NR - warm + 1
        q = int(rest / 4); if (q < 1) q = 1
        a = mean(rss, warm, warm + q - 1); b = mean(rss, NR - q + 1, NR)
        c = mean(fds, warm, warm + q - 1); d = mean(fds, NR - q + 1, NR)
        grew = (a > 0) ? (b - a) * 100 / a : 0
        printf "samples %d: memory %.0f KiB -> %.0f KiB (%+.1f%%), descriptors %.1f -> %.1f, exit %d\n", NR, a, b, grew, c, d, code
        bad = 0
        if (grew > 5) { print "FAILED soak: memory kept growing"; bad = 1 }
        if (d > c + 2) { print "FAILED soak: descriptors kept growing"; bad = 1 }
        if (!bad) print "ok soak: nothing kept growing"
        exit bad
    }' "$samples"
