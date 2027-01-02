package x86_64

import "base:runtime"
import "../../opt"
import "../elf"

// The low four bits name the register in REX and ModR/M. Give both banks,
// argument words and local slots distinct numbers for parallel copies.
AX :: u32(0)
CX :: u32(1)
DX :: u32(2)
BX :: u32(3)
SP :: u32(4)
BP :: u32(5)
SI :: u32(6)
DI :: u32(7)
R8 :: u32(8)
R9 :: u32(9)
R10 :: u32(10)
R11 :: u32(11)
R12 :: u32(12)
R13 :: u32(13)
R14 :: u32(14)
R15 :: u32(15)
XMM0 :: u32(16)
XMM1 :: XMM0+1
XMM14 :: XMM0+14
XMM15 :: XMM0+15
OUTGOING :: u32(32)
INCOMING :: OUTGOING+opt.LAB_MAX_PARAMS
LOCAL :: INCOMING+opt.LAB_MAX_PARAMS
ABSENT :: max(u32)

integer :: proc(place: u32) -> bool { return place < XMM0 }
vector_reg :: proc(place: u32) -> bool { return place >= XMM0 && place < OUTGOING }

// SysV places parameters independently in the two banks. The signature
// already says when an aggregate must travel entirely on the stack.
@(rodata)
ARGUMENTS := [6]u32{DI, SI, DX, CX, R8, R9}
Places :: struct {
	at: [opt.LAB_MAX_PARAMS]u32,
	xmms, words: u32,
}

places :: #force_inline proc(sig: ^opt.Lab_Sig, entry := false) -> (p: Places) {
	regs := 0
	for kind, i in sig.params[:sig.count] {
		if kind == .F64 && p.xmms < 8 {
			p.at[i] = XMM0+p.xmms
			p.xmms += 1
		} else if kind != .F64 && kind != .Stack && regs < len(ARGUMENTS) {
			p.at[i] = ARGUMENTS[regs]
			regs += 1
		} else {
			p.at[i] = (entry ? INCOMING : OUTGOING) + p.words
			p.words += 1
		}
	}
	return
}

result :: proc(kind: opt.Lab_Kind, second := false) -> u32 {
	if !second do return kind == .F64 || kind == .F64_I64 || kind == .F64_F64 ? XMM0 : AX
	return kind == .F64_F64 ? XMM1 : kind == .Pair_F64 ? XMM0 : kind == .F64_I64 ? AX : DX
}

// An r/m operand: a register or [base + index * (1 << shift) + disp].
// In the latter, index SP means none, and tls is a symbol relative to fs
// in place of the base register.
RM :: struct {
	base, index, shift: u32,
	disp: i32,
	tls: u32,
	memory: bool,
	displaced: bool, // debug builds encode even a displacement of zero
}

direct :: proc(r: u32) -> RM { return {base = r} }
indirect :: proc(base: u32, disp: i32 = 0, index := SP, shift: u32 = 0, tls: u32 = 0) -> RM {
	return {base, index, shift, disp, tls, true, false}
}

operand :: proc(place: u32) -> RM {
	assert(place != ABSENT)
	if place < OUTGOING do return direct(place)
	if place < INCOMING do return indirect(SP, i32(place-OUTGOING)*8)
	if place < LOCAL do return indirect(BP, 16+i32(place-INCOMING)*8)
	return indirect(BP, -8*i32(place-LOCAL+1))
}

OVERFLOW :: 0
CARRY :: 2
EQUAL :: 4
UNEQUAL :: 5
BELOW_EQUAL :: 6
ABOVE :: 7
LESS :: 12
LESS_EQUAL :: 14

emit_byte :: #force_inline proc(o: ^Object, #any_int n: u32) {
	put(&o.text, u8(n))
}

rex_bits :: proc(wide: bool, reg, base, index: u32) -> u32 {
	return (u32(wide)<<3) | ((reg & 8)>>1) | ((index & 8)>>2) | ((base & 8)>>3)
}

rex :: proc(o: ^Object, wide: bool, reg, base: u32) {
	if bits := rex_bits(wide, reg, base, 0); bits != 0 do emit_byte(o, 0x40 | bits)
}

