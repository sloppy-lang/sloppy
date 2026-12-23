package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"

/*
`wait-in-transaction`: a request to another server, a process, or the like, that's made while a transaction is open. The transaction stays open for as long
as that takes, with the rows it has locked and its connection, and on SQLite with every other writer waiting.

It starts from what `walk_concrete` told `waits.odin` of the program: which body each call goes to, with its types known. From the closure
that's handed to each `db.transaction`, `evaluate` goes through what runs, in order, and into what that calls. It keeps what's known of each
value: a `bool`, an `Option`, a function, and a record or a variant of those. So of `if held { ... }` it goes into nothing where `held` was passed
as `false`, and a function that's handed on is followed to where it's called. What isn't known is taken either way, and a function that isn't
known, as one from a list, isn't followed.

What the function that opens it is handed is what the program calls it with, each way by itself (`ways_into`). So nothing is said of a `loud: bool`
that's `false` in every call, and what's handed to a library's or the program's own function that runs it in a transaction is found where it's
written. Where a function comes out of a record that isn't known, as a queue's handler does, each one that the program makes is tried (`made_of`).

Nothing is said of a test, and what a test calls something with, or stands in for, says nothing of the program.
*/

// What's known of a value.
@(private = "file")
Known :: struct {
	kind:  enum u8 {
		Nothing,
		Bool,
		Variant,
		Record,
		Function,
		Scope, // a `scope` that's in the transaction, which waits for its tasks as it ends
	},
	index: int, // which variant, or 1 for `true`
	info:  ^Named_Info, // of a variant or a record
	parts: []Known, // what that holds, by position
	body:  ^Wait_Body, // of a function
	frame: ^Frame, // where a closure was made
	of:    ^Binding, // of `Nothing`, the name it's from, if what that has is a record with a function in it
}

@(private = "file")
Answer :: enum u8 {
	No,
	Maybe,
	Yes,
}

// A body that's run with some of what it's handed known.
@(private = "file")
Frame :: struct {
	body:    ^Wait_Body,
	outer:   ^Frame,
	values:  map[^Binding]Known,
	running: bool,
	level:   int,
	first:   ^Reached, // the first thing in it that waits
	asked:   bit_set[Wait_For], // of whom something's been asked by its end
	gives:   Known,
	gave:    bool,
	left:    bool, // nothing goes on from here
	came:    map[^Expr]Came, // for one that's only looked through, each call, closure and record in it that's come to
}

// What a call was made with, or what a record is.
@(private = "file")
Came :: struct {
	self: Known,
	args: []Known,
}

// One way that the program calls a function, and how it comes to there.
@(private = "file")
Way_In :: struct {
	frame: ^Frame,
	file:  ^Source_File,
	at:    ^Expr,
	up:    ^Way_In,
}

@(private = "file")
Ways_Of :: struct {
	body: ^Wait_Body,
	up:   int, // how far up that is from where they were asked for, as they're only followed so far
}

@(private = "file")
Made :: struct {
	record: Known,
	way:    ^Way_In,
}

// A call that waits, or that comes to one that does.
@(private = "file")
Reached :: struct {
	body: ^Wait_Body, // that it's in
	file: ^Source_File,
	at:   ^Expr,
	f:    ^Fn_Info, // what's called, or nil if that's a value
	next: ^Reached,
}

@(private = "file")
Waits_Walk :: struct {
	g:        ^Wait_Graph,
	frames:   map[string]^Frame,
	ways:     map[Ways_Of][]^Way_In,
	finding:  map[^Wait_Body]bool, // whose are being found
	name:     ^Binding, // one that's given a value it could have, and
	given:    Known, // that
	frame:    ^Frame,
	root:     ^Frame, // the transaction's own
	found:    [dynamic]^Reached, // in that
	asked:    bit_set[Wait_For], // of whom something's been asked so far in it
	shallow:  bool, // it's only looked through, and nothing that's called is gone into
	level:    int,
	cut:      int, // the outermost frame that a call came back to while it was running
	steps:    int,
	lost:     [dynamic]^Binding, // the names of records that a function was called from, and which of the program's they are isn't known
	stand_in: map[^Wait_Body][dynamic]^Wait_Body, // for a method, what a call through its interface goes to
	as_value: map[^Wait_Body]bool, // the functions that are handed to something
	made:     map[^Named_Info][]Made,
	file:     ^Source_File, // the one that's linted, and
	of_project: bool, // whether the project's others are too
	said:     [dynamic]Said,
}

@(private = "file")
Said :: struct {
	in_transaction: ^Reached, // the call in it
	waits:          ^Reached, // the last on the way that's in the program's own code
	what:           ^Fn_Info, // what that comes to
	opened:         Wait_Site,
	way:            ^Way_In, // how what's done in it was come to
	handed:         bool, // and that was handed to what opens it
}

@(private = "file")
MOST_LEVELS :: 150

@(private = "file")
MOST_STEPS :: 50_000

// How many ways of calling one function are looked at, and how far up.
@(private = "file")
MOST_WAYS :: 64

@(private = "file")
MOST_UP :: 4

