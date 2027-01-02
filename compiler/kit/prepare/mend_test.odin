package prepare

import "core:slice"
import "core:strings"
import "core:testing"

PLAIN :: Way{name = "plain"}
ASAN :: Way{name = "asan", sanitizer = .Address}
TSAN :: Way{name = "tsan", sanitizer = .Thread}

// Each line of Odin's text and what it becomes.
@(private = "file")
becomes :: proc(t: ^testing.T, way: Way, wasm: bool, lines: ..[2]string, loc := #caller_location) {
	context.allocator = context.temp_allocator
	for line in lines {
		mended, _ := mend(line[0], way, wasm)
		got := strings.trim_suffix(mended, "\n")
		testing.expectf(t, got == line[1], "%s\n became %s\n and not %s", line[0], got, line[1], loc = loc)
	}
}

@(test)
what_the_runtime_exports_is_the_programs :: proc(t: ^testing.T) {
	becomes(t, PLAIN, false,
		{"define dllexport ptr @sl_alloc(i64 %0) #3 {", "define dso_local ptr @sl_alloc(i64 %0) #3 {"},
		{"define ptr @sl_alloc(i64 %0) #3 {", "define dso_local ptr @sl_alloc(i64 %0) #3 {"},
		{"define extern_weak i1 @sl_cancelled() #3 {", "define weak dso_local i1 @sl_cancelled() #3 {"},
		{"define dso_local void @sl_cleanup(ptr %0) #3 {", "define dso_local void @sl_cleanup(ptr %0) #3 {"},
		{"define dllexport ptr @__tsan_default_suppressions() #3 {", "define dso_local ptr @__tsan_default_suppressions() #3 {"},
		{"define dllexport i1 @__wrap_sl_wait_turn() #3 {", "define dso_local i1 @__wrap_sl_wait_turn() #3 {"},
		{"@sl_where = dllexport global ptr null, align 8", "@sl_where = dso_local global ptr null, align 8"},
		{"@sl_unwinding = internal thread_local(initialexec) global i8 0", "@sl_unwinding = dso_local thread_local(initialexec) global i8 0"},
		// A thread's variable that only the runtime uses isn't called `sl_*`, and no other variable of its own is.
		{"@\"core::[memory.odin]::blocks\" = internal thread_local(initialexec) global i64 0", "@\"core::[memory.odin]::blocks\" = internal thread_local(initialexec) global i64 0"},
		{"@sl_private = internal global i64 0", "@sl_private = internal global i64 0"},
	)
}

@(test)
what_odin_brings_is_the_objects_own :: proc(t: ^testing.T) {
	becomes(t, PLAIN, false,
		{"define i128 @__divti3(i128 %0, i128 %1) #4 {", "define internal i128 @__divti3(i128 %0, i128 %1) #4 {"},
		{"define linkonce_odr i128 @__modti3(i128 %0, i128 %1) #4 {", "define internal i128 @__modti3(i128 %0, i128 %1) #4 {"},
		// A name in quotes can have an `@` and brackets in it, and so can a type's before it.
		{"define %\"[]u8 @ x\" @\"core::text(a, b)\"(ptr %0) #4 {", "define internal %\"[]u8 @ x\" @\"core::text(a, b)\"(ptr %0) #4 {"},
		{"define internal void @\"core::grow\"(ptr %0) #4 {", "define internal void @\"core::grow\"(ptr %0) #4 {"},
		{"@__$startup_runtime = global i8 0", "@__$startup_runtime = internal global i8 0"},
		// A text is in a section of its own, so any linker can leave it out.
		{"@csbs$0 = private unnamed_addr constant [3 x i8] c\"ab\\00\"", "@csbs$0 = private constant [3 x i8] c\"ab\\00\""},
		// What's only named here is somebody else's.
		{"@environ = external global ptr", "@environ = external global ptr"},
		{"declare i32 @close(i32) #5", "declare i32 @close(i32) #5"},
		// And what LLVM finds by name stays as it is.
		{"@llvm.used = appending global [1 x ptr] [ptr @x], section \"llvm.metadata\"", "@llvm.used = appending global [1 x ptr] [ptr @x], section \"llvm.metadata\""},
	)
}

@(test)
procedures_are_as_c_has_them :: proc(t: ^testing.T) {
	becomes(t, PLAIN, false,
		{"attributes #3 = { noinline nonlazybind \"target-cpu\"=\"x86-64\" }", "attributes #3 = { noinline uwtable \"probe-stack\"=\"inline-asm\" \"target-cpu\"=\"x86-64\" }"},
		{"!4 = !{i32 2, !\"RtLibUseGOT\", i32 1}", "!4 = !{i32 7, !\"PIE Level\", i32 2}"},
		{"!3 = !{i32 8, !\"PIC Level\", i32 2}", "!3 = !{i32 8, !\"PIC Level\", i32 2}"},
	)
	becomes(t, ASAN, false, {"attributes #3 = { nonlazybind }", "attributes #3 = { uwtable \"probe-stack\"=\"inline-asm\" \"frame-pointer\"=\"all\" }"})
	becomes(t, PLAIN, true, {"attributes #3 = { nonlazybind }", "attributes #3 = { nonlazybind }"})
}

