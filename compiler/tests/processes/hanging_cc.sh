# Stands in for a C compiler that never finishes, and has started something of its own, as cc does with cc1 and ld.
sleep 1000 &
: >"$PROC_READY"
wait