lint_waits :: proc(file: ^Source_File, of_project: bool) {
	g := c.waits
	if g == nil || len(g.transactions) == 0 do return
	w := Waits_Walk{g = g, cut = max(int), file = file, of_project = of_project}
	for d in g.dispatches {
		methods := g.methods[d.method] or_else nil
		for m in methods {
			if m not_in w.stand_in do w.stand_in[m] = make([dynamic]^Wait_Body)
			append(&w.stand_in[m], d.body)
		}
	}
	for _, body in g.values do if body.closure == nil do w.as_value[body] = true
	for t in g.transactions {
		if in_a_test(t.body) do continue
		clear(&w.lost)
		look(&w, t, nil)
		lost := slice.clone(w.lost[:], context.temp_allocator)
		for b in lost {
			for m in made_of(&w, record_of(b.type)) {
				frames, ways := w.frames, w.ways
				w.frames, w.ways, w.name, w.given = nil, nil, b, m.record
				look(&w, t, m.way)
				w.frames, w.ways, w.name, w.given = frames, ways, nil, {}
			}
		}
	}
	slice.sort_by(w.said[:], proc(a, b: Said) -> bool {
		x, y := a.in_transaction, b.in_transaction
		return x.file != y.file ? x.file.path < y.file.path : x.at.pos.offset < y.at.pos.offset
	})
	for said in w.said do say_wait(said)
}

// The calls written in `f`, or in `closure` if it's that, that wait for somebody else who's asked there, for `write-not-undone`.
waits_in :: proc(file: ^Source_File, f: ^Fn_Info, closure: ^Expr) -> (out: map[^Expr]bool) {
	if c.waits == nil do return
	w := Waits_Walk{g = c.waits, cut = max(int), file = file}
	run_as_root :: proc(w: ^Waits_Walk, body: ^Wait_Body, out: ^map[^Expr]bool) {
		clear(&w.found)
		w.root, w.asked = new(Frame), {}
		run_in(w, w.root, body, nil, {}, nil)
		for r in w.found do out[r.at] = true
	}
	if closure == nil do for _, body in w.g.bodies do if body.f == f do run_as_root(&w, body, &out)
	if closure != nil do for _, body in w.g.values do if body.closure == closure do run_as_root(&w, body, &out)
	return
}

// Runs what's done in the transaction that's opened at `t`, for each way that its function is called.
@(private = "file")
look :: proc(w: ^Waits_Walk, t: Wait_Site, given: ^Way_In) {
	for way in ways_into(w, t.body.of) {
		frame := down_to(w, way.frame, t.body)
		if frame == nil do continue
		came, comes := frame.came[t.at]
		if !comes || len(came.args) == 0 do continue
		work := came.args[0]
		if work.kind != .Function {
			if work.of != nil do lose(w, work.of)
			continue
		}
		clear(&w.found)
		w.root, w.asked = new(Frame), {}
		run_in(w, w.root, work.body, work.frame, {}, nil)
		w.root = nil
		for r in w.found do keep(w, t, work, r, given != nil ? given : way)
	}
}

// Whether `body` is a test's, or in a file of tests.
@(private = "file")
in_a_test :: proc(body: ^Wait_Body) -> bool {
	of := body.of
	if of.block != nil do return true
	if of.f == nil do return false
	return of.f.decl.is_test || strings.has_suffix(path_at(of.f.pkg != nil ? of.f.pkg.file : body.file, of.f.decl.pos.offset), "_test.slop")
}

// Keeps what's to be said of `r`, a call in the transaction opened at `t` that waits, if that's for the program's own code.
@(private = "file")
keep :: proc(w: ^Waits_Walk, t: Wait_Site, work: Known, r: ^Reached, way: ^Way_In) {
	said := Said{opened = t, way = way}
	for at := r; at != nil; at = at.next {
		said.what = at.f
		// One that's opened inside it is looked at by itself.
		if at.f != nil && opens_transaction(at.f) do return
		if at.at == nil || !is_users(at.file) do continue
		said.waits = at
		// The call that's furthest in, of those written in the transaction itself. What's handed to the function that opens it is somebody else's.
		closure := work.body.closure
		inside := closure != nil && at.file == work.body.file && at.at.pos.offset >= closure.pos.offset && at.at.end <= closure.end
		if said.in_transaction == nil || inside || is_handed(t, said.in_transaction.at) do said.in_transaction = at
	}
	said.handed = !is_users(t.body.file) || said.in_transaction != nil && said.in_transaction.body.of != t.body.of
	at := said.in_transaction
	if at == nil || at.file != w.file && !w.of_project || in_a_test(at.body) do return
	for known in w.said do if known.in_transaction.file == at.file && known.in_transaction.at.pos.offset == at.at.pos.offset do return
	append(&w.said, said)
}

// Whether `at` calls what was handed to the function that opens the transaction.
@(private = "file")
is_handed :: proc(t: Wait_Site, at: ^Expr) -> bool {
	call, is_call := at.v.(Call)
	if _, is_value := at.res.(Res_Value_Call); !is_call || !is_value || t.body.of.f == nil do return false
	local, is_local := call.callee.res.(Res_Local)
	return is_local && slice.contains(t.body.of.f.bindings, local.binding)
}

// What's called at `at`, as it's written there.
@(private = "file")
called_as :: proc(file: ^Source_File, at: ^Expr) -> string {
	call, is_call := at.v.(Call)
	if !is_call do return ""
	from, to := call.callee.pos.offset, call.callee.end
	if from < 0 || to > len(file.text) || from >= to do return ""
	text := file.text[from:to]
	if strings.index_byte(text, '\n') >= 0 || len(text) > 40 {
		// The last of a chain of calls.
		field, is_field := call.callee.v.(Field_Expr)
		if !is_field do return ""
		text = field.name
	}
	return text
}

