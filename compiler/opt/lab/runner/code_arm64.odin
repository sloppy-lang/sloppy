#+build linux arm64
package main

import "base:intrinsics"
import "core:c/libc"
import "core:fmt"
import "core:rexcode/isa/arm64"

MACHINE :: 183 // Elf_Header.machine
INT_REGISTERS :: 8

@(private = "file")
X0, X1, X2, X8, X9, X10 :: arm64.X0, arm64.X1, arm64.X2, arm64.X8, arm64.X9, arm64.X10
@(private = "file")
X16, X17, X19, X29, X30, SP :: arm64.X16, arm64.X17, arm64.X19, arm64.X29, arm64.X30, arm64.SP
@(private = "file")
Register :: arm64.Register

// x19 to x28, and the low halves of v8 to v15. Nobody looks at the frame pointer, x29.
KEPT_COUNT :: 18
@(private = "file")
kept_register :: proc(i: int) -> Register {
	return i < 10 ? x(19 + i) : d(8 + i - 10)
}
@(rodata)
KEPT_FILL := [KEPT_COUNT]u64 {
	0x1b1b, 0x1b1c, 0x1b1d, 0x1b1e, 0x1b1f, 0x1b20, 0x1b21, 0x1b22, 0x1b23, 0x1b24,
	0x1b1b, 0x1b1c, 0x1b1d, 0x1b1e, 0x1b1f, 0x1b20, 0x1b21, 0x1b22,
}

Piece :: [dynamic]arm64.Instruction

// Writes a piece as the machine reads it, and says how long that is.
assemble :: proc(piece: []arm64.Instruction, into: []u8) -> int {
	left: [dynamic]arm64.Relocation
	errors: [dynamic]arm64.Error
	size, fine := arm64.encode(piece, nil, into, &left, &errors)
	fmt.assertf(fine && len(left) == 0, "%v", errors)
	return int(size)
}

// An instruction, with what it writes to before what it reads, but for a STR.
@(private = "file")
put :: proc {
	put_alone,
	put_one,
	put_two,
	put_memory,
	put_number,
}
@(private = "file")
put_alone :: proc(to: ^Piece, what: arm64.Mnemonic) {
	append(to, arm64.inst_none(what))
}
@(private = "file")
put_one :: proc(to: ^Piece, what: arm64.Mnemonic, register: Register) {
	append(to, arm64.inst_r(what, register))
}
@(private = "file")
put_two :: proc(to: ^Piece, what: arm64.Mnemonic, into, from: Register) {
	append(to, arm64.inst_r_r(what, into, from))
}
@(private = "file")
put_memory :: proc(to: ^Piece, what: arm64.Mnemonic, register: Register, at: arm64.Memory) {
	append(to, arm64.inst_ldst(what, register, at))
}
@(private = "file")
put_number :: proc(to: ^Piece, what: arm64.Mnemonic, into, from: Register, number: i64) {
	append(to, arm64.inst_r_r_i(what, into, from, number))
}

// A number that no single instruction has room for.
@(private = "file")
put_word :: proc(to: ^Piece, into: Register, number: u64) {
	for i in 0 ..< 4 do append(to, arm64.inst_mov_imm(i == 0 ? .MOVZ : .MOVK, into, i64(u16(number >> uint(16 * i))), u8(i)))
}

// The word `i` of what's `offset` bytes after a register's address.
@(private = "file")
at :: proc(base: Register, offset: uintptr, i := 0) -> arm64.Memory {
	return arm64.mem_offset(base, i32(offset) + 8 * i32(i))
}

@(private = "file")
x :: proc(i: int) -> Register {
	return arm64.x_reg(u8(i))
}
@(private = "file")
d :: proc(i: int) -> Register {
	return arm64.d_reg(u8(i))
}
@(private = "file")
v :: proc(i: int) -> Register {
	return arm64.v_reg(u8(i))
}

