package arm64

import "base:intrinsics"
import "../../opt"
import "../codegen"

// Places, as codegen.Frame has them. A general register is its number in
// an instruction, and so are the low five bits of a vector register. 31 is
// the stack pointer where an address starts, and zero elsewhere.
X0 :: u32(0)
X1 :: u32(1)
X8 :: u32(8)
X9 :: u32(9)
X10 :: u32(10)
X11 :: u32(11)
X12 :: u32(12)
X16 :: u32(16) // for a distance that no instruction has room for
X29 :: u32(29)
X30 :: u32(30)
SP :: u32(31)
ZR :: u32(31)
V0 :: u32(32)
V1 :: V0+1
OUTGOING :: 2*V0
INCOMING :: OUTGOING+opt.LAB_MAX_PARAMS
LOCAL :: INCOMING+opt.LAB_MAX_PARAMS

// C's rules on Linux, for the words the compiler made of each parameter:
// eight registers of each kind, and then eight bytes of the stack each.
// Where a result of more than two words goes has a register of its own.
ARGUMENTS :: 8
places :: #force_inline proc(sig: ^opt.Lab_Sig, entry := false) -> (p: codegen.Places) {
	regs := X0
	for kind, i in sig.params[:sig.count] {
		if kind == .Sret {
			p.at[i] = X8
		} else if kind == .F64 && p.floats < ARGUMENTS {
			p.at[i] = V0+p.floats
			p.floats += 1
		} else if kind != .F64 && kind != .Stack && regs < ARGUMENTS {
			p.at[i] = regs
			regs += 1
		} else {
			p.at[i] = (entry ? INCOMING : OUTGOING) + p.words
			p.words += 1
		}
	}
	return
}

result :: proc(kind: opt.Lab_Kind, second := false) -> u32 {
	if !second do return kind == .F64 || kind == .F64_I64 || kind == .F64_F64 ? V0 : X0
	return kind == .F64_F64 ? V1 : kind == .Pair_F64 ? V0 : kind == .F64_I64 ? X0 : X1
}

// Instructions with their registers left out. The first list is for whole
// registers. Without WIDE each works on the low halves, and clears the rest
// of the one it writes.
WIDE :: u32(1)<<31
ADD :: u32(0x8b000000)
ADDS :: u32(0xab000000)
SUB :: u32(0xcb000000)
SUBS :: u32(0xeb000000)
AND :: u32(0x8a000000)
ORR :: u32(0xaa000000)
EOR :: u32(0xca000000)
MADD :: u32(0x9b000000)
MSUB :: u32(0x9b008000)
MUL :: MADD | ZR<<10
SDIV :: u32(0x9ac00c00)
UDIV :: u32(0x9ac00800)
LSL :: u32(0x9ac02000)
LSR :: u32(0x9ac02400)
ASR :: u32(0x9ac02800)

SMULH :: u32(0x9b407c00)
SMULL :: u32(0x9b207c00)
UMULL :: u32(0x9ba07c00)
ADD_IMMEDIATE :: u32(0x91000000)
SUB_IMMEDIATE :: u32(0xd1000000)
ADDS_IMMEDIATE :: u32(0xb1000000)
SUBS_IMMEDIATE :: u32(0xf1000000)
SHIFT_12 :: u32(1)<<22 // an immediate counts 4096 each
MOVN :: u32(0x92800000)
MOVZ :: u32(0xd2800000)
MOVK :: u32(0xf2800000)
ADRP :: u32(0x90000000)
THREAD_POINTER :: u32(0xd53bd040) // mrs, tpidr_el0
BREAK :: u32(0xd4200020)

B :: u32(0x14000000)
BL :: u32(0x94000000)
BLR :: u32(0xd63f0000)
RET :: u32(0xd65f03c0)
B_IF :: u32(0x54000000) // with a condition
CBZ :: u32(0xb4000000)
CBNZ :: u32(0xb5000000)

// The halves of an atomic exchange, and a load that is one on its own.
// Each takes the same size as a plain load or store.
LDAXR :: u32(0x085ffc00)
STLXR :: u32(0x0800fc00)
LDAR :: u32(0x08dffc00)

