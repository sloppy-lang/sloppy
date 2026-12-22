package sloppy

import "core:encoding/json"
import "core:fmt"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"

Lab_Module :: struct {
	version: int,
	tasks: bool,
	functions: []Lab_Function,
	data: []Lab_Data,
	direct: ^map[string]Lab_Direct, // what the bodies do themselves rather than call, by the accessor's symbol: filled in before any thread packs
	debug: ^Lab_Debug_Types, // with `-g`, the types of the functions' names
}

// An accessor that a body does itself instead of calling it.
Lab_Direct :: struct {
	kind:   enum u8 {Read, Read_Kept, Exchange, Const, Symbol, Indirect, Renamed},
	width:  u8,
	value:  i64, // an offset, or the constant
	symbol: cstring,
}

// The symbol names a SlString *const in the application. Keep the bytes
// too, so a writer needn't read C or depend on its escaping or numbering.
Lab_Data :: struct {
	symbol: string,
	bytes: []u8,
	// The layout of `Bytes` for what `build.files` took in, which needn't be
	// text: see lab_embed. Empty for a string, whose bytes are UTF-8.
	record: string,
}

Lab_Function :: struct {
	name: string,
	result: Lab_Kind,
	file: string,
	line: int,
	display: string, // what a debugger calls it, as the source does: only a function someone wrote has one, and lines (see lab_display_name)
	frame: string, // what a frame of one without lines is called, a library's function or the entry: see `lab_frame_names`
	names: []Lab_Name, // with a display name and `-g`, its parameters and locals that have names in the source, for a debugger
	params: [dynamic]Lab_Kind,
	takes: [dynamic]bool, // true only for an owned reference
	records: []string,
	fields: [dynamic]Lab_Field,
	calls: [dynamic]Lab_Call,
	code: [dynamic]Lab_Op,
	outside: [dynamic]string, // what it takes other C it calls to be: see lab_outside_settle
	widens: [dynamic]Lab_Widen,
	c_form: bool, // the runtime's C calls it through its address, with C's types: a drop, a share or a trace (lab_mem_function)
	c_addresses: bool, // and each word it takes is an address, as `debug`'s writer's are (lab_con_cut_at): only wasm32's text reads it
	c_gives_address: bool, // and the word it gives is an address, as frames_for_core's is (lab_con_frames): only wasm32's text reads it
}

// What a debugger calls a function someone wrote, as the source does: `total`, or `Order.total`. Nothing for what's generated or in a
// library, which a debugger steps over.
lab_display_name :: proc(f: ^Fn_Info) -> string {
	if f == nil || f.decl == nil || f.decl.body == nil || f.decl.is_generated || f.decl.written_at != nil do return ""
	// `sloppy loops --std` reports the libraries' loops too, which it finds by their lines.
	if !lines_in_libraries && (f.library != "" || f.pkg != nil && f.pkg.lib != nil) do return ""
	return f.owner != nil ? aprintf("%s.%s", f.owner.name, f.name) : f.name
}

// What a frame of a function without lines is called, as lab_display_name would call it: a library's, whose frames a debugger, a sanitizer
// or SLOPPY_BACKTRACE then names. One the compiler wrote has none.
lab_frame_name :: proc(f: ^Fn_Info) -> string {
	if f == nil || f.decl == nil || f.decl.is_generated || f.decl.written_at != nil || f.name == "" do return ""
	return f.owner != nil ? aprintf("%s.%s", f.owner.name, f.name) : f.name
}

// A parameter or local a debugger can show: the op whose value it is, or the slot that holds it, and what to show it as.
Lab_Name :: struct {
	name: string,
	op, line: int,
	shown: Lab_Shown,
	local: bool, // though its words are parameters, as a closure's environment's are
	more: []int, // the ops or slots with the words after its first, for one that's more than a word
	gone: []int, // the calls that move it out, after which a debugger is to find nothing there
	type: ^Type, // what it is in the source, if that's known: see `lab_debug_types`
	debug: int, // 1 + its type in the table `lab_debug_types` makes, or 0
	env: []Lab_Env_Part, // a closure's environment, which is the words of its captures, each in its part
	boxed: bool, // a `var` a closure shares, whose word is the address of its box
}

// One capture in a closure's environment, as a debugger is shown it: a word, an option in two, or the box of a `var` the closure shares.
Lab_Env_Part :: struct {
	name: string,
	type: ^Type,
	how:  enum u8 {Word, Pair, Box},
}
Lab_Shown :: enum u8 {None, Int, Bool, Float, String, Object, Unsigned, Float32}

// What a binding is, in the instance being lowered, with what's still a literal's type settled.
lab_name_type :: proc(l: ^Lab_Lowering, b: ^Binding) -> ^Type {
	t := gf.emitting != nil ? lab_binding_type(l, b) : b.type
	t = prune(t)
	if t != nil && t.kind == .Var && t.literal == .Int do return t_int
	if t != nil && t.kind == .Var && t.literal == .Float do return t_float
	return prune(lab_call_type(t))
}

// What the body's bindings with source names are, in order of where they're made, for a debugger: see `Lab_Name`. Only those whose value
// is an op of the body's own, or a slot, as ordinary locals and parameters are, and an option of a word, which is two. What's boxed and
// what's in a closure's environment is left out.
lab_record_names :: proc(l: ^Lab_Lowering) {
	names: [dynamic]Lab_Name
	add :: proc(l: ^Lab_Lowering, names: ^[dynamic]Lab_Name, b: ^Binding, id: int, more := -1, boxed := false) {
		if b == nil || b.name == "" || b.pos.line == 0 || id < 0 || id >= len(l.fn.code) do return
		c := b.name[0]
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z') do return
		t := lab_name_type(l, b)
		if t == nil do return
		shown := Lab_Shown.Object
		if t.kind == .Var && t.literal == .Int do shown = .Int
		if t.kind == .Var && t.literal == .Float do shown = .Float
		if t.kind == .Prim do switch t.prim {
		case .Int, .I8, .I16, .I32, .I64: shown = .Int
		case .U8, .U16, .U32, .U64: shown = .Unsigned
		case .Float: shown = .Float
		case .F32: shown = .Float32
		case .Bool: shown = .Bool
		case .String: shown = .String
		case .Char, .Decimal:
		}
		#partial switch l.fn.code[id].op {
		case .Arg, .Slot, .Load:
		case:
			if l.fn.code[id].kind == .Void do return
		}
		n := Lab_Name{name = b.name, op = id, line = int(b.pos.line), shown = shown, type = t, boxed = boxed}
		if boxed do n.shown = .Object
		if more >= 0 {
			if more >= len(l.fn.code) do return
			n.more = make([]int, 1)
			n.more[0] = more
		}
		append(names, n)
	}
	for b, id in l.locals do add(l, &names, b, id)
	for b, id in l.numbers do add(l, &names, b, id)
	for b, id in l.floats do add(l, &names, b, id)
	for b, id in l.chars do add(l, &names, b, id)
	for b, opt in l.options do if lab_option_type(lab_name_type(l, b)) do add(l, &names, b, opt.present, opt.value)
	for b, box in l.box_locals do if !slice.contains(l.captures, b) do add(l, &names, b, box.id, boxed = true)
	// A closure's captures are its parameters here: they're shown as that, one local of all their words.
	if len(l.captures) > 0 {
		env: Lab_Name
		parts: [dynamic]Lab_Env_Part
		words: [dynamic]int
		for b in l.captures {
			if b == nil do continue
			t := lab_name_type(l, b)
			part := Lab_Env_Part{name = b.name, type = t}
			if box, ok := l.box_locals[b]; ok {
				part.how = .Box
				append(&words, box.id)
			} else if opt, found := l.options[b]; found {
				part.how = .Pair
				append(&words, opt.present, opt.value)
			} else if id, has := l.locals[b]; has {
				append(&words, id)
			} else if id, has := l.numbers[b]; has {
				append(&words, id)
			} else if id, has := l.floats[b]; has {
				append(&words, id)
			} else if id, has := l.chars[b]; has {
				append(&words, id)
			} else do break
			append(&parts, part)
		}
		for &n in names {
			for w in words do if n.op == w {n.op = -1; break}
		}
		if len(parts) == len(l.captures) && len(words) > 0 {
			line := int(l.captures[0].pos.line)
			append(&names, Lab_Name{name = "env", op = words[0], more = slice.clone(words[1:]), local = true, line = line, shown = .Object, env = parts[:]})
		}
		// Each capture is in the environment's words, and not a parameter of its own.
		kept := 0
		for n in names do if n.op >= 0 {
			names[kept] = n
			kept += 1
		}
		resize(&names, kept)
	}
	// The maps' order is no order: sorted, and of two names for one value the first, so the same source gives the same names.
	slice.sort_by(names[:], proc(a, b: Lab_Name) -> bool {
		if a.op != b.op do return a.op < b.op
		if a.name != b.name do return a.name < b.name
		return a.line < b.line || a.line == b.line && a.shown < b.shown
	})
	kept := 0
	for n in names do if kept == 0 || names[kept - 1].op != n.op {
		names[kept] = n
		kept += 1
	}
	names_now := names[:kept]
	// What moves each out, or lets go of it: a call that takes it as its owner, or a release, unless a retain since gave it a count of its
	// own to give. In the order of the
	// code, which is the order it runs in but for branches, where this can say less than it could.
	gone: map[int][dynamic]int
	counts: map[int]int
	defer {
		for _, list in gone do delete(list)
		delete(gone)
		delete(counts)
	}
	for op, pc in l.fn.code {
		if op.op == .Retain {
			counts[op.a] += 1
			continue
		}
		if op.op == .Release && op.a >= 0 && op.a < len(l.fn.code) {
			if counts[op.a] > 0 do counts[op.a] -= 1
			else {
				list := gone[op.a]
				append(&list, pc)
				gone[op.a] = list
			}
			continue
		}
		if op.op != .Call || op.a < 0 || op.a >= len(l.fn.calls) do continue
		call := &l.fn.calls[op.a]
		for arg, k in call.args {
			if k >= len(call.takes) || !call.takes[k] || arg < 0 || arg >= len(l.fn.code) do continue
			if counts[arg] > 0 {
				counts[arg] -= 1
				continue
			}
			list := gone[arg]
			append(&list, pc)
			gone[arg] = list
		}
	}
	if len(gone) > 0 do for &n in names_now {
		list, ok := gone[n.op]
		if !ok || len(n.more) > 0 || n.boxed do continue
		// A local the body lets go of is also gone after its last use, and is left empty for a debugger to find so: see `lab_last_use`.
		// Not a parameter.
		if last := l.fn.code[n.op].op == .Arg ? -1 : lab_last_use(&l.fn, n.op); last >= 0 && !slice.contains(list[:], last) {
			append(&list, last)
			slice.sort(list[:])
			gone[n.op] = list
		}
		n.gone = slice.clone(list[:])
	}
	l.fn.names = names_now
}

// The last instruction, in the order of the code, that reads `value` other than to count it, or -1 when a loop that starts after the value
// is made can go back from below that to above it, where it's read again each time round, or when nothing reads it. Nothing reads the value
// after it on any path, as only a loop's jump goes back. What it reads is taken widely: a read too many only leaves the value shown longer.
lab_last_use :: proc(f: ^Lab_Function, value: int) -> int {
	reads :: proc(f: ^Lab_Function, op: Lab_Op, value: int) -> bool {
		call := -1
		#partial switch op.op {
		case .Retain, .Release, .Arg, .Const, .Literal, .Loop, .Jump, .Symbol, .Text, .Room, .Unset: return false
		case .Call, .Defer_Call, .Defer_Push: call = op.a
		case .Call_Ptr:
			if op.a == value do return true
			call = op.b
		case: return op.a == value || op.b == value
		}
		if call < 0 || call >= len(f.calls) do return false
		return slice.contains(f.calls[call].args, value)
	}
	last := -1
	for op, pc in f.code[value + 1:] do if reads(f, op, value) do last = value + 1 + pc
	if last < 0 do return -1
	for op in f.code[last + 1:] do if op.target > value && op.target <= last do return -1
	return last
}

// An integer from other C, as wide as its declaration says: which of `outside` it's from, and the op that gives it.
Lab_Widen :: struct {outside, op: int}

Lab_Call :: struct {
	instance: string,
	symbol: string,
	deferred: bool,
	result: Lab_Kind,
	params: []Lab_Kind,
	takes: []bool,
	no_release: bool, // a generated check's C reads its argument without releasing it
	immortal: bool, // its object is immortal: lent, and given away without a count
	lent: bool, // its object is its first argument's, lent for as long as that's held
	records: []string,
	args: []int,
}

Lab_Op :: struct {
	op: Lab_Opcode,
	kind: Lab_Kind,
	a, b, target: int,
	value: i64,
	line: int,
	// The source line it was lowered from, for the writers' line tables, or 0 for wherever the one before was. `line` says more for some
	// operations (where a check fails, which messages name, or a width); this is only ever where a debugger stops.
	at_line: i32,
	_: [20]u8, // as big as Lab_ABI_Inst, so packing can reuse its memory
}

// What an instruction does. `lab_op_names` has the text each is written as in dumps, kept bodies and messages.
Lab_Opcode :: enum u8 {
	Unset, Arg, Const, Literal, Field, Slot, Load, Store, Loop, Jump, Byte_At, Add, Sub, Mul, Div, Rem, Lt, Le, Gt, Ge,
	Eq, Ne, When, Unless, Guard, Defer_Push, Call, Defer_Call, Payload, Panic, Retain, Release, Length, Equal, Contains,
	Starts_With, Ends_With, Return, Some, None, Unwind, Trap, Offset, Read, Write, And, Or, Xor, Shl, Shr, Sar, Wmul, Ult,
	Extend, Float, Convert, Room, Pair, Symbol, Text, Call_Ptr,
}

// What an instruction's value, a parameter or a result is. `lab_kind_names` has the text each is written as, as for `Lab_Opcode`.
// Sret: where a result C writes goes, which on AArch64 is in x8 and not the first argument's register. Only an
// AArch64 target's calls to C and from it have one, and its value is an Obj.
// F64_I64 and F64_F64 are only what a call to C gives: two words as Pair_F64's, the first or both of which are in float registers.
Lab_Kind :: enum u8 {Void, I64, Bool, Str, Obj, Slot, Str_Slot, Obj_Slot, Optional, F64, Stack, Pair_F64, Sret, F64_I64, F64_F64}

@(rodata)
lab_kind_names := [Lab_Kind]string{
	.Void = "",
	.I64 = "i64",
	.Bool = "bool",
	.Str = "str",
	.Obj = "obj",
	.Slot = "slot",
	.Str_Slot = "str_slot",
	.Obj_Slot = "obj_slot",
	.Optional = "optional",
	.F64 = "f64",
	.Stack = "stack",
	.Pair_F64 = "pair_f64",
	.Sret = "sret",
	.F64_I64 = "f64_i64",
	.F64_F64 = "f64_f64",
}

@(rodata)
lab_op_names := [Lab_Opcode]string{
	.Unset = "",
	.Arg = "arg",
	.Const = "const",
	.Literal = "literal",
	.Field = "field",
	.Slot = "slot",
	.Load = "load",
	.Store = "store",
	.Loop = "loop",
	.Jump = "jump",
	.Byte_At = "byteAt",
	.Add = "add",
	.Sub = "sub",
	.Mul = "mul",
	.Div = "div",
	.Rem = "rem",
	.Lt = "lt",
	.Le = "le",
	.Gt = "gt",
	.Ge = "ge",
	.Eq = "eq",
	.Ne = "ne",
	.When = "when",
	.Unless = "unless",
	.Guard = "guard",
	.Defer_Push = "defer_push",
	.Call = "call",
	.Defer_Call = "defer_call",
	.Payload = "payload",
	.Panic = "panic",
	.Retain = "retain",
	.Release = "release",
	.Length = "length",
	.Equal = "equal",
	.Contains = "contains",
	.Starts_With = "startsWith",
	.Ends_With = "endsWith",
	.Return = "return",
	.Some = "some",
	.None = "none",
	.Unwind = "unwind",
	.Trap = "trap",
	.Offset = "offset",
	.Read = "read",
	.Write = "write",
	.And = "and",
	.Or = "or",
	.Xor = "xor",
	.Shl = "shl",
	.Shr = "shr",
	.Sar = "sar",
	.Wmul = "wmul",
	.Ult = "ult",
	.Extend = "extend",
	.Float = "float",
	.Convert = "convert",
	.Room = "room",
	.Pair = "pair",
	.Symbol = "symbol",
	.Text = "text",
	.Call_Ptr = "call_ptr",
}

Lab_Call_Convert :: struct {
	from, to: ^Type,
	expr:     ^Expr,
}

// At the point a check or a call fails, only the values already made
// are live. A return that fails during a defer also owes its result.
Lab_Exit :: struct {
	at: int,
	bounded_step: bool,
	temps, owned, defers: [2]int, // ranges, not pointers into growing exit buffers
	next: int, // another exit at the same Lab_Tail, or -1
	returning: int,
}

