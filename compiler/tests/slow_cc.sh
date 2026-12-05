# Stands in for a C compiler that takes its time: its output exists, incomplete, well before it's finished.
out=
previous=
for arg in "$@"; do
    [ "$previous" = "-o" ] && out=$arg
    previous=$arg
done
case " $* " in
*" -c "*)
    printf 'not an object yet' >"$out"
    sleep 0.3
    ;;
esac
exec clang "$@"
