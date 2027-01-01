#+build linux amd64
package main

import "base:intrinsics"
import "core:fmt"
import "core:rexcode/isa/x86"

MACHINE :: 62 // Elf_Header.machine
INT_REGISTERS :: 6

@(private = "file")
RAX, RCX, RDX, RBX, RSP, RBP, RSI, RDI :: x86.RAX, x86.RCX, x86.RDX, x86.RBX, x86.RSP, x86.RBP, x86.RSI, x86.RDI
@(private = "file")
R8, R9, R10, R11, R12, R13, R14, R15 :: x86.R8, x86.R9, x86.R10, x86.R11, x86.R12, x86.R13, x86.R14, x86.R15
@(private = "file")
Register :: x86.Register

@(private = "file", rodata)
INTS := [INT_REGISTERS]Register{RDI, RSI, RDX, RCX, R8, R9}
@(private = "file", rodata)
KEPT := [KEPT_COUNT]Register{RBP, RBX, R12, R13, R14, R15}
KEPT_COUNT :: 6
@(rodata)
KEPT_FILL := [KEPT_COUNT]u64 {
	0x2b2b2b2b2b2b2b2b, 0x1b1b1b1b1b1b1b1b, 0x3b3b3b3b3b3b3b3b, 0x4b4b4b4b4b4b4b4b, 0x5b5b5b5b5b5b5b5b, 0x6b6b6b6b6b6b6b6b,
}

Piece :: [dynamic]x86.Instruction

// Writes a piece as the machine reads it, and says how long that is.
assemble :: proc(piece: []x86.Instruction, into: []u8) -> int {
	left: [dynamic]x86.Relocation
	errors: [dynamic]x86.Error
	size, fine := x86.encode(piece, nil, into, &left, &errors)
	fmt.assertf(fine && len(left) == 0, "%v", errors)
	return int(size)
}

// An instruction, with what it writes to before what it reads.
@(private = "file")
put :: proc {
	put_alone,
	put_one,
	put_two,
	put_load,
	put_store,
	put_number,
	put_memory,
}
@(private = "file")
put_alone :: proc(to: ^Piece, what: x86.Mnemonic) {
	append(to, x86.inst_none(what))
}
@(private = "file")
put_one :: proc(to: ^Piece, what: x86.Mnemonic, register: Register) {
	append(to, x86.inst_r(what, register))
}
@(private = "file")
put_two :: proc(to: ^Piece, what: x86.Mnemonic, into, from: Register) {
	append(to, x86.inst_r_r(what, into, from))
}
@(private = "file")
put_load :: proc(to: ^Piece, what: x86.Mnemonic, into: Register, from: x86.Memory) {
	append(to, x86.inst_r_m(what, into, from, 8))
}
@(private = "file")
put_store :: proc(to: ^Piece, what: x86.Mnemonic, into: x86.Memory, from: Register) {
	append(to, x86.inst_m_r(what, into, 8, from))
}
@(private = "file")
put_number :: proc(to: ^Piece, what: x86.Mnemonic, into: Register, number: u64, size: u8 = 8) {
	append(to, x86.inst_r_i(what, into, i64(number), size))
}
@(private = "file")
put_memory :: proc(to: ^Piece, what: x86.Mnemonic, at: x86.Memory) {
	append(to, x86.inst_m(what, at, 8))
}

// The word `i` of what's `offset` bytes after a register's address.
@(private = "file")
at :: proc(base: Register, offset: uintptr, i := 0) -> x86.Memory {
	return x86.mem_base_disp(base, i32(offset) + 8 * i32(i))
}

@(private = "file")
xmm :: proc(i: int) -> Register {
	return x86.XMM0 + Register(i)
}

write_enter :: proc(to: ^Piece) {
	for register, i in KEPT do put(to, .MOV, at(RDI, offset_of(Invoke, our_kept), i), register)
	put(to, .MOV, RAX, at(RSP, 0))
	put(to, .MOV, at(RDI, offset_of(Invoke, our_place)), RAX)
	put(to, .MOV, at(RDI, offset_of(Invoke, our_stack)), RSP)
	for register in KEPT do put(to, .PUSH, register)
	put(to, .MOV, RAX, u64(uintptr(&current)))
	put(to, .PUSH, at(RAX, 0))
	put(to, .MOV, at(RAX, 0), RDI)
	put(to, .MOV, R11, RDI)
	put(to, .MOV, RCX, at(R11, offset_of(Invoke, stack_size)))
	put(to, .SUB, RSP, RCX)
	put(to, .MOV, RDI, RSP)
	put(to, .LEA, RSI, at(R11, offset_of(Invoke, stack)))
	put(to, .CLD)
	copies := x86.inst_none(.MOVSB)
	copies.flags.rep = .REP
	append(to, copies)
	for i in 0 ..< 8 do put(to, .MOVSD, xmm(i), at(R11, offset_of(Invoke, floats), i))
	for register, i in INTS do put(to, .MOV, register, at(R11, offset_of(Invoke, ints), i))
	for register, i in KEPT do put(to, .MOV, register, at(R11, offset_of(Invoke, kept), i))
	put(to, .MOV, RAX, 0x7b7b7b7b7b7b7b7b)
	put(to, .MOV, R10, RAX)
	put(to, .CALL, at(R11, offset_of(Invoke, function)))
	put(to, .MOV, RCX, u64(uintptr(&current)))
	put(to, .MOV, R11, at(RCX, 0))
	put(to, .MOV, at(R11, offset_of(Invoke, out), 0), RAX)
	put(to, .MOV, at(R11, offset_of(Invoke, out), 1), RDX)
	for i in 0 ..< 2 do put(to, .MOVSD, at(R11, offset_of(Invoke, floats_out), i), xmm(i))
	for register, i in KEPT do put(to, .MOV, at(R11, offset_of(Invoke, kept), i), register)
	put(to, .MOV, RSP, at(R11, offset_of(Invoke, our_stack)))
	put(to, .SUB, RSP, 8 * (KEPT_COUNT + 1), 1)
	put(to, .POP, at(RCX, 0))
	#reverse for register in KEPT do put(to, .POP, register)
	put(to, .RET)
}

