package sloppy

import "core:strings"

// Shifts, narrow arithmetic and conversions between numbers, as IR, and calls through a closure.

// What a body asked for, apart from the C that's written for it.
Lab_Sum :: struct {
	convert:  bool,
	op:       Binary_Op,
	from, to: Prim, // the same for arithmetic
	name:     string, // what the type that's converted to is called
	at:       string, // a C string with where it is
	caller:   bool, // takes a third word, its caller's place, which it names in place of `at`: see lab_checked_sum
}

lab_sum_at :: proc(gen: ^Gen, pos: Pos) -> string {
	if gen.ir_only != nil do return aprintf("%s:%d", path_at(gf.file, pos.offset), pos.line)
	if gen.no_text || gf.fc != nil && gf.fc.callers_place do return ""
	return strings.clone(source_location(gf.file, gf.written_at != nil ? gf.written_at^ : pos))
}

// How many bytes a whole number takes, and whether it has a sign.
@(private = "file")
lab_con_int :: proc(p: Prim) -> (size: int, sign: bool, ok: bool) {
	#partial switch p {
	case .Int, .I64: return 8, true, true
	case .I8: return 1, true, true
	case .I16: return 2, true, true
	case .I32: return 4, true, true
	case .U8: return 1, false, true
	case .U16: return 2, false, true
	case .U32: return 4, false, true
	case .U64: return 8, false, true
	}
	return 0, false, false
}

@(private = "file")
lab_con_cast :: proc(c: ^Lab_Con, v: int, p: Prim) -> int {
	size, sign, _ := lab_con_int(p)
	return size == 8 ? v : lab_mem_op(&c.b, .Extend, .I64, v, value = sign ? 1 : 0, width = size)
}

// `quiet` is a test program's, where what failed has been said already.
lab_con_panic :: proc(c: ^Lab_Con, at, message: string, quiet := false) {
	place := lab_con_location(c, at)
	append(&c.texts, message)
	text := lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)
	lab_con_words(c, quiet && c.g.tasks ? "sl_panic_quiet" : c.g.tasks ? "sl_panic_soft" : "sl_panic", {place, text})
}

