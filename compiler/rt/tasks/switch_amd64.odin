package tasks

// Saves the registers that a call keeps on this stack, stores where the stack is through `save`, and carries on with the stack at `to`. It's written as bytes,
// as the assembler doesn't take `rsp` and `rbp`. Its parameters, `save: ^rawptr` in rdi and `to: rawptr` in rsi, aren't declared, as it has nowhere to put
// them: see `switch_stacks`.
@(export)
sl_switch_stacks :: proc "naked" () {
	asm() -> ! [#volatile] {
		#byte 0x55             // push rbp
		#byte 0x53             // push rbx
		#byte 0x41, 0x54       // push r12
		#byte 0x41, 0x55       // push r13
		#byte 0x41, 0x56       // push r14
		#byte 0x41, 0x57       // push r15
		#byte 0x48, 0x89, 0x27 // mov [rdi], rsp
		#byte 0x48, 0x89, 0xf4 // mov rsp, rsi
		#byte 0x41, 0x5f       // pop r15
		#byte 0x41, 0x5e       // pop r14
		#byte 0x41, 0x5d       // pop r13
		#byte 0x41, 0x5c       // pop r12
		#byte 0x5b             // pop rbx
		#byte 0x5d             // pop rbp
		ret
	}()
}

// What a switch finds on a stack: the registers, and after them where it returns to. A new stack has that one word below its top, which leaves it as a
// procedure expects it at its start: 8 bytes short of a multiple of 16, as after a call.
@(private)
Switched :: struct {
	registers: [6]uintptr,
	returns:   proc "c" (),
	_:         uintptr, // the return address that `returns` finds: it has none, and a zero is how a backtrace sees that the stack ends
}

@(private)
first_switch :: proc "contextless" (entry: proc "c" ()) -> Switched {
	return {returns = entry}
}
