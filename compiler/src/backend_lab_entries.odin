package sloppy

// The small functions between generated code and the runtime, or between two
// conventions, as IR. Each used to be a few bytes of x86-64 of its own. What
// still is: an entry that passes on arguments nobody counted (see lab_entry_left).

@(rodata)
LAB_WORDS := [LAB_MAX_PARAMS]Lab_Kind{0 ..< LAB_MAX_PARAMS = .I64}

lab_entry_begin :: proc(name: string, params: int, result := Lab_Kind.I64) -> Lab_Mem_Builder {
	b := Lab_Mem_Builder{ok = true}
	b.fn.name, b.fn.result = name, result
	for i in 0 ..< params {
		append(&b.fn.params, .I64)
		lab_mem_op(&b, .Arg, .I64, i)
	}
	return b
}

lab_entry_symbol :: proc(b: ^Lab_Mem_Builder, name: string) -> int {
	if name == "" do return lab_mem_const(b, 0)
	append(&b.texts, name)
	return lab_mem_op(b, .Symbol, .I64, len(b.texts) - 1)
}

lab_entry_call_kinds :: proc(b: ^Lab_Mem_Builder, symbol: string, params: []Lab_Kind, args: []int, result := Lab_Kind.I64) -> int {
	assert(len(params) == len(args))
	copied := make([]int, len(args))
	copy(copied, args)
	append(&b.fn.calls, Lab_Call{symbol = symbol, result = result, params = params, args = copied})
	return lab_mem_op(b, .Call, result, len(b.fn.calls) - 1)
}

lab_entry_call :: proc(b: ^Lab_Mem_Builder, symbol: string, args: []int, result := Lab_Kind.I64) -> int {
	return lab_entry_call_kinds(b, symbol, LAB_WORDS[:len(args)], args, result)
}

lab_entry_end :: proc(b: ^Lab_Mem_Builder, result: int) -> Lab_Function {
	lab_mem_op(b, .Return, a = result)
	b.fn.records = b.texts[:]
	return b.fn
}

// The adapter of one checked store: `lab_store_add` or `lab_store_sub` with its place and the line a failure names.
lab_store_entry :: proc(s: Lab_Store_Entry) -> Lab_Function {
	b := lab_entry_begin(s.symbol, 3)
	offset := lab_mem_const(&b, s.offset)
	append(&b.texts, s.location)
	at := lab_mem_op(&b, .Text, .I64, len(b.texts) - 1)
	return lab_entry_end(&b, lab_entry_call(&b, s.subtract ? "lab_store_sub" : "lab_store_add", {0, 1, 2, offset, at}))
}
