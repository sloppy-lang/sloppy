#+build !wasi
package opt

// What an operation of ir.odin makes, worked out the plainest way there is and apart from the passes, for tests to hold them to.

// What a Pure operation makes of these. False if it's never run with them, as a division by 0: what comes before it rules them out, so whatever a pass makes
// of that is right.
meaning :: proc(inst: Inst, a, b, c: u64) -> (made: u64, runs: bool) {
	x, y := i64(a), i64(b)
	#partial switch inst.op {
	case .Copy: return a, true
	case .Add: return a + b, true
	case .Sub: return a - b, true
	case .Mul: return a * b, true
	case .And: return a & b, true
	case .Or: return a | b, true
	case .Xor: return a ~ b, true
	case .Shl: return b > 63 ? 0 : a << b, b <= 63
	case .Shr: return b > 63 ? 0 : a >> b, b <= 63
	case .Sar: return b > 63 ? 0 : u64(x >> b), b <= 63
	case .Div, .Rem:
		if b == 0 || (x == min(i64) && y == -1) do return 0, false
		if inst.width == 4 && (x != i64(i32(x)) || y != i64(i32(y)) || (x == i64(min(i32)) && y == -1)) do return 0, false
		return u64(inst.op == .Div ? x / y : x % y), true
	case .Udiv, .Urem:
		if b == 0 || (inst.width == 4 && (a != u64(u32(a)) || b != u64(u32(b)))) do return 0, false
		return inst.op == .Udiv ? a / b : a % b, true
	case .Extend: return u64(extended(a, inst.width, .Signed in inst.flags)), true
	case .Eq: return u64(a == b), true
	case .Ne: return u64(a != b), true
	case .Lt: return u64(x < y), true
	case .Le: return u64(x <= y), true
	case .Ult: return u64(a < b), true
	case .Ule: return u64(a <= b), true
	case .Add_Over, .Sub_Over, .Mul_Over:
		sign := inst.width == 8 || .Signed in inst.flags
		if inst.width == 4 && (x != extended(a, 4, sign) || y != extended(b, 4, sign)) do return 0, false
		p, q := i128(x), i128(y)
		is := inst.op == .Add_Over ? p + q : inst.op == .Sub_Over ? p - q : p * q
		if inst.width == 8 do return u64(is < i128(min(i64)) || is > i128(max(i64))), true
		if sign do return u64(is < i128(min(i32)) || is > i128(max(i32))), true
		return u64(is < 0 || is > i128(max(u32))), true
	case .Select: return a != 0 ? b : c, true
	case .Fadd, .Fsub, .Fmul, .Fdiv, .Flt, .Fle, .Feq, .Fne:
		if inst.width == 4 do return of_floats(f32, u32, inst.op, a, b), true
		return of_floats(f64, u64, inst.op, a, b), true
	case .From_Int: return inst.width == 4 ? u64(transmute(u32)f32(x)) : transmute(u64)f64(x), true
	case .To_Int:
		v := inst.width == 4 ? f64(transmute(f32)u32(a)) : transmute(f64)a
		if inst.imm == 4 { // a NaN is neither more nor less than anything, so it never fits
			if !(v > -2147483649.0 && v < 2147483648.0) do return 0, false
			return u64(u32(i32(v))), true
		}
		if !(v >= -9223372036854775808.0 && v < 9223372036854775808.0) do return 0, false
		return u64(i64(v)), true
	case .To_Float:
		v := inst.width == 4 ? f64(transmute(f32)u32(a)) : transmute(f64)a
		return inst.imm == 4 ? u64(transmute(u32)f32(v)) : transmute(u64)v, true
	}
	return 0, false
}

@(private = "file")
extended :: proc(v: u64, width: u8, sign: bool) -> i64 {
	switch width {
	case 1: return sign ? i64(i8(v)) : i64(u8(v))
	case 2: return sign ? i64(i16(v)) : i64(u16(v))
	case 4: return sign ? i64(i32(v)) : i64(u32(v))
	}
	return i64(v)
}

// Two floats with these bits.
@(private = "file")
of_floats :: proc($F, $Bits: typeid, op: Op, a, b: u64) -> u64 {
	x, y := transmute(F)Bits(a), transmute(F)Bits(b)
	#partial switch op {
	case .Fadd: return u64(transmute(Bits)(x + y))
	case .Fsub: return u64(transmute(Bits)(x - y))
	case .Fmul: return u64(transmute(Bits)(x * y))
	case .Fdiv: return u64(transmute(Bits)(x / y))
	case .Flt: return u64(x < y)
	case .Fle: return u64(x <= y)
	case .Feq: return u64(x == y)
	}
	return u64(x != y)
}
