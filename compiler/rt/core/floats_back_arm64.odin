#+build linux
package core

// Calls a C function that gives back a struct of two to four floats or doubles, which AAPCS64 puts in v0 to v3, a register each, and which a release's IR has no result
// for. Everything the function takes is where C has it, on the stack too, so this has no frame. x8, which such a function isn't given anything in, is the address of the
// function's own, two words to keep x19 and the return address in, and four for what comes back. It's written as bytes, as the assembler doesn't take what's given in
// registers that no parameter names.
@(export)
sl_call_floats :: proc "naked" () {
	asm() -> ! [#volatile] {
		#byte 0x13, 0xf9, 0x00, 0xa9 // stp x19, x30, [x8, #8]
		#byte 0xf3, 0x03, 0x08, 0xaa // mov x19, x8
		#byte 0x09, 0x01, 0x40, 0xf9 // ldr x9, [x8]
		#byte 0x20, 0x01, 0x3f, 0xd6 // blr x9
		#byte 0x60, 0x86, 0x01, 0x6d // stp d0, d1, [x19, #24]
		#byte 0x62, 0x8e, 0x02, 0x6d // stp d2, d3, [x19, #40]
		#byte 0x73, 0xfa, 0x40, 0xa9 // ldp x19, x30, [x19, #8]
		#byte 0xc0, 0x03, 0x5f, 0xd6 // ret, to what's in x30
		brk 1 // never reached
	}()
}

// What floats_back in src/backend_lab_outside.odin reads the address from, and doesn't name the procedure: its calls pass different things to it, and LLVM would make a
// call to one it can see agree with it.
@(export)
sl_call_floats_at: proc "naked" () = sl_call_floats