// Grow the main body's arrays once across lowering attempts. The batch
// allocator would otherwise retain every abandoned capacity.
// An outlined cleanup has its own lowering and never borrows these buffers.
Lab_Scratch :: struct {
	code: [dynamic]Lab_Op,
	calls: [dynamic]Lab_Call,
	fields: [dynamic]Lab_Field,
	params: [dynamic]Lab_Kind,
	takes: [dynamic]bool,
	work: Lab_Workspace,
}

// Only the current lowering reads these tables. A cleanup gets its own
// workspace; its imports and literals live until the parent commits.
Lab_Workspace :: struct {
	shapes: map[string]Lab_Shape,
	exits: [dynamic]Lab_Exit,
	exit_ids: [dynamic]int,
	exit_defers: [dynamic]Lab_Op,
	tails: [dynamic]Lab_Tail, // cleanup shared by the exits
	locals: map[^Binding]int,
	move_bindings: map[^Binding]bool, // last reads that are moves
	owned, temps: [dynamic]int,
	defers: [dynamic]Lab_Op,
	math: [dynamic]Lab_Math,
	conversions: [dynamic]Lab_Conversion,
	decimals: [dynamic]Lab_Decimal,
	cleanups: [dynamic]^Lab_Lowering,
	literals: [dynamic]string,
	literal_ops: [dynamic]int,
	literal_records: [dynamic]string, // beside literals: a Bytes layout, or empty for a string
	slot_reads: [dynamic]int, // reference reads in instruction order
	loan_ids: [dynamic]int, // target marks, then instruction renumbering
}

lab_borrow :: proc(l: ^Lab_Lowering, s: ^Lab_Scratch) {
	l.fn.code, l.fn.calls = s.code, s.calls
	l.fn.fields = s.fields
	l.fn.params, l.fn.takes = s.params, s.takes
	l.work = s.work
	s^ = {}
}

lab_recycle :: proc(l: ^Lab_Lowering, s: ^Lab_Scratch) {
	if l.logged do return
	s.code, s.calls = l.fn.code, l.fn.calls
	s.fields = l.fn.fields
	s.params, s.takes = l.fn.params, l.fn.takes
	s.work = l.work
	clear(&s.code)
	clear(&s.calls)
	clear(&s.fields)
	clear(&s.params)
	clear(&s.takes)
	w := &s.work
	clear(&w.exits)
	clear(&w.exit_ids)
	clear(&w.exit_defers)
	clear(&w.owned)
	clear(&w.temps)
	clear(&w.defers)
	clear(&w.math)
	clear(&w.conversions)
	clear(&w.decimals)
	clear(&w.cleanups)
	clear(&w.literals)
	clear(&w.literal_ops)
	clear(&w.literal_records)
	clear(&w.slot_reads)
	// Map clearing costs capacity, including after a very large failed body.
	if cap(w.locals) > 128 do w.locals = nil
	else if len(w.locals) != 0 do clear(&w.locals)
	if cap(w.move_bindings) > 128 do w.move_bindings = nil
	else if len(w.move_bindings) != 0 do clear(&w.move_bindings)
	if cap(w.shapes) > 128 do w.shapes = nil
	else if len(w.shapes) != 0 do clear(&w.shapes)
}

// Only the published lengths outlive the attempt. Call payloads are
// independently allocated; keep their slices, not the call array's storage.
lab_freeze :: proc(f: Lab_Function) -> Lab_Function {
	exact :: proc(a: [dynamic]$T) -> [dynamic]T {
		if len(a) == 0 do return nil
		result := make([dynamic]T, len(a))
		copy(result[:], a[:])
		return result
	}
	out := f
	out.code, out.calls = exact(f.code), exact(f.calls)
	out.fields = exact(f.fields)
	out.params, out.takes = exact(f.params), exact(f.takes)
	return out
}

Lab_Lowering :: struct {
	using work: Lab_Workspace,
	gen: ^Gen,
	gap: ^Lab_Gap,
	fn: Lab_Function,
	cover: string, // a lambda's byte, by what `lab_cover_lambda` knows it by
	loop: ^Lab_Loop, // innermost enclosing runtime loop, for break/continue in value arms
	byte_run: [2]^Binding, // the bytes and the counter of a loop that only runs where `bytes.at(i)` is in range: see lab_byte_run
	read_once: [dynamic]Lab_Read_Once, // lists the loops around read the length and items of once: see lab_read_lists_once
	in_range: [dynamic][2]^Binding, // a list and a position the loops around go through: see lab_in_range
	settled: [32]struct{source, result: ^Type}, // only for this body's substitutions
	caller: int, // saved sl_at, valid only when about_caller is set
	// A check in a function that keeps its caller's place says where it fails with `caller`: see
	// lab_checked_sum.
	caller_checks: bool,
	caller_calls: map[string]bool,
	private_owner: ^Type, // private layout for this prelude body
	cancel_out: ^Binding, // the one captured option written by $cancelRun
	any_named: struct {value: ^Expr, name: string}, // the last `let` lowered, whose value, if it's a call of `any`, is said by its name
	call_conversions: map[int]Lab_Call_Convert,
	dispatches: map[string]Lab_Dispatch,
	externs: map[string]Lab_Extern,
	sql_rows: Lab_Sql_Rows,
	sql_run: ^Stmt,
	sql_pkg: ^Package,
	sql_finished: ^Binding,
	sql_flag: int,
	defer_bools: map[^Binding]int,
	defer_refs: map[^Binding]int,
	defer_ints: map[^Binding]int,
	defer_options: map[^Binding]Lab_Defer_Option,
	defer_vars: map[^Binding]bool,
	default_types: map[^Expr]^Type,
	made_bindings: map[^Pattern]^Binding, // of patterns lowering made: see lab_made
	made_for: map[^Expr]^Expr, // what lowering made in an assertion -> what's written, which is what it shows
	sql_watch: ^Binding,
	sql_lends: map[int][]int, // call index -> handle temporaries due immediately after the call
	globals: map[string]string,
	same_panics: map[string]string,
	formats: map[string]^Type,
	assert_formats: map[string]^Type,
	assert_values: ^map[^Expr]Lab_Option, // evaluated pieces; present = -1 for a single value
	assert_still: bool, // working out the condition changed nothing, so a mutable field read for it is still there to show
	lists: map[string]Lab_List,
	unions: map[string]Lab_Union,
	closures: map[string]Lab_Closure,
	box_locals: map[^Binding]Lab_Box_Local,
	results: map[string]Lab_Result,
	list_slots: map[^Binding]Lab_List_Slot,
	decoded: map[^Binding]int, // checked Option<F> boxes, never the unboxed F
	options: map[^Binding]Lab_Option,
	option_abis: map[string]^Instance,
	chars: map[^Binding]int,
	updating: int, // the slot whose owner a call is about to take, plus one
	numbers: map[^Binding]int,
	floats: map[^Binding]int,
	at_line: int, // the line of the statement being lowered: what each op added says it's from
	// What's lent for as long as it's lowered, so that its last use doesn't move it: an argument a callee only reads, or a pattern's subject.
	// It's kept here rather than by clearing `Expr.moves`, as the tree is the checker's, and two instances of one generic function share it.
	// Read through `lab_moves`. One at a time is all there is, as what's lent is a local's name, which lends nothing more while it's lowered.
	lent_now: [4]^Expr,
	lent_count: int,
	onto: ^Expr, // the list literal whose items go at the end of the list that's this body's one parameter: see `lab_list_part`
	onto_list: int, // that list
	captures: []^Binding, // a closure's, which a debugger is shown together as its environment: see `lab_record_names`
	// Lowered, and waiting in the function's log to be published (`lab_ir_lowered`), which gives its storage back then: see `Lab_Fn_Log`.
	logged: bool,
}

// Whether lowering `e` here moves what it names: the checker's last use (`Expr.moves`), unless it's lent for now (`lab_lend`).
lab_moves :: #force_inline proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	if !e.moves do return false
	for lent in l.lent_now[:l.lent_count] do if lent == e do return false
	return true
}

// `e` is lent until `lab_lent_end`: lowering it reads its local and moves nothing.
lab_lend :: proc(l: ^Lab_Lowering, e: ^Expr) {
	assert(l.lent_count < len(l.lent_now))
	l.lent_now[l.lent_count] = e
	l.lent_count += 1
}

lab_lent_end :: proc(l: ^Lab_Lowering, e: ^Expr) {
	assert(l.lent_count > 0 && l.lent_now[l.lent_count - 1] == e)
	l.lent_count -= 1
}

// The module as it's written out, with each instruction and kind as its text. The fields are the same, in the same order.
@(private = "file")
Lab_Op_Text :: struct {
	op, kind: string,
	a, b, target: int,
	value: i64,
	line: int,
}

@(private = "file")
Lab_Field_Text :: struct {
	owner, member: string,
	result, record: string,
	mutable: bool,
}

@(private = "file")
Lab_Call_Text :: struct {
	instance: string,
	symbol: string,
	deferred: bool,
	result: string,
	params: []string,
	takes: []bool,
	no_release: bool,
	immortal: bool,
	lent: bool,
	records: []string,
	args: []int,
}

@(private = "file")
Lab_Function_Text :: struct {
	name, result, file: string,
	line: int,
	params: []string,
	takes: [dynamic]bool,
	records: []string,
	fields: []Lab_Field_Text,
	calls: []Lab_Call_Text,
	code: []Lab_Op_Text,
	outside: [dynamic]string,
	widens: [dynamic]Lab_Widen,
}

// The text of each of the kinds.
lab_kind_texts :: proc(kinds: []Lab_Kind, allocator := context.allocator) -> []string {
	texts := make([]string, len(kinds), allocator)
	for kind, i in kinds do texts[i] = lab_kind_names[kind]
	return texts
}

lab_json :: proc(module: Lab_Module) -> string {
	// What's made to be written goes with the temporary allocator.
	allocator := context.allocator
	context.allocator = context.temp_allocator
	functions := make([]Lab_Function_Text, len(module.functions))
	for f, i in module.functions {
		t := &functions[i]
		t^ = {name = f.name, result = lab_kind_names[f.result], file = f.file, line = f.line, params = lab_kind_texts(f.params[:]),
		      takes = f.takes, records = f.records, outside = f.outside, widens = f.widens}
		t.fields = make([]Lab_Field_Text, len(f.fields))
		for x, at in f.fields do t.fields[at] = {x.owner, x.member, lab_kind_names[x.result], x.record, x.mutable}
		t.calls = make([]Lab_Call_Text, len(f.calls))
		for c, at in f.calls {
			t.calls[at] = {c.instance, c.symbol, c.deferred, lab_kind_names[c.result], lab_kind_texts(c.params), c.takes, c.no_release, c.immortal, c.lent, c.records, c.args}
		}
		t.code = make([]Lab_Op_Text, len(f.code))
		for op, at in f.code do t.code[at] = {lab_op_names[op.op], lab_kind_names[op.kind], op.a, op.b, op.target, op.value, op.line}
	}
	text := struct {version: int, tasks: bool, functions: []Lab_Function_Text, data: []Lab_Data}{module.version, module.tasks, functions, module.data}
	data, err := json.marshal(text, allocator = allocator)
	if err != nil do fmt.panicf("backend lab: %v", err)
	return string(data)
}

lab_intrinsic :: proc(call: ^Lab_Call) -> string {
	if !strings.has_prefix(call.instance, "fn_result_") do return lab_ref_intrinsic(call)
	if !strings.has_prefix(call.symbol, "lab_intrinsic_") || call.symbol[len("lab_intrinsic_"):] != call.instance do return ""
	return lab_result_helper(call)
}

lab_kind :: proc(t: ^Type, private_owner: ^Type = nil) -> Lab_Kind {
	t := prune(t)
	if t == nil do return .Void
	// As in canon_in, an unconstrained integer literal defaults to int.
	if t.kind == .Var && t.literal == .Int do return .I64
	if t.kind == .Prim {
		#partial switch t.prim {
		case .Int: return .I64
		case .Bool: return .Bool
		case .String: return .Str
		}
	}
	if t.kind != .Named {
		if lab_closure_type(t) || lab_enum(t) || lab_union(t) do return .Obj
		return .Void
	}
	// Other options and Results need their own lowering, never a heap union.
	if t.info == option_info do return lab_option_type(t) ? .Optional : .Void
	if t.info == result_info do return .Void
	// Ordinary records don't need the prelude's special representation checks.
	if lab_heap_record(t) do return .Obj
	if lab_string_wrapper(t) do return .Str
	if lab_heap_wrapper(t) do return .Obj
	// A concrete list is a counted holder even when a single element
	// has no IR representation. Check element operations separately.
	if is_list(t.info) && lab_result_closed(t) do return .Obj
	if lab_bytes(t) || lab_mut_bytes(t) || lab_table(t) || lab_weak(t) || lab_wrapped_option(t) != nil do return .Obj
	if lab_channel(t) || lab_atom(t) || lab_counter(t) || t.info == chars_info || t.info == graphemes_info do return .Obj
	if lab_task_handle(t) do return .Obj
	if lab_json_in(t) || lab_json_out(t) || lab_decoding_record(t) do return .Obj
	if lab_db_handle(t) || lab_extern_handle(t) || lab_pool_held(t) || lab_log_held(t) do return .Obj
	// A plain foreign pointer has no ownership wrapper or drop function.
	// Carry its bits as a machine word and cast only at the C boundary.
	if lab_raw_pointer(t) do return .I64
	if private_owner != nil && (lab_erased(t) || lab_atom_cell(t, private_owner) || lab_task_list(t, private_owner)) do return .Obj
	if lab_wrapped_record(t) do return .Obj
	if lab_enum(t) || lab_union(t) do return .Obj
	return .Void
}

lab_snapshot :: proc(buf: ^[dynamic]$T, values: []T) -> [2]int {
	if len(values) == 0 do return {}
	start := len(buf^)
	append(buf, ..values)
	return {start, len(buf^)}
}

lab_add :: proc(l: ^Lab_Lowering, op: Lab_Op, returning := -1, after_defers := false) -> int {
	at := len(l.fn.code)
	if op.op == .Add || op.op == .Sub || op.op == .Mul || op.op == .Guard || op.op == .Byte_At {
		exit := Lab_Exit{at = at, returning = returning}
		exit.temps = lab_snapshot(&l.exit_ids, l.temps[:])
		if len(l.owned) != 0 {
			// Consecutive guards often have the same cleanup tail. Compare
			// it here, before copying it, and share the snapshot as well.
			prev: [2]int
			if len(l.exits) > 0 do prev = l.exits[len(l.exits)-1].owned
			if slice.equal(l.owned[:], l.exit_ids[prev[0]:prev[1]]) do exit.owned = prev
			else do exit.owned = lab_snapshot(&l.exit_ids, l.owned[:])
		}
		if !after_defers do exit.defers = lab_snapshot(&l.exit_defers, l.defers[:])
		append(&l.exits, exit)
	}
	append(&l.fn.code, op)
	// A byte read's check can be made ahead of the read, at the top of a loop that only reads in range (lab_byte_run). A debugger says it's
	// at the read, as its message does. Set in place, as a copy of the op to change first costs every op it adds.
	if op.at_line == 0 do #no_bounds_check l.fn.code[at].at_line = i32(op.op == .Byte_At && op.line != 0 ? op.line : l.at_line)
	return at
}

// Intern in first-use order for replay. Linkage depends only on the
// contents, so adding a literal elsewhere doesn't rename this one.
lab_data_id :: proc(g: ^Gen, text: string, record := "") -> int {
	if record != "" {
		// Bytes, only in a build, named apart from a string with the same bytes.
		symbol := aprintf("lab_bytes_%s", sha256_hex(transmute([]u8)text))
		for d, i in g.lab_data do if d.symbol == symbol do return i
		if !lab_ir_may_write() do return 0
		if lab_logging() != nil {
			lab_log_taint(.Data)
			for d, i in g.lab_data do if d.symbol == symbol do return i
		}
		append(&g.lab_data, Lab_Data{symbol = symbol, bytes = transmute([]u8)text, record = record})
		return len(g.lab_data) - 1
	}
	if id, ok := g.lab_ids[text]; ok do return id
	// A helper built off the main thread is built again if it adds a literal, as their order is the program's: see lab_ir_helpers.
	// Until then it has the first.
	if !lab_ir_may_write() do return 0
	// A literal is numbered in the order bodies are published, and one a function's lowering asks for by its number, rather than by its
	// name (`lab_data_symbol`), takes a number the function couldn't know: see `Lab_Taint`. Publishing the log so far can add this one.
	if lab_logging() != nil {
		lab_log_taint(.Data)
		if id, ok := g.lab_ids[text]; ok do return id
	}
	// Interpolation segments aren't standalone literals in the ordinary C.
	id := len(g.lab_data)
	// Kept as it is now: a literal's text can be a slice of storage that's used again once the body it's in is published, which a log
	// publishes later than it's lowered.
	text := strings.clone(text)
	bytes := transmute([]u8)text
	symbol := aprintf("lab_str_%s", sha256_hex(bytes))
	append(&g.lab_data, Lab_Data{symbol = symbol, bytes = bytes})
	g.lab_ids[text] = id
	return id
}

