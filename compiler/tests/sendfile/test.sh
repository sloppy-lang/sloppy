#!/usr/bin/env bash
# Files sent with sendfile: `.static` and `http.file` answering, `fetch.fromFile` and a form's files uploading, at each size where how it's sent changes, a range of
# the file at each of its edges, a client that doesn't read, one that hangs up, a file that gets shorter, a server stopped partway, and TLS, where it's used only
# once the kernel has the keys. That needs its `tls` module loaded, which nothing here does, and a kernel that can take new keys: otherwise TLS is checked to go on
# without it.
# count.c, put in front of files.slop, says how many calls there were and what they sent, and makes them harder: at most 4096 bytes a call, or refused, as a file
# system without it refuses, when everything has to arrive all the same. Under ASan and UBSan with leak checking, and in `--release`.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/sendfile
rm -rf "$work"
mkdir -p "$work"
test_area="sendfile"
[ "$(uname)" = Linux ] || skip_all "sendfile is Linux's, and elsewhere a file is read and written, which tests/http_static and tests/fetch cover"

# Each build says what failed, as a step that stops without a FAILED line leaves only the suite's overall failure to go on.
built() { # what it is, then the command that builds it
    local what=$1
    shift
    "$@" >"$work/build.log" 2>&1 && return 0
    fail "$what doesn't build:"$'\n'"$(head -30 "$work/build.log")"
    finish_tests
}
cc=${SLOPPY_CC:-clang}
built "count.c, the shim in front of the program" "$cc" -O2 -Wall -shared -fPIC tests/sendfile/count.c -o "$work/count.so" -ldl
# SENDFILE_QUICK=1 runs only the release build, in each mode, for a mutation run.
if [ -z "${SENDFILE_QUICK:-}" ]; then built "files.slop under the sanitizers" build/sloppy build --sanitize -o "$work/files-sanitized" tests/sendfile/files.slop; fi
built "files.slop in release" build/sloppy build --release -o "$work/files-release" tests/sendfile/files.slop
readelf -d "$work/files-release" 2>/dev/null | grep -q NEEDED || skip_all "these programs are linked statically here, so count.c can't be put in front of them"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>/dev/null || exit 1

# The server offers the kernel the keys only where its tls_stat says it can take new ones too. Where the module isn't loaded, count.c plays a kernel that can,
# so the server's asking is still seen. The `blind` mode plays one that can't, whatever this one is: `ktls` is for every other mode, and `old_kernel` for that.
printf 'TlsCurrTxSw 0\nTlsTxRekeyOk 0\n' >"$work/tls_stat-rekeys"
printf 'TlsCurrTxSw 0\n' >"$work/tls_stat-old"
old_kernel=(SENDFILE_TLS_STAT="$work/tls_stat-old")
if ! pkg-config --atleast-version=3.2 openssl; then
    ktls=()
    echo "[WARN] not checked: the server offering the kernel the keys over TLS, as this is OpenSSL $(pkg-config --modversion openssl), and only 3.2 on offers them: see lib/ktls.h"
elif [ -r /proc/net/tls_stat ] && grep -q '^TlsTxRekeyOk' /proc/net/tls_stat; then
    ktls=(SENDFILE_KTLS=1 SENDFILE_ASKS=1)
    echo "the kernel's tls module is loaded, and it can take new keys, so files go by sendfile over TLS too"
elif [ -r /proc/net/tls_stat ]; then
    ktls=()
    echo "the kernel's tls module is loaded, but it can't take new keys, so it's never given any, and over TLS OpenSSL encrypts"
else
    ktls=(SENDFILE_TLS_STAT="$work/tls_stat-rekeys" SENDFILE_ASKS=1)
    echo "the kernel's tls module isn't loaded, so over TLS OpenSSL encrypts"
fi

# What a run serves, made afresh in its own directory, as a run renames over some files and uses others up. The runs go at once: one after another they took
# about 450 s, nearly all of it waiting on purpose for slow clients and timeouts.
make_files() { # the directory a run works in
    local dir=$1 files=$1/files
    mkdir -p "$files"
    printf x >"$files/one"
    head -c 65536 /dev/urandom >"$files/piece"
    head -c 65537 /dev/urandom >"$files/over"
    head -c 3145728 /dev/urandom >"$files/big"
    # 64 MiB, more than a socket's buffers hold however they're set, and mostly a hole, with something at each end.
    head -c 70000 /dev/urandom >"$files/huge"
    truncate -s $((67108864 - 4321)) "$files/huge"
    head -c 4321 /dev/urandom >>"$files/huge"
    # A file and what's renamed over it while a response holds it open, and a file whose compressed copy goes.
    head -c 100000 /dev/urandom >"$files/swap"
    head -c 200000 /dev/urandom >"$files/swap-new"
    printf 'plain words' >"$files/packed.txt"
    printf 'not really brotli' >"$files/packed.txt.br"
    printf 'more plain words' >"$files/packed2.txt"
    printf 'also not brotli' >"$files/packed2.txt.br"
    printf 'plain words again' >"$files/packed3.txt"
    printf 'not really zstd' >"$files/packed3.txt.zst"

    # An error page, and links: to a dotfile inside, out of the directory, and to another file inside.
    printf '<h1>no</h1>' >"$files/err.html"
    printf 'zipped words' >"$files/zipped.txt"
    printf 'not brotli either' >"$files/zipped.txt.br"
    printf 'not really gzip, and longer' >"$files/zipped.txt.gz"
    printf 'not zstd, and longer still' >"$files/zipped.txt.zst"
    printf 'hunter2' >"$files/.secret"
    printf 'secret' >"$dir/outside"
    ln -s .secret "$files/to-dotfile"
    ln -s ../outside "$files/to-outside"
    ln -s big "$files/to-big"
    # One by an absolute path, which isn't followed even to a file inside; FIFOs inside and out, and a device, which are never opened; and links in a directory,
    # one up to a file inside and one up and out.
    ln -s "$files/big" "$files/absolute-to-big"
    mkfifo "$files/fifo" "$dir/outside-fifo"
    ln -s fifo "$files/to-fifo"
    ln -s ../outside-fifo "$files/to-outside-fifo"
    ln -s /dev/null "$files/to-null"
    mkdir "$files/sub"
    ln -s ../big "$files/sub/up-to-big"
    ln -s ../../outside "$files/sub/up-twice"
}

