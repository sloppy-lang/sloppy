#+build !wasi
package sloppy

import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// A package's own C (`link "x.c"`) for `--backend native` and `--backend llvm`: compiled once with clang, with what its headers declare and lay out
// read from them alone, never from the Sloppy declarations that are then checked against them. A build with the kit does this itself, the first time a
// package's C is linked and again when any file it read has changed, into the cache: see kit_prepared_root. It needs clang then, and only then: a
// program that links no C of its own needs no C compiler at all.
//
// What's made is what the lab's prepare31.py makes, in the same form, which lab_ir_prepared reads and checks on every build: a directory for each link,
// named for the source, its package, the program's root and the defines (lab_ir_prepared_key), holding
//
//   object.a          the C compiled as LAB_IR_PREPARED_FLAGS, with an entry for each `static` function the headers declare
//   object-tasks.a    the same for a program with tasks, when the C includes the runtime's headers
//   facts.txt         each function's prototype, each struct's layout, the macros, typedefs and the symbols the archive has and needs
//   manifest.txt      every file that was read with its SHA-256, and where an `#include` would have found one first, had it been there
//
// A system header (`extern "stdlib.h"`, with no such file in the package) gets facts.txt and manifest.txt only, for this machine's headers and C library.

// Where a build with the kit keeps prepared C: `prepared-c` in the cache, apart for each sanitizer and the simulation, as each compiles it differently,
// and for another target, under its triple. Nothing where there's no cache.
kit_prepared_root :: proc() -> string {
	base := cache_dir(context.temp_allocator)
	if base == "" do return ""
	variant := lab_kit_variant()
	if variant == "" do variant = "plain"
	if lab_target.triple != "" do return aprintf("%s/prepared-c/%s/%s", base, lab_target.triple, variant)
	return aprintf("%s/prepared-c/%s", base, variant)
}

// What's in scope before a user header, so one can use int64_t, size_t or bool without including what declares them.
@(private = "file")
KIT_PRELUDE :: "#include <stdint.h>\n#include <stddef.h>\n#include <stdbool.h>\n"

// Where clang comes from, for a machine without one.
KIT_CLANG_FROM :: "It comes with `clang` on Debian, Ubuntu, Fedora, Arch and Alpine."

@(private = "file")
Kit_Prep :: struct {
	clang:   string,
	work:    string,
	flags:   [dynamic]string, // LAB_IR_PREPARED_FLAGS, with the sanitizer's
	sugar:   map[string]string, // clang's names for size_t and ptrdiff_t's types, with no typedef in any header
	headers: string, // the compiler's own runtime and library headers, written out
	held:    [dynamic]posix.FD, // the locks on `work` and `headers`, which nothing reads once it's done
	problem: string,
	archived: map[string][dynamic]Kit_Archive_Member, // what each archive it writes holds so far
	read:     ^map[string]string, // what each file the last try read held before this one: see kit_prepare_source
	saved:    string, // a file that changed while it was read, so nothing was kept
}

KIT_PREPARE_TRIES :: 5

// Prepares a link of a package's: `source` with `headers`, the package's headers that go with it. Returns "" or why it couldn't.
//
// The manifest says what each file it read held, which is asked once the C compiler has read them. One saved meanwhile would be written down as
// what it holds now, beside an object of what it held, and every later build would take that object as made from it. So where one changed since the
// preparation began, it's done again, and what's kept is of files that held still.
kit_prepare_source :: proc(prepared, source: string, headers: []string, package_dir, root: string, defines, cflags: []string) -> string {
	read := make(map[string]string)
	saved := ""
	for _ in 0 ..< KIT_PREPARE_TRIES {
		for path in read do read[path] = strings.clone(kit_sha(path))
		k, why := kit_prep_begin(prepared)
		if why != "" do return why
		k.read = &read
		append(&k.flags, ..lab_ir_prepared_symbols())
		problem := kit_prep_source(&k, prepared, source, headers, package_dir, root, defines, cflags)
		kit_prep_end(&k)
		if k.saved == "" do return problem
		saved = k.saved
	}
	return fmt.aprintf("`%s` was saved each time it was prepared, %d times", saved, KIT_PREPARE_TRIES)
}

// When a file was last written or moved to where it is, by the clock its file system goes by.
@(private = "file")
kit_changed_at :: proc(path: string) -> (at: posix.timespec, ok: bool) {
	stat: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &stat) != .OK do return
	return stat.st_ctim, true
}

// Prepares a system header's facts.
kit_prepare_system :: proc(prepared, header: string) -> string {
	k, why := kit_prep_begin(prepared)
	if why != "" do return why
	defer kit_prep_end(&k)
	return kit_prep_system(&k, prepared, header)
}


@(private = "file")
kit_prep_begin :: proc(prepared: string) -> (k: Kit_Prep, why: string) {
	if prepared == "" do return k, "there's nowhere to keep what's made of it, as neither HOME nor XDG_CACHE_HOME is set. Set XDG_CACHE_HOME to a directory for it."
	no_clang: string
	k.clang, no_clang = kit_clang()
	if k.clang == "" do return k, fmt.tprintf("preparing a package's own C for `--backend` takes clang, once, and %s", no_clang)
	run := run_child({k.clang, "-dumpmachine"}, capture = true)
	machine := strings.trim_space(string(run.stdout))
	// wasm32's facts, for the page's table, are prepared by wasi-sdk's clang, which is for that machine: see page_facts.odin.
	wasm := strings.has_prefix(lab_target.triple, "wasm32-") && strings.has_prefix(machine, "wasm32-")
	if run.code != 0 || !wasm && (!strings.has_prefix(machine, KIT_GCC_ARCH) || !strings.contains(machine, "linux")) {
		return k, fmt.aprintf("preparing a package's own C needs a clang for Linux on %s, and %s is %s", LAB_HOST_ARCH == .X86_64 ? "x86-64" : "ARM64", k.clang, machine)
	}
	if err := make_directories(prepared); err != nil do return k, fmt.aprintf("can't make %s: %s", prepared, os.error_string(err))
	template := strings.clone_to_cstring(fmt.tprintf("%s/.prepare-XXXXXX", prepared), context.temp_allocator)
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil do return k, fmt.aprintf("can't make a directory in %s", prepared)
	k.work = kit_realpath(string(template))
	if held, err := hold_cache_dir_for_now(k.work); err == nil do append(&k.held, held)
	append(&k.flags, ..LAB_IR_PREPARED_FLAGS)
	append(&k.flags, ..lab_ir_prepared_sanitized())
	append(&k.flags, ..lab_ir_cc_flags())
	target_flags, target_why := lab_ir_target_flags()
	if target_why != "" do return k, target_why
	append(&k.flags, ..target_flags)
	k.headers, why = kit_runtime_headers(&k, prepared)
	return k, why
}

@(private = "file")
kit_prep_end :: proc(k: ^Kit_Prep) {
	os.remove_all(k.work)
	for held in k.held do let_go(held)
}

// The compiler's own runtime and library headers, which a package's C may include as `"sloppy.h"`, written out once beside what's prepared, in a
// directory named for what's in it. lab_ir_prepared checks each one a preparation read against the compiler's copy.
@(private = "file")
kit_runtime_headers :: proc(k: ^Kit_Prep, prepared: string) -> (string, string) {
	names := make([dynamic]string, context.temp_allocator)
	for name in ([]string{"sloppy.h", "sloppy_db.h", "tasks.h", "websocket.h", "sl_sha1.h", "sl_crc32.h",
	                      "h2.h", "hpack.h", "tls_client.h", "ktls.h"}) {
		append(&names, name)
	}
	for lib in LIBRARIES do if lib.h != "" && lib.c_name != "" do append(&names, fmt.tprintf("%s.h", lib.c_name))
	slice.sort(names[:])
	digest := strings.builder_make(context.temp_allocator)
	for name in names {
		text, _ := lab_ir_embedded_header(name)
		fmt.sbprintf(&digest, "%s\x00%s\x00", name, text)
	}
	dir := fmt.aprintf("%s/.headers-%s", filepath.dir(prepared), sha256_hex(transmute([]u8)strings.to_string(digest))[:16])
	held, err := hold_cache_dir_for_now(dir)
	if err != nil do return "", fmt.aprintf("can't make %s: %s", dir, os.error_string(err))
	append(&k.held, held)
	for name in names {
		path := fmt.tprintf("%s/%s", dir, name)
		if path_exists(path) do continue
		text, _ := lab_ir_embedded_header(name)
		if !try_write_atomic(path, text) do return "", fmt.aprintf("can't write %s", path)
	}
	return kit_realpath(dir), ""
}

// The clang that prepares C: SLOPPY_CC's where it names one (see lab_ir_sloppy_cc), or else the kit's, or the one on the PATH. Without it, why not, to end
// a sentence with, saying what to install.
@(private = "file")
kit_clang :: proc() -> (clang: string, why: string) {
	if cc := lab_ir_sloppy_cc(); cc != nil {
		clang = strings.contains(cc[0], "/") ? (path_exists(cc[0]) ? strings.clone(cc[0]) : "") : kit_find_program(cc[0])
		if clang == "" do return "", fmt.aprintf("SLOPPY_CC names `%s`, and there's no such program. Install it, or set SLOPPY_CC to a clang that's there.", cc[0])
		return clang, ""
	}
	// The kit's own, where it carries one, so what's prepared doesn't depend on which clang a machine has.
	if carried := kit_carried_clang(); carried != "" do return strings.clone(carried), ""
	clang = kit_find_program("clang")
	if clang == "" do return "", fmt.aprintf("there's no clang on the PATH. %s", KIT_CLANG_FROM)
	return clang, ""
}

// The kit's own clang, or "" where it carries none.
kit_carried_clang :: proc() -> string {
	kit := find_kit()
	if kit == "" do return ""
	carried := fmt.tprintf("%s/clang/bin/clang", kit)
	return path_exists(carried) ? carried : ""
}

// The first `name` on the PATH.
kit_find_program :: proc(name: string) -> string {
	path := os.get_env("PATH", context.temp_allocator)
	for dir in strings.split(path, ":", context.temp_allocator) {
		if dir == "" do continue
		candidate := fmt.tprintf("%s/%s", dir, name)
		if posix.access(strings.clone_to_cstring(candidate, context.temp_allocator), {.X_OK}) == .OK && !path_is_dir(candidate) do return strings.clone(candidate)
	}
	return ""
}

// Runs a tool the preparation needs, and gives what it wrote, or why it failed.
@(private = "file")
kit_run :: proc(k: ^Kit_Prep, command: []string, want_stderr := false) -> (string, bool) {
	run := run_child(command, capture = true)
	if run.cant_start != "" {
		k.problem = fmt.aprintf("can't run %s: %s", command[0], run.cant_start)
		return "", false
	}
	if run.code != 0 {
		said := strings.trim_space(string(run.stderr))
		lines := strings.split_lines(said, context.temp_allocator)
		if len(lines) > 12 do said = strings.join(lines[:12], "\n", context.temp_allocator)
		k.problem = fmt.aprintf("%s failed:\n%s", filepath.base(command[0]), said)
		return "", false
	}
	return string(want_stderr ? run.stderr : run.stdout), true
}

@(private = "file")
kit_realpath :: proc(path: string) -> string {
	real := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator))
	if real == nil {
		clean, _ := filepath.clean(path)
		return clean
	}
	defer posix.free(real)
	return strings.clone_from_cstring(real)
}

@(private = "file")
kit_resolve :: proc(path: string) -> string {
	whole, err := absolute_path(path)
	if err != nil do whole = path
	return kit_realpath(whole)
}

@(private = "file")
kit_sha :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return sha256_hex(data)
}

@(private = "file")
kit_depfile :: proc(path: string) -> []string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil
	text, _ := strings.replace_all(string(data), "\\\n", " ", context.temp_allocator)
	_, _, deps := strings.partition(text, ":")
	return strings.fields(deps, context.temp_allocator)
}

// --- JSON, as clang dumps an AST, with each object's keys in order: where a declaration is comes from the order the dump names files and lines in.

@(private = "file")
Kit_JSON_Kind :: enum u8 {Null, Bool, Number, String, Array, Object}

@(private = "file")
Kit_JSON :: struct {
	kind:  Kit_JSON_Kind,
	text:  string, // a string's or a number's
	truth: bool,
	keys:  []string, // an object's, in order
	items: []Kit_JSON, // an array's, or an object's values
}

@(private = "file")
kit_json_parse :: proc(text: string) -> (value: Kit_JSON, ok: bool) {
	at := 0
	value, ok = kit_json_value(text, &at)
	return
}

@(private = "file")
kit_json_space :: proc(text: string, at: ^int) {
	for at^ < len(text) && (text[at^] == ' ' || text[at^] == '\n' || text[at^] == '\t' || text[at^] == '\r') do at^ += 1
}

