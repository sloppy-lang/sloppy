package sloppy

import "core:slice"
import "core:strings"

// Set before loading any packages, including cached generators.
ir_only_build: bool
ir_only_release: bool
// A strict `-g` build: unoptimized through the LLVM writer's debug parts, with lines (see lab_ir_symbols_writer).
ir_only_symbols: bool

// Whether a build gives the writer lines: every strict debug build, as stock's has line tables, and a release build with `-g`. Without them
// a release part's IR, and so its key and object, is what it was before there were lines.
lab_line_tables: bool
// Whether a function without lines still has a subprogram, by the name lab_frame_name gives it, and the entry as `main`: in a build with
// line tables a debugger or a sanitizer is asked to read, `-g` or `--release` with `-g` or a sanitizer. Code inlined into one then keeps
// its own frames. A plain debug build's are as they were.
lab_frame_names: bool
// `--no-packed-relocs`: a release build's relative relocations as they were, as stock's has them then. See packs_relocations.
lab_unpacked: bool

Lab_IR_Runner :: struct {
	runtime, plugin, binary, problem: string,
	release: bool,
	// For a check, which builds nothing: an answer that can't be given leaves that value for when the program runs, and that loop a loop,
	// as the C rule runner's does, and the rest are taken. A build refuses them all.
	checking: bool,
}

// No text generator participates in this walk. A call must name a body,
// an intrinsic, a layout operation, or an independently checked import.
Lab_IR_Program :: struct {
	module: Lab_Module,
	release: bool, // an optimized build: the count changes are inline, as sloppy.h's are
	entry: string,
	rule_entries: []string,
	imports: map[^Fn_Decl]string,
	facts: ^Lab_IR_Facts, // what the prepared headers say, for this build alone
	symbols: map[string]string,
	shapes: map[string]Lab_Shape,
	gen: ^Gen,
	stopped: Not_Built, // where the last pass stopped, at something the lowering can't make yet, which a build says as an error there
	unicode: bool,
	bundles: map[string]map[string]string,
	codecs: map[^Instance]^Instance,
	choices: map[^Instance]Builtin_Choice,
	argv: ^C_Type,
	main_result: ^C_Type,
	layouts: map[string]^C_Type,
	ready: map[^C_Type]bool,
	active: map[^C_Type]bool,
	converters: map[string]^Lab_Function,
	methods: map[string]^Instance,
	method_adapters: map[string][2]^Type,
	interfaces: map[^C_Type]^Lab_IR_Interface,
	equalities: map[^C_Type]bool,
	orders: map[int]^Lab_Function,
	builtins: map[string]^Instance,
	decimals: map[string]Lab_Decimal,
	shows: map[int]^Type,
	cuts: [dynamic]^C_Type,
	cut_needed: map[^C_Type]bool,
	show_methods: map[struct {t: ^Type, f: ^Fn_Info}]^Instance,
	starts: []^Binding,
	globals: map[string]string,
	const_bindings: map[^Binding]string,
	const_objects: map[string]bool,
	const_data: [dynamic]Lab_Datum,
	unasked: map[^Instance]Lab_IR_Unasked, // parameters whose default is `[]`: see backend_lab_unasked.odin
	unasked_flags: map[string]Lab_IR_Unasked_Flag,
	unasked_settled: bool,
	empty_lists: map[string]Lab_Datum,
	lambdas: map[string]Lab_IR_Lambda,
	lambdas_in: map[u64]int, // how many of each function's with the same words have been made, which names the next: see `lab_ir_lambda`
	blocks: map[Lab_IR_Block]i32, // where each block met in naming a lambda ends: see `lab_ir_block_end`
	traces: [dynamic]Lab_IR_Trace,
	shares: [dynamic]Lab_Share_Row,
	direct: map[string]Lab_Direct, // what the bodies do themselves rather than call: see Lab_Module
	helpers: [3]int, // how many helpers resolution built, how many of those off the main thread, and how many of those again on it
}

// A helper resolution builds off the main thread changes nothing shared: see lab_ir_helpers. Where it would, or where it reads what
// another helper may have made before it, it's marked to be built again, in order, on the main thread, where it does what it does.
Lab_IR_Spec :: struct {
	tainted: bool,
	traces:  [dynamic]Lab_IR_Trace, // rows for what it made, which the main thread adds to the program's in order
	shares:  [dynamic]Lab_Share_Row,
	const_data: [dynamic]Lab_Datum,
}

// The helper being built off the main thread, if this is such a thread. Its context says so.
lab_ir_spec :: #force_inline proc() -> ^Lab_IR_Spec {
	return (^Lab_IR_Spec)(context.user_ptr)
}

// Whether this is the main thread, which may keep what it works out for later.
lab_ir_keeps :: #force_inline proc() -> bool {
	return context.user_ptr == nil
}

// Whether what follows may change what's shared: on a thread building a helper it may not, and the helper is built again in order.
lab_ir_may_write :: #force_inline proc() -> bool {
	s := lab_ir_spec()
	if s == nil do return true
	s.tainted = true
	return false
}

// What's left of a body once it's lowered, published into the program's tables: `lab_ir_publish_ready`, which can still refuse it, and
// then `lab_ir_publish_commit`, which only adds to them.
lab_ir_publish :: proc(l: ^Lab_Lowering) -> bool {
	if !lab_ir_publish_ready(l) do return false
	lab_ir_publish_commit(l)
	return true
}

// A body lowered while a strict pass lowers a function: published now, or, while the function's log is kept, ready now and published with
// the rest of the function's log, in the order it was lowered in (`Lab_Fn_Log`). Its storage is given back then.
lab_ir_lowered :: proc(l: ^Lab_Lowering) -> bool {
	if !lab_ir_publish_ready(l) do return false
	log := lab_logging()
	if log == nil {
		lab_ir_publish_commit(l)
		return true
	}
	l.logged = true
	append(&log.published, Lab_Logged_Publish{body = l})
	lab_redo_body_done()
	return true
}