// A literal's symbol, which is named by what it holds. While a function's lowering is logged, it's added to the program's literals, and
// numbered, as the log is published, in order with the literals of the bodies before it: see `Lab_Fn_Log`.
lab_data_symbol :: proc(g: ^Gen, text: string) -> string {
	if log := lab_logging(); log != nil {
		if id, ok := g.lab_ids[text]; ok do return g.lab_data[id].symbol
		append(&log.published, Lab_Logged_Publish{text = strings.clone(text)})
		return aprintf("lab_str_%s", sha256_hex(transmute([]u8)text))
	}
	id := lab_data_id(g, text)
	return g.lab_data[id].symbol
}

lab_literal :: proc(l: ^Lab_Lowering, text: string) -> int {
	append(&l.literals, text)
	append(&l.literal_ops, len(l.fn.code))
	append(&l.literal_records, "")
	return lab_add(l, {op = .Literal, kind = .Str, a = len(l.literals) - 1})
}

lab_release_except :: proc(l: ^Lab_Lowering, values: []int, skip := -1) {
	for i := len(values) - 1; i >= 0; i -= 1 {
		id := values[i]
		if id < 0 || id == skip do continue
		if l.fn.code[id].op == .Slot {
			kind := l.fn.code[id].kind == .Str_Slot ? Lab_Kind.Str : Lab_Kind.Obj
			id = lab_add(l, {op = .Load, kind = kind, a = id})
		}
		lab_add(l, {op = .Release, a = id})
	}
}

lab_release :: proc(l: ^Lab_Lowering, values: []int) {
	lab_release_except(l, values)
}

lab_end_expr :: proc(l: ^Lab_Lowering) {
	lab_release(l, l.temps[:])
	clear(&l.temps)
}

// Whether the value is an immortal object: a literal, or an enum's or a
// union's unit, which the data object supplies with SL_IMMORTAL.
// Changing its count does nothing, so it
// is neither retained nor released,
// and the verifier lets it be given away without one.
lab_immortal :: proc(l: ^Lab_Lowering, id: int) -> bool {
	op := l.fn.code[id]
	return op.op == .Literal || op.op == .Call && l.fn.calls[op.a].immortal
}

// A lent argument lives through every exit, as does its immutable field.
// Stop at one field: retracing every prefix of a chain of aliases is quadratic.
lab_hold_local :: proc(l: ^Lab_Lowering, id: int) {
	op := l.fn.code[id]
	if op.op == .Field && !l.fn.fields[op.b].mutable do op = l.fn.code[op.a]
	if op.op == .Literal || op.op == .Arg && !l.fn.takes[op.a] || lab_immortal(l, id) do return
	lab_take(l, id)
	append(&l.owned, id)
}

// A temporary has a single consumer until a let binds it. Transfer that
// reference directly. A binding, in contrast, may still be read by a defer.
lab_take :: proc(l: ^Lab_Lowering, id: int) {
	for v, i in l.temps {
		if v == id {
			ordered_remove(&l.temps, i)
			return
		}
	}
	if lab_immortal(l, id) do return
	lab_add(l, {op = .Retain, a = id})
}

// Text built of strings, numbers, bools and chars, and nothing made for an empty slot: these only call the runtime's builder, which
// can't start an unwinding panic, as a part that isn't a primitive can, whose `toString` may
// run Sloppy. So these need no guard after them. Nor do the list reads and writes that check nothing, a
// list's length and items and `+%`, `-%` and `*%`: a guard after a write to a list's items is a read of
// the task's flag that LLVM can't move out of the loop, as the write might be to it, so a loop that writes a list in a program with tasks
// was never vectorized. Nor does arithmetic on floats, which has no checks.
// Nor does putting a list literal's items in it, all worked out by then: a guard after each few would have an exit that lets go of all the rest,
// and none of those exits share any of it.
lab_cannot_unwind :: proc(instance: string) -> bool {
	// Every call a program with tasks lowers asks, and its verifier asks again: most names are told apart by their fourth byte.
	if len(instance) < len("fn_f64_eq") do return false
	switch instance[3] {
	case 'l':
		if !strings.has_prefix(instance, "fn_list_") do return false
		rest := instance[len("fn_list_"):]
		for unchecked in ([]string{"at_known_", "put_known_", "items_", "length_", "item_", "lend_", "reserve_", "append_"}) do if strings.has_prefix(rest, unchecked) {
			return !strings.has_prefix(rest, "lend_index_")
		}
		return false
	case 'w': return strings.has_prefix(instance, "fn_wrap_")
	case 'b': return strings.has_prefix(instance, "fn_bytes_byte") // a byte read where it's known to be one
	case 'f': return strings.has_prefix(instance, "fn_f64_") || strings.has_prefix(instance, "fn_f32_") // a float written out, `+` and the like, and `==` and the like
	case 't', 's':
	case: return false
	}
	if !strings.has_prefix(instance, "fn_text_") do return instance == "fn_str_none"
	switch instance[len("fn_text_"):] {
	case "char", "uint", "float", "f32": return true
	}
	return strings.has_prefix(instance[len("fn_text_"):], "format_")
}

lab_invoke :: proc(l: ^Lab_Lowering, op: Lab_Op) -> int {
	call := l.fn.calls[op.a]
	// Transfer after all operands succeed, so a later argument panicking
	// never leaves a transfer to a callee that wasn't actually called.
	for id, i in call.args do if call.takes[i] do lab_take(l, id)
	id := lab_add(l, op)
	// Capture the second result before a guard can clobber return registers.
	if call.result == .Optional do lab_add(l, {op = .Payload, kind = .I64, a = id})
	if lab_reference(op.kind) && !lab_immortal(l, id) && !call.lent do append(&l.temps, id)
	if l.gen.tasks && op.op == .Call && !lab_cannot_unwind(call.instance) do lab_add(l, {op = .Guard})
	// The guard's cold edge already owes these temporaries. On success
	// release them before evaluating even the next operand of this expression.
	for db in l.sql_lends[op.a] {
		lab_take(l, db)
		lab_add(l, {op = .Release, a = db})
	}
	if op.op == .Call {
		if conv, ok := l.call_conversions[op.a]; ok {
			// A callee's concrete method can give a narrower function type or
			// a member where a union or signature is expected here. Adapt it
			// once, after the call and its guard.
			if lab_closure_type(conv.from) && lab_closure_type(conv.to) {
				key := lab_record_key(conv.to)
				cop := Lab_Call{instance = aprintf("fn_closure_conv_%s_%d", gf.fc.name, len(l.fn.calls)),
				                result = .Obj, params = slice.clone([]Lab_Kind{.Obj}), takes = slice.clone([]bool{true}),
				                records = slice.clone([]string{key, lab_record_key(conv.from)}), args = slice.clone([]int{id})}
				id = lab_shape_call(l, {.ClosureConvert, conv.to, 0, 0, "", conv.from}, cop, op.line)
			} else if lab_reply_set(conv.to) {
				converted, converted_ok := lab_box_conversion(l, conv.expr, id, conv.to, lab_set_conversion(conv.from, conv.to), conv.from)
				if converted_ok do id = converted
			}
			delete_key(&l.call_conversions, op.a)
		}
	}
	// A borrowed temporary argument is released straight after a call that
	// reads a shared field or a weak reference. Others' can be read again.
	if op.op == .Call && !call.no_release && l.assert_values == nil && (strings.has_prefix(call.instance, "fn_weak_") ||
	   strings.has_prefix(call.instance, "fn_union_field_") || strings.has_prefix(call.instance, "fn_set_field_")) {
		for arg, i in call.args {
			if call.takes[i] || !lab_reference(call.params[i]) do continue
			for v, ti in l.temps {
				if v == arg {
					ordered_remove(&l.temps, ti)
					lab_add(l, {op = .Release, a = arg})
					break
				}
			}
		}
	}
	return id
}

lab_deferred :: proc(l: ^Lab_Lowering, pending: []Lab_Op) {
	for i := len(pending) - 1; i >= 0; i -= 1 do lab_invoke(l, pending[i])
}

lab_finish :: proc(l: ^Lab_Lowering, returning := -1) {
	// Transfer the first owner due for release directly to the caller.
	// Other branches still see the original stack, including aliases.
	if n := len(l.owned); returning >= 0 && n > 0 && l.owned[n-1] == returning &&
	   len(l.temps) == 0 && len(l.defers) == 0 && l.sql_rows.id == 0 {
		lab_release(l, l.owned[:n-1])
		return
	}
	if returning >= 0 do lab_take(l, returning)
	lab_end_expr(l)
	// The query's `defer clear(rows)` was registered after any earlier
	// cleanup (batch rows_done, OTEL span end), so release its owner before
	// those deferred calls run.
	rows := l.sql_rows.id
	skip := -1
	if rows != 0 {
		if _, found := slice.linear_search(l.owned[:], rows); found {
			skip = rows
			lab_add(l, {op = .Release, a = rows})
		}
	}
	lab_deferred(l, l.defers[:])
	if l.gen.tasks && len(l.defers) > 0 {
		if skip >= 0 {
			// The row owner was released before the defers; a guard from a
			// failing defer must not release it a second time.
			saved := l.owned
			filtered := make([dynamic]int, 0, len(saved))
			for id in saved do if id >= 0 && id != skip do append(&filtered, id)
			l.owned = filtered
			lab_add(l, {op = .Guard}, returning, after_defers = true)
			l.owned = saved
		} else do lab_add(l, {op = .Guard}, returning, after_defers = true)
	}
	lab_release_except(l, l.owned[:], skip)
}

