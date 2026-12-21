package sloppy

import "core:fmt"
import "core:strings"

// `--backend`: what writes a program's machine code. `c` is the C generator and the system's C compiler. `native` and `llvm`, the default
// on Linux x86-64 (`native` for a debug build, `llvm` for `--release`), lower the checked program to the compiler's own IR and write objects
// from it with one of the kit's two writers, with no C in between:
//
//   native   the compiler's own writer, for debug builds: the fastest to build
//   llvm     LLVM, for `--release`, and unoptimized for a debug build
//
// The kit is what those two build with: the writers, `native.so` and `llvm.so`, and `runtime/`, the runtime and the libraries' C compiled for this
// machine, with what a build checks before it trusts them. `compiler/kit/build.sh` makes it in `build/kit`, beside a compiler built there, and a
// compiler finds it beside itself, as `kit/`, or where an install puts it, `../lib/sloppy/kit`. SLOPPY_KIT names another. The lab's variables,
// SLOPPY_LAB_IR_ONLY (a runtime) and SLOPPY_LAB_PLUGIN (a writer), still choose a strict build on their own, as its tools expect.
//
// SLOPPY_BACKEND chooses as `--backend` does, for a build that isn't given the flag: what a build of this compiler starts, a test program's or a
// watched one's, gets it from there. Given neither, a build takes the default, and the C path where how it was asked for is the C path's
// alone (another target, `--static`, `emit-c`, `loops`) or the kit isn't there: see `choose_backend`.
Backend :: enum u8 {
	Default, // nothing said and nothing implied: the C generator, or what the lab's variables choose
	C,
	Native,
	LLVM,
}

backend: Backend
// Whether `backend` is what a build given no backend takes, rather than what `--backend` or SLOPPY_BACKEND said: its messages say so.
backend_implied: bool
// What starts a strict build's problem that stock's build has too, as a C compiler's error: it isn't `--backend c`'s to build either.
LAB_IR_WRONG :: "wrong: "
// Whether the kit is the one found beside the compiler, rather than the lab's variables: a package's own C is then prepared by the build itself.
kit_beside: bool
// The kit's directory, when it was found.
kit_dir: string
// The runtime and writer a strict build uses, wherever they came from, for what's kept by them: see mapped.odin.
kit_runtime, kit_writer: string

BACKEND_NAMES := [Backend]string {
	.Default = "",
	.C       = "c",
	.Native  = "native",
	.LLVM    = "llvm",
}

// What the user sees of a strict build's refusal. Through the lab's variables, it's as the lab's tools read it. Through `--backend`, it says what
// to do in the words of someone who installed the compiler: what can't be built yet is `--backend c`'s, and a kit that's out of date is built again.
backend_problem :: proc(prefix, why: string) -> string {
	if !kit_beside && backend == .Default do return fmt.tprintf("%s: %s", prefix, strings.trim_prefix(why, LAB_IR_WRONG))
	// What's wrong for stock as much, as a call with too few arguments: no backend builds it.
	if strings.has_prefix(why, LAB_IR_WRONG) do return fmt.tprintf("sloppy: %s", why[len(LAB_IR_WRONG):])
	name := backend_said()
	text := why
	// The kit's own checks name the lab's tools.
	if at := strings.index(text, "; run prepare29.py"); at >= 0 {
		return fmt.tprintf("sloppy: the kit at %s is out of date or incomplete (%s). `compiler/kit/build.sh` builds it again.", kit_dir, text[:at])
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
