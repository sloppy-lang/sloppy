package sloppy

// Whether this compiler runs where a kit can: on Linux, x86-64 and ARM64, with glibc or musl. A kit is for the machine it was made on or
// carried to, and what a build is for besides that is `lab_target`.
LAB_HOST :: ODIN_OS == .Linux && (ODIN_ARCH == .amd64 || ODIN_ARCH == .arm64)

// What a build is for, which the C convention's lowering asks on every platform the compiler is built for, the WASI build too, where
// there's no kit and it's always this machine's: see backend_kit_target.odin.
Lab_Arch :: enum u8 {
	X86_64,
	AArch64,
}

Lab_Target :: struct {
	triple:       string, // "" for this machine
	arch:         Lab_Arch,
	dir:          string, // kit/TRIPLE
	// This machine's kit, for what a build runs while it builds.
	host_runtime: string,
	host_plugin:  string,
}

// What this machine is, where a kit can run.
LAB_HOST_ARCH :: Lab_Arch.AArch64 when LAB_HOST && ODIN_ARCH == .arm64 else Lab_Arch.X86_64

LAB_THIS_MACHINE :: Lab_Target{arch = LAB_HOST_ARCH}
lab_target := LAB_THIS_MACHINE
// `--static` with this machine's kit: the runtime's link-static.txt is the recipe.
lab_static: bool

// Whether C's calls are AAPCS64's, not SysV's: the target is AArch64.
lab_arm :: proc() -> bool {
	return lab_target.arch == .AArch64
}

// How many integer registers C's call passes arguments in, and how many float ones: 6 and 8 on x86-64, 8 and 8 on AArch64.
lab_c_registers :: proc() -> (ints, floats: int) {
	return lab_arm() ? 8 : 6, 8
}

when LAB_HOST {
	foreign import kit_libc "system:c"
	@(default_calling_convention = "c")
	foreign kit_libc {
		confstr :: proc(name: i32, buf: [^]u8, len: uint) -> uint ---
	}
}

// Whether this machine's C library is musl, as Alpine's is, which this compiler runs with: Odin compiles the same for both, and links with
// either. A kit is for one of them, as its writers are, and its runtime's stamp says which, as does what's kept of a package's prepared C.
lab_host_musl :: proc() -> bool {
	// _CS_GNU_LIBC_VERSION, "glibc 2.44"; musl knows no such name.
	when LAB_HOST do return confstr(2, nil, 0) == 0
	else do return false
}
