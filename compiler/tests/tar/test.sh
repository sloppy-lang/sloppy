#!/usr/bin/env bash
# `import std/tar`, and `gzip.decompressor` under it: the tests in tests/tar/tar.slop, GNU `tar`, `bsdtar` and `python3` in both directions, tars made to do harm
# (hostile.py says what's in each), cuts and changed bytes of good ones, and 9 GiB entries both ways through a pipe. Under ASan and UBSan with leak checks, and
# then in `--release`, as ASan goes around the free lists. Everything is unpacked under build/tar, and what's outside its jails is looked at after.
#
# The 9 GiB entries run only in `--release`: under the sanitizers they'd take minutes. `TAR_BIG=0` leaves them out, and SLOPPY_TAR_FLAVOURS=sanitize is one build
# only, both for a mutation run. TAR_FUZZ is how many times each archive is cut and changed.
set -u
guard_seconds=1200
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
others=true
for tool in python3 gzip; do
    command -v "$tool" >/dev/null && continue
    others=false
    skip "everything but the tests in tar.slop: there's no $tool here"
done
if ! tar --version 2>/dev/null | grep -q 'GNU tar'; then
    others=false
    skip "everything but the tests in tar.slop: \`tar\` here isn't GNU tar"
fi
work=$PWD/build/tar
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
export TAR_WORK=$work/unit
umask 022
test_area="tar"
leading_out() { # the links under a jail that end up outside their own `target`, wherever they say they go
    find "$1" -type l ! -name pre | while read -r link; do
        case $(realpath -m "$link") in "${link%%/target/*}/target"*) ;; *) echo "$link" ;; esac
    done
}
quiet() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$1"; }

# A tree to pack: sizes around a block, names that aren't ASCII, a path too long for one header field, a mode, a time, a link and a second name for a file.
tree=$work/tree
long=deep/$(printf 'a-directory-with-a-long-name-%s/' 1 2 3 4 5)
mkdir -p "$tree/docs/blåbær" "$tree/bin" "$tree/$long" "$tree/nothing"
printf '' >"$tree/empty"
printf 'x' >"$tree/one"
head -c 512 /dev/urandom >"$tree/exactly-a-block.bin"
head -c 1500001 /dev/urandom >"$tree/random.bin"
for n in $(seq 1 20000); do echo "line $n of a file that compresses well"; done >"$tree/docs/lines.txt"
echo 'æøå' >"$tree/docs/blåbær/日本語.txt"
printf '#!/bin/sh\necho ran\n' >"$tree/bin/run"
chmod 755 "$tree/bin/run"
echo deep >"$tree/${long}file-at-the-bottom.txt"
touch -d '2021-03-04 05:06:08 UTC' "$tree/one"
ln -s docs/lines.txt "$tree/link"
ln "$tree/one" "$tree/one-again"
# Directories get the time they're unpacked at, so only what's in them is compared.
same() { diff -r --no-dereference "$1" "$2" >"$work/diff" 2>&1; }