write_enter :: proc(to: ^Piece) {
	FRAME :: 16 + (KEPT_COUNT + 2) * 8 // for x29 and x30, for what's kept, and for `current`, with a word to spare
	for i in 0 ..< KEPT_COUNT do put(to, .STR, kept_register(i), at(X0, offset_of(Invoke, our_kept), i))
	put(to, .STR, X29, at(X0, offset_of(Invoke, our_frame)))
	put(to, .STR, X30, at(X0, offset_of(Invoke, our_place)))
	put(to, .ADD, X9, SP, 0)
	put(to, .STR, X9, at(X0, offset_of(Invoke, our_stack)))
	append(to, arm64.inst_ldp_stp(.STP, X29, X30, arm64.mem_pre(SP, -FRAME)))
	for i in 0 ..< KEPT_COUNT do put(to, .STR, kept_register(i), at(SP, 16, i))
	put_word(to, X9, u64(uintptr(&current)))
	put(to, .LDR, X10, at(X9, 0))
	put(to, .STR, X10, at(SP, 16, KEPT_COUNT))
	put(to, .STR, X0, at(X9, 0))
	put(to, .ADD, X19, X0, 0)
	put(to, .LDR, X2, at(X19, offset_of(Invoke, stack_size)))
	append(to, arm64.inst_sub_r_r_ex(SP, SP, X2, .UXTX, 0))
	put(to, .ADD, X0, SP, 0)
	put(to, .ADD, X1, X19, i64(offset_of(Invoke, stack)))
	put_word(to, X9, u64(uintptr(rawptr(libc.memcpy))))
	put(to, .BLR, X9)
	put(to, .ADD, X16, X19, 0)
	for i in 0 ..< 8 do put(to, .LDR, d(i), at(X16, offset_of(Invoke, floats), i))
	for i in 0 ..< KEPT_COUNT do put(to, .LDR, kept_register(i), at(X16, offset_of(Invoke, kept), i))
	put(to, .LDR, X8, at(X16, offset_of(Invoke, sret)))
	put(to, .LDR, X17, at(X16, offset_of(Invoke, function)))
	put_word(to, X9, 0xa9a9a9a9a9a9a9a9)
	for i in 10 ..< 16 do put(to, .MOV, x(i), X9)
	for i in 0 ..< 8 do put(to, .LDR, x(i), at(X16, offset_of(Invoke, ints), i))
	put(to, .BLR, X17)
	put_word(to, X9, u64(uintptr(&current)))
	put(to, .LDR, X16, at(X9, 0))
	for i in 0 ..< 2 {
		put(to, .STR, x(i), at(X16, offset_of(Invoke, out), i))
		put(to, .STR, d(i), at(X16, offset_of(Invoke, floats_out), i))
	}
	for i in 0 ..< KEPT_COUNT do put(to, .STR, kept_register(i), at(X16, offset_of(Invoke, kept), i))
	put(to, .LDR, X10, at(X16, offset_of(Invoke, our_stack)))
	put(to, .SUB, SP, X10, FRAME)
	put(to, .LDR, X10, at(SP, 16, KEPT_COUNT))
	put(to, .STR, X10, at(X9, 0))
	for i in 0 ..< KEPT_COUNT do put(to, .LDR, kept_register(i), at(SP, 16, i))
	append(to, arm64.inst_ldp_stp(.LDP, X29, X30, arm64.mem_post(SP, FRAME)))
	put(to, .RET)
}

// Goes on after the call of `enter` that was given this Invoke.
write_leave :: proc(to: ^Piece) {
	for i in 0 ..< KEPT_COUNT do put(to, .LDR, kept_register(i), at(X0, offset_of(Invoke, our_kept), i))
	put(to, .LDR, X29, at(X0, offset_of(Invoke, our_frame)))
	put(to, .LDR, X30, at(X0, offset_of(Invoke, our_place)))
	put(to, .LDR, X9, at(X0, offset_of(Invoke, our_stack)))
	put(to, .ADD, SP, X9, 0)
	put(to, .RET)
}