// A call of a function or a method, by the instance it's of.
lab_call :: proc(l: ^Lab_Lowering, e: ^Expr, deferred: bool, moving_self := false, lifted_self := -1, tag_box := false) -> (result: Lab_Op, success: bool) {
	res, ok := e.res.(Res_Call)
	if !ok do return {}, false
	// What `any` makes is said, when a test fails, by the name it's bound to, or as the call is written: see sl_any_label.
	if res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "any" do lab_any_label(l, e)
	bound := res.f.owner != nil && res.f.owner.kind == .Interface
	if deferred && res.f.decl != nil && res.f.decl.is_extern do return lab_defer_extern(l, e, res)
	inst: ^Instance
	ret: ^Type
	params: []^Type
	plain: [LAB_MAX_PARAMS]^Type
	// Updates and lifted calls can enter directly, without lab_expr
	// first visiting the call node.
	if e not_in gf.fc.lab_calls do lab_ir_callee(l, e, res)
	inst = gf.fc.lab_calls[e]
	if inst == nil || len(inst.params) > LAB_MAX_PARAMS do return {}, false
	// A generic codec can take an owner while the selected concrete
	// writer only borrows it. Lower the call with the writer's contract.
	if target := l.gen.ir_only.codecs[inst]; target != nil {
		res = res_call_clone(res)
		inst, res.f = target, target.f
		if target.f.has_self {
			if len(res.slots) == 0 do return {}, false
			res.receiver, res.slots = res.slots[0], res.slots[1:]
		}
	}
	if spec := inst.f.specialization; spec != nil && spec.template == res.f {
		// The normal walk has already checked and unrolled this copy.
		res = res_call_clone(res)
		res.f = inst.f
	} else if res.f.taken == inst.f {
		res = res_call_clone(res)
		res.f = inst.f
	} else if inst.f != res.f {
		// The concrete method (possibly a default).
		// Its own slots and borrowing convention govern this instance.
		kept, ok := gf.fc.lab_kept[e]
		if !ok || !bound do return {}, false
		res = res_call_clone(res)
		res.f, res.slots = inst.f, kept
	}
	ret, params = inst.ret, inst.params
	kind := lab_kind(ret, l.private_owner)
	convert_from, convert_to: ^Type
	change_field := lab_change_body(gf.emitting.f) && lab_change_field(inst)
	ref_result := lab_ref_option(ret)
	interface_option_result := lab_interface_option(ret)
	interface_result := lab_interface(ret)
	boxed_result := tag_box || lab_field_box(ret) && lab_field_callee(inst)
	if lifted_self >= 0 {
		// The chain wraps a plain result only after the call succeeds.
		// An already optional result keeps its normal adapter.
		if ref_result || interface_option_result || lab_result_inner(ret) do kind = .Obj
		if lab_char_type(ret) || lab_float_word(ret) || lab_number_type(ret) || ret.kind == .Void do kind = .I64
		if kind == .Void do return {}, false
	} else if deferred {
		if ret.kind != .Void do return {}, false
	} else if change_field {
		if !types_equal(ret, lab_body_type(l, e)) do return {}, false
		kind = lab_float_type(ret) ? .I64 : .Obj
	} else if ref_result || interface_option_result || boxed_result || interface_result || (lab_reply_set(ret) || lab_boxed_number(ret) || lab_held_wrapper(ret)) {
		actual := lab_body_type(l, e)
		same := types_equal(ret, actual) ||
		        (ref_result || interface_option_result) && lab_nullable(actual) && lab_record_key(ret) == lab_record_key(actual)
		if !same && !(lab_float_option(ret) && lab_float_option(actual)) do return {}, false
		kind = .Obj
	} else if lab_result_abi(ret) {
		if !lab_same_result(ret, lab_body_type(l, e)) do return {}, false
		kind = .Obj
	} else if lab_float_word(ret) {
		if !types_equal(ret, lab_call_type(lab_body_type(l, e))) do return {}, false
		kind = .I64
	} else if lab_number_type(ret) || lab_char_type(ret) {
		actual := lab_body_type(l, e)
		if !lab_same_literal_layout(ret, actual) do return {}, false
		kind = .I64
	} else if (ret.kind == .Void && (lab_body_type(l, e).kind == .Void || lab_unit_param(lab_body_type(l, e))) ||
	          ret.kind == .Never && (lab_task_entry(inst) || lab_body_type(l, e).kind == .Void)) {
		// And one that never returns where the caller's types say it gives nothing, as `sentOf<R, Sent>` made for `never` is where Sent is
		// `void`: they have one key, and one made for its types, so one specialization, whichever was asked for first.
		// SlUnit has one value. Widen zero to a machine word, as for
		// other narrow scalars at the C boundary.
		kind = .I64
	} else if res.f.library == "prelude" && res.f.name == "$parallelStart" &&
	          lab_erased(ret) && types_equal(ret, lab_body_type(l, e)) {
		// A server can discard the running handle and join via its scope.
		kind = .Obj
	} else {
		actual := lab_call_type(lab_body_type(l, e))
		if lab_closure_type(ret) && lab_closure_type(actual) && !types_equal(ret, actual) {
			kind = .Obj
			convert_from, convert_to = ret, actual
		} else if lab_reply_set(actual) && !types_equal(ret, actual) && lab_result_member(actual, ret) >= 0 {
			convert_from, convert_to = ret, actual
		} else if kind == .Void || kind != lab_kind(actual, l.private_owner) ||
		          kind == .Obj && !lab_same_object(ret, actual) && !lab_schema_handle(ret, actual) && !(bound && lab_bound_result(ret, actual)) {
			return {}, false
		}
	}
	n := lab_arity(params)
	if n > LAB_MAX_PARAMS do return {}, false
	info := Lab_Call{deferred = deferred, result = kind}
	info.args, info.params, info.takes = make([]int, n), make([]Lab_Kind, n), make([]bool, n)
	offset := res.f.has_self ? 1 : 0
	if len(params) != len(res.slots) + offset do return {}, false
	if res.f.has_self && res.receiver == nil do return {}, false
	index := 0
	db_lends: [dynamic]Lab_Db_Lend
	option_adapter := kind == .Optional || ref_result || interface_option_result || interface_result || n != len(params) || lab_float_word(ret) || lab_f32_type(ret)
	debug_value := !deferred && res.f.library == "prelude" && res.f.owner == nil && res.f.name == "debug"
	expect := lab_expect(res.f)
	if expect {
		if deferred || len(params) != 2 || param_borrowed(res.f, 0) || param_borrowed(res.f, 1) || !types_equal(params[1], t_string) do return {}, false
		if ret.kind != .Void && !lab_instance_type(ret) && lab_kind(ret, l.private_owner) != .Obj && !lab_char_type(ret) && !lab_boxed_number(ret) && !lab_number_type(ret) && !lab_float_type(ret) && !lab_float_word(ret) && !lab_held_wrapper(ret) &&
		   !((res.f.owner == result_info || res.f.owner == option_info) && (lab_option_type(ret) || ref_result || interface_option_result || lab_held_option(ret) || lab_reply_set(ret))) &&
		   !(lab_result_abi(params[0]) && lab_result_type(ret)) &&
		   !(lab_interface_option(params[0]) && interface_result) {
			return {}, false
		}
	}
	// The ordinary walk evaluates non-lent operands first, then lent
	// arguments in order, and a lent receiver last. Mirror that order so
	// a last use moved out of its local happens when the walk moves it.
	bases: [LAB_MAX_PARAMS]int
	order: [LAB_MAX_PARAMS]int
	wire := 0
	for t, i in params {
		bases[i] = wire
		wire += lab_option_type(t) ? 2 : 1
	}
	for i in 0 ..< len(params) do order[i] = i
	if !deferred && lifted_self < 0 && !moving_self && len(params) <= LAB_MAX_PARAMS {
		count := 0
		if offset == 1 && res.receiver != nil && res.receiver not_in gf.fc.lab_lent {
			order[count], count = 0, count + 1
		}
		for j in 0 ..< len(res.slots) {
			arg := res.slots[j]
			if arg == nil || arg not_in gf.fc.lab_lent {
				order[count], count = j + offset, count + 1
			}
		}
		for j in 0 ..< len(res.slots) {
			arg := res.slots[j]
			if arg != nil && arg in gf.fc.lab_lent {
				order[count], count = j + offset, count + 1
			}
		}
		if offset == 1 && res.receiver != nil && res.receiver in gf.fc.lab_lent {
			order[count], count = 0, count + 1
		}
		if count != len(params) {
			for i in 0 ..< len(params) do order[i] = i
		}
	}
	reading: ^Expr
	reading_type: ^Type
	defer if !success && reading_type != nil && l.gap != nil && l.gap.reason == "" {
		l.gap.pos = e.pos
		l.gap.reason = "argument"
		l.gap.detail = aprintf("%s(%s) from %v %v: %s", res.f.name, type_name(reading_type),
			reading == nil ? nil : reflect.union_variant_typeid(reading.v), reading == nil ? nil : reflect.union_variant_typeid(reading.res), reading == nil || reading.type == nil ? "?" : type_name(reading.type))
	}
	for pos in 0 ..< len(params) {
		i := order[pos]
		t := params[i]
		index := bases[i]
		arg := i < offset ? res.receiver : res.slots[i - offset]
		if lifted_self >= 0 && i == 0 {
			k := l.fn.code[lifted_self].kind
			if lab_float_type(t) || lab_aggregate_arg(t) do option_adapter = true
			info.params[0], info.args[0] = k, lifted_self
			// As with a written argument, a box is lent and its payload copied.
			info.takes[0] = lab_reference(k) && !param_borrowed(res.f, 0) && !lab_aggregate_arg(t)
			index += 1
			continue
		}
		if moving_self && i == 0 {
			if offset != 1 || lab_kind(t) != .Obj || !types_equal(t, ret) || param_borrowed(res.f, i) do return {}, false
			info.params[0], info.takes[0] = .Obj, true
			index += 1
			continue
		}
		reading, reading_type = arg, t
		none: Expr
		if arg == nil {
			arg = lab_literal_default(l, inst, i)
			if arg == nil do return {}, false
			if _, unit := arg.res.(Res_Unit); unit && !lab_reply_set(t) {
				// A retained default unit was checked in the callee's
				// scope. Use its concrete parameter, not our substitutions.
				none = arg^
				none.type = t
				arg = &none
			}
			if types_equal(subst(arg.type, inst.from, inst.to), t) do l.default_types[arg] = t
		}
		// A defer evaluates its arguments on the way out. Immutable
		// bindings and literals have the same value at registration.
		if deferred && !lab_defer_ready(arg) do return {}, false
		if lab_keeper_scope(inst, i) {
			local, ok := arg.res.(Res_Local)
			if !ok || !types_equal(t, lab_body_type(l, arg)) || local.binding not_in l.locals do return {}, false
			info.params[index], info.args[index], info.takes[index] = .Obj, l.locals[local.binding], !param_borrowed(res.f, i)
			index += 1
			continue
		}
		if change_field && i == 1 {
			if !types_equal(t, lab_body_type(l, arg)) do return {}, false
			info.args[index] = lab_derived_projection(l, arg, kind) or_return
			info.params[index], info.takes[index] = kind, kind == .Obj && !param_borrowed(res.f, i)
			index += 1
			continue
		}
		if res.f.pkg == c.prelude && res.f.name == "$wireOf" && lab_wrapped_record(t) {
			// A distinct record keeps its checked type, even when the
			// underlying record is Redacted. Never read its contents here.
			local, bound := arg.res.(Res_Local)
			if !bound || !types_equal(lab_binding_type(l, local.binding), t) do return {}, false
			id, found := l.locals[local.binding]
			if !found || l.fn.code[id].kind != .Obj do return {}, false
			info.params[index], info.args[index], info.takes[index] = .Obj, id, !param_borrowed(res.f, i)
			index += 1
			continue
		}
		json := !deferred && lab_json_param(inst, i)
		if json && types_equal(t, lab_body_type(l, arg)) {
			id := lab_json_value(l, arg, t) or_return
			if id >= 0 {
				if lab_option_type(t) {
					opt := lab_option_pair(l, id)
					info.params[index], info.args[index] = .Bool, opt.present
					index += 1
					id = opt.value
				}
				k := l.fn.code[id].kind
				info.params[index], info.args[index] = k, id
				info.takes[index] = lab_reference(k) && !lab_box_param(inst, i) && !param_borrowed(res.f, i)
				option_adapter = true
				index += 1
				continue
			}
		}
		if !deferred && lab_char_type(t) {
			id := lab_char_value(l, arg) or_return
			info.params[index], info.args[index] = .I64, id
			index += 1
			continue
		}
		// A number that can't change by the time a defer runs is the same one then.
		if lab_number_type(t) && (!deferred || !lab_f32_type(t) && types_equal(t, lab_body_type(l, arg))) {
			id := lab_number_value(l, arg, t) or_return
			if lab_f32_type(t) do option_adapter = true
			info.params[index], info.args[index] = .I64, id
			index += 1
			continue
		}
		if !deferred && lab_float_word(t) {
			if tag_box do return {}, false
			id := lab_float_value(l, arg) or_return
			info.params[index], info.args[index] = .I64, id
			index += 1
			option_adapter = true
			continue
		}
		if !deferred && lab_aggregate_arg(t) &&
		   (lab_boxed_number(t) || lab_reply_set(t) || lab_held_wrapper(t) ||
		    i == 0 && (expect || debug_value || lab_result_receiver(inst) || offset == 1 && lab_option_held_self(inst)) ||
		    i >= offset && (res.f.decl.body != nil || lab_interface(t) || i == 1 && lab_channel(params[0]) && lab_builtin_call(res.f) ||
		                    lab_keeping_builtin(res.f))) {
			actual := lab_body_type(l, arg)
			id: int
			if lab_reply_set(t) {
				id = lab_set_expr(l, arg, t) or_return
			} else {
				// Some(1.0) can still contain a literal variable after the
				// callee has defaulted it to float. Both use the same box.
				if lab_boxed_number(t) && !types_equal(t, actual) && !(lab_float_option(t) && lab_float_option(actual)) do return {}, false
				widen := lab_result_abi(t) && !lab_same_result(t, actual)
				id = lab_maybe_interface(l, arg, t) or_return
				if widen do id = lab_result_coerce(l, arg, id, t) or_return
			}
			// IR borrows the box. An owning C parameter gets a payload copy.
			info.params[index], info.args[index] = .Obj, id
			option_adapter = true
			index += 1
			continue
		}
		if lab_ref_option(t) || lab_interface_param(inst, i) ||
		   expect && i == 0 && lab_interface_option(t) {
			if !lab_interface(t) && !types_equal(t, lab_body_type(l, arg)) && !types_equal(t, lab_call_type(lab_body_type(l, arg))) do return {}, false
			if deferred {
				// A nullable local stays live through every exit. Reassemble
				// its C option only when running the deferred call.
				local, bound := arg.res.(Res_Local)
				if !lab_ref_option(t) || !bound || local.binding.boxed || local.binding not_in l.locals {
					return {}, false
				}
			}
			option_adapter = true
			_, bound := arg.res.(Res_Local)
			lent := bound && lab_moves(l, arg) && param_borrowed(res.f, i)
			if lent do lab_lend(l, arg)
			id, ok := lab_expr(l, arg)
			if lent do lab_lent_end(l, arg)
			if !ok do return {}, false
			info.params[index], info.args[index], info.takes[index] = .Obj, id, !param_borrowed(res.f, i)
			index += 1
			continue
		}
		if !deferred && lab_closure_type(t) {
			// A default callback can mention the callee's type parameters
			// even when none appear in its own signature.
			fc := gf.fc
			from, to, file := fc.from, fc.to, gf.file
			if reading == nil {
				fc.from, fc.to, gf.file = inst.from, inst.to, inst.f.pkg.file
			}
			defer fc.from, fc.to, gf.file = from, to, file
			at := lab_body_type(l, arg)
			if !lab_closure_type(at) do return {}, false
			id := lab_expr(l, arg) or_return
			if !types_equal(t, at) do id = lab_closure_convert(l, arg, id, at, t) or_return
			info.params[index], info.args[index] = .Obj, id
			info.takes[index] = !param_borrowed(res.f, i)
			index += 1
			continue
		}
		k := lab_kind(t, l.private_owner)
		body_type := lab_body_type(l, arg)
		actual := lab_call_type(body_type)
		// An uninhabited error binding can be canonicalized to SlUnit
		// in the selected callee while the caller still sees never.
		if lab_unit_param(t) && lab_unit_param(actual) {
			info.params[index] = .I64
			info.args[index] = lab_expr(l, arg) or_return
			index += 1
			continue
		}
		// A supplied debug limit can be a plain int. Keep zero and
		// negative limits distinct from an omitted (None) argument.
		if debug_value && i > 0 && k == .Optional && lab_kind(actual) == .I64 && types_equal(t.args[0], t_int) {
			info.params[index], info.args[index] = .Bool, lab_add(l, {op = .Const, kind = .Bool, value = 1})
			info.params[index+1] = .I64
			info.args[index+1] = lab_expr(l, arg) or_return
			index += 2
			continue
		}
		if k == .Void || k != lab_kind(actual, l.private_owner) do return {}, false
		if k == .Optional {
			if deferred do return {}, false
			opt, ok := lab_option(l, arg)
			if !ok do opt, ok = lab_auto_option(l, arg, t)
			if !ok do return {}, false
			info.params[index], info.args[index] = .Bool, opt.present
			info.params[index+1], info.args[index+1] = .I64, opt.value
			index += 2
			continue
		}
		if k == .Obj && !lab_same_object(t, actual) &&
		   !(lab_heap_wrapper(actual) && lab_same_object(lab_wrapper_base(actual), t)) &&
		   !(bound && i < offset && lab_bound_receiver(t, actual)) {
			return {}, false
		}
		// Scope.parallel freezes the fresh slot inside $as. Hand over its
		// last owner so the worker gets that allocation, not a copy.
		if i == 0 && res.f.name == "freeze" && lab_task_list(t, l.private_owner) && lab_moves(l, arg) {
			lab_move_local(l, arg)
		}
		if !deferred && lab_movable_owner(t) && param_borrowed(res.f, i) && lab_db_local(l, arg) {
			// Optional calls evaluate a conditional copy in argument
			// order. Only delay a place that's lent.
			if !gf.fc.lab_db_lent[arg] do return {}, false
			info.params[index] = k
			append(&db_lends, Lab_Db_Lend{index, arg})
			index += 1
			continue
		}
		borrowed := param_borrowed(res.f, i)
		bound_local, bound := arg.res.(Res_Local)
		lent := false
		if bound && lab_moves(l, arg) {
			if borrowed {
				lent = true
			} else if bound_local.binding != nil && lab_handle_owner(body_type) && slice.contains(l.owned[:], l.locals[bound_local.binding]) {
				lab_move_local(l, arg)
				lent = true // moved already
			}
		}
		if !lent && borrowed && k == .Obj && arg in gf.fc.lab_lent {
			if v, is_index := arg.v.(Index_Expr); is_index {
				if id, read := lab_list_lend_read(l, arg, v); read {
					info.params[index], info.args[index] = k, id
					index += 1
					continue
				}
			}
		}
		if lent do lab_lend(l, arg)
		id, arg_ok := lab_expr(l, arg)
		if lent do lab_lent_end(l, arg)
		if !arg_ok do return {}, false
		info.params[index], info.args[index] = k, id
		info.takes[index] = lab_reference(k) && !borrowed
		index += 1
	}
	// Set the caller's location after the operands, even on a direct
	// IR call. The offset, radix or duration check reads it.
	if (lab_scope_checked(res.f) || lab_channel_send(inst) || lab_atom_write(inst) || lab_shared_checked(res.f) ||
	   res.f.pkg == c.prelude && res.f.owner != nil && res.f.owner.name == "string" && res.f.name == "chars") {
		if deferred do return {}, false
		lab_option_call(l, e, aprintf("fn_caller_site_%s_%d", gf.fc.name, len(l.fn.calls)), nil)
	} else if lab_callers_place(res.f) {
		// Of these, a prelude function written in Sloppy, as `List.$item` that an index in an optional chain calls, names this line too.
		if deferred do return {}, false
		if lab_callers_place(gf.emitting.f) {
			lab_option_call(l, e, "fn_caller_restore", {l.caller})
		} else {
			name := aprintf("fn_caller_site_%s_%d", gf.fc.name, len(l.fn.calls))
			lab_option_call(l, e, name, nil)
		}
	} else if lab_text_location(res.f) || lab_duration_location(res.f) {
		if deferred || n != (res.f.has_self ? 2 : 1) || info.params[n-1] != .I64 do return {}, false
		name := aprintf("fn_text_location_%s_%d", gf.fc.name, len(l.fn.calls))
		info.args[n-1] = lab_option_call(l, e, name, {info.args[n-1]})
	}
	info.instance = inst.name
	info.symbol = inst.lent_name != "" ? inst.lent_name : inst.name
	info.records = lab_records(inst, info.params, kind)
	if expect {
		name := aprintf("fn_expect_%s_%d", gf.fc.name, len(l.fn.calls))
		info.instance, info.symbol = name, name
		option_adapter = true
	}
	if lab_bytes_checked(res.f) || lab_float_checked(res.f) || lab_decimal_checked(res.f) ||
	   lab_mutlist_checked(res.f) {
		if deferred do return {}, false
		name := aprintf("fn_checked_%s_%d", gf.fc.name, len(l.fn.calls))
		info.instance, info.symbol = name, name
		option_adapter = true
	}
	// A build's `expect` on a set's option is the prelude's builtin, as for any other option, and gives the set's box.
	if lab_aggregate_arg(ret) && !interface_result && !(expect && lab_reply_set(ret)) || boxed_result {
		l.results[info.symbol] = {op = .Call, type = ret, instance = inst}
	} else if option_adapter do l.option_abis[info.symbol] = inst
	if lab_callers_place(gf.emitting.f) && info.instance == inst.name do l.caller_calls[info.instance] = true
	if len(db_lends) > 0 && !lab_db_lend(l, &info, db_lends[:], offset) do return {}, false
	if l.assert_values != nil do lab_ir_assert_taken(l, res, params)
	append(&l.fn.calls, info)
	at := len(l.fn.calls) - 1
	if convert_to != nil do l.call_conversions[at] = {convert_from, convert_to, e}
	return {op = deferred ? .Defer_Call : .Call, kind = kind == .Optional ? .I64 : kind, a = at, line = int(e.pos.line)}, true
}

lab_integer :: proc(digits: string, negative := false) -> (i64, bool) {
	// A leading zero could be read as octal, so such a literal isn't read here.
	if len(digits) > 1 && digits[0] == '0' && digits[1] != 'x' do return 0, false
	return strconv.parse_i64(negative ? tprintf("-%s", digits) : digits)
}

// Wrap a one-value JSON wrapper from its base value in a held box.
lab_json_wrap :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, conv: Res_Conversion, t: ^Type) -> (result: int, success: bool) {
	if call_made(v) != nil || v.asks || len(v.args) != 1 || conv.info != t.info do return 0, false
	base := prune(t.info.base)
	arg := v.args[0].value
	if !types_equal(lab_body_type(l, arg), base) && !(lab_float_type(base) && lab_float_type(lab_body_type(l, arg))) do return 0, false
	key := lab_record_key(t)
	if lab_float_type(base) {
		id := lab_float_value(l, arg) or_return
		call := Lab_Call{instance = aprintf("fn_json_wrap_%s_%s", key, gf.fc.name), result = .Obj,
		                 params = slice.clone([]Lab_Kind{.I64}), takes = make([]bool, 1),
		                 args = slice.clone([]int{id}), records = slice.clone([]string{key, ""})}
		return lab_shape_call(l, {.JsonWrap, t, 1, 0, "", nil}, call, int(e.pos.line)), true
	}
	if lab_ref_option(base) {
		id := lab_expr(l, arg) or_return
		call := Lab_Call{instance = aprintf("fn_json_wrap_%s_%s", key, gf.fc.name), result = .Obj,
		                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
		                 args = slice.clone([]int{id}), records = slice.clone([]string{key, lab_record_key(base)})}
		return lab_shape_call(l, {.JsonWrap, t, 0, 0, "", nil}, call, int(e.pos.line)), true
	}
	if lab_option_type(base) {
		opt := lab_option(l, arg) or_return
		call := Lab_Call{instance = aprintf("fn_json_wrap_%s_%s", key, gf.fc.name), result = .Obj,
		                 params = slice.clone([]Lab_Kind{.Bool, .I64}), takes = make([]bool, 2),
		                 args = slice.clone([]int{opt.present, opt.value}), records = slice.clone([]string{key, "", ""})}
		return lab_shape_call(l, {.JsonWrap, t, 0, 0, "", nil}, call, int(e.pos.line)), true
	}
	return 0, false
}

