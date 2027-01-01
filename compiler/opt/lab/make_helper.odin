#+private
package lab

import opt ".."

// The functions of a random module that aren't random: those that the compiler has in most modules, as src/backend_lab_ir_resolve.odin and
// backend_lab_glue.odin make them.

@(private = "file")
Written :: struct {
	arena: ^opt.Arena,
	code:  [dynamic]opt.Lab_Inst,
}

@(private = "file")
say :: proc(w: ^Written, op: opt.Lab_Opcode, kind: opt.Lab_Kind = .Void, a: Value = 0, b: Value = 0, value: i64 = 0, width: u16 = 0) -> Value {
	append(&w.code, opt.Lab_Inst{op = op, kind = kind, a = a, b = b, value = value, few = {0 = width}})
	return Value(len(w.code) - 1)
}

@(private = "file")
say_number :: proc(w: ^Written, n: i64) -> Value {
	return say(w, .Const, .I64, value = n)
}

@(private = "file")
say_call :: proc(w: ^Written, name: cstring, gives: opt.Lab_Kind, with: ..Value) -> Value {
	sig := opt.arena_new(w.arena, opt.Lab_Sig)
	sig^ = {name = name, result = gives, count = u8(len(with))}
	args := opt.arena_make(w.arena, u16, len(with))
	for it, i in with do sig.params[i], args[i] = w.code[it].kind, it
	id := say(w, .Call, opt.two_words(gives) ? .I64 : gives)
	w.code[id].callee, w.code[id].args = sig, raw_data(args)
	return id
}

// Goes on somewhere else unless a word is this number.
@(private = "file")
say_unless :: proc(w: ^Written, it: Value, is: i64) -> Value {
	return say(w, .Unless, .Void, say(w, .Eq, .Bool, it, say_number(w, is)))
}

// What goes on here.
@(private = "file")
land :: proc(w: ^Written, from: ..Value) {
	for one in from do w.code[one].target = u16(len(w.code))
}

@(private = "file")
done :: proc(w: ^Written, sig: opt.Lab_Sig) -> opt.Lab_Fn {
	code := opt.arena_make(w.arena, opt.Lab_Inst, len(w.code))
	copy(code, w.code[:])
	clear(&w.code)
	return {sig = sig, code = code}
}

// The helpers that a module has of its own. One that it hasn't is outside of it: see `world_known`.
add_helpers :: proc(functions: ^[dynamic]opt.Lab_Fn, rnd: ^Random, arena: ^opt.Arena) {
	w := Written{arena = arena}
	often :: proc(rnd: ^Random) -> bool {return below(rnd, 100) < 60}
	debug := one_in(rnd, 4)
	for release in ([2]bool{false, true}) do if often(rnd) do append(functions, count_helper(&w, release, debug))
	for name in ([?]cstring{"lab_ref_get_obj", "lab_ref_get_str", "lab_ref_cast", "lab_ref_some_obj", "lab_ref_some_str"}) {
		if !often(rnd) do continue
		it := say(&w, .Arg, .I64)
		if name != "lab_ref_some_obj" && name != "lab_ref_some_str" do say_call(&w, "lab_retain", .Void, it)
		say(&w, .Return, .Void, it)
		append(functions, done(&w, {name = name, result = .I64, count = 1, params = {0 = .I64}}))
	}
	if often(rnd) do append(functions, unique_helper(&w))
	if often(rnd) do append(functions, unwound_helper(&w))
	for rest in ([2]bool{false, true}) do if often(rnd) do append(functions, division_helper(&w, rest))
}

// Counts an object one more or one less. With `debug` the runtime does all of it.
@(private = "file")
count_helper :: proc(w: ^Written, release, debug: bool) -> opt.Lab_Fn {
	it := say(w, .Arg, .Obj)
	none := say(w, .Const, .Obj)
	empty := say(w, .When, .Void, say(w, .Eq, .Bool, it, none))
	last, counted := empty, empty
	if !debug {
		flags := say(w, .Read, .I64, it, 0, 4, 2)
		slow := say_unless(w, flags, 0)
		count := say(w, .Read, .I64, it, 0, 0, 4)
		one := say_number(w, 1)
		now := say(w, .Offset, .I64, count, one, release ? -1 : 1)
		say(w, .Write, .Void, it, now, 0, 4)
		if release {
			last = say_unless(w, count, 1)
			say_call(w, "sl_free", .Void, it)
		}
		counted = say(w, .Jump)
		land(w, slow)
	}
	say_call(w, release ? "sl_release_slow" : "sl_retain_slow", .Void, it)
	land(w, empty, last, counted)
	say(w, .Return)
	return done(w, {name = release ? "lab_release" : "lab_retain", count = 1, params = {0 = .Obj}})
}