@(private = "file")
kit_json_value :: proc(text: string, at: ^int) -> (v: Kit_JSON, ok: bool) {
	kit_json_space(text, at)
	if at^ >= len(text) do return
	switch text[at^] {
	case '{':
		at^ += 1
		keys := make([dynamic]string)
		items := make([dynamic]Kit_JSON)
		kit_json_space(text, at)
		if at^ < len(text) && text[at^] == '}' {
			at^ += 1
			return {kind = .Object}, true
		}
		for {
			kit_json_space(text, at)
			key := kit_json_value(text, at) or_return
			if key.kind != .String do return
			kit_json_space(text, at)
			if at^ >= len(text) || text[at^] != ':' do return
			at^ += 1
			item := kit_json_value(text, at) or_return
			append(&keys, key.text)
			append(&items, item)
			kit_json_space(text, at)
			if at^ >= len(text) do return
			if text[at^] == ',' {
				at^ += 1
				continue
			}
			if text[at^] != '}' do return
			at^ += 1
			return {kind = .Object, keys = keys[:], items = items[:]}, true
		}
	case '[':
		at^ += 1
		items := make([dynamic]Kit_JSON)
		kit_json_space(text, at)
		if at^ < len(text) && text[at^] == ']' {
			at^ += 1
			return {kind = .Array}, true
		}
		for {
			item := kit_json_value(text, at) or_return
			append(&items, item)
			kit_json_space(text, at)
			if at^ >= len(text) do return
			if text[at^] == ',' {
				at^ += 1
				continue
			}
			if text[at^] != ']' do return
			at^ += 1
			return {kind = .Array, items = items[:]}, true
		}
	case '"':
		at^ += 1
		start := at^
		plain := true
		for at^ < len(text) && text[at^] != '"' {
			if text[at^] == '\\' {
				plain = false
				at^ += 1
			}
			at^ += 1
		}
		if at^ >= len(text) do return
		raw := text[start:at^]
		at^ += 1
		if plain do return {kind = .String, text = raw}, true
		b := strings.builder_make()
		for i := 0; i < len(raw); i += 1 {
			if raw[i] != '\\' || i + 1 >= len(raw) {
				strings.write_byte(&b, raw[i])
				continue
			}
			i += 1
			switch raw[i] {
			case 'n': strings.write_byte(&b, '\n')
			case 't': strings.write_byte(&b, '\t')
			case 'r': strings.write_byte(&b, '\r')
			case 'b': strings.write_byte(&b, '\b')
			case 'f': strings.write_byte(&b, '\f')
			case 'u':
				if i + 4 >= len(raw) do return
				code, code_ok := strconv.parse_int(raw[i + 1:i + 5], 16)
				if !code_ok do return
				i += 4
				// A pair of surrogates is one character.
				if code >= 0xD800 && code < 0xDC00 && i + 6 < len(raw) && raw[i + 1] == '\\' && raw[i + 2] == 'u' {
					low, low_ok := strconv.parse_int(raw[i + 3:i + 7], 16)
					if low_ok && low >= 0xDC00 && low < 0xE000 {
						code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00)
						i += 6
					}
				}
				strings.write_rune(&b, rune(code))
			case: strings.write_byte(&b, raw[i])
			}
		}
		return {kind = .String, text = strings.to_string(b)}, true
	case 't':
		if !strings.has_prefix(text[at^:], "true") do return
		at^ += 4
		return {kind = .Bool, truth = true}, true
	case 'f':
		if !strings.has_prefix(text[at^:], "false") do return
		at^ += 5
		return {kind = .Bool}, true
	case 'n':
		if !strings.has_prefix(text[at^:], "null") do return
		at^ += 4
		return {kind = .Null}, true
	case:
		start := at^
		for at^ < len(text) && strings.index_byte("+-0123456789.eE", text[at^]) >= 0 do at^ += 1
		if at^ == start do return
		return {kind = .Number, text = text[start:at^]}, true
	}
	return
}

@(private = "file")
kit_get :: proc(v: Kit_JSON, key: string) -> (Kit_JSON, bool) {
	if v.kind != .Object do return {}, false
	for k, i in v.keys do if k == key do return v.items[i], true
	return {}, false
}

@(private = "file")
kit_str :: proc(v: Kit_JSON, key: string) -> string {
	found, ok := kit_get(v, key)
	if !ok || found.kind != .String do return ""
	return found.text
}

@(private = "file")
kit_has :: proc(v: Kit_JSON, key: string) -> bool {
	_, ok := kit_get(v, key)
	return ok
}

@(private = "file")
kit_true :: proc(v: Kit_JSON, key: string) -> bool {
	found, ok := kit_get(v, key)
	return ok && found.kind == .Bool && found.truth
}

// clang's JSON names a file and a line only where they change, so they're followed through every location in the order the dump has them.
@(private = "file")
Kit_Where :: struct {
	file: string,
	line: string, // "" until one is named
}

@(private = "file")
kit_walk_locations :: proc(node: Kit_JSON, state: ^Kit_Where) {
	#partial switch node.kind {
	case .Object:
		if kit_has(node, "offset") {
			if file, ok := kit_get(node, "file"); ok do state.file = file.text
			if line, ok := kit_get(node, "line"); ok do state.line = line.text
		}
		for key, i in node.keys do if key != "inner" do kit_walk_locations(node.items[i], state)
	case .Array:
		for item in node.items do kit_walk_locations(item, state)
	}
}

@(private = "file")
kit_type :: proc(node: Kit_JSON, key := "qualType") -> string {
	t, _ := kit_get(node, "type")
	return kit_str(t, key)
}

// What a type is with clang's own sugar taken off, as `__size_t` is `unsigned long` to clang 21.
@(private = "file")
kit_plain_type :: proc(node: Kit_JSON) -> string {
	if plain := kit_type(node, "desugaredQualType"); plain != "" do return plain
	return kit_type(node)
}

// Names clang 21 gives some types of its own, `__size_t` for what `sizeof` gives, with no typedef in any header. What they are comes from this clang's
// own macros for them.
@(private = "file")
kit_learn_sugar :: proc(k: ^Kit_Prep) -> (ok: bool) {
	if len(k.sugar) > 0 do return true
	command := make([dynamic]string, context.temp_allocator)
	append(&command, k.clang)
	append(&command, ..k.flags[:])
	append(&command, "-E", "-dM", "-x", "c", "/dev/null")
	text := kit_run(k, command[:]) or_return
	found := make(map[string]string, context.temp_allocator)
	for line in strings.split_lines(text, context.temp_allocator) {
		if !strings.has_prefix(line, "#define ") do continue
		rest := strings.trim_left_space(line[len("#define "):])
		name_end := strings.index_any(rest, " \t")
		if name_end < 0 do continue
		found[rest[:name_end]] = strings.trim_space(rest[name_end:])
	}
	spelled :: proc(text: string) -> string {
		switch text {
		case "long unsigned int": return "unsigned long"
		case "long int": return "long"
		case "unsigned int": return "unsigned int"
		case "int": return "int"
		case "long long unsigned int": return "unsigned long long"
		case "long long int": return "long long"
		}
		return ""
	}
	size, ptrdiff := spelled(found["__SIZE_TYPE__"]), spelled(found["__PTRDIFF_TYPE__"])
	if size == "" || ptrdiff == "" {
		k.problem = "this clang doesn't say what size_t and ptrdiff_t are"
		return false
	}
	signed, _ := strings.replace_all(size, "unsigned ", "")
	k.sugar["__size_t"] = size
	k.sugar["__ptrdiff_t"] = ptrdiff
	k.sugar["__signed_size_t"] = signed
	return true
}

// Typedef names replaced with what they stand for, so `int64_t` is `long`: tokens joined by single spaces, as prepare31.py's canonical has it and
// lab_ir_canonical reads it.
@(private = "file")
kit_canonical :: proc(k: ^Kit_Prep, text: string, typedefs: map[string]string, depth := 0) -> string {
	if depth > 32 {
		k.problem = fmt.aprintf("typedefs nest too deeply in %s", text)
		return text
	}
	tokens := make([dynamic]string, context.temp_allocator)
	i := 0
	for i < len(text) {
		b := text[i]
		if b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\v' || b == '\f' {
			i += 1
			continue
		}
		j := i + 1
		if b == '_' || 'a' <= b && b <= 'z' || 'A' <= b && b <= 'Z' {
			for j < len(text) && (text[j] == '_' || 'a' <= text[j] && text[j] <= 'z' || 'A' <= text[j] && text[j] <= 'Z' || '0' <= text[j] && text[j] <= '9') do j += 1
		} else if b >= 0x80 {
			// One character, as Python's `\S` is, of however many bytes.
			for j < len(text) && text[j] & 0xC0 == 0x80 do j += 1
		}
		append(&tokens, text[i:j])
		i = j
	}
	out := strings.builder_make(context.temp_allocator)
	for tok, n in tokens {
		tagged := n > 0 && (tokens[n - 1] == "struct" || tokens[n - 1] == "union" || tokens[n - 1] == "enum")
		if n > 0 do strings.write_byte(&out, ' ')
		// A builtin type clang declares as a typedef of itself, as AArch64's `__mfp8`, is that type.
		named, is_typedef := typedefs[tok]
		if sugar, is_sugar := k.sugar[tok]; is_sugar && !is_typedef && !tagged {
			strings.write_string(&out, sugar)
		} else if is_typedef && named != tok && !tagged {
			strings.write_string(&out, kit_canonical(k, typedefs[tok], typedefs, depth + 1))
		} else {
			strings.write_string(&out, tok)
		}
	}
	joined := strings.to_string(out)
	// `*` and whitespace before another `*` is `**`.
	b := strings.builder_make(context.temp_allocator)
	for n := 0; n < len(joined); n += 1 {
		strings.write_byte(&b, joined[n])
		if joined[n] != '*' do continue
		m := n + 1
		for m < len(joined) && strings.index_byte(" \t\n\r\v\f", joined[m]) >= 0 do m += 1
		if m > n + 1 && m < len(joined) && joined[m] == '*' do n = m - 1
	}
	joined, _ = strings.replace_all(strings.to_string(b), "_Bool", "bool", context.temp_allocator)
	fields := strings.fields(joined, context.temp_allocator)
	return strings.join(fields, " ")
}

// `int (const char *, long)` into its result and parameter list.
@(private = "file")
kit_split_function :: proc(qual_in: string) -> (result, params: string, ok: bool) {
	// A function that doesn't return, as stdlib.h's `abort` and `exit`, is called as any other.
	qual := strings.trim_suffix(qual_in, " __attribute__((noreturn))")
	open_at := strings.index_byte(qual, '(')
	if open_at <= 0 do return
	depth := 0
	for i in open_at ..< len(qual) {
		if qual[i] == '(' do depth += 1
		if qual[i] == ')' do depth -= 1
		if depth == 0 {
			// Anything after the matching parenthesis is a function pointer result.
			if i != len(qual) - 1 do return
			return strings.trim_space(qual[:open_at]), qual[open_at + 1:i], true
		}
	}
	return
}

@(private = "file")
Kit_Found :: struct {
	node:        Kit_JSON,
	file_at, line: string,
}

@(private = "file")
kit_translation_unit :: proc(k: ^Kit_Prep, flags: []string, unit, deps: string, system := false) -> (tu: Kit_JSON, ok: bool) {
	if !kit_learn_sugar(k) do return {}, false
	command := make([dynamic]string, context.temp_allocator)
	append(&command, k.clang)
	append(&command, ..flags)
	append(&command, "-fsyntax-only", system ? "-MD" : "-MMD", "-MF", deps, "-Xclang", "-ast-dump=json", unit)
	text := kit_run(k, command[:]) or_return
	tu, ok = kit_json_parse(text)
	if !ok do k.problem = fmt.aprintf("can't read clang's dump of %s", unit)
	return tu, ok
}

// Every function declared in `wanted`, and every typedef, resolved.
@(private = "file")
kit_functions_in :: proc(tu: Kit_JSON, wanted: map[string]bool) -> (typedefs: map[string]string, found: [dynamic]Kit_Found) {
	state: Kit_Where
	inner, _ := kit_get(tu, "inner")
	for node in inner.items {
		loc, _ := kit_get(node, "loc")
		kit_walk_locations(loc, &state)
		file_at := state.file != "" ? kit_realpath(state.file) : ""
		line := state.line
		rng, _ := kit_get(node, "range")
		kit_walk_locations(rng, &state)
		kind := kit_str(node, "kind")
		if kind == "TypedefDecl" do typedefs[kit_str(node, "name")] = kit_type(node)
		if kind == "FunctionDecl" && file_at in wanted do append(&found, Kit_Found{node, file_at, line})
		node_inner, _ := kit_get(node, "inner")
		kit_walk_locations(node_inner, &state)
	}
	return
}

// Where a header is, as a message says it: from the package's directory for its own, and whole for a system header's, as
// `/usr/include/string.h`, which isn't anywhere in the package.
@(private = "file")
kit_shown :: proc(file_at, package_dir: string) -> string {
	if package_dir != "/" && strings.has_prefix(file_at, package_dir) && len(file_at) > len(package_dir) && file_at[len(package_dir)] == '/' do return file_at[len(package_dir) + 1:]
	return file_at
}

@(private = "file")
kit_describe :: proc(k: ^Kit_Prep, f: Kit_Found, typedefs: map[string]string, package_dir: string) -> (row: []string, ok: bool) {
	node := f.node
	qual := kit_type(node)
	result, params := kit_split_function(qual) or_return
	if strings.contains(result, "(") do return
	plain_result, _, plain_ok := kit_split_function(kit_plain_type(node))
	if !plain_ok do plain_result = result
	variadic := strings.has_suffix(strings.trim_right_space(params), "...")
	proto := strings.trim_space(params) != ""
	inner, _ := kit_get(node, "inner")
	types := make([dynamic]string, context.temp_allocator)
	if !proto do append(&types, "?")
	else do for p in inner.items {
		if kit_str(p, "kind") != "ParmVarDecl" do continue
		append(&types, fmt.aprintf("%s|%s", kit_type(p), kit_canonical(k, kit_plain_type(p), typedefs)))
	}
	linkage := "extern"
	if kit_str(node, "storageClass") == "static" do linkage = "static"
	else if kit_true(node, "inline") do linkage = "inline"
	name := kit_str(node, "name")
	mangled := kit_has(node, "mangledName") ? kit_str(node, "mangledName") : name
	mangled = strings.trim_left(mangled, "\x01")
	asm_label := false
	for p in inner.items do asm_label ||= kit_str(p, "kind") == "AsmLabelAttr"
	if mangled != name || asm_label do linkage = fmt.aprintf("asm:%s", mangled)
	out := make([dynamic]string)
	append(&out, name, fmt.aprintf("%s:%s", kit_shown(f.file_at, package_dir), f.line != "" ? f.line : "None"), linkage, variadic ? "variadic" : "fixed",
	       fmt.aprintf("%s|%s", result, kit_canonical(k, plain_result, typedefs)))
	append(&out, ..types[:])
	return out[:], true
}

