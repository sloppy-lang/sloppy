#!/usr/bin/env bash
# `import std/brotli`: the tests in tests/brotli/brotli.slop, under ASan and UBSan with leak checks and then in `--release`, as ASan goes around the free lists,
# on streams the `brotli` tool makes here. Then the tool's streams read back at every quality and window, a piece at a time, `fetch.unbrotli()` reading a
# `.br` that `.static` serves, what a program without it carries, and the decoder fuzzed under ASan. SLOPPY_BROTLI_FUZZ sets how many rounds the fuzzing has.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/brotli
rm -rf "$work"
mkdir -p "$work/in" "$work/samples"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="brotli"
. tests/lib.sh
quiet() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$1"; }

if ! command -v brotli >/dev/null; then
    skip "everything but what a program carries: there's no brotli tool here to make streams with"
    tool=no
else
    tool=yes
fi

# What to pack: nothing, a byte, text, what won't compress, a long run, and all of them one after another, which is over a megabyte.
printf '' >"$work/in/empty"
printf 'x' >"$work/in/one"
for n in $(seq 1 30000); do echo "line $n of a file that compresses well, $((n * 7919 % 1000))"; done >"$work/in/lines"
head -c 300000 /dev/urandom >"$work/in/random"
head -c 500000 /dev/zero >"$work/in/zeros"
cat "$work/in/lines" "$work/in/random" "$work/in/zeros" "$work/in/lines" >"$work/in/mixed"

