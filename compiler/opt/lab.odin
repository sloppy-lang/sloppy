package opt

// What the compiler gives a writer: kit/lab.h, whose comments say what each operation does. It's the same in memory, so a module goes from one to the
// other as it is.

LAB_MAX_PARAMS :: 32
LAB_VERSION :: 12

Lab_Kind :: enum u8 {Void, Bool, I64, Str, Obj, Optional, Slot, Addr, F64, Stack, Pair_F64, F64_I64, F64_F64, Sret}

Lab_Opcode :: enum u8 {
	Arg, Const, Literal, Slot, Load, Store, Loop, Jump,
	Lt, Le, Gt, Ge, Eq, Ne, Add, Sub, Mul,
	When, Unless, Call, Guard, Byte_At, Panic, Defer_Push,
	Return, Some, None, Unwind, Payload,
	Read, Write, Offset, Symbol, Text, Call_Ptr, And, Room, Pair,
	Or, Xor, Shl, Shr, Sar, Wmul, Div, Udiv, Rem, Urem, Ult, Ule, At, Extend, Float, Convert, Trap, Swap, Cas,
}

Lab_Sig :: struct {
	name:   cstring,
	result: Lab_Kind,
	count:  u8,
	params: [LAB_MAX_PARAMS]Lab_Kind,
}

Lab_Inst :: struct {
	op:           Lab_Opcode,
	kind:         Lab_Kind,
	a, b, target: u16,
	value:        i64,
	callee:       ^Lab_Sig,
	text:         [2]cstring,
	args:         [^]u16, // `few` of this instruction, or a longer list
	few:          [12]u16,
}

// The compiler verifies the instructions. Both native paths still have
// to check the pointers and counts that come across the writer ABI.
lab_named :: #force_inline proc(name: cstring) -> bool {
	return name != nil && (^u8)(name)^ != 0
}

lab_has_signature :: #force_inline proc(ins: ^Lab_Inst) -> bool {
	sig := ins.callee
	return sig != nil && sig.count <= LAB_MAX_PARAMS && (ins.op == .Call_Ptr || lab_named(sig.name))
}

Lab_Fn :: struct {
	sig:        Lab_Sig,
	code:       []Lab_Inst,
	file:       cstring, // nil, or the source file it was lowered from
	name:       cstring, // nil, or what the source calls it, for a debugger
	lines:      [^]u32, // nil, or the line of each instruction, 0 for that of the one before
	names:      [^]Lab_Name, // with lines, its parameters and locals that have names in the source
	name_count: uintptr,
}

// How a debugger is to show a word that has no type.
Lab_Shown :: enum u8 {None, Int, Bool, Float, String, Object, Unsigned, Float32}

Lab_Name :: struct {
	name:                    cstring,
	value:                   u16,
	shown:                   Lab_Shown,
	local:                   bool,
	line:                    u32,
	type:                    u32, // 0, or 1 + its index in Lab_Module.types
	more_count, gone_count:  u16,
	more:                    [^]u16, // the words after its first
	gone:                    [^]u16, // the instructions after which it's moved out
	scope_head, scope_last:  u16, // the loop it's seen in, when scope_last isn't 0
	_:                       u32,
}

Lab_Type_Kind :: enum u8 {Base, Pointer, Struct, Union, Typedef}

Lab_Type :: struct {
	name:                   cstring,
	kind:                   Lab_Type_Kind,
	shown:                  Lab_Shown,
	_:                      u16,
	size, of, member_count: u32,
	members:                [^]Lab_Member,
}

Lab_Member :: struct {
	name:         cstring,
	type, offset: u32,
}

Lab_Module :: struct {
	version, inst_size: u32,
	functions:          []Lab_Fn,
	types:              []Lab_Type,
}

// For lab_emit_release_parts_with. Writers that run their own passes
// take the original module and need only the link inputs.
Lab_Release :: struct {
	runtime:      cstring,
	others:       [^]cstring,
	other_count:  uintptr,
	optimized:    b32,
	narrow:       [^]cstring,
	narrow_count: uintptr,
}

when size_of(rawptr) == 8 {
	#assert(size_of(Lab_Sig) == 48 && size_of(Lab_Inst) == 72 && size_of(Lab_Fn) == 104)
	#assert(size_of(Lab_Name) == 48 && size_of(Lab_Type) == 32 && size_of(Lab_Member) == 16 && size_of(Lab_Module) == 40)
	#assert(size_of(Lab_Release) == 48)
}
