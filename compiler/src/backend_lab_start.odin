package sloppy

// What runs before the program's own `main` and after it, as IR.

// The function that fills a top-level `let`'s static, with what `value` gives, and makes what it holds immortal. See emit_let_start.
lab_con_let :: proc(g: ^Gen, name, let, value: string, ct: ^C_Type, shared: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, {}, lab_box_ctype(t_void)) do return nil
	v, ok := lab_con_call(&c, value, {}, ct)
	if !ok do return nil
	if g.tasks {
		fine := lab_mem_op(&c.b, "when", "", lab_con_is(&c, lab_con_unwinding(&c), 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, fine)
	}
	lab_con_store(&c, start_static(&c, let), 0, v)
	if shared {
		lab_con_words(&c, "sl_immortal_begin", {})
		if ct.heap do lab_con_words(&c, "sl_share_add", {v.words[0]})
		else {
			c.action = .Share
			lab_mem_slot(&c.b, lab_con_room(&c, v), 0, {ct = ct, counted = true}, "")
		}
		lab_con_words(&c, "sl_immortal_end", {})
	}
	lab_con_zero(&c)
	return c.ok ? lab_con_end(&c) : nil
}

// sl_start_lets. `lets` has the name each was written with, and then its static's.
lab_con_start_lets :: proc(g: ^Gen, lets: [][2]string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, "sl_start_lets", {}, nil) do return nil
	starting := start_static(&c, "sl_starting")
	for let in lets {
		append(&c.texts, let[0])
		lab_mem_op(&c.b, "write", "", starting, lab_mem_op(&c.b, "text", "i64", len(c.texts) - 1), 0, 8)
		lab_con_words(&c, aprintf("start_%s", let[1]), {})
		start_stop(&c)
	}
	lab_mem_op(&c.b, "write", "", starting, lab_mem_const(&c.b, 0), 0, 8)
	lab_mem_op(&c.b, "return")
	return c.ok ? lab_con_end(&c) : nil
}

// Skip argv[0] and copy each remaining argument as valid UTF-8.
lab_con_arguments :: proc(c: ^Lab_Con, ct, text: ^C_Type, argc, argv: int) -> int {
	one := lab_mem_const(&c.b, 1)
	list := lab_con_new_list(c, ct, argc)
	at := lab_mem_op(&c.b, "slot", "slot", one)
	head := lab_mem_op(&c.b, "loop")
	i := lab_mem_op(&c.b, "load", "i64", at)
	done := lab_mem_op(&c.b, "unless", "", lab_mem_op(&c.b, "lt", "bool", i, argc))
	arg := lab_mem_op(&c.b, "read", "i64", lab_mem_op(&c.b, "offset", "obj", argv, i, 8), width = 8)
	copied := lab_con_words(c, "sl_string_copy_valid", {arg, lab_con_words(c, "strlen", {arg}, "i64")}, "obj")
	lab_con_push(c, list, ct, {ct = text, count = 1, room = -1, words = {copied, 0}})
	lab_mem_op(&c.b, "store", "", at, lab_mem_op(&c.b, "offset", "i64", i, one, 1))
	back := lab_mem_op(&c.b, "jump")
	c.fn.code[back].target = head
	lab_mem_land(&c.b, done)
	return list
}

