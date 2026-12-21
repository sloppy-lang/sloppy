package sloppy

// The Linux x86-64 lab ABI, version 10 (sloppy-dev/spikes/speed-lab/ir/inproc/lab.h).
// Only verified modules cross this boundary. Ownership, layout and defer
// obligations have been checked; the writer needs ordinary ABI calls.
// Version 9 gives each function its source file and each instruction its line,
// and 10 a `-g` build's names their types, from a table of the module's.
LAB_ABI :: 12
Lab_ABI_Kind :: enum u8 {Void, Bool, I64, Str, Obj, Optional, Slot, Addr, F64, Stack, Pair_F64, F64_I64, F64_F64, Sret}
Lab_ABI_Opcode :: enum u8 {
	Arg, Const, Literal, Slot, Load, Store, Loop, Jump,
	Lt, Le, Gt, Ge, Eq, Ne, Add, Sub, Mul,
	When, Unless, Call, Guard, Byte_At, Panic, Defer_Push,
	Return, Some, None, Unwind, Payload,
	Read, Write, Offset, Symbol, Text, Call_Ptr, And, Room, Pair,
	Or, Xor, Shl, Shr, Sar, Wmul, Div, Udiv, Rem, Urem, Ult, Ule, At, Extend, Float, Convert, Trap, Swap, Cas,
	// Only while packing: lab_expand writes these as the operations above.
	Nothing, Read_Kept, Exchange, Indirect,
}

Lab_ABI_Sig :: struct {
	name: cstring,
	result: Lab_ABI_Kind,
	count: u8,
	params: [LAB_MAX_PARAMS]Lab_ABI_Kind,
}

Lab_ABI_Inst :: struct {
	op: Lab_ABI_Opcode,
	kind: Lab_ABI_Kind,
	a, b, target: u16,
	value: i64,
	callee: ^Lab_ABI_Sig,
	text: [2]cstring,
	args: [^]u16, // `few` of this instruction, or a longer list
	few: [12]u16, // keeps the size of Lab_Op, so packing can reuse its memory
}

Lab_ABI_Fn :: struct {
	sig: Lab_ABI_Sig,
	code: []Lab_ABI_Inst,
	file: cstring, // nil, or the source file it was lowered from
	name: cstring, // nil, or what the source calls it, for a debugger
	lines: [^]u32, // nil, or the line of each instruction, 0 for that of the one before
	names: [^]Lab_ABI_Name, // with lines, its parameters and locals that have names in the source
	name_count: uintptr,
}

// A parameter or local, as `Lab_Name`: the instruction whose value it is, or the slot that holds it, and from 10 its type and the
// words after its first.
Lab_ABI_Name :: struct {
	name: cstring,
	value: u16,
	shown: Lab_Shown,
	local: bool,
	line: u32,
	type: u32, // 0, or 1 + its index in Lab_ABI_Module.types
	more_count, gone_count: u16,
	more: [^]u16, // the words after its first
	gone: [^]u16, // the instructions after which it's moved out
	scope_head, scope_last: u16, // the loop it's seen in, when scope_last isn't 0: see lab_name_scope
	_: u32,
}

// A type a debugger is told of, as `Lab_Debug_Type`.
Lab_ABI_Type :: struct {
	name: cstring,
	kind: Lab_Debug_Kind,
	shown: Lab_Shown,
	_: u16,
	size, of, member_count: u32,
	members: [^]Lab_ABI_Member,
}

Lab_ABI_Member :: struct {
	name: cstring,
	type, offset: u32,
}

Lab_ABI_Module :: struct {
	version, inst_size: u32,
	functions: []Lab_ABI_Fn,
	types: []Lab_ABI_Type,
}

when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
	#assert(size_of(Lab_ABI_Sig) == 48 && size_of(Lab_ABI_Inst) == 72 && size_of(Lab_Op) == 72)
	#assert(size_of(Lab_ABI_Fn) == 104 && size_of(Lab_ABI_Name) == 48 && size_of(Lab_ABI_Module) == 40)
	#assert(size_of(Lab_ABI_Type) == 32 && size_of(Lab_ABI_Member) == 16)
}
