package x86_64

import "base:intrinsics"
import "../codegen"
import "../elf"

// The object, its line table and the frame of a debug build are the same
// for every processor. What's here is how x86-64 refers to a symbol, and
// a function's prologue, epilogue and unwind table.
MACHINE := codegen.Machine{
	name = "x86-64",
	number = EM_X86_64,
	unwind = 0x70000001, // SHT_X86_64_UNWIND
	address = 1, // R_X86_64_64
	offset = 10, // R_X86_64_32
	unwind_table = unwind_table,
	debug_function = debug_function,
	release_parts = release_parts,
}
EM_X86_64 :: 62

Object :: codegen.Object
symbol :: codegen.symbol
extend_bytes :: codegen.extend_bytes
put :: codegen.put
patch :: codegen.patch

PC32 :: 2
PLT32 :: 4
GOTPCREL :: 9
GOTTPOFF :: 22
TPOFF32 :: 23
REX_GOTPCRELX :: 42

reference :: proc(o: ^Object, name: string, kind: u32, weak := false) {
	append(&o.references, elf.Rela{u64le(len(o.text)), u32le(kind), u32le(symbol(o, name, weak)), -4})
	put(&o.text, i32(0)) // RIP is at the end of the displacement
}

enter :: proc(o: ^Object, size, saved: u32) {
	append(&o.text, "\x55\x48\x89\xe5") // push rbp; mov rbp,rsp
	for regs := saved; regs != 0; regs &= regs-1 {
		r := intrinsics.count_trailing_zeros(regs)
		if r >= 8 do append(&o.text, 0x41)
		append(&o.text, u8(0x50 | (r & 7)))
	}
	left := size
	for left >= 4096 {
		append(&o.text, "\x48\x81\xec\x00\x10\x00\x00\xc6\x04\x24\x00") // sub rsp,4096; probe this page
		left -= 4096
	}
	if left > 127 {
		append(&o.text, "\x48\x81\xec")
		put(&o.text, left)
	} else if left != 0 {
		append(&o.text, "\x48\x83\xec")
		append(&o.text, u8(left))
	}
}

leave :: proc(o: ^Object, start: int, saved, size: u32) {
	if saved != 0 && size != 0 {
		append(&o.text, "\x48\x8d\x65") // lea -8*count(%rbp),%rsp
		append(&o.text, u8(-8*i32(intrinsics.count_ones(saved))))
	}
	for regs := saved; regs != 0; {
		r := 31 - intrinsics.count_leading_zeros(regs)
		if r >= 8 do append(&o.text, 0x41)
		append(&o.text, u8(0x58 | (r & 7)))
		regs &~= 1 << r
	}
	append(&o.rets, u32(len(o.text)-start))
	append(&o.text, "\xc9\xc3")
}

restore :: proc(eh: ^[dynamic]u8, saved: u32) {
	// rbx and r12..r15 have the same numbers in DWARF as in the instructions.
	for regs := saved; regs != 0; regs &= regs-1 do append(eh, 0xc0 | u8(intrinsics.count_trailing_zeros(regs)))
}

// A CIE for the state on entry: CFA = rsp + 8, return address at CFA - 8.
// Share one FDE across a run of consecutive functions, saving work in the
// linker. Start a new run after 1 KiB of unwind instructions so an unwinder
// needn't read all the way from the start of a large object.
unwind_table :: proc(o: ^Object) -> (eh: [dynamic]u8, refs: [dynamic]elf.Rela) {
	reserve(&eh, 24 + len(o.written)*20 + len(o.rets)*12)
	append(&eh, "\x14\x00\x00\x00\x00\x00\x00\x00\x01zR\x00\x01\x78\x10\x01\x1b\x0c\x07\x08\x90\x01\x00\x00")
	at, begin, now := 0, 0, 0
	saved: u32
	for w, i in o.written {
		sym := &o.symbols[o.first+i]
		start, size := int(sym.value), int(sym.size)
		if at == 0 {
			at, begin, now = len(eh), start, start
			put(&eh, u32(0))
			put(&eh, u32(at+4)) // back to the CIE
			append(&refs, elf.Rela{u64le(len(eh)), PC32, 2, i64le(start)})
			put(&eh, u64(0)) // PC and extent
			append(&eh, 0) // no augmentation data
		} else {
			codegen.advance_cfa(&eh, start-now)
			append(&eh, "\x0c\x07\x08\xc6") // CFA = rsp + 8, restore rbp
			restore(&eh, saved)
			now = start
		}
		saved = w.saved
		if w.framed {
			append(&eh, "\x41\x0e\x10\x86\x02\x43\x0d\x06") // push rbp; mov rbp,rsp
			now = start + 4
			offset := u8(3)
			for regs := saved; regs != 0; regs &= regs-1 {
				r := intrinsics.count_trailing_zeros(regs)
				width := r < 8 ? 1 : 2
				codegen.advance_cfa(&eh, width)
				now += width
				append(&eh, 0x80 | u8(r), offset)
				offset += 1
			}
			end := i+1 < len(o.written) ? o.written[i+1].rets : len(o.rets)
			for ret in o.rets[w.rets:end] {
				// The saved words remain readable up to leave. Between
				// leave and ret the registers themselves hold the values.
				codegen.advance_cfa(&eh, start+int(ret)+1-now)
				now = start + int(ret) + 1
				more := int(ret)+2 < size
				if saved != 0 && more do append(&eh, 0x0a) // remember state
				append(&eh, "\x0c\x07\x08")
				if saved != 0 {
					append(&eh, 0xc6)
					restore(&eh, saved)
					if !more do saved = 0
				}
				if more {
					append(&eh, 0x41)
					if saved != 0 do append(&eh, 0x0b) // restore state
					else do append(&eh, "\x0c\x06\x10") // CFA = rbp + 16
					now += 1
				}
			}
		}
		if len(eh)-at > 1024 || i+1 == len(o.written) {
			for len(eh) % 8 != 0 do append(&eh, 0)
			patch(eh[:], at, u32(len(eh)-at-4))
			patch(eh[:], at+12, u32(start+size-begin))
			at = 0
		}
	}
	return
}
