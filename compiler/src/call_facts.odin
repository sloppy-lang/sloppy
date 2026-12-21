package sloppy

// What's known of a call before it's made: its method and type arguments, whether it can panic or names its caller's place, and its
// arithmetic. Apart from codegen.odin so they outlive the C generator.

import "core:slice"
import "core:strings"

// What `callerName()` says where it's written: the named function around the C being written, as a person calls it, or the test.
callers_name :: proc() -> string {
	for fc := gf.fc; fc != nil; fc = fc.parent {
		if fc.test_name != "" do return fc.test_name
		f := fc.fn_info
		if f == nil do continue
		name := f.owner != nil ? tprintf("%s.%s", f.owner.name, f.name) : f.name
		if f.pkg == nil || f.pkg == c.root || f.pkg == c.prelude || f.pkg.name == "" do return name
		return tprintf("%s.%s", f.pkg.name, name)
	}
	return ""
}

// The method an interface's `f` is on what the receiver turned out to be, and the call's types for it, when it isn't the interface itself: a
// call on a `T: Shown` in an instance where `T` is `Point`. Where `T` is another interface, it's that interface's method, as its table is laid
// out by its own methods: `T: Sized` where `T` is `Measured`. `from` and `to` are the call's, which say what `f`'s own type parameters are.
bound_method :: proc(f: ^Fn_Info, receiver: ^Expr, from, to: []^Type) -> (^Fn_Info, []^Type, []^Type) {
	t := canon(mono(receiver.type))
	if t.kind == .Named && t.info == option_info && f.owner != option_info do t = canon(t.args[0]) // `x?.label()`
	if t.kind == .Variant do t = parent_of(t)
	if (t.kind != .Named && t.kind != .Prim) || t.info == f.owner do return nil, nil, nil
	if f.name not_in t.info.methods && is_wire_method(f.name) do make_wire_methods(t.info)
	own, ok := t.info.methods[f.name]
	// A type the interface lists, which has the interface's default only through it.
	if !ok && t.info.kind != .Interface && f.owner != nil && f.owner.kind == .Interface && len(f.owner.params) == 0 {
		own = listed_default(t, named_type(f.owner, nil), f.name)
		ok = own != nil
	}
	if !ok || !own.has_self || !refines_only(own, t.args, len(own_tparams(own)) > 0) do return nil, nil, nil
	if len(own_tparams(own)) == 0 do return own, own_params(own), t.args
	// A method with type parameters of its own is given the ones the call gave the interface's, in order, as `h.added<string, int>()` gives
	// `Printer.added` its `B` and `R`. That's the call written to `Printer` directly.
	given := method_args(f, from, to)
	if len(given) != len(own_tparams(own)) do return nil, nil, nil
	return own, slice.concatenate([][]^Type{own_params(own), own.tparams}), slice.concatenate([][]^Type{t.args, own_type_args(own, t.args, given)})
}

// What a call gives a method's own type parameters, in order: `int` and `string` for `B` and `R` in `h.added<int, string>()`.
method_args :: proc(f: ^Fn_Info, from, to: []^Type) -> []^Type {
	theirs := own_tparams(f)
	given := make([]^Type, len(theirs))
	for p, i in theirs {
		at, found := slice.linear_search(from, p)
		given[i] = found && at < len(to) ? canon(to[at]) : t_never
	}
	return given
}

// Each of a method's type parameters, for an instance of it on a value with type arguments `args` whose own are `given`: one that names its
// type's again is that type argument, and the rest are `given`, in order.
own_type_args :: proc(f: ^Fn_Info, args, given: []^Type) -> []^Type {
	out := make([]^Type, len(f.tparams))
	next := 0
	for p, i in f.tparams {
		if at, refines := slice.linear_search(f.owner_params, p); refines {
			out[i] = at < len(args) ? args[at] : t_never
		} else {
			out[i] = next < len(given) ? given[next] : t_never
			next += 1
		}
	}
	return out
}

