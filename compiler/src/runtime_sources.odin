package sloppy

// The runtime's C that the compiler carries in itself, for the kit's stamps and for a program that's built with it.

COUNTERS_H :: #load("../runtime/counters.h", string)

COUNTERS_C :: #load("../runtime/counters.c", string)

SNAPSHOT_C :: #load("../runtime/snapshot.c", string)

ANY_C :: #load("../runtime/any.c", string)

CUT_C :: #load("../runtime/cut.c", string)
