package lab

import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import opt ".."

// Makes a module that fails smaller, for as long as it still fails or until the time is up: it leaves functions, instructions and parameters out, and takes
// easier values for others.
//
// A function that's left out is one outside the module from then on, which its name says enough of (world.odin).

// Is asked of each try whether it fails too. It has to say no to one that isn't valid, or that does something undefined. What it puts in `context.allocator`
// is gone after that.
Still_Fails :: struct {
	ask:  proc(data: rawptr, module: ^opt.Lab_Module) -> bool,
	data: rawptr,
}

smaller :: proc(module: ^opt.Lab_Module, fails: Still_Fails, most: time.Duration, arena: ^opt.Arena) -> opt.Lab_Module {
	s := Smaller{fails = fails, start = time.tick_now(), most = most}
	defer {
		opt.arena_clear(&s.memory)
		opt.arena_clear(&s.other)
		opt.arena_clear(&s.trial)
		opt.arena_clear(&s.names)
	}
	context.allocator = opt.arena_allocator(&s.trial)
	bodies := make([]Body, len(module.functions))
	for &f, i in module.functions do bodies[i] = body_of(&f)
	keep(&s, bodies)

	functions(&s)
	for better := true; better && !is_late(&s); {
		better = false
		for f in 0 ..< len(s.now) {
			if runs(&s, f) do better = true
			if one_by_one(&s, f) do better = true
			if constants(&s, f) do better = true
			if values(&s, f) do better = true
		}
		if parameters(&s) do better = true
		if functions(&s) do better = true
	}
	return finished(&s, arena)
}

@(private = "file")
Body :: struct {
	sig:  opt.Lab_Sig,
	code: []opt.Lab_Inst,
	args: [][]u16, // of each call, which has none itself then
}

@(private = "file")
Smaller :: struct {
	fails:  Still_Fails,
	start:  time.Tick,
	most:   time.Duration,
	now:    []Body, // the smallest that fails so far
	memory: opt.Arena, // where that is
	other:  opt.Arena, // and where the next one goes
	trial:  opt.Arena, // what one try takes, which is `context.allocator`. Each try is a procedure that leaves this empty
	names:  opt.Arena, // names and signatures that it makes, for as long as this is
}

@(private = "file")
body_of :: proc(f: ^opt.Lab_Fn) -> Body {
	body := Body{f.sig, slice.clone(f.code), make([][]u16, len(f.code))}
	for &ins, i in body.code {
		if ins.callee == nil || ins.callee.count == 0 do continue
		body.args[i] = slice.clone(f.code[i].args[:ins.callee.count])
		ins.args, ins.few = nil, {}
	}
	return body
}

// Whether they're the same as they are in memory. So a text that's somewhere else is another, whatever it says.
@(private = "file")
is_same :: proc(a, b: ^Body) -> bool {
	if len(a.code) != len(b.code) || mem.compare(slice.to_bytes(a.code), slice.to_bytes(b.code)) != 0 do return false
	for with, i in a.args do if !slice.equal(with, b.args[i]) do return false
	return true
}

@(private = "file")
module_of :: proc(bodies: []Body, arena: ^opt.Arena) -> opt.Lab_Module {
	functions := opt.arena_make(arena, opt.Lab_Fn, len(bodies))
	for &body, b in bodies {
		code := opt.arena_make(arena, opt.Lab_Inst, len(body.code))
		copy(code, body.code)
		for &ins, i in code do give(&ins, body.args[i], arena)
		functions[b] = {sig = body.sig, code = code}
	}
	return {version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = functions}
}

// Everything it has, in memory that stays.
@(private = "file")
finished :: proc(s: ^Smaller, arena: ^opt.Arena) -> opt.Lab_Module {
	for &body in s.now {
		body.sig.name = opt.arena_text(arena, string(body.sig.name))
		for &ins in body.code {
			if ins.callee != nil {
				sig := opt.arena_new(arena, opt.Lab_Sig)
				sig^ = ins.callee^
				if sig.name != nil do sig.name = opt.arena_text(arena, string(sig.name))
				ins.callee = sig
			}
			for &text in ins.text do if text != nil do text = opt.arena_text(arena, string(text))
		}
	}
	return module_of(s.now, arena)
}