// The records a typedef names, through any sugar, or its enums with `kind` "EnumDecl".
@(private = "file")
kit_record_ids :: proc(node: Kit_JSON, found: ^[dynamic]string, kind := "RecordDecl") {
	#partial switch node.kind {
	case .Object:
		if decl, ok := kit_get(node, "decl"); ok && decl.kind == .Object && kit_str(decl, "kind") == kind {
			append(found, kit_str(decl, "id"))
		}
		for key, i in node.keys {
			value := node.items[i]
			if key == "inner" || key == "type" || value.kind == .Object || value.kind == .Array do kit_record_ids(value, found, kind)
		}
	case .Array:
		for item in node.items do kit_record_ids(item, found, kind)
	}
}

// `int [4]` is `int` and "4", `char []` is "" for its bound; anything else isn't an array.
@(private = "file")
kit_array :: proc(text: string) -> (element, bound: string, ok: bool) {
	if !strings.has_suffix(text, "]") do return
	open := strings.last_index_byte(text, '[')
	if open < 0 do return
	digits := text[open + 1:len(text) - 1]
	for c in transmute([]u8)digits do if c < '0' || c > '9' do return
	return strings.trim_right(text[:open], " \t\n\r\v\f"), digits, true
}

@(private = "file")
Kit_Field :: struct {
	name, qual, plain, bound, kind: string,
}

@(private = "file")
Kit_Row :: struct {
	key, probe, at, tag: string,
	fields:              []Kit_Field,
}

// A struct with no name that's defined in another for a field.
@(private = "file")
Kit_Nested :: struct {
	node: Kit_JSON,
	key, field: string,
}

// A struct's fields, and the structs with no name defined for them.
@(private = "file")
kit_struct_fields :: proc(k: ^Kit_Prep, node: Kit_JSON, typedefs: map[string]string, fields: ^[dynamic]Kit_Field, nested: ^[dynamic]Kit_Nested, depth: int) {
	last: Kit_JSON
	has_last := false
	node_inner, _ := kit_get(node, "inner")
	for f in node_inner.items {
		if kit_str(f, "kind") == "RecordDecl" {
			has_last = kit_true(f, "completeDefinition") && kit_str(f, "name") == ""
			if has_last do last = f
			continue
		}
		if kit_str(f, "kind") != "FieldDecl" do continue
		qual, plain := kit_type(f), kit_plain_type(f)
		bound := "0"
		if element, digits, is_array := kit_array(qual); is_array {
			qual, bound = element, digits != "" ? digits : "flexible"
			if _, _, nested := kit_array(qual); nested do bound = "nested"
			if element, _, plain_array := kit_array(plain); plain_array do plain = element
		}
		name := kit_str(f, "name")
		field_kind := kit_true(f, "isBitfield") ? "bits" : name == "" ? "anonymous" : "field"
		if has_last && field_kind == "anonymous" && depth < 8 {
			// The members of `struct { int x; };` and `union { ... };` are the struct's own by name. A union's share their bytes, so what's there
			// is still said to be something with no name, which how it's passed by value goes by.
			kit_struct_fields(k, last, typedefs, fields, nested, depth + 1)
			if kit_str(last, "tagUsed") != "union" {
				has_last = false
				continue
			}
		}
		append(fields, Kit_Field{name, qual, plain, bound, field_kind})
		if has_last && field_kind == "field" && bound == "0" && depth < 8 && (strings.contains(qual, "(unnamed at ") || strings.contains(qual, "(anonymous at ")) {
			append(nested, Kit_Nested{last, kit_canonical(k, plain, typedefs), name})
		}
		has_last = false
	}
}

// One struct's row and its probes, and then one for each struct with no name that's defined in it for a field, as `struct { ... } impl;`,
// which is known by the field's type and laid out through the field. As prepare31.py has it.
@(private = "file")
kit_struct_row :: proc(k: ^Kit_Prep, node: Kit_JSON, key, probe, at: string, typedefs: map[string]string, rows: ^[dynamic]Kit_Row, probes: ^[dynamic]string, depth := 0) {
	fields := make([dynamic]Kit_Field, context.temp_allocator)
	nested := make([dynamic]Kit_Nested, context.temp_allocator)
	kit_struct_fields(k, node, typedefs, &fields, &nested, depth)
	append(rows, Kit_Row{key, probe, at, kit_str(node, "tagUsed"), fields[:]})
	append(probes, fmt.tprintf("printf(\"%%zu %%zu\\n\", sizeof(%s), _Alignof(%s));", probe, probe))
	for f in fields {
		append(probes, f.kind == "field" ? fmt.tprintf("printf(\"%%zu\\n\", offsetof(%s, %s));", probe, f.name) : "printf(\"0\\n\");")
	}
	for n in nested do kit_struct_row(k, n.node, n.key, fmt.tprintf("__typeof__(((%s *)0)->%s)", probe, n.field), at, typedefs, rows, probes, depth + 1)
}

// Each complete struct a wanted header defines: its size, alignment, and each field's offset, C type and array bound, as the C compiler lays them out
// for this machine. Read from the headers alone, by a probe compiled with the same flags and run here.
@(private = "file")
kit_struct_facts :: proc(k: ^Kit_Prep, flags: []string, prelude: string, tu: Kit_JSON, wanted: map[string]bool, package_dir: string) -> (lines: [dynamic]string, ok: bool) {
	typedefs := make(map[string]string, context.temp_allocator)
	names := make(map[string][dynamic][2]string, context.temp_allocator)
	records := make([dynamic]Kit_Found, context.temp_allocator)
	enums := make([dynamic]Kit_Found, context.temp_allocator)
	state: Kit_Where
	inner, _ := kit_get(tu, "inner")
	for node in inner.items {
		loc, _ := kit_get(node, "loc")
		kit_walk_locations(loc, &state)
		file_at := state.file != "" ? kit_realpath(state.file) : ""
		line := state.line
		rng, _ := kit_get(node, "range")
		kit_walk_locations(rng, &state)
		kind := kit_str(node, "kind")
		if kind == "TypedefDecl" {
			typedefs[kit_str(node, "name")] = kit_type(node)
			ids := make([dynamic]string, context.temp_allocator)
			node_inner, _ := kit_get(node, "inner")
			kit_record_ids(node_inner, &ids)
			kit_record_ids(node_inner, &ids, "EnumDecl")
			if len(ids) > 0 {
				list := names[ids[0]]
				append(&list, [2]string{kit_str(node, "name"), kit_type(node)})
				names[ids[0]] = list
			}
		}
		if kind == "RecordDecl" && kit_true(node, "completeDefinition") && file_at in wanted do append(&records, Kit_Found{node, file_at, line})
		if kind == "EnumDecl" && file_at in wanted {
			// One with its constants, which an `enum X;` alone hasn't.
			constants, _ := kit_get(node, "inner")
			complete := false
			for c in constants.items do complete ||= kit_str(c, "kind") == "EnumConstantDecl"
			if complete do append(&enums, Kit_Found{node, file_at, line})
		}
		node_inner, _ := kit_get(node, "inner")
		kit_walk_locations(node_inner, &state)
	}
	rows := make([dynamic]Kit_Row, context.temp_allocator)
	probes := make([dynamic]string, context.temp_allocator)
	for r in records {
		node := r.node
		tag := kit_str(node, "name")
		named := names[kit_str(node, "id")]
		key, probe: string
		if tag != "" {
			key = fmt.tprintf("%s %s", kit_str(node, "tagUsed"), tag)
			probe = key
		} else if len(named) > 0 {
			// An anonymous one is known by its typedef, which is what clang calls it.
			key, probe = named[0][1], named[0][0]
		} else do continue
		kit_struct_row(k, node, key, probe, fmt.tprintf("%s:%s", kit_shown(r.file_at, package_dir), r.line != "" ? r.line : "None"), typedefs, &rows, &probes)
	}
	// Each enum's size and whether it has a sign, which C leaves to the compiler, so a number type can be one.
	enum_rows := make([dynamic][2]string, context.temp_allocator)
	for r in enums {
		named := names[kit_str(r.node, "id")]
		key, probe: string
		if tag := kit_str(r.node, "name"); tag != "" {
			key = fmt.tprintf("enum %s", tag)
			probe = key
		} else if len(named) > 0 {
			key, probe = named[0][1], named[0][0]
		} else do continue
		append(&enum_rows, [2]string{key, fmt.tprintf("%s:%s", kit_shown(r.file_at, package_dir), r.line != "" ? r.line : "None")})
		append(&probes, fmt.tprintf("printf(\"%%zu %%d\\n\", sizeof(%s), (%s)-1 < 0);", probe, probe))
	}
	if len(rows) == 0 && len(enum_rows) == 0 do return lines, true
	source := fmt.tprintf("%s/layouts.c", k.work)
	// A field's name can be a macro the header defines after the struct, as glibc's `si_pid` is `_sifields._kill.si_pid`: the probe means the field.
	undefs := make(map[string]bool, context.temp_allocator)
	for r in rows do for f in r.fields do if f.kind == "field" && f.name != "printf" && f.name != "offsetof" do undefs[fmt.tprintf("#undef %s\n", f.name)] = true
	text := fmt.tprintf("#include <stdio.h>\n#include <stddef.h>\n%s%sint main(void) {{\n%s\nreturn 0;\n}}\n", prelude, strings.concatenate(kit_sorted_keys(undefs)[:]),
	                    strings.join(probes[:], "\n", context.temp_allocator))
	if os.write_entire_file(source, transmute([]u8)text) != nil {
		k.problem = fmt.aprintf("can't write %s", source)
		return
	}
	said: string
	if lab_target.triple != "" {
		said = kit_layouts_unrun(k, flags, source) or_return
	} else {
		program := fmt.tprintf("%s/layouts", k.work)
		command := make([dynamic]string, context.temp_allocator)
		append(&command, k.clang)
		append(&command, ..flags)
		append(&command, source, "-o", program)
		// A kit with a linker of its own links this with it too, so a machine with clang and no other linker can measure.
		if kit_beside && kit_dir != "" && path_exists(fmt.tprintf("%s/ld.lld", kit_dir)) {
			append(&command, "-fuse-ld=lld", fmt.tprintf("--ld-path=%s/ld.lld", kit_dir))
		}
		kit_run(k, command[:]) or_return
		said = kit_run(k, {program}) or_return
	}
	numbers := strings.split(said, "\n", context.temp_allocator)
	next := 0
	typedef_view := typedefs
	for row in rows {
		if next >= len(numbers) do return
		size, _, align := strings.partition(numbers[next], " ")
		next += 1
		append(&lines, fmt.aprintf("struct\t%s\t%s\t%s\t%s\t%s", row.key, row.at, row.tag, size, align))
		for f in row.fields {
			if next >= len(numbers) do return
			offset := numbers[next]
			next += 1
			append(&lines, fmt.aprintf("field\t%s\t%s\t%s\t%s\t%s|%s\t%s", row.key, f.name, f.kind, offset, f.qual, kit_canonical(k, f.plain, typedef_view), f.bound))
		}
	}
	for e in enum_rows {
		if next >= len(numbers) do return
		size, _, signed := strings.partition(numbers[next], " ")
		next += 1
		append(&lines, fmt.aprintf("enum\t%s\t%s\t%s\t%s", e[0], e[1], size, signed == "1" ? "signed" : "unsigned"))
	}
	return lines, true
}

// What the layouts program would print, for a target it can't run on: each of its numbers is a constant C works out, which clang's IR has
// as the arguments of its printf calls, in their order. One without any prints "0".
@(private = "file")
kit_layouts_unrun :: proc(k: ^Kit_Prep, flags: []string, source: string) -> (said: string, ok: bool) {
	ir := fmt.tprintf("%s/layouts.ll", k.work)
	command := make([dynamic]string, context.temp_allocator)
	append(&command, k.clang)
	append(&command, ..flags)
	append(&command, "-O0", "-S", "-emit-llvm", source, "-o", ir)
	kit_run(k, command[:]) or_return
	text, err := os.read_entire_file(ir, context.temp_allocator)
	if err != nil {
		k.problem = fmt.aprintf("can't read %s", ir)
		return
	}
	out := strings.builder_make(context.temp_allocator)
	for line in strings.split_lines(string(text), context.temp_allocator) {
		at := strings.index(line, "@printf(")
		if at < 0 || !strings.contains(line, "call ") do continue
		args := strings.split(strings.trim_suffix(strings.trim_space(line[at + len("@printf("):]), ")"), ",", context.temp_allocator)
		numbers := make([dynamic]string, context.temp_allocator)
		for arg in args[1:] {
			words := strings.fields(arg, context.temp_allocator)
			if len(words) == 0 || !strings.has_prefix(words[0], "i") {
				k.problem = fmt.aprintf("can't read a layout from %s: %s", ir, line)
				return
			}
			append(&numbers, words[len(words) - 1])
		}
		strings.write_string(&out, len(numbers) == 0 ? "0" : strings.join(numbers[:], " ", context.temp_allocator))
		strings.write_byte(&out, '\n')
	}
	return strings.to_string(out), true
}

