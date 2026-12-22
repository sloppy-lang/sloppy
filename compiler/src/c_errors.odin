package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// What the compiler can say of a C compiler's or a linker's error, said before their own lines, which follow unchanged. Only what it knows the cause
// of is said, so an error it doesn't know gets nothing more.

// How a C compile or a link that failed is reported: the compiler's word first, if it has one, then what the C compiler said.
report_c_failure :: proc(program, said: string) {
	if why := explain_c_errors(said); why != "" do fmt.eprint(why)
	fmt.eprintfln("sloppy: %s failed:\n%s", program, said)
}

// Where the program's own C is written, and its name, which begins each of its files: a linked file's begins `linked-`. Set by `compile`.
c_program_dir, c_program_name: string

explain_c_errors :: proc(said: string) -> string {
	out := strings.builder_make(context.temp_allocator)
	// clang says "call to undeclared function 'f'", and gcc "implicit declaration of function 'f'", with its own quotes where it can. Only an error in the
	// program's own C, which every `extern` header is included in, is the `extern` block's: a linked file that calls it without the header has its own.
	told := make(map[string]bool, context.temp_allocator)
	for line in strings.split_lines(said, context.temp_allocator) {
		if !in_programs_c(line) do continue
		for prefix in ([]string{"call to undeclared function ", "call to undeclared library function ", "implicit declaration of function "}) {
			for name in names_after(line, prefix) {
				if name in told do continue
				told[name] = true
				undeclared_extern(&out, name)
			}
		}
	}
	undeclared_drops(&out, said, told)
	incomplete_structs(&out, said)
	array_structs(&out, said)
	defined := duplicate_symbols(said)
	if len(defined) > 0 do defined_in_extern_header(&out, defined[:], objects_named(said))
	// What answers `sl_cancelled` is only linked where C the build reads has its name: see `asks_cancelled`. lld says "undefined symbol: sl_cancelled",
	// GNU ld "undefined reference to `sl_cancelled'", and macOS's ld lists "_sl_cancelled" under "Undefined symbols".
	if cancelled_undefined(said) {
		strings.write_string(&out, "sloppy: C calls `sl_cancelled`, and nothing of the C this build reads has its name, so nothing answers it.\n")
		strings.write_string(&out, "  A library that's linked as it was built, a `.a` or one pkg-config names, isn't read. Declare `bool sl_cancelled(void);` in the header its `extern` block names.\n")
	}
	return strings.to_string(out)
}

// What the compiler can say of a strict build's link that failed: what a header an `extern` block names defines, which the build compiles for what it
// calls of the header, and a linked C file that includes it defines again.
explain_strict_link :: proc(said: string) -> string {
	out := strings.builder_make(context.temp_allocator)
	if defined := duplicate_symbols(said); len(defined) > 0 do defined_in_extern_header(&out, defined, nil, strict = true)
	return strings.to_string(out)
}

// Whether a C compiler's line is about a file of the program's own C, as `path:line:column: ...` says: one in its directory that isn't a linked file's.
@(private = "file")
in_programs_c :: proc(line: string) -> bool {
	colon := strings.index(line, ":")
	if colon <= 0 do return false
	if c_program_dir == "" do return true
	path := line[:colon]
	return strings.has_prefix(path, c_program_dir) && strings.has_prefix(filepath.base(path), fmt.tprintf("%s-", c_program_name)) || filepath.base(path) == fmt.tprintf("%s.c", c_program_name)
}

// Whether a link failed as C of the build's own calls `sl_cancelled`, which nothing answers: what's undefined is only that, and one of the objects that
// call it was compiled from C this build compiled, the program's or a linked file's, which is in its directory, or a file the C compiler made of the
// program's C as it linked, which has the program's name.
cancelled_asked_by_own :: proc(said, one_deps, cache: string) -> bool {
	if !cancelled_undefined(said) do return false
	for line in strings.split_lines(said, context.temp_allocator) {
		if (strings.contains(line, "undefined symbol: ") || strings.contains(line, "undefined reference to ")) && !strings.contains(line, "sl_cancelled") do return false
	}
	for object in objects_named(said) {
		if c_program_dir != "" && strings.has_prefix(object, c_program_dir) do return true
		if c_program_name != "" && strings.has_prefix(filepath.base(object), fmt.tprintf("%s-", c_program_name)) && !strings.has_prefix(object, root_package_dir()) do return true
	}
	// GCC gives the temporary object a random name. A header this build actually read can still tell us it asks.
	return one_deps != "" && mentions_in_files(deps_of(one_deps, c_program_dir), cache, "sl_cancelled")
}

