package sloppy

import "core:path/filepath"
import "core:strings"

// What a build says of a C import the program gets wrong: a declaration in an `extern` block that disagrees with its header in a way
// no backend could build, as a `string` where C returns an `int`, or a field the header's struct hasn't got. Each is an error at the
// declaration, said as the checker's errors are, with what was declared, what the header has and where, and the build stops once every one
// is said. What the program declares that's right, but that a build can't call yet, isn't one of these: that's said as a refusal.
// lab_ir_imports gives back this when it said any, and its callers show the program's errors: see stop_on_errors.
LAB_IR_REPORTED :: LAB_IR_WRONG + "the program's C imports have errors"

lab_ir_mistake :: proc(pkg: ^Package, pos: Pos, end: int, message: string, help := "") -> string {
	end := end
	if end <= pos.offset do end = pos.offset + 1
	report(pkg.file, pos, end, message, help)
	return LAB_IR_REPORTED
}

// What to do about a library's header that isn't there.
INSTALL_HEADER :: "Install the library that has this header, or link it as `pkg:name` if pkg-config knows it."

// Why a file that a package links couldn't be compiled here: see Lab_IR_Lacks.
lab_ir_lacks_said :: proc(p: ^Lab_IR_Prepared) -> string {
	file := shown_path(p.source)
	if p.lacks.header == "" do return tprintf("`%s` can't be compiled here: %s", file, p.lacks.says)
	path, _, _ := strings.partition(p.lacks.at, ":")
	return tprintf("`%s` needs `<%s>`, which isn't there%s", file, p.lacks.header, path == p.source ? "" : tprintf(" (`%s` includes it)", shown_path(p.lacks.at)))
}

// What a program with a database is called where its engine's library is missing.
LAB_NEEDS_SQLITE :: "A program with an SQLite database"
LAB_NEEDS_POSTGRES :: "A program with a PostgreSQL database"

// Says that the program needs something from such a file, where the package links it. Std's C was compiled for the kit, or for a page, and not here, so that's said
// where the program imports the library.
lab_ir_say_unmet :: proc(u: Lab_IR_Unmet) -> string {
	p := u.from
	if p.package_dir == STD_DIR {
		why := p.lacks.header != "" ? tprintf("it takes `<%s>`", p.lacks.header) : p.lacks.says
		if !is_sql_pkg(p.pkg) do return lab_ir_say_not_in_kit(p.pkg.lib.name, tprintf("what this program uses of `std/%s`", p.pkg.lib.name), p.source, why)
		// What a `schema` brings, which no line of the program imports.
		if lab_ll_sigs == nil && lab_target.triple != "" do return strings.concatenate({LAB_IR_WRONG, lab_target_lacks(LAB_NEEDS_SQLITE)})
		return lab_ir_say_not_in_kit("sql", "what a program with an SQLite database needs", p.source, why)
	}
	help := tprintf("The program needs `%s` from `%s`.", u.name, filepath.base(p.source))
	if p.lacks.header != "" do help = strings.concatenate({INSTALL_HEADER, " ", help})
	return lab_ir_mistake(p.pkg, p.link.pos, p.link.end, lab_ir_lacks_said(p), help)
}

// Says that the kit hasn't got an archive that a package of std's links: for a target, as the libraries that kit/libs.sh builds are only in a kit that was given them.
lab_ir_say_lacking :: proc(pkg: ^Package, archive: string) -> string {
	return lab_ir_say_not_in_kit(pkg.lib.name, tprintf("`std/%s`", pkg.lib.name), archive, tprintf("it takes `%s`", archive))
}

// `file` is what it's for want of: a C file of std's, or an archive.
@(private = "file")
lab_ir_say_not_in_kit :: proc(library, what, file, why: string) -> string {
	not_there, help := LAB_LL_NOT_HERE, ""
	if lab_ll_sigs == nil do not_there, help = kit_lacks(file)
	message := tprintf("%s %s: %s", what, not_there, why)
	if lab_ir_say_of_std(library, message, help) do return LAB_IR_REPORTED
	return strings.concatenate({LAB_IR_WRONG, message, help == "" ? "" : ". ", help})
}

