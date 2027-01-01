package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// Which of the functions handed to `Atom.update` and the like can give way, found out from what the program calls and with nothing written about it.
// `walk_concrete` comes to every body of the program with its types known, and says here what each one calls, makes and invokes. One that's known to
// is an error. One that can't be followed isn't, and panics as the program runs if it does. With `SLOPPY_WAITS=1` both are printed and nothing is refused.
//
// A closure is a body of its own. Making one costs whoever makes it nothing, and what it does is charged to whoever invokes it. A function that
// invokes a parameter says so of the parameter, and each call of it is charged with what that call hands it.

// What's known of a body. It gives way, or it does what can't be followed, or it invokes one of its function's parameters, there or while held.
@(private = "file")
Wait_Kind :: enum {
	Waits,
	Unknown,
	Invokes,
	Invokes_Held,
}

Wait_Body :: struct {
	name:     string,
	f:        ^Fn_Info, // whose parameters `Wait_Fact.param` counts, a closure's being those of the function it's in
	file:     ^Source_File,
	outer:    ^Wait_Body, // the body a closure is written in
	of:       ^Wait_Body, // the function's body that it's in, or itself
	uses:     [dynamic]Wait_Use, // by whom it's called or invoked
	facts:    [dynamic]Wait_Fact,
	gives:    ^Expr, // what it returns, if that's always one expression
	gives_many: bool,
	any:      bool, // stands for whichever of an interface's tables a call comes to, and what's called from it is one of those
	one_of:   [dynamic]^Wait_Body, // which are these, while linting
	method:   string, // or whichever has this method, as in `Wait_Graph.methods`
	closure:  ^Expr, // the closure it's the body of
	block:    ^Block, // of a test
	value:    ^Expr, // of a `let` that's worked out at start, or of a default
	tables:   int, // how many those are
	agreed:   map[Wait_Said]int, // and how many of them say this
}

@(private = "file")
Wait_Fact :: struct {
	kind:  Wait_Kind,
	param: int, // or -1
	file:  ^Source_File,
	pos:   Pos,
	end:   int,
	why:   string, // what's called there
}

@(private = "file")
Wait_Said :: struct {
	kind:  Wait_Kind,
	param: int,
}

Wait_Reach :: enum {
	Call, // of a function, with `slots`
	Closure, // invoked, or handed to what invokes it
	Table, // one of the methods a call through an interface can come to, whose parameters are the call's
}

// Where a body is called from.
Wait_Use :: struct {
	by:    ^Wait_Body,
	at:    ^Expr,
	slots: []^Expr,
	how:   Wait_Reach,
	held:  bool,
}

Wait_Site :: struct {
	body: ^Wait_Body,
	at:   ^Expr,
}

@(private = "file")
Wait_Name :: struct {
	body:    ^Wait_Body,
	binding: ^Binding,
}

@(private = "file")
Wait_Invoke :: struct {
	by:        ^Wait_Body,
	at, value: ^Expr,
	held:      bool,
}

Wait_Dispatch :: struct {
	body:   ^Wait_Body,
	method: string, // as in `Wait_Graph.methods`
}

@(private = "file")
Wait_Known :: struct {
	body: ^Wait_Body,
	fact: Wait_Fact,
}

@(private = "file")
Wait_Report :: struct {
	by:   ^Wait_Body,
	at:   ^Expr,
	fact: Wait_Fact,
}

Wait_Graph :: struct {
	reporting:  bool, // for `SLOPPY_WAITS=1`
	body:       ^Wait_Body, // the one being walked
	bodies:     map[string]^Wait_Body,
	values:     map[Wait_Site]^Wait_Body, // what an expression that's a function is, as a value
	named:      map[Wait_Name]^Expr, // what a `let` in a body is, which nothing changes
	called:     map[Wait_Site]^Wait_Body, // for what a call gives
	left_out:   map[Wait_Site]^Wait_Body, // the body of a default, by the function's body and the default
	methods:    map[string][dynamic]^Wait_Body, // what the tables of an interface have for a method
	dispatches: [dynamic]Wait_Dispatch,
	invokes:    [dynamic]Wait_Invoke,
	known:      [dynamic]Wait_Known, // each fact, as it's found
	partly:     [dynamic]Wait_Known, // what one of the tables a call can come to does, and maybe not all
	reports:    [dynamic]Wait_Report,
	reported:   map[Wait_Site]int,
	calls, closures, holds: int,
	// While linting, for `lint_waits`.
	goes_to:      map[Wait_Site]^Wait_Body, // the body that a call goes to, or one that stands for several
	outside:      map[Wait_Site]bool, // each call of what has no body here
	transactions: [dynamic]Wait_Site, // where one's opened
	makes:        map[^Named_Info][dynamic]Wait_Site, // where each type of record with a function in it is made
	of_main:      map[string]int, // how many of `methods` there were once `main` was walked, before the tests
}