@(private = "file")
cancelled_undefined :: proc(said: string) -> bool {
	return strings.contains(said, "undefined symbol: sl_cancelled") || strings.contains(said, "undefined reference to `sl_cancelled'") || strings.contains(said, "undefined reference to ‘sl_cancelled’") || strings.contains(said, "Undefined symbols") && strings.contains(said, "\"_sl_cancelled\"")
}

// The object files a linker's message names, each once: lld's `>>>` lines, GNU ld's before a function or a place, and macOS's list.
objects_named :: proc(said: string) -> []string {
	found := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines(said, context.temp_allocator) {
		rest := line
		for {
			at := strings.index(rest, ".o")
			if at < 0 do break
			end := at + 2
			// A build's own name for it, `x.o.123.tmp`.
			if strings.has_prefix(rest[end:], ".") {
				digits := end + 1
				for digits < len(rest) && rest[digits] >= '0' && rest[digits] <= '9' do digits += 1
				if digits > end + 1 && strings.has_prefix(rest[digits:], ".tmp") do end = digits + len(".tmp")
			}
			if end < len(rest) && !strings.contains_rune(":() \t'", rune(rest[end])) {
				rest = rest[at + 2:]
				continue
			}
			start := at
			for start > 0 && !strings.contains_rune(" \t;'`(", rune(rest[start - 1])) do start -= 1
			if !slice.contains(found[:], rest[start:end]) do append(&found, rest[start:end])
			rest = rest[end:]
		}
	}
	return found[:]
}

// Whether an object the linker named was compiled from C that includes `header`: the program's own C includes each `extern` header, and a linked file's
// list of what it read says whether it did. One the linker names otherwise, a library's, doesn't.
@(private = "file")
object_includes :: proc(object, header: string) -> bool {
	base := filepath.base(object)
	if strings.has_prefix(base, "linked-") {
		name := object[:strings.last_index(object, ".o")]
		return slice.contains(deps_list_read(fmt.tprintf("%s.deps", name)), header)
	}
	return c_program_name == "" || strings.has_prefix(base, fmt.tprintf("%s-", c_program_name))
}

// What a linker says is defined twice, each once. lld says "duplicate symbol: f", GNU ld "multiple definition of `f'", with its own quotes where it
// can, and macOS's ld "duplicate symbol '_f'".
duplicate_symbols :: proc(said: string) -> []string {
	found := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines(said, context.temp_allocator) {
		name := ""
		if at := strings.index(line, "duplicate symbol: "); at >= 0 {
			name = line[at + len("duplicate symbol: "):]
		} else if at := strings.index(line, "multiple definition of "); at >= 0 {
			name = line[at + len("multiple definition of "):]
			if strings.has_prefix(name, "‘") do name = name[len("‘"):]
			else if strings.has_prefix(name, "`") do name = name[1:]
			else do continue
		} else if at := strings.index(line, "duplicate symbol '_"); at >= 0 {
			name = line[at + len("duplicate symbol '_"):]
		} else do continue
		end := 0
		for end < len(name) && is_c_identifier_byte(name[end]) do end += 1
		if end > 0 && !slice.contains(found[:], name[:end]) do append(&found, name[:end])
	}
	return found[:]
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
		// What a type drops with, where no block declares it: C's own function of that name, which the header was to have.
		for d in pkg.ast.types {
			info := pkg.types[d.name] or_else nil
			if d.drops.text != name || info == nil || info.type_decl != d || info.drops == nil || !info.drops.decl.drops_only do continue
			fmt.sbprintf(out, "sloppy: %s:%d: `%s` drops with `%s`, which no `extern` block here declares, and C finds no declaration of it in %s either.\n", path_at(pkg.file, d.drops.pos.offset), d.drops.pos.line, d.name, name, d.c_header)
			fmt.sbprintf(out, "  Check its name. What drops a type is a C function that takes one, as `free` or `fclose` is, and the header the block names has to declare it.\n")
			return
		}
	}
}