// Each value that an instruction takes, where it says so.
@(private = "file")
taken_by :: proc(ins: ^opt.Lab_Inst, args: []u16, result: opt.Lab_Kind) -> (all: [dynamic; opt.LAB_MAX_PARAMS + 1]^u16) {
	#partial switch ins.op {
	case .Arg, .Const, .Literal, .Symbol, .Text, .Room, .Loop, .Jump, .Guard, .Defer_Push, .None, .Unwind, .Trap:
	case .Slot, .Load, .When, .Unless, .Some, .Payload, .Read, .At, .Extend, .Convert: append(&all, &ins.a)
	case .Return: if result != .Void do append(&all, &ins.a)
	case .Call, .Call_Ptr, .Byte_At, .Panic:
		if ins.op == .Call_Ptr do append(&all, &ins.a)
		for &id, i in args do if ins.callee.params[i] != .Addr do append(&all, &id)
	case:
		if ins.op == .Cas do append(&all, &ins.few[1])
		append(&all, &ins.a, &ins.b)
	}
	return
}

@(private = "file")
Opcodes :: bit_set[opt.Lab_Opcode]
@(private = "file")
GOES :: Opcodes{.Add, .Sub, .Mul, .When, .Unless, .Guard, .Byte_At, .Jump} // these have a target
@(private = "file")
LAST :: Opcodes{.Return, .Pair, .Some, .None, .Unwind}
@(private = "file")
TAKES_TWO :: Opcodes {
	.Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Add, .Sub, .Mul, .And, .Or, .Xor, .Shl, .Shr, .Sar, .Wmul, .Div, .Udiv, .Rem, .Urem, .Ult, .Ule, .Offset, .Extend, .At,
}

// What becomes of an instruction. The last one of a way always stays.
@(private = "file")
Done :: enum u8 {
	Keep,
	Drop, // it isn't done. What it made is 0 where that's still wanted, or the shared memory's address
	One, // the same, but 1
	Left, // what it made is what `a` is
	Right, // or `b`
	Always, // a branch is always taken
	Cut, // the function returns there
}

@(private = "file")
easy_constant :: proc(kind: opt.Lab_Kind, value: i64) -> opt.Lab_Inst {
	if kind == .Obj do return {op = .Symbol, kind = .Obj, text = {SHARED_NAME, nil}}
	return {op = .Const, kind = kind, value = value}
}

// Which instructions there's still a way to.
@(private = "file")
reached_after :: proc(from: ^Body, todo: []Done) -> []bool {
	go :: proc(reached: []bool, next: ^[dynamic]int, i: int) {
		if i >= len(reached) || reached[i] do return
		reached[i] = true
		append(next, i)
	}
	reached := make([]bool, len(from.code))
	next := make([dynamic]int)
	go(reached, &next, 0)
	for len(next) > 0 {
		i := pop(&next)
		op := from.code[i].op
		if todo[i] == .Cut do continue
		if op in GOES && (todo[i] == .Keep || todo[i] == .Always) do go(reached, &next, int(from.code[i].target))
		if todo[i] != .Always && op not_in LAST && !(op == .Jump && todo[i] == .Keep) do go(reached, &next, i + 1)
	}
	return reached
}

// What takes the place of each value. False if it can't.
@(private = "file")
instead_of :: proc(from: ^Body, todo: []Done) -> (is: []u16, can: bool) {
	is = make([]u16, len(from.code))
	for &ins, i in from.code {
		is[i] = u16(i)
		if todo[i] != .Left && todo[i] != .Right do continue
		other := todo[i] == .Left ? ins.a : ins.b
		if int(other) >= i || from.code[other].kind != ins.kind do return
		is[i] = is[other]
	}
	return is, true
}