// What `walk_concrete` tells.
waits_graph :: proc() -> ^Wait_Graph {
	g := new(Wait_Graph)
	g.reporting = os.get_env("SLOPPY_WAITS", context.temp_allocator) == "1"
	return g
}

@(private = "file")
waits_body :: proc(g: ^Wait_Graph, name: string, f: ^Fn_Info = nil, file: ^Source_File = nil) -> ^Wait_Body {
	b := g.bodies[name]
	if b == nil {
		b = new(Wait_Body)
		b.name = strings.clone(name)
		b.of = b
		g.bodies[b.name] = b
	}
	if f != nil do b.f = f
	if file != nil do b.file = file
	return b
}

// Goes into the body called `name`, and gives the one to go back to with `waits_leave`.
waits_enter :: proc(g: ^Wait_Graph, name: string, f: ^Fn_Info = nil, file: ^Source_File = nil) -> ^Wait_Body {
	outer := g.body
	g.body = waits_body(g, name, f, file)
	return outer
}

waits_enter_closure :: proc(g: ^Wait_Graph, e: ^Expr) -> ^Wait_Body {
	outer := g.body
	b := new(Wait_Body)
	b^ = {name = outer.name, f = outer.f, file = outer.file, outer = outer, of = outer.of, closure = e}
	g.values[Wait_Site{outer, e}] = b
	g.closures += 1
	g.body = b
	return outer
}

// The same for a call through an interface that has a node of its own.
waits_enter_any :: proc(g: ^Wait_Graph, name: string) -> ^Wait_Body {
	outer := waits_enter(g, name)
	g.body.any = true
	return outer
}

waits_leave :: proc(g: ^Wait_Graph, outer: ^Wait_Body) {
	g.body = outer
}

// A call of the body called `name`, with `slots` by its parameters if it's one that's written.
waits_call :: proc(g: ^Wait_Graph, at: ^Expr, name: string, f: ^Fn_Info = nil, slots: []^Expr = nil) {
	if g.body == nil do return
	b := waits_body(g, name, f, f != nil && f.pkg != nil ? f.pkg.file : nil)
	append(&b.uses, Wait_Use{by = g.body, at = at, slots = slots, how = g.body.any ? .Table : .Call})
	if g.body.any do g.body.tables += 1
	if at != nil do g.called[Wait_Site{g.body, at}] = b
	g.calls += 1
	if linting && g.body.any do append(&g.body.one_of, b)
}

// Which body the call at `at` goes to, for `lint_waits`.
waits_goes_to :: proc(g: ^Wait_Graph, at: ^Expr, name: string, f: ^Fn_Info, slots: []^Expr) {
	if !linting || g.body == nil || at == nil do return
	g.goes_to[Wait_Site{g.body, at}] = g.bodies[name]
	if opens_transaction(f) && len(slots) > 0 do append(&g.transactions, Wait_Site{g.body, at})
}

// Notes what `main` has come to, which is less than what the tests do.
waits_main_walked :: proc(g: ^Wait_Graph) {
	if linting do for key, methods in g.methods do g.of_main[key] = len(methods)
}

// A record written out at `at`, for `lint_waits`.
waits_makes :: proc(g: ^Wait_Graph, at: ^Expr) {
	if !linting || g.body == nil do return
	res, ok := at.res.(Res_Record)
	if !ok || res.info == nil || res.variant >= 0 do return
	for field in res.info.fields do if t := prune(field.type); t != nil && t.kind == .Fn {
		if res.info not_in g.makes do g.makes[res.info] = make([dynamic]Wait_Site)
		append(&g.makes[res.info], Wait_Site{g.body, at})
		return
	}
}