// What a type `drops` with, where no block declares it and C's own function of that name can't be the one. The C compiler's words for each
// don't say which `drops` they're about, or that a drop is what's wrong:
//
// - One that takes more than the value: "too few arguments to function call", with the name in a note (clang) or in the error (gcc).
// - A macro, in a `checked` block, which asks for the function's type: "use of undeclared identifier" (clang) and "undeclared" (gcc), where
//   a name C doesn't have at all is "call to undeclared function", which `undeclared_extern` has said already.
// - One the header declares and nothing that's linked defines: the linker's "undefined symbol" (lld), "undefined reference to" (GNU ld) or
//   `"_name", referenced from` (macOS).
@(private = "file")
undeclared_drops :: proc(out: ^strings.Builder, said: string, told: map[string]bool) {
	for pkg in c.packages {
		if pkg.ast == nil do continue
		for d in pkg.ast.types {
			info := pkg.types[d.name] or_else nil
			name := d.drops.text
			if name == "" || info == nil || info.type_decl != d || info.drops == nil || !info.drops.decl.drops_only || name in told do continue
			at := fmt.tprintf("sloppy: %s:%d: `%s` drops with `%s`", path_at(pkg.file, d.drops.pos.offset), d.drops.pos.line, d.name, name)
			quoted := false
			for quote in ([][2]string{{"'", "'"}, {"‘", "’"}, {"`", "'"}}) do quoted = quoted || strings.contains(said, fmt.tprintf("%s%s%s", quote[0], name, quote[1]))
			undeclared := false
			for words in ([]string{"use of undeclared identifier '%s'", "‘%s’ undeclared", "'%s' undeclared"}) do undeclared = undeclared || strings.contains(said, fmt.tprintf(words, name))
			undefined := false
			for words in ([]string{"undefined symbol: %s\n", "undefined reference to `%s'", "undefined reference to '%s'", "\"_%s\", referenced from"}) do undefined = undefined || strings.contains(said, fmt.tprintf(words, name))
			switch {
			case strings.contains(said, "too few arguments to function") && quoted:
				fmt.sbprintf(out, "%s, and in %s that takes more than the one `%s`, so there's nothing to pass it for the rest.\n", at, d.c_header, d.name)
				fmt.sbprintf(out, "  What drops a type is a C function that takes one and nothing else, as `free` or `fclose` is. Write a small C helper that takes one and calls `%s` with the rest, and name that.\n", name)
			case undeclared:
				fmt.sbprintf(out, "%s, which isn't a function in %s: it's a macro, or something else with no type to ask about, and a `checked` block asks.\n", at, d.c_header)
				fmt.sbprintf(out, "  Declare it in the block, as `fn %s(value: %s)`, which is checked as a call and so can be a macro.\n", name, d.name)
			case undefined:
				fmt.sbprintf(out, "%s, which %s declares and nothing that's linked defines.\n", at, d.c_header)
				fmt.sbprintf(out, "  `link` the C file or the library that has it.\n")
			}
		}
	}
}

