#!/usr/bin/env bash
# `import std/zstd`: the tests in tests/zstd/zstd.slop, under ASan and UBSan with leak checks and then in `--release`, as ASan goes around the free lists. Then the
# `zstd` tool's frames read here and ours read there, `.tar.zst` both ways, `http.zstd()` read back by `fetch.unzstd()` and by curl, how much of the encoder each
# kind of program gets, and the decoder fuzzed under ASan. SLOPPY_ZSTD_FUZZ sets how many rounds the fuzzing has.
# The parts go at once, each in files of its own: one after another the step took 73 s in a loaded suite, and this
# way it's as long as its longest part, the fuzzing. A part counts its failures into a file of its name and folds
# them in at the end, as `fail` in a subshell can't reach this shell's count.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/zstd
rm -rf "$work"
mkdir -p "$work/in"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="zstd"
. tests/lib.sh
quiet() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$1"; }

# Everything this step starts is remembered in one file, the parts as well as this script, for the trap to
# answer for on any way out. A pid in it may already be gone, which the kill doesn't mind.
: >"$work/started"
clean_up() {
    local pid
    for pid in $(cat "$work/started"); do kill -KILL "$pid" 2>/dev/null; done
}
trap clean_up EXIT

# What to pack: nothing, a byte, text, what won't compress, a long run, and all of them one after another, which is over a megabyte.
printf '' >"$work/in/empty"
printf 'x' >"$work/in/one"
for n in $(seq 1 30000); do echo "line $n of a file that compresses well, $((n * 7919 % 1000))"; done >"$work/in/lines"
head -c 300000 /dev/urandom >"$work/in/random"
head -c 500000 /dev/zero >"$work/in/zeros"
cat "$work/in/lines" "$work/in/random" "$work/in/zeros" "$work/in/lines" >"$work/in/mixed"

# A part runs in a subshell beside the others, so `fail` in it can't reach this shell's count. A part that ends
# normally writes what it counted to a file of its name; a part that ends any other way — by `exit`, or by a
# signal — writes nothing, and `fold_parts` says it by its exit code, after waiting for every part, so none is
# left running. A part's last command's status is nothing: the checks all say what they found.
mkdir -p "$work/fails"
parts=()
part_pids=()
run_part() { # a name for its files and its failure count, then what to run
    local name=$1
    shift
    if ! declare -F "$1" >/dev/null; then fail "$name: there's no part of that name"; return; fi
    parts+=("$name")
    (
        "$@"
        echo "$failures" >"$work/fails/$name"
    ) &
    part_pids+=($!)
    echo "$!" >>"$work/started"
}
fold_parts() { # waits for every part, and counts here what each one wrote it had counted
    local i code counted
    for i in "${!parts[@]}"; do
        wait "${part_pids[$i]}"
        code=$?
        if [ "$code" -ne 0 ]; then
            fail "${parts[$i]}: the part ended with exit code $code"
            continue
        fi
        counted=$(cat "$work/fails/${parts[$i]}" 2>/dev/null)
        failures=$((failures + ${counted:-0}))
    done
}