@(private = "file")
end_of_call :: proc(file: ^Source_File, at: ^Expr) -> (pos: Pos, end: int) {
	pos, end = at.pos, at.end
	if call, is_call := at.v.(Call); is_call {
		end = call.callee.end
		if field, is_field := call.callee.v.(Field_Expr); is_field && strings.index_byte(file.text[pos.offset:end], '\n') >= 0 do pos, end = field.name_pos, field.name_end
	}
	return
}

@(private = "file")
say_wait :: proc(s: Said) {
	at, waits := s.in_transaction, s.waits
	name := called_as(at.file, at.at)
	name = name != "" ? fmt.tprintf("`%s`", name) : "this"
	pos, end := end_of_call(at.file, at.at)
	message: string
	who, _ := others(s.what)
	switch {
	case who != .Clock: message = fmt.aprintf("%s can wait for %s while a transaction is open", name, WHO[who])
	case at.next == nil: message = "this sleeps while a transaction is open"
	case: message = fmt.aprintf("%s can sleep while a transaction is open", name)
	}
	help := "Until it's done, the transaction keeps its connection and what it has locked, and on SQLite nothing else can write. Do it before the transaction, or after it."
	opens: ^Fn_Info
	if s.way != nil && s.way.at != nil do if res, is_call := s.way.at.res.(Res_Call); is_call do opens = res.f
	if s.handed && opens != nil do for arg, i in opens.decl.args {
		if arg.name == "transaction" && arg.default != nil do help = fmt.aprintf("Until it's done, the transaction keeps its connection and what it has locked, and on SQLite nothing else can write. Pass `transaction: false` to `%s`, which runs it with none open.", opens.name)
	}
	d := report(at.file, pos, end, message, help)
	if d == nil do return
	d.lint = "wait-in-transaction"
	if !s.handed {
		from, to := end_of_call(s.opened.body.file, s.opened.at)
		relate(d, from, to, "the transaction it's in", s.opened.body.file == at.file ? nil : s.opened.body.file)
	} else {
		for up := s.way; up != nil; up = up.up do if up.at != nil && is_users(up.file) {
			res := up.at.res.(Res_Call) or_continue
			from, to := end_of_call(up.file, up.at)
			relate(d, from, to, fmt.aprintf("`%s` runs it in a transaction", res.f.name), up.file == at.file ? nil : up.file)
			break
		}
	}
	if waits != at {
		from, to := end_of_call(waits.file, waits.at)
		relate(d, from, to, "what waits", waits.file == at.file ? nil : waits.file)
	}
}

// ---- What a function is called with

// `body`, a function's, with what's known of what it's handed in each way that the program calls it.
@(private = "file")
ways_into :: proc(w: ^Waits_Walk, body: ^Wait_Body, up := 0) -> []^Way_In {
	if ways, known := w.ways[{body, up}]; known do return ways
	if w.finding[body] do return nil
	w.finding[body] = true
	defer w.finding[body] = false
	out := make([dynamic]^Way_In)
	add :: proc(w: ^Waits_Walk, out: ^[dynamic]^Way_In, way: Way_In) {
		for known in out do if known.frame == way.frame do return
		append(out, new_clone(way))
	}
	// What a test calls it with says nothing of the program.
	calls := make([dynamic]Wait_Use, context.temp_allocator)
	for use in body.uses do if !in_a_test(use.by) do append(&calls, use)
	through := w.stand_in[body] or_else nil
	for one in through do for use in one.uses do if !in_a_test(use.by) do append(&calls, use)
	// Of one that something else calls, nothing is known.
	alone := len(calls) == 0 || body in w.as_value || up == MOST_UP
	if up < MOST_UP do for use in calls {
		if use.how != .Call || use.at == nil || use.by.of == body do continue
		to := w.g.goes_to[Wait_Site{use.by, use.at}]
		if to != body && !slice.contains(through[:], to) || use.by.of.f == nil && use.by.of.block == nil && use.by.of.value == nil {
			alone = true
			continue
		}
		for way in ways_into(w, use.by.of, up + 1) {
			by := down_to(w, way.frame, use.by)
			if by == nil do continue
			came, comes := by.came[use.at]
			if !comes || len(out) == MOST_WAYS do continue
			add(w, &out, {look_through(w, body, nil, came.self, came.args), use.by.file, use.at, way})
		}
	}
	if alone do add(w, &out, {frame = look_through(w, body, nil, {}, nil)})
	w.ways[{body, up}] = out[:]
	return out[:]
}

// The frame of `body`, a closure in what `frame` is of or that itself, or nil if it isn't come to.
@(private = "file")
down_to :: proc(w: ^Waits_Walk, frame: ^Frame, body: ^Wait_Body) -> ^Frame {
	if body.outer == nil do return frame
	outer := down_to(w, frame, body.outer)
	if outer == nil || body.closure not_in outer.came do return nil
	return look_through(w, body, outer, {}, nil)
}

@(private = "file")
look_through :: proc(w: ^Waits_Walk, body: ^Wait_Body, outer: ^Frame, self: Known, args: []Known) -> ^Frame {
	was, root, asked := w.shallow, w.root, w.asked
	w.shallow, w.root, w.asked = true, nil, {}
	defer w.shallow, w.root, w.asked = was, root, asked
	return run(w, body, outer, self, args)
}

// The type of record that `t` is, or an `Option` of, if the program makes ones with a function in them.
@(private = "file")
record_of :: proc(t: ^Type) -> ^Named_Info {
	t := prune(t)
	if t != nil && t.kind == .Named && t.info == option_info && len(t.args) == 1 do t = prune(t.args[0])
	return t != nil && t.kind == .Named ? t.info : nil
}