// Goes on after the call of `enter` that was given this Invoke.
write_leave :: proc(to: ^Piece) {
	for register, i in KEPT do put(to, .MOV, register, at(RDI, offset_of(Invoke, our_kept), i))
	put(to, .MOV, RSP, at(RDI, offset_of(Invoke, our_stack)))
	put(to, .ADD, RSP, 8, 1)
	put(to, .JMP, at(RDI, offset_of(Invoke, our_place)))
}

// Comes from a Stub, with the number of the symbol in r11.
write_stub :: proc(to: ^Piece) {
	put(to, .PUSH, RBP)
	put(to, .MOV, RBP, RSP)
	put(to, .SUB, RSP, size_of(Outside), 4)
	for register, i in INTS do put(to, .MOV, at(RSP, offset_of(Outside, ints), i), register)
	for i in 0 ..< 8 do put(to, .MOVSD, at(RSP, offset_of(Outside, floats), i), xmm(i))
	put(to, .MOV, at(RSP, offset_of(Outside, symbol)), R11)
	put(to, .MOV, at(RSP, offset_of(Outside, floats_used)), RAX)
	put(to, .LEA, RAX, at(RBP, 16))
	put(to, .MOV, at(RSP, offset_of(Outside, stack)), RAX)
	put(to, .MOV, RDI, RSP)
	put(to, .AND, RSP, ~u64(15), 1)
	put(to, .MOV, RAX, u64(uintptr(rawptr(outside))))
	put(to, .CALL, RAX)
	put(to, .LEA, RCX, x86.mem_base_disp(RBP, -size_of(Outside)))
	put(to, .MOV, RAX, at(RCX, offset_of(Outside, out), 0))
	put(to, .MOV, RDX, at(RCX, offset_of(Outside, out), 1))
	for i in 0 ..< 2 do put(to, .MOVSD, xmm(i), at(RCX, offset_of(Outside, floats_out), i))
	put(to, .MOV, RCX, 0xc3c3c3c3c3c3c3c3)
	for register in ([]Register{RSI, RDI, R8, R9, R10, R11}) do put(to, .MOV, register, RCX)
	for i in 2 ..< 16 do put(to, .MOVQ, xmm(i), RCX)
	put(to, .LEAVE)
	put(to, .RET)
}

write_thread_pointer :: proc(to: ^Piece) {
	FS :: 5
	load := x86.inst_r_m(.MOV, RAX, x86.mem_make(x86.NONE, x86.NONE, 1, 0, x86.NONE), 8)
	load.flags.segment = FS
	append(to, load)
	put(to, .RET)
}

// What an outside function is to an object: code that goes to `to` with its number in a register.
Stub :: struct #packed {
	move:   [2]u8, // mov r11d, number
	number: u32,
	jump:   [8]u8, // jmp [rip + 2], and two bytes that nothing comes to
	to:     u64,
	_:      [10]u8,
}
#assert(size_of(Stub) == 32)

make_stub :: proc(number: u32, to: u64) -> Stub {
	return {move = {0x41, 0xbb}, number = number, jump = {0xff, 0x25, 2, 0, 0, 0, 0xcc, 0xcc}, to = to}
}

// Code that was written is there at once.
clear_cache :: proc(memory: []u8) {}

// Puts an address into what was loaded, and says if it knows how to and there's room for it.
relocate :: proc(program: ^Program, at: rawptr, kind: u32, symbol: u64, add: i64) -> bool {
	// As ELF has them, after R_X86_64_. Its 64, 32 and 32S are addresses.
	NONE, ADDRESS_64, PC32, PLT32, GOTPCREL, ADDRESS_32, ADDRESS_32S, TPOFF64, GOTTPOFF, TPOFF32, PC64, GOTPCRELX, REX_GOTPCRELX ::
		0, 1, 2, 4, 9, 10, 11, 18, 22, 23, 24, 41, 42
	put_64 :: proc(at: rawptr, n: u64) -> bool {
		intrinsics.unaligned_store((^u64)(at), n)
		return true
	}
	put_32 :: proc(at: rawptr, n: u64) -> bool {
		intrinsics.unaligned_store((^u32)(at), u32(n))
		return u64(i64(i32(n))) == n
	}
	place := u64(uintptr(at))
	value := symbol + u64(add)
	switch kind {
	case NONE: return true
	case ADDRESS_64: return put_64(at, value)
	case PC64: return put_64(at, value - place)
	case ADDRESS_32:
		put_32(at, value)
		return value >> 32 == 0
	case ADDRESS_32S: return put_32(at, value)
	case PC32, PLT32: return put_32(at, value - place)
	case GOTPCREL, GOTPCRELX, REX_GOTPCRELX: return put_32(at, table_entry(program, symbol) + u64(add) - place)
	case TPOFF32: return put_32(at, value - code.thread_pointer())
	case TPOFF64: return put_64(at, value - code.thread_pointer())
	case GOTTPOFF: return put_32(at, table_entry(program, symbol - code.thread_pointer()) + u64(add) - place)
	}
	return false
}
