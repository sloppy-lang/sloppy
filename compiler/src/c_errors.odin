package sloppy

import "core:fmt"
import "core:strings"

// What the compiler can say of a C compiler's or a linker's error, said before their own lines, which follow unchanged. Only what it knows the cause
// of is said, so an error it doesn't know gets nothing more.

// How a C compile or a link that failed is reported: the compiler's word first, if it has one, then what the C compiler said.
report_c_failure :: proc(program, said: string) {
	if why := explain_c_errors(said); why != "" do fmt.eprint(why)
	fmt.eprintfln("sloppy: %s failed:\n%s", program, said)
}

explain_c_errors :: proc(said: string) -> string {
	out := strings.builder_make(context.temp_allocator)
	// clang says "call to undeclared function 'f'", and gcc "implicit declaration of function 'f'", with its own quotes where it can.
	told := make(map[string]bool, context.temp_allocator)
	for prefix in ([]string{"call to undeclared function ", "call to undeclared library function ", "implicit declaration of function "}) {
		for name in names_after(said, prefix) {
			if name in told do continue
			told[name] = true
			undeclared_extern(&out, name)
		}
	}
	return strings.to_string(out)
}

// Each identifier that's quoted right after `prefix` in `said`.
@(private = "file")
names_after :: proc(said, prefix: string) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	rest := said
	for {
		at := strings.index(rest, prefix)
		if at < 0 do break
		rest = rest[at + len(prefix):]
		name := rest
		// ' or ` in ASCII, or gcc's ‘, which is three bytes.
		if strings.has_prefix(name, "‘") do name = name[len("‘"):]
		else if len(name) > 0 && (name[0] == '\'' || name[0] == '`') do name = name[1:]
		else do continue
		end := 0
		for end < len(name) && is_c_identifier_byte(name[end]) do end += 1
		if end > 0 do append(&names, name[:end])
	}
	return names[:]
}

is_c_identifier_byte :: proc(b: u8) -> bool {
	return b == '_' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9'
}

// A function an `extern` block declares and its header doesn't. C would take it to return an `int` and to take whatever it's passed, so a call
// of it is an error. Most often it's a library that declares a function only where its implementation is compiled, as some single-header ones do.
@(private = "file")
undeclared_extern :: proc(out: ^strings.Builder, name: string) {
	for pkg in c.packages {
		if pkg.ast == nil do continue
		for d in pkg.ast.fns {
			if !d.is_extern || (d.c_name != "" ? d.c_name : d.name) != name do continue
			fmt.sbprintf(out, "sloppy: %s:%d: `%s` is in an `extern` block for %s, and C finds no declaration of it there, so it can't be called.\n", path_at(pkg.file, d.pos.offset), d.pos.line, name, d.c_header)
			fmt.sbprintf(out, "  Check its name, and that the header declares it. Some single-header libraries declare a function only in their implementation part. Then write a small header that declares the ones you call, and name that in the `extern` block.\n")
			return
		}
	}
}
