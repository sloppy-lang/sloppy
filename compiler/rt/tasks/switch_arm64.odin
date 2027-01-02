package tasks

// Saves the registers that a call keeps on this stack, stores where the stack is through `save`, and carries on with the stack at `to`. Those are x19 to x30
// and the low halves of v8 to v15. x18 belongs to the system on macOS, and is left alone. It's written as bytes, as the assembler doesn't take `sp`. Its
// parameters, `save: ^rawptr` in x0 and `to: rawptr` in x1, aren't declared, as it has nowhere to put them: see `switch_stacks`.
@(export)
sl_switch_stacks :: proc "naked" () {
	asm() -> ! [#volatile] {
		#byte 0xff, 0x83, 0x02, 0xd1 // sub sp, sp, #160
		#byte 0xf3, 0x53, 0x00, 0xa9 // stp x19, x20, [sp, #0]
		#byte 0xf5, 0x5b, 0x01, 0xa9 // stp x21, x22, [sp, #16]
		#byte 0xf7, 0x63, 0x02, 0xa9 // stp x23, x24, [sp, #32]
		#byte 0xf9, 0x6b, 0x03, 0xa9 // stp x25, x26, [sp, #48]
		#byte 0xfb, 0x73, 0x04, 0xa9 // stp x27, x28, [sp, #64]
		#byte 0xfd, 0x7b, 0x05, 0xa9 // stp x29, x30, [sp, #80]
		#byte 0xe8, 0x27, 0x06, 0x6d // stp d8, d9, [sp, #96]
		#byte 0xea, 0x2f, 0x07, 0x6d // stp d10, d11, [sp, #112]
		#byte 0xec, 0x37, 0x08, 0x6d // stp d12, d13, [sp, #128]
		#byte 0xee, 0x3f, 0x09, 0x6d // stp d14, d15, [sp, #144]
		#byte 0xe9, 0x03, 0x00, 0x91 // mov x9, sp
		#byte 0x09, 0x00, 0x00, 0xf9 // str x9, [x0]
		#byte 0x3f, 0x00, 0x00, 0x91 // mov sp, x1
		#byte 0xf3, 0x53, 0x40, 0xa9 // ldp x19, x20, [sp, #0]
		#byte 0xf5, 0x5b, 0x41, 0xa9 // ldp x21, x22, [sp, #16]
		#byte 0xf7, 0x63, 0x42, 0xa9 // ldp x23, x24, [sp, #32]
		#byte 0xf9, 0x6b, 0x43, 0xa9 // ldp x25, x26, [sp, #48]
		#byte 0xfb, 0x73, 0x44, 0xa9 // ldp x27, x28, [sp, #64]
		#byte 0xfd, 0x7b, 0x45, 0xa9 // ldp x29, x30, [sp, #80]
		#byte 0xe8, 0x27, 0x46, 0x6d // ldp d8, d9, [sp, #96]
		#byte 0xea, 0x2f, 0x47, 0x6d // ldp d10, d11, [sp, #112]
		#byte 0xec, 0x37, 0x48, 0x6d // ldp d12, d13, [sp, #128]
		#byte 0xee, 0x3f, 0x49, 0x6d // ldp d14, d15, [sp, #144]
		#byte 0xff, 0x83, 0x02, 0x91 // add sp, sp, #160
		#byte 0xc0, 0x03, 0x5f, 0xd6 // ret, to what's in x30
		brk 1 // never reached
	}()
}

// What a switch finds on a stack: the registers, among them x30, which is where it returns to.
@(private)
Switched :: struct {
	registers: [11]uintptr, // x19 to x29
	returns:   proc "c" (),
	floats:    [8]f64,
}

// A new stack's first switch goes to `enter`, which finds `entry` in x19.
@(private)
first_switch :: proc "contextless" (entry: proc "c" ()) -> Switched {
	return {registers = {0 = uintptr(rawptr(entry))}, returns = (proc "c" ())(rawptr(enter))}
}

// A switch leaves x30 with where it went, and `entry` would keep that as where it returns to. It has nowhere to return to, and a zero there is how a backtrace
// or a debugger sees that the stack ends. Without it, they read past the top of the stack.
@(private = "file")
enter :: proc "naked" () {
	asm() -> ! [#volatile] {
		#byte 0xfe, 0x03, 0x1f, 0xaa // mov x30, xzr
		#byte 0x60, 0x02, 0x1f, 0xd6 // br x19
		brk 1 // never reached
	}()
}