// Whether each of a method's type parameters is its type's, named again to ask more of it, as `fn Bag.size<T: Ord>(self)` does, and `args`, the
// type's, have what it asks. Then the type's arguments are all an instance needs. A parameter of the method's own isn't known from the type,
// unless `own_too`, when the call says what it is and only the others are asked about.
refines_only :: proc(f: ^Fn_Info, args: []^Type, own_too := false) -> bool {
	for p in f.tparams {
		at, refines := slice.linear_search(f.owner_params, p)
		if !refines {
			if own_too do continue
			return false
		}
		if at >= len(args) do continue
		for b in type_constraints(p) {
			if satisfies(args[at], subst(b, f.owner_params, args)) != "" do return false
		}
	}
	return true
}

// The ones written in C that can panic, so the message can name the line that called them.
builtin_panics :: proc(f: ^Fn_Info) -> bool {
	if about_caller(f) do return true
	if f.owner == nil do return names_callers_place(f)
	// It's written in Sloppy, but all it can panic about is what it was called with, and it calls C that reads where it was called.
	if f.owner.name == "string" && (f.name == "chars" || f.name == "graphemes") do return true
	if f.owner.name == "int" && f.name == "toString" do return true
	// And where a task was started is what the watchdog says, if it holds its thread. `onEnd` on a scope that's ended names its line.
	if f.owner.name == "Scope" && (f.name == "parallel" || f.name == "spawn" || f.name == "onEnd") do return true
	// These too, but only when the program calls them: inside the prelude, as when `update` calls `modify`, the call isn't the line to name.
	if f.owner.is_prelude && f.owner.name == "Atom" && (f.name == "update" || f.name == "modify" || f.name == "set") do return gf.file != c.prelude.file
	// A send that puts what can't go to another core into a channel that has gone to one.
	if f.owner.is_prelude && f.owner.name == "Channel" && (f.name == "send" || f.name == "sendIfOpen" || f.name == "trySend") do return gf.file != c.prelude.file
	if f.owner.is_prelude && f.owner.name == "SharedMap" && (f.name == "update" || f.name == "put" || f.name == "remove") do return gf.file != c.prelude.file
	if names_callers_place(f) do return true
	if f.decl.body != nil do return false
	switch f.owner.name {
	case "Channel": return f.name == "bounded"
	case "string": return f.name == "slice" || f.name == "byteAt" || f.name == "charAt" || f.name == "toInt"
	case "Bytes": return f.name == "new" || f.name == "at" || f.name == "slice" || f.name == "toMut"
	case "float": return f.name == "fixed" || f.name == "fromBits32" || f.name == "roundToInt"
	case "MutList": return f.name == "set" || f.name == "insert" || f.name == "remove"
	case "Option", "Result": return f.name == "expect"
	case "MutBytes":
		switch f.name {
		case "empty", "zeroed", "truncate", "push", "pushAll", "at", "set", "slice", "$withCapacity", "$push2", "$push4", "$push8": return true
		}
	case "Decimal": return f.name == "fromFloat" || f.name == "round" || f.name == "divide" || f.name == "movePoint"
	}
	return false
}

// A function whose panics, of any kind, name the line that called it: one whose body calls `panicAtCaller` or `callerPlace`, or one of the
// prelude's below. Each call says where it is in `sl_where`, as for one written in C, and the function keeps that in `sl_at` and says it for
// its own checks and for what it calls.
keeps_callers_place :: proc(f: ^Fn_Info) -> bool {
	return about_caller(f) || names_callers_place(f)
}

// Whether its body calls `panicAtCaller` or `callerPlace`, or the interface's default it took does.
about_caller :: proc(f: ^Fn_Info) -> bool {
	return f.about_caller || f.taken != nil && f.taken.about_caller
}

