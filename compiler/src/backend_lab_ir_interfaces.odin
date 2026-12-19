package sloppy

// Calls and conversions can be discovered in either order. Each new
// specialization fills one slot on all tables; a new table catches up
// with all the slots so far. The final tables contain only relocations.
Lab_IR_Interface :: struct {
	slots: [dynamic]Lab_IR_Slot,
	tables: [dynamic]Lab_IR_Table,
	lookups: [dynamic]^Lab_IR_Lookup,
	debug, named: bool,
}
Lab_IR_Lookup :: struct {
	target: ^Type,
	name: string,
	cases: [dynamic][2]string,
}
Lab_IR_Slot :: struct {
	key, node, method: string,
	given: []^Type,
	site: Lab_Dispatch,
}
Lab_IR_Table :: struct {
	from: ^Type,
	data: int,
	convert: string,
}

lab_ir_interface :: proc(g: ^Gen, ct: ^C_Type) -> ^Lab_IR_Interface {
	if it := g.ir_only.interfaces[ct]; it != nil do return it
	it := new(Lab_IR_Interface)
	if lab_ir_may_write() do g.ir_only.interfaces[ct] = it
	return it
}

// Asking a held value for a second interface changes only the method
// table. In particular a boxed scalar must keep its original identity.
lab_ir_lookup_case :: proc(g: ^Gen, lookup: ^Lab_IR_Lookup, table: Lab_IR_Table) -> bool {
	if !implements_here(table.from, lookup.target) do return true
	convert := lab_ir_conversion(g, table.from, lookup.target)
	if convert == "" do return false
	append(&lookup.cases, [2]string{g.ir_only.const_data[table.data].name, aprintf("vt_%s", convert)})
	return true
}

lab_ir_lookup :: proc(g: ^Gen, from, target: ^Type) -> string {
	if !lab_ir_require(g, from) || !lab_ir_require(g, target) do return ""
	src, dst := lab_ir_layout(g, from), lab_ir_layout(g, target)
	it := lab_ir_interface(g, src)
	for ask in it.lookups do if types_equal(ask.target, target) do return ask.name
	if !lab_ir_may_write() do return ""
	ask := new(Lab_IR_Lookup)
	ask.target, ask.name = target, aprintf("lab_lookup_%d_%d", src.id, dst.id)
	append(&it.lookups, ask)
	lab_log_undo(proc(a, b: rawptr) {
		it := (^Lab_IR_Interface)(a)
		for x, i in it.lookups do if x == (^Lab_IR_Lookup)(b) {
			ordered_remove(&it.lookups, i)
			break
		}
	}, it, ask)
	for table in it.tables do if !lab_ir_lookup_case(g, ask, table) do return ""
	return ask.name
}

// The intrinsic takes the held value first; the checked interface method
// takes it as self. Use that signature for discovery and argument ownership.
lab_ir_codec_method :: proc(res: Res_Call, iface: ^Type) -> Res_Call {
	f := res.f
	if f.pkg != c.prelude || f.owner != nil || (f.name != "$marshal" && f.name != "$writeJsonSpelled") do return nil
	method := iface.info.methods[f.name]
	if method == nil || len(res.slots) != len(method.params)+1 || res.slots[0] == nil do return nil
	return res_call_with(method, own_params(method), iface.args, res.slots[1:], res.slots[0], 0)
}