// What can still refuse a body: the layouts its sites need, and whether what it reads is there. It writes only what's worked out once and
// kept (layouts, conversions), and the body's own sites, as they're made ready.
lab_ir_publish_ready :: proc(l: ^Lab_Lowering) -> bool {
	g := l.gen
	if l.fn.display != "" && ir_only_symbols do lab_record_names(l)
	for cleanup in l.cleanups {
		if !lab_ir_publish_ready(cleanup) do return false
	}
	for site in l.decimals {
		if !lab_ir_require(g, t_decimal) do return false
	}
	for _, site in l.dispatches {
		if site.name != "" do return false
		if site.ask.target != nil && (!lab_ir_require(g, site.iface) || !lab_ir_require(g, site.ask.target)) do return false
	}
	for _, site in l.externs {
		if site.f == nil || site.name == "" || g.ir_only.imports[site.f.decl] != site.name do return false
	}
	for _, global in l.globals {
		if global not_in g.let_of && !g.ir_only.const_objects[global] && global not_in g.ir_only.unasked_flags do return false
	}
	// More than one operation can need the same unsupported layout.
	// Publish in a stable order so both writers report the same first use.
	for name in lab_site_names(l.results) {
		part := l.results[name]
		if !lab_ir_prepare_result(g, &part) {
			if l.gap != nil {
				l.gap.reason, l.gap.detail = "layout", aprintf("%v %s", part.op, type_name(part.type))
				if part.from != nil do l.gap.detail = aprintf("%s from %s", l.gap.detail, type_name(part.from))
			}
			return false
		}
		l.results[name] = part
	}
	return true
}

// Adds a body that's ready, and its sites, to the program: its literals are numbered here, in the order bodies are published.
lab_ir_publish_commit :: proc(l: ^Lab_Lowering) {
	g := l.gen
	for cleanup in l.cleanups do lab_ir_publish_commit(cleanup)
	for site in l.math do lab_math_bridge(g, site)
	for site in l.conversions do lab_conversion_bridge(g, site)
	for site in l.decimals do g.ir_only.decimals[site.name] = site
	for name, list in l.lists do g.lab_lists[name] = list
	for name, part in l.unions do g.lab_unions[name] = part
	for name, closure in l.closures do g.lab_closures[name] = closure
	for name, site in l.dispatches do g.lab_dispatches[name] = site
	for name, inst in l.option_abis {
		if inst != nil && inst.name in g.ir_only.builtins do g.ir_only.builtins[name] = inst
	}
	// A checked builtin that gives an aggregate, as `Decimal.fromFloat`'s option and what a `List<Decimal>`'s `first().expect(…)` has in it,
	// is its builtin body at its own site too.
	for name, part in l.results {
		if part.op == .Call && part.instance != nil && part.instance.name in g.ir_only.builtins &&
		   (lab_decimal_checked(part.instance.f) || lab_mutlist_checked(part.instance.f) || lab_expect(part.instance.f)) {
			g.ir_only.builtins[name] = part.instance
		}
	}
	for name, site in l.externs do g.lab_externs[name] = site
	for name, global in l.globals do g.ir_only.globals[name] = global
	for name, part in l.results do g.lab_results[name] = part
	for name, t in l.formats do g.lab_shown[name] = t
	for name, message in l.same_panics do g.lab_same_panics[name] = message
	for name, t in l.assert_formats do g.lab_shown[name] = t
	for name, shape in l.shapes do g.ir_only.shapes[name] = shape
	for id, i in l.literal_ops do l.fn.code[id].a = lab_data_id(g, l.literals[i], l.literal_records[i])
	lab_hand_over(&l.fn)
	append(&g.lab, lab_freeze(l.fn))
}

// Main names its error and prefers debug. Result.expect interpolates the
// error after the caller's explanation, so it prefers toString instead.
lab_ir_result :: proc(g: ^Gen, t: ^Type, main: bool) -> bool {
	if !lab_result_type(t) || !lab_ir_require(g, t) do return false
	seen := make(map[^Type]bool, context.temp_allocator)
	return lab_ir_show(g, t.args[1], &seen, inside = main && !lab_says_text(t.args[1]))
}

// Some result kinds have their own expression walk, bypassing lab_expr.
lab_ir_expecting :: proc(l: ^Lab_Lowering, res: Res_Call) -> bool {
	return l.gen.ir_only != nil && lab_expect(res.f) && (res.f.owner == result_info ||
	       res.receiver != nil && lab_result_option(lab_body_type(l, res.receiver)))
}

lab_ir_expect :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	if res.receiver == nil || len(res.slots) != 1 || res.slots[0] == nil do return
	t := lab_canon(lab_body_type(l, res.receiver))
	nested := lab_result_option(t)
	if nested {
		if !lab_ir_require(l.gen, t) do return
	} else if !lab_ir_result(l.gen, t, false) do return
	value := t.args[0]
	kind := value.kind == .Void ? .I64 : lab_result_value_kind(value)
	if kind == .Void || value.kind == .Never do return
	box: int
	if nested do box = lab_field_value(l, res.receiver) or_return
	else do box = lab_result_expr(l, res.receiver) or_return
	why := lab_expr(l, res.slots[0]) or_return
	// The adapter borrows both operands, but expect owns them in source.
	if l.assert_values != nil do lab_ir_assert_taken(l, res, {t, t_string})
	name := aprintf("fn_expect_%s_%d", gf.fc.name, len(l.fn.calls))
	call := Lab_Call{instance = name, result = kind, params = slice.clone([]Lab_Kind{.Obj, .Str}),
	                 args = slice.clone([]int{box, why}), takes = make([]bool, 2),
	                 records = slice.clone([]string{"", lab_record_key(t), ""})}
	if kind == .Obj do call.records[0] = lab_record_key(value)
	return lab_text_call(l, e, call), true
}

lab_ir_list :: proc(g: ^Gen, t: ^Type) -> (string, bool) {
	t := lab_canon(t)
	if t.kind != .Named || len(t.args) != 1 || !(is_list(t.info) || is_table(t.info)) do return "", false
	if !lab_ir_require(g, t) do return "", false
	return lab_ir_layout(g, t).lab_id, true
}

lab_ir_site :: proc(fn: Lab_Function, site: int) -> string {
	for op in fn.code do if op.op == .Call && op.a == site do return aprintf("%s:%d", fn.file, op.line)
	return ""
}

lab_ir_codec :: proc(f: ^Fn_Info) -> bool {
	if f.pkg != c.prelude || f.owner != nil || f.decl.body == nil do return false
	for prefix in ([]string{"$writeJson", "$readJson", "$json", "$marshal", "$unmarshal", "$decodeJson", "$encodeJson"}) {
		if strings.has_prefix(f.name, prefix) do return true
	}
	switch f.name {
	case "$ruleSaid", "$ruleInt", "$ruleFloat", "$ruleJson", "$ctSaid", "$source", "$sourceFields", "$sourceHeld":
		return true
	case "$brokeRule", "$madeFromDefaults", "$whole", "$nothing", "$keyStep", "$none", "$tamed", "isNumeral": return true
	case "$part", "$shownWire", "$wireShown", "$number", "$numbered", "$wireFloat", "$unionKind", "$wireKind": return true
	case "$encodeWire", "$unbased", "$decodeSpelled", "$decoding", "$spellable", "$spell", "$respell", "$decodingText",
	     "$isNumber", "$keyOf", "$isName", "$placeOf", "$pieceOf", "$cutPiece", "$written", "$writtenOut", "$oneOf", "$tagOf", "$object",
	     "$field", "$has", "$passed", "$tupleItems", "$tupleItem": return true
	}
	return false
}