// The function with that done, and without what isn't reached any more. False if it can't be.
@(private = "file")
applied :: proc(from: ^Body, todo: []Done) -> (to: Body, can: bool) {
	n, result := len(from.code), from.sig.result
	is := instead_of(from, todo) or_return
	reached, used := reached_after(from, todo), make([]bool, n)
	for &ins, i in from.code {
		if !reached[i] || todo[i] != .Keep do continue
		all := taken_by(&ins, from.args[i], result)
		for id in all[:] do used[is[id^]] = true
	}

	add :: proc(to: ^[dynamic]opt.Lab_Inst, args: ^[dynamic][]u16, ins: opt.Lab_Inst, with: []u16 = nil) -> u16 {
		append(to, ins)
		append(args, with)
		return u16(len(to) - 1)
	}
	code, args := make([dynamic]opt.Lab_Inst, 0, n + 2), make([dynamic][]u16, 0, n + 2)
	at, now := make([]u16, n), make([]u16, n) // where each goes, and what it made there
	for ins, i in from.code {
		at[i] = u16(len(code))
		if !reached[i] do continue
		switch {
		case todo[i] == .Cut:
			back := opt.Lab_Inst{op = .Return}
			if opt.two_words(result) {
				back.op, back.a = .Pair, add(&code, &args, easy_constant(.I64, 0))
				back.b = back.a
			} else if result != .Void do back.a = add(&code, &args, easy_constant(result == .F64 ? .I64 : result, 0))
			add(&code, &args, back)
		case todo[i] == .Always: add(&code, &args, {op = .Jump, target = ins.target})
		case todo[i] == .Keep:
			moved, with := ins, slice.clone(from.args[i])
			all := taken_by(&moved, with, result)
			for id in all[:] do id^ = now[is[id^]]
			now[i] = add(&code, &args, moved, with)
		case used[i] && ins.kind != .Void:
			if ins.kind == .Slot do return
			now[i] = add(&code, &args, easy_constant(ins.kind, i64(todo[i] == .One)))
		}
	}
	if len(code) == 0 do return
	for &ins in code do if ins.op in GOES do ins.target = at[ins.target]
	return {from.sig, code[:], args[:]}, true
}

// The function with another instruction, before the one that's at `at`.
@(private = "file")
inserted :: proc(from: ^Body, at: int, new: opt.Lab_Inst) -> Body {
	to := Body{from.sig, make([]opt.Lab_Inst, len(from.code) + 1), make([][]u16, len(from.code) + 1)}
	to.code[at] = new
	for &ins, i in from.code {
		moved, with := ins, slice.clone(from.args[i])
		all := taken_by(&moved, with, from.sig.result)
		for id in all[:] do if int(id^) >= at do id^ += 1
		if moved.op in GOES && int(moved.target) >= at do moved.target += 1
		now := i < at ? i : i + 1
		to.code[now], to.args[now] = moved, with
	}
	return to
}

@(private = "file")
is_late :: proc(s: ^Smaller) -> bool {
	return time.tick_since(s.start) >= s.most
}

// Takes them if they still fail.
@(private = "file")
take_all :: proc(s: ^Smaller, bodies: []Body) -> bool {
	if is_late(s) do return false
	module := module_of(bodies, &s.trial)
	if !s.fails.ask(s.fails.data, &module) do return false
	keep(s, bodies)
	return true
}

@(private = "file")
keep :: proc(s: ^Smaller, bodies: []Body) {
	now := opt.arena_make(&s.other, Body, len(bodies))
	for &body, b in bodies {
		now[b] = {body.sig, opt.arena_make(&s.other, opt.Lab_Inst, len(body.code)), opt.arena_make(&s.other, []u16, len(body.args))}
		copy(now[b].code, body.code)
		for with, i in body.args {
			now[b].args[i] = opt.arena_make(&s.other, u16, len(with))
			copy(now[b].args[i], with)
		}
	}
	s.now = now
	s.memory, s.other = s.other, s.memory
	opt.arena_empty(&s.other)
}

// Takes one of them if it still fails with that.
@(private = "file")
take :: proc(s: ^Smaller, f: int, body: Body) -> bool {
	bodies := slice.clone(s.now)
	bodies[f] = body
	return take_all(s, bodies)
}