// Says something of a library of std's where the program imports it. Returns false where only another library does, as that isn't a line of the program's.
lab_ir_say_of_std :: proc(library, message: string, help := "") -> bool {
	for pkg in c.packages {
		if pkg.ast == nil || pkg.lib != nil || is_compilers_own(pkg) do continue
		for d in pkg.ast.imports do if d.path == tprintf("std/%s", library) {
			report(pkg.file, d.pos, d.path_end > d.pos.offset ? d.path_end : d.end, message, help)
			return true
		}
	}
	return false
}

// What's written in the program from `pos` to `end`, as a message quotes it: `cint`, `out i32`, `pointer Bytes`.
lab_ir_written :: proc(pkg: ^Package, pos: Pos, end: int) -> string {
	text := pkg.file.text
	if pos.offset < 0 || end > len(text) || end <= pos.offset do return ""
	return strings.trim_space(text[pos.offset:end])
}

// What a type expression of a declaration is written as.
lab_ir_type_written :: proc(pkg: ^Package, te: ^Type_Expr, fallback := "") -> string {
	if te == nil do return fallback
	if said := lab_ir_written(pkg, te.pos, te.end); said != "" do return said
	return fallback != "" ? fallback : te.text
}

// What a header's type is called, without clang's own name for one: clang 21 calls the `size_t` that `sizeof` gives `__size_t`, which no
// header declares.
lab_ir_c_spelled :: proc(c_type: Lab_IR_C_Type) -> string {
	spelled := strings.trim_space(lab_ir_unrestricted(c_type.spelled))
	return spelled == "__size_t" ? "size_t" : spelled
}

// A C type as the header has it, for a message: its name, and what that is where the name is a typedef's.
lab_ir_c_said :: proc(c_type: Lab_IR_C_Type) -> string {
	spelled := lab_ir_c_spelled(c_type)
	canon := lab_ir_unrestricted(c_type.canon)
	// Nor is `SlString *` any clearer for being `struct SlString *`.
	untagged, _ := strings.remove_all(canon, "struct ", context.temp_allocator)
	if spelled == "" || spelled == canon || spelled == untagged do return tprintf("`%s`", spelled == "" ? canon : spelled)
	return tprintf("`%s`, which is `%s`", spelled, canon)
}

// A function's type, from its row of facts.txt, as C writes it: `int64_t (const char *, int)`. Where that says nothing of how it differs from another's, as a typedef
// of theirs does, it's said by what each type is.
lab_ir_function_said :: proc(row, other: []string) -> string {
	part :: proc(row: []string, canonical: bool) -> string {
		types := make([dynamic]string, context.temp_allocator)
		for t in row[4:] {
			spelled, _, canon := strings.partition(t, "|")
			append(&types, canonical ? canon : spelled)
		}
		if row[3] == "variadic" do append(&types, "...")
		return tprintf("%s (%s)", types[0], len(types) == 1 ? "void" : strings.join(types[1:], ", ", context.temp_allocator))
	}
	return part(row, part(row, false) == part(other, false))
}

// The type a declaration would write for one of C's, or nothing where it has no plain one: `culong` for an `unsigned long`, `csize` for a
// `size_t`, `int` for an `int64_t`, `f32` for a `float`. A header's own name for a whole number, as `time_t`, has none: the block names it
// (lab_ir_typedef_named), as what it is differs from machine to machine.
lab_ir_type_for :: proc(c_type: Lab_IR_C_Type) -> string {
	if _, named := lab_ir_typedef_named(c_type); named != "" do return ""
	switch lab_ir_c_spelled(c_type) {
	case "int64_t": return "int"
	case "int8_t": return "i8"
	case "int16_t": return "i16"
	case "int32_t": return "i32"
	case "uint8_t": return "u8"
	case "uint16_t": return "u16"
	case "uint32_t": return "u32"
	case "uint64_t": return "u64"
	case "size_t": return "csize"
	case "ssize_t": return "cssize"
	}
	canon := lab_ir_unrestricted(c_type.canon)
	for pair in C_NUMBER_TYPES do if pair[1] == canon do return pair[0]
	switch canon {
	case "double": return "float"
	case "float": return "f32"
	case "bool": return "bool"
	case "const char *", "struct SlString *": return "string"
	case "unsigned": return "cuint"
	}
	return ""
}

