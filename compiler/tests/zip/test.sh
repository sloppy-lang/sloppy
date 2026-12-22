#!/usr/bin/env bash
# `import std/zip`, and `import std/archive` under it: the tests in tests/zip/zip.slop, the system's `zip`, `unzip`, `bsdtar`, `python3` and `7z` in both directions, zips made
# to do harm (hostile.py says what's in each), cuts and bit flips of good ones, 5 GiB entries both ways, and `.download` on an HTTP server. Under ASan and UBSan with
# leak checks, and then in `--release`, as ASan goes around the free lists. Everything is unpacked under build/zip, and what's outside its jails is looked at after.
#
# The 5 GiB entries run only in `--release`: under the sanitizers they'd take minutes. `ZIP_BIG=0` leaves them out, and SLOPPY_ZIP_FLAVOURS=sanitize is one build
# only, both for a mutation run. ZIP_FUZZ is how many times each archive is cut and flipped.
set -u
guard_seconds=1200
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
others=true
for tool in zip unzip python3 curl; do
    command -v "$tool" >/dev/null && continue
    others=false
    skip "everything but the tests in zip.slop: there's no $tool here"
done
work=$PWD/build/zip
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
export ZIP_WORK=$work/unit
umask 022
test_area="zip"
leading_out() { # the links under a jail that end up outside their own `target`, wherever they say they go
    find "$1" -type l ! -name pre | while read -r link; do
        case $(realpath -m "$link") in "${link%%/target/*}/target"*) ;; *) echo "$link" ;; esac
    done
}
quiet() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$1"; }

# A tree to pack: sizes around where pieces end, names that aren't ASCII, a mode, a time, a link.
tree=$work/tree
mkdir -p "$tree/docs/blåbær" "$tree/bin" "$tree/deep/er/and/deeper"
printf '' >"$tree/empty"
printf 'x' >"$tree/one"
head -c 65536 /dev/urandom >"$tree/exactly-a-piece.bin"
head -c 1500000 /dev/urandom >"$tree/random.bin"
for n in $(seq 1 20000); do echo "line $n of a file that compresses well"; done >"$tree/docs/lines.txt"
echo 'æøå' >"$tree/docs/blåbær/日本語.txt"
printf '#!/bin/sh\necho ran\n' >"$tree/bin/run"
chmod 755 "$tree/bin/run"
echo deep >"$tree/deep/er/and/deeper/file"
touch -d '2021-03-04 05:06:08 UTC' "$tree/one"
plain=$work/plain # the same without the link, for tools that would follow it
cp -a "$tree" "$plain"
ln -s docs/lines.txt "$tree/link"