// Whether nobody else has an object.
@(private = "file")
unique_helper :: proc(w: ^Written) -> opt.Lab_Fn {
	it := say(w, .Arg, .Obj)
	shared := say_unless(w, say(w, .Read, .I64, it, 0, 4, 2), 0)
	count := say(w, .Read, .I64, it, 0, 0, 4)
	say(w, .Return, .Void, say(w, .Eq, .Bool, count, say_number(w, 1)))
	land(w, shared)
	say(w, .Return, .Void, say(w, .Const, .Bool))
	return done(w, {name = "lab_con_unique", result = .Bool, count = 1, params = {0 = .Obj}})
}

@(private = "file")
unwound_helper :: proc(w: ^Written) -> opt.Lab_Fn {
	flag := say(w, .Symbol, .Obj, 0, 0, 2)
	w.code[flag].text[0] = "sl_unwinding"
	is := say(w, .Read, .I64, flag, 0, 0, 1)
	calm := say(w, .Eq, .Bool, is, say_number(w, 0))
	zero := say_number(w, 0)
	slot := say(w, .Slot, .Slot, say_number(w, 1))
	rising := say(w, .Unless, .Void, calm)
	say(w, .Store, .Void, slot, zero)
	land(w, rising)
	say(w, .Return, .Void, say(w, .Load, .I64, slot))
	return done(w, {name = "lab_unwound", result = .I64})
}

// Division, or what's left after one. By 0 it fails and by -1 it's seen to here, so what the runtime is left with is by neither.
@(private = "file")
division_helper :: proc(w: ^Written, rest: bool) -> opt.Lab_Fn {
	fails :: proc(w: ^Written, location: Value, why: cstring) {
		text := say(w, .Text, .I64)
		w.code[text].text[0] = why
		say_call(w, "lab_panic", .Void, location, text)
	}
	location := say(w, .Arg, .I64, 0)
	a := say(w, .Arg, .I64, 1)
	b := say(w, .Arg, .I64, 2)
	some := say_unless(w, b, 0)
	fails(w, location, "division by zero")
	say(w, .Return, .Void, say_number(w, 0))
	land(w, some)
	usual := say_unless(w, b, -1)
	if rest do say(w, .Return, .Void, say_number(w, 0))
	else {
		fits := say_unless(w, a, min(i64))
		fails(w, location, "integer overflow in /")
		land(w, fits)
		say(w, .Return, .Void, say(w, .Offset, .I64, say_number(w, 0), a, -1))
	}
	land(w, usual)
	say(w, .Return, .Void, say_call(w, rest ? "sl_out_rem" : "sl_out_div", .I64, a, b))
	return done(w, {name = rest ? "lab_rem" : "lab_div", result = .I64, count = 3, params = {0 = .I64, 1 = .I64, 2 = .I64}})
}

// One that calls another function with what it's called with, as a deferred call is made: what fails in it is told only if nothing had failed before.
deferring :: proc(text: cstring, callee: ^Callee, arena: ^opt.Arena) -> opt.Lab_Fn {
	w := Written{arena = arena}
	sig := opt.Lab_Sig{name = text, count = u8(len(callee.name.params))}
	with := make([]Value, len(callee.name.params))
	for &it, i in with {
		kind := kind_of(callee.name.params[i], false)
		sig.params[i] = kind
		it = say(&w, .Arg, kind == .F64 || kind == .Stack ? .I64 : kind, Value(i))
	}
	before := say_call(&w, "sl_defer_begin", .Optional)
	panic := say(&w, .Payload, .I64, before)
	called := say_call(&w, callee.text, .Void, ..with)
	// A float is a word here as everywhere, and it's given as the function takes it.
	in_its_kinds := opt.arena_new(arena, opt.Lab_Sig)
	in_its_kinds^ = sig
	in_its_kinds.name = callee.text
	w.code[called].callee = in_its_kinds
	say_call(&w, "sl_defer_end", .Void, before, panic)
	say(&w, .Return)
	return done(&w, sig)
}
