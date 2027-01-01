package opt

import "core:fmt"
import "core:strings"

// A module's functions as text, to look at and for a test.

@(rodata)
LAB_OP_NAMES := [Lab_Opcode]string {
	.Arg        = "arg",
	.Const      = "const",
	.Literal    = "literal",
	.Slot       = "slot",
	.Load       = "load",
	.Store      = "store",
	.Loop       = "loop",
	.Jump       = "jump",
	.Lt         = "lt",
	.Le         = "le",
	.Gt         = "gt",
	.Ge         = "ge",
	.Eq         = "eq",
	.Ne         = "ne",
	.Add        = "add",
	.Sub        = "sub",
	.Mul        = "mul",
	.When       = "when",
	.Unless     = "unless",
	.Call       = "call",
	.Guard      = "guard",
	.Byte_At    = "byte_at",
	.Panic      = "panic",
	.Defer_Push = "defer_push",
	.Return     = "return",
	.Some       = "some",
	.None       = "none",
	.Unwind     = "unwind",
	.Payload    = "payload",
	.Read       = "read",
	.Write      = "write",
	.Offset     = "offset",
	.Symbol     = "symbol",
	.Text       = "text",
	.Call_Ptr   = "call_ptr",
	.And        = "and",
	.Room       = "room",
	.Pair       = "pair",
	.Or         = "or",
	.Xor        = "xor",
	.Shl        = "shl",
	.Shr        = "shr",
	.Sar        = "sar",
	.Wmul       = "wmul",
	.Div        = "div",
	.Udiv       = "udiv",
	.Rem        = "rem",
	.Urem       = "urem",
	.Ult        = "ult",
	.Ule        = "ule",
	.At         = "at",
	.Extend     = "extend",
	.Float      = "float",
	.Convert    = "convert",
	.Trap       = "trap",
	.Swap       = "swap",
	.Cas        = "cas",
}

@(rodata)
LAB_KIND_NAMES := [Lab_Kind]string {
	.Void     = "void",
	.Bool     = "bool",
	.I64      = "i64",
	.Str      = "str",
	.Obj      = "obj",
	.Optional = "optional",
	.Slot     = "slot",
	.Addr     = "addr",
	.F64      = "f64",
	.Stack    = "stack",
	.Pair_F64 = "pair_f64",
	.F64_I64  = "f64_i64",
	.F64_F64  = "f64_f64",
	.Sret     = "sret",
}

// What a Float and a Convert do, by their `value`.
@(rodata)
LAB_FLOAT_NAMES := [?]string{"fadd", "fsub", "fmul", "fdiv", "flt", "fle", "feq", "fne"}
@(rodata)
LAB_CONVERT_NAMES := [?]string{"from_int", "to_int", "to_float"}

lab_op_name :: proc(op: Lab_Opcode) -> string {
	return int(op) < len(Lab_Opcode) ? LAB_OP_NAMES[op] : "?"
}

lab_kind_name :: proc(kind: Lab_Kind) -> string {
	return int(kind) < len(Lab_Kind) ? LAB_KIND_NAMES[kind] : "?"
}

show :: proc {
	show_function,
	show_inst,
	show_sig,
}

// The whole function. What a branch goes to has a `:` after its number.
show_function :: proc(f: ^Lab_Fn) -> string {
	target := make([]bool, len(f.code))
	for ins in f.code do if (ins.target != 0 || ins.op == .Jump) && int(ins.target) < len(f.code) do target[ins.target] = true
	b := strings.builder_make()
	put_sig(&b, &f.sig)
	if f.name != nil {
		fmt.sbprintf(&b, "  // %s", f.name)
		if f.file != nil do fmt.sbprintf(&b, " in %s", f.file)
	}
	strings.write_string(&b, "\n")
	digits := len(fmt.aprint(len(f.code))) + 2
	line := u32(0)
	for &ins, i in f.code {
		fmt.sbprintf(&b, "% *d%s", digits, i, target[i] ? ": " : "  ")
		put_inst(&b, f, &ins)
		if f.lines != nil && f.lines[i] != 0 && f.lines[i] != line {
			line = f.lines[i]
			fmt.sbprintf(&b, "  // line %d", line)
		}
		strings.write_string(&b, "\n")
	}
	return strings.to_string(b)
}

