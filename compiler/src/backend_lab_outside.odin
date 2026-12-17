package sloppy

import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:strings"

// Calls into other C, as IR. What's called is only known by its `extern` declaration here, so each call says what it took that to mean, and the
// headers are asked about it before the IR is used: see lab_outside_settle. Where they say something else, the call is left to its C.

// A value on its way to C: a word, and a letter for what C has to take it as. `i` is an integer, `b` a bool, `d` a double, `s` a float and
// `p` a pointer.
@(private = "file")
Passed :: struct {word: int, how: u8}

@(private = "file")
how_of :: proc(t: ^Type) -> u8 {
	t := prune(t)
	switch {
	case lab_float_type(t): return 'd'
	case lab_f32_type(t): return 's'
	case t.kind == .Prim && t.prim == .Bool: return 'b'
	case t.kind == .Prim && t.prim == .String, t.kind == .Named: return 'p'
	}
	return 'i'
}

// What C gives back, with how wide it is and whether it has a sign.
@(private = "file")
gives_of :: proc(t: ^Type) -> string {
	ct := lab_box_ctype(t)
	switch ct.name {
	case "int64_t": return "i8"
	case "int32_t": return "i4"
	case "int16_t": return "i2"
	case "int8_t": return "i1"
	case "uint64_t": return "u8"
	case "uint32_t": return "u4"
	case "uint16_t": return "u2"
	case "uint8_t": return "u1"
	}
	return ""
}

// The call itself. What it gives is a word: an integer is extended, and a bool is 0 or 1.
@(private = "file")
enter :: proc(c: ^Lab_Con, name: string, args: []Passed, gives: string) -> int {
	says := strings.builder_make()
	fmt.sbprintf(&says, "%s %s ", name, gives)
	kinds, ids := make([]string, len(args)), make([]int, len(args))
	for a, i in args {
		strings.write_byte(&says, a.how)
		ids[i] = a.word
		if a.how == 'd' || a.how == 's' {
			kinds[i] = "f64"
		} else {
			kinds[i] = c.fn.code[a.word].kind
		}
	}
	// Those past the registers go on the stack, as the writers do for any call.
	if len(args) > LAB_MAX_PARAMS || !lab_verify_name(name, "") do c.ok = false
	append(&c.fn.outside, strings.to_string(says))
	result := gives == "v" ? "" : gives == "d" || gives == "s" ? "f64" : "i64"
	append(&c.fn.calls, Lab_Call{symbol = strings.clone(name), result = result, params = kinds, args = ids})
	r := lab_mem_op(&c.b, "call", gives == "v" ? "" : "i64", len(c.fn.calls) - 1)
	switch gives {
	case "b":  return lab_mem_op(&c.b, "and", "i64", r, lab_mem_const(&c.b, 0xff))
	case "i8":
		// C widens what the header says is narrower. See lab_outside_settle.
		all := lab_mem_const(&c.b, -1)
		at := lab_mem_op(&c.b, "and", "i64", r, all)
		append(&c.fn.widens, Lab_Widen{len(c.fn.outside) - 1, at})
		return at
	case "s":  return lab_mem_op(&c.b, "extend", "i64", r, value = 0, width = 4)
	case "i1": return lab_mem_op(&c.b, "extend", "i64", r, value = 1, width = 1)
	case "i2": return lab_mem_op(&c.b, "extend", "i64", r, value = 1, width = 2)
	case "i4": return lab_mem_op(&c.b, "extend", "i64", r, value = 1, width = 4)
	case "u1": return lab_mem_op(&c.b, "extend", "i64", r, value = 0, width = 1)
	case "u2": return lab_mem_op(&c.b, "extend", "i64", r, value = 0, width = 2)
	case "u4": return lab_mem_op(&c.b, "extend", "i64", r, value = 0, width = 4)
	}
	return r
}

@(private = "file")
Site :: struct {
	location: string, // a literal, or a place in the table of them
	checked:  bool, // stops where the task has, as extern_call does
}

// Where the call is, for what stops there.
@(private = "file")
place_of :: proc(c: ^Lab_Con, s: Site) -> int {
	PLACES :: "fn_0_lab_places[sl_a"
	if !strings.has_prefix(s.location, PLACES) do return lab_con_location(c, s.location)
	n := 0
	for d in s.location[len(PLACES):] {
		if d < '0' || d > '9' do break
		n = n*10 + int(d-'0')
	}
	if n >= len(c.fn.params) {
		c.ok = false
		return 0
	}
	return lab_con_place(c, n)
}