// What a type a declaration writes is in C, where its name here says something else: `int` is C's `int64_t`, and `float` its `double`. Nothing
// for one of C's own names, as `cint`.
lab_ir_means :: proc(written: string, t: ^Type, c_type: string, typedefs: map[string]string, result: bool) -> string {
	for pair in C_NUMBER_TYPES do if pair[0] == written do return ""
	spelled, ok := lab_ir_macro_spelling(t, c_type, typedefs, result)
	if !ok || spelled == written || spelled == "" do return ""
	return tprintf(", which is `%s` in C", spelled)
}

// Where a header names a whole number of its own, as `time_t`, `off_t` or glibc's `__pid_t`: the name a block gives it, `Time`, and the
// header's name, which is the one without glibc's `__` where the headers have that too, as `pid_t` for `__pid_t`. Nothing for C's own types,
// stdint's, `size_t` and `ssize_t`, which have types of their own here, or clang's names with no typedef in any header.
lab_ir_typedef_named :: proc(c_type: Lab_IR_C_Type, typedefs: map[string]string = nil) -> (local, named: string) {
	spelled := lab_ir_c_spelled(c_type)
	switch spelled {
	case "", "int64_t", "int8_t", "int16_t", "int32_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "size_t", "ssize_t", "__ptrdiff_t", "__signed_size_t":
		return "", ""
	}
	for c in spelled do if !(c == '_' || 'a' <= c && c <= 'z' || 'A' <= c && c <= 'Z' || '0' <= c && c <= '9') do return "", ""
	for pair in C_NUMBER_TYPES do if pair[1] == spelled do return "", ""
	switch spelled {
	case "char", "short", "int", "long", "unsigned", "signed", "bool", "_Bool", "float", "double", "void":
		return "", ""
	}
	if _, number := lab_ir_c_int(strings.trim_space(lab_ir_unrestricted(c_type.canon))); !number do return "", ""
	named = spelled
	if strings.has_prefix(spelled, "__") {
		plain := strings.trim_left(spelled, "_")
		if canon, declared := typedefs[plain]; declared && canon == typedefs[spelled] do named = plain
	}
	b := strings.builder_make(context.temp_allocator)
	for part in strings.split(strings.trim_suffix(strings.trim_left(named, "_"), "_t"), "_", context.temp_allocator) {
		if part == "" do continue
		strings.write_string(&b, strings.to_upper(part[:1], context.temp_allocator))
		strings.write_string(&b, part[1:])
	}
	local = strings.to_string(b)
	if local == "" do return "", ""
	return local, named
}

// What to write, for a help line, or nothing: C's own type, or for a header's name for a number, the name a block gives it, as the docs
// have a block name `time_t`.
lab_ir_write_help :: proc(c_type: Lab_IR_C_Type, out := "", typedefs: map[string]string = nil) -> string {
	if local, named := lab_ir_typedef_named(c_type, typedefs); named != "" {
		return tprintf("Name it as the header does, with `type %s = int \"%s\"` in the block, and write `%s%s` for it.", local, named, out, local)
	}
	switch lab_ir_unrestricted(c_type.canon) {
	case "struct SlString *", "const struct SlString *": return "Write `string` for it, or `Bytes` if it isn't text."
	}
	type := lab_ir_type_for(c_type)
	if type == "" do return ""
	return tprintf("Write `%s%s` for it, C's `%s`.", out, type, lab_ir_c_spelled(c_type))
}

// How C sees one side of a comparison: a whole number of a width and sign, a floating number of a width, a pointer, nothing, or something
// else, as a struct.
Lab_IR_C_Kind :: enum {Other, Number, Floating, Pointer, Void, Bool}

lab_ir_c_kind_of :: proc(canon: string) -> (kind: Lab_IR_C_Kind, n: Lab_IR_Int) {return lab_ir_c_kind(canon)}