@(private = "file")
kit_macros :: proc(k: ^Kit_Prep, flags: []string, unit: string) -> (found: map[string]bool, ok: bool) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, k.clang)
	append(&command, ..flags)
	append(&command, "-E", "-dM", unit)
	text := kit_run(k, command[:]) or_return
	found = make(map[string]bool, context.temp_allocator)
	for line in strings.split_lines(text, context.temp_allocator) {
		if !strings.has_prefix(line, "#define ") do continue
		words := strings.fields(line, context.temp_allocator)
		if len(words) < 2 do continue
		name, _, _ := strings.partition(words[1], "(")
		found[name] = true
	}
	return found, true
}

@(private = "file")
kit_symbols :: proc(k: ^Kit_Prep, object: string, defined, undefined: ^map[string]bool) -> bool {
	if why := kit_elf_symbols(object, false, defined, undefined); why != "" {
		k.problem = strings.clone(why, os.heap_allocator())
		return false
	}
	return true
}

// Writes an archive of one object, as `ar rcsD` does, and adds members to it after.
@(private = "file")
kit_archive_add :: proc(k: ^Kit_Prep, archive, object, name: string) -> bool {
	members := make([dynamic]Kit_Archive_Member, context.temp_allocator)
	if kept, ok := k.archived[archive]; ok do append(&members, ..kept[:])
	bytes, err := os.read_entire_file(object, context.temp_allocator)
	if err != nil {
		k.problem = fmt.aprintf("can't read %s: %s", object, os.error_string(err))
		return false
	}
	symbols := make([dynamic]string, context.temp_allocator)
	defined, undefined: map[string]bool
	defined.allocator, undefined.allocator = context.temp_allocator, context.temp_allocator
	if why := kit_elf_symbols(object, false, &defined, &undefined, &symbols); why != "" {
		k.problem = fmt.aprintf("%s", why)
		return false
	}
	append(&members, Kit_Archive_Member{name = name, bytes = bytes, symbols = symbols[:]})
	if write_err := os.write_entire_file(archive, kit_archive(members[:])); write_err != nil {
		k.problem = fmt.aprintf("can't write %s: %s", archive, os.error_string(write_err))
		return false
	}
	k.archived[archive] = members
	return true
}

// The functions an ELF file defines and the symbols it needs, read from its symbol table as `nm` gives them: defined are its global functions
// (`T`), weak ones (`W`) and indirect ones (`i`), and needed its global undefined symbols (`U`). `shared` reads the dynamic symbol table, a
// shared library's, as `nm -D` does. `archived` gets every global or weak symbol the file defines, in the table's order, which an archive's
// index lists as `ar` writes it. So preparing a package's C needs no binutils.
kit_elf_symbols :: proc(path: string, shared: bool, defined, undefined: ^map[string]bool, archived: ^[dynamic]string = nil) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return fmt.tprintf("can't read %s: %s", path, os.error_string(err))
	u16le :: proc(b: []u8, at: int) -> int {return int(b[at]) | int(b[at + 1]) << 8}
	u32le :: proc(b: []u8, at: int) -> int {return u16le(b, at) | u16le(b, at + 2) << 16}
	u64le :: proc(b: []u8, at: int) -> int {return u32le(b, at) | u32le(b, at + 4) << 32}
	if len(data) < 64 || string(data[:4]) != "\x7fELF" || data[4] != 2 || data[5] != 1 do return fmt.tprintf("%s isn't a 64-bit little-endian ELF file", path)
	shoff, shentsize, shnum := u64le(data, 0x28), u16le(data, 0x3a), u16le(data, 0x3c)
	if shentsize != 64 || shoff <= 0 || shoff + shnum * 64 > len(data) do return fmt.tprintf("%s has no section table that can be read", path)
	section :: proc(data: []u8, shoff, i: int) -> (kind, flags, offset, size, link: int) {
		at := shoff + i * 64
		return u32le(data, at + 4), u64le(data, at + 8), u64le(data, at + 24), u64le(data, at + 32), u32le(data, at + 40)
	}
	want := shared ? 11 : 2 // SHT_DYNSYM, SHT_SYMTAB
	for i in 0 ..< shnum {
		kind, _, offset, size, link := section(data, shoff, i)
		if kind != want do continue
		_, _, names, names_size, _ := section(data, shoff, link)
		if offset + size > len(data) || names + names_size > len(data) do return fmt.tprintf("%s has a symbol table past its end", path)
		for at := offset + 24; at + 24 <= offset + size; at += 24 { // the first symbol is the null one
			name_at, info, shndx := u32le(data, at), int(data[at + 4]), u16le(data, at + 6)
			if name_at >= names_size do continue
			end := names + name_at
			for end < names + names_size && data[end] != 0 do end += 1
			name := string(data[names + name_at:end])
			bind, type := info >> 4, info & 0xf // STB_GLOBAL 1, STB_WEAK 2; STT_OBJECT 1, STT_GNU_IFUNC 10
			if name == "" || (bind != 1 && bind != 2) do continue
			if shndx == 0 {
				if bind == 1 do undefined[strings.clone(name)] = true
				continue
			}
			if archived != nil do append(archived, strings.clone(name))
			executable := false
			if shndx < shnum {
				_, flags, _, _, _ := section(data, shoff, shndx)
				executable = flags & 4 != 0 // SHF_EXECINSTR
			}
			if type == 10 || bind == 2 && type != 1 || bind == 1 && executable do defined[strings.clone(name)] = true
		}
		return ""
	}
	return ""
}

// Where an `#include` looks, in order: the quoted directories, then the others, as this clang has them.
@(private = "file")
kit_search_dirs :: proc(k: ^Kit_Prep, flags: []string) -> ([dynamic]string, bool) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, k.clang)
	append(&command, ..flags)
	append(&command, "-E", "-v", "-x", "c", "/dev/null", "-o", "/dev/null")
	said, ok := kit_run(k, command[:], want_stderr = true)
	dirs := make([dynamic]string, context.temp_allocator)
	if !ok do return dirs, false
	listing := false
	for line in strings.split_lines(said, context.temp_allocator) {
		if strings.contains(line, "search starts here") do listing = true
		else if strings.has_prefix(line, "End of search list") do break
		else if listing && strings.has_prefix(line, " ") {
			dir, _, _ := strings.partition(strings.trim_space(line), " (")
			append(&dirs, kit_realpath(dir))
		}
	}
	return dirs, true
}

// For each file an `#include` found, where it would have found one by the same name first, had it been there. A file that's new in one of those places
// changes what the build reads, so it's stale then. `beside` pairs a file with the directory of a file that included it, from kit_includers: a quoted
// `#include` looks there before anywhere in `dirs`, so `defs/base.h` appearing beside `defs/deep.h`, which includes `"base.h"`, is read instead of the
// `base.h` that `-I` found. The name is taken as it's found in `dirs`; one found only beside its includer has no place before that.
@(private = "file")
kit_absent :: proc(deps: []string, dirs: []string, beside: [][2]string = nil) -> [dynamic]string {
	missing := make([dynamic]string, context.temp_allocator)
	for dep in deps {
		for dir, i in dirs {
			if !strings.has_prefix(dep, fmt.tprintf("%s/", dir)) do continue
			name := dep[len(dir) + 1:]
			for pair in beside {
				if pair[0] != dep do continue
				candidate := fmt.tprintf("%s/%s", pair[1], name)
				if candidate != dep && !path_exists(candidate) && !slice.contains(missing[:], candidate) do append(&missing, candidate)
			}
			for before in dirs[:i] {
				candidate := fmt.tprintf("%s/%s", before, name)
				if !path_exists(candidate) && !slice.contains(missing[:], candidate) do append(&missing, candidate)
			}
			break
		}
	}
	return missing
}

// Each file clang's `-H` says was included, or skipped as already included (`-fshow-skipped-includes`), with the directory of the file that included it,
// sorted and once each. What the file being compiled includes itself is left out: its directory is first in the order kit_absent is given.
@(private = "file")
kit_includers :: proc(said: string, into: ^[dynamic][2]string) {
	stack := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines(said, context.temp_allocator) {
		depth := 0
		for depth < len(line) && line[depth] == '.' do depth += 1
		if depth == 0 || depth + 1 >= len(line) || line[depth] != ' ' || depth - 1 > len(stack) do continue
		path := kit_resolve(line[depth + 1:])
		resize(&stack, depth - 1)
		if depth >= 2 {
			pair := [2]string{path, filepath.dir(stack[depth - 2])}
			if !slice.contains(into[:], pair) do append(into, pair)
		}
		append(&stack, path)
	}
	slice.sort_by(into[:], proc(a, b: [2]string) -> bool {return a[0] < b[0] || a[0] == b[0] && a[1] < b[1]})
}

@(private = "file")
kit_sorted_keys :: proc(m: map[string]bool) -> []string {
	keys := make([dynamic]string, context.temp_allocator)
	for key in m do append(&keys, key)
	slice.sort(keys[:])
	return keys[:]
}

@(private = "file")
kit_write :: proc(k: ^Kit_Prep, path: string, lines: []string) -> bool {
	text := strings.concatenate({strings.join(lines, "\n", context.temp_allocator), "\n"}, context.temp_allocator)
	if err := os.write_entire_file(path, transmute([]u8)text); err != nil {
		k.problem = fmt.aprintf("can't write %s: %s", path, os.error_string(err))
		return false
	}
	return true
}

// The macros that take no arguments, the enum constants and the variables the wanted headers declare: what a constant can be.
@(private = "file")
kit_constant_names :: proc(k: ^Kit_Prep, flags: []string, unit, bare: string, tu: Kit_JSON, wanted: map[string]bool) -> (names: [dynamic]string, ok: bool) {
	object_macros :: proc(k: ^Kit_Prep, flags: []string, unit: string) -> (found: map[string]bool, ok: bool) {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, k.clang)
		append(&command, ..flags)
		append(&command, "-E", "-dM", unit)
		text := kit_run(k, command[:]) or_return
		found = make(map[string]bool, context.temp_allocator)
		for line in strings.split_lines(text, context.temp_allocator) {
			words := strings.fields(line, context.temp_allocator)
			if len(words) >= 2 && words[0] == "#define" && !strings.contains(words[1], "(") do found[words[1]] = true
		}
		return found, true
	}
	seen := make(map[string]bool, context.temp_allocator)
	in_unit := object_macros(k, flags, unit) or_return
	in_bare := object_macros(k, flags, bare) or_return
	// Not a reserved name, which is the C library's or the compiler's, from a system header the package's include.
	reserved :: proc(name: string) -> bool {return strings.has_prefix(name, "__") || len(name) > 1 && name[0] == '_' && name[1] >= 'A' && name[1] <= 'Z'}
	for m in in_unit do if m not_in in_bare && !reserved(m) do seen[m] = true
	state: Kit_Where
	inner, _ := kit_get(tu, "inner")
	for node in inner.items {
		loc, _ := kit_get(node, "loc")
		kit_walk_locations(loc, &state)
		file_at := state.file != "" ? kit_realpath(state.file) : ""
		rng, _ := kit_get(node, "range")
		kit_walk_locations(rng, &state)
		if file_at in wanted {
			switch kit_str(node, "kind") {
			case "VarDecl":
				if name := kit_str(node, "name"); name != "" do seen[name] = true
			case "EnumDecl":
				constants, _ := kit_get(node, "inner")
				for c in constants.items do if kit_str(c, "kind") == "EnumConstantDecl" do seen[kit_str(c, "name")] = true
			}
		}
		node_inner, _ := kit_get(node, "inner")
		kit_walk_locations(node_inner, &state)
	}
	for name in seen do if name != "" do append(&names, name)
	slice.sort(names[:])
	return names, true
}