@(test)
a_sanitizer_sees_into_the_rest :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	ALONE, SEEN :: "define internal void @\"tasks::[schedule.odin]::switch_to\"(ptr %0, i1 %1) unnamed_addr #7 !dbg !9 {\n", "define dllexport void @sl_free(ptr %0) #7 !dbg !9 {\n"
	LIKE_IT :: "define internal void @\"tasks::[schedule.odin]::switch_to_it\"(ptr %0) #7 {\n"
	text, found := mend(ALONE + SEEN + LIKE_IT, ASAN, false, {"switch_to"})
	testing.expect_value(t, text, ALONE + "define dso_local void @sl_free(ptr %0) sanitize_address #7 !dbg !9 {\n" +
		"define internal void @\"tasks::[schedule.odin]::switch_to_it\"(ptr %0) sanitize_address #7 {\n")
	testing.expect_value(t, found, 1)
	text, found = mend(SEEN, TSAN, false, {"switch_to"})
	testing.expect_value(t, text, "define dso_local void @sl_free(ptr %0) sanitize_thread #7 !dbg !9 {\n")
	testing.expect_value(t, found, 0) // it went into what calls it, so there's no kit
}

// Each procedure of the runtime that the source keeps a sanitizer out of has to be known here, or the sanitizer would see into it.
@(test)
what_a_sanitizer_leaves_alone_is_said_in_the_source :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	SOURCE :: `
// Why it is.
@(private, no_sanitize_address)
switch_to :: proc "contextless" (next: ^Task) {
	@(static) no_sanitize_thread: int
}

when LINUX {
	@(private = "file", no_sanitize_thread)
	@(no_sanitize_address, cold)
	both :: #force_no_inline proc() {}
}

@(private)
neither :: proc() {}
`
	left_alone: [Sanitizer][dynamic]string
	note_left_alone(SOURCE, &left_alone)
	testing.expectf(t, slice.equal(left_alone[.Address][:], []string{"switch_to", "both"}), "%v", left_alone[.Address])
	testing.expectf(t, slice.equal(left_alone[.Thread][:], []string{"both"}), "%v", left_alone[.Thread])
}

@(test)
webassembly_exports_what_the_page_calls :: proc(t: ^testing.T) {
	becomes(t, PLAIN, true,
		{"attributes #1 = { \"wasm-export-name\"=\"sl_list_grow\" }", "attributes #1 = { \"no-trapping-math\"=\"true\" }"},
		{"attributes #9 = { nounwind \"wasm-export-name\"=\"sl_out_div\" }", "attributes #9 = { nounwind \"no-trapping-math\"=\"true\" }"},
		{"attributes #3 = { \"wasm-export-name\"=\"sl_wasm_start\" }", "attributes #3 = { \"wasm-export-name\"=\"sl_wasm_start\" }"},
		// What's missing is the linker's to say. What the page has is imported from there.
		{"attributes #4 = { noreturn \"wasm-import-module\"=\"env\" \"wasm-import-name\"=\"sl_panic\" }", "attributes #4 = { noreturn \"no-trapping-math\"=\"true\" }"},
		{"attributes #5 = { \"wasm-import-module\"=\"sloppy\" \"wasm-import-name\"=\"switch\" }", "attributes #5 = { \"wasm-import-module\"=\"sloppy\" \"wasm-import-name\"=\"switch\" }"},
		// A thread's variables are plain ones there.
		{"@sl_unwinding = internal global i8 0, align 1", "@sl_unwinding = dso_local global i8 0, align 1"},
		{"@sl_free_lists.sloppy = internal global [16 x ptr] zeroinitializer", "@sl_free_lists.sloppy = internal global [16 x ptr] zeroinitializer"},
	)
}

@(test)
webassembly_keeps_the_c_librarys_memcpy :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	text := "define ptr @memcpy(ptr %0, ptr %1, i32 %2) #4 {\nentry:\n  br label %loop\n\nloop:\n  ret ptr %0\n}\n\ndefine void @sl_after(ptr %0) #4 {\n  ret void\n}\n"
	with_c, _ := mend(text, PLAIN, true)
	testing.expect_value(t, with_c, "declare ptr @memcpy(ptr %0, ptr %1, i32 %2) #4\n\ndefine dso_local void @sl_after(ptr %0) #4 {\n  ret void\n}\n")
	without, _ := mend(text, PLAIN, false)
	testing.expect(t, strings.has_prefix(without, "define internal ptr @memcpy("))
}

@(test)
assembly_is_quoted :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	put_assembly(&b, "\t.section\t.text.f,\"\",@\nf:\n")
	testing.expect_value(t, strings.to_string(b), "module asm \"\\09.section\\09.text.f,\\22\\22,@\"\nmodule asm \"f:\"\n")
}