// Each record of a type that the program makes, with what's known of it there.
@(private = "file")
made_of :: proc(w: ^Waits_Walk, info: ^Named_Info) -> []Made {
	if made, known := w.made[info]; known do return made
	w.made[info] = nil
	out := make([dynamic]Made)
	sites := w.g.makes[info] or_else nil
	for site in sites do if !in_a_test(site.body) do for way in ways_into(w, site.body.of) {
		frame := down_to(w, way.frame, site.body)
		if frame == nil do continue
		came, comes := frame.came[site.at]
		if !comes || came.self.kind != .Record do continue
		seen := false
		for m in out do if same(m.record, came.self) do seen = true
		if !seen do append(&out, Made{came.self, way})
	}
	w.made[info] = out[:]
	return out[:]
}

@(private = "file")
lose :: proc(w: ^Waits_Walk, b: ^Binding) {
	if !slice.contains(w.lost[:], b) do append(&w.lost, b)
}

// ---- Running a body

@(private = "file")
key_of :: proc(b: ^strings.Builder, k: Known) {
	switch k.kind {
	case .Nothing:
		strings.write_byte(b, '_')
		if k.of != nil do fmt.sbprintf(b, "%p", k.of)
	case .Bool: strings.write_byte(b, k.index == 1 ? 't' : 'f')
	case .Scope: strings.write_byte(b, 's')
	case .Function: fmt.sbprintf(b, "%p/%p", k.body, k.frame)
	case .Variant, .Record:
		fmt.sbprintf(b, "%p.%d(", k.info, k.index)
		for p in k.parts {
			key_of(b, p)
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, ')')
	}
}

// `body` with this known of what it's handed, run once for each such.
@(private = "file")
run :: proc(w: ^Waits_Walk, body: ^Wait_Body, outer: ^Frame, self: Known, args: []Known) -> ^Frame {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%p/%p/%d/%d:", body, outer, int(w.shallow), transmute(u8)w.asked)
	key_of(&b, self)
	for a in args {
		strings.write_byte(&b, ';')
		key_of(&b, a)
	}
	if frame, known := w.frames[strings.to_string(b)]; known {
		if frame.running do w.cut = min(w.cut, frame.level)
		w.asked += frame.asked
		return frame
	}
	frame := new(Frame)
	if w.level >= MOST_LEVELS || w.steps >= MOST_STEPS {
		w.cut = 0
		return frame
	}
	key := strings.clone(strings.to_string(b))
	w.frames[key] = frame
	run_in(w, frame, body, outer, self, args)
	// Found with nothing known of a call that it's still in, so it may not be the same from elsewhere.
	if frame.first == nil && w.cut < frame.level do delete_key(&w.frames, key)
	if w.cut >= frame.level do w.cut = max(int)
	return frame
}

@(private = "file")
run_in :: proc(w: ^Waits_Walk, frame: ^Frame, body: ^Wait_Body, outer: ^Frame, self: Known, args: []Known) {
	kept := w.frame
	w.level += 1
	w.steps += 1
	frame.body, frame.outer, frame.level, frame.running = body, outer, w.level, true
	w.frame = frame
	defer {
		frame.running = false
		frame.asked = w.asked
		w.frame = kept
		w.level -= 1
	}
	if body.closure != nil {
		if res, ok := body.closure.res.(Res_Lambda); ok do for p, i in res.params do name(w, p, i < len(args) ? args[i] : {})
		lambda := body.closure.v.(Lambda)
		if block, is_block := lambda.body.v.(Block_Expr); is_block do go_through(w, block.block)
		else do give(frame, evaluate(w, lambda.body))
		return
	}
	if body.block != nil {
		go_through(w, body.block)
		return
	}
	if body.value != nil {
		give(frame, evaluate(w, body.value))
		return
	}
	if body.f == nil do return
	if body.f.decl.body == nil {
		// One with no body here, as a value.
		leaf(w, nil, body.f)
		return
	}
	name(w, body.f.self_binding, self)
	for p, i in body.f.bindings do name(w, p, i < len(args) ? args[i] : {})
	go_through(w, body.f.decl.body)
}

@(private = "file")
name :: proc(w: ^Waits_Walk, b: ^Binding, k: Known) {
	if b == nil || b.is_var || b.assigned do return
	k := k
	if k.kind == .Nothing {
		if b == w.name do k = w.given
		else if k.of == nil && record_of(b.type) in w.g.makes do k.of = b
	}
	if k.kind != .Nothing || k.of != nil do w.frame.values[b] = k
}

@(private = "file")
give :: proc(frame: ^Frame, k: Known) {
	frame.gives = frame.gave ? joined(frame.gives, k) : k
	frame.gave = true
}

@(private = "file")
same :: proc(a, b: Known) -> bool {
	if a.kind != b.kind || a.index != b.index || a.info != b.info || a.body != b.body || a.frame != b.frame || a.of != b.of || len(a.parts) != len(b.parts) do return false
	for p, i in a.parts do if !same(p, b.parts[i]) do return false
	return true
}

@(private = "file")
joined :: proc(a, b: Known) -> Known {
	return same(a, b) ? a : {}
}

// What's at the end of it, which is what waits.
@(private = "file")
comes_to :: proc(r: ^Reached) -> ^Fn_Info {
	last := r
	for last.next != nil do last = last.next
	return last.f
}

