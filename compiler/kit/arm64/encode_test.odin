package arm64

import "core:slice"
import "core:testing"
import "../../opt"
import "../codegen"

// The words are as LLVM's assembler has them.
@(test)
encoding :: proc(t: ^testing.T) {
	expect :: proc(t: ^testing.T, o: ^Object, words: []u32, loc := #caller_location) {
		made := slice.reinterpret([]u32, o.text[:])
		testing.expect_value(t, len(made), len(words), loc = loc)
		for word, i in words do if i < len(made) do testing.expectf(t, made[i] == word, "%d: 0x%08x, and not 0x%08x", i, made[i], word, loc = loc)
		clear(&o.text)
	}
	context.allocator = context.temp_allocator
	o: Object
	for op in ([]u32{ADD, ADDS, SUB, SUBS, AND, ORR, EOR, MADD | 4<<10, MSUB | 4<<10, MUL, SDIV, UDIV, LSL, LSR, ASR, SMULH, SMULL, UMULL, ADDS &~ WIDE, SUBS &~ WIDE}) do three(&o, op, 1, 2, 3)
	expect(t, &o, {
		0x8b030041, // add x1, x2, x3
		0xab030041, // adds x1, x2, x3
		0xcb030041, // sub x1, x2, x3
		0xeb030041, // subs x1, x2, x3
		0x8a030041, // and x1, x2, x3
		0xaa030041, // orr x1, x2, x3
		0xca030041, // eor x1, x2, x3
		0x9b031041, // madd x1, x2, x3, x4
		0x9b039041, // msub x1, x2, x3, x4
		0x9b037c41, // mul x1, x2, x3
		0x9ac30c41, // sdiv x1, x2, x3
		0x9ac30841, // udiv x1, x2, x3
		0x9ac32041, // lsl x1, x2, x3
		0x9ac32441, // lsr x1, x2, x3
		0x9ac32841, // asr x1, x2, x3
		0x9b437c41, // smulh x1, x2, x3
		0x9b237c41, // smull x1, w2, w3
		0x9ba37c41, // umull x1, w2, w3
		0x2b030041, // adds w1, w2, w3
		0x6b030041, // subs w1, w2, w3
	})
	for op in ([]u32{FADD, FSUB, FMUL, FDIV, FADD &~ DOUBLE, FSUB &~ DOUBLE, FMUL &~ DOUBLE, FDIV &~ DOUBLE}) do three(&o, op, V0+1, V0+2, V0+3)
	for op in ([]u32{FCMP, FCMP &~ DOUBLE}) do three(&o, op, 0, V0+2, V0+3)
	for op in ([]u32{SCVTF, SCVTF &~ DOUBLE, FCVTZS, FCVTZS | WIDE, FCVTZS &~ DOUBLE, FCVTZS &~ DOUBLE | WIDE, TO_FLOAT, TO_DOUBLE}) do two(&o, op, 1, 2)
	expect(t, &o, {
		0x1e632841, // fadd d1, d2, d3
		0x1e633841, // fsub d1, d2, d3
		0x1e630841, // fmul d1, d2, d3
		0x1e631841, // fdiv d1, d2, d3
		0x1e232841, // fadd s1, s2, s3
		0x1e233841, // fsub s1, s2, s3
		0x1e230841, // fmul s1, s2, s3
		0x1e231841, // fdiv s1, s2, s3
		0x1e632040, // fcmp d2, d3
		0x1e232040, // fcmp s2, s3
		0x9e620041, // scvtf d1, x2
		0x9e220041, // scvtf s1, x2
		0x1e780041, // fcvtzs w1, d2
		0x9e780041, // fcvtzs x1, d2
		0x1e380041, // fcvtzs w1, s2
		0x9e380041, // fcvtzs x1, s2
		0x1e624041, // fcvt s1, d2
		0x1e22c041, // fcvt d1, s2
	})
	for condition in EQUAL ..= LESS_EQUAL do set_if(&o, 1, condition)
	expect(t, &o, {
		0x9a9f17e1, // cset x1, eq
		0x9a9f07e1, // cset x1, ne
		0x9a9f37e1, // cset x1, hs
		0x9a9f27e1, // cset x1, lo
		0x9a9f57e1, // cset x1, mi
		0x9a9f47e1, // cset x1, pl
		0x9a9f77e1, // cset x1, vs
		0x9a9f67e1, // cset x1, vc
		0x9a9f97e1, // cset x1, hi
		0x9a9f87e1, // cset x1, ls
		0x9a9fb7e1, // cset x1, ge
		0x9a9fa7e1, // cset x1, lt
		0x9a9fd7e1, // cset x1, gt
		0x9a9fc7e1, // cset x1, le
	})
	move(&o, 2, 1)
	move(&o, V0+2, 1)
	move(&o, 2, V0+1)
	move(&o, V0+2, V0+1)
	move(&o, 1, 1) // nothing
	for width in ([]u8{1, 2, 4}) do for signed in ([]bool{false, true}) do extend(&o, 1, 2, width, signed)
	expect(t, &o, {
		0xaa0203e1, // mov x1, x2
		0x9e660041, // fmov x1, d2
		0x9e670041, // fmov d1, x2
		0x1e604041, // fmov d1, d2
		0x53001c41, // uxtb w1, w2
		0x93401c41, // sxtb x1, w2
		0x53003c41, // uxth w1, w2
		0x93403c41, // sxth x1, w2
		0x2a0203e1, // mov w1, w2
		0x93407c41, // sxtw x1, w2
	})
	for width in ([]u8{1, 2, 4, 8}) {
		for access in Access do if width != 8 || access != .Load_Signed do memory(&o, access, 1, 2, i64(width)*4095, width)
		memory(&o, .Load, 1, SP, -256, width)
	}
	memory(&o, .Store, V0+1, SP, 8, 8)
	memory(&o, .Load, V0+1, 2, 4, 4)
	memory(&o, .Load, 1, 2, 255, 8) // no multiple of its size
	memory(&o, .Load, 1, 2, 257, 8)
	memory(&o, .Store, 1, SP, -257, 8)
	memory(&o, .Store, 1, 2, 32768, 8)
	expect(t, &o, {
		0x393ffc41, // strb w1, [x2, #4095]
		0x397ffc41, // ldrb w1, [x2, #4095]
		0x39bffc41, // ldrsb x1, [x2, #4095]
		0x385003e1, // ldurb w1, [sp, #-256]
		0x793ffc41, // strh w1, [x2, #8190]
		0x797ffc41, // ldrh w1, [x2, #8190]
		0x79bffc41, // ldrsh x1, [x2, #8190]
		0x785003e1, // ldurh w1, [sp, #-256]
		0xb93ffc41, // str w1, [x2, #16380]
		0xb97ffc41, // ldr w1, [x2, #16380]
		0xb9bffc41, // ldrsw x1, [x2, #16380]
		0xb85003e1, // ldur w1, [sp, #-256]
		0xf93ffc41, // str x1, [x2, #32760]
		0xf97ffc41, // ldr x1, [x2, #32760]
		0xf85003e1, // ldur x1, [sp, #-256]
		0xfd0007e1, // str d1, [sp, #8]
		0xbd400441, // ldr s1, [x2, #4]
		0xf84ff041, // ldur x1, [x2, #255]
		0xd2802030, // mov x16, #257
		0xf8706841, // ldr x1, [x2, x16]
		0x92802010, // mov x16, #-257
		0xf8306be1, // str x1, [sp, x16]
		0xd2900010, // mov x16, #32768
		0xf8306841, // str x1, [x2, x16]
	})
	for n in ([]i64{0, 1, -1, 4095, 4096, -4097, 1<<24-1, 1<<24}) do add_constant(&o, 1, SP, n)
	add_constant(&o, 1, 1, 0) // nothing
	expect(t, &o, {
		0x910003e1, // mov x1, sp
		0x910007e1, // add x1, sp, #1
		0xd10007e1, // sub x1, sp, #1
		0x913fffe1, // add x1, sp, #4095
		0x914007e1, // add x1, sp, #1, lsl #12
		0xd14007e1, // sub x1, sp, #1, lsl #12
		0xd1000421, // sub x1, x1, #1
		0x917fffe1, // add x1, sp, #4095, lsl #12
		0x913ffc21, // add x1, x1, #4095
		0xd2a02010, // mov x16, #16777216
		0x8b3063e1, // add x1, sp, x16
	})
	for width in ([]u16{1, 2, 4, 8}) {
		debug_exchange(&o, width, true, false)
		two(&o, LDAR | exclusive(width), 1, 2)
	}
	debug_exchange(&o, 8, false, true)
	debug_exchange(&o, 8, false, false)
	expect(t, &o, {
		0x085ffd20, // ldaxrb w0, [x9]
		0xeb0a001f, // cmp x0, x10
		0x54000061, // b.ne #12
		0x080cfd21, // stlxrb w12, w1, [x9]
		0x35ffff8c, // cbnz w12, #-16
		0x08dffc41, // ldarb w1, [x2]
		0x485ffd20, // ldaxrh w0, [x9]
		0xeb0a001f, // cmp x0, x10
		0x54000061, // b.ne #12
		0x480cfd21, // stlxrh w12, w1, [x9]
		0x35ffff8c, // cbnz w12, #-16
		0x48dffc41, // ldarh w1, [x2]
		0x885ffd20, // ldaxr w0, [x9]
		0xeb0a001f, // cmp x0, x10
		0x54000061, // b.ne #12
		0x880cfd21, // stlxr w12, w1, [x9]
		0x35ffff8c, // cbnz w12, #-16
		0x88dffc41, // ldar w1, [x2]
		0xc85ffd20, // ldaxr x0, [x9]
		0xeb0a001f, // cmp x0, x10
		0x54000061, // b.ne #12
		0xc80cfd21, // stlxr w12, x1, [x9]
		0x35ffff8c, // cbnz w12, #-16
		0xc8dffc41, // ldar x1, [x2]
		0xc85ffd20, // ldaxr x0, [x9]
		0x8b01000b, // add x11, x0, x1
		0xc80cfd2b, // stlxr w12, x11, [x9]
		0x35ffffac, // cbnz w12, #-12
		0xc85ffd20, // ldaxr x0, [x9]
		0xc80cfd21, // stlxr w12, x1, [x9]
		0x35ffffcc, // cbnz w12, #-8
	})
	enter(&o, 8192+16)
	leave(&o, 0, 16)
	expect(t, &o, {
		0xa9bf7bfd, // stp x29, x30, [sp, #-16]!
		0x910003fd, // mov x29, sp
		0xd14007ff, // sub sp, sp, #1, lsl #12
		0xf90003ff, // str xzr, [sp]
		0xd14007ff, // sub sp, sp, #1, lsl #12
		0xf90003ff, // str xzr, [sp]
		0xd10043ff, // sub sp, sp, #16
		0x910003bf, // mov sp, x29
		0xa8c17bfd, // ldp x29, x30, [sp], #16
		0xd65f03c0, // ret
	})
	two(&o, BLR, 0, X9)
	word(&o, THREAD_POINTER | X9)
	word(&o, BREAK)
	expect(t, &o, {
		0xd63f0120, // blr x9
		0xd53bd049, // mrs x9, TPIDR_EL0
		0xd4200020, // brk #1
	})
}