// An entry for each constant of the headers' that C can give back as a value, as prepare31.py's constant_entries makes it: `(NAME)+0`, so a
// variable is read each time. What doesn't compile so isn't one and is left out, as a macro that's empty or names a type. Each comes back as a
// `fn` row of linkage `const`, with its entry, and `source` is what to compile into the archive.
@(private = "file")
kit_constants :: proc(k: ^Kit_Prep, flags: []string, unit_text, work, key: string, candidates: []string, typedefs: map[string]string) -> (rows: [dynamic][]string, entries: [dynamic][2]string, source: string, ok: bool) {
	names := make([dynamic]string, context.temp_allocator)
	append(&names, ..candidates)
	source = fmt.tprintf("%s/constants.c", work)
	prefix := fmt.tprintf("sloppy_const_%s_", key[:12])
	head := strings.concatenate({strings.trim_right(unit_text, "\n"), "\n"}, context.temp_allocator)
	first := strings.count(head, "\n") + 1
	compiled := false
	for _ in 0 ..< 4 {
		if len(names) == 0 do return rows, entries, "", true
		text := strings.builder_make(context.temp_allocator)
		strings.write_string(&text, head)
		// A variable of the type too, never defined, as clang's dump says what that is, and not what the function's result is.
		for n in names do fmt.sbprintf(&text, "extern __typeof__((%s)+0) %stype_%s; __typeof__((%s)+0) %s%s(void) {{ return (%s)+0; }}\n", n, prefix, n, n, prefix, n, n)
		if os.write_entire_file(source, transmute([]u8)strings.to_string(text)) != nil do return rows, entries, "", false
		command := make([dynamic]string, context.temp_allocator)
		append(&command, k.clang)
		append(&command, ..flags)
		// Warnings on, as an implicit `int` is an error only while they are, and so is the archive's compile.
		append(&command, "-fsyntax-only", source)
		said := run_child(command[:], capture = true)
		if said.cant_start != "" {
			k.problem = fmt.aprintf("can't run %s: %s", k.clang, said.cant_start)
			return rows, entries, "", false
		}
		if said.code == 0 {
			compiled = true
			break
		}
		bad := make(map[int]bool, context.temp_allocator)
		at := strings.concatenate({source, ":"}, context.temp_allocator)
		for line in strings.split_lines(string(said.stderr), context.temp_allocator) {
			if !strings.has_prefix(line, at) || !strings.contains(line, ": error") do continue
			number, _, _ := strings.partition(line[len(at):], ":")
			if n, n_ok := strconv.parse_int(number); n_ok do bad[n - first] = true
		}
		if len(bad) == 0 do return rows, entries, "", true
		kept := make([dynamic]string, context.temp_allocator)
		for n, i in names do if i not_in bad do append(&kept, n)
		names = kept
	}
	if !compiled do return rows, entries, "", true
	tu := kit_translation_unit(k, flags, source, fmt.tprintf("%s/constants.d", work)) or_return
	inner, _ := kit_get(tu, "inner")
	for node in inner.items {
		name := kit_str(node, "name")
		if kit_str(node, "kind") != "VarDecl" || !strings.has_prefix(name, strings.concatenate({prefix, "type_"}, context.temp_allocator)) do continue
		result := kit_plain_type(node)
		if strings.contains(result, "(") do continue
		constant := name[len(prefix) + len("type_"):]
		row := make([]string, 5)
		row[0], row[1], row[2], row[3], row[4] = strings.clone(constant), "constant", "const", "fixed", fmt.aprintf("%s|%s", result, kit_canonical(k, result, typedefs))
		append(&rows, row)
		append(&entries, [2]string{constant, fmt.tprintf("%s%s", prefix, constant)})
	}
	return rows, entries, source, true
}

@(private = "file")
kit_compile :: proc(k: ^Kit_Prep, words: ..[]string) -> bool {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, k.clang)
	for w in words do append(&command, ..w)
	_, ok := kit_run(k, command[:])
	return ok
}

// Puts what was made in `work/out` where it's kept, in place of any older preparation, and held already, as the build that made it goes on to link it.
@(private = "file")
kit_publish :: proc(k: ^Kit_Prep, made, target: string) -> bool {
	_ = hold_cache_dir(made)
	old := fmt.tprintf("%s.old.%d", target, os.get_pid())
	had := path_exists(target)
	if had && os.rename(target, old) != nil {
		k.problem = fmt.aprintf("can't move %s aside", target)
		return false
	}
	if err := os.rename(made, target); err != nil {
		k.problem = fmt.aprintf("can't rename %s to %s: %s", made, target, os.error_string(err))
		return false
	}
	if had do os.remove_all(old)
	return true
}

// A big AST is parsed into an arena of its own, gone once the facts are written.
@(private = "file")
kit_with_arena :: proc(arena: ^vmem.Arena) -> mem.Allocator {
	_ = vmem.arena_init_growing(arena)
	return vmem.arena_allocator(arena)
}

@(private = "file")
kit_prep_source :: proc(k: ^Kit_Prep, prepared_dir, source_in: string, headers_in: []string, package_in, root_in: string, defines, cflags: []string) -> string {
	arena: vmem.Arena
	allocator := kit_with_arena(&arena)
	defer vmem.arena_destroy(&arena)
	context.allocator = allocator
	context.temp_allocator = allocator
	why := kit_prep_source_in(k, prepared_dir, source_in, headers_in, package_in, root_in, defines, cflags)
	if why == "" do return ""
	// The problem was made in the arena.
	return strings.clone(why, os.heap_allocator())
}