@(private = "file")
note :: proc(w: ^Waits_Walk, at: ^Expr, f: ^Fn_Info, next: ^Reached) {
	if w.shallow do return
	r := new(Reached)
	r^ = {w.frame.body, w.frame.body.file, at, f, next}
	// A sleep between two looks at something is less to say than what it waits for.
	if w.frame.first == nil || sleeps(comes_to(w.frame.first)) && !sleeps(comes_to(r)) do w.frame.first = r
	if w.frame == w.root do append(&w.found, r)
}

// Who's waited for.
Wait_For :: enum u8 {
	Nobody,
	Server,
	Program,
	Client, // whoever sent the request
	Clock,
}

@(private = "file")
WHO := #partial [Wait_For]string {
	.Server  = "another server",
	.Program = "another program",
	.Client  = "the client",
}

Wait_Part :: enum u8 {
	Asks,
	Waits,
}

// The libraries' C that asks somebody else for something, and what waits for their answer. What waits for files or the database isn't here. An answer
// counts only if it was asked for in the transaction too: the lines of a program that was started before it may be just what it's there to write down.
C_THAT_ASKS_OTHERS := [?]struct {
	name: string,
	who:  Wait_For,
	does: bit_set[Wait_Part],
} {
	{"sl_fetch_run", .Server, {.Asks, .Waits}},
	{"sl_fetch_answer", .Server, {.Asks, .Waits}},
	{"sl_fetch_ws_open", .Server, {.Asks, .Waits}},
	{"sl_fetch_ws_send", .Server, {.Asks}},
	{"sl_fetch_ws_read", .Server, {.Waits}},
	{"sl_net_connect", .Server, {.Asks, .Waits}},
	{"sl_net_start_tls", .Server, {.Asks, .Waits}},
	{"sl_net_write", .Server, {.Asks}},
	{"sl_net_half_write", .Server, {.Asks}},
	{"sl_net_send_to", .Server, {.Asks}},
	{"sl_net_read", .Server, {.Waits}},
	{"sl_net_read_line", .Server, {.Waits}},
	{"sl_net_read_exactly", .Server, {.Waits}},
	{"sl_net_half_read", .Server, {.Waits}},
	{"sl_net_half_read_line", .Server, {.Waits}},
	{"sl_net_half_read_exactly", .Server, {.Waits}},
	{"sl_net_receive", .Server, {.Waits}},
	{"sl_process_start", .Program, {.Asks}},
	{"sl_process_start_merged", .Program, {.Asks}},
	{"sl_process_start_group", .Program, {.Asks}},
	{"sl_process_feed", .Program, {.Asks}},
	{"sl_process_write", .Program, {.Asks}},
	{"sl_process_drain", .Program, {.Waits}},
	{"sl_process_wait", .Program, {.Waits}},
	{"sl_process_read", .Program, {.Waits}},
	{"sl_process_read_line", .Program, {.Waits}},
	{"sl_process_read_either", .Program, {.Waits}},
	{"sl_dbus_write", .Program, {.Asks}},
	{"sl_dbus_read", .Program, {.Waits}},
	{"sl_dbus_read_line", .Program, {.Waits}},
	{"sl_http_mp_next", .Client, {.Asks, .Waits}},
	{"sl_http_mp_read", .Client, {.Asks, .Waits}},
	{"sl_http_mp_save", .Client, {.Asks, .Waits}},
	{"sl_http_in_read", .Client, {.Asks, .Waits}},
	{"sl_http_in_take", .Client, {.Asks, .Waits}},
	{"sl_ws_read", .Client, {.Asks, .Waits}},
}

// What `f`, which has no body here, does with whom. What a program's own C does isn't known.
@(private = "file")
others :: proc(f: ^Fn_Info) -> (who: Wait_For, does: bit_set[Wait_Part]) {
	if sleeps(f) do return .Clock, {.Asks, .Waits}
	if !f.decl.is_extern || f.library == "" do return
	// As C has it: where one library's part replaces another's function, as `std/otel`'s does of a request, what it replaced has another name.
	name := c_fn_name(f)
	for one in C_THAT_ASKS_OTHERS do if one.name == name do return one.who, one.does
	return
}

@(private = "file")
sleeps :: proc(f: ^Fn_Info) -> bool {
	return f.library == "prelude" && !f.decl.is_extern && f.owner == nil && f.name == "sleep"
}

// A call of what has no body here.
@(private = "file")
leaf :: proc(w: ^Waits_Walk, at: ^Expr, f: ^Fn_Info) {
	who, does := others(f)
	if .Asks in does do w.asked += {who}
	if .Waits in does && who in w.asked do note(w, at, f, nil)
}

// ---- Statements

@(private = "file")
go_through :: proc(w: ^Waits_Walk, b: ^Block) -> (last: Known) {
	if b == nil do return
	for s in b.stmts {
		last = go_through_stmt(w, s)
		if w.frame.left do return {}
	}
	return
}