lab_ir_dispatch :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) {
	if res.receiver == nil || e in gf.fc.lab_dispatches do return
	iface := lab_canon(lab_body_type(l, res.receiver))
	if chain_is_optional(e) && lab_interface_option(iface) do iface = iface.args[0]
	res := res
	f, g := res.f, l.gen
	// A bound can be satisfied by another interface. Dispatch through
	// that interface's slot, with the method arguments in its own order.
	said: ^Type
	if lab_interface(iface) && f.owner != iface.info {
		res = lab_ir_bound_call(res, iface.info, &said)
		if res == nil do return
		f = res.f
	}
	if !lab_interface(iface) || f.owner != iface.info || !f.has_self || !lab_ir_require(g, iface) do return
	given, key, ok := lab_ir_method_args(res)
	if !ok do return
	ct := lab_ir_layout(g, iface)
	it := lab_ir_interface(g, ct)
	// Only the caller sees the wider bound. Other calls can use the
	// same slot directly and must still get its original result.
	use :: proc(l: ^Lab_Lowering, e: ^Expr, slot: Lab_IR_Slot, said: ^Type) {
		site := slot.site
		site.result_ret = said
		lab_ir_dispatch_need(slot.node)
		gf.fc.lab_dispatches[e] = site
	}
	for slot in it.slots {
		if slot.key != key do continue
		use(l, e, slot, said)
		return
	}
	resolve :: proc(t, iface: ^Type, f: ^Fn_Info, given: []^Type) -> ^Type {
		if t == nil do return t_void
		t := subst(t, own_params(f), iface.args)
		return lab_canon(subst(t, own_tparams(f), given))
	}
	site := Lab_Dispatch{iface = iface, slot = len(it.slots), params = make([]^Type, len(f.params))}
	for p, i in f.params {
		site.params[i] = resolve(p.type, iface, f, given)
		if !lab_ir_require(g, site.params[i]) do return
	}
	site.ret = resolve(f.ret, iface, f, given)
	if !lab_ir_require(g, site.ret) do return
	node := aprintf("ir_dispatch_%d_%d", ct.id, site.slot)
	slot := Lab_IR_Slot{key, node, f.name, given, site}
	for table in it.tables do if !lab_ir_fill_slot(g, table, slot) do return
	append(&it.slots, slot)
	// Its tables' entries name instances the function's log holds: see `lab_log_undo`.
	lab_log_undo(proc(a, _: rawptr) {
		it := (^Lab_IR_Interface)(a)
		pop(&it.slots)
	}, it, nil)
	use(l, e, slot, said)
}

lab_ir_fill_slot :: proc(g: ^Gen, table: Lab_IR_Table, slot: Lab_IR_Slot) -> bool {
	from, site := table.from, slot.site
	inst: ^Instance
	own := from.info.methods[slot.method]
	if is_wire_method(slot.method) && site.iface.info.methods[slot.method].decl.is_generated {
		// Generated interface writers use the same targets as direct
		// encoding, including primitive helpers with no self parameter.
		inst = lab_ir_wire_method(from, slot.method, slot.node)
		if inst == nil || len(inst.params) != 1+len(site.params) || !types_equal(inst.ret, site.ret) do return false
	} else {
		if own == nil do own = listed_default(from, site.iface, slot.method)
		if own == nil || !own.has_self || own.decl == nil || own.decl.body == nil || len(own_tparams(own)) != len(slot.given) ||
		   own.owner != from.info || len(own.params) < len(site.params) {return false}
		inst = lab_ir_method_instance(own, from.args, slot.given, slot.node)
	}
	if inst == nil || len(inst.params) < 1+len(site.params) || !types_equal(inst.params[0], from) do return false
	for t, i in site.params do if !types_equal(t, inst.params[i+1]) do return false
	entry := aprintf("lab_method_%s", inst.name)
	if !lab_ir_may_write() do return false
	if entry not_in g.ir_only.methods {
		lab_log_undo(proc(a, b: rawptr) {
			delete_key(&(^Lab_IR_Program)(a).methods, (^string)(b)^)
		}, g.ir_only, new_clone(entry))
	}
	g.ir_only.methods[entry] = inst
	self := lab_ir_layout(g, from)
	if !self.heap || !types_equal(inst.ret, site.ret) || len(inst.params) > 1+len(site.params) {
		name := aprintf("lab_thunk_%s_%d", table.convert, site.slot)
		convert := ""
		if !types_equal(inst.ret, site.ret) {
			if !lab_ir_require(g, inst.ret) do return false
			switch {
			case types_equal(inst.ret, from) && types_equal(site.ret, site.iface):
				// Reuse this very table, even mid-fill.
				convert = table.convert
			case lab_closure_type(inst.ret) && lab_closure_type(site.ret):
				convert = aprintf("%s_callback", name)
				g.ir_only.method_adapters[convert] = {inst.ret, site.ret}
			case lab_reply_set(site.ret):
				convert = lab_ir_conversion(g, inst.ret, site.ret)
				if convert == "" do return false
			case: return false
			}
		}
		params := make([]^C_Type, len(site.params), context.temp_allocator)
		for t, i in site.params do params[i] = lab_ir_layout(g, t)
		rest := make([dynamic]Lab_Default, context.temp_allocator)
		for i in len(site.params) ..< len(inst.params)-1 {
			if i >= len(own.decl.args) || !types_equal(inst.params[i+1], t_int) do return false
			word, ok := lab_default_int_expr(own.decl.args[i].default)
			if !ok do return false
			append(&rest, Lab_Default{lab_ir_layout(g, t_int), {kind = .Word, word = word}})
		}
		thunk := lab_con_thunk(g, name, entry, self, params, lab_ir_layout(g, inst.ret), lab_ir_layout(g, site.ret), convert, rest[:])
		if thunk == nil do return false
		g.ir_only.converters[name] = thunk
		entry = name
	}
	data := &g.ir_only.const_data[table.data]
	append(&data.refs, Lab_Datum_Ref{8*site.slot, entry, 0})
	lab_log_undo(proc(a, b: rawptr) {
		pop(&(^Lab_IR_Program)(a).const_data[int(uintptr(b))].refs)
	}, g.ir_only, rawptr(uintptr(table.data)))
	return true
}

