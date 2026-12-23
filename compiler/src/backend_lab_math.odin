package sloppy

import "core:slice"
import "core:strings"

// The writer sees only a typed call. Keep the operator and its source
// position local to the compiler until the whole body has succeeded.
Lab_Math :: struct {
	name: string,
	op: Binary_Op,
	pos: Pos,
	operand: ^Type,
	caller: bool, // takes a third word, the caller's place, which a check that fails names: see lab_checked_sum
}

// The IR location is a line in the function's file. Constants and default
// fields may be defined in another file; keep their site-specific bridge.
lab_local_site :: proc(l: ^Lab_Lowering, pos: Pos) -> bool {
	return path_at(gf.file, pos.offset) == l.fn.file
}

lab_math_call :: proc(l: ^Lab_Lowering, op: Binary_Op, a, b: int, pos: Pos, operand: ^Type = nil) -> int {
	// Ordinary int checks pass their location to a shared helper. Unlike
	// byteAt, every result is valid, so task builds need a separate guard.
	if operand == nil && (op == .Div || op == .Rem) && lab_local_site(l, pos) && !l.caller_checks {
		id := lab_add(l, {op = op == .Div ? .Div : .Rem, kind = .I64, a = a, b = b, line = int(pos.line)})
		if l.gen.tasks do lab_add(l, {op = .Guard})
		return id
	}
	name: string
	checked := false
	#partial switch op {
	case .Bit_And: name = "fn_bits_and"
	case .Bit_Or:  name = "fn_bits_or"
	case .Bit_Xor: name = "fn_bits_xor"
	case .Add_Wrap: name = "fn_wrap_add"
	case .Sub_Wrap: name = "fn_wrap_sub"
	case .Mul_Wrap: name = "fn_wrap_mul"
	case .Div, .Rem, .Shl, .Shr, .Add, .Sub, .Mul:
		name = aprintf("fn_math_%s_%d", gf.fc.name, len(l.fn.calls))
		checked = true
	case: panic("unexpected lab integer operation")
	}
	if operand != nil do name = aprintf("fn_math_%s_%d", gf.fc.name, len(l.fn.calls))
	caller := l.caller_checks && strings.has_prefix(name, "fn_math_")
	append(&l.math, Lab_Math{name = name, op = op, pos = pos, operand = operand, caller = caller})
	call := Lab_Call{instance = name, symbol = name, result = .I64, no_unwind = !checked, params = slice.clone([]Lab_Kind{.I64, .I64}),
	                 takes = make([]bool, 2), args = slice.clone([]int{a, b})}
	if caller {
		call.params = slice.clone([]Lab_Kind{.I64, .I64, .I64})
		call.takes = make([]bool, 3)
		call.args = slice.clone([]int{a, b, l.caller})
	}
	append(&l.fn.calls, call)
	return lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls) - 1, line = int(pos.line)})
}

lab_int_unary :: proc(l: ^Lab_Lowering, e: ^Expr, v: Unary) -> (result: int, success: bool) {
	if v.op == .Neg {
		// The magnitude of min(int) doesn't fit on its own.
		if _, literal := v.value.v.(Int_Lit); literal do return lab_match_literal(l, e)
		zero := lab_add(l, {op = .Const, kind = .I64})
		b := lab_expr(l, v.value) or_return
		if !lab_local_site(l, e.pos) || l.caller_checks do return lab_math_call(l, .Sub, zero, b, e.pos), true
		return lab_add(l, {op = .Sub, kind = .I64, a = zero, b = b, line = int(e.pos.line)}), true
	}
	if v.op != .Bit_Not do return 0, false
	a := lab_expr(l, v.value) or_return
	mask := lab_add(l, {op = .Const, kind = .I64, value = -1})
	return lab_math_call(l, .Bit_Xor, a, mask, e.pos), true
}

// `+`, `-` or `*` of two words, checked. In a function that keeps its caller's place, a check names that place
// through a call that's given it: an overflow edge's PANIC has only a fixed place. See lab_caller_safe.
lab_checked_sum :: proc(l: ^Lab_Lowering, op: Binary_Op, a, b: int, pos: Pos) -> int {
	if l.caller_checks do return lab_math_call(l, op, a, b, pos)
	code := op == .Add ? Lab_Opcode.Add : op == .Sub ? Lab_Opcode.Sub : Lab_Opcode.Mul
	assert(op == .Add || op == .Sub || op == .Mul)
	return lab_add(l, {op = code, kind = .I64, a = a, b = b, line = int(pos.line)})
}
