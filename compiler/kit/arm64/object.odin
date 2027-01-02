package arm64

import "../codegen"
import "../elf"

// How ARM64 on Linux refers to a symbol, and a function's prologue,
// epilogue and unwind table. kit/codegen has the rest of the object.
MACHINE := codegen.Machine{
	name = "ARM64",
	number = 183, // EM_AARCH64
	unwind = 1, // SHT_PROGBITS, an ordinary section
	address = 257, // R_AARCH64_ABS64
	offset = 258, // R_AARCH64_ABS32
	unwind_table = unwind_table,
	debug_function = debug_function,
}

Object :: codegen.Object
put :: codegen.put

// Relocations, without the R_AARCH64_.
PREL32 :: 261
ADR_PREL_PG_HI21 :: 275
ADD_ABS_LO12_NC :: 277
JUMP26 :: 282
CALL26 :: 283
ADR_GOT_PAGE :: 311
LD64_GOT_LO12_NC :: 312
TLSLE_ADD_TPREL_HI12 :: 549
TLSLE_ADD_TPREL_LO12_NC :: 551
TLSLE_LDST8_TPREL_LO12_NC :: 553

enter :: proc(o: ^Object, size: u32) {
	word(o, 0xa9bf7bfd) // stp x29,x30,[sp,#-16]!
	word(o, 0x910003fd) // mov x29,sp
	left := size
	for left >= 4096 {
		word(o, 0xd14007ff) // sub sp,sp,#4096
		word(o, 0xf90003ff) // str xzr,[sp], to probe this page
		left -= 4096
	}
	if left != 0 do two(o, SUB_IMMEDIATE | left<<10, SP, SP)
}

leave :: proc(o: ^Object, start: int, size: u32) {
	if size != 0 do word(o, 0x910003bf) // mov sp,x29
	append(&o.rets, u32(len(o.text)-start))
	word(o, 0xa8c17bfd) // ldp x29,x30,[sp],#16
	word(o, RET)
}

// A CIE for the state on entry: CFA = sp, and the return address in x30.
// It counts code by the instruction. As on x86-64, a run of consecutive
// functions shares an FDE of up to about 1 KiB.
unwind_table :: proc(o: ^Object) -> (eh: [dynamic]u8, refs: [dynamic]elf.Rela) {
	reserve(&eh, 24 + len(o.written)*20 + len(o.rets)*12)
	append(&eh, "\x14\x00\x00\x00\x00\x00\x00\x00\x01zR\x00\x04\x78\x1e\x01\x1b\x0c\x1f\x00\x00\x00\x00\x00")
	at, begin, now := 0, 0, 0
	framed := false
	for w, i in o.written {
		sym := &o.symbols[o.first+i]
		start, size := int(sym.value), int(sym.size)
		if at == 0 {
			at, begin, now = len(eh), start, start
			codegen.put(&eh, u32(0))
			codegen.put(&eh, u32(at+4)) // back to the CIE
			append(&refs, elf.Rela{u64le(len(eh)), PREL32, 2, i64le(start)})
			codegen.put(&eh, u64(0)) // PC and extent
			append(&eh, 0) // no augmentation data
		} else {
			codegen.advance_cfa(&eh, (start-now)/4)
			if framed do append(&eh, "\x0c\x1f\x00\xdd\xde") // CFA = sp, restore x29 and x30
			now = start
		}
		framed = w.framed
		if framed {
			append(&eh, "\x41\x0e\x10\x9d\x02\x9e\x01\x41\x0d\x1d") // stp x29,x30; mov x29,sp
			now = start + 8
			end := i+1 < len(o.written) ? o.written[i+1].rets : len(o.rets)
			for ret in o.rets[w.rets:end] {
				// Between ldp and ret the registers have their values again.
				after := start + int(ret) + 4
				codegen.advance_cfa(&eh, (after-now)/4)
				now = after
				framed = after+4 < start+size
				if framed do append(&eh, 0x0a) // remember state
				append(&eh, "\x0c\x1f\x00\xdd\xde")
				if framed {
					append(&eh, 0x41, 0x0b) // restore state
					now += 4
				}
			}
		}
		if len(eh)-at > 1024 || i+1 == len(o.written) {
			for len(eh) % 8 != 0 do append(&eh, 0)
			codegen.patch(eh[:], at, u32(len(eh)-at-4))
			codegen.patch(eh[:], at+12, u32(start+size-begin))
			at, framed = 0, false
		}
	}
	return
}
