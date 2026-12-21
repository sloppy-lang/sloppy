package sloppy

import "core:os"
import "core:strings"

// What a build would say is wrong with the program's `extern` blocks, said by `check` too, so that a program that checks doesn't then fail to
// build at one: a declaration that disagrees with its header, as a `string` where C returns an `int` (backend_lab_ir_said.odin). It's the
// comparison a build makes (lab_ir_imports), with the facts a build prepares from the headers and keeps in the same cache, so a build after a
// check prepares nothing again, nor a check after a build. What isn't a mistake of the program's, as C that can't be prepared or what a
// strict build can't call yet, is left for `build` to say.
check_externs :: proc(file: ^Source_File) {
	if program_has_errors(file) || !program_has_c() do return
	if os.get_env("SLOPPY_BACKEND", context.temp_allocator) == "c" do return
	// The page's check, given the table `emit-ll` reads: a system header's facts are there, and they're all the page has.
	if lab_ll_sigs != nil {
		if program_c_on_page() do lab_ir_imports()
		return
	}
	check_externs_with_kit()
}

// Whether any package of the program's own declares C: an `extern` block, a C type, or a `link`. The standard library's are its own.
@(private = "file")
program_has_c :: proc() -> bool {
	for pkg in c.packages {
		if pkg != c.root && (pkg.lib != nil || pkg.file != nil && strings.has_prefix(pkg.file.path, "<")) do continue
		if len(pkg.ast.includes) > 0 || len(pkg.ast.links) > 0 do return true
		for d in pkg.ast.fns do if d.is_extern do return true
		for d in pkg.ast.types do if d.kind == .Foreign || d.c_header != "" || d.c_struct != nil || d.c_number != "" do return true
	}
	return c.user_ast != nil && (len(c.user_ast.includes) > 0 || len(c.user_ast.links) > 0)
}

// Whether all the program's C is system headers the page's table has. Anything else isn't in a build for WebAssembly, which Run says.
@(private = "file")
program_c_on_page :: proc() -> bool {
	for pkg in c.packages {
		if pkg != c.root && (pkg.lib != nil || pkg.file != nil && strings.has_prefix(pkg.file.path, "<")) do continue
		if len(pkg.ast.links) > 0 do return false
		for h in pkg.ast.includes {
			if h not_in lab_ll_sigs.headers || path_exists(strings.concatenate({pkg.dir, "/", h}, context.temp_allocator)) do return false
		}
	}
	return true
}