// An expression reads existing references; calls produce owned temporaries.
lab_expr :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if e == nil do return 0, false
	if made := lab_made(l, e); made != nil do return lab_expr(l, made)
	defer if success && l.assert_values != nil do lab_assert_note(l, e, {-1, result})
	defer if !success && l.gap != nil do lab_gap_expr(l.gap, e)
	t := lab_body_type(l, e)
	if res, call := e.res.(Res_Call); call {
		if res.f.pkg == c.prelude && res.f.owner == nil && len(res.slots) == 0 && (len(res.to) > 0 || res.f.name == "ownPackages") {
			switch res.f.name {
			case "ruleOf", "literalsOf", "interfacesOf", "ownPackages":
				return lab_ir_metadata(l, e, res)
			case "$mark", "$marked", "$isType", "$isVoid", "$ruleCode", "$ruleMessage", "$ruleReads", "$variantNames", "nameOf", "docOf", "$anyNearest", "$ruleWritten":
				return lab_ir_metadata(l, e, res)
			}
		}
		if res.f.decl != nil && (res.f.decl.is_extern || res.f.pkg == c.prelude && res.f.owner == nil &&
		   (res.f.name == "print" || res.f.name == "debug" && !gives_past(res.slots, 1) || res.f.name == "$intRadix")) {
			return lab_ir_import_call(l, e, res)
		}
		if res.f.owner == result_info && lab_expect(res.f) do return lab_ir_expect(l, e, res)
		if res.f.pkg == c.prelude && res.f.name == "fixed" && res.receiver != nil &&
		   lab_float_type(res.receiver.type) && len(res.slots) == 1 && res.slots[0] != nil {
			value := lab_float_value(l, res.receiver) or_return
			digits := lab_expr(l, res.slots[0]) or_return
			name := aprintf("fn_text_fixed_%s_%d", gf.fc.name, len(l.fn.calls))
			return lab_text_call(l, e, {instance = name, result = .Str, params = slice.clone([]Lab_Kind{.I64, .I64}),
			                            args = slice.clone([]int{value, digits}), takes = make([]bool, 2)}), true
		}
		lab_ir_callee(l, e, res)
	}
	if v, is_call := e.v.(Call); is_call {
		if res, parked := e.res.(Res_Call); parked && res.f.library == "prelude" && res.f.owner == nil &&
		   res.f.name == "$askedInABuild" && res.f.decl != nil && res.f.decl.body == nil && len(res.slots) == 0 {
			return lab_add(l, {op = .Const, kind = .Bool, value = l.gen.asked_in_a_build ? 1 : 0}), true
		}
	}
	if _, ident := e.v.(Ident); ident {
		if local, ok := e.res.(Res_Local); ok && local.binding != nil && local.binding.boxed {
			if _, lowered := l.box_locals[local.binding]; lowered {
				if local.binding != l.cancel_out {
					if lab_option_type(lab_binding_type(l, local.binding)) do return 0, false
					return lab_box_get(l, e, local.binding)
				}
			}
		}
	}
	if local, ok := e.res.(Res_Local); ok && local.binding != nil {
		if cell, found := l.defer_refs[local.binding]; found do return lab_defer_ref_read(l, e, local.binding, cell), true
		if id, found := l.defer_bools[local.binding]; found {
			return lab_text_call(l, e, {instance = "fn_sql_flag_get", result = .Bool,
			    params = slice.clone([]Lab_Kind{.Obj}), records = slice.clone([]string{"", lab_defer_key()}),
			    takes = make([]bool, 1), args = slice.clone([]int{id})}), true
		}
		if id, found := l.defer_ints[local.binding]; found {
			return lab_text_call(l, e, {instance = "fn_defer_i64_get", result = .I64,
			    params = slice.clone([]Lab_Kind{.Obj}), records = slice.clone([]string{"", lab_defer_key()}),
			    takes = make([]bool, 1), args = slice.clone([]int{id})}), true
		}
	}
	if site, ok := gf.fc.lab_dispatches[e]; ok && !lab_float_word(t) && !lab_option_type(t) {
		if lab_handle_fallback(l, e) do return 0, false
		return lab_dispatch_call(l, e, site)
	}
	// A generic Result can have an unreachable Ok or Err payload. A
	// match must still evaluate its subject and take the other arm's exit.
	if t != nil && t.kind == .Never {
		// A generic callback that only panics can specialize to void.
		// Invoke it for its effects and keep the unwind guard.
		if inst := gf.fc.lab_calls[e]; inst != nil && inst.ret.kind == .Void {
			op := lab_call(l, e, false) or_return
			return lab_invoke(l, op), true
		}
		if v, ok := e.v.(Match_Expr); ok do return lab_match_value(l, v, .I64)
		if local, ok := e.res.(Res_Local); ok && lab_binding_type(l, local.binding).kind == .Never {
			if id, found := l.locals[local.binding]; found do return id, l.fn.code[id].kind == .I64
			return lab_add(l, {op = .Const, kind = .I64}), true
		}
	}
	if t != nil && t.kind == .Void {
		// SlUnit can flow through a generic local or join as zero. Keep
		// it out of lab_kind: it isn't an integer in the source or C ABI.
		#partial switch v in e.v {
		case Ident:
			local, ok := e.res.(Res_Local)
			if !ok || local.binding.boxed || local.binding.is_var || lab_binding_type(l, local.binding).kind != .Void do return 0, false
			id, found := l.locals[local.binding]
			return id, found && l.fn.code[id].kind == .I64
		case Match_Expr: return lab_match_value(l, v, .I64)
		case If_Expr: return lab_if_value(l, e, v, .I64)
		case Try_Expr: return lab_result_try(l, v.value)
		case Block_Expr:
			// `Ok({})`: a block that gives nothing is the unit, after what's in it, as zero.
			if v.block != nil && len(v.block.stmts) != 0 {
				falls := lab_sequence(l, v.block, nil, false) or_return
				if !falls do return 0, false
			}
			return lab_add(l, {op = .Const, kind = .I64}), true
		case Call:
			if res, ok := e.res.(Res_Value_Call); ok {
				if lab_optional_indirect_site(l, e) do return lab_indirect_optional(l, e, v, res)
				return lab_indirect(l, e, v, res)
			}
			if res, ok := e.res.(Res_Call); ok && res.f.decl != nil && res.f.decl.is_extern do return lab_extern_call(l, e, res)
			if res, ok := e.res.(Res_Call); ok && res.f.owner != nil && res.f.owner.is_prelude && res.f.owner.name == "MutBytes" && res.f.name == "set" {
				return lab_bytes_set(l, e, res)
			}
			if res, ok := e.res.(Res_Call); ok && lab_lifted(l, e, res) {
				opt := lab_lifted_call(l, e, res) or_return
				return opt.value, true
			}
			op := lab_call(l, e, false) or_return
			return lab_invoke(l, op), true
		}
	}
	if lab_duration(t) do return lab_number_value(l, e, t)
	if lab_float_word(t) do return lab_float_value(l, e)
	if lab_number_type(t) do return lab_number_value(l, e, t)
	if lab_decimal_type(t) do return lab_decimal_value(l, e)
	if lab_interface(t) do return lab_interface_value(l, e)
	if lab_nullable(t) do return lab_ref_value(l, e)
	if lab_result_type(t) || lab_json_decoder(gf.emitting) && types_equal(t, gf.emitting.ret) {
		return lab_result_expr(l, e)
	}
	if lab_reply_set(t) do return lab_set_value(l, e)
	if lab_held_wrapper(t) do return lab_held_wrapper_value(l, e)
	if lab_field_box(t) do return lab_field_value(l, e)
	if lab_json_wrapper(t) {
		#partial switch v in e.v {
		case Field_Expr: return lab_option_field(l, e, v)
		case Call:
			if conv, ok := e.res.(Res_Conversion); ok do return lab_json_wrap(l, e, v, conv, t)
		}
		if local, ok := e.res.(Res_Local); ok {
			id, found := l.locals[local.binding]
			return id, found && !local.binding.is_var && types_equal(lab_binding_type(l, local.binding), t) && l.fn.code[id].kind == .Obj
		}
		return 0, false
	}
	if lab_handle_fallback(l, e) do return 0, false
	kind := lab_kind(t, l.private_owner)
	if block, ok := e.v.(Block_Expr); ok && (kind == .Obj || kind == .Str || kind == .I64 || kind == .Bool) {
		outer := len(l.owned)
		append(&l.owned, ..l.temps[:])
		clear(&l.temps)
		result_type := t
		if !(lab_result_type(t) || lab_interface(t) || lab_reply_set(t) || lab_closure_type(t)) do result_type = nil
		join := Lab_Match_Join{slot = lab_join_slot(l, kind), present = -1, kind = kind, result_type = result_type}
		falls := lab_sequence(l, block.block, nil, false, &join) or_return
		if !falls do return 0, false
		append(&l.temps, ..l.owned[outer:])
		resize(&l.owned, outer)
		return lab_join_value(l, join.slot, join.kind), true
	}
	if kind == .Void && t != nil && lab_erased(t) {
		if res, ok := e.res.(Res_Call); ok && res.f.name == "$parallelStart" do kind = .Obj
	}
	if kind == .Void || kind == .Optional do return 0, false
	if res, ok := e.res.(Res_Const); ok do return lab_global_literal(l, e, res.binding, kind)
	if lab_closure_type(t) {
		if binary, ok := e.v.(Binary); ok && binary.op == .Coalesce && lab_reference(kind) &&
		   lab_ref_option(lab_body_type(l, binary.left)) {
			return lab_ref_default(l, binary, kind)
		}
		if _, named := e.res.(Res_Fn); named do return lab_closure_value(l, e)
		if field, ok := e.v.(Field_Expr); ok && !field_optional(field) {
			base := lab_body_type(l, field.base)
			if base != nil && lab_heap_wrapper(base) && reads_held(base, field.name) &&
			   types_equal(lab_wrapper_base(base), t) {
				return lab_expr(l, field.base)
			}
			// A package-qualified function such as math.sqrt has no value base.
			if base == nil || base.kind != .Named || base.info.kind != .Record || c_struct_of(base) != nil do return 0, false
			return lab_field(l, e, field, .Obj)
		}
		return lab_closure_value(l, e)
	}
	if unit, ok := e.res.(Res_Unit); ok && (lab_enum(t) || lab_union(t)) {
		return lab_unit(l, e, unit), true
	}
	if variant, ok := e.res.(Res_Variant_Call); ok && lab_union(t) do return lab_union_make(l, e, variant)
	#partial switch v in e.v {
	case Block_Expr:
		return lab_block_value(l, e, v, kind)
	case List_Lit:
		return lab_list_literal(l, e, v)
	case Range_Expr:
		return lab_range_expr(l, e, v)
	case Index_Expr:
		if v.optional do return 0, false
		return lab_list_read(l, e, v.base, v.index)
	case Record_Lit:
		return lab_record(l, e, v)
	case With_Expr:
		return lab_with(l, e, v)
	case Ident:
		local, ok := e.res.(Res_Local)
		if !ok do return 0, false
		if slot, found := l.list_slots[local.binding]; found && types_equal(lab_binding_type(l, local.binding), t) {
			item := lab_kind(t)
			if lab_result_abi(t) || lab_interface(t) || lab_json_box(t) || lab_reply_set(t) do item = .Obj
			if item != .Void do return lab_list_index(l, slot.key, item, t, slot.holder, slot.index, e.pos), true
		}
		id, found := l.locals[local.binding]
		// A comparison or an extern may borrow even the last read. Move
		// only where the read empties the local.
		if found && lab_moves(l, e) && lab_movable_owner(t) && slice.contains(l.owned[:], id) && gf.fc.lab_db_moves[e] {
			if l.fn.code[id].kind != .Obj_Slot do return 0, false
			return lab_db_move(l, e, id, t), true
		}
		if found && e in gf.fc.lab_moves && id+1 != l.updating &&
		   (l.fn.code[id].kind == .Obj_Slot || l.fn.code[id].kind == .Str_Slot) && l.fn.code[id].op == .Slot {
			return lab_move_slot_local(l, e, id, kind), true
		}
		if found && l.fn.code[id].op == .Slot {
			return lab_local_read(l, id, kind), true
		}
		return id, found && l.fn.code[id].kind == kind
	case Int_Lit:
		n, ok := lab_integer(v.text)
		if kind != .I64 || !ok || n < 0 do return 0, false
		return lab_add(l, {op = .Const, kind = kind, value = n}), true
	case Bool_Lit:
		return lab_add(l, {op = .Const, kind = kind, value = v.value ? 1 : 0}), true
	case String_Lit:
		if len(v.parts) != 0 do return lab_interpolate(l, e, v)
		if len(v.segments) != 1 do return 0, false
		return lab_literal(l, v.segments[0]), true
	case Field_Expr:
		if field_optional(v) do return 0, false
		if w := lab_wrapped_option(t); w != nil {
			base := lab_body_type(l, v.base)
			if base == nil || base.kind != .Named || base.info.kind != .Record || c_struct_of(base) != nil || lab_kind(base) != .Obj do return 0, false
			for f, i in base.info.fields {
				if f.name != v.name || !types_equal(subst(f.type, base.info.params, base.args), t) do continue
				owner := lab_expr(l, v.base) or_return
				return lab_wrapped_option_projection(l, e.pos, owner, base, i, w), true
			}
			return 0, false
		}
		base := lab_body_type(l, v.base)
		if base != nil && (kind == .Str && lab_string_wrapper(base) || kind == .Obj && lab_wrapped_record(base)) && reads_held(base, v.name) {
			return lab_expr(l, v.base)
		}
		if base := lab_body_type(l, v.base); kind == .Obj && lab_heap_wrapper(base) && reads_held(base, v.name) {
			if lab_record_key(t) != lab_record_key(base) do return 0, false
			return lab_expr(l, v.base)
		}
		if base := lab_body_type(l, v.base); kind == .Str && lab_json_opaque(base) && is_one_value(base) {
			return lab_json_member(l, v, t, base, e.pos)
		}
		if kind == .I64 && base != nil && lab_nominal_int(base) {
			if reads_held(base, v.name) do return lab_number_value(l, v.base, base)
			inner := prune(lab_wrapper_base(base))
			if inner != nil && lab_nominal_int(inner) && reads_held(inner, v.name) {
				return lab_number_value(l, v.base, base)
			}
		}
		if lab_bytes(v.base.type) {
			if kind == .Str && reads_held(prune(v.base.type), v.name) do return lab_bytes_cast(l, e, v.base)
			if v.name != "length" do return 0, false
			return lab_bytes_read(l, e, v.base, nil)
		}
		if lab_mut_bytes(v.base.type) {
			if v.name != "length" do return 0, false
			return lab_bytes_read(l, e, v.base, nil)
		}
		if is_decimal(base) && kind == .I64 && (v.name == "scale" || v.name == "sign") {
			id := lab_expr(l, v.base) or_return
			return lab_decimal_call(l, e, {action = v.name == "scale" ? .Scale : .Sign}, {id}, .I64), true
		}
		if kind == .I64 && v.name == "length" && base != nil && base.kind == .Named && base.info == range_info {
			id := lab_expr(l, v.base) or_return
			return lab_range_length(l, e, id, base), true
		}
		if local, ok := v.base.res.(Res_Local); ok && local.binding != nil {
			if bt := lab_binding_type(l, local.binding); bt != nil && is_one_value(bt) && !types_equal(bt, base) {
				base = bt
			}
		}
		if lab_list_item(base) != .Void || lab_float_list(base) {
			if v.name != "length" do return 0, false
			return lab_list_read(l, e, v.base, nil)
		}
		if !field_optional(v) && !chain_is_optional(v.base) && lab_reply_set(base) do return lab_set_field(l, e, v, base)
		if lab_kind(base, l.private_owner) == .Obj {
			if lab_union(base) do return lab_variant_field(l, e, v, base)
			// Only reach into records already declared by the prototype.
			return lab_field(l, e, v, kind)
		}
		if v.name != "length" || lab_kind(base) != .Str do return 0, false
		a := lab_expr(l, v.base) or_return
		return lab_add(l, {op = .Length, kind = kind, a = a}), true
	case Call:
		// `build.files`, as the files it was given: see embedded.odin.
		if made := call_made(v); made != nil do return lab_expr(l, made)
		if res, ok := e.res.(Res_Call); ok && res.f.pkg == c.prelude && res.f.owner == nil &&
		   res.f.name == "callerName" && res.f.decl.body == nil && len(res.slots) == 0 && kind == .Str {
			return lab_literal(l, lab_callers_name()), true
		}
		if conv, ok := e.res.(Res_Conversion); ok && lab_schema_constructor(gf.emitting.f) {
			// Schema(try $engineOpen(...)) transfers the existing owner;
			// it does not construct a second wrapper or install a new drop.
			if v.asks || call_made(v) != nil || len(v.args) != 1 || conv.info != t.info do return 0, false
			if !lab_schema_handle(lab_body_type(l, v.args[0].value), t) do return 0, false
			return lab_expr(l, v.args[0].value)
		}
		if conv, ok := e.res.(Res_Conversion); ok {
			if w := lab_wrapped_option(t); w != nil {
				if conv.info != t.info || v.asks || call_made(v) != nil || len(v.args) != 1 do return 0, false
				arg := v.args[0].value
				from := lab_body_type(l, arg)
				if types_equal(from, w) do return lab_expr(l, arg)
				if types_equal(from, w.args[0]) {
					id := lab_expr(l, arg) or_return
					return lab_ref_some(l, e, w, id), true
				}
				return 0, false
			}
			if len(v.args) == 1 && !v.asks && call_made(v) == nil {
				if w := lab_wrapped_option(lab_body_type(l, v.args[0].value)); w != nil && types_equal(t, w) do return lab_expr(l, v.args[0].value)
			}
		}
		if conv, ok := e.res.(Res_Conversion); ok && lab_bytes(t) {
			if conv.info != bytes_info || v.asks || call_made(v) != nil || len(v.args) != 1 do return 0, false
			return lab_bytes_cast(l, e, v.args[0].value)
		}
		if conv, ok := e.res.(Res_Conversion); ok && (lab_string_wrapper(t) || lab_heap_wrapper(t)) {
			return lab_wrapper(l, e, v, conv)
		}
		if conv, ok := e.res.(Res_Conversion); ok && kind == .I64 do return lab_number_conversion(l, e, v, conv)
		if res, ok := e.res.(Res_Value_Call); ok do return lab_indirect(l, e, v, res)
		res, ok := e.res.(Res_Call)
		if !ok do return 0, false
		if res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "$embed" do return lab_embed(l, e, v)
		if res.f.library == "prelude" && res.f.owner == nil && res.f.name == "$askedInABuild" &&
		   len(v.args) == 0 && kind == .Bool {
			return lab_add(l, {op = .Const, kind = .Bool, value = l.gen.asked_in_a_build ? 1 : 0}), true
		}
		if res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "callerPlace" && lab_callers_place(gf.emitting.f) {
			return lab_text_call(l, e, {instance = "fn_caller_place", result = .Str, params = slice.clone([]Lab_Kind{.I64}),
			                            takes = make([]bool, 1), args = slice.clone([]int{l.caller})}), true
		}
		if res.f.name == "$path" && res.f.owner != nil && res.f.owner.kind == .Interface do return lab_located_path(l, e, res)
		if lab_enum_default(gf.emitting) do return lab_enum_default_value(l, res)
		if kind == .Bool && res.f.library == "prelude" && res.receiver != nil && len(res.slots) == 0 &&
		   (res.f.owner == option_info || res.f.owner == result_info) && param_borrowed(res.f, 0) {
			if res.f.owner == option_info && (res.f.name == "isSome" || res.f.name == "isNone") {
				return lab_tag_test(l, res.receiver, res.f.name == "isSome")
			}
			_, field := res.receiver.v.(Field_Expr)
			if res.f.owner == result_info && (res.f.name == "isOk" || res.f.name == "isErr") && (field || e not_in gf.fc.lab_calls) {
				return lab_tag_test(l, res.receiver, res.f.name == "isOk")
			}
		}
		if res.f.library == "prelude" && res.f.owner != nil && res.f.owner.is_prelude && res.f.owner.name == "Weak" {
			if result, ok := lab_weak_call(l, e, res); ok do return result, true
			return 0, false
		}
		if lab_expected_rule(l, res, t) do return lab_ruled_value(l, res.receiver)
		if result, ok := lab_fused_expect(l, e, res); ok do return result, true
		// $numbered and the checked readers use $as<string, Numeral>.
		// This is the prelude's identity cast, not a call to the rule.
		if call_made(v) == nil && res.f.library == "prelude" && res.f.owner == nil && res.f.name == "$as" &&
		   res.f.decl != nil && res.f.decl.body == nil && lab_numeral(t) && len(res.slots) == 1 && res.slots[0] != nil &&
		   types_equal(lab_body_type(l, res.slots[0]), t_string) {
			return lab_expr(l, res.slots[0])
		}
		// The prelude's identity cast between layouts that are the same in C
		// (a one-value wrapper and its base, or two names for one record).
		if call_made(v) == nil && res.f.library == "prelude" && res.f.owner == nil && res.f.name == "$as" &&
		   res.f.decl != nil && res.f.decl.body == nil && len(res.slots) == 1 && res.slots[0] != nil {
			arg := res.slots[0]
			from, to := lab_body_type(l, arg), t
			if is_one_value(from) && types_equal(lab_wrapper_leaf(from), to) {
				return lab_expr(l, arg)
			}
			fk, tk := lab_kind(from, l.private_owner), lab_kind(to, l.private_owner)
			if fk != .Void && fk == tk && lab_box_ctype(from) == lab_box_ctype(to) &&
			   (fk != .Obj || lab_record_key(from) == lab_record_key(to)) {
				if local, bound := arg.res.(Res_Local); bound && !local.binding.is_var && lab_moves(l, arg) {
					if id, found := l.locals[local.binding]; found && l.fn.code[id].op != .Slot {
						if _, was := lab_move_value(l, id); was do return id, true
					}
				}
				id, ok := lab_expr(l, arg)
				if !ok do return 0, false
				if lab_reference(fk) {
					lab_take(l, id)
					append(&l.temps, id)
				}
				return id, true
			}
		}
		if (kind == .Str || lab_bytes(t)) && lab_same_cast(l, e, res) do return lab_expr(l, res.slots[0])
		if lab_same_cast(l, e, res) {
			arg := res.slots[0]
			if kind == .I64 && lab_number_type(t) do return lab_number_value(l, arg, t)
			id, ok := lab_expr(l, arg)
			return id, ok && l.fn.code[id].kind == kind
		}
		if kind != .Void && kind != .Optional && lab_same_panic_call(e, res) do return lab_same_panic(l, e, res, kind, t)
		if res.f.decl != nil && res.f.decl.is_extern do return lab_extern_call(l, e, res)
		if lab_channel(t) && res.f.name == "bounded" do return lab_bounded(l, e, res)
		if res.f.owner != nil && (res.f.owner == bytes_info || res.f.owner.is_prelude && res.f.owner.name == "MutBytes") && res.f.name == "at" do return lab_bytes_at(l, e, res)
		if res.f.owner != nil && res.f.owner.is_prelude && res.f.owner.name == "MutBytes" && res.f.name == "set" do return lab_bytes_set(l, e, res)
		if lab_bytes(t) && lab_bytes_checked(res.f) && res.f.name == "new" && len(res.slots) == 1 && e not_in gf.fc.lab_calls do return 0, false
		if kind == .Str && lab_text_method(res) && res.f.name == "slice" {
			return lab_text_slice(l, e, res)
		}
		if res.f.library == "prelude" && res.f.name == "byteLength" && kind == .I64 {
			return lab_char_width(l, e, res)
		}
		// Direct string methods use dedicated ops, also when optional
		// chaining recorded the same builtin instance for lifted calls.
		if res.receiver != nil && res.f.decl.body == nil && lab_kind(res.receiver.type) == .Str && len(v.args) == 1 &&
		   (res.f.name == "byteAt" || res.f.name == "contains" || res.f.name == "startsWith" || res.f.name == "endsWith") {
			switch res.f.name {
			case "byteAt":
				if res.f.library != "prelude" || lab_kind(v.args[0].value.type) != .I64 || kind != .I64 do return 0, false
			case "contains", "startsWith", "endsWith":
				if lab_kind(v.args[0].value.type) != .Str || kind != .Bool do return 0, false
			}
			a := lab_expr(l, res.receiver) or_return
			b := lab_expr(l, v.args[0].value) or_return
			if res.f.name == "byteAt" do return lab_add(l, {op = .Byte_At, kind = kind, a = a, b = b, line = int(e.pos.line)}), true
			return lab_add(l, {op = lab_text_check(res.f.name), kind = kind, a = a, b = b}), true
		}
		if e in gf.fc.lab_calls {
			op := lab_call(l, e, false) or_return
			id := lab_invoke(l, op)
			if lab_last_fs_job(res) {
				// On failure the guard already owns the moved temporary.
				self := l.fn.calls[op.a].args[0]
				if at, moved := slice.linear_search(l.temps[:], self); moved {
					ordered_remove(&l.temps, at)
					lab_add(l, {op = .Release, a = self})
				}
			}
			return id, true
		}
		return 0, false
	case Unary:
		if kind == .I64 do return lab_int_unary(l, e, v)
		if kind == .Bool && v.op == .Not {
			id := lab_expr(l, v.value) or_return
			return lab_not(l, id), true
		}
	case Is_Expr:
		return lab_is(l, v)
	case Try_Expr:
		if kind == .I64 || kind == .Bool || lab_reference(kind) do return lab_result_try(l, v.value)
	case If_Expr:
		return lab_if_value(l, e, v, kind)
	case Match_Expr:
		return lab_match_value(l, v, kind)
	case Binary:
		if v.op == .And || v.op == .Or do return lab_bool_value(l, v)
		if v.op == .Coalesce {
			if res, call := v.right.res.(Res_Call); call && res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "panic" {
				return lab_require_payload(l, v, res, t)
			}
		}
		if v.op == .Coalesce && lab_reference(kind) && lab_ref_option(lab_body_type(l, v.left)) do return lab_ref_default(l, v, kind)
		if v.op == .Coalesce && lab_result_type(lab_body_type(l, v.left)) do return lab_result_default(l, v, kind)
		if v.op == .Coalesce && (kind == .I64 || kind == .Bool) do return lab_coalesce(l, v)
		if l.assert_values != nil && kind == .Bool && lab_assert_late_read(l, v) do return 0, false
		left := lab_body_type(l, v.left)
		if own := lab_method_ordered(l, v, left); own != nil do return lab_method_compare(l, e, v, left, own)
		if kind == .Bool && (lab_float_word(left) || lab_f32_type(left)) do return lab_float_compare(l, e, v)
		if kind == .Bool && lab_decimal_type(left) do return lab_decimal_binary(l, e, v, .Bool)
		if lab_char_type(left) {
			return lab_char_compare(l, v)
		}
		if v.op == .Eq || v.op == .Ne {
			value, empty := v.left, v.right
			if _, left := v.left.res.(Res_Unit); left do value, empty = empty, value
			pair := lab_option_type(lab_body_type(l, v.left))
			// Assertions display both operands on failure, including None.
			nullable := l.assert_values == nil && lab_nullable(lab_body_type(l, value))
			if none, ok := empty.res.(Res_Unit); ok && none.info == option_info && none.index == 1 && (pair || nullable || lab_result_projection(value)) {
				return lab_tag_test(l, value, v.op == .Ne)
			}
			if pair do return lab_option_equal(l, e, v)
		}
		if (v.op == .Eq || v.op == .Ne) && lab_bytes(lab_body_type(l, v.left)) do return lab_bytes_equal(l, e, v)
		if (v.op == .Eq || v.op == .Ne) && lab_enum(left) && lab_same_object(left, lab_body_type(l, v.right)) {
			a := lab_tag(l, v.left) or_return
			b := lab_tag(l, v.right) or_return
			return lab_add(l, {op = v.op == .Eq ? .Eq : .Ne, kind = .Bool, a = a, b = b}), true
		}
		if (v.op == .Eq || v.op == .Ne) &&
		   (lab_kind(left) == .Obj || lab_nullable(left) || lab_result_inner(left)) {
			return lab_object_equal(l, e, v)
		}
		a, b: int
		if kind == .Bool && lab_number_type(left) {
			a, b = lab_integer_pair(l, v, left) or_return
		} else {
			a = lab_expr(l, v.left) or_return
			b = lab_expr(l, v.right) or_return
		}
		t := l.fn.code[a].kind
		if t != l.fn.code[b].kind do return 0, false
		if t == .Str && v.op == .Eq do return lab_add(l, {op = .Equal, kind = .Bool, a = a, b = b}), true
		if t == .Str && v.op == .Ne do return lab_text_ne(l, e, a, b), true
		if t == .Bool && (v.op == .Eq || v.op == .Ne) {
			equal := lab_text_call(l, e, {instance = "fn_bool_equal", result = .Bool,
			    params = slice.clone([]Lab_Kind{.Bool, .Bool}), takes = make([]bool, 2), args = slice.clone([]int{a, b})})
			return v.op == .Eq ? equal : lab_not(l, equal), true
		}
		if (t == .Str || t == .Obj) && (v.op == .Lt || v.op == .Le || v.op == .Gt || v.op == .Ge) {
			if t == .Str {
				a = lab_option_call(l, e, "fn_text_compare", {a, b})
			} else {
				if lab_assert_late_read(l, v) || !types_equal(lab_call_type(left), lab_call_type(lab_body_type(l, v.right))) do return 0, false
				cmp := lab_order_name(left)
				if cmp == "" do return 0, false
				key := lab_record_key(left)
				call := Lab_Call{instance = aprintf("fn_%s", cmp), result = .I64, records = slice.clone([]string{"", key, key}),
				                 params = slice.clone([]Lab_Kind{.Obj, .Obj}), args = slice.clone([]int{a, b}), takes = make([]bool, 2)}
				a = lab_shape_call(l, {.Compare, left, 0, 0, "", nil}, call, int(e.pos.line))
			}
			b = lab_add(l, {op = .Const, kind = .I64})
			t = .I64
		}
		if t != .I64 do return 0, false
		if (v.op == .Add || v.op == .Sub || v.op == .Mul) && (!lab_local_site(l, e.pos) || l.caller_checks) {
			return lab_math_call(l, v.op, a, b, e.pos), true
		}
		op: Lab_Opcode
		#partial switch v.op {
		case .Add: op = .Add
		case .Sub: op = .Sub
		case .Mul:
			if gf.fc.callers_place && lab_duration_location(gf.emitting.f) {
				return lab_option_call(l, e, "fn_duration_scale", {a, b}), true
			}
			op = .Mul
		case .Bit_And, .Bit_Or, .Bit_Xor, .Add_Wrap, .Sub_Wrap, .Mul_Wrap, .Div, .Rem, .Shl, .Shr:
			if kind == .I64 do return lab_math_call(l, v.op, a, b, e.pos), true
		case .Lt: op = .Lt
		case .Le: op = .Le
		case .Gt: op = .Gt
		case .Ge: op = .Ge
		case .Eq: op = .Eq
		case .Ne: op = .Ne
		}
		if op != .Unset do return lab_add(l, {op = op, kind = kind, a = a, b = b, line = int(e.pos.line)}), true
	}
	return 0, false
}

