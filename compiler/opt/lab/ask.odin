package lab

// What `lab-runner` (runner/) is asked, on its standard input, and answers on its output. It loads a module's objects, calls each of the functions once with each
// seed, and says how it went. It's a program of its own so that one for ARM64 can run in an emulator, and a crash is only its own.
RUNNER_MAGIC :: 0x4e55524c // "LRUN"

Ask :: struct {
	magic, paths_size, names_size, functions, seeds: u32,
	talk:  u32, // 1 to say each call, of the only function with the only seed
	ticks: u32, // how long a run may take, in 5 ms of a CPU's time
	_:     u32,
	seed:  u64, // the first: the others come after it
	// Then the objects' paths and the functions' names, with a line each, and a byte for each function and seed: 1 not to run it.
}

Answer :: struct {
	magic, error_size, said_size, count: u32,
	// Then what's wrong with the objects if something is, what was said, and a Ran for each function and seed. After one that took too long, or a few that
	// crashed, the others aren't run: there's enough wrong, and each would take as long.
}

Ran :: struct {
	seen: u64,
	end:  End,
}

#assert(size_of(Ask) == 40 && size_of(Answer) == 16 && size_of(Ran) == 16)