@(private = "file")
lab_ir_c_kind :: proc(canon: string) -> (kind: Lab_IR_C_Kind, n: Lab_IR_Int) {
	canon := strings.trim_space(canon)
	if canon == "void" do return .Void, {}
	if canon == "bool" do return .Bool, {1, false}
	if canon == "float" do return .Floating, {4, true}
	if canon == "double" do return .Floating, {8, true}
	if strings.has_suffix(canon, "*") do return .Pointer, {8, false}
	if number, known := lab_ir_c_int(strings.trim_prefix(canon, "const ")); known do return .Number, number
	return .Other, {}
}

// What a pointer points at, without its `const`, and whether it's `const`.
@(private = "file")
lab_ir_pointee :: proc(canon: string) -> (pointee: string, constant: bool) {
	pointee = strings.trim_space(strings.trim_suffix(strings.trim_space(canon), "*"))
	constant = strings.has_prefix(pointee, "const ")
	return strings.trim_prefix(pointee, "const "), constant
}

// Whether a declaration that says `ours` where the header says `theirs`, both C types with their typedefs resolved, is one that a C
// compiler refuses, and so the program's mistake rather than a build's gap: as a result or a constant, which a `checked` block compares
// exactly; as a parameter, which takes what's passed where nothing's lost, in a `checked` block, and as C converts it in any other; and as a
// field, which has to be exactly that type in a `checked` block, and of its size and kind of number in any. A pointer where C has a number,
// or the other way round, or a pointer to another thing, is refused in any block, as by default C compilers refuse them.
Lab_IR_Compared :: enum {Result, Param, Field}

lab_ir_c_refuses :: proc(ours, theirs: string, how: Lab_IR_Compared, checked: bool) -> bool {
	ours, theirs := lab_ir_c_named(ours), lab_ir_c_named(theirs)
	if ours == theirs do return false
	our_kind, our := lab_ir_c_kind(ours)
	their_kind, their := lab_ir_c_kind(theirs)
	if our_kind == .Other || their_kind == .Other do return false // a struct is compared apart
	// A declaration with no result, where the header has one, drops it: only a `checked` block says so.
	if how == .Result && our_kind == .Void do return checked && their_kind != .Void
	if our_kind == .Void || their_kind == .Void do return true
	pointers := (our_kind == .Pointer ? 1 : 0) + (their_kind == .Pointer ? 1 : 0)
	if pointers == 1 do return true
	if pointers == 2 {
		mine, mine_const := lab_ir_pointee(ours)
		yours, yours_const := lab_ir_pointee(theirs)
		chars :: proc(t: string) -> bool {return t == "char" || t == "signed char" || t == "unsigned char"}
		same := mine == yours || mine == "void" || yours == "void" || chars(mine) && chars(yours)
		if !checked do return !same
		switch how {
		case .Result: return !(mine == yours && (mine_const == yours_const || !mine_const && yours_const) || ours == "const char *" && theirs == "char *")
		case .Param: return !same || mine_const && !yours_const
		case .Field: return true
		}
	}
	// Numbers, whole or not.
	if !checked {
		// A field is copied by name, so it has to be the same size and kind; anything else converts as C converts it.
		return how == .Field && (our_kind != their_kind || our.wide != their.wide || our.signed != their.signed)
	}
	if how != .Param do return true
	// A parameter takes what's passed if nothing's lost: a wider one of a sign that holds it, or a `double` for a `float`.
	switch {
	case their_kind == .Bool: return our_kind == .Floating // C takes any whole number as whether it's 0
	case our_kind == .Bool: return false
	case our_kind == .Floating && their_kind == .Floating: return our.wide > their.wide
	case our_kind == .Floating: return true
	case their_kind == .Floating: return our.wide >= (their.wide == 8 ? 8 : 4)
	}
	if our.wide == their.wide do return our.signed != their.signed
	return our.wide > their.wide || our.signed && !their.signed
}