@(test)
constants :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	o: Object
	for value in ([]i64{
		0, 1, -1, 0xffff, 0x10000, -0x10000, -0x10001, 0x12340000, 0x1_0000_0000, 0x1234_0000_5678, -0x1234_0000_5678, 0xffff_ffff,
		0x00ff_ffff_ffff_0000, 0x1234_5678_9abc_def0, -0x1234_5678_9abc_def0, min(i64), min(i64)+1, max(i64),
	}) {
		clear(&o.text)
		constant(&o, 3, value)
		made: u64
		for w, i in slice.reinterpret([]u32, o.text[:]) {
			testing.expect_value(t, w & 31, 3)
			shift := w>>21 & 3 * 16
			part := u64(w>>5 & 0xffff)<<shift
			switch w>>23 {
			case MOVZ>>23: made = part
			case MOVN>>23: made = ~part
			case MOVK>>23: made = made &~ (0xffff<<shift) | part
			case: testing.expectf(t, false, "0x%08x", w)
			}
			testing.expect(t, (w>>23 == MOVK>>23) == (i != 0))
		}
		testing.expect_value(t, i64(made), value)
	}
}

written :: proc(t: ^testing.T, sig: opt.Lab_Sig, code: []opt.Lab_Inst, frame: ^codegen.Frame) -> []u32 {
	f := opt.Lab_Fn{sig = sig, code = code}
	run: codegen.Debug_Run
	run.written = make([]codegen.Written, 1)
	testing.expect_value(t, debug_function(&run, frame, &f, 0), nil)
	return slice.reinterpret([]u32, run.o.text[:])
}