// Resolve just the outstanding jumps in this range. A nested && or ||
// may already have resolved the jumps that skip its right operand.
lab_patch :: proc(l: ^Lab_Lowering, start, end: int) {
	for &op in l.fn.code[start:end] do if op.target == -1 do op.target = len(l.fn.code)
}

lab_branch :: proc(l: ^Lab_Lowering, e: ^Expr, on_true: bool) -> bool {
	if pair, ok := e.v.(Binary); ok && (pair.op == .And || pair.op == .Or) {
		start := len(l.fn.code)
		short := pair.op == .Or
		if !lab_branch(l, pair.left, short) do return false
		mid := len(l.fn.code)
		if !lab_branch(l, pair.right, on_true) do return false
		if short != on_true do lab_patch(l, start, mid)
		return true
	}
	if v, ok := e.v.(Unary); ok && v.op == .Not do return lab_branch(l, v.value, !on_true)
	id, ok := lab_expr(l, e)
	if !ok || l.fn.code[id].kind != .Bool do return false
	lab_end_expr(l)
	lab_add(l, {op = on_true ? .When : .Unless, a = id, target = -1})
	return true
}

// Every taken arm must return.
lab_if :: proc(l: ^Lab_Lowering, e: ^Expr, v: If_Expr) -> bool {
	if taken, known := gf.fc.lab_taken[e]; known {
		if taken do return lab_block(l, v.then, true)
		return v.otherwise != nil && lab_return(l, v.otherwise)
	}
	start := len(l.fn.code)
	owned := len(l.owned)
	if !lab_condition(l, e, v) do return false
	end := len(l.fn.code)
	if !lab_block(l, v.then, v.otherwise != nil) do return false
	resize(&l.owned, owned)
	lab_patch(l, start, end)
	return v.otherwise == nil || lab_return(l, v.otherwise)
}