// One instruction, as `add %3, %4 -> 9: i64`: what's made has its kind after it, and a branch says where it goes.
show_inst :: proc(f: ^Lab_Fn, #any_int pc: int) -> string {
	b := strings.builder_make()
	put_inst(&b, f, &f.code[pc])
	return strings.to_string(b)
}

// `total(obj, i64) i64`
show_sig :: proc(sig: ^Lab_Sig) -> string {
	b := strings.builder_make()
	put_sig(&b, sig)
	return strings.to_string(b)
}

@(private = "file")
put_sig :: proc(b: ^strings.Builder, sig: ^Lab_Sig) {
	fmt.sbprintf(b, "%s(", sig.name == nil ? "?" : sig.name)
	for kind, i in sig.params[:min(sig.count, LAB_MAX_PARAMS)] do fmt.sbprintf(b, "%s%s", i == 0 ? "" : ", ", lab_kind_name(kind))
	fmt.sbprintf(b, ") %s", lab_kind_name(sig.result))
}

@(private = "file")
put_inst :: proc(b: ^strings.Builder, f: ^Lab_Fn, ins: ^Lab_Inst) {
	#partial switch ins.op {
	case .Float: fmt.sbprint(b, ins.value >= 0 && ins.value < len(LAB_FLOAT_NAMES) ? LAB_FLOAT_NAMES[ins.value] : "float?")
	case .Convert: fmt.sbprint(b, ins.value >= 0 && ins.value < len(LAB_CONVERT_NAMES) ? LAB_CONVERT_NAMES[ins.value] : "convert?")
	case: fmt.sbprint(b, lab_op_name(ins.op))
	}
	few := ins.few[0]
	goes := false
	#partial switch ins.op {
	case .Arg: fmt.sbprintf(b, " %d", ins.a)
	case .Const, .Room: fmt.sbprintf(b, " %d", ins.value)
	case .Literal: fmt.sbprintf(b, " %s", ins.text[0] == nil ? "null" : ins.text[0])
	case .Symbol: fmt.sbprintf(b, " %s%s", ins.text[0] == nil ? "null" : ins.text[0], ins.value == 1 ? " weak" : ins.value == 2 ? " thread" : "")
	case .Text:
		strings.write_string(b, " ")
		put_quoted(b, ins.text[0])
	case .Slot, .Load, .Some, .Payload: fmt.sbprintf(b, " %%%d", ins.a)
	case .Return: if f.sig.result != .Void do fmt.sbprintf(b, " %%%d", ins.a)
	case .Store, .Pair, .Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Ult, .Ule, .Udiv, .Urem: put_two(b, ins)
	case .Add, .Sub, .Mul:
		if few != 0 do put_width(b, few, ins.few[1] != 0)
		put_two(b, ins)
		goes = true
	case .And, .Or, .Xor, .Shl, .Shr, .Sar, .Wmul:
		if few != 0 do put_width(b, few)
		put_two(b, ins)
	case .Div, .Rem:
		if few != 0 do put_width(b, few, ins.few[1] != 0)
		put_two(b, ins)
	case .When, .Unless:
		fmt.sbprintf(b, " %%%d", ins.a)
		goes = true
	case .Jump, .Guard: goes = true
	case .Call, .Byte_At, .Panic:
		fmt.sbprintf(b, " %s", ins.callee != nil && ins.callee.name != nil ? ins.callee.name : "?")
		if ins.callee != nil do put_arguments(b, ins)
		goes = ins.op == .Byte_At
	case .Call_Ptr:
		fmt.sbprintf(b, " %%%d", ins.a)
		if ins.callee != nil do put_arguments(b, ins)
	case .Read:
		put_width(b, few, ins.few[1] != 0)
		fmt.sbprintf(b, "%s%%%d", ins.few[2] != 0 ? " atomic " : " ", ins.a)
		put_plus(b, ins.value)
	case .Write:
		put_width(b, few)
		fmt.sbprintf(b, " %%%d", ins.a)
		put_plus(b, ins.value)
		fmt.sbprintf(b, ", %%%d", ins.b)
	case .Offset:
		if few != 0 && ins.kind == .I64 do put_width(b, few)
		fmt.sbprintf(b, " %%%d + %%%d * %d", ins.a, ins.b, ins.value)
	case .At:
		fmt.sbprintf(b, " %%%d", ins.a)
		put_plus(b, ins.value)
	case .Extend:
		put_width(b, few, ins.value != 0)
		fmt.sbprintf(b, " %%%d", ins.a)
	case .Float:
		put_width(b, few)
		put_two(b, ins)
	case .Convert:
		if ins.value != 0 do put_width(b, few)
		put_width(b, ins.few[1])
		fmt.sbprintf(b, " %%%d", ins.a)
	case .Swap:
		if ins.value != 0 do strings.write_string(b, "_add")
		put_width(b, few)
		put_two(b, ins)
	case .Cas:
		put_width(b, few)
		fmt.sbprintf(b, " %%%d, %%%d to %%%d", ins.a, ins.few[1], ins.b)
	}
	if goes do fmt.sbprintf(b, " -> %d", ins.target)
	if ins.kind != .Void do fmt.sbprintf(b, ": %s", lab_kind_name(ins.kind))
}