@(private = "file")
go_through_stmt :: proc(w: ^Waits_Walk, s: ^Stmt) -> Known {
	switch v in s.v {
	case Let_Stmt:
		k := evaluate(w, v.value)
		if v.otherwise != nil {
			works := holds(k)
			if works != .Yes {
				go_through(w, v.otherwise)
				if works == .Maybe do w.frame.left = false
			}
			k = held_by(k)
		}
		if p := let_pattern(v); p != nil do takes(w, p, k)
		else if !v.is_var do name(w, c.bindings[s], k)
	case Assign_Stmt:
		evaluate(w, v.target)
		evaluate(w, v.value)
	case Expr_Stmt:
		return evaluate(w, v.expr)
	case Return_Stmt:
		give(w.frame, evaluate(w, v.value))
		w.frame.left = true
	case Jump_Stmt:
		w.frame.left = true
	case While_Stmt:
		runs := Answer.Maybe
		for {
			asked := w.asked
			k := evaluate(w, v.cond)
			if v.pattern != nil do runs = takes(w, v.pattern, k)
			else if v.let_name != "" {
				runs = holds(k)
				name(w, c.bindings[s], held_by(k))
			} else do runs = truth(k)
			if runs == .No do return {}
			go_through(w, v.body)
			w.frame.left = false
			if w.asked == asked do break // What one turn asks for, the next can wait for.
		}
		w.frame.left = runs == .Yes && !v.has_break
	case For_Stmt:
		evaluate(w, v.iterable)
		name(w, c.bindings[s], {})
		for {
			asked := w.asked
			go_through(w, v.body)
			w.frame.left = false
			if w.asked == asked do break
		}
	case Defer_Stmt:
		evaluate(w, v.expr)
	case Assert_Stmt:
		evaluate(w, v.cond)
	case Scope_Stmt:
		if !w.shallow do name(w, c.bindings[s], {kind = .Scope})
		go_through(w, v.body)
	}
	return {}
}

// ---- What a value is

@(private = "file")
truth :: proc(k: Known) -> Answer {
	return k.kind != .Bool ? .Maybe : k.index == 1 ? .Yes : .No
}

@(private = "file")
known_bool :: proc(yes: bool) -> Known {
	return {kind = .Bool, index = int(yes)}
}

@(private = "file")
answered :: proc(a: Answer) -> Known {
	return a == .Maybe ? {} : known_bool(a == .Yes)
}

// Whether an `Option` has something, or a `Result` is `Ok`. A value that's put where an `Option` goes is what it has.
@(private = "file")
holds :: proc(k: Known) -> Answer {
	if k.kind == .Nothing do return .Maybe
	if k.kind != .Variant || k.info != option_info && k.info != result_info do return .Yes
	return k.index == 0 ? .Yes : .No
}

@(private = "file")
held_by :: proc(k: Known) -> Known {
	if k.kind != .Variant || k.info != option_info && k.info != result_info do return k
	return k.index == 0 && len(k.parts) == 1 ? k.parts[0] : {}
}

// Whether `p` takes it, giving names to its parts.
@(private = "file")
takes :: proc(w: ^Waits_Walk, p: ^Pattern, k: Known) -> Answer {
	if p == nil do return .Maybe
	switch v in p.v {
	case Pat_Wild:
		return .Yes
	case Pat_Bind:
		name(w, c.bindings[p], k)
		return .Yes
	case Pat_Ctor:
		k := k
		if v.info == option_info && k.kind != .Nothing && (k.kind != .Variant || k.info != option_info) do k = {kind = .Variant, info = option_info, parts = slice.clone([]Known{k})}
		if k.kind != .Variant || k.info != v.info || len(v.parts) == 0 do return .Maybe
		if k.info.variants[k.index].name != v.parts[len(v.parts) - 1] do return .No
		answer := Answer.Yes
		for arg, i in v.args do answer = min(answer, takes(w, arg, i < len(k.parts) ? k.parts[i] : {}))
		for &field in v.fields {
			if field.pattern != nil do answer = min(answer, takes(w, field.pattern, {}))
		}
		return answer
	case Pat_Lit:
		if lit, is_bool := v.value.v.(Bool_Lit); is_bool && k.kind == .Bool do return (k.index == 1) == lit.value ? .Yes : .No
	case Pat_Typed:
		name(w, c.bindings[p], k)
	case Pat_Alt:
		answer := Answer.No
		for option in v.options do answer = max(answer, takes(w, option, k))
		return answer
	case Pat_Range:
	}
	return .Maybe
}

// What's known of `e`, having gone through what working it out runs.
@(private = "file")
evaluate :: proc(w: ^Waits_Walk, e: ^Expr) -> Known {
	if e == nil do return {}
	k := evaluated(w, e)
	if e.type != nil && prune(e.type).kind == .Never do w.frame.left = true
	return k
}