// A number that C has no room for, or this hasn't.
@(private = "file")
unfit :: proc(c: ^Lab_Con, s: Site, symbol: string, value: int, what: string) {
	at := place_of(c, s)
	append(&c.texts, what)
	lab_con_words(c, symbol, {at, value, lab_mem_op(&c.b, "text", "i64", len(c.texts) - 1)})
	lab_con_zero(c)
}

@(private = "file")
fail :: proc(c: ^Lab_Con, s: Site, why: string) {
	at := place_of(c, s)
	append(&c.texts, strings.clone(why))
	lab_con_words(c, c.g.tasks ? "sl_panic_soft" : "sl_panic", {at, lab_mem_op(&c.b, "text", "i64", len(c.texts) - 1)})
}

// Goes back with nothing if the task is stopping, once what's `held` is let go of.
@(private = "file")
unwind :: proc(c: ^Lab_Con, s: Site, held := -1) {
	if !c.g.tasks || !s.checked do return
	told := lab_mem_op(&c.b, "and", "i64", lab_con_words(c, "sl_unwound", {}, "i64"), lab_mem_const(&c.b, 0xff))
	on := lab_mem_op(&c.b, "when", "", lab_con_is(c, told, 0))
	if held >= 0 do lab_con_words(c, "lab_release", {held})
	lab_con_zero(c)
	lab_mem_land(&c.b, on)
}

@(private = "file")
bytes_of :: proc(c: ^Lab_Con, s: int) -> int {return lab_mem_op(&c.b, "read", "i64", s, value = 24, width = 8)}

@(private = "file")
no_nul :: proc(c: ^Lab_Con, s: Site, text: int, name: string) {
	zero := lab_mem_const(&c.b, 0)
	found := lab_con_words(c, "memchr", {bytes_of(c, text), zero, lab_mem_op(&c.b, "read", "i64", text, value = 16, width = 8)}, "i64")
	none := lab_mem_op(&c.b, "when", "", lab_con_is(c, found, 0))
	fail(c, s, aprintf("a string with a NUL byte in it was lent to `%s`, and C would only see the part before it", name))
	lab_con_zero(c)
	lab_mem_land(&c.b, none)
}

// A string of C's, copied.
@(private = "file")
copied :: proc(c: ^Lab_Con, bytes: int) -> int {
	return lab_con_words(c, "sl_string_copy_valid", {bytes, lab_con_words(c, "strlen", {bytes}, "i64")}, "i64")
}

@(private = "file")
handle_of :: proc(c: ^Lab_Con, pointer: int, drop: string) -> int {
	if drop == "" do c.ok = false
	made := lab_con_words(c, "sl_alloc", {lab_mem_const(&c.b, 24), lab_entry_symbol(&c.b, drop)}, "obj")
	lab_mem_op(&c.b, "write", "", made, pointer, 16, 8)
	return made
}

// A number of C's by its own name, which is the same everywhere a native build is for.
@(private = "file")
C_Number :: struct {wide: int, signed: bool}

@(private = "file")
c_number :: proc(name: string) -> (n: C_Number, ok: bool) #optional_ok {
	switch name {
	case "signed char", "int8_t": return {1, true}, true
	case "unsigned char", "uint8_t": return {1, false}, true
	case "short", "int16_t": return {2, true}, true
	case "unsigned short", "uint16_t": return {2, false}, true
	case "int", "int32_t": return {4, true}, true
	case "unsigned int", "unsigned", "uint32_t": return {4, false}, true
	case "long", "long long", "int64_t", "ssize_t", "ptrdiff_t": return {8, true}, true
	case "unsigned long", "unsigned long long", "size_t", "uint64_t": return {8, false}, true
	}
	return {}, false
}

// Whether C is called with just what the caller passed, and gives back just what it returns.
@(private = "file")
plain :: proc(g: ^Gen, f: ^Fn_Info) -> bool {
	d := f.decl
	sig := d.c_sig
	if sig == nil do return true
	if sig.is_const || len(sig.params) != len(f.params) || (sig.ret_c_type != "" || sig.frees.text != "") && f.decl.is_blocking && g.tasks do return false
	if _, known := c_number(sig.ret_c_type); sig.ret_c_type != "" && !known do return false
	if sig.frees.text != "" && sig.frees_fn == nil do return false
	for x, i in sig.params do if x.kind != .Plain || x.arg != i || x.c_type != "" && (c_number(x.c_type).wide == 0 || f.decl.is_blocking && g.tasks) || x.pointer || x.length_of.text != "" || x.frees.text != "" do return false
	return true
}