// A call through an interface, which is to what any of its tables has.
waits_dispatch :: proc(g: ^Wait_Graph, at: ^Expr, iface: ^Type, f: ^Fn_Info, slots: []^Expr) {
	if g.body == nil do return
	method := fmt.tprintf("%s.%s", type_key(iface), f.name)
	name := fmt.tprintf("any %s", method)
	if name not_in g.bodies {
		append(&g.dispatches, Wait_Dispatch{waits_body(g, name, f), strings.clone(method)})
		g.bodies[name].method = g.dispatches[len(g.dispatches) - 1].method
	}
	waits_call(g, at, name, f, slots)
	waits_goes_to(g, at, name, f, slots)
}

waits_table_method :: proc(g: ^Wait_Graph, iface: ^Type, method: string, inst: ^Instance) {
	key := fmt.tprintf("%s.%s", type_key(iface), method)
	if key not_in g.methods do g.methods[strings.clone(key)] = make([dynamic]^Wait_Body)
	b := waits_body(g, inst.name, inst.f, inst.f.pkg != nil ? inst.f.pkg.file : nil)
	if inst.f.decl.body == nil do waits_leaf(g, b, nil, inst.f, nil)
	append(&g.methods[key], b)
}

waits_left_out :: proc(g: ^Wait_Graph, inst: ^Instance, value: ^Expr, name: string) {
	g.left_out[Wait_Site{waits_body(g, inst.name, inst.f), value}] = waits_body(g, name)
}

// A function by its name, as a value. One with no body is a body of its own here, for what it does.
waits_value :: proc(g: ^Wait_Graph, e: ^Expr, f: ^Fn_Info, inst: ^Instance) {
	if g.body == nil do return
	b: ^Wait_Body
	if f.decl.is_extern || f.decl.body == nil {
		b = new(Wait_Body)
		b^ = {name = f.name, f = f, file = g.body.file}
		b.of = b
		waits_leaf(g, b, e, f, nil)
	} else if inst != nil do b = waits_body(g, inst.name, inst.f, f.pkg != nil ? f.pkg.file : nil)
	if b != nil do g.values[Wait_Site{g.body, e}] = b
}

waits_named :: proc(g: ^Wait_Graph, v: Let_Stmt, b: ^Binding) {
	if g.body == nil || v.is_var || b == nil || b.type == nil || prune(b.type).kind != .Fn do return
	g.named[Wait_Name{g.body, b}] = v.value
}

waits_gives :: proc(g: ^Wait_Graph, value: ^Expr) {
	if g.body == nil || g.body.outer != nil do return
	if g.body.gives != nil && g.body.gives != value do g.body.gives_many = true
	g.body.gives = value
}

waits_scope :: proc(g: ^Wait_Graph, pos: Pos) {
	if g.body != nil do waits_note(g, g.body, {.Waits, -1, g.body.file, pos, pos.offset + len("scope"), "scope"})
}

waits_invoke :: proc(g: ^Wait_Graph, at, value: ^Expr, held := false) {
	if g.body != nil do append(&g.invokes, Wait_Invoke{g.body, at, value, held})
}

// A call of a function with no body, or of C.
waits_builtin :: proc(g: ^Wait_Graph, e: ^Expr, f: ^Fn_Info, slots: []^Expr) {
	if g.body == nil do return
	waits_leaf(g, g.body, e, f, slots)
	if linting do g.outside[Wait_Site{g.body, e}] = true
}

