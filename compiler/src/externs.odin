package sloppy

// Calls to C that a program declares with `extern`: what they close and lend, and how a declaration is checked against its header. Apart
// from codegen.odin so they outlive the C generator.

import "core:os"
import "core:path/filepath"
import "core:strings"

closes_handle :: proc(f: ^Fn_Info) -> bool {
	return len(f.params) == 1 && is_handle(f.params[0].type) && canon(f.params[0].type).info.drops == f
}

// What a call to this C function needs linked and started, and its library, if it's one of ours.
note_extern :: proc(f: ^Fn_Info) -> ^Library {
	lib := find_library(f.library)
	if lib != nil do g.libraries_reached[lib.name] = true
	if d := f.decl; d != nil && d.c_sig != nil && d.c_sig.checked && f.pkg != nil && is_compilers_own(f.pkg) && !g.checks_noted[d] {
		g.checks_noted[d] = true
		append(&g.checks_reached, f)
	}
	if lib != nil && lib.on_tasks do g.needs_tasks = true
	if f.name == TLS_ENTRY do g.needs_tls = true
	if f.name == FETCH_TLS_ENTRY do g.needs_fetch_tls = true
	if f.name == NET_TLS_ENTRY do g.needs_net_tls = true
	if f.name == HTTP_H2_ENTRY || f.name == HTTP_H2_TRAIL do g.needs_http_h2 = true
	if f.name == FETCH_H2_ENTRY do g.needs_fetch_h2 = true
	if f.library == CRYPTO_ARGON2_LIB.name && strings.has_prefix(c_fn_name(f), CRYPTO_ARGON2_PREFIX) do g.needs_argon2 = true
	else if f.library == CRYPTO_OPENSSL_LIB.name && strings.has_prefix(c_fn_name(f), CRYPTO_OPENSSL_PREFIX) do g.needs_openssl_crypto = true
	if f.library == ZSTD_ENC_LIB.name && strings.has_prefix(c_fn_name(f), ZSTD_ENC_PREFIX) do g.needs_zstd_encoder = true
	return lib
}

// `Bytes` or `Bytes?`, which C that isn't the runtime's own is given and gives back as an `SlBytes`.
is_c_bytes :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Named && t.info == option_info do t = canon(t.args[0])
	return t.kind == .Named && t.info == bytes_info
}

// Where a check's error is reported: the declaration's own line. Not `line_directive`, which keeps what it works out for the whole run of a
// debug build, and a check is written in any build.
check_line :: proc(pkg: ^Package, pos: Pos) -> string {
	whole := path_at(pkg.file, pos.offset)
	// One of the compiler's own is named by its file alone, as the error names the function, and a line there moves when anything above it does.
	if is_compilers_own(pkg) do return tprintf("#line 1 %s\n", c_string(whole))
	if !filepath.is_abs(whole) {
		cwd, _ := os.get_working_directory(context.temp_allocator)
		whole, _ = filepath.clean(tprintf("%s/%s", cwd, whole), context.temp_allocator)
	}
	return tprintf("#line %d %s\n", pos.line, c_string(whole))
}

// The same, for a strict build's macro entries: see kit_macro_entries.
extern_check_line :: proc(pkg: ^Package, pos: Pos) -> string {return check_line(pkg, pos)}

// A package the compiler has in it: the prelude, SQL's, or a library's.
is_compilers_own :: proc(pkg: ^Package) -> bool {
	return pkg.lib != nil || pkg.file != nil && strings.has_prefix(pkg.file.path, "<")
}

// What a call's check makes an error, where the C compiler would only warn, or say nothing: an argument that's converted and may not be the
// same number after, a pointer to another type, and one that loses a `const`.
STRICT_CALL :: `#pragma GCC diagnostic error "-Wconversion"
#pragma GCC diagnostic error "-Wsign-conversion"
#pragma GCC diagnostic error "-Wfloat-conversion"
#pragma GCC diagnostic error "-Wincompatible-pointer-types"
#pragma GCC diagnostic error "-Wint-conversion"
#pragma GCC diagnostic error "-Wimplicit-function-declaration"
#ifdef __clang__
#pragma GCC diagnostic error "-Wincompatible-pointer-types-discards-qualifiers"
#else
#pragma GCC diagnostic error "-Wdiscarded-qualifiers"
#endif
`