lab_ir_prelude :: proc(f: ^Fn_Info) -> bool {
	if f.pkg != c.prelude || f.decl.body == nil do return false
	if f.decl.rule_of != nil && lab_generated_body(f) do return true
	if lab_ir_codec(f) || f.owner != nil && f.owner.name == "$Decoding" do return true
	if f.owner == nil {
		switch f.name {
		case "$fractionText", "$roundTo", "$digitsFrom", "$shared", "$share", "$leadShared", "$runShared", "$undoInside", "$unit", "$draw": return true
		case "$htmlEscape", "$htmlText", "$htmlMaybe", "$htmlAll", "$htmlUrl", "$safeHtml": return true
		case "$notPatchable", "$canBeNone", "$keeps", "$dotted": return true
		case "$temp", "$tempDir", "$walk", "$fsDone", "$fsKind", "$fsInfo", "$fsCopy",
		     "$globFrom", "$globJoin", "$globWild", "$globBraces", "$globMatch", "$pathParts", "$globParts",
		     "$globPart", "$globClassEnd", "$globClassHas": return true
		// `any<T>()` in a `sim test`, which runtime/any.c draws for: see generated_inputs.odin.
		case "any", "$anyOf", "$anyBytes", "$anyUuid", "$anyMaybe", "$anyResult", "$anyList", "$anyMap", "$anySet", "$anyUnion",
		     "$anyFields", "$anyWithin", "$boundsOf", "$floatAfter": return true
		}
		return false
	}
	if f.owner.is_prelude && f.owner.name == "Choices" do return true
	switch lab_ir_builtin_key(f) {
	case "program.waitForStop", "program.stopSignal", "program.StopSignal.number", "Html.toString": return true
	case "Range.contains", "Range.isEmpty": return true
	case "Scope.parallel", "Task.wait", "Task.core", "Task.all", "Task.allSettled": return true
	case "TaskLocal.get", "TaskLocal.enter", "TaskLocal.holding", "Restore.done": return true
	case "Refusal.of", "Refusal.toString", "Refusal.debug", "fs.Info.dangling", "Value.$describe": return true
	case "Cancel.new", "Cancel.after", "Cancel.cancel", "Cancel.cancelled", "Cancel.timedOut", "Cancel.$watch", "Cancel.$unwatch",
	     "Cancel.left", "Cancel.run", "Cancel.$held", "Cancelled.toString": return true
	case "Atom.new", "Atom.leaf", "Atom.get", "Atom.set", "Atom.update", "Atom.modify", "Atom.$changed",
	     "Channel.recvWithin",
	     "Counter.new", "Counter.get", "Counter.set", "Counter.add":
		return true
	}
	if f.owner.name == "FieldChange" || f.owner.name == "NestedChange" || f.owner.name == "FieldPath" || f.owner.name == "Uuid" || f.owner.name == "SharedMap" do return true
	if f.owner == redacted_info {
		switch f.name {
		case "new", "reveal", "toString": return true
		}
		return false
	}
	if f.owner.name == "Duration" do return lab_duration_location(f) || f.name == "nanos" || f.name == "parse" || f.has_self
	if !f.has_self {
		if f.owner == bytes_info do return f.name == "of" || f.name == "fromBase64" || f.name == "fromBase32" || f.name == "fromHex"
		if f.owner.name == "MutBytes" do return f.name == "withCapacity"
		if f.owner.name == "fs" {
			switch f.name {
			case "writeBytes", "createBytes", "appendBytes", "createTempFile", "createTempDir", "walk", "glob",
			     "info", "listInfo", "space", "setMode", "removeTree", "copy", "move": return true
			}
		}
		return f.owner.name == "env" && f.name == "all"
	}
	if f.owner.name == "Channel" do return f.name == "send" || f.name == "sendIfOpen" || f.name == "trySend" || f.name == "sendOrClose"
	if f.owner == template_info || f.owner == html_template_info do return f.name == "render" || f.name == "text"
	return is_list(f.owner) || f.owner == result_info || f.owner == option_info ||
	       f.owner.kind == .Prim || f.owner == bytes_info || f.owner.name == "MutBytes" || f.owner == chars_info || f.owner == graphemes_info || is_table(f.owner)
}

lab_ir_builtin_key :: proc(f: ^Fn_Info) -> string {
	return tprintf("%s.%s", f.owner == nil ? "" : f.owner.name, f.name)
}

// Calls and function values both reach the checked specialization through
// lab_ir_instance. Only that specialization has an ordinary body.
lab_ir_template_body :: proc(f: ^Fn_Info) -> bool {
	// A named schema's set query is a generated method. Its selected
	// match-type arm still has to pass lab_sql_entry and lab_sql_query.
	if f.decl.is_generated && !(lab_sql_body(f) && f.has_self && f.owner != nil &&
	   f.owner.database != nil && f.owner.database.pkg == c.sql_engines["sqlite"]) {
		return false
	}
	return !f.decl.is_extern && f.decl.body != nil && f.taken == nil &&
	       f.default_of == nil && (f.owner == nil || f.owner.kind != .Interface)
}

// The same last read can be a direct argument, an indirect argument
// or the payload of a constructor. Assertions keep values for diagnostics.
lab_ir_move_argument :: proc(l: ^Lab_Lowering, arg: ^Expr) {
	if l.gen.ir_only == nil || l.assert_values != nil || arg == nil || !lab_moves(l, arg) do return
	if local, ok := arg.res.(Res_Local); ok && local.binding in l.move_bindings do gf.fc.lab_moves[arg] = true
}

// What's lent in place is read at the call, after what's beside it, so the checker's last read can be one that's worked out first here, as
// `d` is in `d.slice(d.length - 3)`. Moved then, what's beside it would read an empty slot, so it stays where it is when something beside it
// names it. Alone, it's moved, and the call ends what owned it, as `Weak.new(item)` does in stock.
@(private = "file")
lab_ir_move_lent :: proc(l: ^Lab_Lowering, e: ^Expr, res, lending: Res_Call, arg: ^Expr, index: int) {
	if arg == nil do return
	call, _ := e.v.(Call)
	local, is_local := arg.res.(Res_Local)
	offset := lending.f.has_self ? 1 : 0
	if is_local && local.binding != nil && (index < offset || index - offset < len(lending.slots)) && lends_in_place(call, lending, index) {
		if index >= offset && res.receiver != nil && res.receiver != arg && lab_may_read(res.receiver, local.binding) do return
		for other in res.slots do if other != nil && other != arg && lab_may_read(other, local.binding) do return
	}
	lab_ir_move_argument(l, arg)
}