// The same with this done to the instructions from one to another, where it can be.
@(private = "file")
take_done :: proc(s: ^Smaller, f, from, to: int, what: Done) -> bool {
	defer opt.arena_empty(&s.trial)
	todo := make([]Done, len(s.now[f].code))
	for &ins, i in s.now[f].code[from:to] do if ins.op not_in LAST && (ins.op != .Arg || what != .Drop) do todo[from + i] = what
	body := applied(&s.now[f], todo) or_return
	return !is_same(&body, &s.now[f]) && take(s, f, body)
}

// Leaves functions out, first many at once.
@(private = "file")
functions :: proc(s: ^Smaller) -> (better: bool) {
	without :: proc(s: ^Smaller, from, to: int) -> bool {
		defer opt.arena_empty(&s.trial)
		return take_all(s, slice.concatenate([][]Body{s.now[:from], s.now[to:]}))
	}
	for size := len(s.now) / 2; size > 0; size /= 2 {
		for from := 0; from < len(s.now) && size < len(s.now); { // something has to be left
			if without(s, from, min(from + size, len(s.now))) do better = true
			else do from += size
		}
	}
	return
}

// Leaves out a run of instructions at once, first long ones.
@(private = "file")
runs :: proc(s: ^Smaller, f: int) -> (better: bool) {
	for size := len(s.now[f].code) / 2; size > 1; size /= 2 {
		for from := 0; from < len(s.now[f].code) && !is_late(s); from += size {
			n := len(s.now[f].code)
			if size * 32 >= n && s.now[f].code[from].op not_in LAST && take_done(s, f, from, from + 1, .Cut) {
				better = true
				break
			}
			if take_done(s, f, from, min(n, from + size), .Drop) do better = true
		}
	}
	return
}

@(private = "file")
one_by_one :: proc(s: ^Smaller, f: int) -> (better: bool) {
	// From the end, as what's there keeps what's before it in use.
	for i := len(s.now[f].code) - 1; i >= 0 && !is_late(s); i -= 1 {
		if i >= len(s.now[f].code) do continue
		ins := s.now[f].code[i]
		if ins.op in LAST do continue
		makes := ins.kind != .Void && ins.kind != .Slot && ins.op != .Arg && ins.op != .Const
		ways: [dynamic; 6]Done
		if ins.op != .Arg do append(&ways, Done.Drop)
		if ins.op == .When || ins.op == .Unless do append(&ways, Done.Always)
		if makes && ins.op in TAKES_TWO do append(&ways, Done.Left, Done.Right)
		if makes && ins.kind != .Obj do append(&ways, Done.One)
		append(&ways, Done.Cut) // a call that's cut off after isn't the same as one that's left out
		for way in ways[:] do if take_done(s, f, i, i + 1, way) {
			better = true
			break
		}
	}
	return
}

// A constant for a parameter, which then can be left out.
@(private = "file")
constants :: proc(s: ^Smaller, f: int) -> (better: bool) {
	instead :: proc(s: ^Smaller, f, param, first: int) -> bool {
		defer opt.arena_empty(&s.trial)
		body := inserted(&s.now[f], first, easy_constant(s.now[f].code[param].kind, 0))
		uses := false
		for &ins, i in body.code {
			all := taken_by(&ins, body.args[i], body.sig.result)
			for id in all[:] do if int(id^) == param do id^, uses = u16(first), true
		}
		return uses && take(s, f, body)
	}
	first := 0
	for first < len(s.now[f].code) && s.now[f].code[first].op == .Arg do first += 1
	for param in 0 ..< first do if instead(s, f, param, first) do better = true
	return
}