// Where a `blocking` one's arguments go in what it's handed on its task's stack, and then what it gives back. See blocking_extern_call.
@(private = "file")
blocking_fields :: proc(f: ^Fn_Info) -> (at, width: []int, size: int) {
	at, width = make([]int, len(f.params)+1, context.temp_allocator), make([]int, len(f.params)+1, context.temp_allocator)
	for i in 0 ..= len(f.params) {
		t := canon(i < len(f.params) ? f.params[i].type : f.ret)
		if i == len(f.params) && t.kind == .Void do break
		width[i] = 8
		switch how_of(t) {
		case 'b': width[i] = 1
		case 's': width[i] = 4
		case 'i':
			gives := gives_of(t)
			if gives == "" do return nil, nil, 0
			width[i] = int(gives[1] - '0')
		}
		at[i] = lab_mem_round(size, width[i])
		size = at[i] + width[i]
	}
	return at, width, max(lab_mem_round(size, 8), 8)
}

// The call itself, from what it's handed, on whichever thread that is. Only for what's passed on as it is.
lab_con_blocking :: proc(g: ^Gen, name: string, f: ^Fn_Info, calls: string, copied, runtime: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) || !plain(g, f) do return nil
	ret := canon(f.ret)
	inner := ret.kind == .Named && ret.info == option_info ? canon(ret.args[0]) : nil
	outside := ret.kind == .Named && ret.info.kind == .Foreign || inner != nil && inner.kind == .Named && inner.info.kind == .Foreign
	if c_struct_of(ret) != nil || inner != nil && c_struct_of(inner) != nil || ret.kind != .Void && ret.kind != .Prim && !copied && !outside do return nil
	for p in f.params do if t := canon(p.type); t.kind != .Prim && !is_handle(t) && !runtime || c_struct_of(t) != nil do return nil
	at, width, size := blocking_fields(f)
	c: Lab_Con
	if size == 0 || !lab_con_begin(&c, g, name, {&lab_con_pointer}, nil) do return nil
	c.fn.params[0], c.fn.code[0].kind = "obj", "obj"
	args := make([]Passed, len(f.params), context.temp_allocator)
	for p, i in f.params {
		how := how_of(canon(p.type))
		word := lab_mem_op(&c.b, "read", "i64", 0, value = i64(at[i]), width = width[i])
		if how == 'i' && width[i] < 8 && gives_of(canon(p.type))[0] == 'i' do word = lab_mem_op(&c.b, "extend", "i64", word, value = 1, width = width[i])
		args[i] = {word, how}
	}
	gives := "v"
	if ret.kind != .Void do switch how_of(ret) {
	case 'p': gives = "p"
	case 'd': gives = "d"
	case 's': gives = "s"
	case 'b': gives = "b"
	case: gives = gives_of(ret)
	}
	r := enter(&c, calls, args, gives)
	if copied {
		// C can change its own once this is back, so what's kept is a copy.
		at := lab_mem_op(&c.b, "slot", "slot", lab_mem_const(&c.b, 0))
		none := lab_mem_op(&c.b, "when", "", lab_con_is(&c, r, 0))
		kept := lab_con_words(&c, "strdup", {r}, "i64")
		lab_mem_op(&c.b, "store", "", at, kept)
		fine := lab_mem_op(&c.b, "unless", "", lab_con_is(&c, kept, 0))
		lab_con_words(&c, "abort", {})
		lab_mem_land(&c.b, fine)
		lab_mem_land(&c.b, none)
		r = lab_mem_op(&c.b, "load", "i64", at)
	}
	if gives != "v" do lab_mem_op(&c.b, "write", "", 0, r, i64(at[len(args)]), width[len(args)])
	lab_mem_op(&c.b, "return")
	return c.ok ? lab_con_end(&c) : nil
}

// Hands it over, and waits for it.
@(private = "file")
hand_over :: proc(c: ^Lab_Con, thunk: string, f: ^Fn_Info, args: []Passed, gives: string) -> int {
	at, width, size := blocking_fields(f)
	room := lab_mem_op(&c.b, "room", "obj", value = i64(size))
	for a, i in args do lab_mem_op(&c.b, "write", "", room, a.word, i64(at[i]), width[i])
	lab_con_words(c, "sl_blocking_extern", {lab_entry_symbol(&c.b, thunk), room})
	if gives == "v" do return 0
	r := lab_mem_op(&c.b, "read", "i64", room, value = i64(at[len(args)]), width = width[len(args)])
	if gives[0] == 'i' && width[len(args)] < 8 do r = lab_mem_op(&c.b, "extend", "i64", r, value = 1, width = width[len(args)])
	return r
}