for flavour in ${SLOPPY_TAR_FLAVOURS:-sanitize release}; do
    mkdir -p "$TAR_WORK"
    build/sloppy test "--$flavour" tests/tar/tar.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: the tests, with exit code $code"
        grep -v '^ok \|^<tar>.*panic' "$work/out" | sed 's/^/  | /' | head -40
    fi
    $others || continue
    tool=$work/tool-$flavour
    build/sloppy build "--$flavour" -o "$tool" tests/tar/tool.slop || exit 1

    # Theirs, read here.
    theirs=$work/theirs-$flavour
    mkdir -p "$theirs"
    for format in gnu oldgnu pax ustar; do tar -cf "$theirs/gnu-tar-$format.tar" --format=$format -C "$tree" .; done
    tar -czf "$theirs/gnu-tar.tar.gz" -C "$tree" .
    python3 -I tests/tar/theirs.py "$tree" "$theirs"
    if command -v bsdtar >/dev/null; then
        bsdtar -cf "$theirs/bsdtar-pax.tar" -C "$tree" .
        bsdtar -cf "$theirs/bsdtar-ustar.tar" --format ustar -C "$tree" .
        bsdtar -cf "$theirs/bsdtar-gnu.tar" --format gnutar -C "$tree" .
        bsdtar -czf "$theirs/bsdtar.tar.gz" -C "$tree" .
    else
        skip "$flavour: there's no bsdtar here"
    fi
    for archive in "$theirs"/*.tar "$theirs"/*.tar.gz; do
        name=$(basename "$archive")
        rm -rf "$work/back"
        said=$("$tool" extract "$archive" "$work/back" create 2>"$work/err")
        code=$?
        if [ "$code" -eq 0 ] && same "$tree" "$work/back" && quiet "$work/err" && [ "$(stat -c %h "$work/back/one-again")" = 2 ]; then
            pass "$flavour: $name is read, and unpacks to what went in: $said"
        else
            fail "$flavour: $name, with exit code $code: $said"
            head -5 "$work/diff" "$work/err"
        fi
    done
    is "$flavour: a file gets its time, to the second" "$(stat -c %Y "$tree/one")" "$(stat -c %Y "$work/back/one")"
    is "$flavour: and its mode" 755 "$(stat -c %a "$work/back/bin/run")"
    is "$flavour: what's listed is what tar lists" "$(tar -tf "$theirs/gnu-tar-pax.tar" | sort)" "$("$tool" list "$theirs/gnu-tar-pax.tar" | cut -d' ' -f5- | sed 's/ -> .*//' | sort)"

    # Ours, read there.
    for ours in "$work/ours-$flavour.tar" "$work/ours-$flavour.tar.gz"; do
        which=$flavour:$(basename "$ours" | sed "s/ours-$flavour//")
        "$tool" make "$ours" "$tree" 2>"$work/err" || fail "$which: making one"
        check "$which: making one upset no sanitizer" quiet "$work/err"
        rm -rf "$work/back" && mkdir "$work/back"
        tar -xf "$ours" -C "$work/back" 2>"$work/err"
        is "$which: GNU tar unpacks ours and has nothing to say" "0 " "$? $(cat "$work/err")"
        is "$which: with the other name for a file" 2 "$(stat -c %h "$work/back/one-again")"
        check "$which: and it's what went in" same "$tree" "$work/back"
        is "$which: with its time" "$(stat -c %Y "$tree/one")" "$(stat -c %Y "$work/back/one")"
        is "$which: and its mode" 755 "$(stat -c %a "$work/back/bin/run")"
        is "$which: Python's tarfile reads ours" same "$(python3 -I tests/tar/theirs.py --check "$ours" "$tree" 2>&1 | tail -1)"
        if command -v bsdtar >/dev/null; then
            rm -rf "$work/back" && mkdir "$work/back"
            bsdtar -xf "$ours" -C "$work/back" 2>"$work/err"
            is "$which: bsdtar unpacks ours and has nothing to say" "0 " "$? $(cat "$work/err")"
            check "$which: and it's what went in" same "$tree" "$work/back"
        fi
        rm -rf "$work/back"
        "$tool" extract "$ours" "$work/back" create >/dev/null
        check "$which: and it reads its own" same "$tree" "$work/back"
    done
    is "$flavour: a tar is whole blocks" 0 "$(($(stat -c %s "$work/ours-$flavour.tar") % 512))"

    # Made to do harm. Each is unpacked in a jail of its own, where `target` is all there may be afterwards.
    hostile=$work/hostile-$flavour
    mkdir -p "$hostile/archives" "$hostile/absolute" "$hostile/outside"
    echo untouched >"$hostile/outside/canary"
    python3 -I tests/tar/hostile.py "$hostile/archives" "$hostile/absolute" || fail "$flavour: hostile.py"
    cases=0
    while IFS=$'\t' read -r file links setup limits says what; do
        cases=$((cases + 1))
        jail=$hostile/jail/$cases
        mkdir -p "$jail/target"
        [ "$setup" = link ] && ln -s ../../../outside "$jail/target/pre"
        [ "$setup" = file ] && echo kept >"$jail/target/kept.txt"
        [ "$limits" = - ] && limits=
        # shellcheck disable=SC2086
        said=$("$tool" extract "$hostile/archives/$file" "$jail/target" "$links" $limits 2>"$work/err" | tr -d '\0')
        case $said in
        "$says"*) quiet "$work/err" && pass "$flavour: $what: ${says:0:60}" || fail "$flavour: $what upset a sanitizer: $(head -3 "$work/err")" ;;
        *) fail "$flavour: $what: it said \`$said\`, not \`$says\`" ;;
        esac
        [ "$setup" = file ] && is "$flavour: and the file that was there is as it was" kept "$(cat "$jail/target/kept.txt")"
    done <"$hostile/archives/manifest.tsv"
    is "$flavour: nothing is beside any target" "" "$(find "$hostile/jail" -mindepth 2 -maxdepth 2 ! -name target)"
    is "$flavour: nothing is where the absolute names point" "" "$(ls -A "$hostile/absolute")"
    is "$flavour: nothing is in the directory the links point to" canary "$(ls -A "$hostile/outside")"
    is "$flavour: what was there is as it was" untouched "$(cat "$hostile/outside/canary")"
    is "$flavour: and has no other name" 1 "$(stat -c %h "$hostile/outside/canary")"
    is "$flavour: nothing unpacked is setuid, setgid or sticky" "" "$(find "$hostile/jail" -perm /7000)"
    is "$flavour: or writable by anyone else" "" "$(find "$hostile/jail" ! -type l -perm /022)"
    is "$flavour: and no link was made that leads out of its target" "" "$(leading_out "$hostile/jail")"
    # What listing some of them says, where `list` hands back names and links that unpacking would look at only after.
    while IFS=$'\t' read -r file says what; do
        said=$("$tool" list "$hostile/archives/$file" 2>"$work/err" | head -c 300 | tr -d '\0')
        case $said in
        "$says"*) quiet "$work/err" && pass "$flavour: listed, $what: ${says:0:60}" || fail "$flavour: listed, $what upset a sanitizer: $(head -3 "$work/err")" ;;
        *) fail "$flavour: listed, $what: it said \`${said:0:120}\`, not \`$says\`" ;;
        esac
    done <"$hostile/archives/listed.tsv"
    # And what it costs: the most memory held grows by little more than one name, however many names there are or however long, or however they're written. The
    # sanitizers hold on to what's freed and add to each allocation, so under them the bound is four times as much, which a name made into text a byte at a time
    # is still far over.
    most=8192
    [ "$flavour" = sanitize ] && most=32768
    grew() { [ "$(echo "$1" | sed -n 's/.*, grew \([0-9]*\) kB$/\1/p')" -lt "$most" ]; }
    said=$("$tool" memory "$hostile/archives/deep-allowed.tar" "$hostile/jail/memory/target")
    check "$flavour: 16,360 directories that names go through, unpacked in under $most kB: $said" grew "$said"
    said=$("$tool" memory "$hostile/archives/longnames.tar.gz" | sed 's/aaaa*/a…/')
    check "$flavour: 32 names of a megabyte, listed in under $most kB: $said" grew "$said"
    said=$("$tool" memory "$hostile/archives/latinnames.tar.gz")
    check "$flavour: and 32 that aren't UTF-8: $said" grew "$said"
    said=$("$tool" memory "$hostile/archives/latinlinks.tar.gz")
    check "$flavour: and 32 files with a link target of a megabyte that isn't UTF-8: $said" grew "$said"
    # Four million pieces, each allocated, are more than the sanitizers' bookkeeping fits in that, so this one is in `--release` only.
    if [ "$flavour" = release ]; then
        said=$("$tool" memory-pieces 1 3 "$hostile/archives/onelong.tar")
        check "$flavour: a name of a megabyte arriving a byte at a time, with three empty pieces before each: $said" grew "$said"
    fi

    # Cut and changed. Nothing may panic, and nothing may be written outside `inner`.
    fuzzing=$work/fuzz-$flavour
    mkdir -p "$fuzzing/jail/inner"
    echo untouched >"$fuzzing/canary"
    count=${TAR_FUZZ:-300}
    tar -cf "$fuzzing/small.tar" --format=pax -C "$tree" bin link one one-again nothing "${long}file-at-the-bottom.txt"
    tar -cf "$fuzzing/small-gnu.tar" --format=gnu -C "$tree" bin link one one-again nothing "${long}file-at-the-bottom.txt"
    gzip -c "$fuzzing/small.tar" >"$fuzzing/small.tar.gz"
    said=$(timeout -k 5 600 "$tool" fuzz 20261120 "$count" "$fuzzing" "$fuzzing/small.tar" "$fuzzing/small-gnu.tar" "$fuzzing/small.tar.gz" "$hostile/archives/plain.tar" "$hostile/archives/link-then-through.tar" "$hostile/archives/hard-then-write.tar" "$hostile/archives/pax-dotdot.tar" "$hostile/archives/gnu-long-dotdot.tar" 2>"$work/err")
    code=$?
    if [ "$code" -eq 0 ] && quiet "$work/err"; then pass "$flavour: $said"; else
        fail "$flavour: fuzzing, with exit code $code"
        head -20 "$work/err"
    fi
    is "$flavour: and nothing was written outside where it unpacked" "canary jail small-gnu.tar small.tar small.tar.gz" "$(ls -A "$fuzzing" | tr '\n' ' ' | sed 's/ $//')"
    is "$flavour: or beside it" inner "$(ls -A "$fuzzing/jail")"