lab_ir_vtable :: proc(g: ^Gen, name: string, from: ^Type, src, dst: ^C_Type) -> string {
	if from.kind != .Named && from.kind != .Prim || from.info == nil || len(from.args) != len(from.info.params) do return ""
	if !src.heap && src.held == "" {
		if src.rc do return ""
		lab_door(.Layout_Memo, src)
		defer lab_door_close()
		src.held = src.lab_id
	}
	it := lab_ir_interface(g, dst)
	// The table is numbered by its place among the constants: see `Lab_Taint`.
	lab_log_taint(.Constant)
	table := Lab_IR_Table{from, len(g.ir_only.const_data), name}
	data := Lab_Datum{name = aprintf("vt_%s", name), fixed = true}
	conv := lab_con_as_interface(g, name, src, dst, data.name)
	if conv == nil do return ""
	append(&g.ir_only.const_data, data)
	for slot in it.slots do if !lab_ir_fill_slot(g, table, slot) do return ""
	append(&it.tables, table)
	g.ir_only.converters[name] = conv
	// Publish before following lookups: A can ask for B and B for A.
	for ask in it.lookups do if !lab_ir_lookup_case(g, ask, table) do return ""
	if it.debug {
		seen := make(map[^Type]bool, context.temp_allocator)
		if !lab_ir_show(g, from, &seen, true) do return ""
	}
	return name
}

lab_ir_method_entry :: proc(g: ^Gen, name: string, inst: ^Instance, body: ^Lab_Function, entries: ^[dynamic]Lab_Function) -> bool {
	// A vtable always consumes its arguments. Keep the direct body's
	// borrowed ABI private to this entry.
	target := inst^
	target.name, target.lent_name = name, aprintf("%s_lent", name)
	params := make([]^C_Type, len(inst.params), context.temp_allocator)
	for t, i in inst.params do params[i] = lab_ir_layout(g, t)
	entry := lab_con_entry(g, inst, target.lent_name, body)
	owned := lab_con_owned(g, &target, lab_ir_layout(g, inst.ret), params)
	if entry == nil || owned == nil do return false
	append(entries, entry^, owned^)
	return true
}