// Prelude functions written in Sloppy that can only panic about what they were given, where it's `<prelude>:N`, a user can't find the call. Their
// checks are an `int`'s overflow, an index, or what `any`'s helpers pass on to each other, so no `panicAtCaller` in their bodies marks them.
@(private = "file")
names_callers_place :: proc(f: ^Fn_Info) -> bool {
	if f.library != "prelude" || f.decl.body == nil do return false
	// What `any` panics about, as a rule it couldn't keep, is said at the test's line that asked for the value: `any` calls `panicAtCaller`.
	if f.owner == nil do return strings.has_prefix(f.name, "$any")
	switch f.owner.name {
	case "Choices": return true
	case "List", "MutList": return f.name == "$item"
	case "Duration": return f.name == "millis" || f.name == "seconds" || f.name == "minutes" || f.name == "hours"
	}
	return false
}

// Which of a function value's parameters its C function takes as a pointer to the caller's copy. x86-64 has six registers for `self` and the
// first arguments, and a `Decimal` that doesn't fit what's left goes on the stack, which the caller writes twice to retain it and the callee
// reads back: through a function value, `fn(Decimal, Decimal, Decimal)` took 5.5 ns a call that way, and 4.6 with the last by pointer. Both ends
// work it out from the parameters' types alone, so they agree. It's the same on every target, though others have more registers, as the C a
// program becomes doesn't depend on where it's compiled or for what, and a pointer costs them next to nothing. Every program without such a
// function value has the C it had.
closure_takes_pointer :: proc(params: []^Type) -> []bool {
	out := make([]bool, len(params), context.temp_allocator)
	used := 1
	for p, i in params {
		switch ctype(p).name {
		case "SlDecimal":
			if used + 2 <= 6 {
				used += 2
			} else {
				out[i] = true
				used += 1
			}
		case "double", "float":
		case:
			used += 1
		}
	}
	return out
}

arithmetic :: proc(op: Binary_Op, a, b: string, t: ^Type, pos: Pos, own := 0) -> string {
	ct := ctype(t)
	n := held_number(t)
	is_float := n.kind == .Prim && is_float_prim(n.prim)
	where_at := where_text(pos)
	if n.kind == .Prim && n.prim == .Decimal {
		// The checker made `/` a multiplication by the reciprocal of what it divides by, which it wrote out. `own` says which sides the
		// operation lets go of itself: see `take_operand`.
		#partial switch op {
		case .Add: return aprintf("SL_DEC_ADD(%s, %s, %d, %s)", a, b, own, where_at)
		case .Sub: return aprintf("SL_DEC_SUB(%s, %s, %d, %s)", a, b, own, where_at)
		case .Mul, .Div: return aprintf("SL_DEC_MUL(%s, %s, %d, %s)", a, b, own, where_at)
		case .Rem: return aprintf("SL_DEC_REM(%s, %s, %d, %s)", a, b, own, where_at)
		}
	}
	#partial switch op {
	case .Add: return is_float ? aprintf("(%s + %s)", a, b) : aprintf("SL_ADD(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Sub: return is_float ? aprintf("(%s - %s)", a, b) : aprintf("SL_SUB(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Mul: return is_float ? aprintf("(%s * %s)", a, b) : aprintf("SL_MUL(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Div: return is_float ? aprintf("(%s / %s)", a, b) : aprintf("SL_DIV(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Rem: return is_float ? aprintf("fmod(%s, %s)", a, b) : aprintf("SL_REM(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Add_Wrap, .Sub_Wrap, .Mul_Wrap:
		// Unsigned arithmetic wraps by definition, and casting back to the signed type does what's wanted.
		symbol := op == .Add_Wrap ? "+" : (op == .Sub_Wrap ? "-" : "*")
		return aprintf("((%s)((uint64_t)%s %s (uint64_t)%s))", ct.name, a, symbol, b)
	case .Bit_And: return aprintf("((%s)(%s & %s))", ct.name, a, b)
	case .Bit_Or: return aprintf("((%s)(%s | %s))", ct.name, a, b)
	case .Bit_Xor: return aprintf("((%s)(%s ^ %s))", ct.name, a, b)
	case .Shl: return aprintf("SL_SHL(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Shr: return aprintf("SL_SHR(%s, %s, %s, %s)", ct.name, a, b, where_at)
	}
	return "0"
}