// And what the same call says nothing of, where it's written again only to ask what type it gives. A `__typeof__` is no different: only a
// conversion that may change a number goes unsaid there, and the rest would be said twice.
QUIET_CALL :: `#pragma GCC diagnostic ignored "-Wconversion"
#pragma GCC diagnostic ignored "-Wsign-conversion"
#pragma GCC diagnostic ignored "-Wfloat-conversion"
#pragma GCC diagnostic ignored "-Wincompatible-pointer-types"
#pragma GCC diagnostic ignored "-Wint-conversion"
#pragma GCC diagnostic ignored "-Wimplicit-function-declaration"
#pragma GCC diagnostic ignored "-Wpointer-sign"
#ifndef __clang__
#pragma GCC diagnostic ignored "-Wdiscarded-qualifiers"
#endif
`

// A `checked` constant's check: its value's type, compared exactly with one of `returns`. As a strict build writes it too, for a constant it
// reads through an entry of its own: see kit_macro_entries.
extern_const_check :: proc(out: ^strings.Builder, line: string, id: int, name, header: string, returns: []string) {
	generic := strings.builder_make(context.temp_allocator)
	sbprintf(&generic, "_Generic((%s)", name)
	for type in returns do sbprintf(&generic, ", %s: 1", type)
	why := tprintf("`%s` isn't declared as %s has it. This `extern` makes it `%s`, and the next error says what the header has. Write C's own types where they differ, as `cuint` for an `unsigned`.", name, header, returns[0])
	strings.write_string(out, line)
	sbprintf(out, "_Static_assert(%s, default: 0), %s); enum {{ sl_extern_check_%d = %s) }};\n", strings.to_string(generic), c_string(why), id, strings.to_string(generic))
}

// A `checked` function's call, as `extern_check` writes it under `STRICT_CALL`, and as a strict build writes it for a macro it calls through an
// entry of its own: see kit_macro_entries.
extern_call_check :: proc(out: ^strings.Builder, line: string, id: int, takes, call: string, frees: []string) {
	sbprintf(out, "%sstatic inline void sl_extern_check_%d(%s) {{\n", line, id, takes)
	sbprintf(out, "%s(void)%s;\n", line, call)
	// What frees takes a `void *`, so no sign matters to it.
	for free in frees do sbprintf(out, "%s(void)%s(sl_freed);\n", line, free)
	sbprintf(out, "%s}}\n", line)
}

// And what that call gives, compared with what the declaration returns, as one of `returns`.
extern_returns_check :: proc(out: ^strings.Builder, line: string, id: int, takes, call, name, header: string, returns: []string) {
	sbprintf(out, "%sstatic inline void sl_extern_returns_%d(%s) {{\n", line, id, takes)
	sbprintf(out, "%stypedef __typeof__(%s) sl_extern_returned;\n", line, call)
	// What it returns. `void` isn't a type a `_Generic` can name, so for that the C compiler is asked about a pointer to it.
	nothing := returns[0] == "void"
	compatible := strings.builder_make(context.temp_allocator)
	generic := strings.builder_make(context.temp_allocator)
	strings.write_string(&generic, nothing ? "_Generic((sl_extern_returned *)0" : "_Generic(*(sl_extern_returned *)0")
	for type, i in returns {
		sbprintf(&compatible, "%s__builtin_types_compatible_p(sl_extern_returned, %s)", i > 0 ? " || " : "", type)
		sbprintf(&generic, nothing ? ", %s *: 1" : ", %s: 1", type)
	}
	makes := nothing ? "return nothing, and the next error says what the header has it return, as a pointer to one" : tprintf("return `%s`, and the next error says what the header has", returns[0])
	why := tprintf("`%s` doesn't return what %s has it return. This `extern` makes it %s. Write C's own types where they differ, as `csize` for a `size_t`.", name, header, makes)
	sbprintf(out, "%s_Static_assert(%s, %s); enum {{ sl_extern_said = %s) }};\n", line, strings.to_string(compatible), c_string(why), strings.to_string(generic))
	sbprintf(out, "%s}}\n", line)
}
