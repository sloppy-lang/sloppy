package sloppy

import "core:os"

// SLOPPY_NO_C=1: every command as it will be once the C generator is deleted, for the tests and for the deletion itself. Whatever would have gone on
// through C, because there's no kit, or the kit lacks what this build takes, or the platform or the target has none, is refused instead, with
// what the message will say then; `--backend c`, SLOPPY_BACKEND=c and `emit-c` are refused; and the rules `check` would have asked through a C
// program wait for the program to run, as the compiler as WebAssembly leaves them. Unset, nothing changes. Nothing reads it but `without_c`.
NO_C_VARIABLE :: "SLOPPY_NO_C"

without_c :: proc() -> bool {
	return os.get_env(NO_C_VARIABLE, context.temp_allocator) == "1"
}

// What `emit-c` says once there's no C to print.
NO_C_EMIT :: "sloppy: `emit-c` printed the C a build compiled, and a build has no C now: it lowers the program to the compiler's own IR and writes machine code from that. `sloppy build -g` and `objdump -dS` show the machine code by the line it's from."
