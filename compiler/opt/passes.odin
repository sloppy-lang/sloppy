package opt

// The passes there are, by the name that a test and LAB_OPT know each by. It has `function` where it's given one function at a time and `program` where it's
// given all of them.
//
// Each takes and leaves what `check` passes, calling `tidy` as needed. One
// that's given all of them may use as many threads as `threads_of` says.
// What it makes has to be the same with any number of them.
Pass :: struct {
	name:     string,
	function: proc(f: ^Function) -> Problem, // one of the two
	program:  proc(program: ^Program) -> Problem,
}

@(rodata)
PASSES := []Pass{
	{"tidy", tidy, nil},
	{"simplify", simplify, nil},
	{"inline", nil, inline_calls},
	{"lower", nil, lower},
	{"choose", choose, nil},
}

// The one by this name, or nil.
find_pass :: proc(name: string) -> ^Pass {
	for &pass in PASSES do if pass.name == name do return &pass
	return nil
}