// Legacy prefixes come first. Even sil, dil, spl and bpl need a REX in a
// byte instruction, to distinguish them from ah, ch, dh and bh.
ins :: proc(o: ^Object, op, reg: u32, rm: RM, wide := true, low_byte := false) {
	assert(reg < OUTGOING && rm.base < (rm.memory ? XMM0 : OUTGOING) && rm.index < XMM0 && rm.shift < 4)
	// Reserve once for the longest form here: FS, REX, two opcode bytes,
	// ModR/M, SIB and a 32-bit displacement. Keep just the bytes used.
	start, n := len(o.text), 0
	out := extend_bytes(&o.text, 10)
	defer (^runtime.Raw_Dynamic_Array)(&o.text).len = start+n
	if rm.tls != 0 {
		out[n] = 0x64
		n += 1
	}
	bits := rex_bits(wide, reg, rm.base, rm.index)
	if bits != 0 || low_byte && (reg & 4 != 0 || (!rm.memory && rm.base & 4 != 0)) {
		out[n] = 0x40 | u8(bits)
		n += 1
	}
	if op > 255 {
		out[n] = u8(op >> 8)
		n += 1
	}
	out[n] = u8(op)
	n += 1
	field, base := (reg & 7) << 3, rm.base & 7
	if !rm.memory {
		out[n] = u8(0xc0 | field | base)
		n += 1
		return
	}
	index := (rm.shift << 6) | ((rm.index & 7) << 3)
	if rm.tls != 0 {
		out[n], out[n+1] = u8(field | 4), u8(index | 5)
		append(&o.references, elf.Rela{u64le(start+n+2), TPOFF32, u32le(rm.tls), i64le(rm.disp)})
		patch(out, n+2, i32(0))
		n += 6
		return
	}
	sib := base == SP || rm.index != SP
	mode := u32(rm.disp == 0 && base != BP && !rm.displaced ? 0 : rm.disp == i32(i8(rm.disp)) ? 1 : 2)
	out[n] = u8((mode << 6) | field | (sib ? SP : base))
	n += 1
	if sib {
		out[n] = u8(index | base)
		n += 1
	}
	if mode == 1 {
		out[n] = u8(rm.disp)
		n += 1
	} else if mode == 2 {
		patch(out, n, rm.disp)
		n += 4
	}
}

fits32 :: proc(n: i64) -> bool { return n == i64(i32(n)) }

immediate :: proc(o: ^Object, reg: u32, n: i64) {
	assert(integer(reg))
	if n == 0 {
		ins(o, 0x31, reg, direct(reg), false) // xor r32,r32
	} else if n == i64(u32(n)) {
		rex(o, false, 0, reg)
		emit_byte(o, 0xb8 + (reg & 7))
		put(&o.text, i32(n))
	} else if fits32(n) {
		ins(o, 0xc7, 0, direct(reg))
		put(&o.text, i32(n))
	} else {
		rex(o, true, 0, reg)
		emit_byte(o, 0xb8 + (reg & 7))
		put(&o.text, n)
	}
}

// Group 1: add, or, and, sub, xor or cmp, by the ModR/M extension.
group :: proc(o: ^Object, which: u32, rm: RM, n: i32, wide := true) {
	small := n == i32(i8(n))
	ins(o, small ? 0x83 : 0x81, which, rm, wide)
	if small do emit_byte(o, n)
	else do put(&o.text, n)
}

// An eight-byte operation sign extends the four bytes in the instruction.
low :: proc(o: ^Object, width: u8, n: i64) {
	if width == 1 do emit_byte(o, n)
	else if width == 2 do put(&o.text, u16(n))
	else do put(&o.text, i32(n))
}

store_immediate :: proc(o: ^Object, to: RM, width: u8, n: i64) {
	assert(width < 8 || fits32(n))
	if width == 2 do emit_byte(o, 0x66)
	ins(o, width == 1 ? 0xc6 : 0xc7, 0, to, width == 8)
	low(o, width, n)
}

compare_immediate :: proc(o: ^Object, rm: RM, width: u8, n: i64) {
	if width >= 4 {
		group(o, 7, rm, i32(n), width == 8)
		return
	}
	if width == 2 do emit_byte(o, 0x66)
	ins(o, width == 1 ? 0x80 : 0x81, 7, rm, false)
	low(o, width, n)
}

// A narrow load or an extension. A 32-bit write clears its high half.
extend :: proc(o: ^Object, reg: u32, from: RM, width: u8, signed: bool) {
	switch width {
	case 1: ins(o, signed ? 0x0fbe : 0x0fb6, reg, from, signed, true)
	case 2: ins(o, signed ? 0x0fbf : 0x0fb7, reg, from, signed)
	case 4: ins(o, signed ? 0x63 : 0x8b, reg, from, signed)
	case 8: ins(o, 0x8b, reg, from)
	case: panic("invalid extension")
	}
}

store_reg :: proc(o: ^Object, to: RM, reg: u32, width: u8) {
	if width == 2 do emit_byte(o, 0x66)
	ins(o, width == 1 ? 0x88 : 0x89, reg, to, width == 8, width == 1)
}

// xchg with memory is already locked. cmpxchg reads the expected value
// from AX, and on success keeps its high bits, even at width 4.
exchange :: proc(o: ^Object, reg: u32, width: u8, cas, add: bool) {
	if cas || add do emit_byte(o, 0xf0)
	if width == 2 do emit_byte(o, 0x66)
	op: u32 = cas ? 0x0fb0 : add ? 0x0fc0 : 0x86
	ins(o, op + u32(width != 1), reg, indirect(R11), width == 8, width == 1)
}