// C's `main`, around the program's. `ends` is what its libraries do last, and `cycles` how many rows sl_cycle_types has.
lab_con_main :: proc(g: ^Gen, inst: ^Instance, lets: bool, cycles: int, ends: []string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	int_ct, text := lab_box_ctype(t_int), lab_box_ctype(t_string)
	if !lab_con_begin(&c, g, "main", {int_ct, int_ct}, int_ct) do return nil
	argv := c.params[1].words[0]
	c.fn.params[argv], c.fn.code[argv].kind = "obj", "obj"
	argc := lab_mem_op(&c.b, "extend", "i64", c.params[0].words[0], value = 1, width = 4)
	if cycles > 0 do lab_con_words(&c, "sl_cycles_use", {lab_entry_symbol(&c.b, "sl_cycle_types"), lab_mem_const(&c.b, cycles)})
	if g.needs_shares {
		count := lab_mem_op(&c.b, "read", "i64", start_static(&c, "sl_share_count"), width = 4)
		lab_con_words(&c, "sl_shares_use", {lab_entry_symbol(&c.b, "sl_share_types"), count})
	}
	if lets do lab_con_words(&c, "sl_start_lets", {})
	given: [1]Lab_Con_Value
	if len(inst.params) == 1 {
		ct := lab_box_ctype(inst.params[0])
		list := lab_con_arguments(&c, ct, text, argc, argv)
		given[0] = {ct = ct, count = 1, room = -1, words = {list, 0}}
	}
	ret := canon(inst.ret)
	ret_ct := lab_box_ctype(ret)
	result, ok := lab_con_call(&c, inst.name, given[:len(inst.params)], ret_ct)
	if !ok || !c.ok do return nil
	if ret.kind == .Named && ret.info == result_info {
		u, known := g.lab_mem_unions[ret_ct]
		layout, fits := lab_mem_layout(g, ret_ct)
		if !known || !fits || len(u.arms) != 2 || len(u.arms[0]) != 1 || len(u.arms[1]) != 1 do return nil
		room := lab_con_room(&c, result)
		fine := lab_mem_op(&c.b, "when", "", lab_con_is(&c, lab_mem_op(&c.b, "read", "i64", room, width = u.tag), 0))
		failed := lab_con_load(&c, room, layout.payload, u.arms[1][0].ct)
		said := lab_con_failed(&c, ret.args[1], failed)
		if !c.ok do return nil
		start_stop(&c)
		lab_con_words(&c, "sl_out_failed", {said})
		lab_con_count(&c, failed, false)
		lab_mem_op(&c.b, "return", a = lab_mem_const(&c.b, 1))
		lab_mem_land(&c.b, fine)
		kept := lab_con_load(&c, room, layout.payload, u.arms[0][0].ct)
		if !c.ok do return nil
		lab_con_count(&c, kept, false)
	} else do lab_con_count(&c, result, false)
	panicked := lab_mem_const(&c.b, 0)
	if g.tasks do panicked = lab_mem_op(&c.b, "and", "i64", lab_con_words(&c, "sl_tasks_finish", {}, "i64"), lab_mem_const(&c.b, 0xff))
	for end in ends do lab_con_words(&c, end, {})
	lab_mem_op(&c.b, "return", a = lab_con_words(&c, "sl_out_end", {panicked}, "i64"))
	return c.ok ? lab_con_end(&c) : nil
}

// Borrow the active error until its message is complete, including any
// user method and the name of the active variant. See failed_text.
lab_con_failed :: proc(c: ^Lab_Con, t: ^Type, failed: Lab_Con_Value) -> int {
	b := lab_mem_op(&c.b, "room", "obj", value = LAB_BUILDER_SIZE)
	lab_con_words(c, "sl_b_init", {b})
	if lab_says_text(t) do lab_con_show(c, b, t, failed, inside = false, plain = true)
	else {
		name := lab_mem_op(&c.b, "slot", "slot", lab_mem_const(&c.b, 0))
		lab_con_named(c, name, t, failed, failed = true)
		shown := lab_mem_op(&c.b, "room", "obj", value = LAB_BUILDER_SIZE)
		lab_con_words(c, "sl_b_init", {shown})
		lab_con_show(c, shown, t, failed, inside = true, plain = true)
		lab_con_words(c, "sl_out_named", {b, lab_mem_op(&c.b, "load", "i64", name), lab_con_words(c, "sl_b_finish", {shown}, "obj")})
	}
	return lab_con_words(c, "sl_b_finish", {b}, "obj")
}

start_static :: proc(c: ^Lab_Con, name: string) -> int {
	append(&c.texts, name)
	return lab_mem_op(&c.b, "symbol", "obj", len(c.texts) - 1)
}

// Nothing can be unwound to here.
start_stop :: proc(c: ^Lab_Con) {
	if !c.g.tasks do return
	fine := lab_mem_op(&c.b, "when", "", lab_con_is(c, lab_con_unwinding(c), 0))
	lab_con_words(c, "exit", {lab_mem_const(&c.b, 101)})
	lab_mem_land(&c.b, fine)
}