// A struct declared with `..` whose type C only names, so nothing can hold one whole. clang says "incomplete type 'T'", and gcc the same with its own
// quotes, each where the program's C asks how big it is. What a library keeps the inside of to itself is reached through a pointer, as an opaque type.
@(private = "file")
incomplete_structs :: proc(out: ^strings.Builder, said: string) {
	if !strings.contains(said, "incomplete type") do return
	for pkg in c.packages {
		if pkg.ast == nil do continue
		for d in pkg.ast.types {
			in_c := d.c_struct
			if in_c == nil || !in_c.rest do continue
			named := false
			for quote in ([][2]string{{"'", "'"}, {"‘", "’"}, {"`", "'"}}) do named = named || strings.contains(said, fmt.tprintf("incomplete type %s%s%s", quote[0], in_c.c_name, quote[1]))
			if !named do continue
			fmt.sbprintf(out, "sloppy: %s:%d: `%s` keeps C's `%s` whole, with `..`, and %s only names that type: it doesn't say what's in it or how big it is.\n", path_at(pkg.file, d.pos.offset), d.pos.line, d.name, in_c.c_name, in_c.header)
			fmt.sbprintf(out, "  Make it an opaque type, `type %s = \"%s *\"`, which is a pointer the library's own functions make and take, with `drops` naming what frees one.\n", d.name, in_c.c_name)
		}
	}
}

// A struct declared with `..` whose type in C is an array, as GMP's `mpz_t` is an array of one `__mpz_struct`, so that a variable of it is
// storage and an argument of it is a pointer. Kept whole, it would be passed as a pointer to an array, and the C compiler says "incompatible
// pointer types" at each call before it reaches the check that knows why. That check's words are what's looked for: see `extern_struct_check`.
@(private = "file")
array_structs :: proc(out: ^strings.Builder, said: string) {
	if !strings.contains(said, " an array, so `") do return
	for pkg in c.packages {
		if pkg.ast == nil do continue
		for d in pkg.ast.types {
			in_c := d.c_struct
			if in_c == nil || !in_c.rest do continue
			// Only where the check failed: a C compiler shows the line of any error, and the check's own line has these words in it.
			failed := false
			marker := fmt.tprintf("makes `%s` an array, so `%s` can", in_c.c_name, d.name)
			for line in strings.split_lines(said, context.temp_allocator) do failed = failed || strings.contains(line, "static assertion failed") && strings.contains(line, marker)
			if !failed do continue
			fmt.sbprintf(out, "sloppy: %s:%d: `%s` keeps C's `%s` whole, with `..`, and %s makes that type an array: C passes one as a pointer to its first item, never by value.\n", path_at(pkg.file, d.pos.offset), d.pos.line, d.name, in_c.c_name, in_c.header)
			fmt.sbprintf(out, "  Declare the struct it's an array of, by that struct's own name in C, as `type %s = struct \"...\" {{ .. }}`. Passed as `pointer`, `out` or `inout`, it's what C's functions take.\n", d.name)
		}
	}
}