lab_con_extern :: proc(g: ^Gen, call: ^Lab_Call, site: Lab_Extern) -> ^Lab_Function {
	f := site.f
	if f == nil || !plain(g, f) || !lab_con_wanted(g) || g.lab_ref_runtime != .Shared do return nil
	c: Lab_Con
	adapted := site.abi != "" || g.ir_only != nil && lab_ir_bundled(f)
	s := Site{site.location, adapted}
	if call.deferred {
		rows := site.sql == .RowsDone && len(f.params) == 1 && is_handle(canon(f.params[0].type))
		if len(call.params) != 1 || call.params[0] != "obj" || call.result != "" || !rows && !closes_handle(f) || canon(f.ret).kind != .Void do return nil
		c.g, c.ok, c.into = g, true, -1
		c.fn.name = call.symbol
		append(&c.fn.params, "obj")
		lab_mem_op(&c.b, "arg", "obj", 0)
		was, message: int
		if g.tasks {
			append(&c.fn.calls, Lab_Call{symbol = "sl_defer_begin", result = "optional"})
			was = lab_mem_op(&c.b, "call", "i64", len(c.fn.calls) - 1)
			message = lab_mem_op(&c.b, "payload", "i64", was)
		}
		if rows {
			h := lab_mem_op(&c.b, "read", "i64", 0, value = 16, width = 8)
			passed := lab_mem_op(&c.b, "slot", "slot", lab_mem_const(&c.b, 0))
			open := lab_mem_op(&c.b, "unless", "", lab_con_is(&c, h, 0))
			fail(&c, s, "this `Db` was used after `close` closed it")
			lab_mem_op(&c.b, "store", "", passed, lab_mem_const(&c.b, 1))
			lab_mem_land(&c.b, open)
			closed := lab_mem_op(&c.b, "unless", "", lab_con_is(&c, lab_mem_op(&c.b, "load", "i64", passed), 0))
			enter(&c, site.name, {{h, 'p'}}, "v")
			lab_mem_land(&c.b, closed)
		} else do close(&c, site.name)
		if g.tasks do lab_con_words(&c, "sl_defer_end", {was, message})
		lab_mem_op(&c.b, "return", a = lab_mem_const(&c.b, 0))
		return lab_con_end(&c)
	}
	thunk := ""
	if f.decl.is_blocking && g.tasks {
		thunk = g.lab_blocking[f]
		if thunk == "" || site.sql != .None do return nil
	}
	// The place in the table, if there is one, comes after what's passed.
	if len(call.params) < len(f.params) || !lab_con_adapter(&c, g, call) do return nil
	ret := canon(f.ret)
	if site.sql == .Close || adapted && closes_handle(f) {
		if ret.kind != .Void || len(f.params) != 1 || c.fn.params[0] != "obj" do return nil
		close(&c, site.name)
		lab_con_zero(&c)
		return lab_con_end(&c)
	}
	runtime := f.decl.c_sig != nil && f.decl.c_sig.runtime
	if adapted {
		lib := find_library(f.library)
		runtime = lib != nil && (lib.on_tasks || lib.lends_strings) || f.library == "prelude"
	} else if f.decl.c_sig == nil do return nil
	args := make([dynamic]Passed, context.temp_allocator)
	for p, i in f.params {
		t := canon(p.type)
		object := c.fn.params[i] == "obj"
		inner := t.kind == .Named && t.info == option_info ? canon(t.args[0]) : nil
		how := how_of(t)
		switch {
		case i == 0 && (site.sql == .Length || site.sql == .Cell):
			// A query's rows, which a body holds in a handle whatever they're declared as.
			if !object do return nil
			append(&args, Passed{lab_mem_op(&c.b, "read", "i64", i, value = 16, width = 8), 'p'})
		case c_struct_of(t) != nil, !runtime && is_c_bytes(t): return nil
		case inner != nil:
			if !object || !lab_ref_option(t) do return nil
			text := inner.kind == .Prim
			if text && inner.prim != .String || !text && !is_handle(inner) && !runtime do return nil
			at := lab_mem_op(&c.b, "slot", "slot", lab_mem_const(&c.b, 0))
			none := lab_mem_op(&c.b, "when", "", lab_mem_op(&c.b, "eq", "bool", i, lab_mem_op(&c.b, "const", "obj")))
			if text && (f.library == "" || site.sql == .Param) do no_nul(&c, s, i, f.name)
			value: int
			switch {
			case text: value = bytes_of(&c, i)
			case is_handle(inner): value = lab_mem_op(&c.b, "read", "i64", i, value = 16, width = 8)
			case: return nil
			}
			lab_mem_op(&c.b, "store", "", at, value)
			lab_mem_land(&c.b, none)
			append(&args, Passed{lab_mem_op(&c.b, "load", "i64", at), 'p'})
		case is_handle(t):
			if !object do return nil
			h := lab_mem_op(&c.b, "read", "i64", i, value = 16, width = 8)
			// A library is trusted with its own.
			if f.library == "" {
				open := lab_mem_op(&c.b, "unless", "", lab_con_is(&c, h, 0))
				sql := is_sql_pkg(t.info.pkg)
				fail(&c, s, aprintf("this `%s` was used after `%s` closed it", sql ? "Db" : type_name(t), sql ? "close" : t.info.drops.name))
				lab_con_zero(&c)
				lab_mem_land(&c.b, open)
			}
			append(&args, Passed{h, 'p'})
		case t.kind == .Prim && t.prim == .String && !runtime:
			if !object do return nil
			if f.library == "" do no_nul(&c, s, i, f.name)
			append(&args, Passed{bytes_of(&c, i), 'p'})
		case f.decl.c_sig != nil && f.decl.c_sig.params[i].c_type != "":
			n, known := c_number(f.decl.c_sig.params[i].c_type)
			if !known || object || how != 'i' do return nil
			if n.wide < 8 || !n.signed {
				whole := n.wide < 8 ? lab_mem_op(&c.b, "eq", "bool", i, lab_mem_op(&c.b, "extend", "i64", i, value = n.signed ? 1 : 0, width = n.wide)) : lab_mem_op(&c.b, "lt", "bool", lab_mem_const(&c.b, -1), i)
				fits := lab_mem_op(&c.b, "when", "", whole)
				unfit(&c, s, "sl_c_unfit", i, aprintf("`%s` of `%s`, which is a C `%s`", f.decl.c_sig.params[i].name, f.name, f.decl.c_sig.params[i].c_type))
				lab_mem_land(&c.b, fits)
			}
			append(&args, Passed{i, how})
		case:
			append(&args, Passed{i, how})
		}
		if !c.ok do return nil
	}

	name := site.name
	switch {
	case f.library == "fetch" && name == "sl_fetch_ws_text": name = "sl_fetch_ws_message" // its header says so with a macro
	case f.library == "http" && name == "sl_ws_text": name = "sl_ws_message"
	case f.library == "prelude" && name == "sl_string_quoted": name = "sl_out_quoted" // it's `static inline` in the runtime's
	}
	frees := f.decl.c_sig != nil && f.decl.c_sig.frees_fn != nil ? c_fn_name(f.decl.c_sig.frees_fn) : thunk != "" ? "free" : "" // of a string
	ret_c, ret_is_c := c_number(f.decl.c_sig != nil ? f.decl.c_sig.ret_c_type : "")
	go :: proc(c: ^Lab_Con, thunk: string, f: ^Fn_Info, name: string, args: []Passed, gives: string) -> int {
		return thunk != "" ? hand_over(c, thunk, f, args, gives) : enter(c, name, args, gives)
	}
	// Stops where C gave nothing and says it doesn't. One that was told its task is cancelled can.
	not_null :: proc(c: ^Lab_Con, s: Site, r: int, thunk, why: string) {
		some := lab_mem_op(&c.b, "unless", "", lab_con_is(c, r, 0))
		told := thunk == "" ? -1 : lab_mem_op(&c.b, "unless", "", lab_con_is(c, lab_con_unwinding(c), 0))
		fail(c, s, why)
		if told >= 0 do lab_mem_land(&c.b, told)
		lab_con_zero(c)
		lab_mem_land(&c.b, some)
	}
	null := aprintf("%s returned NULL, but its `extern` declaration doesn't say it can be empty", f.name)
	prefix := f.pkg != nil && is_sql_pkg(f.pkg) ? engine_c_prefix(f.pkg.engine) : ""
	#partial switch site.sql {
	case .Run:
		if site.abi != "" || f.pkg == nil do return nil
		r := enter(&c, name, args[:], "p")
		none := lab_mem_op(&c.b, "unless", "", lab_con_is(&c, r, 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, none)
		lab_mem_op(&c.b, "return", a = handle_of(&c, r, aprintf("sl_out_%sdrop_rows", prefix)))
		return lab_con_end(&c)
	case .Count:
		if site.abi != "" || f.pkg == nil do return nil
		r := enter(&c, name, args[:], "p")
		some := lab_mem_op(&c.b, "unless", "", lab_con_is(&c, r, 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, some)
		n := enter(&c, aprintf("%saffected", prefix), {{r, 'p'}}, "i8")
		enter(&c, aprintf("%sclear", prefix), {{r, 'p'}}, "v")
		lab_mem_op(&c.b, "pair", "", lab_mem_const(&c.b, 0), n)
		return lab_con_end(&c)
	case .Cell:
		if site.abi != "" do return nil
		r := enter(&c, name, args[:], "p")
		some := lab_mem_op(&c.b, "unless", "", lab_con_is(&c, r, 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, some)
		lab_mem_op(&c.b, "return", a = copied(&c, r))
		return lab_con_end(&c)
	}

	// An object it made is held before the task can stop.
	switch {
	case ret.kind == .Void:
		go(&c, thunk, f, name, args[:], "v")
		unwind(&c, s)
		lab_con_zero(&c)
	case ret.kind == .Prim && ret.prim == .String && !(runtime && site.sql != .ErrorText && site.sql != .Quote):
		r := go(&c, thunk, f, name, args[:], "p")
		not_null(&c, s, r, thunk, null)
		if frees != "" && g.tasks {
			calm := lab_mem_op(&c.b, "when", "", lab_con_is(&c, lab_con_unwinding(&c), 0))
			enter(&c, frees, {{r, 'p'}}, "v")
			lab_con_zero(&c)
			lab_mem_land(&c.b, calm)
		} else do unwind(&c, s)
		made := copied(&c, r)
		if frees != "" do enter(&c, frees, {{r, 'p'}}, "v")
		lab_mem_op(&c.b, "return", a = made)
	case ret.kind == .Named && ret.info == option_info:
		inner := canon(ret.args[0])
		if inner.kind == .Named && inner.info.kind == .Foreign && !is_handle(inner) && call.result == "optional" && site.sql == .None {
			// An address that only C knows what's at.
			r := go(&c, thunk, f, name, args[:], "p")
			unwind(&c, s)
			lab_mem_op(&c.b, "pair", "", lab_con_pick(&c, lab_con_is(&c, r, 0), lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)), r)
			break
		}
		// `Db?` is only ever what a driver's open gives. A strict checked
		// import may also return a copied `const char *` as `string?`.
		strict_copy := g.ir_only != nil && site.abi == "" && (site.sql == .None || site.sql == .Stream && adapted) && !runtime &&
		               inner.kind == .Prim && inner.prim == .String
		// The checked drop was registered with this handle's layout. A
		// non-null result owns a fresh wrapper; NULL remains None.
		strict_open := g.ir_only != nil && adapted && (site.sql == .Open && lab_db_handle(inner) ||
		               runtime && site.sql == .None && lab_extern_handle(inner) && lab_ir_bundled(inner.info.drops))
		if !strict_copy &&
		   (site.abi == "" && !strict_open && site.sql != .MaybeText && (!runtime || is_handle(inner)) && !lab_pool_held(inner) ||
		    !lab_ref_option(ret) && site.sql != .Open || c_struct_of(inner) != nil || !runtime && is_c_bytes(ret)) {
			return nil
		}
		at := lab_mem_op(&c.b, "slot", "slot", lab_mem_const(&c.b, 0))
		r := go(&c, thunk, f, name, args[:], "p")
		none := lab_mem_op(&c.b, "when", "", lab_con_is(&c, r, 0))
		value := r
		if inner.kind == .Prim && !runtime {
			value = copied(&c, r)
			if frees != "" do enter(&c, frees, {{r, 'p'}}, "v")
		}
		else if is_handle(inner) do value = lab_word(&c, handle_of(&c, r, lab_box_ctype(inner).drop_fn))
		lab_mem_op(&c.b, "store", "", at, value)
		lab_mem_land(&c.b, none)
		got := lab_mem_op(&c.b, "load", "i64", at)
		unwind(&c, s, got)
		lab_mem_op(&c.b, "return", a = got)
	case c_struct_of(ret) != nil, !runtime && is_c_bytes(ret): return nil
	case ret.kind == .Named && ret.info.kind == .Foreign:
		if !adapted {
			// What a pool holds, which is an object of the program's own.
			if !lab_pool_held(ret) do return nil
			lab_mem_op(&c.b, "return", a = go(&c, thunk, f, name, args[:], "p"))
			break
		}
		r := go(&c, thunk, f, name, args[:], "p")
		not_null(&c, s, r, thunk, null)
		if is_handle(ret) {
			made := handle_of(&c, r, lab_box_ctype(ret).drop_fn)
			unwind(&c, s, made)
			lab_mem_op(&c.b, "return", a = made)
		} else {
			unwind(&c, s)
			lab_mem_op(&c.b, "return", a = r)
		}
	case ret.kind == .Prim && ret.prim == .String, ret.kind == .Named && lab_box_ctype(ret).heap && runtime:
		// One of the runtime's own.
		r := go(&c, thunk, f, name, args[:], "p")
		unwind(&c, s, r)
		lab_mem_op(&c.b, "return", a = r)
	case ret.kind == .Prim:
		gives: string
		switch how_of(ret) {
		case 'd': gives = "d"
		case 's': gives = "s"
		case 'b': gives = "b"
		case: gives = gives_of(ret)
		}
		if ret_is_c do gives = aprintf("%s%d", ret_c.signed ? "i" : "u", ret_c.wide)
		if gives == "" do return nil
		r := go(&c, thunk, f, name, args[:], gives)
		unwind(&c, s)
		if ret_is_c && ret_c.wide == 8 && !ret_c.signed {
			fits := lab_mem_op(&c.b, "unless", "", lab_mem_op(&c.b, "lt", "bool", r, lab_mem_const(&c.b, 0)))
			unfit(&c, s, "sl_c_unfit_back", r, aprintf("`%s` returned it as a C `%s`", f.decl.shown_as != "" ? f.decl.shown_as : f.name, f.decl.c_sig.ret_c_type))
			lab_mem_land(&c.b, fits)
		}
		lab_mem_op(&c.b, "return", a = r)
	case: return nil
	}
	return lab_con_end(&c)
}

@(private = "file")
lab_word :: proc(c: ^Lab_Con, object: int) -> int {
	// Out of what it's an address in, as a slot only has words.
	room := lab_mem_op(&c.b, "room", "obj", value = 8)
	lab_mem_op(&c.b, "write", "", room, object, 0, 8)
	return lab_mem_op(&c.b, "read", "i64", room, width = 8)
}

// A handle's last release.
lab_con_close :: proc(g: ^Gen, name, closes: string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, strings.clone(name), {&lab_con_pointer}, nil) do return nil
	c.fn.params[0], c.fn.code[0].kind = "obj", "obj"
	h := lab_mem_op(&c.b, "read", "i64", 0, value = 16, width = 8)
	closed := lab_mem_op(&c.b, "when", "", lab_con_is(&c, h, 0))
	enter(&c, closes, {{h, 'p'}}, "v")
	lab_mem_land(&c.b, closed)
	lab_mem_op(&c.b, "return", a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

@(private = "file")
close :: proc(c: ^Lab_Con, name: string) {
	h := lab_mem_op(&c.b, "read", "i64", 0, value = 16, width = 8)
	closed := lab_mem_op(&c.b, "when", "", lab_con_is(c, h, 0))
	enter(c, name, {{h, 'p'}}, "v")
	lab_mem_op(&c.b, "write", "", 0, lab_mem_const(&c.b, 0), 16, 8)
	lab_mem_land(&c.b, closed)
}

// --- what the headers say ---

when ODIN_OS == .Linux {

// Whether a call is to a function by this name, that takes and gives what's said. It isn't if it's a macro, or a function that's in the
// header itself, which has no name to call it by unless it's a driver's.
@(private = "file")
outside_plain :: proc(shared: ^CC_Shared, says: string) -> bool {
	parts := strings.split(says, " ", context.temp_allocator)
	if len(parts) != 3 do return false
	name, gives, takes := parts[0], parts[1], parts[2]
	if name in shared.macros do return false
	c := new(CC)
	source := CC_Source{find = proc(data: rawptr, name: string, nth: int) -> (text: string, decl: int, ok: bool) {return}}
	source.state = proc(data: rawptr, name: string) -> u64 {return 0}
	c.source = &source
	cc_start(c, shared)
	s := cc_find(c, name)
	if c.bad != "" || s == nil || s.kind != .Func || s.type.kind != .Func || s.body != nil && !lab_driver_has(name) || s.odd || s.weak || s.saves || s.static_data || s.link != name do return false
	f := s.type
	if f.variadic || f.unspecified || len(f.params) != len(takes) || f.atomic do return false
	for p, i in f.params {
		if p.atomic do return false
		ok: bool
		switch takes[i] {
		case 'd': ok = p.kind == .F64
		case 's': ok = p.kind == .F32
		case 'p': ok = p.kind == .Ptr
		case 'b': ok = cc_is_int(p)
		case 'i': ok = cc_is_int(p) && p.kind != .Bool
		}
		if !ok do return false
	}
	r := f.base
	if r == nil || r.atomic do return false
	switch gives {
	case "v": return r.kind == .Void || cc_is_int(r) || cc_is_float(r) || r.kind == .Ptr
	case "p": return r.kind == .Ptr
	case "d": return r.kind == .F64
	case "s": return r.kind == .F32
	case "b": return r.kind == .Bool
	}
	return cc_is_int(r) && r.kind != .Bool && r.size == int(gives[1]-'0') && cc_is_unsigned(r) == (gives[0] == 'u')
}

// What was read to ask, for the C that's compiled after.
cc_early: ^CC_Shared

// Asks the headers about each call into other C, and leaves those they say something else about to their C. The checks that aren't plainly right
// are given back. What the headers said is kept, as it's the same until one of them changes.
lab_outside_settle :: proc(cuts: []Cut, checks: []Outside_Check, includes, dir: string) -> []Outside_Check {
	cc_early = nil
	asked := len(checks) != 0
	for cut in cuts do asked ||= cut.memory != nil && len(cut.memory.outside) != 0
	if !asked do return nil
	Asker :: struct {
		includes: string,
		known: map[string]bool,
		seen:  map[string]bool, // asked in this build, when what was kept is checked
		c:     ^CC, // for the checks, which share what they've read
		again: bool,
		found: bool,
	}
	answer :: proc(a: ^Asker, says: string) -> bool {
		yes, before := a.known[says]
		if before && (!a.again || a.seen[says]) do return yes
		if cc_early == nil && a.includes != "" do cc_early = cc_prepare(a.includes, nil)
		now := cc_early != nil && (says[0] == '?' ? cc_outside_check(&a.c, cc_early, says[1:]) : outside_plain(cc_early, says))
		if before && now != yes do panic("what a header said about a call was kept, and isn't what it says now")
		a.known[says], a.seen[says] = now, true
		a.found ||= !before
		return now
	}
	a := Asker{includes = includes, again = os.get_env("SLOPPY_LAB_CC", context.temp_allocator) == "check"}
	path := aprintf("%s/lab-outside", dir)
	first := aprintf("%016x", xxhash.XXH3_64(transmute([]u8)strings.concatenate({compiler_identity(), includes})))
	if data, err := os.read_entire_file(path, context.allocator); err == nil {
		rest := string(data)
		if line, ok := strings.split_lines_iterator(&rest); ok && line == first {
			for line in strings.split_lines_iterator(&rest) do if len(line) > 2 do a.known[line[2:]] = line[0] == '+'
		}
	}
	for &cut in cuts {
		if cut.memory == nil do continue
		ok := true
		for says, i in cut.memory.outside {
			if answer(&a, says) do continue
			// C that gives less than the declaration says, which is only known here.
			widened := false
			for w in cut.memory.widens do if w.outside == i {
				parts := strings.split(says, " ", context.temp_allocator)
				for gives in ([]string{"i4", "u4", "i2", "u2", "i1", "u1"}) {
					if !answer(&a, aprintf("%s %s %s", parts[0], gives, parts[2])) do continue
					op := &cut.memory.code[w.op]
					op^ = {op = "extend", kind = "i64", a = op.a, value = gives[0] == 'i' ? 1 : 0, line = int(gives[1] - '0')}
					widened = true
					break
				}
			}
			ok &&= widened
		}
		if !ok do cut.memory = nil
	}
	left := make([dynamic]Outside_Check)
	for it in checks do if it.ask == "" || !answer(&a, it.ask) do append(&left, it)
	if a.found && includes != "" {
		out := strings.builder_make()
		fmt.sbprintln(&out, first)
		for says, yes in a.known do fmt.sbprintfln(&out, "%s %s", yes ? "+" : "-", says)
		write_atomic(path, strings.to_string(out))
	}
	return left[:]
}

} // Linux: the C reader in backend_lab_cc.odin
