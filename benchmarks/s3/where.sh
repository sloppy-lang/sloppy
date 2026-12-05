#!/usr/bin/env bash
# Names what prof.c sampled: where.sh SAMPLES BINARY [LINES]. BINARY is the program that ran, built with -g so addr2line can name its functions.
# - In libc, an instruction just after a `syscall` is time in the kernel. send, sendmsg, read and recv all go in through one stub, __syscall_cancel_arch.
# - What's past _dl_mcount_wrapper is libc's string functions, memcpy and memset among them, which have no exported names. Anything else in libc is named by
#   the nearest exported symbol.
# - libcrypto and libssl are one line each, as their internal functions, the AES-GCM ones among them, have no exported names either.
set -u -o pipefail
samples=$1 binary=$2 lines=${3:-20}
libc=/usr/lib/libc.so.6
total=$(wc -l <"$samples")
work=$(dirname "$samples")/where
mkdir -p "$work"
sort "$samples" | uniq -c >"$work/counts"
# The program's own, named all at once.
awk -v b="$(basename "$binary")" '{ f = $2; sub(/.*\//, "", f) } f == b { print $3 }' "$work/counts" >"$work/ours"
addr2line -f -e "$binary" <"$work/ours" | awk 'NR % 2 == 1' >"$work/ours.names"
paste "$work/ours" "$work/ours.names" >"$work/ours.map"
# Where each `syscall` in libc comes back to: two bytes on.
objdump -d "$libc" | awk '/\tsyscall/ { a = $1; sub(":", "", a); printf "%x\n", strtonum("0x" a) + 2 }' >"$work/syscalls"
strings_from=$(nm -D --defined-only "$libc" | awk '$3 ~ /^_dl_mcount_wrapper@/ { print $1 }')
nm -D --defined-only "$libc" | awk '$2 ~ /[TtWw]/ { print $1, $3 }' | sort -u >"$work/libc.syms"
awk -v b="$(basename "$binary")" -v sf="$strings_from" -v map="$work/ours.map" -v syms="$work/libc.syms" -v calls="$work/syscalls" -v total="$total" '
    BEGIN {
        while ((getline line < map) > 0) { split(line, p, "\t"); ours[p[1]] = p[2] }
        while ((getline line < calls) > 0) back[strtonum("0x" line)] = 1
        n = 0
        while ((getline line < syms) > 0) { split(line, p, " "); addr[++n] = strtonum("0x" p[1]); name[n] = p[2]; sub(/@.*/, "", name[n]) }
        sfn = strtonum("0x" sf)
    }
    function nearest(off,   lo, hi, mid) {
        lo = 1; hi = n
        while (lo < hi) { mid = int((lo + hi + 1) / 2); if (addr[mid] <= off) lo = mid; else hi = mid - 1 }
        return name[lo]
    }
    {
        count = $1; file = $2; sub(/.*\//, "", file); off = strtonum("0x" $3)
        if (file == b) what = "ours: " ours[$3]
        else if (file == "libc.so.6" && (off in back) && nearest(off) == "sem_trywait") what = "kernel, in send, sendmsg, read or recv (libc __syscall_cancel_arch)"
        else if (file == "libc.so.6" && (off in back)) what = "kernel, in " nearest(off)
        else if (file == "libc.so.6" && off >= sfn) what = "libc memcpy/memmove/memset"
        else if (file == "libc.so.6") what = "libc " nearest(off)
        else what = file
        sum[what] += count
    }
    END { for (w in sum) printf "%5.1f%%  %s\n", sum[w] * 100 / total, w }' "$work/counts" | sort -rn | head -"$lines"