runs=()
start() { # what to call it, the build, the mode for files.slop, then settings for count.c
    local name=$1 binary=$2 mode=$3 dir=$work/run-${#runs[@]}
    shift 3
    runs+=("$name")
    make_files "$dir"
    local tls_env=("${ktls[@]}")
    [ "$mode" = blind ] && tls_env=("${old_kernel[@]}") # the mode where a kernel that can't take new keys is played
    (
        # A writer waiting at each FIFO, which only something opening it to read lets go on and leave a mark.
        writers=()
        for fifo in "$dir/files/fifo" "$dir/outside-fifo"; do
            sh -c 'exec 3>"$1" && touch "$2"' sh "$fifo" "$dir/opened-${fifo##*/}" &
            writers+=($!)
        done
        env "$@" "${tls_env[@]}" SLOPPY_CHECK_LEAKS=1 SENDFILE_CLIENT_RCVBUF=65536 SENDFILE_COUNTS="$dir/counts" LD_PRELOAD="$work/count.so" \
            timeout -k 5 300 "$binary" "$dir/files" "$mode" "$work/cert.pem" "$work/key.pem" >"$dir/out" 2>"$dir/err"
        echo $? >"$dir/code"
        kill "${writers[@]}" 2>/dev/null
        wait "${writers[@]}" 2>/dev/null
    ) &
}

# Waits for every run, then says what each did, in the order they were started.
report() {
    wait
    local i name dir code
    for i in "${!runs[@]}"; do
        name=${runs[$i]} dir=$work/run-$i
        code=$(cat "$dir/code" 2>/dev/null || echo "none")
        grep '^FAILED' "$dir/out" | head -40
        if [ "$code" = 0 ] && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$dir/err"; then
            pass "$name: $(tail -1 "$dir/out"), with nothing leaked"
        else
            fail "$name: exit $code: $(tail -1 "$dir/out")"
            head -40 "$dir/err"
        fi
        if ls "$dir/opened-"* >/dev/null 2>&1; then fail "$name: a FIFO was opened"; else pass "$name: no FIFO was opened"; fi
    done
    finish_tests
}

if [ -n "${SENDFILE_QUICK:-}" ]; then
    start "in release" "$work/files-release" direct
    start "a short send each time, in release" "$work/files-release" short SENDFILE_MOST=4096
    start "sendfile refused, in release" "$work/files-release" refused SENDFILE_FAIL=EINVAL
    start "openat2 without RESOLVE_CACHED, in release" "$work/files-release" direct SENDFILE_OPENAT2=cached_einval
    start "no openat2 and no proc file system, in release" "$work/files-release" direct SENDFILE_OPENAT2=enosys SENDFILE_NO_PROC=1
    start "the socket's queue unread, in release" "$work/files-release" blind SENDFILE_NO_OUTQ=1
    report
fi
start "under the sanitizers" "$work/files-sanitized" direct
start "in release" "$work/files-release" direct
start "a short send each time" "$work/files-sanitized" short SENDFILE_MOST=4096
start "sendfile refused" "$work/files-sanitized" refused SENDFILE_FAIL=EINVAL
start "sendfile refused, in release" "$work/files-release" refused SENDFILE_FAIL=EINVAL
# Kernels and sandboxes without what the quick way to a static file needs, where the other way has to answer the same.
start "openat2 without RESOLVE_CACHED, as before Linux 5.12" "$work/files-sanitized" direct SENDFILE_OPENAT2=cached_einval
start "no openat2, as before Linux 5.6" "$work/files-sanitized" direct SENDFILE_OPENAT2=enosys
start "no proc file system" "$work/files-sanitized" direct SENDFILE_NO_PROC=1
start "no openat2 and no proc file system, in release" "$work/files-release" direct SENDFILE_OPENAT2=enosys SENDFILE_NO_PROC=1
# Where the queue can't be read, only what the socket accepts is a client reading.
start "the socket's queue unread" "$work/files-sanitized" blind SENDFILE_NO_OUTQ=1
report