// Symbols the linker found more than once that an `extern` header, or a header it includes, defines. Every file of the program's C includes an
// `extern` header, and a debug build splits the C into more files as the program grows, so a definition there is made once in each, and once more
// in a linked file that includes it. Only what one of those headers can be seen to define in the program's C is said: the headers are read as the
// program's C includes them, in order, with `#ifdef` and the like followed. So a symbol two linked files both define, which a header only defines
// when they ask, gets nothing.
@(private = "file")
defined_in_extern_header :: proc(out: ^strings.Builder, names: []string, objects: []string, strict := false) {
	root := root_package_dir()
	pre := C_Preprocessed{defined = make(map[string]bool, context.temp_allocator), seen = make(map[string]int, context.temp_allocator)}
	said_once := false
	told := make(map[string]bool, context.temp_allocator)
	packages := make([dynamic]^Package, context.temp_allocator)
	append(&packages, c.root)
	for pkg in c.packages do if pkg != c.root do append(&packages, pkg)
	for pkg in packages {
		if pkg.lib != nil || pkg.ast == nil do continue
		ast := pkg == c.root ? c.user_ast : pkg.ast
		dir := pkg == c.root || pkg.dir == "" ? root : pkg.dir
		pre.dirs = dir == root ? []string{dir} : []string{dir, root}
		for header in ast.includes {
			whole := filepath.is_abs(header) ? header : fmt.tprintf("%s/%s", dir, header)
			text, err := os.read_entire_file(whole, context.temp_allocator)
			if err != nil do continue
			clear(&pre.files)
			c_preprocess(&pre, whole, string(text))
			// What each file defines, said once for the file, with the first few names.
			for file in pre.files {
				// Only a header an object the linker named was compiled with, if it named any.
				whole_file, _ := filepath.clean(file.path, context.temp_allocator)
				with_it := len(objects) == 0
				for object in objects do with_it ||= object_includes(object, whole_file)
				if !with_it do continue
				found := make([dynamic]string, context.temp_allocator)
				for name in names do if !(name in told) && c_defines(strings.to_string(file.active), name) do append(&found, name)
				if len(found) == 0 do continue
				for name in found do told[name] = true
				said_once = true
				listed := strings.builder_make(context.temp_allocator)
				for name, i in found[:min(len(found), 3)] do fmt.sbprintf(&listed, "%s`%s`", i == 0 ? "" : i == len(found) - 1 ? " and " : ", ", name)
				if len(found) > 3 do fmt.sbprintf(&listed, " and %d more", len(found) - 3)
				shown := file.path == whole ? header : fmt.tprintf("%s, which %s includes", shown_path(file.path), header)
				fmt.sbprintf(out, "sloppy: %s%s %s defined in %s, and `extern \"%s\"` %s.\n", extern_block_at(pkg, header), strings.to_string(listed), len(found) == 1 ? "is" : "are", shown, header, strict ? "compiles that beside the C that's linked" : "puts that in every file of the program's C")
			}
		}
	}
	if said_once {
		strings.write_string(out, strict ? "  Each C file that includes it defines it again." : "  Each file of the program's C includes it, so it's defined once in each.")
		strings.write_string(out, " A header should only declare. Define it in a `.c` file that `link` names. A library in one header is linked with its define, as `link \"stb_image_write.h\" defines [\"STB_IMAGE_WRITE_IMPLEMENTATION\"]`.\n")
	}
}

// C's text as the C compiler would see it, near enough to tell what it defines: the lines `#if`, `#ifdef`, `#ifndef`, `#elif` and `#else` leave in,
// with each `#include "..."` followed to the first file that has that name, beside the one that includes it or in `dirs`, as `c_includes` looks.
// A condition this can't work out, as `#if X > 2`, counts as true. Macros aren't expanded. A file read more often than an include guard would
// allow is a cycle, and is left there.
C_Preprocessed :: struct {
	defined: map[string]bool,
	dirs:    []string,
	seen:    map[string]int,
	files:   [dynamic]C_Active,
}

C_Active :: struct {
	path:   string,
	active: strings.Builder,
}