@(private = "file")
kit_prep_source_in :: proc(k: ^Kit_Prep, prepared_dir, source_in: string, headers_in: []string, package_in, root_in: string, defines, cflags: []string) -> string {
	// As the build names them, which is what it looks the preparation up by; what clang read is named by its real path.
	source, headers, package_dir, root := source_in, headers_in, package_in, root_in
	if !path_exists(source) do return fmt.tprintf("there's no %s", source_in)
	started := fmt.tprintf("%s/started", k.work)
	if os.write_entire_file(started, "") != nil do return fmt.tprintf("can't write %s", started)
	source_real, package_real := kit_realpath(source), kit_realpath(package_dir)
	flags := make([dynamic]string)
	append(&flags, ..k.flags[:])
	append(&flags, fmt.tprintf("-iquote%s", package_dir), fmt.tprintf("-I%s", root))
	// What's compiled beside the source, constants' and macros' entries, reads the headers as the program's own C does, which `link`'s
	// defines aren't given to: with one that turns on a one-header library's definitions, they'd be defined twice in the archive.
	read_flags := make([dynamic]string)
	append(&read_flags, ..flags[:])
	append(&read_flags, ..cflags)
	for d in defines do append(&flags, fmt.tprintf("-D%s", d))
	append(&flags, ..cflags)
	includes := []string{fmt.tprintf("-I%s", k.headers)}
	runtime_dirs := []string{k.headers}
	key := lab_ir_prepared_key(source, package_dir, root, defines, cflags)
	work := k.work
	fail :: proc(k: ^Kit_Prep) -> string {return k.problem != "" ? k.problem : "preparation failed"}
	// A header on its own is compiled included in a file, so its `#pragma once` holds against a header that includes it back.
	compiled := source
	if strings.has_suffix(source, ".h") {
		compiled = fmt.tprintf("%s/source.c", work)
		if os.write_entire_file(compiled, transmute([]u8)fmt.tprintf("#include \"%s\"\n", source)) != nil do return fmt.tprintf("can't write %s", compiled)
	}
	object := fmt.tprintf("%s/object.o", work)
	if !kit_compile(k, flags[:], includes, {"-MMD", "-MF", fmt.tprintf("%s/source.d", work)}, {"-c", compiled, "-o", object}) do return fail(k)
	if !kit_archive_add(k, fmt.tprintf("%s/object.a", work), object, "object.o") do return fail(k)
	defined := make(map[string]bool)
	undefined := make(map[string]bool)
	if !kit_symbols(k, object, &defined, &undefined) do return fail(k)
	on_runtime := false
	for d in kit_depfile(fmt.tprintf("%s/source.d", work)) {
		real := kit_resolve(d)
		for r in runtime_dirs do on_runtime ||= strings.has_prefix(real, fmt.tprintf("%s/", r))
	}
	if on_runtime {
		// The runtime's headers differ for a program with tasks, as the generated configuration defines SLOPPY_USES_TASKS. Both are prepared.
		tasks_object := fmt.tprintf("%s/object-tasks.o", work)
		if !kit_compile(k, flags[:], {"-DSLOPPY_USES_TASKS"}, includes, {"-c", compiled, "-o", tasks_object}) do return fail(k)
		if !kit_archive_add(k, fmt.tprintf("%s/object-tasks.a", work), tasks_object, "object-tasks.o") do return fail(k)
		more := make(map[string]bool)
		needs := make(map[string]bool)
		if !kit_symbols(k, tasks_object, &more, &needs) do return fail(k)
		for name in defined do if name not_in more do delete_key(&defined, name)
		for name in needs do undefined[name] = true
	}
	// The headers alone, after what's in scope before them.
	unit := fmt.tprintf("%s/facts.c", work)
	prelude := on_runtime ? KIT_PRELUDE + "#include \"sloppy.h\"\n" : KIT_PRELUDE
	unit_text := strings.builder_make()
	strings.write_string(&unit_text, prelude)
	for h in headers do fmt.sbprintf(&unit_text, "#include \"%s\"\n", h)
	if os.write_entire_file(unit, transmute([]u8)strings.to_string(unit_text)) != nil do return fmt.tprintf("can't write %s", unit)
	bare := fmt.tprintf("%s/bare.c", work)
	if os.write_entire_file(bare, transmute([]u8)prelude) != nil do return fmt.tprintf("can't write %s", bare)
	with_includes := make([dynamic]string)
	append(&with_includes, ..flags[:])
	append(&with_includes, ..includes)
	tu, tu_ok := kit_translation_unit(k, with_includes[:], unit, fmt.tprintf("%s/facts.d", work))
	if !tu_ok do return fail(k)
	deps_set := make(map[string]bool)
	for d in kit_depfile(fmt.tprintf("%s/source.d", work)) do deps_set[kit_resolve(d)] = true
	for d in kit_depfile(fmt.tprintf("%s/facts.d", work)) do deps_set[kit_resolve(d)] = true
	delete_key(&deps_set, source_real)
	if compiled != source do delete_key(&deps_set, compiled)
	delete_key(&deps_set, unit)
	deps := kit_sorted_keys(deps_set)
	wanted := make(map[string]bool)
	for h in headers do wanted[kit_realpath(h)] = true
	for d in deps do if strings.has_suffix(d, ".h") do wanted[d] = true
	Local :: struct {
		kind, path, digest: string,
	}
	local := make([dynamic]Local)
	for d in deps {
		in_runtime := ""
		for r in runtime_dirs do if strings.has_prefix(d, fmt.tprintf("%s/", r)) do in_runtime = r
		if in_runtime != "" {
			// Must match the compiler's own copy, which the build checks.
			append(&local, Local{"runtime", d[len(in_runtime) + 1:], kit_sha(d)})
			delete_key(&wanted, d)
		} else {
			append(&local, Local{"dep", d, kit_sha(d)})
		}
	}
	for h in headers do wanted[kit_realpath(h)] = true
	typedefs, found := kit_functions_in(tu, wanted)
	facts := make([dynamic][]string)
	seen := make(map[string][]string)
	for f in found {
		row, ok := kit_describe(k, f, typedefs, package_real)
		if k.problem != "" do return fail(k)
		// One declared with a typedef of its whole type, `handler on_quit;`, or giving back a function: C knows its types, as it does those of one
		// with no prototype.
		if !ok do row = slice.clone([]string{kit_str(f.node, "name"), fmt.aprintf("%s:%s", kit_shown(f.file_at, package_real), f.line != "" ? f.line : "None"), kit_str(f.node, "storageClass") == "static" ? "static" : kit_true(f.node, "inline") ? "inline" : "extern", "fixed", "?|?", "?"})
		name := row[0]
		if before, known := seen[name]; known {
			same := slice.equal(before[2:], row[2:]) || before[2] == "extern" && row[2] == "extern" && slice.equal(before[3:], row[3:])
			if !same do return fmt.tprintf("%s: conflicting declarations of `%s`", row[1], name)
			continue
		}
		seen[name] = row
		append(&facts, row)
	}
	// The archive must honour the header: its own definitions are compared.
	source_flags := make([dynamic]string)
	append(&source_flags, ..with_includes[:])
	stu, stu_ok := kit_translation_unit(k, source_flags[:], compiled, fmt.tprintf("%s/defs.d", work))
	if !stu_ok do return fail(k)
	only_source := make(map[string]bool)
	only_source[source_real] = true
	stypedefs, sfound := kit_functions_in(stu, only_source)
	for f in sfound {
		inner, _ := kit_get(f.node, "inner")
		has_body := false
		for p in inner.items do has_body ||= kit_str(p, "kind") == "CompoundStmt"
		if !has_body do continue
		row, ok := kit_describe(k, f, stypedefs, package_real)
		name := kit_str(f.node, "name")
		declared, known := seen[name]
		if !known || !ok || declared[2] != "extern" || name not_in defined || declared[len(declared) - 1] == "?" do continue
		want := make([dynamic]string)
		got := make([dynamic]string)
		for t in declared[4:] do append(&want, t[strings.last_index_byte(t, '|') + 1:])
		for t in row[4:] do append(&got, t[strings.last_index_byte(t, '|') + 1:])
		if !slice.equal(want[:], got[:]) {
			return fmt.tprintf("%s: `%s` is defined as %v but %s declares %v", row[1], name, row[4:], declared[1], declared[4:])
		}
	}
	unit_macros, unit_ok := kit_macros(k, with_includes[:], unit)
	if !unit_ok do return fail(k)
	bare_macros, bare_ok := kit_macros(k, with_includes[:], bare)
	if !bare_ok do return fail(k)
	header_macros := make(map[string]bool)
	for m in unit_macros do if m not_in bare_macros do header_macros[m] = true
	// What has no symbol of its own, a `static` function, `inline` or not, gets an entry that calls it, written from the header's own prototype and
	// compiled into the archive. Nothing is made for a macro, or for a function a macro of its name hides, or for a plain `inline` one, whose call
	// may still want a symbol that nothing defines.
	entries := make([dynamic][2]string)
	wrappers := make([dynamic]string)
	for row in facts {
		name, linkage, variadic, result := row[0], row[2], row[3], row[4]
		params := row[5:]
		if linkage != "static" || variadic != "fixed" || len(params) == 1 && params[0] == "?" || name in header_macros do continue
		spelled := make([dynamic]string)
		bad := false
		for t in row[4:] {
			s, _, _ := strings.partition(t, "|")
			bad ||= strings.contains(s, "(") || strings.contains(s, "[")
			append(&spelled, s)
		}
		if bad do continue
		symbol := fmt.tprintf("sloppy_entry_%s_%s", key[:12], name)
		formal := make([dynamic]string)
		actual := make([dynamic]string)
		for t, i in spelled[1:] {
			append(&formal, fmt.tprintf("%s a%d", t, i))
			append(&actual, fmt.tprintf("a%d", i))
		}
		formal_text := len(formal) > 0 ? strings.join(formal[:], ", ") : "void"
		call := fmt.tprintf("%s(%s)", name, strings.join(actual[:], ", "))
		body := result[strings.last_index_byte(result, '|') + 1:] == "void" ? fmt.tprintf("%s;", call) : fmt.tprintf("return %s;", call)
		append(&wrappers, fmt.tprintf("%s %s(%s) {{ %s }}", spelled[0], symbol, formal_text, body))
		append(&entries, [2]string{name, symbol})
	}
	candidates, candidates_ok := kit_constant_names(k, with_includes[:], unit, bare, tu, wanted)
	if !candidates_ok do return fail(k)
	read_includes := make([dynamic]string)
	append(&read_includes, ..read_flags[:])
	append(&read_includes, ..includes)
	const_rows, const_entries, const_source, const_ok := kit_constants(k, read_includes[:], strings.to_string(unit_text), work, key, candidates[:], typedefs)
	if !const_ok do return fail(k)
	if const_source != "" {
		for archive, n in ([]string{"object.a", "object-tasks.a"}) {
			if !path_exists(fmt.tprintf("%s/%s", work, archive)) do continue
			made := fmt.tprintf("%s/constants-%s.o", work, archive)
			extra: []string = n == 1 ? {"-DSLOPPY_USES_TASKS"} : {}
			if !kit_compile(k, read_flags[:], extra, includes, {"-Wno-everything", "-c", const_source, "-o", made}) do return fail(k)
			if !kit_archive_add(k, fmt.tprintf("%s/%s", work, archive), made, "constants.o") do return fail(k)
			more := make(map[string]bool)
			needs := make(map[string]bool)
			if !kit_symbols(k, made, &more, &needs) do return fail(k)
			for name in more do defined[name] = true
			for name in needs do if name not_in defined do undefined[name] = true
		}
	}
	if len(entries) > 0 {
		entries_c := fmt.tprintf("%s/entries.c", work)
		text := strings.concatenate({strings.to_string(unit_text), strings.join(wrappers[:], "\n"), "\n"})
		if os.write_entire_file(entries_c, transmute([]u8)text) != nil do return fmt.tprintf("can't write %s", entries_c)
		for archive, n in ([]string{"object.a", "object-tasks.a"}) {
			if !path_exists(fmt.tprintf("%s/%s", work, archive)) do continue
			made := fmt.tprintf("%s/entries-%s.o", work, archive)
			extra: []string = n == 1 ? {"-DSLOPPY_USES_TASKS"} : {}
			if !kit_compile(k, read_flags[:], extra, includes, {"-c", entries_c, "-o", made}) do return fail(k)
			if !kit_archive_add(k, fmt.tprintf("%s/%s", work, archive), made, "entries.o") do return fail(k)
			more := make(map[string]bool)
			needs := make(map[string]bool)
			if !kit_symbols(k, made, &more, &needs) do return fail(k)
			for name in more do defined[name] = true
			for name in needs do if name not_in defined do undefined[name] = true
		}
	}
	lines := make([dynamic]string)
	append(&lines, LAB_IR_FACTS_FORMAT)
	for row in facts do append(&lines, strings.concatenate({"fn\t", strings.join(row, "\t")}))
	// A constant's row and entry, unless a function of the headers has its name.
	for row, i in const_rows do if row[0] not_in seen {
		append(&lines, strings.concatenate({"fn\t", strings.join(row, "\t")}))
		append(&entries, const_entries[i])
	}
	struct_lines, struct_ok := kit_struct_facts(k, with_includes[:], strings.to_string(unit_text), tu, wanted, package_real)
	if !struct_ok do return fail(k)
	append(&lines, ..struct_lines[:])
	for m in kit_sorted_keys(header_macros) do append(&lines, fmt.tprintf("macro\t%s", m))
	for e in entries do append(&lines, fmt.tprintf("entry\t%s\t%s", e[0], e[1]))
	// What a foreign type's C spelling stands for, as the build resolves it.
	typedef_names := make([dynamic]string)
	for name in typedefs do append(&typedef_names, name)
	slice.sort(typedef_names[:])
	for name in typedef_names {
		text := typedefs[name]
		if strings.contains_any(text, "\t\n") do continue
		append(&lines, fmt.tprintf("typedef\t%s\t%s", name, kit_canonical(k, text, typedefs)))
	}
	// What the system headers they include declare and the C library defines, as `tmpfile` beside a package's own: the program links the C
	// library anyway. As prepare31.py has it.
	_, in_libraries, libs_ok := kit_c_libraries(k)
	if !libs_ok do return fail(k)
	{
		state: Kit_Where
		inner, _ := kit_get(tu, "inner")
		at := 1
		for node in inner.items {
			loc, _ := kit_get(node, "loc")
			kit_walk_locations(loc, &state)
			file_at := state.file != "" ? kit_realpath(state.file) : ""
			line := state.line
			rng, _ := kit_get(node, "range")
			kit_walk_locations(rng, &state)
			node_inner, _ := kit_get(node, "inner")
			defer kit_walk_locations(node_inner, &state)
			name := kit_str(node, "name")
			if kit_str(node, "kind") != "FunctionDecl" || file_at == "" || file_at in wanted || name in seen || name not_in in_libraries do continue
			row, ok := kit_describe(k, Kit_Found{node, file_at, line}, typedefs, package_real)
			if k.problem != "" do return fail(k)
			if !ok || row[2] != "extern" do continue
			seen[name] = row
			inject_at(&lines, at, strings.concatenate({"fn\t", strings.join(row, "\t")}))
			at += 1
			defined[name] = true
		}
	}
	for s in kit_sorted_keys(defined) do append(&lines, fmt.tprintf("export\t%s", s))
	for s in kit_sorted_keys(undefined) do append(&lines, fmt.tprintf("undefined\t%s", s))
	if k.problem != "" do return fail(k)
	if !kit_write(k, fmt.tprintf("%s/facts.txt", work), lines[:]) do return fail(k)
	manifest := make([dynamic]string)
	append(&manifest, LAB_IR_PREPARED_FORMAT, fmt.tprintf("target\t%s", lab_ir_prepared_target()), fmt.tprintf("source\t%s\t%s", source, kit_sha(source)),
	       fmt.tprintf("package\t%s", package_dir), fmt.tprintf("root\t%s", root))
	for d in defines do append(&manifest, fmt.tprintf("define\t%s", d))
	for h in headers do append(&manifest, fmt.tprintf("header\t%s\t%s", h, kit_sha(h)))
	for l in local do append(&manifest, fmt.tprintf("%s\t%s\t%s", l.kind, l.path, l.digest))
	// Every file the headers and the source read, the system's too, for what would be found before it.
	// `-H` says which file included each, for where a quoted `#include` looked first.
	beside := make([dynamic][2]string)
	for run in ([][]string{{"-M", "-MF", fmt.tprintf("%s/all.d", work), compiled}, {"-M", "-MF", fmt.tprintf("%s/facts-all.d", work), unit}}) {
		command := slice.concatenate([][]string{{k.clang}, flags[:], includes, run, {"-H", "-fshow-skipped-includes", "-o", "/dev/null"}})
		said, ok := kit_run(k, command, want_stderr = true)
		if !ok do return fail(k)
		kit_includers(said, &beside)
	}
	read_set := make(map[string]bool)
	for d in kit_depfile(fmt.tprintf("%s/all.d", work)) do read_set[kit_realpath(d)] = true
	for d in kit_depfile(fmt.tprintf("%s/facts-all.d", work)) do read_set[kit_realpath(d)] = true
	delete_key(&read_set, unit)
	if compiled != source do delete_key(&read_set, compiled)
	// A quoted `#include` in the C file looks in its own directory first.
	order := make([dynamic]string)
	append(&order, kit_realpath(filepath.dir(source_real)))
	dirs, dirs_ok := kit_search_dirs(k, with_includes[:])
	if !dirs_ok do return fail(k)
	append(&order, ..dirs[:])
	// Nothing reads them after this. A file's time alone isn't believed twice, as a clock can be ahead: one that holds what it did before this try is whole.
	reads := make([dynamic]string)
	append(&reads, source)
	append(&reads, ..headers)
	for l in local do if l.kind == "dep" do append(&reads, l.path)
	began, _ := kit_changed_at(started)
	for path in reads {
		changed, there := kit_changed_at(path)
		if there && (changed.tv_sec < began.tv_sec || changed.tv_sec == began.tv_sec && changed.tv_nsec < began.tv_nsec) do continue
		if before, known := k.read[path]; known && there && before == kit_sha(path) do continue
		k.saved = strings.clone(path, os.heap_allocator())
	}
	if k.saved != "" {
		for path in reads do if path not_in k.read do k.read[strings.clone(path, os.heap_allocator())] = ""
		return "a file changed while it was prepared"
	}
	for a in kit_absent(kit_sorted_keys(read_set), order[:], beside[:]) do append(&manifest, fmt.tprintf("absent\t%s", a))
	for f in flags do append(&manifest, fmt.tprintf("flag\t%s", f))
	append(&manifest, fmt.tprintf("archive\tobject.a\t%s", kit_sha(fmt.tprintf("%s/object.a", work))), fmt.tprintf("facts\tfacts.txt\t%s", kit_sha(fmt.tprintf("%s/facts.txt", work))))
	if on_runtime do append(&manifest, fmt.tprintf("archive-tasks\tobject-tasks.a\t%s", kit_sha(fmt.tprintf("%s/object-tasks.a", work))))
	if !kit_write(k, fmt.tprintf("%s/manifest.txt", work), manifest[:]) do return fail(k)
	out := fmt.tprintf("%s/out", work)
	if make_directories(out) != nil do return fmt.tprintf("can't make %s", out)
	for name in ([]string{"object.a", "object-tasks.a", "facts.txt", "manifest.txt"}) {
		from := fmt.tprintf("%s/%s", work, name)
		if !path_exists(from) do continue
		if os.rename(from, fmt.tprintf("%s/%s", out, name)) != nil do return fmt.tprintf("can't move %s", from)
	}
	if !kit_publish(k, out, fmt.tprintf("%s/%s", prepared_dir, key)) do return fail(k)
	return ""
}

@(private = "file")
kit_prep_system :: proc(k: ^Kit_Prep, prepared_dir, header: string) -> string {
	arena: vmem.Arena
	allocator := kit_with_arena(&arena)
	defer vmem.arena_destroy(&arena)
	context.allocator = allocator
	context.temp_allocator = allocator
	why := kit_prep_system_in(k, prepared_dir, header)
	if why == "" do return ""
	return strings.clone(why, os.heap_allocator())
}

// The shared C library and math library the link recipe's -lc and -lm are, and every function each defines. For another target, what the
// kit's C library for it defines, as its runtime's libc.functions lists it, which stands for the library in the manifest.
@(private = "file")
kit_c_libraries :: proc(k: ^Kit_Prep) -> (found: [dynamic]string, defined: map[string]bool, ok: bool) {
	if lab_target.triple != "" {
		path := fmt.tprintf("%s/runtime/libc.functions", lab_target.dir)
		text, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			k.problem = fmt.aprintf("can't read %s: %s", path, os.error_string(err))
			return
		}
		append(&found, kit_realpath(path))
		for name in strings.split_lines(string(text), context.temp_allocator) do if name != "" do defined[strings.clone(name)] = true
		return found, defined, true
	}
	// musl's libc.so is the whole of it, and the loader.
	names := lab_host_musl() ? []string{"libc.so"} : []string{"libc.so.6", "libm.so.6"}
	for name in names {
		said := kit_run(k, {k.clang, fmt.tprintf("-print-file-name=%s", name)}) or_return
		path := strings.trim_space(said)
		if !strings.has_prefix(path, "/") {
			k.problem = fmt.aprintf("can't find %s for this clang", name)
			return
		}
		path = kit_realpath(path)
		append(&found, path)
		needed: map[string]bool
		needed.allocator = context.temp_allocator
		if why := kit_elf_symbols(path, true, &defined, &needed); why != "" {
			k.problem = strings.clone(why, os.heap_allocator())
			return
		}
	}
	return found, defined, true
}