@(private = "file")
waits_leaf :: proc(g: ^Wait_Graph, b: ^Wait_Body, e: ^Expr, f: ^Fn_Info, slots: []^Expr) {
	note :: proc(g: ^Wait_Graph, b: ^Wait_Body, e: ^Expr, f: ^Fn_Info, kind: Wait_Kind) {
		pos := e != nil ? e.pos : f.decl.pos
		file := e != nil || f.pkg == nil ? b.file : f.pkg.file
		waits_note(g, b, {kind, -1, file, pos, e != nil && file != nil ? waits_end(file, e) : pos.offset + len(f.name), f.name})
	}
	takes_a_function := false
	for p in f.params do if p.type != nil && prune(p.type).kind == .Fn do takes_a_function = true
	if f.decl.is_extern {
		// C can't give way, but in what a package has of the runtime's that does. What it's handed to call back can do anything.
		if takes_a_function || f.library != "" && c_that_waits(f) do note(g, b, e, f, .Unknown)
		return
	}
	if f.library != "prelude" {
		note(g, b, e, f, .Unknown)
		return
	}
	if gives_way(f.owner != nil ? f.owner.name : "", f.name) {
		note(g, b, e, f, .Waits)
		return
	}
	if !takes_a_function do return
	owner := f.owner != nil ? f.owner.name : ""
	which := -1
	switch owner {
	case "":
		switch f.name {
		case "$holdStill", "catchPanic": which = 0
		case "$cancelRun": which = 1
		case "$parallelStart", "$markShared": return // run by another task, or not at all
		}
	case "List":
		if f.name == "sortedBy" do which = 0
	case "Scope":
		// By another task, or as the `scope` ends, which is known to wait.
		if f.name == "spawn" || f.name == "onEnd" do return
	}
	// As a value, there's nothing to say what it would be handed.
	if which < 0 || which >= len(slots) || slots[which] == nil {
		note(g, b, e, f, .Unknown)
		return
	}
	held := f.name == "$holdStill"
	if held do g.holds += 1
	append(&g.invokes, Wait_Invoke{b, e, slots[which], held})
}

// The prelude's own that stop for `cancel_due` in rt/tasks, which is what giving way is to `$holdStill`. What reads `stdin`
// doesn't where a pipe has something already, and does otherwise. `what_the_prelude_waits_in_is_known` holds this to the runtime.
gives_way :: proc(owner, name: string) -> bool {
	switch owner {
	case "": return name == "sleep" || name == "yield" || name == "$parallelWait" || name == "$parallelFor" || name == "$fixtureHostGive"
	case "program": return name == "$waitForStop"
	case "Channel": return name == "$send" || name == "$sendIfOpen" || name == "recv" || name == "$recvWithin"
	case "fs": return true
	case "stdin": return name != "readFromC" // which only says that C will
	}
	return false
}

// The packages' C that can wait on a socket, a process or the blocking pool, but for what's a `blocking fn`, which runs where it is when it's called while
// held. `c_that_waits_is_on_the_list` holds this to the C, and says what's missing.
C_THAT_WAITS := [?]string {
	"sl_brotli_decompress",
	"sl_dbus_read", "sl_dbus_skip", "sl_dbus_read_line", "sl_dbus_write",
	"sl_dyn_next", "sl_dyn_copy_wait", "sl_dyn_copy_send", "sl_dyn_start",
	"sl_fetch_free", "sl_fetch_add_file", "sl_fetch_begin", "sl_fetch_sender", "sl_fetch_sending_free", "sl_fetch_answer", "sl_fetch_push",
	"sl_fetch_panicked", "sl_fetch_end", "sl_fetch_run", "sl_fetch_unlimit", "sl_fetch_next", "sl_fetch_close_idle", "sl_fetch_ws_open", "sl_fetch_ws_send",
	"sl_fetch_ws_close", "sl_fetch_ws_read", "sl_fetch_ws_free",
	"sl_gzip_decompress", "sl_gzip_deflate",
	"sl_http_accept", "sl_http_stop_after", "sl_http_drain", "sl_http_open", "sl_http_close", "sl_http_next", "sl_http_respond", "sl_http_respond_file",
	"sl_http_sends_files", "sl_http_static_tag", "sl_http_static_tags", "sl_http_file_bytes", "sl_http_trailed", "sl_http_h2_offer", "sl_http_h2_next",
	"sl_http_h2_refused", "sl_http_h2_done", "sl_http_h2_body", "sl_http_h2_respond", "sl_http_stream_open", "sl_http_stream_write", "sl_http_stream_wait",
	"sl_http_stream_hang_up", "sl_http_stream_end", "sl_http_stream_last_chunk", "sl_http_stream_trail", "sl_http_h2_trail", "sl_ws_start", "sl_ws_send",
	"sl_ws_close", "sl_ws_read", "sl_ws_end", "sl_http_mp_next", "sl_http_mp_read", "sl_http_mp_save", "sl_http_in_read", "sl_http_in_take",
	"sl_http_in_done",
	"sl_net_free", "sl_net_connect", "sl_net_listen", "sl_net_accept", "sl_net_udp", "sl_net_close", "sl_net_read", "sl_net_read_line",
	"sl_net_read_exactly", "sl_net_write", "sl_net_close_write", "sl_net_send_to", "sl_net_receive", "sl_net_start_tls", "sl_net_half_free", "sl_net_split",
	"sl_net_half_shut", "sl_net_half_read", "sl_net_half_read_line", "sl_net_half_read_exactly", "sl_net_half_write",
	"sl_process_free", "sl_process_start", "sl_process_start_merged", "sl_process_start_group", "sl_process_drain", "sl_process_feed",
	"sl_process_read_line", "sl_process_read", "sl_process_read_either", "sl_process_write", "sl_process_wait", "sl_process_signal_wait",
	"sl_term_mode", "sl_term_read_key",
	"sl_watch_next",
	"sl_zstd_decompress", "sl_zstd_enc_frame", "sl_zstd_enc_stream_add", "sl_zstd_enc_stream_end",
	"gooey_frame_begin", "sl_pg_notify_wait", "sl_pg_listen", "sl_pg_listening", "sl_sqlite_notify_wait",
}