@(private = "file")
evaluated :: proc(w: ^Waits_Walk, e: ^Expr) -> Known {
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Match_Type:
	case Bool_Lit:
		return known_bool(v.value)
	case Dot_Name, Ident:
		return named(w, e)
	case String_Lit:
		for part in v.parts do evaluate(w, part)
	case List_Lit:
		for item in v.items do evaluate(w, item)
	case Field_Expr:
		#partial switch _ in e.res {
		case Res_Fn, Res_Const, Res_Unit: return named(w, e)
		}
		k := evaluate(w, v.base)
		if k.of != nil do return k
		if k.kind == .Record do for f, i in k.info.fields do if f.name == v.name && i < len(k.parts) && !f.is_var do return k.parts[i]
	case Call:
		if made := call_made(v); made != nil do return evaluate(w, made)
		return called(w, e, v)
	case Record_Lit:
		res, ok := e.res.(Res_Record)
		if !ok || res.info == nil || res.variant >= 0 {
			for f in v.fields do if !f.from_default do evaluate(w, f.value)
			return {}
		}
		parts := make([]Known, len(res.info.fields))
		for f in v.fields {
			k := f.from_default ? written_out(f.value) : evaluate(w, f.value)
			for field, i in res.info.fields do if field.name == f.name do parts[i] = k
		}
		k := as_record(res.info, parts)
		if w.shallow do w.frame.came[e] = {self = k}
		return k
	case With_Expr:
		k := evaluate(w, v.base)
		parts := slice.clone(k.kind == .Record ? k.parts : nil)
		for f in v.fields {
			part := evaluate(w, f.value)
			if k.kind == .Record do for field, i in k.info.fields do if field.name == f.name && i < len(parts) do parts[i] = part
		}
		return k.kind == .Record ? as_record(k.info, parts) : {}
	case Into_Expr:
		evaluate(w, v.base)
		return evaluate(w, v.literal)
	case Lambda:
		if w.shallow do w.frame.came[e] = {}
		return {kind = .Function, body = w.g.values[Wait_Site{w.frame.body, e}], frame = w.frame}
	case Binary:
		return combined(w, v)
	case Unary:
		k := evaluate(w, v.value)
		if v.op == .Not && k.kind == .Bool do return known_bool(k.index == 0)
	case Try_Expr:
		k := evaluate(w, v.value)
		if holds(k) == .No {
			give(w.frame, {kind = .Variant, info = k.info, index = k.index})
			w.frame.left = true
		}
		if k.kind == .Variant do return held_by(k)
	case If_Expr:
		return chosen(w, e, v)
	case Match_Expr:
		return matched(w, v)
	case Is_Expr:
		return answered(takes(w, v.pattern, evaluate(w, v.value)))
	case Block_Expr:
		return go_through(w, v.block)
	case Range_Expr:
		evaluate(w, v.from)
		evaluate(w, v.to)
	case Index_Expr:
		evaluate(w, v.base)
		evaluate(w, v.index)
	case Path_Expr:
		for s in v.steps do evaluate(w, s.index)
	}
	return {}
}

// A default that says what it is by itself.
@(private = "file")
written_out :: proc(e: ^Expr) -> Known {
	if e == nil do return {}
	if lit, is_bool := e.v.(Bool_Lit); is_bool do return known_bool(lit.value)
	if unit, is_unit := e.res.(Res_Unit); is_unit do return {kind = .Variant, info = unit.info, index = unit.index}
	return {}
}

@(private = "file")
as_record :: proc(info: ^Named_Info, parts: []Known) -> Known {
	for p in parts do if p.kind != .Nothing do return {kind = .Record, info = info, parts = parts}
	return {}
}

@(private = "file")
named :: proc(w: ^Waits_Walk, e: ^Expr) -> Known {
	#partial switch res in e.res {
	case Res_Local:
		b := res.binding
		if b.is_var || b.assigned do return {}
		for frame := w.frame; frame != nil; frame = frame.outer do if k, ok := frame.values[b]; ok do return k
	case Res_Const:
		return written_out(res.binding.const_value)
	case Res_Unit:
		return {kind = .Variant, info = res.info, index = res.index}
	case Res_Fn:
		if body := w.g.values[Wait_Site{w.frame.body, e}]; body != nil do return {kind = .Function, body = body}
	}
	return {}
}

@(private = "file")
combined :: proc(w: ^Waits_Walk, v: Binary) -> Known {
	left := evaluate(w, v.left)
	#partial switch v.op {
	case .And, .Or:
		done := v.op == .And ? Answer.No : .Yes
		if truth(left) == done do return left
		right := evaluate_maybe(w, v.right, truth(left) != .Maybe)
		return truth(left) == .Maybe ? truth(right) == done ? right : {} : right
	case .Coalesce:
		switch holds(left) {
		case .Yes: return held_by(left)
		case .No: return evaluate(w, v.right)
		case .Maybe: evaluate_maybe(w, v.right, false)
		}
		return {}
	case .Eq, .Ne:
		right := evaluate(w, v.right)
		if left.kind == .Nothing || right.kind == .Nothing || left.kind == .Function || right.kind == .Function do return {}
		// One of them `None`, or a variant with nothing in it: whether the other is that too.
		plain :: proc(k: Known) -> bool {return k.kind == .Bool || k.kind == .Variant && len(k.info.variants[k.index].fields) + len(k.info.variants[k.index].payload) == 0}
		if plain(left) && plain(right) do return known_bool(same(left, right) == (v.op == .Eq))
		if plain(left) != plain(right) && (left.kind == .Variant || right.kind == .Variant) do return known_bool(v.op == .Ne)
		return {}
	}
	evaluate(w, v.right)
	return {}
}

// What may not be come to doesn't leave for certain.
@(private = "file")
evaluate_maybe :: proc(w: ^Waits_Walk, e: ^Expr, certain: bool) -> Known {
	k := evaluate(w, e)
	if !certain do w.frame.left = false
	return k
}

@(private = "file")
chosen :: proc(w: ^Waits_Walk, e: ^Expr, v: If_Expr) -> Known {
	answer := Answer.Yes
	if clauses := if_clauses(v); len(clauses) > 0 {
		for clause in clauses {
			k := evaluate(w, clause.value)
			answer = min(answer, clause.pattern != nil ? takes(w, clause.pattern, k) : truth(k))
			if answer == .No do break
		}
	} else if v.let_name != "" {
		k := evaluate(w, v.cond)
		answer = holds(k)
		name(w, c.bindings[e], held_by(k))
	} else do answer = truth(evaluate(w, v.cond))
	yes, no: Known
	left_yes, left_no := false, false
	before := w.asked
	if answer != .No {
		yes = go_through(w, v.then)
		left_yes, w.frame.left = w.frame.left, false
	}
	if answer != .Yes {
		after := w.asked
		w.asked = before
		no = evaluate(w, v.otherwise)
		w.asked += after
		left_no, w.frame.left = w.frame.left, false
	}
	w.frame.left = answer == .Yes ? left_yes : answer == .No ? left_no : left_yes && left_no
	return answer == .Yes || left_no ? yes : answer == .No || left_yes ? no : joined(yes, no)
}

