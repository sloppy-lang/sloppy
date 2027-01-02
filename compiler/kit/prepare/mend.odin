package prepare

import "core:fmt"
import "core:slice"
import "core:strings"

// What LLVM's text has to say that Odin can't, and what Odin says in it that isn't so for the runtime. The text is LLVM's own, one thing to a line, so how a
// line starts says what it's about:
//
// - A procedure or variable called `sl_*` is the whole program's, which is an executable, so nothing outside can take its place. Odin exports it as from a
//   shared library, writes a weak procedure as `extern_weak`, which only a declaration can be, and won't export a thread's variable at all.
// - So is one called `__tsan_default_*`, which the thread sanitizer asks for what it should do in this program, and `__wrap_sl_*`, which a program with tasks
//   is linked to have in the place of an `sl_*`.
// - Everything else that's defined is this object's own. Odin gives helpers of its own, as `__divti3`, names that every object it makes has.
// - A procedure has what clang says of C: it can be unwound through, as a trace after a panic does, and it touches a frame larger than a page one page at a
//   time (`-fstack-clash-protection`), so it can't step over a guard page. The sanitizers read a stack by its frame pointers.
// - A constant has a section of its own. Without an address that matters, as Odin has it, LLVM puts all texts in one section, and GNU ld leaves a section out
//   only as a whole: every program would have all that the runtime can say, which is 12 KB.
// - A sanitizer sees into the procedures that have an attribute for it, which Odin only writes when it's told of the sanitizer. All have it but `left_alone`.
// - What isn't in the program is called as C calls it, and not through the global offset table.
// - For WebAssembly, `memcpy` and its like are the C library's. Odin brings loops over bytes that would take their place in the whole program. It has a module
//   export every exported procedure too, which would keep them all in every program, and import what's missing, which nobody would hear of until the program
//   starts. Only `sl_wasm_*`, which the page calls, are exported. And as a thread's variables are plain ones there, those called `sl_*` with no dot are found
//   by their names.
//
// Gives how many procedures it left alone too, as one that Odin had put into another would be seen into there.
mend :: proc(text: string, way: Way, wasm: bool, left_alone: []string = nil) -> (mended: string, found: int) {
	out := strings.builder_make(0, len(text) + len(text) / 16)
	write :: strings.write_string
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		switch {
		case strings.has_prefix(line, "define "):
			before, name, after := around_name(line[len("define "):])
			how, type := linkage(before)
			switch {
			case wasm && name_in(name, "memcpy", "memmove", "memset", "bzero"):
				write(&out, "declare ")
				write(&out, type)
				write(&out, name)
				write(&out, strings.trim_suffix(after, " {"))
				for body in strings.split_lines_iterator(&rest) do if body == "}" do break
			case:
				write(&out, "define ")
				switch {
				case how == "internal", how == "private": write(&out, before)
				case strings.has_prefix(name, "@sl_"), strings.has_prefix(name, "@__tsan_default_"), strings.has_prefix(name, "@__wrap_sl_"):
					if strings.has_suffix(how, "weak") do write(&out, "weak ")
					write(&out, "dso_local ")
					write(&out, type)
				case:
					write(&out, "internal ")
					write(&out, type)
				}
				write(&out, name)
				switch {
				case way.sanitizer == .None:
				case slice.contains(left_alone, last_part(name)): found += 1
				case:
					group := strings.last_index(after, " #") // which attributes it has, by their number
					write(&out, after[:group])
					write(&out, way.sanitizer == .Address ? " sanitize_address" : " sanitize_thread")
					after = after[group:]
				}
				write(&out, after)
			}
		case strings.has_prefix(line, "@"):
			_, name, after := around_name(line)
			how, what := linkage(after[len(" = "):])
			write(&out, name)
			write(&out, " = ")
			switch {
			case strings.has_prefix(name, "@sl_") && (how == "" || how == "internal" && (strings.has_prefix(what, "thread_local") || wasm && !strings.contains(name, "."))):
				write(&out, "dso_local ")
			case:
				write(&out, how == "" ? "internal" : how)
				write(&out, " ")
			}
			write(&out, strings.trim_prefix(what, "unnamed_addr "))
		case !wasm && strings.has_prefix(line, "attributes #"):
			// Every procedure Odin writes has `nonlazybind`, so what's put in its place is on all of them.
			says := "uwtable \"probe-stack\"=\"inline-asm\""
			if way.sanitizer != .None do says = "uwtable \"probe-stack\"=\"inline-asm\" \"frame-pointer\"=\"all\""
			said, _ := strings.replace(line, "nonlazybind", says, 1)
			write(&out, said)
		case wasm && strings.has_prefix(line, "attributes #"):
			// A group can't be empty, so what takes their place is what clang says of all of C's.
			said := line
			if !strings.contains(line, "\"wasm-export-name\"=\"sl_wasm_") do said = with_pair_replaced(said, "\"wasm-export-name\"=\"", "\"no-trapping-math\"=\"true\"")
			said = with_pair_replaced(said, "\"wasm-import-module\"=\"env\" \"wasm-import-name\"=\"", "\"no-trapping-math\"=\"true\"")
			write(&out, said)
		case !wasm && strings.has_suffix(line, " = !{i32 2, !\"RtLibUseGOT\", i32 1}"):
			write(&out, line[:strings.index_byte(line, ' ')])
			write(&out, " = !{i32 7, !\"PIE Level\", i32 2}")
		case: write(&out, line)
		}
		strings.write_byte(&out, '\n')
	}
	return strings.to_string(out), found
}