// Whether working out `e` can read `b`: true for anything not looked into.
@(private = "file")
lab_may_read :: proc(e: ^Expr, b: ^Binding) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name:
		return false
	case Ident:
		local, ok := e.res.(Res_Local)
		return !ok || local.binding == b
	case String_Lit:
		for part in v.parts do if lab_may_read(part, b) do return true
		return false
	case List_Lit:
		for item in v.items do if lab_may_read(item, b) do return true
		return false
	case Field_Expr:
		return lab_may_read(v.base, b)
	case Index_Expr:
		return lab_may_read(v.base, b) || lab_may_read(v.index, b)
	case Binary:
		return lab_may_read(v.left, b) || lab_may_read(v.right, b)
	case Unary:
		return lab_may_read(v.value, b)
	case Call:
		if res, ok := e.res.(Res_Call); ok {
			if lab_may_read(res.receiver, b) do return true
			for slot in res.slots do if lab_may_read(slot, b) do return true
			return false
		}
	}
	return true
}

lab_ir_callee :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) {
	// The checker marked lends on the original declaration. An overload
	// selected below can borrow differently and can add default arguments.
	lending := res
	res := res
	f := res.f
	if e in gf.fc.lab_calls || f.decl == nil || len(res.slots) != len(f.params) {return}
	if f.owner != nil && f.owner.kind == .Interface {
		if call := lab_ir_bound_call(res); call != nil {
			res, f = call, call.f
			gf.fc.lab_kept[e] = call.slots
		} else {
			lab_ir_dispatch(l, e, res)
			return
		}
	}
	if len(l.move_bindings) > 0 {
		lab_ir_move_lent(l, e, res, lending, res.receiver, 0)
		offset := lending.f.has_self ? 1 : 0
		for arg, i in res.slots do lab_ir_move_lent(l, e, res, lending, arg, i + offset)
	}
	builtin := f.pkg == c.prelude && f.decl.body == nil
	private_cell, database_cast, log_cast := false, false, false
	codec := false
	if builtin {
		switch lab_ir_builtin_key(f) {
		case ".$writeJson", ".$writeJsonSpelled", ".$readJson", ".$readJsonSpelled", ".$marshal", ".$unmarshal", ".$wireOf":
			codec = true
		case ".$shownDepth":
			if !l.gen.tasks && !l.gen.shown_declared {
				lab_log_taint(.Constant)
				l.gen.shown_declared = true
				append(&l.gen.ir_only.const_data, Lab_Datum{name = "sl_shown_depth", bytes = make([]u8, 8)})
			}
		case ".$absent", ".$isAbsent":
			// JSON's missing field is a Null with its own identity.
			if !l.gen.absent_declared {
				lab_log_taint(.Unit)
				l.gen.absent_declared = true
				append(&l.gen.lab_units, Lab_Unit{name = "sl_absent", tag = 0})
			}
		case "Channel.bounded":
			// lab_bounded has its own site-specific constructor.
			l.gen.needs_tasks = true
			return
		case ".$locals", ".$setLocals", ".$same":
			// One slot, per task where there are tasks. Without them it's a slot of the program's, as `$shownDepth`'s is, so a program
			// that uses a `TaskLocal` (as `log` does) and no tasks doesn't link the scheduler: see lab_con_builtin.
			if !l.gen.tasks && f.name != "$same" && !l.gen.locals_declared {
				lab_log_taint(.Constant)
				l.gen.locals_declared = true
				append(&l.gen.ir_only.const_data, Lab_Datum{name = "sl_locals", bytes = make([]u8, 8)})
			}
			private_cell = true
		case ".$as", ".$atomRead", ".$atomReadDone", ".$atomWriteBegin", ".$atomWriteEnd", ".$atomMakeLeaf":
			if f.name == "$as" && is_sql_pkg(gf.emitting.f.pkg) {
				database_cast = true
			} else if f.name == "$as" && gf.emitting.f.library == "log" {
				log_cast = true
			} else {
				if l.private_owner == nil do return
				private_cell = true
			}
		case ".$parallelStart", ".$parallelFor", ".$parallelWait":
			l.gen.needs_tasks = true
			if f.name != "$parallelWait" do l.gen.needs_shares = true
			if !l.gen.tasks do return
		case ".$holdStill", "Scope.spawn", "Scope.onEnd", "Scope.cancel", "Channel.$send", "Channel.$sendIfOpen",
		     ".$cancelNew", ".$cancelCancel", ".$cancelState", ".$cancelDue", ".$cancelRun", ".$cancelWatch", ".$cancelUnwatch", ".$cancelHeld",
		     "Channel.$trySend", "Channel.recv", "Channel.close", "Channel.$isClosed", "Channel.$recvWithin",
		     ".catchPanic", ".yield", ".sleep", ".$clockNanos", "program.stopping", "program.stop", "program.$stopSignal", "program.$waitForStop",
		     ".$fixtureUse", ".$fixtureHostGive", ".$fixtureHostSkip", ".snapshot":
			if f.name == "spawn" && len(res.slots) > 1 && res.slots[1] != nil do l.gen.needs_shares = true
			l.gen.needs_tasks = true
			if !l.gen.tasks do return
		// Once, or runtime/counters.c's loop: a test program that measures has no tasks for it, as the C backend's hasn't (lab_con_bench).
		case ".bench":
		case ".$isShared", ".$markShared":
			if !l.gen.tasks && !lab_atom(l.private_owner) && !lab_shared_map(l.private_owner) do return
		case ".debug", ".hashOf", ".nameOfValue", "env.get", "env.$name", "string.checkOffset", "string.peek":
		// What `any` draws with, from runtime/any.c, which the kit has as any.o for a program with a `sim test`: see lab_ir_any_used.
		case ".$anyRefused", ".$anySize", ".$anyDraw", ".$anyDrawAs", ".$anyLabel", ".$anyTelling", ".$anyTell", ".$anyGaveUp", ".$ruleBound":
		case "stdin.readAll", "stdin.readBytes", "stdin.readLine", "stdin.readFromC", "stdout.flush", "stdout.write", "stderr.print", "stderr.write", ".exit",
		     "fs.readText", "fs.readBytes", "fs.readAt", "fs.writeText", "fs.create", "fs.append", "fs.sync",
		     "fs.list", "fs.$entries", "fs.exists", "fs.isFile", "fs.isDir", "fs.realPath", "fs.mtime", "fs.size",
		     "fs.rename", "fs.remove", "fs.mkdir", "fs.$makeTemp", "fs.$run":
		case "Bytes.slice", "Bytes.toMut", "Bytes.join", "MutBytes.empty", "MutBytes.$withCapacity",
		     "MutBytes.$push2", "MutBytes.$push4", "MutBytes.$push8", "MutBytes.zeroed", "MutBytes.push",
		     "MutBytes.pushAll", "MutBytes.slice", "MutBytes.truncate", "MutBytes.freeze":
		case "Map.empty", "MutMap.empty", "Set.empty", "MutSet.empty",
		     "Map.put", "MutMap.put", "Set.add", "MutSet.add", "MutMap.freeze", "MutSet.freeze",
		     "Map.get", "MutMap.get", "Map.has", "MutMap.has", "Set.has", "MutSet.has",
		     "Map.remove", "MutMap.remove", "Set.remove", "MutSet.remove", "MutMap.clear", "MutSet.clear",
		     "Map.keys", "MutMap.keys", "Map.values", "MutMap.values", "Set.toList", "MutSet.toList",
		     "Map.entries", "MutMap.entries":
		case "string.words", "string.lines", "string.split", "List.empty", "List.add", "MutList.empty":
			result := lab_body_type(l, e)
			if chain_is_optional(e) && lab_ref_option(result) do result = result.args[0]
			if _, ok := lab_ir_list(l.gen, result); !ok do return
		case "List.toMut", "MutList.freeze":
			if res.receiver == nil do return
			receiver, result := lab_body_type(l, res.receiver), lab_body_type(l, e)
			// In an optional chain both are the chain's options; the
			// method is instantiated for what they hold, as below.
			if chain_is_optional(e) {
				if p := prune(receiver); p != nil && p.kind == .Named && p.info == option_info && len(p.args) == 1 do receiver = p.args[0]
				if lab_ref_option(result) do result = result.args[0]
			}
			if _, ok := lab_ir_list(l.gen, receiver); !ok do return
			if _, ok := lab_ir_list(l.gen, result); !ok do return
		case "Bytes.new":
			if len(res.slots) != 1 || res.slots[0] == nil do return
			if _, ok := lab_ir_list(l.gen, lab_body_type(l, res.slots[0])); !ok do return
		case "Bytes.toTextLossy", "string.replace", "string.$asciiLower", "string.$asciiUpper",
		     "string.$asciiTrim", "string.$asciiTrimStart", "string.$asciiTrimEnd", "string.lastIndexOf",
		     "Char.code", "Char.fromCode", "string.toInt", "string.toFloat", "Bytes.toText",
		     "Option.expect", "float.floor", "float.ceil", "float.round", "float.bits", "float.fromBits",
		     "float.bits32", "float.fromBits32", "float.roundToInt":
		case "string.$unicodeLower", "string.$unicodeUpper", "string.$unicodeTrim", "string.$unicodeTrimStart",
		     "string.$unicodeTrimEnd", "string.caseFold", "string.equalsIgnoringCase", "string.$normalize", "Char.$unicode",
		     "Char.$unicodeCase", "Char.isWhitespace":
			l.gen.ir_only.unicode = true
		case "List.join", "List.sortedBy", "MutList.push", "MutList.clear", "MutList.set", "MutList.insert", "MutList.remove",
		     "List.get", "MutList.get", "MutList.pop":
			if res.receiver == nil do return
			receiver := lab_body_type(l, res.receiver)
			// An optional chain unwraps the receiver before the checked
			// method is instantiated, while res.receiver still has the
			// optional type of the chain's base.
			if chain_is_optional(e) {
				if p := prune(receiver); p != nil && p.kind == .Named && p.info == option_info && len(p.args) == 1 {
					receiver = p.args[0]
				}
			}
			if _, ok := lab_ir_list(l.gen, receiver); !ok do return
		case: return
		}
	} else if lab_decimal_builtin(f) {
		if f.name != "$read" && f.name != "fromFloat" do return
		builtin = true
	} else if lab_ir_prelude(f) {
		ready_body(f)
	} else if f.decl.reads_types {
		// find_instance specializes at gf.at. A forwarded comptime
		// parameter without a list here leaves a checked runtime loop.
		if !lab_ir_template_body(f) do return
	} else {
		if f.pkg == c.prelude || !lab_plan_named(res, caller_site = true) do return
		// Checked Sloppy in a bundled library uses the same entry ABI.
		// Any foreign dependency must still have an independent import.
		body := f.taken != nil ? f.taken : f
		if body.pkg.lib != nil do ready_body(body)
		if !lab_ordinary_body(body, concrete = f.taken != nil || about_caller(f) || f.check_moves || f.decl.is_generated) &&
		   !(f.state == .Done && lab_sql_body(f)) {return}
	}
	gf.at = e
	to := make([]^Type, len(res.to))
	for t, i in res.to {
		to[i] = lab_plan_type(t)
		if !lab_result_closed(to[i]) do return
	}
	if f.pkg == c.prelude && f.owner != nil && f.owner.name == "Atom" && (f.name == "new" || f.name == "leaf") {
		for t in to do if !is_shareable(t) || holds_connection(t) do return
	}
	lab_ir_widen_handed(to, res.asks)
	if codec {
		if len(to) != 1 do return
		if to[0].kind == .Set && f.name == "$wireOf" do return
		// A type inferred only from an omitted argument defaults to never.
		// marshal_target_of uses the void codec for this unit layout.
		if to[0].kind == .Never && f.name != "$wireOf" do to[0] = t_void
		if lab_interface(to[0]) {
			if !to[0].info.asks_marshal do return
			// Plain JSON goes through the checked $writeJsonVia body.
			// Its $marshal call and the spelled writer use typed slots.
			if f.name != "$writeJson" {
				if method := lab_ir_codec_method(res, to[0]); method != nil do lab_ir_dispatch(l, e, method)
				return
			}
		}
	}
	inst := lab_ir_instance(f, res.from, to, called = true)
	if codec && to[0].kind == .Set && f.name != "$readJson" && f.name != "$readJsonSpelled" {
		if !lab_ir_union_codec(l.gen, inst, to[0]) do return
	} else if codec {
		target := lab_ir_codec_target(inst)
		if target == nil || target == inst || len(target.params) != len(inst.params) || !types_equal(target.ret, inst.ret) do return
		for t, i in inst.params do if !types_equal(t, target.params[i]) do return
		l.gen.ir_only.codecs[inst] = target
	}
	if private_cell {
		body := gf.emitting
		if body.name == "" do body = body.asked_by
		if body == nil || body.f.pkg != c.prelude || !lab_private_builtin(body, inst) do return
	}
	if database_cast && !lab_sql_any(gf.emitting, inst) && !lab_pool_cast(gf.emitting, inst) do return
	if log_cast && !lab_private_builtin(gf.emitting, inst) do return
	if node, ok := e.v.(Call); ok {
		offset := f.has_self ? 1 : 0
		for t, i in inst.params {
			arg := i < offset ? res.receiver : res.slots[i-offset]
			if arg == nil || !lends_in_place(node, lending, i) do continue
			gf.fc.lab_lent[arg] = true
			if lab_movable_owner(t) && lab_db_local(l, arg) {
				gf.fc.lab_db_lent[arg] = true
				if lab_moves(l, arg) && l.assert_values == nil do gf.fc.lab_db_moves[arg] = true
			}
		}
	}
	gf.fc.lab_calls[e] = inst
	if !builtin do lab_ir_unasked_call(inst, f, res.slots)
	if builtin {
		for t in inst.params do if !lab_ir_require(l.gen, t) do return
		if !lab_ir_require(l.gen, inst.ret) do return
		if f.owner == nil && f.name == "debug" {
			seen := make(map[^Type]bool, context.temp_allocator)
			if len(inst.params) != 5 || !lab_ir_show(l.gen, inst.params[0], &seen, true) do return
			l.gen.cut_used = true
		}
		if f.owner == list_info && f.name == "sortedBy" {
			if lab_ir_order(l.gen, inst.to[len(inst.to)-1]) == "" do return
		}
		if f.owner == list_info && f.name == "join" {
			seen := make(map[^Type]bool, context.temp_allocator)
			if !lab_ir_show(l.gen, inst.params[0].args[0], &seen) do return
		}
		l.gen.ir_only.builtins[inst.name] = inst
	}
}