lab_con_sum :: proc(g: ^Gen, call: ^Lab_Call, sum: Lab_Sum) -> ^Lab_Function {
	if call.result != .I64 || sum.at == "" do return nil
	if sum.convert && sum.from == .Decimal && g.ir_only != nil {
		// `int(d)` or `float(d)`, of the decimal the box lends: as stock's bridge, which reads the box's value.
		// A narrower whole type is reached through `int`, and checked as stock's SL_CONVERT checks it.
		_, _, whole := lab_con_int(sum.to)
		if len(call.params) != 1 || call.params[0] != .Obj || !whole && sum.to != .Float do return nil
		c: Lab_Con
		if !lab_con_adapter(&c, g, call) do return nil
		value := lab_mem_op(&c.b, .Offset, .Obj, 0, lab_mem_const(&c.b, 16), 1)
		if sum.to == .Float {
			lab_mem_op(&c.b, .Return, a = lab_con_words(&c, "sl_ir_dec_to_float", {value}, .I64))
			return lab_con_end(&c)
		}
		v := lab_con_words(&c, "sl_ir_dec_to_int", {value, lab_con_location(&c, sum.at)}, .I64)
		out := lab_con_cast(&c, v, sum.to)
		wrong := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, v, out))
		below := sum.to == .U64 ? lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, v, lab_mem_const(&c.b, 0))) : -1
		lab_mem_op(&c.b, .Return, a = out)
		lab_mem_land(&c.b, wrong)
		if below >= 0 do lab_mem_land(&c.b, below)
		lab_con_panic(&c, sum.at, "the value doesn't fit in the type it was converted to")
		lab_mem_op(&c.b, .Return, a = out)
		return lab_con_end(&c)
	}
	for p in call.params do if p != .I64 do return nil
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	if sum.caller {
		if sum.convert || len(call.params) != 3 do return nil
		c.place = 3
	}
	if sum.convert {
		if len(call.params) != 1 || !lab_con_conversion(&c, sum) do return nil
		return lab_con_end(&c)
	}
	size, sign, whole := lab_con_int(sum.to)
	if !whole || len(call.params) != (sum.caller ? 3 : 2) do return nil
	a, op := lab_con_cast(&c, 0, sum.to), Lab_Opcode.Unset
	#partial switch sum.op {
	case .Div, .Rem:
		// The signed helpers check zero and min(i64)/-1. A narrow
		// quotient can still overflow its own type after that check.
		if g.ir_only == nil do return nil
		b := lab_con_cast(&c, 1, sum.to)
		if sum.to == .U64 {
			// Unsigned, so by 0 is the only check: no quotient is too big. lab_mem_narrow's 8-byte unsigned DIV or REM is the writers'
			// UDIV or UREM. Stock's SL_DIV also takes a divisor of u64.max as its `MIN / -1`, which is wrong for an unsigned type.
			by_zero := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, b, 0))
			lab_con_panic(&c, sum.at, sum.op == .Div ? "division by zero" : "remainder by zero")
			lab_con_zero(&c)
			lab_mem_land(&c.b, by_zero)
			lab_mem_op(&c.b, .Return, a = lab_mem_narrow(&c.b, sum.op == .Div ? .Div : .Rem, a, b, 8, false))
			return lab_con_end(&c)
		}
		made: int
		if ir_only_release {
			// In a release build the checks of lab_div and lab_rem are made here, where the call is, as stock's SL_DIV and SL_REM are
			// in its C: LLVM then sees what it divides by, and a constant divisor becomes a multiplication, as it does for stock.
			// lab_div and lab_rem are written once, in one part, and every other part has to call them.
			by_zero := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, b, 0))
			lab_con_panic(&c, sum.at, sum.op == .Div ? "division by zero" : "remainder by zero")
			lab_con_zero(&c)
			lab_mem_land(&c.b, by_zero)
			by_minus := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, b, -1))
			if sum.op == .Rem do lab_con_zero(&c)
			else {
				fits := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, a, min(i64)))
				lab_con_panic(&c, sum.at, "integer overflow in /")
				lab_con_zero(&c)
				lab_mem_land(&c.b, fits)
				turned := lab_mem_op(&c.b, .Offset, .I64, lab_mem_const(&c.b, 0), a, -1)
				out := lab_con_cast(&c, turned, sum.to)
				if size < 8 {
					narrow := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, turned, out))
					lab_con_panic(&c, sum.at, "integer overflow in /")
					lab_con_zero(&c)
					lab_mem_land(&c.b, narrow)
				}
				lab_mem_op(&c.b, .Return, a = out)
			}
			lab_mem_land(&c.b, by_minus)
			// Both are extended from the type's own bytes and b isn't -1, so a narrow division of the same sign gives the same.
			made = lab_mem_narrow(&c.b, sum.op == .Div ? .Div : .Rem, a, b, size, sign)
		} else {
			fn := sum.op == .Div ? "lab_div" : "lab_rem"
			made = lab_con_words(&c, fn, {lab_con_location(&c, sum.at), a, b}, .I64)
		}
		out := lab_con_cast(&c, made, sum.to)
		if size < 8 && sum.op == .Div {
			fits := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, made, out))
			lab_con_panic(&c, sum.at, "integer overflow in /")
			lab_mem_land(&c.b, fits)
		}
		lab_mem_op(&c.b, .Return, a = out)
		return lab_con_end(&c)
	case .Shl, .Shr:
		far := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Ult, .Bool, 1, lab_mem_const(&c.b, 8*size)))
		moved := lab_mem_narrow(&c.b, sum.op == .Shl ? Lab_Opcode.Shl : sign ? Lab_Opcode.Sar : Lab_Opcode.Shr, a, 1, size, sign)
		lab_mem_op(&c.b, .Return, a = lab_con_cast(&c, moved, sum.to))
		lab_mem_land(&c.b, far)
		lab_con_panic(&c, sum.at, "a shift has to be by less than the type's width, and not negative")
		lab_con_zero(&c)
		return lab_con_end(&c)
	case .Bit_And: op = .And
	case .Bit_Or: op = .Or
	case .Bit_Xor: op = .Xor
	case .Add, .Add_Wrap: op = .Offset
	case .Sub, .Sub_Wrap: op = .Offset
	case .Mul, .Mul_Wrap: op = .Wmul
	case: return nil
	}
	if size == 8 && (sum.op == .Add || sum.op == .Sub || sum.op == .Mul) {
		lab_mem_op(&c.b, .Return, a = lab_con_checked_sum(&c, sum.op, 0, 1, sum.to == .U64, sum.at))
		return lab_con_end(&c)
	}
	b := lab_con_cast(&c, 1, sum.to)
	sub := sum.op == .Sub || sum.op == .Sub_Wrap
	checked := sum.op == .Add || sum.op == .Sub || sum.op == .Mul
	if checked && size == 4 && ir_only_release {
		// As stock's __builtin_add_overflow and the others are for a 32-bit number: made in 32 bits, with what overflows taken.
		made := lab_mem_op(&c.b, sum.op == .Add ? .Add : sub ? .Sub : .Mul, .I64, a, b, sign ? 1 : 0, 4)
		lab_mem_op(&c.b, .Return, a = made)
		lab_mem_land(&c.b, made)
		lab_con_panic(&c, sum.at, sub ? "integer overflow in -" : sum.op == .Add ? "integer overflow in +" : "integer overflow in *")
		lab_con_zero(&c)
		return lab_con_end(&c)
	}
	// What's checked is compared with the whole word it makes; the rest only keep the type's own bytes.
	made := checked ? lab_mem_op(&c.b, op, .I64, a, b, op != .Offset ? 0 : sub ? -1 : 1) : lab_mem_narrow(&c.b, op, a, b, size, sign, op != .Offset ? 0 : sub ? -1 : 1)
	out := lab_con_cast(&c, made, sum.to)
	if checked {
		fits := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, made, out))
		lab_con_panic(&c, sum.at, sub ? "integer overflow in -" : sum.op == .Add ? "integer overflow in +" : "integer overflow in *")
		lab_con_zero(&c)
		lab_mem_land(&c.b, fits)
	}
	lab_mem_op(&c.b, .Return, a = out)
	return lab_con_end(&c)
}