for flavour in ${SLOPPY_ZIP_FLAVOURS:-sanitize release}; do
    mkdir -p "$ZIP_WORK"
    build/sloppy test "--$flavour" tests/zip/zip.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: the tests, with exit code $code"
        grep -v '^ok \|^<zip>.*panic' "$work/out" | sed 's/^/  | /' | head -40
    fi
    $others || continue
    tool=$work/tool-$flavour
    build/sloppy build "--$flavour" -o "$tool" tests/zip/tool.slop || exit 1

    # Theirs, read here.
    theirs=$work/theirs-$flavour
    mkdir -p "$theirs"
    (cd "$plain" && zip -qr "$theirs/info-zip.zip" . && zip -qr0 "$theirs/info-zip-stored.zip" . && zip -qr9 - . | cat >"$theirs/info-zip-stream.zip")
    (cd "$tree" && zip -qry "$theirs/info-zip-links.zip" .)
    python3 -I tests/zip/theirs.py "$plain" "$theirs"
    if command -v bsdtar >/dev/null; then bsdtar -cf "$theirs/bsdtar.zip" --format zip -C "$plain" .; else skip "$flavour: there's no bsdtar here"; fi
    if command -v 7z >/dev/null; then (cd "$plain" && 7z a -bd -tzip "$theirs/7z.zip" . >/dev/null); else skip "$flavour: there's no 7z here to make one"; fi
    for archive in "$theirs"/*.zip; do
        name=$(basename "$archive" .zip)
        rm -rf "$work/back"
        said=$("$tool" extract "$archive" "$work/back" create 2>"$work/err")
        code=$?
        want=$plain
        [ "$name" = info-zip-links ] && want=$tree
        if [ "$code" -eq 0 ] && diff -r --no-dereference "$want" "$work/back" >"$work/diff" 2>&1 && quiet "$work/err"; then
            pass "$flavour: $name is read, and unpacks to what went in: $said"
        else
            fail "$flavour: $name, with exit code $code: $said"
            head -5 "$work/diff" "$work/err"
        fi
    done
    rm -rf "$work/back"
    "$tool" extract "$theirs/info-zip.zip" "$work/back" >/dev/null
    is "$flavour: a file gets its time, to the second" "$(stat -c %Y "$tree/one")" "$(stat -c %Y "$work/back/one")"
    is "$flavour: and its mode" 755 "$(stat -c %a "$work/back/bin/run")"
    is "$flavour: bzip2 is said to be that" "Unsupported: \`lines.txt\` uses compression method 12, bzip2, which isn't read" "$(rm -rf "$work/bz" && "$tool" extract "$theirs/python-bzip2.not" "$work/bz")"
    "$tool" list "$theirs/python-cp437.not" | cut -d' ' -f5- >"$work/names"
    check "$flavour: every byte of code page 437 is the character Python says" cmp -s "$work/names" "$theirs/cp437.names"

    is "$flavour: Python's 70,000 entries are all listed, which takes Zip64" 70000 "$("$tool" list "$theirs/python-many.not" | wc -l)"

    # Ours, read there.
    "$tool" many "$work/many.zip" 70000
    is "$flavour: Python counts our 70,000 entries, and finds nothing wrong" "70000 None" "$(python3 -I tests/zip/theirs.py --count "$work/many.zip")"
    is "$flavour: and so does unzip" 70000 "$(unzip -Z -1 "$work/many.zip" | wc -l)"
    ours=$work/ours-$flavour.zip
    "$tool" make "$ours" "$tree" 2>"$work/err" || fail "$flavour: making one"
    check "$flavour: making one upset no sanitizer" quiet "$work/err"
    check "$flavour: unzip finds nothing wrong with ours" unzip -tqq "$ours"
    rm -rf "$work/back" && mkdir "$work/back"
    unzip -qq "$ours" -d "$work/back" && rmdir "$work/back/an empty directory"
    check "$flavour: and unpacks what went in" diff -r --no-dereference "$tree" "$work/back"
    is "$flavour: with its time" "$(stat -c %Y "$tree/one")" "$(stat -c %Y "$work/back/one")"
    is "$flavour: and its mode" 755 "$(stat -c %a "$work/back/bin/run")"
    python3 -I tests/zip/theirs.py --check "$ours" "$tree" >"$work/said" 2>&1
    check "$flavour: Python's zipfile reads ours: $(tail -1 "$work/said")" [ "$(tail -1 "$work/said")" = "same" ]
    if command -v bsdtar >/dev/null; then
        rm -rf "$work/back" && mkdir "$work/back"
        bsdtar -xf "$ours" -C "$work/back" && rmdir "$work/back/an empty directory"
        check "$flavour: bsdtar unpacks ours" diff -r --no-dereference "$tree" "$work/back"
        rm -rf "$work/back" && mkdir "$work/back"
        bsdtar -xf - -C "$work/back" <"$ours" && rmdir "$work/back/an empty directory"
        check "$flavour: and as a stream, where it has to go by each entry's own header" diff -r --no-dereference "$tree" "$work/back"
    fi
    if command -v 7z >/dev/null; then check "$flavour: 7z finds nothing wrong with ours" sh -c "7z t -bd '$ours' >/dev/null"; else skip "$flavour: there's no 7z here to read ours"; fi
    rm -rf "$work/back"
    "$tool" extract "$ours" "$work/back" create >/dev/null && rmdir "$work/back/an empty directory"
    check "$flavour: and it reads its own" diff -r --no-dereference "$tree" "$work/back"

    # Made to do harm. Each is unpacked in a jail of its own, where `target` is all there may be afterwards.
    hostile=$work/hostile-$flavour
    mkdir -p "$hostile/archives" "$hostile/absolute" "$hostile/outside"
    echo untouched >"$hostile/outside/canary"
    python3 -I tests/zip/hostile.py "$hostile/archives" "$hostile/absolute" || fail "$flavour: hostile.py"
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
    is "$flavour: and what was there is as it was" untouched "$(cat "$hostile/outside/canary")"
    is "$flavour: nothing unpacked is setuid, setgid or sticky" "" "$(find "$hostile/jail" -perm /7000)"
    is "$flavour: or writable by anyone else" "" "$(find "$hostile/jail" ! -type l -perm /022)"
    is "$flavour: and no link was made that leads out of its target" "" "$(leading_out "$hostile/jail")"

    # Cut and flipped. Nothing may panic, and nothing may be written outside `inner`.
    fuzzing=$work/fuzz-$flavour
    mkdir -p "$fuzzing/jail/inner"
    echo untouched >"$fuzzing/canary"
    count=${ZIP_FUZZ:-400}
    said=$(timeout -k 5 600 "$tool" fuzz 20261120 "$count" "$fuzzing" "$ours" "$theirs/info-zip-links.zip" "$theirs/python-zip64.zip" "$hostile/archives/plain.zip" "$hostile/archives/link-then-through.zip" "$hostile/archives/dotdot-inside.zip" "$hostile/archives/setuid.zip" 2>"$work/err")
    code=$?
    if [ "$code" -eq 0 ] && quiet "$work/err"; then pass "$flavour: $said"; else
        fail "$flavour: fuzzing, with exit code $code"
        head -20 "$work/err"
    fi
    is "$flavour: and nothing was written outside where it unpacked" "canary jail" "$(ls -A "$fuzzing" | tr '\n' ' ' | sed 's/ $//')"
    is "$flavour: or beside it" inner "$(ls -A "$fuzzing/jail")"
done

# 5 GiB, which takes Zip64 for the size, and stored, for where the next entry starts. The memory is the most the process ever had.
if $others && [ "${ZIP_BIG:-1}" = 1 ] && [ -x "$work/tool-release" ]; then
    tool=$work/tool-release
    small() { [ "$(echo "$1" | sed -n 's/.*peak \([0-9]*\) kB.*/\1/p')" -lt 65536 ]; }
    for how in deflate stored; do
        said=$("$tool" big-write "$work/big.zip" 5 $how)
        check "5 GiB written, $how, in little memory: $said" small "$said"
        said=$("$tool" big-read "$work/big.zip" | tr '\n' ' ')
        is "and read back a piece at a time, checksum and all" "big.txt 5368709120 after.txt 69" "${said%% peak*}"
        check "in little memory: peak${said##*peak}" small "$said"
        if [ $how = deflate ]; then
            check "unzip reads it" unzip -tqq "$work/big.zip"
        else
            is "Python reads it, and finds the entry after it" "None 5368709120 5368709210" "$(python3 -I -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1]); print(z.testzip(), z.infolist()[0].file_size, z.infolist()[1].header_offset)' "$work/big.zip")"
        fi
        rm -f "$work/big.zip"
    done
    python3 -I tests/zip/theirs.py --big "$work/their-big.zip"
    said=$("$tool" big-read "$work/their-big.zip" | tr '\n' ' ')
    is "Python's 5 GiB entry is read, and the one after it" "big.bin 5368709120 after.txt 5" "${said%% peak*}"
    check "in little memory: peak${said##*peak}" small "$said"
    rm -f "$work/their-big.zip"