@(private = "file")
c_that_waits :: proc(f: ^Fn_Info) -> bool {
	if f.decl.is_blocking do return false
	if is_sql_pkg(f.pkg) {
		// What SQLite does for a task that's held, it does where it is: see `sl_sqlite_here`.
		switch f.name {
		case "sl_sqlite_run", "sl_sqlite_clear", "sl_sqlite_rows", "sl_sqlite_value", "sl_sqlite_error_state", "sl_sqlite_error_message", "sl_db_is_int", "sl_db_to_int":
			return false
		}
		return true
	}
	return slice.contains(C_THAT_WAITS[:], f.name)
}

@(private = "file")
waits_note :: proc(g: ^Wait_Graph, b: ^Wait_Body, fact: Wait_Fact) {
	for known in b.facts do if known.kind == fact.kind && known.param == fact.param do return
	append(&b.facts, fact)
	append(&g.known, Wait_Known{b, fact})
}

// Charges the body `use` is in with what's known of the one it calls.
@(private = "file")
waits_pass :: proc(g: ^Wait_Graph, callee: ^Wait_Body, use: Wait_Use, fact: Wait_Fact) {
	fact := fact
	if use.how == .Table && fact.kind != .Unknown {
		// It's only known of the call once every table it can come to says so, and `waits_finish` says what never was.
		said := Wait_Said{fact.kind, fact.param}
		use.by.agreed[said] += 1
		if use.by.agreed[said] < use.by.tables {
			if use.by.agreed[said] == 1 do append(&g.partly, Wait_Known{use.by, fact})
			return
		}
	}
	switch fact.kind {
	case .Waits, .Unknown:
		// Where that is in the program's own code, once it comes to it.
		if use.at != nil && !is_users(fact.file) && is_users(use.by.file) {
			fact.file, fact.pos, fact.end, fact.why = use.by.file, use.at.pos, waits_end(use.by.file, use.at), callee.f != nil ? callee.f.name : ""
		}
		if use.held do waits_say(g, use.by, use.at, fact)
		waits_note(g, use.by, fact)
	case .Invokes, .Invokes_Held:
		held := use.held || fact.kind == .Invokes_Held
		switch use.how {
		case .Table:
			waits_note(g, use.by, fact)
		case .Closure:
			fact.kind = held ? .Invokes_Held : .Invokes
			if callee.outer != nil && callee.of == use.by.of {
				// A parameter of the function they're both in.
				waits_note(g, use.by, fact)
			} else do waits_unknown(g, use.by, use.at, held)
		case .Call:
			value: ^Expr
			by := use.by
			if fact.param < len(use.slots) do value = use.slots[fact.param]
			if value == nil && callee.f != nil && fact.param < len(callee.f.decl.args) {
				value = callee.f.decl.args[fact.param].default
				if value != nil do if from := g.left_out[Wait_Site{callee, value}]; from != nil {
					waits_apply(g, {use.by, use.at, value, held}, from)
					return
				}
			}
			waits_apply(g, {by, use.at, value, held}, by)
		}
	}
}