// A sum, a difference or a product of 64 bits, which panics if it doesn't fit and then gives what's left of it.
lab_con_checked_sum :: proc(c: ^Lab_Con, op: Binary_Op, a, b: int, unsigned: bool, at: string) -> int {
	zero := lab_mem_const(&c.b, 0)
	made, fits: int
	#partial switch op {
	case .Add, .Sub:
		made = lab_mem_op(&c.b, .Offset, .I64, a, b, op == .Add ? 1 : -1)
		if unsigned {
			wrong := op == .Add ? lab_mem_op(&c.b, .Ult, .Bool, made, a) : lab_mem_op(&c.b, .Ult, .Bool, a, b)
			fits = lab_mem_op(&c.b, .Unless, .Void, wrong)
		} else {
			// Its sign isn't either's, or for a difference, isn't the first's when the second's was the other.
			one := lab_mem_op(&c.b, .Xor, .I64, a, op == .Add ? made : b)
			other := lab_mem_op(&c.b, .Xor, .I64, op == .Add ? b : a, made)
			fits = lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, lab_mem_op(&c.b, .And, .I64, one, other), zero))
		}
	case .Mul:
		// What's made is whole turns of 2^64 away from what it should be if it didn't fit, which floats are near enough to tell.
		near :: proc(c: ^Lab_Con, v: int, unsigned: bool) -> int {
			f := lab_con_change(c, v, 0, 8, 8)
			if !unsigned do return f
			turn := lab_con_pick(c, lab_mem_op(&c.b, .Lt, .Bool, v, lab_mem_const(&c.b, 0)), lab_con_double(c, 18446744073709551616.0), lab_con_double(c, 0))
			return lab_mem_op(&c.b, .Float, .I64, f, turn, LAB_FLOAT_ADD, 8)
		}
		made = lab_mem_op(&c.b, .Wmul, .I64, a, b)
		far := lab_mem_op(&c.b, .Float, .I64, near(c, a, unsigned), near(c, b, unsigned), 2, 8)
		off := lab_mem_op(&c.b, .Float, .I64, far, near(c, made, unsigned), LAB_FLOAT_SUB, 8)
		off = lab_mem_op(&c.b, .And, .I64, off, lab_mem_const(&c.b, max(i64)))
		fits = lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Float, .Bool, off, lab_con_double(c, f64(u64(1) << 63)), LAB_FLOAT_LT, 8))
	case:
		c.ok = false
		return zero
	}
	lab_con_panic(c, at, op == .Add ? "integer overflow in +" : op == .Sub ? "integer overflow in -" : "integer overflow in *")
	lab_mem_land(&c.b, fits)
	return made
}

// The same of a number that a cleanup sees, which is there for it even when that didn't fit.
lab_con_defer_update :: proc(g: ^Gen, call: ^Lab_Call, sum: Lab_Sum) -> ^Lab_Function {
	c: Lab_Con
	if len(call.params) != 2 || !lab_con_adapter(&c, g, call) || c.fn.params[0] != .Obj do return nil
	made := lab_con_checked_sum(&c, sum.op, lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8), 1, false, sum.at)
	lab_mem_op(&c.b, .Write, .Void, 0, made, 16, 8)
	lab_mem_op(&c.b, .Return, a = made)
	return c.ok ? lab_con_end(&c) : nil
}