else
    skip "the 5 GiB entries: they're only run in --release, and not with ZIP_BIG=0"
fi

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'sl_archive\|zip__\|tar__' '$work/plain.carries'"

# `.download` and an upload, from outside. The 2 GiB ones are for the `--release` server, as the sanitizers hold on to memory that's been freed.
served() {
    local flavour=$1 server=$work/server-$1 pid port= url before after
    build/sloppy build "--$flavour" -o "$server" tests/zip/server.slop || exit 1
    "$server" >"$work/server-out" 2>"$work/server-err" &
    pid=$!
    trap 'kill -KILL $pid 2>/dev/null; wait 2>/dev/null' EXIT
    for _ in $(seq 1 1500); do
        port=$(sed -n 's/^port //p' "$work/server-out")
        [ -n "$port" ] && break
        sleep 0.01
    done
    if [ -z "$port" ]; then
        fail "$flavour: the server didn't start"
        cat "$work/server-err"
        exit 1
    fi
    url="http://127.0.0.1:$port"
    header() { tr -d '\r' <"$work/head" | sed -n "s/^$1: //Ip" | head -1; }
    curl -sS --max-time 60 -D "$work/head" -o "$work/export.zip" "$url/export.zip?n=3&size=100000"
    check "$flavour: a zip sent as it's made is one unzip reads" unzip -tqq "$work/export.zip"
    is "$flavour: with what was put in it" "3 300000" "$(unzip -Z -t "$work/export.zip" | awk '{ print $1, $3 }')"
    is "$flavour: it says what it is" application/zip "$(header content-type)"
    is "$flavour: and what to save it as, for a client that reads only ASCII and for the rest" "attachment; filename=\"export of bl_b_r.zip\"; filename*=UTF-8''export%20of%20bl%C3%A5b%C3%A6r.zip" "$(header content-disposition)"
    curl -sS --max-time 60 -D "$work/head" -o "$work/export.zip" "$url/export.zip?n=40&size=1000000"
    is "$flavour: one too big to hold goes in chunks" chunked "$(header transfer-encoding)"
    check "$flavour: and unzip reads that too" unzip -tqq "$work/export.zip"
    curl -sS --max-time 60 -D "$work/head" -o "$work/small.zip" "$url/export.zip?n=1&size=10"
    check "$flavour: a small one is whole" unzip -tqq "$work/small.zip"
    is "$flavour: and still says what to save it as" "attachment; filename=\"export of bl_b_r.zip\"; filename*=UTF-8''export%20of%20bl%C3%A5b%C3%A6r.zip" "$(header content-disposition)"
    curl -sS --max-time 60 -D "$work/head" -o "$work/plain.bin" "$url/plain?n=1&size=10"
    is "$flavour: one with no type and no name says neither" "application/octet-stream+" "$(header content-type)+$(header content-disposition)"
    is "$flavour: failing before anything is sent is a refusal" 409 "$(curl -sS --max-time 30 -o /dev/null -w '%{http_code}' "$url/export.zip?n=-1")"
    is "$flavour: a tar in gzip goes out too" "3 300000" "$(curl -sS --max-time 60 "$url/export.tar.gz?n=3&size=100000" | gzip -dc | tar -tvf - | awk '{ n += 1; total += $3 } END { print n, total }')"
    if [ "$flavour" = release ]; then
        before=$(curl -sS --max-time 30 "$url/peak")
        curl -sS --max-time 300 -o "$work/export.zip" "$url/export.zip?n=2&size=1073741824"
        is "2 GiB of zip goes out" "2 2147483648" "$(unzip -Z -t "$work/export.zip" | awk '{ print $1, $3 }')"
        check "and unzip reads it" unzip -tqq "$work/export.zip"
        is "and 2 GiB of tar in gzip" "2 2147483648" "$(curl -sS --max-time 300 "$url/export.tar.gz?n=2&size=1073741824" | gzip -dc | tar -tvf - | awk '{ n += 1; total += $3 } END { print n, total }')"
        after=$(curl -sS --max-time 30 "$url/peak")
        check "in memory that hardly grew: from $before to $after kB" [ "$((after - before))" -lt 32768 ]
    fi
    is "$flavour: an upload is unpacked" "unpacked 2" "$(curl -sS --max-time 30 --data-binary "@$work/hostile-$flavour/archives/plain.zip" "$url/upload/$flavour")"
    is "$flavour: where it was told to" "a.txt b.txt" "$(ls "$ZIP_WORK/uploads/$flavour/fine" | tr '\n' ' ' | sed 's/ $//')"
    is "$flavour: and one made to do harm is told what it tried" "422 \`../evil.txt\` would land outside" "$(curl -sS --max-time 30 -w '%{http_code} ' -o "$work/body" --data-binary "@$work/hostile-$flavour/archives/dotdot.zip" "$url/upload/harm$flavour" && cat "$work/body")"
    check "$flavour: what isn't an archive at all is said to be cut short" sh -c "curl -sS --max-time 30 --data-binary hello '$url/upload/none$flavour' | grep -q 'cut short'"
    kill -TERM "$pid"
    wait "$pid"
    trap - EXIT
    check "$flavour: the sanitizers had nothing to say about the server" quiet "$work/server-err"
}
for flavour in ${SLOPPY_ZIP_FLAVOURS:-sanitize release}; do $others && served "$flavour"; done

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/zip: $failures"
    exit 1
fi
echo "ok tests/zip"