@(private = "file")
put_two :: proc(b: ^strings.Builder, ins: ^Lab_Inst) {
	fmt.sbprintf(b, " %%%d, %%%d", ins.a, ins.b)
}

@(private = "file")
put_width :: proc(b: ^strings.Builder, bytes: u16, sign := false) {
	fmt.sbprintf(b, ".%d%s", bytes, sign ? "s" : "")
}

@(private = "file")
put_plus :: proc(b: ^strings.Builder, offset: i64) {
	if offset < 0 do fmt.sbprintf(b, " - %d", -u64(offset))
	else if offset > 0 do fmt.sbprintf(b, " + %d", offset)
}

@(private = "file")
put_arguments :: proc(b: ^strings.Builder, ins: ^Lab_Inst) {
	sig := ins.callee
	strings.write_string(b, "(")
	for kind, i in sig.params[:min(sig.count, LAB_MAX_PARAMS)] {
		if i > 0 do strings.write_string(b, ", ")
		if kind == .Addr {
			if i < 2 do put_quoted(b, ins.text[i])
			else do strings.write_string(b, "?")
			continue
		}
		if ins.args != nil do fmt.sbprintf(b, "%%%d", ins.args[i])
		else do strings.write_string(b, "?")
		// How it travels, where the value's own kind doesn't say.
		if kind == .F64 || kind == .Stack || kind == .Sret do fmt.sbprintf(b, " %s", lab_kind_name(kind))
	}
	strings.write_string(b, ")")
	if (ins.op == .Call || ins.op == .Call_Ptr) && ins.value != 0 do fmt.sbprintf(b, " variadic after %d", ins.value - 1)
	fmt.sbprintf(b, " %s", lab_kind_name(sig.result))
}

@(private = "file")
put_quoted :: proc(b: ^strings.Builder, text: cstring) {
	if text == nil {
		strings.write_string(b, "null")
		return
	}
	strings.write_byte(b, '"')
	for c in transmute([]u8)string(text) {
		if c == '"' || c == '\\' do strings.write_byte(b, '\\')
		if c >= 32 && c != 127 do strings.write_byte(b, c)
		else do fmt.sbprintf(b, "\\x%02x", c)
	}
	strings.write_byte(b, '"')
}