// The prepared driver for the program's SQL engines: SQLite, PostgreSQL or
// both, where the shared header asks each connection for its engine.
lab_ir_sql_driver :: proc() -> string {
	pg, sqlite := c.sql_engines["postgres"] != nil, c.sql_engines["sqlite"] != nil
	if len(c.sql_engines) != (pg ? 1 : 0) + (sqlite ? 1 : 0) do return ""
	return pg && sqlite ? "pg-sqlite" : pg ? "pg" : sqlite ? "sqlite" : ""
}

// The engine whose part of dynamicsql a strict build links, or "".
lab_ir_dynamic_engine :: proc() -> string {
	if lab_ir_sql_driver() == "" || c.sql_engines[c.sql_engine] == nil do return ""
	return c.sql_engine
}

// Only the bundled declarations can select a runtime ABI. Compare their
// resolved types with independent header facts before emitting any objects.
lab_ir_bundled :: proc(f: ^Fn_Info) -> bool {
	if f == nil || f.pkg == nil || f.decl == nil || !f.decl.is_extern do return false
	if f.library == "dynamicsql" {
		// Its engine part is the program's first engine's, as in build_library.
		engine := lab_ir_dynamic_engine()
		primary := c.sql_engines[engine]
		if primary == nil ||
		   f.pkg.lib == nil || f.pkg.lib != find_library("dynamicsql") || f.decl.is_blocking ||
		   f.decl.c_header != "sl_dynamicsql.h" || !strings.has_prefix(f.name, "sl_dyn_") {return false}
		if f.decl.c_sig != nil && f.decl.c_sig.checked do return true
		// The shared header erases only the connection to void *. Check
		// the driver's exact type here and the header ABI independently.
		switch f.name {
		case "sl_dyn_start", "sl_dyn_param", "sl_dyn_transaction", "sl_dyn_backend_pid", "sl_dyn_keep_notices", "sl_dyn_next_notice":
			if len(f.params) == 0 do return false
			db := prune(f.params[0].type)
			return lab_db_handle(db) && db.info.pkg == primary && db.info.name == "Db"
		}
		return false
	}
	if f.decl.c_sig == nil || !f.decl.c_sig.checked do return false
	if f.decl.is_blocking && f.library != "crypto" && f.library != "archive" &&
	   !(f.library == "time" && f.name == "sl_tz_load" || f.library == "log" && f.name == "sl_log_wait") {return false}
	if is_sql_pkg(f.pkg) {
		// The shared driver's dispatch is for the engines it was built
		// with. Never give a PostgreSQL connection to a SQLite-only copy.
		if lab_ir_sql_driver() == "" do return false
		if f.pkg == c.sql_pkg do return f.decl.c_sig.header == "sloppy_db.h" && strings.has_prefix(f.name, "sl_db_")
		// A library overlay can rename the original declaration to
		// $previousN_... without changing the symbol it imports.
		for engine, pkg in c.sql_engines {
			if f.pkg != pkg do continue
			header := engine == "sqlite" ? "sloppy_sqlite.h" : "sloppy_pg.h"
			return f.decl.c_sig.header == header && strings.has_prefix(c_fn_name(f), engine_c_prefix(engine))
		}
		return false
	}
	switch f.library {
	case "notify":
		if !c.libraries_imported["notify"] || len(c.sql_engines) != 1 || f.pkg.lib == nil || f.pkg.lib != find_library("notify") do return false
		// PostgreSQL's part also reads a failed connection's state and gives one up after a fork.
		if c.sql_engines["postgres"] != nil do return f.decl.c_sig.header == "sloppy_pg.h" && strings.has_prefix(f.name, "sl_pg_")
		return c.sql_engines["sqlite"] != nil && f.decl.c_sig.header == "sloppy_sqlite.h" && strings.has_prefix(f.name, "sl_sqlite_notify_")
	case "prelude":
		return f.pkg == c.prelude && f.decl.c_sig.header == "sloppy.h" &&
		       (lab_adapted_extern(f) || strings.has_prefix(f.name, "sl_json_") || strings.has_prefix(f.name, "sl_bytes_") ||
		        f.name == "sl_uuid_parse" || f.name == "sl_uuid_new" || f.name == "sl_task_core")
	case "crypto":
		// OpenSSL and Argon2 use the same header, but separate objects: see lab_ir_runtime_objects.
		return f.pkg.lib != nil && f.pkg.lib == find_library("crypto") && f.decl.c_sig.header == "sl_crypto.h" &&
		       (strings.has_prefix(f.name, "sl_crypto_") || strings.has_prefix(f.name, CRYPTO_OPENSSL_PREFIX))
	case "grpc":
		return f.pkg.lib != nil && f.pkg.lib == find_library("grpc") && f.decl.c_sig.header == "http.h" && f.name == "sl_http_named"
	case "log":
		return f.pkg.lib != nil && f.pkg.lib == find_library("log") &&
		       (f.decl.c_sig.header == "sl_log.h" && strings.has_prefix(f.name, "sl_log_") ||
		        f.decl.c_sig.header == "sloppy.h" && f.name == "sl_colors_for")
	case "http":
		// As fetch's: a hook such as std/otel's replaces one, and the replaced extern keeps its symbol under `$previousN_...`.
		return f.pkg.lib != nil && f.pkg.lib == find_library("http") && f.decl.c_sig.header == "http.h" &&
		       (strings.has_prefix(c_fn_name(f), "sl_http_") || strings.has_prefix(c_fn_name(f), "sl_ws_"))
	case "fetch":
		// `import std/otel` replaces the calls that send, and the replaced extern
		// keeps its symbol under the name `$previousN_...`.
		return f.pkg.lib != nil && f.pkg.lib == find_library("fetch") && f.decl.c_sig.header == "fetch.h" &&
		       strings.has_prefix(c_fn_name(f), "sl_fetch_")
	case "math":
		return f.pkg.lib != nil && f.pkg.lib == find_library("math") && f.decl.c_sig.header == "math.h"
	case "process", "watch", "time", "regex", "binary", "gzip", "archive", "net", "mail", "term", "pgparse", "random", "zstd", "brotli", "gooey", "system", "dbus":
		if f.library == "gooey" && f.decl.c_sig.header == "math.h" do return f.pkg.lib != nil && f.pkg.lib == find_library("gooey")
		return f.pkg.lib != nil && f.pkg.lib == find_library(f.library) && f.decl.c_sig.header == tprintf("%s.h", f.pkg.lib.c_name)
	}
	return false
}

