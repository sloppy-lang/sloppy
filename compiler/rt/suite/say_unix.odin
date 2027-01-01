#+build linux, darwin
package suite

import "../libc"

@(private)
machine_start :: proc "contextless" () {
	if machine.to != nil do return
	libc.fflush(libc.stdout)
	machine.to = libc.fdopen(libc.dup(1), "w")
	kept := libc.tmpfile()
	if machine.to == nil || kept == nil {
		libc.fputs("sloppy test: can't keep what tests print\n", libc.stderr)
		libc.exit(1)
	}
	machine.kept = libc.fileno(kept)
	machine.says_starts = libc.getenv("SLOPPY_TEST_STARTS") != nil
	libc.setvbuf(libc.stdout, nil, libc._IONBF, 0)
	libc.dup2(machine.kept, 1)
	libc.dup2(machine.kept, 2)
	libc.atexit(machine_at_exit)
}

// A test that ends the program has failed.
@(private = "file")
machine_at_exit :: proc "c" () {
	if machine.running do machine_end(.Failed)
}