lab_return :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	if e == nil {
		if gf.emitting.ret.kind != .Void do return lab_fixture_held_return(l)
		lab_finish(l)
		zero := lab_add(l, {op = .Const, kind = .I64})
		lab_add(l, {op = .Return, a = zero})
		return true
	}
	if v, ok := e.v.(If_Expr); ok do return v.otherwise != nil && lab_if(l, e, v)
	if v, ok := e.v.(Match_Expr); ok do return lab_match(l, v, nil)
	// A local of type `never`, as `why` in grpc's `if let why = stopped()` where `E` is `never`, can't hold a value, so returning it can't be
	// reached: a well-typed return stands for it.
	if _, ok := e.v.(Ident); ok {
		if t := prune(lab_body_type(l, e)); t != nil && t.kind == .Never {
			#partial switch l.fn.result {
			case .I64, .Bool, .Str, .Obj, .Optional:
				lab_dead_return(l)
				return true
			}
			return false
		}
	}
	if v, ok := e.v.(Block_Expr); ok {
		// A void function's `return {}`, as `match type`'s `void => {}` arm is: the block, then an ordinary return.
		falls, done := lab_sequence(l, v.block, nil, true)
		if done && falls && gf.emitting.ret.kind == .Void do return lab_return(l, nil)
		return done && !falls
	}
	if res, call := e.res.(Res_Call); call && res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "panic" {
		if about_caller(gf.emitting.f) do return false
		kind := l.fn.result
		id, ok := lab_panic_string(l, e, res, kind == .Optional ? .I64 : kind)
		if !ok do return false
		lab_finish(l, lab_reference(kind) ? id : -1)
		if kind == .Optional do lab_add(l, {op = .None})
		else do lab_add(l, {op = .Return, a = id})
		return true
	}
	if lab_float_word(gf.emitting.ret) || lab_char_type(gf.emitting.ret) {
		value := lab_char_type(gf.emitting.ret) ? lab_char_value : lab_float_value
		id, ok := value(l, e)
		if !ok do return false
		lab_finish(l)
		lab_add(l, {op = .Return, a = id})
		return true
	}
	pair, binary := e.v.(Binary)
	unary, single := e.v.(Unary)
	if lab_ref_option(gf.fc.ret) || lab_interface_option(gf.fc.ret) do return lab_ref_return(l, e)
	if l.fn.result == .Bool && (binary && (pair.op == .And || pair.op == .Or) || single && unary.op == .Not) {
		start := len(l.fn.code)
		if !lab_branch(l, e, false) do return false
		end := len(l.fn.code)
		for value in ([2]i64{1, 0}) {
			if value == 0 do lab_patch(l, start, end)
			id := lab_add(l, {op = .Const, kind = .Bool, value = value})
			lab_finish(l)
			lab_add(l, {op = .Return, a = id})
		}
		return true
	}
	if l.fn.result == .Optional {
		if none, ok := e.res.(Res_Unit); ok && none.info == option_info && none.index == 1 {
			lab_finish(l)
			lab_add(l, {op = .None})
			return true
		}
		some, ok := e.res.(Res_Variant_Call)
		if !ok do return lab_option_return(l, e)
		if some.info != option_info || some.index != 0 || len(some.slots) != 1 do return false
		id, valid := lab_some_word(l, some.slots[0])
		if !valid do return false
		lab_finish(l)
		lab_add(l, {op = .Some, a = id})
		return true
	}
	if ret := gf.fc.ret; lab_number_type(ret) {
		id, ok := lab_number_value(l, e, ret)
		if !ok do return false
		lab_finish(l)
		lab_add(l, {op = .Return, a = id})
		return true
	}
	at, moved := lab_move_freeze(l, e)
	if at < 0 do at, moved = lab_move_handle_return(l, e)
	defer if at >= 0 {
		if at < len(l.owned) && l.owned[at] < 0 do l.owned[at] = moved
		else do inject_at(&l.owned, at, moved)
	}
	id: int
	ok: bool
	if lab_reply_set(gf.fc.ret) {
		id, ok = lab_set_expr(l, e, gf.fc.ret)
	} else {
		id, ok = lab_maybe_interface(l, e, gf.fc.ret)
		if ok && lab_closure_type(gf.fc.ret) && lab_closure_type(lab_body_type(l, e)) &&
		   !types_equal(lab_body_type(l, e), gf.fc.ret) {
			id, ok = lab_closure_convert(l, e, id, lab_body_type(l, e), gf.fc.ret)
		}
	}
	if !ok || l.fn.code[id].kind != l.fn.result do return false
	if lab_result_abi(gf.fc.ret) {
		id, ok = lab_result_coerce(l, e, id, gf.fc.ret)
		if !ok do return false
	}
	lab_finish(l, lab_reference(l.fn.result) ? id : -1)
	lab_add(l, {op = .Return, a = id})
	return true
}

lab_block :: proc(l: ^Lab_Lowering, block: ^Block, implicit: bool) -> bool {
	falls, ok := lab_sequence(l, block, nil, implicit)
	return ok && !falls
}

lab_begin_body :: proc(l: ^Lab_Lowering, g: ^Gen, at: Pos) {
	lab_borrow(l, &gf.worker.scratch)
	l.gen = g
	l.fn.file = path_at(gf.file, at.offset)
	l.fn.line = int(at.line)
	l.at_line = int(at.line)
	for e, _ in gf.fc.lab_moves {
		if local, ok := e.res.(Res_Local); ok && local.binding != nil do l.move_bindings[local.binding] = true
	}
}

// Where the plan gave up, the IR walk keeps no C and so recorded no moves. Take the last reads the checker marked that give a call, a
// constructor or a `with` the reference it keeps, as the ordinary C moves them, so the callee gets the only one: `MutMap.freeze` then keeps
// its table instead of copying it. Only a `let` that's moved this way gets a slot; one only read, or moved where nothing keeps it, stays a
// value released at the end of its block, which costs less than a slot. A `var` is a slot already, and an owned parameter gets one, so
// those last reads are moved too. Parameters the function is lent, assertions and closures keep their own handling.
lab_ir_last_reads :: proc(l: ^Lab_Lowering, f: ^Fn_Info) {
	if f.decl.body == nil || l.assert_values != nil do return
	// An assertion reads its locals where they are, to show them: a body with one keeps its places.
	moves: [dynamic]^Expr
	defer delete(moves)
	if !lab_kept_block(l, f, f.decl.body, &moves) do return
	for e in moves {
		l.move_bindings[e.res.(Res_Local).binding] = true
		gf.fc.lab_moves[e] = true
	}
}

@(private = "file")
lab_kept_block :: proc(l: ^Lab_Lowering, f: ^Fn_Info, b: ^Block, moves: ^[dynamic]^Expr) -> bool {
	if b == nil do return true
	for s in b.stmts {
		switch v in s.v {
		case Let_Stmt:
			// `let x = option else { ... }` lends the option and takes its value out with a retain: moving the option into it
			// would only add a release.
			lab_kept(l, f, v.value, v.otherwise == nil, moves) or_return
			lab_kept_block(l, f, v.otherwise, moves) or_return
		case Assign_Stmt: lab_kept(l, f, v.value, true, moves) or_return
		case Expr_Stmt: lab_kept(l, f, v.expr, false, moves) or_return
		case Return_Stmt: lab_kept(l, f, v.value, true, moves) or_return
		case While_Stmt:
			lab_kept(l, f, v.cond, false, moves) or_return
			lab_kept_block(l, f, v.body, moves) or_return
		case For_Stmt:
			lab_kept(l, f, v.iterable, false, moves) or_return
			lab_kept_block(l, f, v.body, moves) or_return
		case Scope_Stmt: lab_kept_block(l, f, v.body, moves) or_return
		case Assert_Stmt: return false
		case Jump_Stmt, Defer_Stmt:
		}
	}
	return true
}

// `keeps` says whatever receives this value keeps the reference.
@(private = "file")
lab_kept :: proc(l: ^Lab_Lowering, f: ^Fn_Info, e: ^Expr, keeps: bool, moves: ^[dynamic]^Expr) -> bool {
	if e == nil do return true
	#partial switch v in e.v {
	case Ident:
		if !keeps || !lab_moves(l, e) do return true
		local, ok := e.res.(Res_Local)
		if !ok || local.binding == nil || local.binding.boxed || local.binding.no_move do return true
		// The last read of any local the function owns is moved: a `var` too, and a parameter it isn't lent. Such a
		// parameter gets a slot at entry (see `lab_lower`), as a moved `let` does. Only in a release build: the slots and moves cost a
		// debug build of a large program 1.5% more instructions to lower, for counts a debug build doesn't need to save.
		param := local.binding == f.self_binding || slice.contains(f.bindings[:], local.binding)
		if !ir_only_release && (local.binding.is_var || param) do return true
		if param && local.binding == f.self_binding {
			if param_borrowed(f, 0) do return true
		} else if at, is_param := slice.linear_search(f.bindings[:], local.binding); is_param &&
		          (param_borrowed(f, at + (f.has_self ? 1 : 0)) || lab_json_reads_param(f, at)) {
			return true
		}
		if !lab_move_slot_type(lab_binding_type(l, local.binding)) do return true
		append(moves, e)
	case Call:
		#partial switch res in e.res {
		case Res_Call:
			if res.f == nil || res.f.decl == nil || res.f.decl.is_extern do return true
			offset := res.f.has_self ? 1 : 0
			if res.receiver != nil {
				callee, _ := v.callee.v.(Field_Expr)
				optional := field_optional(callee) || chain_is_optional(res.receiver)
				lab_kept(l, f, res.receiver, !optional && res.f != f && !param_borrowed(res.f, 0), moves) or_return
			}
			for slot, i in res.slots do lab_kept(l, f, slot, res.f != f && !param_borrowed(res.f, i + offset), moves) or_return
		case Res_Variant_Call:
			for slot in res.slots do lab_kept(l, f, slot, true, moves) or_return
		}
	case Record_Lit:
		for field in v.fields do lab_kept(l, f, field.value, true, moves) or_return
	case With_Expr:
		lab_kept(l, f, v.base, true, moves) or_return
		for field in v.fields do lab_kept(l, f, field.value, true, moves) or_return
	case List_Lit:
		for item in v.items do lab_kept(l, f, item, true, moves) or_return
	case Field_Expr: lab_kept(l, f, v.base, false, moves) or_return
	case Index_Expr:
		lab_kept(l, f, v.base, false, moves) or_return
		lab_kept(l, f, v.index, false, moves) or_return
	case Binary:
		lab_kept(l, f, v.left, false, moves) or_return
		lab_kept(l, f, v.right, false, moves) or_return
	case Unary: lab_kept(l, f, v.value, false, moves) or_return
	case Try_Expr: lab_kept(l, f, v.value, keeps, moves) or_return
	case If_Expr:
		lab_kept(l, f, v.cond, false, moves) or_return
		lab_kept_block(l, f, v.then, moves) or_return
		lab_kept(l, f, v.otherwise, false, moves) or_return
	case Match_Expr:
		lab_kept(l, f, v.subject, false, moves) or_return
		for arm in v.arms {
			lab_kept(l, f, arm.guard, false, moves) or_return
			lab_kept(l, f, arm.body, false, moves) or_return
		}
	case Block_Expr: lab_kept_block(l, f, v.block, moves) or_return
	}
	return true
}

lab_lower :: proc(g: ^Gen, inst: ^Instance, gap: ^Lab_Gap = nil) -> bool {
	// Discovery has reported an unbounded type. Its recovery placeholder
	// doesn't describe a real layout and must never reach native lowering.
	if g.grew_said do return false
	f := inst.f
	offset := f.has_self ? 1 : 0
	// The evaluator roots have a fixed List<string> -> string ABI
	// checked when the program is seeded, even on generic rules.
	evaluator := g.asked_in_a_build && slice.contains(g.ir_only.rule_entries, tprintf("lab_%s", inst.name))
	if !evaluator && len(inst.from) > 0 && !lab_simple_instance(inst, body = true) {
		if gap != nil do gap.reason = "generic"
		return false
	}
	sql := lab_sql_entry(inst)
	special := f.decl.is_generated && !lab_generated_body(f) || f.decl.written_at != nil
	if special && !sql && !evaluator || (f.decl.is_fixture || f.decl.fixture_host) && !lab_testing ||
	   len(f.bindings) + offset != len(inst.params) ||
	   gf.fc.callers_place && !lab_duration_scale(inst) && !lab_callers_place(f) {
		if gap != nil do gap.reason = "special entry"
		return false
	}
	if lab_arity(inst.params) > LAB_MAX_PARAMS {
		if gap != nil do gap.reason = "argument limit"
		return false
	}
	l := lab_lowering_take()
	at := f.decl.pos
	if sql do at = f.decl.written_at^
	lab_begin_body(l, g, at)
	defer lab_lowering_done(l)
	lab_ir_weak_slots(l, f.decl.body)
	if len(gf.fc.lab_moves) == 0 && !f.decl.is_generated do lab_ir_last_reads(l, f)
	l.gap = gap
	l.private_owner = lab_private_owner(inst)
	// `Atom.modify` reaches its cell through its owner, which only a result `lab_atom_write` takes gives it: any other is refused by its type
	// here, not at the cell's first `$as`.
	if l.private_owner == nil && f.library == "prelude" && f.owner != nil && f.owner.is_prelude && f.owner.name == "Atom" && f.name == "modify" {
		if gap != nil do gap.pos, gap.reason, gap.detail = f.decl.pos, "result", type_name(inst.ret)
		return false
	}
	lab_scan_defer_vars(l, f.decl.body)
	l.fn.result = lab_kind(inst.ret, l.private_owner)
	float_result := lab_float_word(inst.ret) || lab_f32_type(inst.ret)
	if float_result do l.fn.result = .I64
	if inst.ret.kind == .Void || inst.ret.kind == .Never do l.fn.result = .I64
	result_tag := lab_result_tag_self(inst)
	project := result_tag && inst.ret.info == option_info
	if project do l.fn.result = .Bool
	ref_option := !project && lab_ref_option(inst.ret)
	interface_option_result := !project && lab_interface_option(inst.ret)
	wrapped_result := !project && lab_wrapped_option(inst.ret) != nil
	held_result := !project && (lab_aggregate_arg(inst.ret) || lab_field_reader(inst) || lab_json_decoder(inst))
	task_wait := lab_task(l.private_owner) && f.name == "wait"
	if task_wait {
		// Only the slot projection and C entry see these payloads. Even
		// a list with unrepresentable elements is one counted reference.
		if inst.ret.kind == .Never do l.fn.result = .I64
		if inst.ret.kind == .Named && inst.ret.info == list_info do l.fn.result = .Obj
		if lab_task_held(inst.ret) do held_result = true
	}
	result_self := !result_tag && lab_result_receiver(inst)
	if ref_option || wrapped_result || held_result || interface_option_result do l.fn.result = .Obj
	if lab_number_type(inst.ret) || lab_char_type(inst.ret) do l.fn.result = .I64
	if l.fn.result == .Void || lab_closure_type(inst.ret) && !lab_result_closed(inst.ret) {
		if gap != nil do gap.reason, gap.detail = "result", type_name(inst.ret)
		return false
	}
	tag_self := result_tag || lab_option_tag_self(inst)
	for t, i in inst.params {
		if gap != nil do gap.param = t
		if tag_self {
			l.locals[f.self_binding] = lab_argument(l, .Bool, false)
			continue
		}
		if i >= offset && lab_unit_param(t) {
			b := f.bindings[i - offset]
			if b == nil || b.boxed || b.is_var || !lab_unit_param(lab_binding_type(l, b)) do return false
			l.locals[b] = lab_argument(l, .I64, false)
			continue
		}
		if lab_number_type(t) {
			b := i < offset ? f.self_binding : f.bindings[i - offset]
			if b == nil || b.boxed || b.is_var || !types_equal(lab_binding_type(l, b), t) do return false
			l.numbers[b] = lab_argument(l, .I64, false)
			// Inside its rule, bare self is the held int. self.value and
			// calls on the wrapper still use the nominal binding.
			if b.held && lab_nominal_int(t) do l.locals[b] = l.numbers[b]
			continue
		}
		if lab_float_word(t) {
			b := i < offset ? f.self_binding : f.bindings[i - offset]
			if b == nil || b.boxed || b.is_var || !types_equal(t, lab_call_type(lab_binding_type(l, b))) do return false
			l.floats[b] = lab_argument(l, .I64, false)
			continue
		}
		if lab_char_type(t) {
			b := i < offset ? f.self_binding : f.bindings[i - offset]
			if b == nil || b.boxed || b.is_var || !lab_char_type(lab_binding_type(l, b)) do return false
			l.chars[b] = lab_argument(l, .I64, false)
			continue
		}
		opaque := lab_json_param(inst, i) && lab_json_opaque(t)
		if opaque || lab_ref_option(t) || lab_interface_param(inst, i) {
			b := i < offset ? f.self_binding : f.bindings[i - offset]
			if b == nil || b.boxed || b.is_var || !types_equal(lab_binding_type(l, b), t) do return false
			if opaque && lab_item_type(t) == nil do return false
			l.locals[b] = lab_argument(l, .Obj, !(opaque && lab_json_box(t)) && !param_borrowed(f, i))
			continue
		}
		if lab_entry_box(inst, i) {
			b := i < offset ? f.self_binding : f.bindings[i - offset]
			if b == nil || b.boxed || b.is_var || !lab_same_aggregate(t, lab_binding_type(l, b)) do return false
			l.locals[b] = lab_argument(l, .Obj, false)
			continue
		}
		kind := lab_kind(t, l.private_owner)
		if lab_keeper_scope(inst, i) do kind = .Obj
		if f.pkg == c.prelude && f.name == "$part" && i == 1 && lab_wrapped_record(t) do kind = .Obj
		if i == 0 && result_self do kind = .Obj
		if kind == .Void do return false
		if i < offset && kind != .Obj && f.default_self == nil && f.owner != option_info &&
		   !lab_text_self(f, t) && !lab_string_wrapper(t) {
			return false
		}
		binding := i < offset ? f.self_binding : f.bindings[i - offset]
		if lab_closure_type(t) && (binding == nil || binding.boxed || binding.is_var ||
		   !types_equal(lab_binding_type(l, binding), t)) {
			return false
		}
		if kind == .Optional {
			if binding == nil || binding.boxed || binding.is_var || !types_equal(lab_binding_type(l, binding), t) do return false
			present := lab_argument(l, .Bool, false)
			value := lab_argument(l, .I64, false)
			l.options[binding] = {present, value}
			continue
		}
		takes := lab_reference(kind) && !param_borrowed(f, i)
		l.locals[binding] = lab_argument(l, kind, takes)
	}
	if gap != nil do gap.param = nil
	// Every owned argument must be bound before the first non-arg op.
	for t, i in inst.params {
		b := i < offset ? f.self_binding : f.bindings[i-offset]
		weak := b in l.move_bindings && (lab_move_slot_type(t) || lab_interface_option(t))
		if !lab_movable_owner(t) && !weak || param_borrowed(f, i) do continue
		id := l.locals[b]
		if at, ok := slice.linear_search(l.owned[:], id); ok {
			if weak {
				slot := lab_join_slot(l, l.fn.code[id].kind)
				lab_add(l, {op = .Store, a = slot, b = id})
				l.locals[b], l.owned[at] = slot, slot
				continue
			}
			slot := lab_db_slot(l, b, id)
			l.locals[b], l.owned[at] = slot, slot
		}
	}
	lab_ir_unasked_prologue(l, inst)
	if lab_callers_place(f) {
		// Save before any callee can overwrite the thread's sl_where.
		append(&l.fn.calls, Lab_Call{instance = "fn_caller_save", symbol = "fn_caller_save", result = .I64})
		l.caller = lab_invoke(l, {op = .Call, kind = .I64, a = 0, line = int(f.decl.pos.line)})
		l.caller_checks = true
	}
	lab_cover_enter(l, inst)
	if result_tag {
		present := l.locals[f.self_binding]
		if f.name == "isErr" || f.name == "err" do present = lab_not(l, present)
		lab_add(l, {op = .Return, a = present})
	} else if sql || lab_sql_constraints(f) {
		if !lab_sql_query(l, inst) do return false
	} else if l.private_owner != nil && f.owner.name == "Cancel" && f.name == "run" {
		if !lab_cancel_run(l, inst) do return false
	} else if task_wait {
		if !lab_task_wait(l, inst) do return false
	} else {
		falls, valid := lab_sequence(l, f.decl.body, nil, false)
		if !valid || falls && !lab_return(l, nil) do return false
	}
	l.fn.records = lab_records(inst, l.fn.params[:], l.fn.result)
	if !lab_complete(l) {
		if gap != nil do gap.reason = "frame limit"
		return false
	}
	if lab_callers_place(f) && !lab_caller_safe(l) do return false
	l.fn.name = aprintf("lab_%s", inst.name)
	// A fixture for a test is its body, which the runner starts as a task of its own: see lab_ir_fixture_use.
	if lab_parked_fixture(f) do l.fn.name = aprintf("lab_%s_setup", inst.name)
	else {
		l.fn.display = lab_display_name(f)
		if l.fn.display == "" do l.fn.frame = lab_frame_name(f)
	}
	lab_cover_named(l, inst)
	return lab_ir_lowered(l)
}

