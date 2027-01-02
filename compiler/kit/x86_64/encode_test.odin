package x86_64

import "core:testing"
import "../../opt"
import "../elf"

@(test)
encoding :: proc(t: ^testing.T) {
	expect :: proc(t: ^testing.T, o: ^Object, bytes: []u8, loc := #caller_location) {
		testing.expect_value(t, string(o.text[:]), string(bytes), loc = loc)
		clear(&o.text)
	}
	o: Object
	defer delete(o.text)
	defer delete(o.references)
	// Byte registers that need REX, r12 and r13 as bases, both
	// displacement sizes and constants around the signed 32-bit limit.
	store_reg(&o, indirect(R12), SI, 1)
	expect(t, &o, {0x41, 0x88, 0x34, 0x24})
	store_reg(&o, indirect(AX), DI, 1)
	expect(t, &o, {0x40, 0x88, 0x38})
	ins(&o, 0x0f90 | OVERFLOW, 0, direct(DI), false, true)
	expect(t, &o, {0x40, 0x0f, 0x90, 0xc7})
	extend(&o, SI, direct(DI), 1, false)
	expect(t, &o, {0x40, 0x0f, 0xb6, 0xf7})
	extend(&o, R8, indirect(R13), 1, false)
	expect(t, &o, {0x45, 0x0f, 0xb6, 0x45, 0})
	ins(&o, 0x8b, R15, indirect(R12, -128, R9, 3))
	expect(t, &o, {0x4f, 0x8b, 0x7c, 0xcc, 0x80})
	ins(&o, 0x8b, CX, indirect(SP, 128))
	expect(t, &o, {0x48, 0x8b, 0x8c, 0x24, 0x80, 0, 0, 0})
	immediate(&o, R8, -0x80000000)
	expect(t, &o, {0x49, 0xc7, 0xc0, 0, 0, 0, 0x80})
	immediate(&o, R9, 0)
	expect(t, &o, {0x45, 0x31, 0xc9})
	immediate(&o, R8, 0x80000000)
	expect(t, &o, {0x41, 0xb8, 0, 0, 0, 0x80})
	immediate(&o, R8, -0x80000001)
	expect(t, &o, {0x49, 0xb8, 255, 255, 255, 127, 255, 255, 255, 255})
	compare_immediate(&o, indirect(R12), 1, 255)
	expect(t, &o, {0x41, 0x80, 0x3c, 0x24, 255})
	compare_immediate(&o, indirect(DI), 4, 0x80000000)
	expect(t, &o, {0x81, 0x3f, 0, 0, 0, 128})
	store_immediate(&o, indirect(R13), 2, 0xabcd)
	expect(t, &o, {0x66, 0x41, 0xc7, 0x45, 0, 0xcd, 0xab})
	ins(&o, 0xff, 1, indirect(SP, 16, R12, 3, 7))
	expect(t, &o, {0x64, 0x4a, 0xff, 0x0c, 0xe5, 0, 0, 0, 0})
	testing.expect(t, len(o.references) == 1 && o.references[0] == elf.Rela{5, TPOFF32, 7, 16})
	// All ten bytes of the reservation, with a field on each side.
	emit_byte(&o, 0x90)
	ins(&o, 0x0fb6, R15, indirect(SP, -8, R12, 3, 9))
	emit_byte(&o, 0xc3)
	expect(t, &o, {0x90, 0x64, 0x4e, 0x0f, 0xb6, 0x3c, 0xe5, 0, 0, 0, 0, 0xc3})
	testing.expect(t, len(o.references) == 2 && o.references[1] == elf.Rela{7, TPOFF32, 9, -8})
}

@(test)
a_call_needs_a_symbol_even_if_its_address_is_weak :: proc(t: ^testing.T) {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	f := opt.new_function(&arena, {})
	release, debug: Object
	begin_object(&release, 0)
	begin_object(&debug, 0)
	run: Debug_Run
	// Use the same name pointer for both references, as the debug writer
	// remembers the symbol number by pointer.
	for name, i in ([3]cstring{"before", "after", "optional"}) {
		if i == 0 {
			debug_ref(&run, name, PLT32)
			reference(&release, string(name), PLT32)
		}
		debug_ref(&run, name, REX_GOTPCRELX, true)
		id := opt.floating(f, {op = .Symbol, kind = .Address, flags = {.Weak}}, name)
		remake(&Writer{f = f, insts = f.insts.items, o = &release}, id, AX)
		if i == 1 {
			debug_ref(&run, name, PLT32)
			reference(&release, string(name), PLT32)
		}
	}
	join_debug(&debug, {run})
	for o in ([2]^Object{&debug, &release}) {
		testing.expect_value(t, o.symbols[o.indices["before"]].info, 0x10)
		testing.expect_value(t, o.symbols[o.indices["after"]].info, 0x10)
		testing.expect_value(t, o.symbols[o.indices["optional"]].info, 0x20)
	}
}