if [ "$tool" = yes ]; then
    # What tests/brotli/brotli.slop reads.
    s=$work/samples
    { head -6000 "$work/in/lines"; head -c 100000 /dev/zero; head -c 50000 "$work/in/random"; head -3000 "$work/in/lines"; } >"$s/sample"
    brotli -q 1 -c "$s/sample" >"$s/sample.q1.br"
    brotli -q 11 -c "$s/sample" >"$s/sample.q11.br"
    brotli -q 5 -w 16 -c "$s/sample" >"$s/sample.w16.br"
    brotli -q 5 -w 10 -c "$s/sample" >"$s/sample.w10.br"
    head -c 1048576 /dev/zero | brotli -q 5 -c >"$s/mib.br"
    head -c 1073741824 /dev/zero | nice -n 19 brotli -q 5 -c >"$s/bomb.br"

    for flavour in sanitize release; do
        BROTLI_SAMPLES=$s build/sloppy test "--$flavour" tests/brotli/brotli.slop >"$work/out" 2>&1
        code=$?
        if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
            pass "$flavour: $(tail -1 "$work/out")"
        else
            fail "$flavour: the tests, with exit code $code"
            grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
        fi
        reader=$work/tool-$flavour
        build/sloppy build "--$flavour" -o "$reader" tests/brotli/tool.slop || exit 1

        # Theirs, read here: all at once, and 1, 1000 and 100000 bytes at a time. At qualities 0, 5 and 11, with the smallest and largest windows, and from a pipe.
        theirs=$work/theirs-$flavour
        mkdir -p "$theirs"
        read_ok=0
        made=0
        for original in "$work"/in/*; do
            name=$(basename "$original")
            brotli -q 0 -c "$original" >"$theirs/$name.q0"
            brotli -q 5 -c "$original" >"$theirs/$name.q5"
            brotli -q 11 -c "$original" >"$theirs/$name.q11"
            brotli -q 9 -w 10 -c "$original" >"$theirs/$name.w10"
            brotli -q 9 -w 24 -c "$original" >"$theirs/$name.w24"
            brotli -q 4 -c <"$original" >"$theirs/$name.piped"
            for packed in "$theirs/$name".*; do
                made=$((made + 1))
                for step in 0 1 1000 100000; do
                    [ "$step" = 1 ] && [ "$(stat -c %s "$packed")" -gt 50000 ] && continue # a byte at a time through the big ones is slow under the sanitizers and shows nothing more
                    if "$reader" "$packed" "$work/back" "$step" 16777216 2>"$work/err" && cmp -s "$work/back" "$original" && quiet "$work/err"; then
                        read_ok=$((read_ok + 1))
                    else
                        fail "$flavour: $(basename "$packed"), $step bytes at a time: $(head -2 "$work/err")"
                    fi
                done
            done
        done
        pass "$flavour: $made streams from the brotli tool, at qualities 0, 4, 5, 9 and 11, with windows of 1 KiB and 16 MiB and from a pipe, read back in $read_ok ways"

        # A window larger than it's given.
        "$reader" "$theirs/mixed.w24" "$work/back" 100000 1048576 >"$work/err" 2>&1
        check "$flavour: a stream with a window of 16 MiB is refused with 1 MiB, saying what to write" grep -q 'needs a window of 16777216 bytes, more than the 1048576 it.s allowed: `window: 16777216` takes it' "$work/err"
        "$reader" "$theirs/mixed.w10" "$work/back" 100000 1024 2>"$work/err"
        check "$flavour: and one with 1 KiB is read with that" cmp -s "$work/back" "$work/in/mixed"
    done
fi

# `.static` serving a `.br` beside a file, read back by `fetch.unbrotli()` in the program, and here by curl.
if [ "$tool" = yes ]; then
    site=$work/site
    mkdir -p "$site"
    for _ in 1 2 3 4 5 6 7 8; do cat lib/*.slop; done >"$site/app.js"
    brotli -q 11 -c "$site/app.js" >"$site/app.js.br"
    echo "plain text" >"$site/other.txt"
    build/sloppy build --sanitize -o "$work/http" tests/brotli/http.slop || exit 1
    "$work/http" "$site" >"$work/http.out" 2>"$work/http.err" &
    pid=$!
    clean_up() {
        kill -KILL "$pid" 2>/dev/null
        wait 2>/dev/null
    }
    trap clean_up EXIT
    port=
    for _ in $(seq 1 3000); do
        port=$(sed -n 's/^port //p' "$work/http.out")
        [ -n "$port" ] && break
        sleep 0.01
    done
    if [ -z "$port" ]; then
        fail "the server didn't start"
        head -20 "$work/http.err" "$work/http.out"
    else
        is "fetch.unbrotli reads the .br that .static sends" "fetch.unbrotli /app.js: 200 br true
fetch.unbrotli /other.txt: 200 - plain text" "$(grep '^fetch.unbrotli /' "$work/http.out")"
        check "and holds to maxBody" grep -q "^fetch.unbrotli over maxBody: 127.0.0.1 sent a body of more than 1000 bytes" "$work/http.out"
        if curl -V | grep -qi 'brotli'; then
            curl -sS --max-time 30 --compressed -H 'Accept-Encoding: br' -o "$work/body" "http://127.0.0.1:$port/app.js"
            check "curl reads it too" cmp -s "$work/body" "$site/app.js"
        else
            skip "curl reading it: this curl has no brotli"
        fi
        # A 304 says no length, as RFC 9110 8.6 would have one be the length of what it stands for.
        tag=$(curl -sS --max-time 30 -D - -o /dev/null "http://127.0.0.1:$port/other.txt" | tr -d '\r' | sed -n 's/^ETag: //p')
        curl -sS --max-time 30 -D "$work/kept.head" -o /dev/null -H "If-None-Match: $tag" "http://127.0.0.1:$port/other.txt"
        is "a file the client has already is a 304" "HTTP/1.1 304 Not Modified" "$(head -1 "$work/kept.head" | tr -d '\r')"
        check "with no Content-Length" sh -c "! grep -qi '^content-length' '$work/kept.head'"
    fi
    kill -TERM "$pid" 2>/dev/null
    wait "$pid"
    is "the server stops cleanly" 0 $?
    check "with nothing from the sanitizers" quiet "$work/http.err"
    trap - EXIT
fi

# What a program carries: a plain server none of it, and `fetch.unbrotli` without `import std/brotli` says what to import.
build/sloppy emit-c tests/image/plain.slop >"$work/plain.c" 2>"$work/err"
check "a plain server has no brotli in it" sh -c "[ -s '$work/plain.c' ] && ! grep -qi 'brotli' '$work/plain.c'"
printf 'import std/fetch\n\nfn main() {\n  let _ = fetch.unbrotli()\n}\n' >"$work/unimported.slop"
check "fetch.unbrotli without import brotli says to import it" sh -c "build/sloppy check '$work/unimported.slop' 2>&1 | grep -q 'help: \`fetch.unbrotli\` comes with \`import std/brotli\`.'"
# One that only decodes compiles brotli's decoder and its dictionary, in a cache of its own.
printf 'import std/brotli\n\nfn main(args: List<string>) {\n  print("${brotli.decompress(Bytes(args.first() ?? ""), maxBytes: 100).isErr()}")\n}\n' >"$work/decodes.slop"
XDG_CACHE_HOME=$work/cache build/sloppy build -o "$work/decodes" "$work/decodes.slop" >"$work/err" 2>&1 || fail "decodes doesn't build: $(head -3 "$work/err")"
# A strict build compiles none of it, and links the kit's.
if [ "${SLOPPY_BACKEND:-}" = c ]; then
    check "a program that decodes has brotli's decoder" sh -c "nm '$work/decodes' | grep -q ' BrotliDecoderDecompressStream\$' && [ -n \"\$(find '$work/cache' -name 'dictionary_gz.o')\" ]"
else
    check "a program that decodes has brotli's decoder" sh -c "nm '$work/decodes' | grep -q ' BrotliDecoderDecompressStream\$'"
fi
is "and works" "true" "$("$work/decodes" 2>&1)"
# The fuzzing below is of brotli's C, which the C path writes out with its dictionary: a strict build writes none.
[ "${SLOPPY_BACKEND:-}" = c ] || SLOPPY_BACKEND=c XDG_CACHE_HOME=$work/cache build/sloppy build -o "$work/decodes-c" "$work/decodes.slop" >/dev/null 2>&1
dictionary_c=$(find "$work/cache" -path '*brotli/dictionary_gz.c' | head -1)

# The decoder on its own, fuzzed, with the dictionary as the compiler writes it.
cc=${CC:-clang}
command -v "$cc" >/dev/null || cc=cc
b=lib/brotli
if [ "$tool" = no ]; then
    skip "fuzzing: there's no brotli tool here to make its seeds"
elif [ -z "$dictionary_c" ]; then
    fail "fuzzing: the compiler wrote no dictionary_gz.c"
elif $cc -O1 -g -w -std=gnu11 -D_GNU_SOURCE -fsanitize=address,undefined -fno-sanitize-recover=undefined -pthread -Ilib -Iruntime -I$b/include -DBROTLI_EXTERNAL_DICTIONARY_DATA \
    tests/brotli/fuzz.c lib/sl_brotli.c lib/sl_gzip.c runtime/sloppy.c "$dictionary_c" $b/common/*.c $b/dec/*.c -lm -o "$work/fuzz" 2>"$work/fuzz.err"; then
    # Seeds small enough that a round is quick: text, a run, what won't compress and all three, at three qualities and the smallest window.
    seeds=$work/seeds
    mkdir -p "$seeds"
    head -c 20000 "$work/in/lines" >"$seeds/text"
    { head -c 5000 "$work/in/lines"; head -c 2000 "$work/in/random"; head -c 5000 /dev/zero; head -c 5000 "$work/in/lines"; } >"$seeds/mixed"
    for q in 1 5 11; do
        brotli -q "$q" -c "$seeds/text" >"$seeds/text.q$q.br"
        brotli -q "$q" -c "$seeds/mixed" >"$seeds/mixed.q$q.br"
    done
    brotli -q 9 -w 10 -c "$seeds/mixed" >"$seeds/mixed.w10.br"
    printf 'hello' | brotli -c >"$seeds/hello.br"
    if "$work/fuzz" "${SLOPPY_BROTLI_FUZZ:-10000}" "$seeds"/*.br "$s/mib.br" "$theirs/empty.piped" >"$work/fuzz.out" 2>&1; then
        pass "fuzzed: $(cat "$work/fuzz.out")"
    else
        fail "the decoder, fuzzed"
        tail -30 "$work/fuzz.out"
    fi
else
    fail "the fuzzer doesn't build: $(head -5 "$work/fuzz.err")"
fi
rm -rf "$work/cache"

finish_tests