zstd_flavour() { # sanitize or release: the tests in zstd.slop, then the tool's frames read here and ours read there
    local flavour=$1
    local tool=$work/tool-$flavour theirs=$work/theirs-$flavour
    build/sloppy test "--$flavour" tests/zstd/zstd.slop >"$work/$flavour.out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/$flavour.out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/$flavour.out"; then
        pass "$flavour: $(tail -1 "$work/$flavour.out")"
    else
        fail "$flavour: the tests, with exit code $code"
        grep -v '^ok \|levels are 1 to 22' "$work/$flavour.out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
    if ! command -v zstd >/dev/null; then
        skip "$flavour: the zstd tool in both directions: there's no zstd here"
        return
    fi
    build/sloppy build "--$flavour" -o "$tool" tests/zstd/tool.slop || exit 1

    # Theirs, read here: all at once, and 1, 1000 and 100000 bytes at a time. With no size in the frame from a pipe, with no checksum, and at the ultra levels.
    mkdir -p "$theirs"
    read_ok=0
    made=0
    for original in "$work"/in/*; do
        name=$(basename "$original")
        zstd -q -1 -c "$original" >"$theirs/$name.1"
        zstd -q -19 -c "$original" >"$theirs/$name.19"
        zstd -q --ultra -22 -c "$original" >"$theirs/$name.22"
        zstd -q -3 --no-check -c <"$original" >"$theirs/$name.piped"
        cat "$theirs/$name.1" "$theirs/$name.piped" >"$theirs/$name.two"
        cat "$original" "$original" >"$theirs/$name.twice"
        for packed in "$theirs/$name".*; do
            [ "${packed##*.}" = twice ] && continue
            want=$original
            [ "${packed##*.}" = two ] && want=$theirs/$name.twice
            made=$((made + 1))
            for step in 0 1 1000 100000; do
                [ "$step" = 1 ] && [ "$(stat -c %s "$packed")" -gt 50000 ] && continue # a byte at a time through the big ones is slow under the sanitizers and shows nothing more
                if "$tool" decompress "$packed" "$work/$flavour.back" "$step" 8388608 2>"$work/$flavour.err" && cmp -s "$work/$flavour.back" "$want" && quiet "$work/$flavour.err"; then
                    read_ok=$((read_ok + 1))
                else
                    fail "$flavour: $(basename "$packed"), $step bytes at a time: $(head -2 "$work/$flavour.err")"
                fi
            done
        done
    done
    pass "$flavour: $made frames from the zstd tool, at levels 1, 3, 19 and 22, from a pipe, without a checksum and two at a time, read back in $read_ok ways"

    # Ours, read there: all at once at three levels, a frame per piece, and one frame with a window kept.
    for original in "$work"/in/*; do
        name=$(basename "$original")
        for how in "1 0 0" "3 0 0" "19 0 0" "3 70000 0" "1 1000 0" "3 70000 1048576"; do
            read -r level step window <<<"$how"
            "$tool" compress "$original" "$work/$flavour.packed" "$level" "$step" "$window" 2>"$work/$flavour.err" || fail "$flavour: compressing $name: $(head -2 "$work/$flavour.err")"
            if zstd -q -t "$work/$flavour.packed" && zstd -q -dc "$work/$flavour.packed" | cmp -s - "$original"; then
                pass "$flavour: the zstd tool reads our $name, at level $level, ${step} at a time, with a window of $window"
            else
                fail "$flavour: the zstd tool reads our $name, at level $level, ${step} at a time, with a window of $window"
            fi
        done
    done
    "$tool" compress "$work/in/lines" "$work/$flavour.packed" 3 0 0
    check "$flavour: what compresses does, to under a tenth" [ "$(($(stat -c %s "$work/$flavour.packed") * 10))" -lt "$(stat -c %s "$work/in/lines")" ]

    # A window larger than it's given: from a pipe, `--long=27` keeps 128 MiB.
    zstd -q --long=27 -c <"$work/in/mixed" >"$work/$flavour.long"
    "$tool" decompress "$work/$flavour.long" "$work/$flavour.back" 100000 8388608 >"$work/$flavour.err" 2>&1
    check "$flavour: a frame with a window of 128 MiB is refused with 8 MiB, saying what to write" grep -q 'needs a window of 134217728 bytes, more than the 8388608 it.s allowed: `window: 134217728` takes it' "$work/$flavour.err"
    "$tool" decompress "$work/$flavour.long" "$work/$flavour.back" 100000 134217728 2>"$work/$flavour.err"
    check "$flavour: and read with that" cmp -s "$work/$flavour.back" "$work/in/mixed"
    "$tool" decompress "$work/$flavour.long" "$work/$flavour.back" 0 0 2>"$work/$flavour.err"
    check "$flavour: and all at once, as all of it is held anyway" cmp -s "$work/$flavour.back" "$work/in/mixed"

    # All at once, in 400 MB of address space, which the sanitizers can't run in, and with the stack's limit at 8 MiB, as a larger one that isn't unlimited is
    # set aside for each thread: frames that ask for windows of 2 GiB and 128 MiB are read with nothing set aside for them, ten bytes with `maxBytes: 100`, and
    # what --long=27 and --ultra -22 --long=31 make from a pipe with `maxBytes` its size.
    if [ "$flavour" = release ]; then
        printf '\x28\xb5\x2f\xfd\x00\xa8\x09\x00\x00\x78' >"$work/$flavour.2g"
        (ulimit -s 8192 && ulimit -v 400000 && "$tool" decompress "$work/$flavour.2g" "$work/$flavour.back" 0 0 100) >"$work/$flavour.err" 2>&1
        is "$flavour: a frame that asks for a 2 GiB window is read in 400 MB" x "$(cat "$work/$flavour.back" "$work/$flavour.err" 2>&1)"
        size=$(stat -c %s "$work/in/mixed")
        zstd -q --ultra -22 --long=31 -c <"$work/in/mixed" >"$work/$flavour.long31"
        for made in "long --long=27" "long31 --ultra -22 --long=31"; do
            read -r long how <<<"$made"
            rm -f "$work/$flavour.back"
            (ulimit -s 8192 && ulimit -v 400000 && "$tool" decompress "$work/$flavour.$long" "$work/$flavour.back" 0 0 "$size") >"$work/$flavour.err" 2>&1
            check "$flavour: what zstd $how makes from a pipe is read in 400 MB, with \`maxBytes\` its size" cmp -s "$work/$flavour.back" "$work/in/mixed"
            "$tool" decompress "$work/$flavour.$long" "$work/$flavour.back" 0 0 "$((size - 1))" >"$work/$flavour.err" 2>&1
            check "$flavour: and is too large for a byte less" grep -q 'it comes to more than' "$work/$flavour.err"
        done
    fi
}

part_tar() {
    if command -v zstd >/dev/null && tar --version >/dev/null 2>&1; then
        # `.tar.zst`: theirs read here, with the window a pipe gives at `--long=27` too, and ours read there.
        mkdir -p "$work/tree"
        cp "$work/in/lines" "$work/in/random" "$work/in/empty" "$work/tree/"
        tar -C "$work/tree" -cf - empty lines random | zstd -q -19 -o "$work/theirs.tar.zst"
        tar -C "$work/tree" -cf - empty lines random | zstd -q --long=27 >"$work/long.tar.zst"
        build/sloppy build --sanitize -o "$work/tar" tests/zstd/tar.slop || exit 1
        want="0 empty
$(stat -c %s "$work/in/lines") lines
300000 random"
        is "a .tar.zst from tar and the zstd tool" "$want" "$("$work/tar" list "$work/theirs.tar.zst" 8388608 2>&1)"
        is "one that needs a larger window says so" "its zstd is wrong: a frame in it needs a window of 134217728 bytes, more than the 8388608 it's allowed: \`window: 134217728\` takes it" "$("$work/tar" list "$work/long.tar.zst" 8388608 2>&1)"
        is "and is read with it" "$want" "$("$work/tar" list "$work/long.tar.zst" 134217728 2>&1)"
        "$work/tar" make "$work/ours.tar.zst" "$work/tree" 2>"$work/tar.err" || fail "making a .tar.zst: $(head -2 "$work/tar.err")"
        is "ours, which tar and the zstd tool read" "empty lines random" "$(zstd -q -dc "$work/ours.tar.zst" | tar -tf - | tr '\n' ' ' | sed 's/ $//')"
        is "and so does this" "$want" "$("$work/tar" list "$work/ours.tar.zst" 8388608 2>&1)"
        mkdir -p "$work/back-tree"
        zstd -q -dc "$work/ours.tar.zst" | tar -C "$work/back-tree" -xf -
        check "and what tar unpacks is what went in" cmp -s "$work/back-tree/random" "$work/in/random"
        # Without `import std/zstd`, a tar in zstd says what to import.
        printf 'import std/tar\n\nfn main(args: List<string>) {\n  let r = tar.open(args[0]).expect("opening")\n  match r.next() {\n    Ok(_) => print("read")\n    Err(e) => print("${e}")\n  }\n}\n' >"$work/plain_tar.slop"
        build/sloppy build -o "$work/plain_tar" "$work/plain_tar.slop" || exit 1
        is "a program without zstd says to import it" "it's in zstd, which a program reads with \`import std/zstd\`" "$("$work/plain_tar" "$work/theirs.tar.zst" 2>&1)"
    else
        skip ".tar.zst: there's no zstd or tar here"
    fi
}

# `http.zstd()`, a frame per 64 KiB of a JSON array, read back by `fetch.unzstd()` in the program, and here by the zstd tool and curl.
part_http() {
    build/sloppy build --sanitize -o "$work/http" tests/zstd/http.slop || exit 1
    "$work/http" >"$work/http.out" 2>"$work/http.err" &
    pid=$!
    echo "$pid" >>"$work/started"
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
        is "fetch.unzstd reads http.zstd" "fetch.unzstd /rows?n=40000: 200 true
fetch.unzstd /level?n=40000: 200 true
fetch.unzstd /rows?n=3: 200 true" "$(grep '^fetch.unzstd /' "$work/http.out")"
        check "and holds to maxBody" grep -q "^fetch.unzstd over maxBody: 127.0.0.1 sent a body of more than 1000 bytes" "$work/http.out"
        url="http://127.0.0.1:$port"
        curl -sS --max-time 30 -o "$work/plain" "$url/rows?n=40000"
        curl -sS --max-time 30 -D "$work/head" -o "$work/body" -H 'Accept-Encoding: zstd, gzip' "$url/rows?n=40000"
        is "zstd when it's asked for first" zstd "$(tr -d '\r' <"$work/head" | sed -n 's/^content-encoding: //Ip')"
        if command -v zstd >/dev/null; then
            frames=$(zstd -lv "$work/body" 2>&1 | sed -n 's/^# Zstandard Frames: //p')
            check "as many frames, $frames, one per 64 KiB" [ "${frames:-0}" -gt 20 ]
            check "which the zstd tool reads" sh -c "zstd -q -dc '$work/body' | cmp -s - '$work/plain'"
            check "much smaller: $(wc -c <"$work/body") from $(wc -c <"$work/plain")" [ "$(($(wc -c <"$work/body") * 10))" -lt "$(wc -c <"$work/plain")" ]
        fi
        curl -sS --max-time 30 -D "$work/head" -o "$work/body" -H 'Accept-Encoding: gzip;q=1, zstd;q=0.5' "$url/rows?n=40000"
        is "gzip when that's preferred" gzip "$(tr -d '\r' <"$work/head" | sed -n 's/^content-encoding: //Ip')"
        if curl -V | grep -qi 'zstd'; then
            curl -sS --max-time 30 --compressed -H 'Accept-Encoding: zstd' -o "$work/body" "$url/level?n=40000"
            check "curl reads a response of many frames, at level 19 too" cmp -s "$work/body" "$work/plain"
        else
            skip "curl reading it: this curl has no zstd"
        fi
    fi
    kill -TERM "$pid" 2>/dev/null
    wait "$pid"
    is "the server stops cleanly" 0 $?
    check "with nothing from the sanitizers" quiet "$work/http.err"
    trap - EXIT
}

# How much of the encoder each program gets. A debug build links every object it's given, so what's in it is what was built for it.
part_sizes() {
    program() { # name, then its body after `import std/zstd`
        printf 'import std/zstd\n\n%s\n' "$2" >"$work/$1.slop"
        build/sloppy build -o "$work/$1" "$work/$1.slop" >"$work/$1.err" 2>&1 || fail "$1 doesn't build: $(head -3 "$work/$1.err")"
    }
    has() { nm "$work/$1" 2>/dev/null | grep -q " $2\$"; }
    program decodes 'fn main(args: List<string>) {
  print("${zstd.decompress(Bytes(args.first() ?? ""), maxBytes: 100).isErr()}")
}'
    program level3 'fn main() {
  print("${zstd.compress(Bytes("hi"), level: 3).length}")
}'
    program defaults 'fn main() {
  let c = zstd.compressor()
  print("${zstd.compress(Bytes("hi")).length + c.add(Bytes("hi")).length + c.finish().length}")
}'
    program level9 'fn main() {
  print("${zstd.compress(Bytes("hi"), level: 9).length}")
}'
    program asked 'fn main(args: List<string>) {
  print("${zstd.compress(Bytes("hi"), level: args.length + 1).length}")
}'
    program wrapped 'fn pack(data: Bytes, level: int): Bytes { return zstd.compress(data, level: level) }
fn main() {
  print("${pack(Bytes("hi"), 2).length}")
}'
    program constant 'let LEVEL = 4
fn main() {
  print("${zstd.compressor(level: LEVEL, window: Some(1 << 20)).finish().length}")
}'
    program valued 'fn main() {
  let f = zstd.compress
  print("${f(Bytes("hi"), 3).length}")
}'
    printf 'import std/http\nimport std/zstd\n\nfn main(): Result<void> {\n  return http.api().jsonArray<Item = int>("/", (_, out) => Ok(), encodings: [http.zstd()]).app.listen("127.0.0.1", 0)\n}\n' >"$work/served.slop"
    build/sloppy build -o "$work/served" "$work/served.slop" >"$work/served.err" 2>&1 || fail "served doesn't build: $(head -3 "$work/served.err")"
    sed 's/http.zstd()/http.zstd(level: 19)/' "$work/served.slop" >"$work/served19.slop"
    build/sloppy build -o "$work/served19" "$work/served19.slop" >"$work/served19.err" 2>&1 || fail "served19 doesn't build: $(head -3 "$work/served19.err")"

    carried build/sloppy "$work/decodes.slop" "$work/decodes.carries"
    check "a program that only decodes has no encoder" sh -c "grep -q sl_zstd_decompress '$work/decodes.carries' && ! grep -q sl_zstd_enc_ '$work/decodes.carries'"
    check "nor links one" sh -c "nm '$work/decodes' | grep -q ' ZSTD_decompressStream\$' && ! nm '$work/decodes' | grep -q ' ZSTD_compress2\$'"
    for name in level3 defaults wrapped constant valued asked level9 served served19; do
        case $name in level3 | defaults | constant | served) all=no ;; *) all=yes ;; esac
        built=no
        has "$name" ZSTD_compressBlock_btultra && has "$name" ZSTD_compressBlock_greedy && built=yes
        if has "$name" ZSTD_compress2 && [ "$built" = "$all" ] && { [ "$all" = yes ] || ! has "$name" ZSTD_compressBlock_greedy; }; then
            pass "$name: every level built: $all"
        else
            fail "$name: every level built should be $all"
        fi
    done
    # goes with the C path: one that only decodes compiles none of the encoder, in a cache of its own. A strict build compiles none of zstd: it links what it reaches
    # of the kit's archive, which "nor links one" checks.
    if [ "${SLOPPY_BACKEND:-}" = c ]; then
        XDG_CACHE_HOME=$work/cache build/sloppy build -o "$work/decodes-fresh" "$work/decodes.slop" >/dev/null 2>&1
        check "and doesn't compile it" sh -c "[ -n \"\$(find '$work/cache' -name 'zstd_decompress.o')\" ] && [ -z \"\$(find '$work/cache' -path '*zstd/compress*' -name '*.o')\" ] && [ -z \"\$(find '$work/cache' -name 'sl_zstd_enc.o')\" ]"
        rm -rf "$work/cache"
    fi
    # A program that doesn't import it has none of it, and `http.zstd` without it says what to import.
    carried build/sloppy tests/image/plain.slop "$work/plain.carries"
    check "a plain server has no zstd in it" sh -c "[ -s '$work/plain.carries' ] && ! grep -qi 'zstd' '$work/plain.carries'"
    printf 'import std/http\n\nfn main() {\n  let _ = http.zstd()\n}\n' >"$work/unimported.slop"
    check "http.zstd without import zstd says to import it" sh -c "build/sloppy check '$work/unimported.slop' 2>&1 | grep -q 'help: \`http.zstd\` comes with \`import std/zstd\`.'"
}

# The decoder on its own, fuzzed. The build of the vendored zstd under the sanitizers is the slowest thing here
# after the fuzzing itself, so it runs beside the rest rather than after it.
part_fuzz() {
    cc=${CC:-clang}
    command -v "$cc" >/dev/null || cc=cc
    z=lib/zstd
    printf 'int main(void) { return 0; }\n' >"$work/probe.c"
    if ! $cc -fsanitize=address,undefined "$work/probe.c" -o "$work/probe" 2>/dev/null; then
        skip "the decoder, fuzzed: $cc here has no AddressSanitizer, as on Alpine"
    elif $cc -O1 -g -w -std=gnu11 -D_GNU_SOURCE -fsanitize=address,undefined -fno-sanitize-recover=undefined -pthread -Ilib -Iruntime \
        -DZSTD_DISABLE_ASM -DDYNAMIC_BMI2=0 -DHUF_FORCE_DECOMPRESS_X1 -DZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT -DZSTD_STRIP_ERROR_STRINGS -DZSTD_LEGACY_SUPPORT=0 -DZSTD_NO_TRACE \
        tests/zstd/fuzz.c lib/sl_zstd.c runtime/sloppy.c $z/common/*.c $z/decompress/*.c $z/compress/*.c -lm -o "$work/fuzz" 2>"$work/fuzz.err"; then
        if "$work/fuzz" "${SLOPPY_ZSTD_FUZZ:-10000}" >"$work/fuzz.out" 2>&1; then pass "fuzzed: $(cat "$work/fuzz.out")"; else
            fail "the decoder, fuzzed"
            tail -30 "$work/fuzz.out"
        fi
    else
        fail "the fuzzer doesn't build: $(head -5 "$work/fuzz.err")"
    fi
}

# The parts go at once. Each works in files of its own — the two flavours pack and unpack in files named for
# them, where one script-wide name would be written by both — and everything else they share is read-only:
# what's in `$work/in`. The flavours' `build/sloppy` calls beside each other's and the other parts' share the XDG
# cache, which `compilers_can_share_a_cache` covers with eight filling an empty one together. Nothing here
# measures time — the checks are on bytes, exit codes and what the symbols say — so the parts beside each other,
# each with a core of its own at nice 19, can't make one lie.
run_part flavour-sanitize zstd_flavour sanitize
run_part flavour-release zstd_flavour release
run_part tar part_tar
run_part http part_http
run_part sizes part_sizes
run_part fuzz part_fuzz

fold_parts
finish_tests