lab_ir_bundle_signature :: proc(g: ^Gen, f: ^Fn_Info) -> bool {
	if !lab_ir_bundled(f) do return false
	abi :: proc(t: ^Type, f: ^Fn_Info, result: bool) -> string {
		lib := f.library == "grpc" ? "http" : f.library
		t := prune(t)
		if t == t_void && result do return "void"
		if t == t_int do return "int64_t"
		if t == t_bool do return "bool"
		if lib == "notify" {
			if !result && lab_db_handle(t) && t.info.name == "Db" {
				if t.info.pkg == c.sql_engines["sqlite"] do return "SlSqliteDb *"
				if t.info.pkg == c.sql_engines["postgres"] do return "SlPgDb *"
			}
			if result && lab_float_type(t) && c.sql_engines["postgres"] != nil do return "double"
			return t == t_string ? "const char *" : ""
		}
		if is_sql_pkg(f.pkg) {
			if lab_float_type(t) do return "double"
			if t.kind == .Named && t.info == option_info do t = prune(t.args[0])
			if t == t_string do return "const char *"
			if t.kind != .Named || t.info.pkg != f.pkg || t.info.kind != .Foreign do return ""
			pg := f.pkg.engine == "postgres"
			switch t.info.name {
			case "Db": return pg ? "SlPgDb *" : "SlSqliteDb *"
			case "DbRows": return pg ? "SlPgRows *" : "SlSqliteRows *"
			case "$DbAny", "$PoolHeld": return "void *"
			case "$DbStreamReader": return "SlDbReader *"
			}
			return ""
		}
		if lib == "time" do return t == t_string ? "const char *" : ""
		if lib == "gooey" {
			// Gooey takes and gives C strings, which the adapter copies,
			// and its own opaque handles, which only its functions drop.
			if lab_float_type(t) do return "double"
			if result && lab_ref_option(t) && t.args[0] == t_string do return "const char *"
			if t == t_string do return "const char *"
			if t.kind == .Named && t.info.kind == .Foreign && t.info.pkg == f.pkg && t.info.drops != nil &&
			   t.info.drops.library == "gooey" && t.info.drops.pkg == f.pkg {
				return aprintf("%s *", t.info.name)
			}
			return ""
		}
		if lib == "math" do return types_equal(t, t_float) ? "double" : ""
		if lib == "dynamicsql" && !result {
			if lab_db_handle(t) && t.info.pkg == c.sql_engines[lab_ir_dynamic_engine()] && t.info.name == "Db" do return "void *"
			if t == t_string do return "SlString *"
			if lab_ref_option(t) && t.args[0] == t_string do return "const char *"
		}
		if result && lab_ref_option(t) do t = t.args[0]
		if lib == "log" && lab_log_held(t) do return "void *"
		if lib == "prelude" && strings.has_prefix(f.name, "sl_json_") {
			if lab_json_in(t) do return "SlJsonIn *"
			if lab_json_out(t) do return f.name == "sl_json_spells" ? "const SlJson *" : "SlJson *"
			if result && lab_u64_type(t) do return "uint64_t"
			if result && lab_float_type(t) do return "double"
		}
		if lab_extern_handle(t) && t.info.drops.library == lib && lab_ir_bundled(t.info.drops) {
			switch lib {
			case "dynamicsql": return "DynamicHandle *"
			case "fetch": if t.info.drops.name == "sl_fetch_free" do return "FetchCall *"
			case "net": if t.info.drops.name == "sl_net_free" || t.info.drops.name == "sl_net_half_free" do return "SlNet *"
			case "gzip": if t.info.drops.name == "sl_inflate_free" do return "SlInflater *"
			case "zstd":
				if t.info.drops.name == "sl_zstd_enc_stream_free" do return "SlZstdStream *"
				if t.info.drops.name == "sl_unzstd_free" do return "SlUnzstd *"
			case "brotli":
				if t.info.drops.name == "sl_unbrotli_free" do return "SlUnbrotli *"
			case "archive": if t.info.drops.name == "sl_archive_free" do return "SlArchiveDir *"
			case "http":
				switch t.info.drops.name {
				case "sl_http_close": return "HttpConn *"
				case "sl_http_mp_free": return "HttpMultipart *"
				}
			case "crypto":
				switch t.info.drops.name {
				case "sl_crypto_derived_free", "sl_crypto_hashing_free", "sl_crypto_file_free", "sl_openssl_argon2_free": return "void *"
				}
			case "process": return "SlProcess *"
			case "prelude": return "SlFsJob *"
			case "watch": if t.info.name == "Notify" && t.info.drops.name == "sl_watch_free" do return "SlWatch *"
			}
		}
		if t == t_string || lab_bytes(t) do return result || lib == "http" || lib == "fetch" || lib == "prelude" && strings.has_prefix(f.name, "sl_fs_job_") ? "SlString *" : "const SlString *"
		return ""
	}
	ret := abi(f.ret, f, true)
	if ret == "" do return false
	args := make([]string, len(f.params), context.temp_allocator)
	for p, i in f.params {
		args[i] = abi(p.type, f, false)
		if args[i] == "" do return false
	}
	key := is_sql_pkg(f.pkg) || f.library == "notify" ? lab_ir_sql_driver() : f.library
	if key == "grpc" do key = "http"
	// Gooey's own `extern "math.h"` block is the system libm in the link recipe.
	if key == "gooey" && f.decl.c_sig.header == "math.h" do key = "math"
	if key == "log" && f.name == "sl_colors_for" {
		if len(args) != 1 || args[0] != "int64_t" || f.decl.c_sig.params[0].c_type != "int" do return false
		args[0], key = "int", "prelude"
	}
	signatures := g.ir_only.bundles[key]
	symbol := key == "http" && f.name == "sl_ws_text" ? "sl_ws_message" : c_fn_name(f)
	if key == "prelude" && strings.has_prefix(symbol, "sl_bytes_") do symbol = aprintf("sl_out_%s", symbol[len("sl_bytes_"):])
	if key == "fetch" && f.name == "sl_fetch_ws_text" do symbol = "sl_fetch_ws_message"
	signature := aprintf("%s(%s)", ret, len(args) == 0 ? "void" : strings.join(args, ", "))
	if known, exists := signatures[symbol]; exists && known != signature do return false
	signatures[symbol] = signature
	if key == "log" do signatures["sl_log_finish"] = "void(void)"
	if key == "pgparse" do signatures["sl_pgparse_finish"] = "void(void)"
	g.ir_only.bundles[key] = signatures
	if key == "brotli" && "gzip" not_in g.ir_only.bundles {
		// The brotli decoder's C inflates its dictionary with gzip's inflater.
		g.ir_only.bundles["gzip"] = make(map[string]string)
	}
	g.needs_tasks ||= f.pkg.lib != nil && f.pkg.lib.on_tasks || f.name == "sl_task_core" || key == "http"
	return true
}