// What a declaration's type is in C, as lab_ir_c_refuses compares it, with the headers' typedefs resolved: `int64_t` is `long` there.
lab_ir_c_of :: proc(t: ^Type, c_type: string, typedefs: map[string]string, result: bool) -> (canon: string, ok: bool) {
	spelled := lab_ir_macro_spelling(t, c_type, typedefs, result) or_return
	return lab_ir_canonical(spelled, typedefs), true
}

// Where the header has it, for a message: `box.h:4`, or the header's name where the facts have no line, as for a macro's value.
lab_ir_header_at :: proc(fact: Lab_IR_Fact, header: string) -> string {
	return strings.contains(fact.at, ":") ? fact.at : header
}

// `2 parameters`, `one parameter`, `none`; with no noun, `2` and `one`.
lab_ir_count :: proc(n: int, noun: string) -> string {
	if noun == "" do return n == 0 ? "none" : n == 1 ? "one" : tprintf("%d", n)
	if n == 0 do return tprintf("no %ss", noun)
	return n == 1 ? tprintf("one %s", noun) : tprintf("%d %ss", n, noun)
}

// A C type by the name C's own types give it, so that what a typedef of stdint's is compares as that: `uint32_t` is `unsigned int`, on Linux
// x86-64 and AArch64 alike.
lab_ir_c_named :: proc(canon: string) -> string {
	canon := lab_ir_unrestricted(strings.trim_space(canon))
	switch canon {
	case "int8_t": return "signed char"
	case "uint8_t": return "unsigned char"
	case "int16_t": return "short"
	case "uint16_t": return "unsigned short"
	case "int32_t": return "int"
	case "uint32_t", "unsigned": return "unsigned int"
	case "ssize_t", "ptrdiff_t", "intptr_t": return "long"
	case "size_t", "uintptr_t": return "unsigned long"
	// Where `long` is 4 bytes, as for WebAssembly, a 64-bit integer is a `long long`.
	case "int64_t": return strings.has_prefix(lab_ir_prepared_target(), "wasm32") ? "long long" : "long"
	case "uint64_t": return strings.has_prefix(lab_ir_prepared_target(), "wasm32") ? "unsigned long long" : "unsigned long"
	case "_Bool": return "bool"
	}
	return canon
}

// Whether two C types aren't the same one.
lab_ir_c_differs :: proc(ours, theirs: string) -> bool {
	return lab_ir_c_named(ours) != lab_ir_c_named(theirs)
}

// What a declaration's type is spelled as in C, as a parameter's is passed.
lab_ir_macro_spelled :: proc(t: ^Type, c_type: string, typedefs: map[string]string) -> string {
	spelled, _ := lab_ir_macro_spelling(t, c_type, typedefs, false)
	return spelled
}

// What's said of a buffer lent to a parameter that isn't what it takes, from what lab_ir_lent_agrees found: C's own error in any block for one
// that isn't a pointer to bytes, and in a `checked` block for a `Bytes` lent where C may write. A `MutBytes` lent where C only reads is right,
// and is left to be refused as what a build doesn't do yet.
lab_ir_lent_mistake :: proc(problem, takes_what, written: string) -> (mistake, help: string) {
	switch {
	case strings.contains(problem, "which isn't a pointer to bytes"):
		return tprintf("%s, which isn't a pointer to bytes, so a buffer can't be lent to it, as this `%s` is", takes_what, written),
		       "A buffer is lent to C's `uint8_t *`, `char *` or `void *`, `const` or not."
	case strings.contains(problem, "so C may write through it"):
		return tprintf("%s, so C may write through it, and a `Bytes` can't change", takes_what),
		       "Write `pointer MutBytes` for it, and lend a `MutBytes`: `data.toMut()` copies a `Bytes` into one."
	}
	return "", ""
}

// A C type with `a` or `an` before it, as a message says it: an `int *`, a `long *`.
lab_ir_a :: proc(c_type: string) -> string {
	// `union` and `uint8_t` start with a "you", which takes "a", as `unsigned` doesn't.
	you := strings.has_prefix(c_type, "union") || strings.has_prefix(c_type, "uint")
	if len(c_type) > 0 && strings.index_byte("aeiou", c_type[0]) >= 0 && !you do return tprintf("an `%s`", c_type)
	return tprintf("a `%s`", c_type)
}