@(private = "file")
waits_unknown :: proc(g: ^Wait_Graph, by: ^Wait_Body, at: ^Expr, held: bool) {
	fact := Wait_Fact{.Unknown, -1, by.file, at != nil ? at.pos : Pos{}, at != nil ? at.end : 0, "callback"}
	if held do waits_say(g, by, at, fact)
	waits_note(g, by, fact)
}

// `v.value`, which is written in `from`, is invoked by `v.by`.
@(private = "file")
waits_apply :: proc(g: ^Wait_Graph, v: Wait_Invoke, from: ^Wait_Body) {
	value, from := v.value, from
	for _ in 0 ..< 16 {
		if value == nil do break
		if call, is_call := value.v.(Call); is_call do if made := call_made(call); made != nil {
			value = made
			continue
		}
		if target := g.values[Wait_Site{from, value}]; target != nil {
			use := Wait_Use{by = v.by, at = v.at, how = .Closure, held = v.held}
			append(&target.uses, use)
			// The facts that are still in the queue find the use there.
			for i := 0; i < len(target.facts); i += 1 do waits_pass(g, target, use, target.facts[i])
			return
		}
		#partial switch res in value.res {
		case Res_Local:
			b := res.binding
			if from.f != nil && !b.assigned {
				for p, i in from.f.bindings {
					if p != b do continue
					if from.of != v.by.of do break
					waits_note(g, v.by, {v.held ? .Invokes_Held : .Invokes, i, v.by.file, value.pos, value.end, b.name})
					return
				}
			}
			found := false
			for body := from; body != nil && !found; body = body.outer {
				if was, ok := g.named[Wait_Name{body, b}]; ok do value, from, found = was, body, true
			}
			if found do continue
		case Res_Call:
			// What a function gives, where that's always the same thing: something it makes, or a parameter that's given back.
			callee := g.called[Wait_Site{from, value}]
			if callee == nil || callee.gives == nil || callee.gives_many do break
			if local, ok := callee.gives.res.(Res_Local); ok && callee.f != nil {
				at := -1
				for p, i in callee.f.bindings do if p == local.binding && !p.assigned do at = i
				if at >= 0 && at < len(res.slots) && res.slots[at] != nil {
					value = res.slots[at]
					continue
				}
			}
			value, from = callee.gives, callee
			continue
		}
		break
	}
	waits_unknown(g, v.by, v.at, v.held)
}

@(private = "file")
waits_say :: proc(g: ^Wait_Graph, by: ^Wait_Body, at: ^Expr, fact: Wait_Fact) {
	site := Wait_Site{by, at}
	if i, said := g.reported[site]; said {
		// What's sure is said rather than what isn't.
		if g.reports[i].fact.kind == .Unknown && fact.kind == .Waits do g.reports[i].fact = fact
		return
	}
	g.reported[site] = len(g.reports)
	append(&g.reports, Wait_Report{by, at, fact})
}

// Passes on each fact from `at`, and those that come of it.
@(private = "file")
waits_follow :: proc(g: ^Wait_Graph, at: ^int) {
	for ; at^ < len(g.known); at^ += 1 {
		known := g.known[at^]
		// Those added meanwhile are given what's known as they're added.
		for u := 0; u < len(known.body.uses); u += 1 do waits_pass(g, known.body, known.body.uses[u], known.fact)
	}
}

// The end of what's called there, and not of what it's handed, which can go on for many lines.
@(private = "file")
waits_end :: proc(file: ^Source_File, e: ^Expr) -> int {
	end := e.end
	if call, is_call := e.v.(Call); is_call do end = call.callee.end
	if end < e.pos.offset || end > len(file.text) do return e.end // made from a query, whose text is its own
	if line := strings.index_byte(file.text[e.pos.offset:end], '\n'); line >= 0 do end = e.pos.offset + line
	return end
}