lab_ir_import_call :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	f := res.f
	if res.receiver != nil || res.asks != 0 do return 0, false
	n := len(res.slots)
	symbol := ""
	kind, param := Lab_Kind.I64, Lab_Kind.I64
	if lab_ir_bundled(f) do return lab_extern_call(l, e, res)
	// The SQL prelude declares this runtime function alongside its pool
	// helpers. It lives in the core runtime, not the SQLite bundle.
	// So does std/system's, from sloppy.h.
	system := f.library == "system" && f.pkg != nil && f.pkg.lib != nil && f.pkg.lib == find_library("system")
	if f.pkg != nil && (f.pkg == c.sql_pkg || system) && f.name == "sl_cpus" {
		if !f.decl.is_extern || f.decl.c_sig == nil || !f.decl.c_sig.checked ||
		   f.decl.c_sig.header != (system ? "sloppy.h" : "sloppy_db.h") || n != 0 || len(f.params) != 0 || f.ret != t_int {
			return 0, false
		}
		symbol = f.name
		core := l.gen.ir_only.bundles["prelude"]
		core[symbol] = "int64_t(void)"
		l.gen.ir_only.bundles["prelude"] = core
	} else if f.pkg == c.prelude && f.owner == nil && f.decl.body == nil {
		switch f.name {
		case "sl_string_quoted":
			if n != 1 || !f.decl.is_extern do return 0, false
			symbol, kind, param = "sl_out_quoted", .Str, .Str
		case "print":
			if n != 1 do return 0, false
			symbol, param = "lab_print", .Str
		case "$intRadix":
			if n != 2 do return 0, false
			symbol, kind = "sl_int_radix", .Str
		case "debug":
			if n == 0 || res.slots[0] == nil do return 0, false
			for arg in res.slots[1:] do if arg != nil do return 0, false
			return lab_interpolate(l, e, String_Lit{segments = {"", ""}, parts = {res.slots[0]}}, debug = true)
		case: return 0, false
		}
	} else {
		symbol = l.gen.ir_only.imports[f.decl]
		if symbol == "" || n != len(f.params) do return 0, false
		// A handle, also inside an option, needs its layout and drop.
		ret := prune(f.ret)
		if ret != nil && ret.kind == .Named && ret.info == option_info && len(ret.args) == 1 do ret = prune(ret.args[0])
		if lab_extern_handle(ret) && !lab_ir_require(l.gen, ret) do return 0, false
		for p in f.params do if lab_extern_handle(p.type) && !lab_ir_require(l.gen, p.type) do return 0, false
		// Only int64_t throughout can go straight to the archive. The shared
		// adapter range-checks cint arguments and sign-extends cint results,
		// and hands a `blocking` one to the pool, as stock's call does.
		sig := f.decl.c_sig
		adapt := sig.ret_c_type != "" || sig.ret_resolved != t_int || f.decl.is_blocking
		for p in sig.params do adapt ||= p.kind != .Plain || p.c_type != "" || p.resolved != t_int
		// And one that takes `...`, whose call says so. See lab_con_extern.
		if facts := l.gen.ir_only.facts; facts != nil do adapt ||= f.decl in facts.variadic
		if adapt {
			gf.fc.lab_extern_names[e] = symbol
			return lab_extern_call(l, e, res)
		}
	}
	name := aprintf("fn_ir_%s", symbol)
	call := Lab_Call{instance = name, result = kind, params = make([]Lab_Kind, n), takes = make([]bool, n), args = make([]int, n)}
	for arg, i in res.slots[:n] {
		if arg == nil do return 0, false
		call.params[i] = param
		call.takes[i] = symbol == "lab_print"
		call.args[i] = lab_expr(l, arg) or_return
		if l.fn.code[call.args[i]].kind != param do return 0, false
	}
	l.gen.ir_only.symbols[name] = symbol
	return lab_text_call(l, e, call), true
}

// A strict build's call into the program's own C, checked against the
// header: it holds and closes its own handles and NULL checks results as
// stock's extern_call does, with the actual C signature in c_sig.
lab_ir_own_import :: proc(g: ^Gen, f: ^Fn_Info) -> bool {
	return g.ir_only != nil && f.library == "" && f.decl != nil && (f.decl.c_sig != nil || f.decl.drops_only) && g.ir_only.imports[f.decl] != ""
}
