#!/bin/sh
# clang for the C the tests compile on musl, which has no ASan or LSan: what asks for them and UBSan gets UBSan alone, trapping, since there's no
# library for it to report through. tests/image/suite.sh puts it first on the PATH, as `clang`.
for arg; do
    shift
    case $arg in
    -fsanitize=address,undefined) set -- "$@" -fsanitize=undefined -fsanitize-trap=undefined ;;
    -fno-sanitize-recover=undefined) ;;
    build/kit/runtime/asan/runtime.o) set -- "$@" build/kit/runtime/runtime.o ;; # as the kit has no sanitized one either
    *) set -- "$@" "$arg" ;;
    esac
done
exec /usr/bin/clang "$@"