// Comes from a Stub, with the number of the symbol in x17.
write_stub :: proc(to: ^Piece) {
	append(to, arm64.inst_ldp_stp(.STP, X29, X30, arm64.mem_pre(SP, -16)))
	put(to, .ADD, X29, SP, 0)
	put(to, .SUB, SP, SP, size_of(Outside))
	for i in 0 ..< 8 {
		put(to, .STR, x(i), at(SP, offset_of(Outside, ints), i))
		put(to, .STR, d(i), at(SP, offset_of(Outside, floats), i))
	}
	put(to, .STR, X8, at(SP, offset_of(Outside, sret)))
	put(to, .STR, X17, at(SP, offset_of(Outside, symbol)))
	put(to, .ADD, X9, X29, 16)
	put(to, .STR, X9, at(SP, offset_of(Outside, stack)))
	put(to, .ADD, X0, SP, 0)
	put_word(to, X9, u64(uintptr(rawptr(outside))))
	put(to, .BLR, X9)
	for i in 0 ..< 2 {
		put(to, .LDR, x(i), at(SP, offset_of(Outside, out), i))
		put(to, .LDR, d(i), at(SP, offset_of(Outside, floats_out), i))
	}
	put_word(to, X2, 0xc3c3c3c3c3c3c3c3)
	for i in 3 ..< 18 do put(to, .MOV, x(i), X2)
	// A function leaves only the low halves of v8 to v15 as they were.
	for i in 2 ..< 32 do append(to, i >= 8 && i < 16 ? arm64.inst_ins_ved_i_r(v(i), 1, X2) : arm64.inst_dup_v2d_r(v(i), X2))
	put(to, .ADD, SP, X29, 0)
	append(to, arm64.inst_ldp_stp(.LDP, X29, X30, arm64.mem_post(SP, 16)))
	put(to, .RET)
}

write_thread_pointer :: proc(to: ^Piece) {
	append(to, arm64.inst_mrs_r_s(X0, arm64.TPIDR_EL0))
	put(to, .RET)
}

// What an outside function is to an object: code that goes to `to` with its number in a register.
Stub :: struct {
	code: [4]u32, // movz w17, its low half; movk w17, its high half, lsl 16; ldr x16, 8; br x16
	to:   u64,
	_:    u64,
}
#assert(size_of(Stub) == 32)

make_stub :: proc(number: u32, to: u64) -> Stub {
	return {code = {0x52800011 | (number & 0xffff) << 5, 0x72a00011 | (number >> 16) << 5, 0x58000050, 0xd61f0200}, to = to}
}

// Has the machine see code that was just written, which on ARM64 it doesn't by itself.
clear_cache :: proc(memory: []u8) {
	__clear_cache(raw_data(memory), raw_data(memory[len(memory):]))
}

foreign import c_library "system:c"
@(private = "file", default_calling_convention = "c")
foreign c_library {
	// It's in what a C compiler links with every program.
	__clear_cache :: proc(from, to: rawptr) ---
}

