package sloppy

import "base:runtime"

// The runtime's headers, which the C of a package can include, and std's does: what they declare, the runtime in the kit has.
RUNTIME_H := #load("../runtime/sloppy.h", string)
TASKS_H := #load("../runtime/tasks.h", string)

// And those of the database drivers.
RUNTIME_PG_H := #load("../runtime/sloppy_pg.h", string)
RUNTIME_SQLITE_H := #load("../runtime/sloppy_sqlite.h", string)
RUNTIME_DB_H := #load("../runtime/sloppy_db.h", string)

// The runtime itself, which the kit has built: only to tell a kit, or a compiler, that was built from something else. See lab_runtime_id.
RUNTIME_PACKAGES := []struct {
	name:  string,
	files: []runtime.Load_Directory_File,
} {
	{"rt", #load_directory("../rt")},
	{"rt/abi", #load_directory("../rt/abi")},
	{"rt/any", #load_directory("../rt/any")},
	{"rt/core", #load_directory("../rt/core")},
	{"rt/counters", #load_directory("../rt/counters")},
	{"rt/cut", #load_directory("../rt/cut")},
	{"rt/decimal", #load_directory("../rt/decimal")},
	{"rt/libc", #load_directory("../rt/libc")},
	{"rt/rules", #load_directory("../rt/rules")},
	{"rt/suite", #load_directory("../rt/suite")},
	{"rt/tasks", #load_directory("../rt/tasks")},
	{"rt/unicode", #load_directory("../rt/unicode")},
}
