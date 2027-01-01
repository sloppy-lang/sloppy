package tasks

// WebAssembly can't reach its own call stack. With JavaScript Promise Integration, a browser or Node gives each task one, with nothing rewritten after linking.
// A task gives way by calling the page's `sloppy.switch`, wrapped in `WebAssembly.Suspending`, which suspends this stack and starts or resumes the other. A new
// task starts through `sl_wasm_start`, which the page wraps in `WebAssembly.promising`, as it does `_start`.
//
// What has an address is on another stack, in the program's own memory, whose top is `__stack_pointer`. That one is switched here.

// What a task's `sp` points at, and what the page knows it by. It's at the low end of the task's stack.
@(private = "file")
Fiber :: struct {
	stack_pointer: rawptr, // `__stack_pointer` where it gave way, or for a new task the top of its stack
	entry:         proc "c" (),
	started:       bool,
}

@(private = "file")
main_fiber: Fiber // of the task that the page started the program on

foreign import page "sloppy"

@(private = "file", default_calling_convention = "c")
foreign page {
	// `fresh` says whether `to` is a new one, since the page can't tell: a task that has ended leaves a suspended stack behind for good, and the next task made
	// gets its memory, and so its address.
	@(link_name = "switch")
	page_switch :: proc(from, to: ^Fiber, fresh: b32) ---
}

// In switch_wasm32.s, as nothing that LLVM offers moves it: a procedure with `llvm.stackrestore` alone comes out empty.
@(private = "file", default_calling_convention = "c")
foreign _ {
	sl_wasm_get_sp :: proc() -> rawptr ---
	sl_wasm_set_sp :: proc(to: rawptr) ---
}

@(private)
switch_stacks :: #force_no_inline proc "contextless" (save: ^rawptr, to: rawptr) {
	if save^ == nil do save^ = &main_fiber
	self, next := (^Fiber)(save^), (^Fiber)(to)
	self.started = true // `main`'s never went through `sl_wasm_start`
	self.stack_pointer = sl_wasm_get_sp()
	page_switch(self, next, !next.started)
	sl_wasm_set_sp(self.stack_pointer) // whoever switched here left their own
}

// Called by the page, with a new task, on the call stack it made for it.
@(export)
sl_wasm_start :: proc "c" (fiber: rawptr) {
	self := (^Fiber)(fiber)
	self.started = true
	sl_wasm_set_sp(self.stack_pointer)
	self.entry()
}

// Has the first switch to a stack start `entry`.
@(private)
stack_start :: proc "contextless" (stack: [^]u8, entry: proc "c" ()) -> (sp: rawptr) {
	fiber := (^Fiber)(stack)
	fiber^ = {stack_pointer = &stack[scheduler.stack_size &~ 15], entry = entry}
	return fiber
}
