package sloppy

// What runs before the program's own `main` and after it, as IR.

// Skip argv[0] and copy each remaining argument as valid UTF-8. With -1 for `argv` they're the parts of a question that a build asks a rule, each with its
// length, as one can have a 0 in it.
lab_con_arguments :: proc(c: ^Lab_Con, ct, text: ^C_Type, argc, argv: int) -> int {
	one := lab_mem_const(&c.b, 1)
	list := lab_con_new_list(c, ct, argc)
	at := lab_mem_op(&c.b, .Slot, .Slot, one)
	head := lab_mem_op(&c.b, .Loop)
	i := lab_mem_op(&c.b, .Load, .I64, at)
	done := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, i, argc))
	copied: int
	if argv < 0 {
		copied = lab_con_words(c, "sl_ir_rules_part", {i}, .Obj)
	} else {
		arg := lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, argv, i, 8), width = 8)
		copied = lab_con_words(c, "sl_string_copy_valid", {arg, lab_con_words(c, "strlen", {arg}, .I64)}, .Obj)
	}
	lab_con_push(c, list, ct, {ct = text, count = 1, room = -1, words = {copied, 0}})
	lab_mem_op(&c.b, .Store, .Void, at, lab_mem_op(&c.b, .Offset, .I64, i, one, 1))
	back := lab_mem_op(&c.b, .Jump)
	c.fn.code[back].target = head
	lab_mem_land(&c.b, done)
	return list
}

// Borrow the active error until its message is complete, including any
// user method and the name of the active variant.
lab_con_failed :: proc(c: ^Lab_Con, t: ^Type, failed: Lab_Con_Value) -> int {
	b := lab_mem_op(&c.b, .Room, .Obj, value = LAB_BUILDER_SIZE)
	lab_con_words(c, "sl_b_init", {b})
	if lab_says_text(t) do lab_con_show(c, b, t, failed, inside = false, plain = true)
	else {
		name := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
		lab_con_named(c, name, t, failed, failed = true)
		shown := lab_mem_op(&c.b, .Room, .Obj, value = LAB_BUILDER_SIZE)
		lab_con_words(c, "sl_b_init", {shown})
		lab_con_show(c, shown, t, failed, inside = true, plain = true)
		lab_con_words(c, "sl_out_named", {b, lab_mem_op(&c.b, .Load, .I64, name), lab_con_words(c, "sl_b_finish", {shown}, .Obj)})
	}
	return lab_con_words(c, "sl_b_finish", {b}, .Obj)
}

start_static :: proc(c: ^Lab_Con, name: string) -> int {
	append(&c.texts, name)
	return lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1)
}

// Nothing can be unwound to here.
start_stop :: proc(c: ^Lab_Con) {
	if !c.g.tasks do return
	fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_con_unwinding(c), 0))
	lab_con_words(c, "exit", {lab_mem_const(&c.b, 101)})
	lab_mem_land(&c.b, fine)
}