@(private = "file")
matched :: proc(w: ^Waits_Walk, v: Match_Expr) -> (gives: Known) {
	subject := evaluate(w, v.subject)
	every, any := true, false
	before, after := w.asked, w.asked
	defer w.asked = after
	for arm in v.arms {
		answer := takes(w, arm.pattern, subject)
		if answer == .No do continue
		w.asked = before
		defer after += w.asked
		if arm.guard != nil do answer = min(answer, truth(evaluate(w, arm.guard)))
		if answer == .No do continue
		k := evaluate(w, arm.body)
		if !w.frame.left {
			gives = any ? joined(gives, k) : k
			any = true
		}
		every &&= w.frame.left
		w.frame.left = false
		if answer == .Yes do break
	}
	w.frame.left = every && len(v.arms) > 0
	return
}

// ---- Calls

@(private = "file")
called :: proc(w: ^Waits_Walk, e: ^Expr, v: Call) -> Known {
	#partial switch res in e.res {
	case Res_Call:
		self := evaluate(w, res.receiver)
		args := make([]Known, len(res.slots))
		for slot, i in res.slots {
			if slot != nil do args[i] = evaluate(w, slot)
			else if i < len(res.f.decl.args) do args[i] = left_out(w, e, res.f.decl.args[i].default)
		}
		if w.shallow {
			w.frame.came[e] = {self, args}
			return {}
		}
		return go_to(w, e, res.f, self, args)
	case Res_Value_Call:
		k := evaluate(w, v.callee)
		args := make([]Known, len(res.slots))
		for slot, i in res.slots do args[i] = evaluate(w, slot)
		return invoked(w, e, k, args)
	case Res_Variant_Call:
		parts := make([]Known, len(res.slots))
		for slot, i in res.slots do parts[i] = evaluate(w, slot)
		return {kind = .Variant, info = res.info, index = res.index, parts = parts}
	}
	evaluate(w, v.callee)
	for arg in v.args do evaluate(w, arg.value)
	return {}
}

// What a call leaves out, which is worked out there.
@(private = "file")
left_out :: proc(w: ^Waits_Walk, at, value: ^Expr) -> Known {
	if value == nil do return {}
	if k := written_out(value); k.kind != .Nothing do return k
	to := w.g.goes_to[Wait_Site{w.frame.body, at}]
	if to == nil do return {}
	body := w.g.left_out[Wait_Site{to, value}]
	if body == nil do return {}
	if _, is_closure := value.v.(Lambda); is_closure do return {kind = .Function, body = w.g.values[Wait_Site{body, value}]}
	return {}
}

@(private = "file")
go_to :: proc(w: ^Waits_Walk, e: ^Expr, f: ^Fn_Info, self: Known, args: []Known) -> Known {
	site := Wait_Site{w.frame.body, e}
	to := w.g.goes_to[site]
	if to == nil {
		// Not come to with these types, unless it's one with no body.
		if site not_in w.g.outside do return {}
		if !is_sql_pkg(package_of(w.frame)) do leaf(w, e, f)
		if f.library != "prelude" || f.decl.is_extern do return {}
		which := -1
		switch f.owner != nil ? f.owner.name : "" {
		case "":
			switch f.name {
			case "$holdStill", "catchPanic": which = 0
			case "$cancelRun": which = 1
			case "$parallelFor": which = 2
			case "$parallelStart": if args[0].kind == .Scope do which = 1
			}
		case "List": if f.name == "sortedBy" do which = 0
		case "Scope": if self.kind == .Scope && (f.name == "spawn" || f.name == "onEnd") do which = 0
		}
		if which >= 0 && which < len(args) do invoked(w, e, args[which], nil)
		return {}
	}
	if to.any || to.method != "" {
		methods := w.g.methods[to.method] or_else nil
		several := to.any ? to.one_of[:] : methods[:]
		// A test's stand-in says nothing of the program.
		if n := w.g.of_main[to.method]; n > 0 && !to.any do several = several[:n]
		first: ^Reached
		for one in several do if !in_a_test(one) {
			frame := run(w, one, nil, {}, args)
			if frame.first == nil do return {} // one of them doesn't
			if first == nil do first = frame.first
		}
		if first != nil do note(w, e, f, first)
		return {}
	}
	frame := run(w, to, nil, self, args)
	if frame.first != nil do note(w, e, f, frame.first)
	return frame.gives
}

@(private = "file")
package_of :: proc(frame: ^Frame) -> ^Package {
	return frame.body.f != nil ? frame.body.f.pkg : nil
}

@(private = "file")
invoked :: proc(w: ^Waits_Walk, e: ^Expr, k: Known, args: []Known) -> Known {
	if w.shallow do return {}
	if k.kind != .Function || k.body == nil {
		if k.of != nil do lose(w, k.of)
		return {}
	}
	frame := run(w, k.body, k.frame, {}, args)
	if frame.first != nil do note(w, e, k.body.closure == nil ? k.body.f : nil, frame.first)
	return frame.gives
}
