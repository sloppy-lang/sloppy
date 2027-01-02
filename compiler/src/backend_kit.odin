package sloppy

import "core:fmt"
import "core:strings"

// `--backend`: what writes a program's machine code. A build lowers the checked program to the compiler's own IR and writes objects from it
// with one of the kit's two writers. Where neither is named, it's `native` for a debug build on x86-64 and `llvm` for the rest:
//
//   native   the compiler's own writer. It optimizes with `--release`, which it has for x86-64 only
//   llvm     LLVM, for `--release`, and unoptimized for a debug build
//
// The kit is what those two build with: the writers, `native.so` and `llvm.so`, and `runtime/`, the runtime and the libraries' C compiled for this
// machine, with what a build checks before it trusts them. `compiler/kit/build.sh` makes it in `build/kit`, beside a compiler built there, and a
// compiler finds it beside itself, as `kit/`, or where an install puts it, `../lib/sloppy/kit`. SLOPPY_KIT names another. The lab's variables,
// SLOPPY_LAB_IR_ONLY (a runtime) and SLOPPY_LAB_PLUGIN (a writer), still choose a build on their own, as its tools expect.
//
// SLOPPY_BACKEND chooses as `--backend` does, for a build that isn't given the flag: what a build of this compiler starts, a test program's or a
// watched one's, gets it from there. See `choose_backend`.
Backend :: enum u8 {
	Default, // nothing said and nothing implied: no build, or what the lab's variables choose
	Native,
	LLVM,
}

backend: Backend
// Whether `backend` is what a build given no backend takes, rather than what `--backend` or SLOPPY_BACKEND said: its messages say so.
backend_implied: bool
// What starts a build's problem that's a mistake of the program's, as a call with too few arguments, and not the compiler's to build yet.
LAB_IR_WRONG :: "wrong: "
// What ends one that's the kit's, as a part that's missing or was made from other sources than this compiler: see backend_problem.
KIT_AGAIN :: "; build the kit again"
// Whether the kit is the one found beside the compiler, rather than the lab's variables: a package's own C is then prepared by the build itself.
kit_beside: bool
// The kit's directory, when it was found.
kit_dir: string
// The runtime and writer a build uses, wherever they came from, for what's kept by them: see mapped.odin.
kit_runtime, kit_writer: string

BACKEND_NAMES := [Backend]string {
	.Default = "",
	.Native  = "native",
	.LLVM    = "llvm",
}

// What `emit-c` says: there's no C to print.
NO_C_EMIT :: "sloppy: `emit-c` printed the C a build compiled, and a build has no C now: it lowers the program to the compiler's own IR and writes machine code from that. `sloppy build -g` and `objdump -dS` show the machine code by the line it's from."

// What the user sees of a build's refusal. Through the lab's variables, it's as the lab's tools read it. Through `--backend`, it says what
// to do in the words of someone who installed the compiler: a kit that's out of date is built again.
backend_problem :: proc(prefix, why: string) -> string {
	if !kit_beside && backend == .Default do return fmt.tprintf("%s: %s", prefix, strings.trim_prefix(why, LAB_IR_WRONG))
	if strings.has_prefix(why, LAB_IR_WRONG) do return fmt.tprintf("sloppy: %s", why[len(LAB_IR_WRONG):])
	name := backend_said()
	text := why
	if at := strings.index(text, KIT_AGAIN); at >= 0 {
		return fmt.tprintf("sloppy: the kit at %s is out of date or incomplete (%s). `compiler/kit/build.sh` builds it again.", kit_dir, strings.trim_prefix(text[:at], "unsupported: "))
	}
	// A package's own C that couldn't be prepared: what's wrong is the C's, or the machine's, and not the backend's.
	if at := strings.index(text, "can't prepare it: "); at >= 0 {
		return fmt.tprintf("sloppy: %s", strings.trim_prefix(text, "unsupported: "))
	}
	if strings.has_prefix(text, "unsupported: ") {
		// What isn't supported yet, said as that: not where else it might be built.
		return fmt.tprintf("sloppy: %s can't build this yet: %s.", name, text[len("unsupported: "):])
	}
	return fmt.tprintf("sloppy: %s: %s", name, text)
}

// The backend as a message names it: `--backend native`, and when nothing was said, that it's the default.
backend_said :: proc() -> string {
	name := BACKEND_NAMES[backend == .Default ? .Native : backend]
	return backend_implied ? fmt.tprintf("`--backend %s` (the default)", name) : fmt.tprintf("`--backend %s`", name)
}