done

# 9 GiB, which is past what a header's size holds, to and from another program as it runs. The memory is the most the process ever had.
if $others && [ "${TAR_BIG:-1}" = 1 ] && [ -x "$work/tool-release" ]; then
    tool=$work/tool-release
    small() { [ "$(echo "$1" | sed -n 's/.*peak \([0-9]*\) kB.*/\1/p')" -lt 65536 ]; }
    mkdir "$work/big"
    truncate -s 9G "$work/big/sparse.bin"
    echo after >"$work/big/z-after.txt"
    said=$("$tool" big-to 9 tar -tvf - | tr -s ' \n' ' ')
    check "9 GiB written in little memory: ${said##*exit}" small "$said"
    is "GNU tar lists it, and the entry after it" "9663676416 big.txt 6 after.txt exit 0" "$(echo "$said" | awk '{ print $3, $6, $9, $12, $13, $14 }' | tr -d ',')"
    said=$("$tool" big-to 9 python3 -I tests/tar/theirs.py --stream | tr '\n' ' ')
    is "and so does Python's tarfile" "big.txt 9663676416 after.txt 6 exit 0" "$(echo "${said%%, peak*}")"
    for format in gnu pax; do
        said=$("$tool" big-from tar -cf - --format=$format -C "$work/big" sparse.bin z-after.txt | tr '\n' ' ')
        is "GNU tar's 9 GiB entry in its $format format is read as it arrives, and the one after it" "sparse.bin 9663676416 9663676416 z-after.txt 6 6 exit 0" "${said%%, peak*}"
        check "in little memory: peak${said##*peak}" small "$said"
    done
    if command -v bsdtar >/dev/null; then
        said=$("$tool" big-to 9 bsdtar -tvf - | tr -s ' \n' ' ')
        is "bsdtar lists ours" "9663676416 big.txt 6 after.txt exit 0" "$(echo "$said" | awk '{ print $5, $9, $14, $18, $19, $20 }' | tr -d ',')"
        is "what bsdtar makes of a file with holes is said to be that" "Unsupported: \`sparse.bin\` uses a sparse file, which isn't read" "$("$tool" big-from bsdtar -cf - -C "$work/big" sparse.bin)"
    fi
    rm -rf "$work/big"
else
    skip "the 9 GiB entries: they're only run in --release, and not with TAR_BIG=0"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/tar: $failures"
    exit 1
fi
echo "ok tests/tar"