LAB_FLOAT_ADD :: 0
LAB_FLOAT_SUB :: 1
LAB_FLOAT_LT  :: 4
LAB_FLOAT_LE  :: 5
LAB_FLOAT_EQ  :: 6

lab_con_double :: proc(c: ^Lab_Con, v: f64) -> int {return lab_mem_op(&c.b, .Const, .I64, value = transmute(i64)v)}

// `how`: from a whole number, to one, or between floats.
lab_con_change :: proc(c: ^Lab_Con, v, how, from, to: int) -> int {return lab_mem_op(&c.b, .Convert, .I64, v, to, i64(how), from)}

@(private = "file")
lab_con_conversion :: proc(c: ^Lab_Con, sum: Lab_Sum) -> bool {
	unfit :: proc(c: ^Lab_Con, sum: Lab_Sum, value: int, name: string) {
		place := lab_con_location(c, sum.at)
		append(&c.texts, name)
		text := lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)
		kinds, args := make([]Lab_Kind, 3), make([]int, 3)
		kinds[0], kinds[1], kinds[2] = .I64, .F64, .I64
		args[0], args[1], args[2] = place, value, text
		append(&c.fn.calls, Lab_Call{symbol = "sl_float_unfit", params = kinds, args = args})
		lab_mem_op(&c.b, .Call, .Void, len(c.fn.calls) - 1)
	}
	from_size, from_sign, from_whole := lab_con_int(sum.from)
	size, sign, whole := lab_con_int(sum.to)
	if !from_whole && sum.from != .Float && sum.from != .F32 || !whole && sum.to != .Float && sum.to != .F32 do return false
	_ = from_sign
	if !from_whole && !whole {
		if sum.from == sum.to do return false
		if sum.from == .F32 {
			lab_mem_op(&c.b, .Return, a = lab_con_change(c, lab_con_cast(c, 0, .U32), 2, 4, 8))
			return true
		}
		// Only one that was finite is too big.
		out := lab_con_change(c, 0, 2, 8, 4)
		most, top := lab_mem_const(&c.b, 0x7ff0_0000_0000_0000), lab_mem_const(&c.b, 0x7f80_0000)
		endless := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, lab_mem_op(&c.b, .And, .I64, 0, most), most))
		fits := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, lab_mem_op(&c.b, .And, .I64, out, top), top))
		unfit(c, sum, 0, "f32")
		lab_mem_land(&c.b, endless)
		lab_mem_land(&c.b, fits)
		lab_mem_op(&c.b, .Return, a = out)
		return true
	}
	if from_whole && !whole {
		to := sum.to == .F32 ? 4 : 8
		v := lab_con_cast(c, 0, sum.from)
		if sum.from == .U64 {
			// Half of it, rounded to odd, and then twice that.
			small := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, v, lab_mem_const(&c.b, 0)))
			one := lab_mem_const(&c.b, 1)
			half := lab_mem_op(&c.b, .Or, .I64, lab_mem_op(&c.b, .Shr, .I64, v, one), lab_mem_op(&c.b, .And, .I64, v, one))
			less := lab_con_change(c, half, 0, 8, to)
			lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Float, .I64, less, less, LAB_FLOAT_ADD, to))
			lab_mem_land(&c.b, small)
		}
		lab_mem_op(&c.b, .Return, a = lab_con_change(c, v, 0, 8, to))
		return true
	}
	if from_whole {
		v := lab_con_cast(c, 0, sum.from)
		out := lab_con_cast(c, v, sum.to)
		wrong := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, v, out))
		below := -1
		if (sum.from == .U64) != (sum.to == .U64) do below = lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, v, lab_mem_const(&c.b, 0)))
		lab_mem_op(&c.b, .Return, a = out)
		lab_mem_land(&c.b, wrong)
		if below >= 0 do lab_mem_land(&c.b, below)
		lab_con_panic(c, sum.at, "the value doesn't fit in the type it was converted to")
		lab_mem_op(&c.b, .Return, a = out)
		return true
	}
	// A float is cut off towards zero before it's compared, so anything above one less than the lowest fits.
	x := sum.from == .F32 ? lab_con_change(c, lab_con_cast(c, 0, .U32), 2, 4, 8) : 0
	bits := uint(8*size)
	high := f64(u64(1) << (bits - 1))
	if !sign do high *= 2
	low := sign ? -high : 0
	above := size == 8 && sign ? lab_mem_op(&c.b, .Float, .Bool, lab_con_double(c, low), x, LAB_FLOAT_LE, 8) : lab_mem_op(&c.b, .Float, .Bool, lab_con_double(c, low - 1), x, LAB_FLOAT_LT, 8)
	under := lab_mem_op(&c.b, .Unless, .Void, above)
	over := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Float, .Bool, x, lab_con_double(c, high), LAB_FLOAT_LT, 8))
	if size == 8 && !sign {
		half := lab_con_double(c, f64(u64(1) << 63))
		small := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Float, .Bool, x, half, LAB_FLOAT_LT, 8))
		less := lab_con_change(c, lab_mem_op(&c.b, .Float, .I64, x, half, LAB_FLOAT_SUB, 8), 1, 8, 8)
		lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Xor, .I64, less, lab_mem_const(&c.b, min(i64))))
		lab_mem_land(&c.b, small)
	}
	lab_mem_op(&c.b, .Return, a = lab_con_change(c, x, 1, 8, 8))
	lab_mem_land(&c.b, under)
	lab_mem_land(&c.b, over)
	unfit(c, sum, x, sum.name)
	lab_con_zero(c)
	return true
}