// Cold edges are ordinary instructions, so emitters don't infer cleanup
// from types or need to know which parameters the caller merely lent.
lab_complete :: proc(l: ^Lab_Lowering) -> bool {
	if len(l.slot_reads) != 0 do lab_lend_slots(l)
	// A deferred call can add an exit of its own.
	for from := 0; from < len(l.exits); do from = lab_exit_tails(l, from)
	if len(l.slot_reads) != 0 do lab_compact_slots(l)
	return len(l.fn.code) + len(l.fn.params) <= LAB_VERIFY_LIMIT
}

// What an exit still owns is a stack, released from the top. Exits with the
// same bottom share the code that releases it: one node per owner above it.
Lab_Tail :: struct {
	id: int, // released here; -1 for nothing
	parent, child, sibling: int, // -1 for none
	newest: int, // the highest child id, to see at once that a later one is new
	exits: int, // the first exit that has only this node's stack left
}

// Add the exits from this one on to the tree, then write it out. Every path
// into a node comes before it, so a tail is only ever joined going forward.
lab_exit_tails :: proc(l: ^Lab_Lowering, from: int) -> int {
	clear(&l.tails)
	to := len(l.exits)
	roots, last := -1, -1
	for i in from ..< to {
		exit := &l.exits[i]
		node := -1
		if last >= 0 && l.exits[i-1].owned == exit.owned && l.exits[i-1].returning == exit.returning {
			node = last
		} else {
			for node = roots; node >= 0 && l.tails[node].id != exit.returning; do node = l.tails[node].sibling
			if node < 0 {
				node = len(l.tails)
				append(&l.tails, Lab_Tail{id = exit.returning, parent = -1, child = -1, sibling = roots, newest = -1, exits = -1})
				roots = node
			}
			for id in l.exit_ids[exit.owned[0]:exit.owned[1]] do node = lab_tail_above(l, node, id)
		}
		last = node
		// Deferred calls run between the temporaries and the locals.
		if exit.defers[0] == exit.defers[1] && l.sql_rows.id == 0 {
			for id in l.exit_ids[exit.temps[0]:exit.temps[1]] do node = lab_tail_above(l, node, id)
			exit.temps = {}
		}
		exit.next = l.tails[node].exits
		l.tails[node].exits = i
	}
	for node := roots; node >= 0; node = l.tails[node].sibling {
		lab_write_tail(l, node)
		lab_add(l, {op = .Unwind})
	}
	return to
}

lab_tail_above :: proc(l: ^Lab_Lowering, parent, id: int) -> int {
	// The query's rows go before any deferred call: see lab_write_tail.
	if id < 0 || id == l.sql_rows.id && id != 0 do return parent
	if id <= l.tails[parent].newest {
		for n := l.tails[parent].child; n >= 0; n = l.tails[n].sibling do if l.tails[n].id == id do return n
	}
	n := len(l.tails)
	append(&l.tails, Lab_Tail{id = id, parent = parent, child = -1, sibling = l.tails[parent].child, newest = -1, exits = -1})
	l.tails[parent].child = n
	l.tails[parent].newest = max(l.tails[parent].newest, id)
	return n
}

// Everything that ends here, then the release. Falls through to the parent.
lab_write_tail :: proc(l: ^Lab_Lowering, node: int) {
	// Each piece but the last jumps here. Chain those jumps by their target.
	jumps, fell := -1, false
	piece :: proc(l: ^Lab_Lowering, jumps: ^int, fell: ^bool) {
		if fell^ do jumps^ = lab_add(l, {op = .Jump, target = jumps^})
		fell^ = true
	}
	for n := l.tails[node].child; n >= 0; n = l.tails[n].sibling {
		piece(l, &jumps, &fell)
		lab_write_tail(l, n)
	}
	for i := l.tails[node].exits; i >= 0; i = l.exits[i].next {
		exit := l.exits[i]
		op := l.fn.code[exit.at]
		rows := l.sql_rows.id
		if rows != 0 {
			if _, found := slice.linear_search(l.exit_ids[exit.owned[0]:exit.owned[1]], rows); !found do rows = 0
		}
		panics := op.op != .Guard && op.op != .Byte_At
		if !panics && rows == 0 && exit.temps[0] == exit.temps[1] && exit.defers[0] == exit.defers[1] do continue
		piece(l, &jumps, &fell)
		l.fn.code[exit.at].target = len(l.fn.code)
		if panics do lab_add(l, {op = .Panic, line = op.line, a = exit.at})
		lab_release(l, l.exit_ids[exit.temps[0]:exit.temps[1]])
		if rows != 0 do lab_add(l, {op = .Release, a = rows})
		for j := exit.defers[1]-1; j >= exit.defers[0]; j -= 1 do lab_invoke(l, l.exit_defers[j])
	}
	here := len(l.fn.code)
	for jumps >= 0 {
		next := l.fn.code[jumps].target
		l.fn.code[jumps].target = here
		jumps = next
	}
	for i := l.tails[node].exits; i >= 0; i = l.exits[i].next {
		if l.fn.code[l.exits[i].at].target <= 0 do l.fn.code[l.exits[i].at].target = here
	}
	tail := l.tails[node]
	if tail.parent >= 0 do lab_release(l, {tail.id})
	else if tail.id >= 0 do lab_add(l, {op = .Release, a = tail.id}) // the returned value
}

// A reference retained only to be given to a call that takes it, and then
// released, as when an owned argument becomes an option's payload, is given
// away instead: the call takes the reference the release would have
// dropped, as the ordinary C moves a last read. Only when nothing else
// anywhere names the value, so nothing can read it after the call, and
// nothing between the retain and the release branches or is branched to.
// Both become unused constants, so no value is renumbered.
lab_hand_over :: proc(f: ^Lab_Function) {
	code := f.code[:]
	n := len(code)
	if n == 0 || n > 1 << 16 do return
	mentions := make([]int, n, context.temp_allocator)
	targeted := make([]bool, n + 1, context.temp_allocator)
	retains := 0
	for op in code {
		// An operation that may read a or b as a value counts as naming it.
		// Counting one that doesn't only keeps a reference as it was.
		#partial switch op.op {
		case .Arg, .Const, .Literal, .Call, .Defer_Push, .Defer_Call, .Jump, .Loop, .Guard, .Unwind, .None:
		case: if op.a >= 0 && op.a < n do mentions[op.a] += 1
		}
		#partial switch op.op {
		case .Retain, .Release, .Arg, .Const, .Literal, .Call, .Defer_Push, .Defer_Call, .Return, .Jump, .Loop,
		     .When, .Unless, .Guard, .Load, .Payload, .Unwind, .Some, .None:
		case: if op.b >= 0 && op.b < n do mentions[op.b] += 1
		}
		if op.target > 0 && op.target <= n do targeted[op.target] = true
		if op.op == .Retain do retains += 1
	}
	if retains == 0 do return
	for c in f.calls do for id in c.args do if id >= 0 && id < n do mentions[id] += 1
	for r in 0 ..< n {
		if code[r].op != .Retain do continue
		x := code[r].a
		// The retain, the call and the release.
		if x < 0 || x >= n || mentions[x] != 3 do continue
		taker, release := -1, -1
		for pc in r + 1 ..< n {
			op := code[pc]
			if targeted[pc] || op.target != 0 do break
			#partial switch op.op {
			case .When, .Unless, .Jump, .Loop, .Guard, .Unwind, .Return, .Some, .None, .Panic, .Defer_Push, .Defer_Call:
			case .Release:
				if op.a != x do continue
				if taker >= 0 do release = pc
			case .Call:
				if taker >= 0 do continue
				call := &f.calls[op.a]
				for id, i in call.args do if id == x && i < len(call.takes) && call.takes[i] && slice.count(call.args, x) == 1 do taker = pc
				continue
			case:
				continue
			}
			break
		}
		if taker < 0 || release < 0 do continue
		code[r] = {op = .Const, kind = .I64, line = code[r].line}
		code[release] = {op = .Const, kind = .I64, line = code[release].line}
		mentions[x] = 0
	}
}

lab_argument :: proc(l: ^Lab_Lowering, kind: Lab_Kind, takes: bool) -> int {
	id := lab_add(l, {op = .Arg, kind = kind, a = len(l.fn.params)})
	append(&l.fn.params, kind)
	append(&l.fn.takes, takes)
	if takes do append(&l.owned, id)
	return id
}

// A mutable int (also bool and string in builds) read by a defer lives in a
// counted cell from its declaration, so the cleanup observes its exit value.
lab_scan_defer_vars :: proc(l: ^Lab_Lowering, block: ^Block) {
	if block == nil do return
	for s in block.stmts {
		#partial switch v in s.v {
		case Defer_Stmt:
			reads := lab_defer_reads(&Block{stmts = {s}})
			for read in reads {
				local, ok := read.res.(Res_Local)
				if !ok || local.binding == nil || !local.binding.is_var || local.binding.boxed do continue
				t := lab_binding_type(l, local.binding)
				if lab_kind(t) == .I64 && !lab_number_type(t) && !lab_duration(t) && !lab_char_type(t) ||
				   (types_equal(t, t_bool) || types_equal(t, t_string) || lab_word_number(t) || lab_string_wrapper(t) || lab_deferred_ref(t) ||
				                            lab_option_type(t) || lab_ref_option(t)) {
					l.defer_vars[local.binding] = true
				}
			}
		case While_Stmt: lab_scan_defer_vars(l, v.body)
		case For_Stmt: lab_scan_defer_vars(l, v.body)
		case Scope_Stmt: lab_scan_defer_vars(l, v.body)
		case Let_Stmt:
			lab_scan_defer_expr(l, v.value)
			if v.otherwise != nil do lab_scan_defer_vars(l, v.otherwise)
		case Assign_Stmt: lab_scan_defer_expr(l, v.value)
		case Expr_Stmt: lab_scan_defer_expr(l, v.expr)
		case Return_Stmt: lab_scan_defer_expr(l, v.value)
		case Assert_Stmt: lab_scan_defer_expr(l, v.cond)
		}
	}
}

lab_scan_defer_expr :: proc(l: ^Lab_Lowering, e: ^Expr) {
	if e == nil do return
	#partial switch v in e.v {
	case Block_Expr: lab_scan_defer_vars(l, v.block)
	case If_Expr:
		lab_scan_defer_expr(l, v.cond)
		for clause in if_clauses(v) do lab_scan_defer_expr(l, clause.value)
		lab_scan_defer_vars(l, v.then)
		lab_scan_defer_expr(l, v.otherwise)
	case Match_Expr:
		lab_scan_defer_expr(l, v.subject)
		for arm in v.arms {
			lab_scan_defer_expr(l, arm.guard)
			lab_scan_defer_expr(l, arm.body)
		}
	case Binary:
		lab_scan_defer_expr(l, v.left)
		lab_scan_defer_expr(l, v.right)
	case Unary: lab_scan_defer_expr(l, v.value)
	case Try_Expr: lab_scan_defer_expr(l, v.value)
	case With_Expr: lab_scan_defer_expr(l, v.base)
	case Call:
		lab_scan_defer_expr(l, v.callee)
		for arg in v.args do lab_scan_defer_expr(l, arg.value)
		lab_scan_defer_expr(l, call_trailing(v))
	}
}


// `$asSame<A, B>(x)` where A and B differ, which a check before it makes unreachable, as `$readJsonSpelledMap`'s for a key that
// isn't a string: it panics.
lab_same_panic_call :: proc(e: ^Expr, res: Res_Call) -> bool {
	return res.f.library == "prelude" && res.f.owner == nil && res.f.name == "$asSame" &&
	       len(res.slots) == 1 && res.slots[0] != nil && len(res.to) == 2
}

lab_same_panic :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call, kind: Lab_Kind, t: ^Type) -> (result: int, success: bool) {
	arg := res.slots[0]
	_ = lab_expr(l, arg) or_return
	lab_end_expr(l)
	inst := gf.emitting
	from_t, to_t := subst(res.to[0], inst.from, inst.to), subst(res.to[1], inst.from, inst.to)
	msg := aprintf("`%s` isn't `%s`", type_name(from_t), type_name(to_t))
	name := aprintf("fn_same_panic_%s_%d", gf.fc.name, len(l.fn.calls))
	l.same_panics[name] = msg
	call := Lab_Call{instance = name, symbol = name, result = kind}
	if kind == .Obj do call.records = slice.clone([]string{lab_record_key(t)})
	append(&l.fn.calls, call)
	return lab_invoke(l, {op = .Call, kind = kind, a = len(l.fn.calls) - 1, line = int(e.pos.line)}), true
}

lab_scalar_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && (t.kind == .Prim && (t.prim == .Int || t.prim == .Bool) || t.kind == .Var && t.literal == .Int)
}