@(test)
the_whole_frame_must_fit :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// The rooms reuse one slot for their addresses. The last room fits;
	// adding eight more bytes forces alignment up to 2 GiB.
	f := opt.Lab_Fn{code = make([]opt.Lab_Inst, 2049)}
	for &room in f.code[:2048] do room = {op = .Room, kind = .Obj, value = 1<<20}
	f.code[2048] = {op = .Return}
	f.code[2047].value -= 24
	frame: Frame
	p: Places
	size, problem := debug_frame(&frame, &f, &p)
	testing.expect_value(t, problem, nil)
	testing.expect_value(t, size, 0x7ffffff0)
	f.code[2047].value += 8
	_, problem = debug_frame(&frame, &f, &p)
	testing.expect_value(t, problem, "native frame too large")
}

@(test)
short_jumps :: proc(t: ^testing.T) {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	for cc in ([2]u32{EQUAL, ABSENT}) {
		for back in ([2]bool{false, true}) {
			for n in 126 ..= 128 {
				o: Object
				append(&o.written, Written{})
				emit_byte(&o, 0xc3)
				if back do for _ in 0 ..< n do emit_byte(&o, 0x90)
				jumps := []Jump{{at = branch(&o, cc)}}
				if !back do for _ in 0 ..< n do emit_byte(&o, 0x90)
				testing.expect(t, finish(&o, 1, jumps, {back ? 1 : len(o.text)}) == nil)
				small := back ? n <= 126 : n <= 127
				size := small ? 2 : cc == EQUAL ? 6 : 5
				testing.expect_value(t, len(o.text), 1+n+size)
				end := 1+size+(back ? n : 0)
				by: int
				if small {
					testing.expect_value(t, o.text[end-2], cc == EQUAL ? 0x74 : 0xeb)
					by = int(i8(o.text[end-1]))
				} else {
					bytes: [4]u8
					copy(bytes[:], o.text[end-4:end])
					by = int(transmute(i32)bytes)
				}
				testing.expect_value(t, by, back ? -n-size : n)
			}
		}
	}
	// Previous relocations must stay put. Both kinds in this function,
	// and the epilogue, must move.
	o: Object
	begin_object(&o, 0)
	reference(&o, "first", PLT32)
	start := len(o.text)
	append(&o.written, Written{})
	forward := branch(&o, EQUAL)
	text_address(&o, DI, "where")
	back := branch(&o)
	call := len(o.text)
	emit_byte(&o, 0xe8)
	reference(&o, "panic", PLT32)
	leave(&o, start, 0, 0)
	testing.expect(t, finish(&o, start, {{at = forward}, {at = back, target = 1}}, {call, start}) == nil)
	testing.expect(t, o.references[0].offset == 0 && int(o.references[1].offset) == start+12)
	testing.expect(t, int(o.places[0].offset) == start+5 && o.rets[0] == 16)
	testing.expect(t, o.text[start+1] == 9 && i8(o.text[start+10]) == -11)
	text_address(&o, DI, "where")
	testing.expect(t, o.places[0].addend == o.places[1].addend && string(o.rodata[:]) == "where\x00")
}

// Padding before a loop, after jumps that get shorter by different amounts.
@(test)
padding :: proc(t: ^testing.T) {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	for to in ([2]int{32, 64}) {
		for before in 0 ..< 2*to {
			for after in ([2]int{1, 200}) {
				o: Object
				append(&o.written, Written{})
				for _ in 0 ..< before do emit_byte(&o, 0xc3)
				// Over the padding and what follows, and back to the loop.
				forward := branch(&o, EQUAL)
				pad := len(o.text)
				extend_bytes(&o.text, to-1)
				head := len(o.text)
				for _ in 0 ..< after do emit_byte(&o, 0xf4)
				back := branch(&o)
				end := len(o.text)
				emit_byte(&o, 0xc3)
				jumps := []Jump{{at = forward}, {at = pad, room = to-1}, {at = back, target = 1}}
				testing.expect(t, finish(&o, before, jumps, {end, head}) == nil)
				first := after == 1 ? 2 : 6
				at := before+first
				for o.text[at] != 0xf4 do at += 1
				testing.expect(t, at%to == 0 && at-before-first < to)
				testing.expect_value(t, len(o.text), at+after+(after == 1 ? 2 : 5)+1)
				if after == 1 {
					testing.expect_value(t, before+2+int(i8(o.text[before+1])), len(o.text)-1)
					testing.expect_value(t, len(o.text)-1+int(i8(o.text[len(o.text)-2])), at)
				} else {
					a, b: [4]u8
					copy(a[:], o.text[before+2:])
					copy(b[:], o.text[len(o.text)-5:])
					testing.expect_value(t, before+6+int(transmute(i32)a), len(o.text)-1)
					testing.expect_value(t, len(o.text)-1+int(transmute(i32)b), at)
				}
			}
		}
	}
}
