#+build !wasi
package sloppy

import "core:os"
import "core:strings"

Lab_Small_Import :: struct {
	name, checks, source: string,
	header_hash: u64,
}

lab_import_wrapper :: proc(symbol, name: string) -> string {
	return aprintf("int64_t %s(int64_t sl_a0) {{ int64_t sl_t1 = %s(sl_a0);\nreturn sl_t1;\n}}", symbol, name)
}

// The diagnostic checks follow the wrapper and don't produce code. Moving
// the extern block by a line shouldn't rebuild an already checked interface.
// Keep the original lines for Clang on every miss, including header edits.
lab_import_seed :: proc(shim: Lab_Small_Import, dir: string) -> string {
	key := strings.builder_make()
	sbprintf(&key, "%s\x00%016x\x00%s", dir, shim.header_hash, strings.trim_suffix(shim.source, shim.checks))
	checks := shim.checks
	for line in strings.split_lines_iterator(&checks) {
		if !strings.has_prefix(line, "#line ") do sbprintf(&key, "%s\n", line)
	}
	return strings.to_string(key)
}

// One local prototype. Anything that could change the rest of the
// translation unit (macros, inline definitions, other includes) needs C.
lab_import_prototype :: proc(text, name: string) -> bool {
	decl := strings.trim_space(text)
	for directive in ([]string{"#pragma once\n", "#include <stdint.h>\n"}) {
		decl = strings.trim_space(strings.trim_prefix(decl, directive))
	}
	decl = strings.trim_space(strings.trim_prefix(decl, "extern "))
	open := strings.index_byte(decl, '(')
	if open < 0 || !strings.has_suffix(decl, ");") do return false
	head := strings.fields(decl[:open], context.temp_allocator)
	arg := strings.fields(decl[open+1:len(decl)-2], context.temp_allocator)
	return len(head) == 2 && head[0] == "int64_t" && head[1] == name &&
	       (len(arg) == 1 || len(arg) == 2 && is_c_name(arg[1])) && arg[0] == "int64_t"
}

lab_small_import :: proc(source, dir: string) -> Lab_Small_Import {
	ast := c.user_ast
	if len(ast.includes) != 1 || len(ast.links) != 1 || !strings.has_suffix(ast.links[0].path, ".a") ||
	   root_package_dir() != dir || len(c.packages) != 1 {return {}}
	header := ast.includes[0]
	if !strings.has_suffix(header, ".h") || !is_c_name(strings.trim_suffix(header, ".h")) ||
	   !plain_debug_headers(dir, header) {return {}}
	includes := source[:c_layout.includes_end]
	if includes != tprintf("%s#include \"%s\"\n%s", DEBUG_HEADERS, header, DEBUG_ENDS) do return {}
	name := ""
	for d in ast.fns {
		if !d.is_extern do continue
		if name != "" || d.c_sig == nil || !d.c_sig.checked || d.c_sig.header != header || d.is_blocking do return {}
		name = d.c_name != "" ? d.c_name : d.name
	}
	if !is_c_name(name) || strings.has_prefix(name, "lab_") do return {}
	data, err := os.read_entire_file(tprintf("%s/%s", dir, header), context.temp_allocator)
	if err != nil || !lab_import_prototype(string(data), name) do return {}
	tail := source[c_layout.tail:]
	main := strings.index(tail, "int main(")
	if main < 0 || !strings.has_prefix(tail, "#pragma GCC diagnostic push\n") ||
	   !strings.has_suffix(tail[:main], "#pragma GCC diagnostic pop\n#line 1 \"sloppy-generated\"\n") {return {}}
	checks := tail[:main]
	wrapper := lab_import_wrapper(tprintf("lab_import_%s", name), name)
	return {name, checks, aprintf("%s%s\n%s", includes, wrapper, checks), text_hash(string(data))}
}