c_preprocess :: proc(pre: ^C_Preprocessed, path, text: string) {
	if pre.seen[path] >= 4 do return
	pre.seen[path] += 1
	append(&pre.files, C_Active{path = path, active = strings.builder_make(context.temp_allocator)})
	mine := len(pre.files) - 1
	Level :: struct {
		outer, taken: bool, // whether what's around it is on, and whether a branch of it has been
	}
	levels := make([dynamic]Level, context.temp_allocator)
	on := true
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		trimmed := strings.trim_left(line, " \t")
		if !strings.has_prefix(trimmed, "#") {
			if on {
				strings.write_string(&pre.files[mine].active, line)
				strings.write_byte(&pre.files[mine].active, '\n')
			}
			continue
		}
		directive := strings.trim_left(trimmed[1:], " \t")
		word_end := 0
		for word_end < len(directive) && is_c_identifier_byte(directive[word_end]) do word_end += 1
		word, arg := directive[:word_end], strings.trim_space(directive[word_end:])
		if at := strings.index(arg, "//"); at >= 0 do arg = strings.trim_space(arg[:at])
		if at := strings.index(arg, "/*"); at >= 0 do arg = strings.trim_space(arg[:at])
		switch word {
		case "if", "ifdef", "ifndef":
			yes := word == "ifdef" ? first_identifier(arg) in pre.defined : word == "ifndef" ? !(first_identifier(arg) in pre.defined) : c_condition(pre, arg)
			append(&levels, Level{outer = on, taken = yes})
			on = on && yes
		case "elif", "elifdef", "elifndef":
			if len(levels) == 0 do continue
			level := &levels[len(levels) - 1]
			yes := word == "elifdef" ? first_identifier(arg) in pre.defined : word == "elifndef" ? !(first_identifier(arg) in pre.defined) : c_condition(pre, arg)
			on = level.outer && !level.taken && yes
			level.taken = level.taken || yes
		case "else":
			if len(levels) == 0 do continue
			level := &levels[len(levels) - 1]
			on = level.outer && !level.taken
			level.taken = true
		case "endif":
			if len(levels) == 0 do continue
			on = pop(&levels).outer
		case "define":
			if on do pre.defined[strings.clone(first_identifier(arg), context.temp_allocator)] = true
		case "undef":
			if on do delete_key(&pre.defined, first_identifier(arg))
		case "include":
			if !on || !strings.has_prefix(arg, "\"") do continue
			end := strings.index_byte(arg[1:], '"')
			if end <= 0 do continue
			name := arg[1:][:end]
			places := make([dynamic]string, context.temp_allocator)
			if filepath.is_abs(name) {
				append(&places, name)
			} else {
				there, _ := filepath.join({filepath.dir(path), name}, context.temp_allocator)
				append(&places, there)
				for dir in pre.dirs {
					there, _ = filepath.join({dir, name}, context.temp_allocator)
					append(&places, there)
				}
			}
			for place in places {
				data, err := os.read_entire_file(place, context.temp_allocator)
				if err != nil do continue
				c_preprocess(pre, place, string(data))
				break
			}
		}
	}
}

@(private = "file")
first_identifier :: proc(text: string) -> string {
	end := 0
	for end < len(text) && is_c_identifier_byte(text[end]) do end += 1
	return text[:end]
}

// `0`, `1`, `defined(X)`, `defined X` and `!` before one of those. Anything else is true, as it can't be worked out here.
@(private = "file")
c_condition :: proc(pre: ^C_Preprocessed, text: string) -> bool {
	value, known := c_condition_value(pre, text)
	return !known || value
}

@(private = "file")
c_condition_value :: proc(pre: ^C_Preprocessed, text: string) -> (value, known: bool) {
	condition := strings.trim_space(text)
	if strings.has_prefix(condition, "!") {
		value, known = c_condition_value(pre, condition[1:])
		return !value, known
	}
	switch condition {
	case "0": return false, true
	case "1": return true, true
	}
	if strings.has_prefix(condition, "defined") {
		inner := strings.trim_space(condition[len("defined"):])
		parens := strings.has_prefix(inner, "(")
		if parens do inner = strings.trim_space(inner[1:])
		name := first_identifier(inner)
		after := strings.trim_space(inner[len(name):])
		if parens && strings.has_prefix(after, ")") do after = strings.trim_space(after[1:])
		if name != "" && after == "" do return name in pre.defined, true
	}
	return false, false
}

// Where a package's `extern` block for this header is: its first function's line, as a block has no position of its own.
@(private = "file")
extern_block_at :: proc(pkg: ^Package, header: string) -> string {
	if pkg.ast == nil do return ""
	ast := pkg == c.root ? c.user_ast : pkg.ast
	for d in ast.fns do if d.is_extern && d.c_header == header do return fmt.tprintf("%s:%d: ", path_at(pkg.file, d.pos.offset), d.pos.line)
	return ""
}