// Nothing that runs on its own can tell it from a plain one.
@(test)
atomic_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for atomic in u16(0) ..= 1 {
		frame: codegen.Frame
		words := written(t, {count = 1, params = {0 = .Obj}, result = .I64}, {
			{op = .Arg, kind = .Obj},
			{op = .Read, kind = .I64, few = {0 = 4, 2 = atomic}},
			{op = .Return, a = 1},
		}, &frame)
		testing.expect_value(t, slice.contains(words, 0x88dffc00), atomic == 1) // ldar w0, [x0]
		testing.expect_value(t, slice.contains(words, 0xb9400000), atomic == 0) // ldr w0, [x0]
	}
}

// The register that's zero is the stack pointer in an address, and a program
// has to stop where it stores to 0.
@(test)
store_to_zero :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	frame: codegen.Frame
	words := written(t, {count = 1, params = {0 = .I64}}, {
		{op = .Arg, kind = .I64},
		{op = .Const, kind = .Obj},
		{op = .Write, a = 1, few = {0 = 8}},
		{op = .Return},
	}, &frame)
	testing.expect(t, slice.contains(words, 0xd2800001)) // mov x1, #0
	testing.expect(t, slice.contains(words, 0xf9000020)) // str x0, [x1]
}

// A conditional branch only reaches 1 MiB, and a plain one 128.
@(test)
far_branches :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for count in ([]int{1000, 60000}) {
		// Two conditional branches over all of it, one of them with its
		// comparison, and one back.
		code := make([]opt.Lab_Inst, count)
		code[0] = {op = .Arg, kind = .I64}
		code[1] = {op = .Lt, kind = .Bool}
		code[2] = {op = .When, a = 1, target = u16(count-2)}
		code[3] = {op = .Ne, kind = .Bool}
		code[4] = {op = .Const, kind = .I64, value = 1}
		for &n in code[5:count-3] do n = {op = .Urem, kind = .I64, b = 4}
		code[count-3] = {op = .Unless, a = 3, target = 1}
		code[count-2] = {op = .Mul, kind = .I64, target = 5} // and another back
		code[count-1] = {op = .Return, a = u16(count-2)}
		frame: codegen.Frame
		words := written(t, {count = 1, result = .I64}, code, &frame)
		testing.expect_value(t, len(words) > 1<<18, count == 60000)
		testing.expect_value(t, len(frame.jumps), 3)
		for jump in frame.jumps {
			at, to := jump.at/4, frame.positions[jump.target]/4
			w := words[at]
			if count == 1000 {
				testing.expect(t, w != B && at + int(i32(w<<8)>>13) == to)
			} else {
				testing.expect_value(t, w>>26, B>>26)
				testing.expect_value(t, at + int(i32(w<<6)>>6), to)
				testing.expect_value(t, words[at-1]>>5 & (1<<19-1), 2)
			}
		}
		// The opposite of each.
		if count == 60000 {
			testing.expect_value(t, words[frame.jumps[0].at/4-1] & 0xff00_000f, B_IF | GREATER_EQUAL)
			testing.expect_value(t, words[frame.jumps[1].at/4-1] & 0xff00_001f, CBNZ)
			testing.expect_value(t, words[frame.jumps[2].at/4-1] & 0xff00_000f, B_IF | EQUAL)
		}
	}
}
