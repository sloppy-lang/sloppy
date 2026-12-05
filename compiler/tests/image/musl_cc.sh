#!/bin/sh
# What `--sanitize` becomes on musl, which has no ASan or LSan: gcc, with UBSan trapping since there's no library for it to report through.
for arg; do
    shift
    case $arg in
    -fsanitize=address,undefined) set -- "$@" -fsanitize=undefined -fsanitize-undefined-trap-on-error ;;
    -fno-sanitize-recover=undefined) ;;
    *) set -- "$@" "$arg" ;;
    esac
done
exec gcc "$@"