// For doubles, and for floats without DOUBLE.
DOUBLE :: u32(1)<<22
FADD :: u32(0x1e602800)
FSUB :: u32(0x1e603800)
FMUL :: u32(0x1e600800)
FDIV :: u32(0x1e601800)
FCMP :: u32(0x1e602000)
SCVTF :: u32(0x9e620000) // from a whole register
FCVTZS :: u32(0x1e780000) // to the low half of one, or with WIDE all of it
TO_FLOAT :: u32(0x1e624000)
TO_DOUBLE :: u32(0x1e22c000)

EQUAL :: u32(0)
UNEQUAL :: u32(1)
CARRY :: u32(2) // also unsigned at least, as a subtraction sets it where it doesn't borrow
NO_CARRY :: u32(3) // unsigned less
NEGATIVE :: u32(4) // less, of floats
OVERFLOW :: u32(6)
LESS_EQUAL_UNSIGNED :: u32(9) // and of floats
GREATER_EQUAL :: u32(10)
LESS :: u32(11)
GREATER :: u32(12)
LESS_EQUAL :: u32(13)

word :: #force_inline proc(o: ^Object, n: u32) {
	put(&o.text, n)
}

// to = a op b
three :: #force_inline proc(o: ^Object, op, to, a, b: u32) {
	word(o, op | (b & 31)<<16 | (a & 31)<<5 | (to & 31))
}

// to = op a
two :: #force_inline proc(o: ^Object, op, to, a: u32) {
	word(o, op | (a & 31)<<5 | (to & 31))
}

// One or zero, as the last comparison has it.
set_if :: proc(o: ^Object, reg, condition: u32) {
	word(o, 0x9a9f07e0 | (condition ~ 1)<<12 | reg) // cset
}

// Between registers of either kind.
move :: proc(o: ^Object, from, to: u32) {
	if from == to do return
	if from < V0 && to < V0 {
		three(o, ORR, to, ZR, from)
	} else {
		two(o, from < V0 ? 0x9e670000 : to < V0 ? 0x9e660000 : 0x1e604000, to, from) // fmov
	}
}

// In the 16-bit parts that aren't all zeros, or aren't all ones.
constant :: proc(o: ^Object, reg: u32, value: i64) {
	zeros, ones := 0, 0
	for i in 0 ..< uint(4) {
		part := u16(value >> (16*i))
		zeros += int(part == 0)
		ones += int(part == 0xffff)
	}
	op, rest := MOVZ, u32(0)
	if ones > zeros do op, rest = MOVN, 0xffff
	for i in 0 ..< u32(4) {
		part := u32(u16(value >> (16*i)))
		if part == rest do continue
		word(o, op | i<<21 | (op == MOVN ? part ~ 0xffff : part)<<5 | reg)
		op = MOVK
	}
	if op != MOVK do word(o, op | reg)
}

// to = from + n, where either can be the stack pointer.
add_constant :: proc(o: ^Object, to, from: u32, n: i64) {
	size := abs(n)
	if size >= 1<<24 {
		constant(o, X16, n)
		three(o, ADD | 0x206000, to, from, X16) // the form that has the stack pointer, uxtx
		return
	}
	op, from := n < 0 ? SUB_IMMEDIATE : ADD_IMMEDIATE, from
	if size >= 4096 {
		two(o, op | SHIFT_12 | u32(size>>12)<<10, to, from)
		from = to
	}
	if low := u32(size & 4095); low != 0 || to != from do two(o, op | low<<10, to, from)
}

Access :: enum u32 {Store, Load, Load_Signed}

// Loads and stores width bytes at base + offset. What's loaded is extended
// to the whole register.
memory :: proc(o: ^Object, access: Access, reg, base: u32, offset: i64, width: u8) {
	shift := intrinsics.count_trailing_zeros(u32(width))
	op := shift<<30 | u32(reg >= V0)<<26 | u32(access)<<22
	if offset >= 0 && offset < 4096<<shift && offset & (1<<shift-1) == 0 {
		two(o, op | 0x39000000 | u32(offset>>shift)<<10, reg, base)
	} else if offset >= -256 && offset < 256 {
		two(o, op | 0x38000000 | u32(offset & 511)<<12, reg, base)
	} else {
		constant(o, X16, offset)
		three(o, op | 0x38206800, reg, base, X16)
	}
}

extend :: proc(o: ^Object, to, from: u32, width: u8, signed: bool) {
	if width == 4 && !signed {
		three(o, ORR &~ WIDE, to, ZR, from)
	} else {
		two(o, (signed ? 0x93400000 : 0x53000000) | (u32(width)*8-1)<<10, to, from) // sbfm, or ubfm of the low half
	}
}