// The procedures in a source that are `@(no_sanitize_address)` or `@(no_sanitize_thread)`, by their names.
note_left_alone :: proc(source: string, left_alone: ^[Sanitizer][dynamic]string) {
	rest := source
	by: bit_set[Sanitizer]
	for line in strings.split_lines_iterator(&rest) {
		said := strings.trim_space(line)
		for strings.has_prefix(said, "@(") {
			attributes, _, after := strings.partition(said, ")")
			if strings.contains(attributes, "no_sanitize_address") do by += {.Address}
			if strings.contains(attributes, "no_sanitize_thread") do by += {.Thread}
			said = strings.trim_space(after)
		}
		if said == "" do continue
		name, _, _ := strings.partition(said, " :: ")
		for sanitizer in by do append(&left_alone[sanitizer], strings.clone(name))
		by = {}
	}
}

// A line in which what starts with `pair` and ends with the next quote is `instead`, or the line as it is without one.
@(private = "file")
with_pair_replaced :: proc(line, pair, instead: string) -> string {
	start := strings.index(line, pair)
	if start < 0 do return line
	end := start + len(pair)
	end += strings.index_byte(line[end:], '"') + 1
	return strings.concatenate({line[:start], instead, line[end:]})
}

// Assembly as LLVM's text has it.
put_assembly :: proc(out: ^strings.Builder, assembly: string) {
	rest := assembly
	for line in strings.split_lines_iterator(&rest) {
		strings.write_string(out, "module asm \"")
		for c in transmute([]u8)line {
			if c >= ' ' && c < 0x7f && c != '"' && c != '\\' do strings.write_byte(out, c)
			else do fmt.sbprintf(out, "\\%02X", c)
		}
		strings.write_string(out, "\"\n")
	}
}

// A definition's first name, `@` and all, and what's before and after it. Names with anything but letters, digits, `.`, `_`, `$` and `-` are in quotes, and so
// are types' before it.
@(private = "file")
around_name :: proc(text: string) -> (before, name, after: string) {
	quoted, start := false, -1
	for c, i in transmute([]u8)text {
		if c == '"' do quoted = !quoted
		if quoted do continue
		if start < 0 {
			if c == '@' do start = i
			continue
		}
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '$', '-', '"':
		case: return text[:start], text[start:i], text[i:]
		}
	}
	return text, "", ""
}

// How what's defined is linked, if that's said, and what's left without it and without what Odin says of it for a shared library.
@(private = "file")
linkage :: proc(text: string) -> (how, rest: string) {
	rest = text
	for {
		word := rest[:max(strings.index_byte(rest, ' '), 0)]
		switch word {
		case "private", "internal", "available_externally", "linkonce", "linkonce_odr", "weak", "weak_odr", "common", "appending", "extern_weak", "external": how = word
		case "dso_local", "dllexport", "dllimport":
		case: return
		}
		rest = rest[len(word) + 1:]
	}
}

// The name that the source has for what's called `@"tasks::[schedule.odin]::switch_to"`.
@(private = "file")
last_part :: proc(name: string) -> string {
	bare := strings.trim(name, "@\"")
	return bare[strings.last_index(bare, "::") + 2:] if strings.contains(bare, "::") else bare
}

@(private = "file")
name_in :: proc(name: string, names: ..string) -> bool {
	for one in names do if name[1:] == one do return true
	return false
}