// Easier numbers, and wider or plainer operations.
@(private = "file")
values :: proc(s: ^Smaller, f: int) -> (better: bool) {
	@(static, rodata)
	EASIER := [?]i64{0, 1, -1, 2, 3, 5, 8, 63, 255, 256, i64(max(i32)), i64(max(i32)) + 1, i64(max(u32)), max(i64), min(i64)}
	instead :: proc(s: ^Smaller, f, i: int, ins: opt.Lab_Inst) -> bool {
		defer opt.arena_empty(&s.trial)
		body := Body{s.now[f].sig, slice.clone(s.now[f].code), s.now[f].args}
		body.code[i] = ins
		return take(s, f, body)
	}
	with_value :: proc(s: ^Smaller, f, i: int, value: i64) -> bool {
		ins := s.now[f].code[i]
		ins.value = value
		return instead(s, f, i, ins)
	}
	for i := 0; i < len(s.now[f].code) && !is_late(s); i += 1 {
		was := s.now[f].code[i]
		#partial switch was.op {
		case .Const:
			if was.kind != .I64 do break
			for n in EASIER {
				if n == was.value do break
				if with_value(s, f, i, n) {
					better = true
					break
				}
			}
		case .Read, .Write: if was.value != 0 && with_value(s, f, i, 0) do better = true
		case .Offset: if was.value != 1 && with_value(s, f, i, 1) do better = true
		}
		if opt.low_bytes_made(&was) != 0 {
			ins := s.now[f].code[i]
			ins.few[0] = 0
			if instead(s, f, i, ins) do better = true
		}
	}
	return
}

// Functions with a parameter less, their own and those outside. What a function has is in its name.
@(private = "file")
parameters :: proc(s: ^Smaller) -> (better: bool) {
	lasting := opt.arena_allocator(&s.names)
	all := make([dynamic]string, lasting)
	for &body in s.now {
		append(&all, string(body.sig.name))
		for &ins in body.code do if ins.op == .Call && ins.callee != nil do append(&all, string(ins.callee.name))
	}
	slice.sort(all[:])
	for &name in slice.unique(all[:]) {
		is := read_name(name) or_continue
		for i := len(is.params) - 1; i >= 0 && !is_late(s); i -= 1 {
			from := int(uintptr(raw_data(is.params)) - uintptr(raw_data(name)))
			params := len(is.params) == 1 ? "0" : strings.concatenate({is.params[:i], is.params[i + 1:]}, lasting)
			shorter := strings.concatenate({name[:from], params, name[from + len(is.params):]}, lasting)
			less := read_name(shorter) or_continue
			if len(less.params) + 1 != len(is.params) || !take_without(s, name, shorter, i) do continue
			better = true
			name, is = shorter, less
		}
	}
	return
}

// Everybody has it called `shorter` and without that parameter.
@(private = "file")
take_without :: proc(s: ^Smaller, name, shorter: string, param: int) -> bool {
	fewer :: proc(sig: opt.Lab_Sig, name: cstring, param: int) -> opt.Lab_Sig {
		sig := sig
		sig.name = name
		copy(sig.params[param:], sig.params[param + 1:])
		sig.count -= 1
		return sig
	}
	defer opt.arena_empty(&s.trial)
	text := opt.arena_text(&s.names, shorter)
	bodies := slice.clone(s.now)
	for &body in bodies {
		if string(body.sig.name) == name {
			body = without_own(body, param) or_return
			body.sig = fewer(body.sig, text, param)
		} else do body = {body.sig, slice.clone(body.code), slice.clone(body.args)}
		for &ins, i in body.code {
			if ins.op != .Call || ins.callee == nil || string(ins.callee.name) != name do continue
			sig := opt.arena_new(&s.names, opt.Lab_Sig)
			sig^ = fewer(ins.callee^, text, param)
			ins.callee = sig
			body.args[i] = slice.concatenate([][]u16{body.args[i][:param], body.args[i][param + 1:]})
		}
	}
	return take_all(s, bodies)
}

// A function that doesn't take that parameter.
@(private = "file")
without_own :: proc(from: Body, param: int) -> (to: Body, can: bool) {
	from := from
	to = {from.sig, slice.clone(from.code), slice.clone(from.args)}
	at := -1
	for &ins, i in from.code do if ins.op == .Arg && int(ins.a) == param do at = i
	if at >= 0 {
		todo := make([]Done, len(from.code))
		todo[at] = .Drop
		to = applied(&from, todo) or_return
		// A constant can't be among the parameters, so it only goes where nothing uses it.
		if len(to.code) == len(from.code) do return
	}
	for &ins in to.code do if ins.op == .Arg && int(ins.a) > param do ins.a -= 1
	return to, true
}