// Calls a closure the body has: see lab_callback_bridge. Its arguments are the closure's, so what's in a box gets an owner of its own.
lab_con_through :: proc(g: ^Gen, call: ^Lab_Call, signature: ^Type, list := "", boxed: ^C_Type = nil) -> ^Lab_Function {
	t := lab_canon(signature)
	if t.kind != .Fn || len(call.params) == 0 || call.params[0] != .Obj do return nil
	if g.ir_only == nil {
		for by_pointer in closure_takes_pointer(t.params) do if by_pointer do return nil
	}
	ret := lab_box_ctype(t.ret)
	nothing := prune(t.ret).kind == .Void
	back := nothing ? Lab_Con_Rep.Word : lab_con_result_rep(g, t.ret, ret, call.result)
	// A push keeps the result in a box across the panic check, even for
	// values such as f32 that other callers receive as a word of bits.
	if boxed != nil {
		if boxed != ret || call.result != .Obj || nothing do return nil
		back = lab_con_rep(g, t.ret, ret, true)
	}
	if back == .Unknown do return nil
	reps := make([]Lab_Con_Rep, len(t.params), context.temp_allocator)
	if list == "" {
		for p, i in t.params do reps[i] = lab_con_rep(g, p, lab_box_ctype(p), lab_aggregate_arg(p))
		if !lab_con_agrees(reps, call.params[1:]) do return nil
	}
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	if list == "" {
		// Only a box is read through here.
		at := 1
		for rep in reps {
			if rep != .Held && rep != .Boxed do for j in 0 ..< (rep == .Pair ? 2 : 1) do c.fn.params[at+j], c.fn.code[at+j].kind = .I64, .I64
			at += rep == .Pair ? 2 : 1
		}
	}
	args := make([]Lab_Con_Value, len(t.params)+1, context.temp_allocator)
	args[0] = {ct = &lab_con_pointer, count = 1, room = -1}
	if list != "" {
		layout, ok := g.lab_list_layouts[list]
		if !ok || len(t.params) != 1 || len(call.params) != 3 || call.params[1] != .Obj || call.params[2] != .I64 || layout.item != lab_box_ctype(t.params[0]) do return nil
		v := lab_con_load(&c, lab_con_item(&c, 1, layout.room ? 24 : 16, 2, layout.item), 0, layout.item)
		if !c.ok do return nil
		lab_con_count(&c, v, true)
		args[1] = v
	} else {
		word := 1
		for rep, i in reps {
			args[i+1] = lab_con_from_ir_owned(&c, lab_box_ctype(t.params[i]), rep, word)
			word += rep == .Pair ? 2 : 1
		}
	}
	enter := lab_mem_op(&c.b, .Read, .Obj, 0, value = 16, width = 8)
	v, ok := lab_con_call(&c, "", args, ret, enter)
	if !ok do return nil
	if nothing do lab_con_zero(&c)
	else do lab_con_give_ir(&c, v, back)
	return lab_con_end(&c)
}

// What a function that's used as a value is entered through: the same without the closure.
lab_con_value_thunk :: proc(g: ^Gen, inst: ^Instance, id: int, by_pointer: []bool) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	for by in by_pointer do if by do return nil
	params := make([]^C_Type, len(inst.params) + 1, context.temp_allocator)
	params[0] = &lab_con_pointer
	for t, i in inst.params do params[i+1] = lab_box_ctype(t)
	ret := lab_box_ctype(inst.ret)
	c: Lab_Con
	if !lab_con_begin(&c, g, aprintf("closure_%d", id), params, ret) do return nil
	out, ok := lab_con_call(&c, inst.name, c.params[1:], ret)
	if !ok do return nil
	lab_con_return(&c, out)
	return lab_con_end(&c)
}
