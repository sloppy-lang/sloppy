#!/usr/bin/env bash
# `gzip.inflate`, `gzip.deflate` and what they are a piece at a time, with and without zlib around them, and `binary`'s checksums: the tests in
# tests/deflate/deflate.slop, and Python's `zlib` in both directions. Under ASan and UBSan with leak checks, and then in `--release`, as ASan goes around the free
# lists. SLOPPY_DEFLATE_FLAVOURS=sanitize is one build only, for a mutation run.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/deflate
rm -rf "$work"
mkdir -p "$work/in"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="deflate"
quiet() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$1"; }

# What to pack: nothing, a byte, text, what won't compress, long runs, and all of them one after another, which is over a megabyte.
printf '' >"$work/in/empty"
printf 'x' >"$work/in/one"
for n in $(seq 1 30000); do echo "line $n of a file that compresses well, $((n * 7919 % 1000))"; done >"$work/in/lines"
head -c 300000 /dev/urandom >"$work/in/random"
head -c 500000 /dev/zero >"$work/in/zeros"
cat "$work/in/lines" "$work/in/random" "$work/in/zeros" "$work/in/lines" >"$work/in/mixed"

for flavour in ${SLOPPY_DEFLATE_FLAVOURS:-sanitize release}; do
    build/sloppy test "--$flavour" tests/deflate/deflate.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: the tests, with exit code $code"
        grep -v '^ok ' "$work/out" | sed 's/^/  | /' | head -40
    fi
    if ! command -v python3 >/dev/null; then
        skip "$flavour: Python's zlib in both directions: there's no python3 here"
        continue
    fi
    tool=$work/tool-$flavour
    build/sloppy build "--$flavour" -o "$tool" tests/deflate/tool.slop || exit 1

    # Theirs, read here: all at once, and 1, 1000 and 100000 bytes at a time.
    theirs=$work/theirs-$flavour
    mkdir -p "$theirs"
    python3 -I tests/deflate/theirs.py make "$theirs" "$work"/in/* >"$work/made"
    read_ok=0
    while read -r kind packed original; do
        for step in 0 1 1000 100000; do
            [ "$step" = 1 ] && [ "$(stat -c %s "$packed")" -gt 50000 ] && continue # a byte at a time through the big ones is slow under the sanitizers and shows nothing more
            if "$tool" inflate "$kind" "$packed" "$work/back" "$step" 2>"$work/err" && cmp -s "$work/back" "$original" && quiet "$work/err"; then
                read_ok=$((read_ok + 1))
            else
                fail "$flavour: $(basename "$packed"), $step bytes at a time: $(head -2 "$work/err")"
            fi
        done
    done <"$work/made"
    pass "$flavour: $(wc -l <"$work/made") streams from Python's zlib, at each level and strategy, read back in $read_ok ways"

    # Ours, read there.
    for original in "$work"/in/*; do
        name=$(basename "$original")
        for kind in raw zlib; do
            for step in 0 1000 70000; do
                "$tool" deflate "$kind" "$original" "$work/packed" "$step" 2>"$work/err" || fail "$flavour: deflating $name"
                is "$flavour: Python's zlib reads our $kind of $name, made ${step} at a time" same "$(python3 -I tests/deflate/theirs.py check "$kind" "$work/packed" "$original")"
            done
        done
        is "$flavour: the checksums of $name are Python's" "$(python3 -I tests/deflate/theirs.py sums "$original")" "$("$tool" sums "$original")"
    done
    "$tool" deflate zlib "$work/in/lines" "$work/packed" 0
    check "$flavour: what compresses does, to under a fifth" [ "$(($(stat -c %s "$work/packed") * 5))" -lt "$(stat -c %s "$work/in/lines")" ]
    is "$flavour: Python says what's wrong with a stream that's cut" "Error -5 while decompressing data: incomplete or truncated stream" "$(head -c 1000 "$work/packed" >"$work/cut" && python3 -I tests/deflate/theirs.py check zlib "$work/cut" "$work/in/lines" | sed 's/^it isn.t at its end.*/Error -5 while decompressing data: incomplete or truncated stream/')"
    check "$flavour: and so does this" sh -c "'$tool' inflate zlib '$work/cut' '$work/back' 0 2>&1 | grep -q 'it ends too soon'"
done

# What a program pays: a checksum alone needs no tasks and none of gzip.
printf 'import std/binary\n\nfn main() {\n  print("${binary.crc32(Bytes("123456789"))}")\n}\n' >"$work/sum.slop"
carried build/sloppy "$work/sum.slop" "$work/sum.carries"
check "a program with only a checksum has no gzip in it" sh -c "[ -s '$work/sum.carries' ] && ! grep -q 'sl_gzip\|sl_inflate\|^sym main_task$' '$work/sum.carries'"

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/deflate: $failures"
    exit 1
fi
echo "ok tests/deflate"
