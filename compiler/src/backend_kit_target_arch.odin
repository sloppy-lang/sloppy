package sloppy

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

lab_target: Lab_Target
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
