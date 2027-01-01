package opt

// The passes there are, by the name that a test and LAB_OPT know each by. It has `function` where it's given one function at a time and `program` where it's
// given all of them.
//
// Each takes what `check` passes. What one that's given a function leaves only has to be right once `tidy` has gone over it, which whoever runs it does. One
// that's given all of them has `tidy` go over those that it changes, and may use as many threads as `threads_of` says, where what it makes is the same with any
// number of them.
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
}

// The one by this name, or nil.
find_pass :: proc(name: string) -> ^Pass {
	for &pass in PASSES do if pass.name == name do return &pass
	return nil
}