// Whether C's text defines `name`, as far as a look at it can tell: a function's name with its parameters and then a body, or a variable's with
// `=` after it or after its `[...]`, each after a type. A call, a declaration and an assignment don't count. What a macro defines isn't seen.
c_defines :: proc(text, name: string) -> bool {
	from := 0
	for from < len(text) {
		next := strings.index(text[from:], name)
		if next < 0 do return false
		at := from + next
		from = at + len(name)
		if at > 0 && is_c_identifier_byte(text[at - 1]) do continue
		if from < len(text) && is_c_identifier_byte(text[from]) do continue
		// What's before it is a type: a word, or a `*`. A `static` one is the file's own, and isn't defined twice.
		before := at
		for before > 0 && is_c_space(text[before - 1]) do before -= 1
		if before == 0 || !(is_c_identifier_byte(text[before - 1]) || text[before - 1] == '*') do continue
		if c_is_static(text, at) do continue
		after := skip_c_space(text, from)
		if after >= len(text) do return false
		switch text[after] {
		case '(':
			closed := after_brackets(text, after, '(', ')')
			if closed < 0 do continue
			closed = skip_c_space(text, closed)
			if closed < len(text) && text[closed] == '{' do return true
		case '[':
			closed := after_brackets(text, after, '[', ']')
			if closed < 0 do continue
			closed = skip_c_space(text, closed)
			if closed < len(text) && text[closed] == '=' do return true
		case '=':
			if after + 1 < len(text) && text[after + 1] != '=' do return true
		}
	}
	return false
}

// Whether the declaration that `at` is in begins with `static`, among the words before its name: back to the end of what came before it.
@(private = "file")
c_is_static :: proc(text: string, at: int) -> bool {
	start := at
	for start > 0 && text[start - 1] != ';' && text[start - 1] != '}' && text[start - 1] != '{' && text[start - 1] != '#' do start -= 1
	// A line that a directive is on ends it too.
	if start > 0 && text[start - 1] == '#' {
		if line_end := strings.index_byte(text[start:at], '\n'); line_end >= 0 do start += line_end + 1
	}
	words := text[start:at]
	from := 0
	for {
		next := strings.index(words[from:], "static")
		if next < 0 do return false
		i := from + next
		from = i + len("static")
		if (i == 0 || !is_c_identifier_byte(words[i - 1])) && (from >= len(words) || !is_c_identifier_byte(words[from])) do return true
	}
}

@(private = "file")
is_c_space :: proc(b: u8) -> bool {return b == ' ' || b == '\t' || b == '\n' || b == '\r'}

@(private = "file")
skip_c_space :: proc(text: string, at: int) -> int {
	i := at
	for i < len(text) && is_c_space(text[i]) do i += 1
	return i
}

// Where what opens at `at` is closed, just past it, or -1.
@(private = "file")
after_brackets :: proc(text: string, at: int, open, close: u8) -> int {
	depth := 0
	for i in at ..< len(text) {
		if text[i] == open do depth += 1
		else if text[i] == close {
			depth -= 1
			if depth == 0 do return i + 1
		}
	}
	return -1
}

// A C file is compiled once for the whole program, so each `link` that names it, in any package, has to give it the same defines. A package's are
// its own, and one that imports it can't change them. `c.packages` has each package after those it imports.
check_linked_defines :: proc() {
	Seen :: struct {
		pkg:  ^Package,
		link: Link_Decl,
	}
	first := make(map[string]Seen, context.temp_allocator)
	look :: proc(first: ^map[string]Seen, pkg: ^Package, ast: ^File_AST, dir: string) {
		if ast == nil do return
		for link in ast.links {
			if !strings.has_suffix(link.path, ".c") && !strings.has_suffix(link.path, ".h") do continue
			whole, _ := filepath.join({dir, link.path}, context.temp_allocator)
			seen, before := first[whole]
			if !before {
				first[whole] = Seen{pkg, link}
				continue
			}
			if slice.equal(seen.link.defines, link.defines) do continue
			report(pkg.file, link.pos, link.end, fmt.tprintf("`%s` is linked here with other defines than at %s:%d", link.path, path_at(seen.pkg.file, seen.link.pos.offset), seen.link.pos.line), "It's compiled once for the whole program, so it has one set of defines. Give both the same, or link it in one place. What a package links is its own: to compile its C another way, link a copy of your own.")
		}
	}
	// What's imported comes before what imports it, so the line that's wrong is the one that tries to change what a package said.
	for pkg in c.packages do if pkg.lib == nil && pkg != c.root do look(&first, pkg, pkg.ast, pkg.dir)
	look(&first, c.root, c.user_ast, root_package_dir())
}