// Move one word without disturbing the flags. Only edges, parameters
// and call arguments can need the stack-to-stack case.
move :: proc(o: ^Object, from, to: u32) {
	if from == to do return
	if vector_reg(from) {
		emit_byte(o, 0x66)
		if vector_reg(to) do ins(o, 0x0f28, to, direct(from), false) // movapd
		else do ins(o, 0x0f7e, from, operand(to))
	} else if vector_reg(to) {
		emit_byte(o, 0x66)
		ins(o, 0x0f6e, to, operand(from))
	} else if integer(to) {
		ins(o, 0x8b, to, operand(from))
	} else if integer(from) {
		ins(o, 0x89, from, operand(to))
	} else {
		ins(o, 0x8b, AX, operand(from))
		ins(o, 0x89, AX, operand(to))
	}
}

// Remaking a Text at each use must give the same address every time.
text_address :: proc(o: ^Object, reg: u32, value: string) {
	at, found := o.strings[value]
	if !found {
		at = len(o.rodata)
		o.strings[value] = at
		append(&o.rodata, value)
		append(&o.rodata, 0)
	}
	rex(o, true, reg, 0)
	emit_byte(o, 0x8d)
	emit_byte(o, 5 | ((reg & 7) << 3))
	append(&o.places, elf.Rela{u64le(len(o.text)), PC32, 1, i64le(at-4)})
	put(&o.text, i32(0))
}

Jump :: struct {
	at: int, // position of the rel32 field
	target: u32, // label number
	cut: int, // bytes removed up through this jump
	room: int, // instead of a jump, up to this many bytes of padding to a multiple of one more
}

// The longest instructions that do nothing, by their length.
NOPS := [?]string{"", "\x90", "\x66\x90", "\x0f\x1f\x00", "\x0f\x1f\x40\x00", "\x0f\x1f\x44\x00\x00", "\x66\x0f\x1f\x44\x00\x00", "\x0f\x1f\x80\x00\x00\x00\x00", "\x0f\x1f\x84\x00\x00\x00\x00\x00", "\x66\x0f\x1f\x84\x00\x00\x00\x00\x00"}

branch :: proc(o: ^Object, condition: u32 = ABSENT) -> int {
	if condition == ABSENT {
		emit_byte(o, 0xe9)
	} else {
		emit_byte(o, 0x0f)
		emit_byte(o, 0x80 | condition)
	}
	at := len(o.text)
	put(&o.text, i32(0))
	return at
}

moved :: proc(jumps: []Jump, at: int) -> int {
	lo, hi := 0, len(jumps)
	for lo < hi {
		mid := (lo+hi)/2
		if jumps[mid].at < at do lo = mid+1
		else do hi = mid
	}
	return lo == 0 ? at : at-jumps[lo-1].cut
}

// Shorten jumps in range in the original layout. Shortening others can
// only bring the target closer. Move labels, references and unwind points
// once, after the last cut.
finish :: proc(o: ^Object, start: int, jumps: []Jump, labels: []int) -> opt.Problem {
	cut, from := 0, start
	for &j in jumps {
		if j.room != 0 {
			if cut != 0 do copy(o.text[from-cut:], o.text[from:j.at])
			at := j.at-cut
			need := -at & j.room
			for left := need; left > 0; {
				n := min(left, len(NOPS)-1)
				copy(o.text[at:], NOPS[n])
				at, left = at+n, left-n
			}
			from = j.at+j.room
			cut += j.room-need
			j.cut = cut
			continue
		}
		op := o.text[j.at-1]
		less := op == 0xe9 ? 3 : 4
		end := j.at+4
		by := labels[j.target] - end
		if by != int(i32(by)) do return "branch out of range"
		if by >= -128-less && by <= 127 { // a backward jump includes its own length
			first := end-less-2
			if cut != 0 do copy(o.text[from-cut:], o.text[from:first])
			o.text[first-cut] = op == 0xe9 ? 0xeb : op-0x10
			from = end
			cut += less
		}
		j.cut = cut
	}
	if cut == 0 {
		for j in jumps do if j.room == 0 do patch(o.text[:], j.at, i32(labels[j.target]-j.at-4))
		return nil
	}
	copy(o.text[from-cut:], o.text[from:])
	resize(&o.text, len(o.text)-cut)
	before := 0
	for j in jumps {
		if j.room != 0 {
			before = j.cut
			continue
		}
		end := j.at+4-j.cut
		by := moved(jumps, labels[j.target])-end
		if j.cut == before {
			patch(o.text[:], end-4, i32(by))
		} else {
			assert(by == int(i8(by)))
			o.text[end-1] = u8(by)
		}
		before = j.cut
	}
	for list in ([2][]elf.Rela{o.references[:], o.places[:]}) {
		#reverse for &r in list {
			if int(r.offset) < start do break
			r.offset = u64le(moved(jumps, int(r.offset)))
		}
	}
	for &ret in o.rets[o.written[len(o.written)-1].rets:] do ret = u32(moved(jumps, start+int(ret))-start)
	return nil
}