// Follows everything that was told, and refuses each held function that's known to give way.
waits_finish :: proc(g: ^Wait_Graph) {
	if g.holds > 0 {
		for d in g.dispatches do if methods, any := g.methods[d.method]; any {
			d.body.tables += len(methods)
			for m in methods do append(&m.uses, Wait_Use{by = d.body, how = .Table})
		}
		for v in g.invokes do waits_apply(g, v, v.by)
		at := 0
		waits_follow(g, &at)
		for p in g.partly {
			if p.body.agreed[Wait_Said{p.fact.kind, p.fact.param}] == p.body.tables do continue
			fact := p.fact
			fact.kind, fact.param = .Unknown, -1
			waits_note(g, p.body, fact)
		}
		waits_follow(g, &at)
	}
	if !g.reporting {
		for r in g.reports do if r.fact.kind == .Waits do waits_refuse(r)
		return
	}
	for r in g.reports {
		pos := r.at != nil ? r.at.pos : Pos{}
		fmt.eprintfln("held %s:%d:%d %v %s:%d:%d %s", path_at(r.by.file, pos.offset), pos.line, pos.col, r.fact.kind,
		              path_at(r.fact.file, r.fact.pos.offset), r.fact.pos.line, r.fact.pos.col, r.fact.why)
	}
	fmt.eprintfln("waits calls=%d closures=%d holds=%d facts=%d reports=%d", g.calls, g.closures, g.holds, len(g.known), len(g.reports))
}

// Said once for each place in the program, however many types it's made for: at the call that hands the function over, or for one that's a library's,
// at the program's call that comes to it.
@(private = "file")
waits_refuse :: proc(r: Wait_Report) {
	by, at := r.by, r.at
	if at == nil || !is_users(by.file) {
		seen := make(map[^Wait_Body]bool, context.temp_allocator)
		queue := make([dynamic]^Wait_Body, context.temp_allocator)
		append(&queue, r.by)
		seen[r.by] = true
		search: for i := 0; i < len(queue); i += 1 {
			body := queue[i]
			for use in body.uses {
				if use.at != nil && is_users(use.by.file) {
					by, at = use.by, use.at
					break search
				}
				if use.by not_in seen {
					seen[use.by] = true
					append(&queue, use.by)
				}
			}
			// Whoever makes a closure is as near as is known to what invokes it.
			if body.outer != nil && body.outer not_in seen {
				seen[body.outer] = true
				append(&queue, body.outer)
			}
		}
	}
	file, pos, end := c.root.file, Pos{0, 1, 1}, 1
	if at != nil && is_users(by.file) do file, pos, end = by.file, at.pos, waits_end(by.file, at)
	name, ours := "", false
	if at != nil do if call, is_call := at.res.(Res_Call); is_call && call.f != nil {
		name = call.f.name
		ours = call.f.library == "prelude"
	}
	message, help: string
	switch {
	case ours:
		message = fmt.tprintf("what's given to `%s` can't give way, and this can", name)
		help = fmt.tprintf("Do what waits before `%s`, and use what came of it inside. Another task could change the value during the wait, and that change would be lost.", name)
	case name != "":
		message = fmt.tprintf("what's given to `%s` can't give way, and this can: it runs inside an `update` or the like of an `Atom` or a `SharedMap`", name)
		help = fmt.tprintf("Do what waits before `%s`, and use what came of it inside. Another task could change the value during the wait, and that change would be lost.", name)
	case:
		message = "this runs inside an `update` or the like of an `Atom` or a `SharedMap`, which can't give way, and it can"
		help = "Do what waits before that, and use what came of it inside. Another task could change the value during the wait, and that change would be lost."
	}
	d := report(file, pos, end, message, help)
	why := r.fact.why
	label := why == "" || strings.has_prefix(why, "$") ? "it can give way here" : fmt.tprintf("`%s` can give way", why)
	relate(d, r.fact.pos, r.fact.end, label, r.fact.file)
}