@(private = "file")
kit_prep_system_in :: proc(k: ^Kit_Prep, prepared_dir, header: string) -> string {
	fail :: proc(k: ^Kit_Prep) -> string {return k.problem != "" ? k.problem : "preparation failed"}
	if strings.has_prefix(header, "/") || slice.contains(strings.split(header, "/"), "..") do return fmt.tprintf("%s: name a system header as an `#include <...>` would", header)
	key := lab_ir_prepared_key(fmt.tprintf("<%s>", header), "", "", nil)
	work := k.work
	unit := fmt.tprintf("%s/facts.c", work)
	unit_text := fmt.tprintf("%s#include <%s>\n", KIT_PRELUDE, header)
	if os.write_entire_file(unit, transmute([]u8)unit_text) != nil do return fmt.tprintf("can't write %s", unit)
	bare := fmt.tprintf("%s/bare.c", work)
	if os.write_entire_file(bare, transmute([]u8)string(KIT_PRELUDE)) != nil do return fmt.tprintf("can't write %s", bare)
	// After the sysroot's, the compiler's own headers, for `"gooey.h"`.
	flags := slice.concatenate([][]string{k.flags[:], {"-idirafter", k.headers}})
	tu, tu_ok := kit_translation_unit(k, flags, unit, fmt.tprintf("%s/facts.d", work), system = true)
	if !tu_ok do return fail(k)
	deps_set := make(map[string]bool)
	for d in kit_depfile(fmt.tprintf("%s/facts.d", work)) do deps_set[kit_realpath(d)] = true
	delete_key(&deps_set, kit_realpath(unit))
	deps := kit_sorted_keys(deps_set)
	wanted := make(map[string]bool)
	for d in deps do wanted[d] = true
	typedefs, found := kit_functions_in(tu, wanted)
	libraries, in_libraries, libs_ok := kit_c_libraries(k)
	if !libs_ok do return fail(k)
	facts := make([dynamic][]string)
	seen := make(map[string]bool)
	for f in found {
		row, ok := kit_describe(k, f, typedefs, "/")
		if !ok || row[0] in seen do continue
		seen[row[0]] = true
		append(&facts, row)
	}
	unit_macros, unit_ok := kit_macros(k, flags, unit)
	if !unit_ok do return fail(k)
	bare_macros, bare_ok := kit_macros(k, flags, bare)
	if !bare_ok do return fail(k)
	header_macros := make(map[string]bool)
	for m in unit_macros do if m not_in bare_macros do header_macros[m] = true
	lines := make([dynamic]string)
	append(&lines, LAB_IR_FACTS_FORMAT)
	for row in facts do append(&lines, strings.concatenate({"fn\t", strings.join(row, "\t")}))
	struct_lines, struct_ok := kit_struct_facts(k, flags, unit_text, tu, wanted, "/")
	if !struct_ok do return fail(k)
	append(&lines, ..struct_lines[:])
	for m in kit_sorted_keys(header_macros) do append(&lines, fmt.tprintf("macro\t%s", m))
	typedef_names := make([dynamic]string)
	for name in typedefs do append(&typedef_names, name)
	slice.sort(typedef_names[:])
	for name in typedef_names {
		text := typedefs[name]
		if strings.contains_any(text, "\t\n") do continue
		append(&lines, fmt.tprintf("typedef\t%s\t%s", name, kit_canonical(k, text, typedefs)))
	}
	// What the compiler's own header declares, the kit's library of that name defines, and a program that uses it links.
	_, own := lab_ir_embedded_header(header)
	for row in facts do if row[2] == "extern" && (own || row[0] in in_libraries) do append(&lines, fmt.tprintf("export\t%s", row[0]))
	if k.problem != "" do return fail(k)
	if !kit_write(k, fmt.tprintf("%s/facts.txt", work), lines[:]) do return fail(k)
	manifest := make([dynamic]string)
	append(&manifest, LAB_IR_PREPARED_FORMAT, fmt.tprintf("target\t%s", lab_ir_prepared_target()), fmt.tprintf("system\t%s", header))
	for d in deps do append(&manifest, fmt.tprintf("dep\t%s\t%s", d, kit_sha(d)))
	for lib in libraries do append(&manifest, fmt.tprintf("library\t%s\t%s", lib, kit_sha(lib)))
	dirs, dirs_ok := kit_search_dirs(k, flags)
	if !dirs_ok do return fail(k)
	beside := make([dynamic][2]string)
	said, said_ok := kit_run(k, slice.concatenate([][]string{{k.clang}, flags, {"-E", "-H", "-fshow-skipped-includes", unit, "-o", "/dev/null"}}), want_stderr = true)
	if !said_ok do return fail(k)
	kit_includers(said, &beside)
	for a in kit_absent(deps, dirs[:], beside[:]) do append(&manifest, fmt.tprintf("absent\t%s", a))
	// The compiler's headers aren't one of the flags: a `dep` says which of them were read.
	for f in k.flags do append(&manifest, fmt.tprintf("flag\t%s", f))
	append(&manifest, fmt.tprintf("facts\tfacts.txt\t%s", kit_sha(fmt.tprintf("%s/facts.txt", work))))
	if !kit_write(k, fmt.tprintf("%s/manifest.txt", work), manifest[:]) do return fail(k)
	out := fmt.tprintf("%s/out", work)
	if make_directories(out) != nil do return fmt.tprintf("can't make %s", out)
	for name in ([]string{"facts.txt", "manifest.txt"}) {
		from := fmt.tprintf("%s/%s", work, name)
		if os.rename(from, fmt.tprintf("%s/%s", out, name)) != nil do return fmt.tprintf("can't move %s", from)
	}
	if !kit_publish(k, out, fmt.tprintf("%s/%s", prepared_dir, key)) do return fail(k)
	return ""
}

// The headers a preparation was made with, from its manifest, so another program's build that links the same C adds its own to them rather than
// taking them away: a helper several programs link is prepared with every header any of them declares from it.
kit_prepared_headers :: proc(dir: string) -> []string {
	text, err := os.read_entire_file(fmt.tprintf("%s/manifest.txt", dir), context.temp_allocator)
	if err != nil do return nil
	found := make([dynamic]string)
	for line in strings.split_lines(string(text), context.temp_allocator) {
		if !strings.has_prefix(line, "header\t") do continue
		fields := strings.split(line, "\t", context.temp_allocator)
		if len(fields) == 3 do append(&found, strings.clone(fields[1]))
	}
	return found[:]
}

// One preparation at a time for a link, whichever build asks for it. What's prepared already is used by this build, whose link reads it by where it is, so
// it's held until this process ends: see hold_cache_dir.
kit_hold_preparation :: proc(prepared, key: string) -> posix.FD {
	if prepared == "" do return -1
	_ = make_directories(prepared)
	held := hold_exclusively(fmt.tprintf("%s/.%s.lock", prepared, key))
	if kept := fmt.tprintf("%s/%s", prepared, key); path_is_dir(kept) do _ = hold_cache_dir(kept)
	return held
}

// A build with the kit prepares what it links of a package's C itself: a link of the package's `link "x.c"`, with each of the package's headers that
// goes with it, when it isn't prepared yet, or what was prepared is stale, or lacks a header this package declares from. Gives the preparation as
// lab_ir_prepared does, or why there's none.
kit_prepare_link :: proc(runtime: string, pkg: ^Package, l: Link_Decl, dir, root: string, declared: []string, kit: ^Lab_Kit) -> (p: Lab_IR_Prepared, why: string) {
	links := 0
	for other in pkg.ast.links do if (strings.has_suffix(other.path, ".c") || strings.has_suffix(other.path, ".h")) && !strings.has_prefix(other.path, "pkg:") do links += 1
	source, _ := filepath.clean(tprintf("%s/%s", dir, l.path), context.allocator)
	if whole, abs_err := absolute_path(source); abs_err == nil do source = whole
	named := make([dynamic]string)
	for h in declared do if path_exists(h) && kit_belongs(source, h, links) do append(&named, h)
	prepared := lab_ir_prepared_root(runtime)
	cflags := lab_ir_package_cflags(pkg)
	key := lab_ir_prepared_key(source, dir, root, l.defines, cflags)
	held := kit_hold_preparation(prepared, key)
	defer let_go(held)
	p, why = lab_ir_prepared(runtime, pkg, l, dir, root, declared, kit = kit)
	had := kit_prepared_headers(fmt.tprintf("%s/%s", prepared, key))
	missing := false
	for h in named do missing ||= !slice.contains(had, h)
	if why == "" && !missing do return
	// What another program that links it declared from is kept, while it's there.
	headers := make([dynamic]string)
	for h in had do if path_exists(h) do append(&headers, h)
	for h in named do if !slice.contains(headers[:], h) do append(&headers, h)
	if !path_exists(source) do return p, lab_ir_import_error(pkg, l.pos, l.path, "there's no such file to link")
	if problem := kit_prepare_source(prepared, source, headers[:], dir, root, l.defines, cflags); problem != "" {
		return p, lab_ir_import_error(pkg, l.pos, l.path, tprintf("can't prepare it: %s", problem))
	}
	return lab_ir_prepared(runtime, pkg, l, dir, root, declared, kit = kit)
}

// A header of the package's own that goes with none of its links, prepared on its own for the `static` functions and structs in it, or a system
// header, prepared for this machine. Gives whether it was made or was there; why not, if it couldn't be.
kit_prepare_header :: proc(runtime: string, pkg: ^Package, header, whole, dir, root: string, system: bool) -> string {
	prepared := lab_ir_prepared_root(runtime)
	cflags := system ? nil : lab_ir_package_cflags(pkg)
	key := system ? lab_ir_prepared_key(tprintf("<%s>", header), "", "", nil) : lab_ir_prepared_key(whole, dir, root, nil, cflags)
	held := kit_hold_preparation(prepared, key)
	defer let_go(held)
	if path_exists(fmt.tprintf("%s/%s/manifest.txt", prepared, key)) {
		at: Pos
		_, why := lab_ir_prepared(runtime, pkg, Link_Decl{path = header, pos = at}, dir, root, system ? nil : []string{whole}, system)
		if why == "" do return ""
	}
	problem := system ? kit_prepare_system(prepared, header) : kit_prepare_source(prepared, whole, {whole}, dir, root, nil, cflags)
	if problem != "" {
		at: Pos
		for d in pkg.ast.fns do if d.is_extern && d.c_header == header do at = d.pos
		return lab_ir_import_error(pkg, at, header, tprintf("can't prepare it: %s", problem))
	}
	return ""
}