// Puts an address into what was loaded, and says if it knows how to and there's room for it.
relocate :: proc(program: ^Program, at: rawptr, kind: u32, symbol: u64, add: i64) -> bool {
	// As ELF has them, after R_AARCH64_.
	NONE, ABS64, ABS32, PREL64, PREL32 :: 0, 257, 258, 260, 261
	ADR_PREL_LO21, ADR_PREL_PG_HI21, ADD_ABS_LO12_NC :: 274, 275, 277
	LDST8_ABS_LO12_NC, LDST16_ABS_LO12_NC, LDST32_ABS_LO12_NC, LDST64_ABS_LO12_NC, LDST128_ABS_LO12_NC :: 278, 284, 285, 286, 299
	TSTBR14, CONDBR19, JUMP26, CALL26 :: 279, 280, 282, 283
	ADR_GOT_PAGE, LD64_GOT_LO12_NC :: 311, 312
	TLSIE_ADR_GOTTPREL_PAGE21, TLSIE_LD64_GOTTPREL_LO12_NC, TLSLE_ADD_TPREL_HI12, TLSLE_ADD_TPREL_LO12_NC, TLSLE_LDST8_TPREL_LO12_NC :: 541, 542, 549, 551, 553
	put_64 :: proc(at: rawptr, n: u64) -> bool {
		intrinsics.unaligned_store((^u64)(at), n)
		return true
	}
	put_32 :: proc(at: rawptr, n: u64) {
		intrinsics.unaligned_store((^u32)(at), u32(n))
	}
	// Writes the low bits of a number into an instruction.
	field :: proc(at: rawptr, n: u64, bits, shift: uint) -> bool {
		mask := (u32(1) << bits - 1) << shift
		instruction := (^u32)(at)
		instruction^ = instruction^ &~ mask | u32(n << shift) & mask
		return true
	}
	low_12 :: proc(at: rawptr, n: u64, shift: uint) -> bool {
		return n & (1 << shift - 1) == 0 && field(at, n & 4095 >> shift, 12, 10)
	}
	// An ADR's or ADRP's number, whose lowest two bits are in a place of their own.
	split_21 :: proc(at: rawptr, n: i64) -> bool {
		field(at, u64(n), 2, 29)
		return field(at, u64(n) >> 2, 19, 5) && n >= -(1 << 20) && n < 1 << 20
	}
	page :: proc(at: rawptr, to: u64) -> bool {
		return split_21(at, i64(to &~ 4095 - u64(uintptr(at)) &~ 4095) >> 12)
	}
	branch :: proc(at: rawptr, to: u64, bits, shift: uint) -> bool {
		by := i64(to - u64(uintptr(at)))
		most := i64(1) << (bits + 1)
		return by & 3 == 0 && by >= -most && by < most && field(at, u64(by) >> 2, bits, shift)
	}
	place := u64(uintptr(at))
	value := symbol + u64(add)
	offset := value - code.thread_pointer()
	switch kind {
	case NONE: return true
	case ABS64: return put_64(at, value)
	case PREL64: return put_64(at, value - place)
	case ABS32:
		put_32(at, value)
		return value >> 32 == 0
	case PREL32:
		put_32(at, value - place)
		return u64(i64(i32(value - place))) == value - place
	case CALL26, JUMP26: return branch(at, value, 26, 0)
	case CONDBR19: return branch(at, value, 19, 5)
	case TSTBR14: return branch(at, value, 14, 5)
	case ADR_PREL_LO21: return split_21(at, i64(value - place))
	case ADR_PREL_PG_HI21: return page(at, value)
	case ADD_ABS_LO12_NC, LDST8_ABS_LO12_NC: return low_12(at, value, 0)
	case LDST16_ABS_LO12_NC: return low_12(at, value, 1)
	case LDST32_ABS_LO12_NC: return low_12(at, value, 2)
	case LDST64_ABS_LO12_NC: return low_12(at, value, 3)
	case LDST128_ABS_LO12_NC: return low_12(at, value, 4)
	case ADR_GOT_PAGE: return page(at, table_entry(program, value))
	case LD64_GOT_LO12_NC: return low_12(at, table_entry(program, value), 3)
	case TLSIE_ADR_GOTTPREL_PAGE21: return page(at, table_entry(program, offset))
	case TLSIE_LD64_GOTTPREL_LO12_NC: return low_12(at, table_entry(program, offset), 3)
	case TLSLE_ADD_TPREL_HI12: return field(at, offset >> 12, 12, 10)
	case TLSLE_ADD_TPREL_LO12_NC, TLSLE_LDST8_TPREL_LO12_NC: return field(at, offset & 4095, 12, 10)
	}
	return false
}
