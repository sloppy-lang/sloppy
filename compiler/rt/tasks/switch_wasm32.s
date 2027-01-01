# Reads and sets the top of the stack in memory, for switch_wasm32.odin.

	.globaltype	__stack_pointer, i32

	.section	.text.sl_wasm_get_sp,"",@
	.globl	sl_wasm_get_sp
	.type	sl_wasm_get_sp,@function
sl_wasm_get_sp:
	.functype	sl_wasm_get_sp () -> (i32)
	global.get	__stack_pointer
	end_function

	.section	.text.sl_wasm_set_sp,"",@
	.globl	sl_wasm_set_sp
	.type	sl_wasm_set_sp,@function
sl_wasm_set_sp:
	.functype	sl_wasm_set_sp (i32) -> ()
	local.get	0
	global.set	__stack_pointer
	end_function