// A function-like macro the program declares, `fn shout(a: int): int` for `#define shout(a) ...`, has no symbol to call.
// A build calls an entry of the program's own that does: a C function with the parameters and result the declaration
// gives, `int64_t sloppy_macro_0_shout(int64_t a0) { return shout(a0); }`, after the headers its preparation read, compiled as preparation
// compiles a package's C (LAB_IR_PREPARED_FLAGS, a sanitizer's, the package's directory, root and defines, and `-g` for `-g`) into an archive
// for the program. A `checked` block's has the checks for it before it, whose words are what's said when it's
// refused. The archive is in a directory of the cache's `macros`, named for a hash of all it's made from: the entries' text, each
// preparation's manifest, which names every file its headers read, and the flags. Which clang made it is written beside it, in `clang`:
// where there's a clang, another one makes it again, and where there's none, what's there is used, as a package's prepared C is. A build
// whose macros haven't changed runs no C compiler, and needs none. One that declares no macro makes nothing here. Preparation itself doesn't
// change: it reads the headers alone, for every program. The archive is written here (kit_archive), so it takes clang and no ar.
//
// The entry is a call, even in a release build, whose LLVM writer inlines from the runtime's bitcode alone.
kit_macro_entries :: proc(macros: []Lab_IR_Macro, prepared: []Lab_IR_Prepared, names: ^map[^Fn_Decl]string) -> (made: Lab_IR_Prepared, why: string) {
	Unit :: struct {
		p:       ^Lab_IR_Prepared,
		flags:   [dynamic]string,
		text:    strings.Builder,
		entries: [dynamic]string, // the symbols of its entries, for the archive's symbol table
	}
	units := make([dynamic]Unit, context.temp_allocator)
	runtime := false
	results := make([]string, len(macros), context.temp_allocator) // what each entry returns, in C, for what's said when its check fails
	for m, i in macros {
		d := m.decl
		sig := d.c_sig
		name := d.c_name != "" ? d.c_name : d.name
		at := -1
		for u, j in units do if u.p.dir == m.prepared do at = j
		if at < 0 {
			p: ^Lab_IR_Prepared
			for &q in prepared do if q.dir == m.prepared do p = &q
			if p == nil do return made, lab_ir_import_error(m.pkg, d.pos, name, "its preparation went missing")
			u := Unit{p = p, flags = make([dynamic]string, context.temp_allocator), text = strings.builder_make(context.temp_allocator),
			          entries = make([dynamic]string, context.temp_allocator)}
			// Not with `link`'s defines, which the program's own C isn't given either: see kit_prep_source_in.
			if !p.system do append(&u.flags, fmt.tprintf("-iquote%s", p.package_dir), fmt.tprintf("-I%s", p.root))
			strings.write_string(&u.text, KIT_PRELUDE)
			if p.runtime do strings.write_string(&u.text, "#include \"sloppy.h\"\n")
			// A system header's is the name the block gives, wherever the sysroot has it.
			if p.system do fmt.sbprintf(&u.text, "#include <%s>\n", p.source)
			else do for h in p.headers do fmt.sbprintf(&u.text, "#include \"%s\"\n", h)
			runtime ||= p.runtime
			append(&units, u)
			at = len(units) - 1
		}
		u := &units[at]
		symbol := fmt.aprintf("sloppy_macro_%d_%s", i, name)
		names[d] = symbol
		append(&u.entries, symbol)
		result, _ := lab_ir_macro_spelling(sig.ret_resolved, sig.ret_c_type, u.p.typedefs, true)
		struct_back := c_struct_of(sig.ret_resolved)
		if struct_back != nil do result = struct_back.c_name
		if sig.whole do result = "struct SlString *"
		results[i] = result
		formal := make([dynamic]string, context.temp_allocator)
		actual := make([dynamic]string, context.temp_allocator)
		for x, n in sig.params {
			spelled, by_address, _ := lab_ir_entry_param(x, u.p.typedefs, sig.checked)
			append(&formal, fmt.tprintf("%s sl_a%d", spelled, n))
			append(&actual, fmt.tprintf("%ssl_a%d", by_address ? "*" : "", n))
		}
		line := extern_check_line(m.pkg, d.pos)
		call := fmt.tprintf("%s(%s)", name, strings.join(actual[:], ", ", context.temp_allocator))
		if sig.is_const {
			// A constant, converted to what's declared; and in a checked block, its type held to that.
			call = fmt.tprintf("(%s)", name)
			if sig.checked {
				returns := make([dynamic]string, context.temp_allocator)
				append(&returns, result)
				if result == "const char *" do append(&returns, "char *")
				extern_const_check(&u.text, line, i, name, sig.header, returns[:])
			}
		} else if sig.checked && !m.agreed {
			// Each argument held to taking what's passed with nothing lost, and the result to being what's declared.
			takes := make([dynamic]string, context.temp_allocator)
			append(&takes, ..formal[:])
			append(&takes, "void *sl_freed")
			returns := make([dynamic]string, context.temp_allocator)
			append(&returns, result)
			if strings.has_suffix(result, "*") && !strings.has_prefix(result, "const ") do append(&returns, fmt.tprintf("const %s", result))
			if result == "const char *" do append(&returns, "char *")
			check := strings.builder_make(context.temp_allocator)
			returned := strings.builder_make(context.temp_allocator)
			takes_text := strings.join(takes[:], ", ", context.temp_allocator)
			extern_call_check(&check, line, i, takes_text, call, nil)
			extern_returns_check(&returned, line, i, takes_text, call, name, sig.header, returns[:])
			fmt.sbprintf(&u.text, "#pragma GCC diagnostic push\n%s#pragma GCC diagnostic ignored \"-Wpointer-sign\"\n%s%s%s#pragma GCC diagnostic pop\n",
			             STRICT_CALL, strings.to_string(check), QUIET_CALL, strings.to_string(returned))
		}
		if struct_back != nil {
			// Into the room it's given, by `memcpy`, as C won't assign a struct that has a `const` member.
			inject_at(&formal, 0, fmt.tprintf("%s *sl_back", result))
			fmt.sbprintf(&u.text, "%s%s *%s(%s) {{ %s sl_got = %s; return __builtin_memcpy(sl_back, &sl_got, sizeof sl_got); }}\n", line, result, symbol, strings.join(formal[:], ", ", context.temp_allocator), result, call)
			continue
		}
		formal_text := len(formal) > 0 ? strings.join(formal[:], ", ", context.temp_allocator) : "void"
		fmt.sbprintf(&u.text, "%s%s %s(%s) {{ %s%s; }}\n", line, result, symbol, formal_text, result == "void" ? "" : "return ", call)
	}
	base := cache_dir(context.temp_allocator)
	if base == "" do return made, lab_ir_import_error(macros[0].pkg, macros[0].decl.pos, macros[0].decl.name, "is a macro, which is called through an entry kept in the cache, and there's no cache directory: set HOME or XDG_CACHE_HOME")
	dir := fmt.tprintf("%s/macros", base)
	flags := make([dynamic]string, context.temp_allocator)
	append(&flags, ..LAB_IR_PREPARED_FLAGS)
	append(&flags, ..lab_ir_prepared_sanitized())
	append(&flags, ..lab_ir_cc_flags())
	if ir_only_symbols do append(&flags, "-g")
	// Named for what's compiled and how, and not for which clang: an archive that's there is used on a machine with no C compiler, as a package's
	// prepared C is. Which clang made it is written beside it, and where there is a clang, another one makes it again.
	digest := strings.builder_make(context.temp_allocator)
	strings.write_string(&digest, "sloppy-macros 2\x00")
	for f in flags do fmt.sbprintf(&digest, "%s\x00", f)
	for u in units {
		fmt.sbprintf(&digest, "\x01%s\x00", u.p.manifest)
		for f in u.flags do fmt.sbprintf(&digest, "%s\x00", f)
		fmt.sbprintf(&digest, "%s\x00", strings.to_string(u.text))
	}
	key := sha256_hex(transmute([]u8)strings.to_string(digest))[:24]
	kept := fmt.tprintf("%s/%s", dir, key)
	_ = hold_cache_dir(kept) // the link reads it there
	archive := fmt.aprintf("%s/object.a", kept)
	tasks := runtime ? fmt.aprintf("%s/object-tasks.a", kept) : ""
	made_by := fmt.tprintf("%s/clang", kept)
	made = Lab_IR_Prepared{source = "macros", archive = archive, archive_tasks = tasks, manifest = strings.clone(key), runtime = runtime}
	clang, no_clang := kit_clang()
	which := ""
	if clang != "" {
		stat: posix.stat_t
		_ = posix.stat(strings.clone_to_cstring(clang, context.temp_allocator), &stat)
		which = fmt.tprintf("%s\n%d\n%d.%d\n", clang, stat.st_size, stat.st_mtim.tv_sec, stat.st_mtim.tv_nsec)
	}
	if path_exists(archive) && (tasks == "" || path_exists(tasks)) {
		recorded, _ := os.read_entire_file(made_by, context.temp_allocator)
		if clang == "" || string(recorded) == which do return made, ""
	}
	if clang == "" {
		return made, lab_ir_import_error(macros[0].pkg, macros[0].decl.pos, macros[0].decl.name, fmt.tprintf("can't prepare it: it's a C macro, which a build with `--backend` calls through an entry it compiles with clang, once, and %s", no_clang))
	}
	held := kit_hold_preparation(fmt.tprintf("%s/made", dir), key)
	defer let_go(held)
	k, begun := kit_prep_begin(fmt.tprintf("%s/made", dir))
	defer kit_prep_end(&k)
	if begun != "" do return made, lab_ir_import_error(macros[0].pkg, macros[0].decl.pos, macros[0].decl.name, fmt.tprintf("can't compile the program's macro entries: %s", begun))
	if ir_only_symbols do append(&k.flags, "-g")
	for variant, n in ([]string{archive, tasks}) {
		if variant == "" do continue
		members := make([dynamic]Kit_Archive_Member, context.temp_allocator)
		for u, j in units {
			// Beside what's made of it, not in the temporary directory: a sanitizer's report and `-g` name the source, so the same entries make the
			// same archive. Another build of the same entries waits for this one, above.
			source := fmt.tprintf("%s/macros-%d.c", kept, j)
			if os.write_entire_file(source, transmute([]u8)strings.to_string(u.text)) != nil do return made, fmt.aprintf("can't write %s", source)
			defer os.remove(source)
			object := fmt.tprintf("%s/macros-%d-%d.o", k.work, j, n)
			extra: []string = n == 1 && u.p.runtime ? {"-DSLOPPY_USES_TASKS"} : {}
			// Run here rather than by kit_compile, which keeps only the first lines of what clang says: each declaration that's wrong is said.
			command := slice.concatenate([][]string{{k.clang}, k.flags[:], u.flags[:], extra, {fmt.tprintf("-I%s", k.headers), "-c", source, "-o", object}}, context.temp_allocator)
			run := run_child(command, capture = true)
			if run.cant_start != "" do return made, lab_ir_import_error(macros[0].pkg, macros[0].decl.pos, macros[0].decl.name, fmt.tprintf("can't compile the program's macro entries: can't run %s: %s", k.clang, run.cant_start))
			if run.code != 0 {
				// The declaration is wrong for every backend.
				said := strings.trim_space(string(run.stderr))
				if kit_macro_said(macros, results, said) do return made, LAB_IR_REPORTED
				lines := strings.split_lines(said, context.temp_allocator)
				if len(lines) > 12 do said = strings.join(lines[:12], "\n", context.temp_allocator)
				return made, fmt.aprintf("%sthe C compiler refuses the program's call of a C macro:\n%s", LAB_IR_WRONG, said)
			}
			bytes, read_err := os.read_entire_file(object, context.temp_allocator)
			if read_err != nil do return made, fmt.aprintf("can't read %s: %s", object, os.error_string(read_err))
			symbols := make([dynamic]string, context.temp_allocator)
			for m in u.entries do append(&symbols, m)
			append(&members, Kit_Archive_Member{name = fmt.tprintf("m%d.o", j), bytes = bytes, symbols = symbols[:]})
		}
		unfinished := fmt.tprintf("%s/%s", k.work, filepath.base(variant))
		if err := os.write_entire_file(unfinished, kit_archive(members[:])); err != nil do return made, fmt.aprintf("can't write %s: %s", unfinished, os.error_string(err))
		if err := os.rename(unfinished, variant); err != nil do return made, fmt.aprintf("can't rename %s to %s: %s", unfinished, variant, os.error_string(err))
	}
	if err := os.write_entire_file(made_by, transmute([]u8)which); err != nil do return made, fmt.aprintf("can't write %s: %s", made_by, os.error_string(err))
	return made, ""
}

Kit_Archive_Member :: struct {
	name:    string, // at most 15 bytes
	bytes:   []u8,
	symbols: []string, // what it defines that a link looks for in it
}

// A static archive as `ar rcsD` writes one: GNU's format, with a symbol table first, and no dates, owners or modes, so a build needs no ar.
kit_archive :: proc(members: []Kit_Archive_Member) -> []u8 {
	header :: proc(out: ^strings.Builder, name: string, mode: string, size: int) {
		fmt.sbprintf(out, "%-16s%-12s%-6s%-6s%-8s%-10d`\n", name, "0", "0", "0", mode, size)
	}
	names := strings.builder_make(context.temp_allocator)
	count := 0
	for m in members do for symbol in m.symbols {
		strings.write_string(&names, symbol)
		strings.write_byte(&names, 0)
		count += 1
	}
	table := 4 + 4 * count + strings.builder_len(names)
	table += table % 2
	offsets := make([dynamic]int, context.temp_allocator)
	at := 8 + 60 + table
	for m in members {
		append(&offsets, at)
		at += 60 + len(m.bytes) + len(m.bytes) % 2
	}
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, "!<arch>\n")
	header(&out, "/", "0", table)
	be32 :: proc(out: ^strings.Builder, n: int) {
		for shift := 24; shift >= 0; shift -= 8 do strings.write_byte(out, u8(n >> uint(shift)))
	}
	be32(&out, count)
	for m, i in members do for _ in m.symbols do be32(&out, offsets[i])
	strings.write_string(&out, strings.to_string(names))
	if (4 + 4 * count + strings.builder_len(names)) % 2 == 1 do strings.write_byte(&out, 0)
	for m in members {
		header(&out, fmt.tprintf("%s/", m.name), "644", len(m.bytes))
		strings.write_bytes(&out, m.bytes)
		if len(m.bytes) % 2 == 1 do strings.write_byte(&out, '\n')
	}
	return out.buf[:]
}

// What's wrong with the declarations of macros whose entries didn't compile, said at each declaration in the compiler's own words, from what
// the C compiler said at the line the entry has: see extern_returns_check, whose `_Generic` names what the macro gives back. False when
// nothing it said is at a declaration's line, and then its own words are shown.
@(private = "file")
kit_macro_said :: proc(macros: []Lab_IR_Macro, results: []string, said: string) -> bool {
	reported := make([]bool, len(macros), context.temp_allocator)
	any := false
	for text in strings.split_lines(said, context.temp_allocator) {
		at := strings.index(text, ": error: ")
		if at < 0 do continue
		place := text[:at]
		message := text[at + len(": error: "):]
		// `path:line:col`
		parts := strings.split(place, ":", context.temp_allocator)
		if len(parts) < 3 do continue
		line, ok := strconv.parse_int(parts[len(parts) - 2])
		if !ok do continue
		path := strings.join(parts[:len(parts) - 2], ":", context.temp_allocator)
		for m, i in macros {
			d := m.decl
			if reported[i] || int(d.pos.line) != line || filepath.base(path) != filepath.base(m.pkg.file.path) do continue
			name := d.c_name != "" ? d.c_name : d.name
			sig := d.c_sig
			header := filepath.base(sig.header)
			// What the macro gives back, as the `_Generic` that compares it names it: `'sl_extern_returned' (aka 'int')`.
			returned := ""
			if strings.contains(message, "sl_extern_returned") {
				if k := strings.index(message, "(aka '"); k >= 0 {
					rest := message[k + len("(aka '"):]
					if e := strings.index_byte(rest, '\''); e >= 0 do returned = rest[:e]
				}
				if returned == "" do continue
				// A result declared as nothing is asked about as a pointer to one.
				if results[i] == "void" do returned = strings.trim_space(strings.trim_suffix(strings.trim_space(returned), "*"))
			} else if strings.contains(message, "static assertion failed") {
				continue
			}
			reported[i], any = true, true
			end := d.pos.offset + len(d.name)
			if returned != "" {
				ret_at, ret_end := d.pos, end
				if d.ret != nil do ret_at, ret_end = d.ret.pos, d.ret.end
				if results[i] == "void" {
					report(m.pkg.file, ret_at, ret_end, fmt.tprintf("`%s` is a macro in %s that gives `%s`, and this declares no result", name, header, returned),
					       lab_ir_macro_result_help(returned))
				} else {
					written := lab_ir_type_written(m.pkg, d.ret, results[i])
					report(m.pkg.file, ret_at, ret_end, fmt.tprintf("`%s` is a macro in %s that gives `%s`, and this declares `%s`, which is `%s` in C", name, header, returned, written, results[i]),
					       strings.contains(returned, "struct SlString *") ? lab_ir_macro_result_help(returned) : lab_ir_write_help({returned, returned}))
				}
			} else {
				report(m.pkg.file, d.pos, end, fmt.tprintf("`%s` is a macro in %s, and what it expands to doesn't take what this declares", name, header),
				       "A macro has no types to compare: declare the C types its expansion takes and gives, as `cint` for an `int`.")
			}
		}
	}
	return any
}

// What to write for what a macro gives in a `checked` block: the type that's C's, or what one is where there's none to name.
lab_ir_macro_result_help :: proc(returned: string) -> string {
	if strings.contains(returned, "struct SlString *") do return "Call it from a `static inline` function, in a header of your own, and declare that one. A macro has no types, so it can't return an `SlString *`."
	if written := lab_ir_type_for({returned, returned}); written != "" do return fmt.tprintf("In a `checked` block what C gives back is declared: write `: %s`, C's `%s`.", written, returned)
	return fmt.tprintf("In a `checked` block what C gives back is declared: declare a result that's C's `%s`.", returned)
}
