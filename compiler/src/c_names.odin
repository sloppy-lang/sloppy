package sloppy

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

// The C names an `extern` can't give, because the compiler keeps them for itself: the forms of name a program's own symbols and locals have, and
// what the runtime's headers declare. C has one space of names for functions, variables, types and macros, so a C function of the same name as
// one of the runtime's is never reached from a program. Each one is refused at the declaration.

// Kept for locals, parameters and types: each `sl_`, a prefix and a number and nothing more, as `sl_t12`, `sl_a0` and `sl_T12`. The `sl_` is so
// they never meet a C library's own, as `u32`, `p256` or `T1`: no C name but `sl_` and one of these and a number is refused.
GENERATED_NUMBERED :: []string{"sl_a", "sl_b", "sl_c", "sl_e", "sl_h", "sl_i", "sl_it", "sl_m", "sl_n", "sl_o", "sl_p", "sl_r", "sl_s", "sl_t", "sl_u", "sl_v", "sl_T", "sl_D", "sl_E", "sl_Box", "sl_Held"}

// And for functions and data: a prefix, a number and maybe more, as `fn_12_f_main` and `show_12`, or a prefix and another
// of them, as `lambda_fn_12_f_main_3`.
GENERATED_GLOBALS :: []string{
	"Env_", "env_", "fn_", "let_", "start_let_", "thunk_", "test_", "lambda_", "closure_", "closure_obj_", "rel_", "ret_", "lit_", "drop_", "match_",
	"if_", "list_new_", "list_push_", "list_copy_", "show_", "shv_", "eq_", "hash_", "cmp_", "cmp_v", "conv_", "const_", "declit_", "items_", "unit_",
	"share_", "trace_", "trv_", "clone_", "cut_", "cut_at_", "dyn_", "vt_", "record_", "blocking_", "table_find_", "table_put_", "table_new_", "table_index_",
	"table_copy_", "table_take_", "table_hash_", "table_khash_", "khash_", "table_fill_", "table_index_new_", "table_index_free_", "table_turn_", "table_long_",
	"table_runs_", "table_full_", "table_rekey_", "table_kfind_", "table_miss_", "unasked_", "sl_extern_check_", "sl_extern_call_", "sl_extern_signs_", "sl_extern_returns_", "sl_extern_field_",
	"sl_extern_whole_", "SlBlockingCall", "SlDecLit",
}

// And the names kept that have no number in them.
GENERATED_NAMES :: []string{
	"main", "out", "env", "self", "sl_where", "sl_freed", "sl_start_lets", "sl_test_chosen", "sl_test_tagged", "sl_test_source", "sl_snapshot_checked",
	"sl_gdb_script", "SL_LIBRARY_ENDS", "frames_for_core", "frames_for_core_offered", "sl_absent", "sl_answer_text", "sl_asked", "SlAsked", "sl_at",
	"sl_bpf", "sl_bpf_program", "sl_broker_answer", "sl_counters_test_ended", "sl_cycles_start", "sl_cycle_types", "sl_extern_returned",
	"sl_extern_said", "SlFixture", "sl_locals", "SL_LIMITED_ARCH", "SL_LIMITED_CTIME", "SL_LIMITED_MTIME", "SL_LIMITED_RACY_NS", "sl_main_named", "sl_new_block", "SLOPPY_USES_NOTIFY", "SLOPPY_USES_TASKS", "sl_repeated",
	"sl_repeats", "sl_root", "sl_rules_limited", "sl_run_fixture_runtime", "sl_said_page", "sl_shares_start", "sl_share_count", "sl_share_types", "sl_shown",
	"sl_shown_depth", "SL_SQLITE_DECIMAL", "sl_tag_skipped", "sl_test_failed", "sl_write_all",
}

// And the families of names a test build has, each a prefix and anything after it, so one more of a family is already its own. A name the
// runtime's headers declare isn't one of these, as `sl_any_called_as`: a block of its header can still declare it.
GENERATED_FAMILIES :: []string{
	"sl_cover_", "sl_embed_", "sl_fixture_", "sl_fixtures_", "sl_host_", "sl_js_", "sl_limited_", "sl_machine_", "sl_repeat_", "sl_skip_",
	"sl_step_", "sl_timed_",
}

// Where a table that's worked out once and read for as long as the compiler runs is kept. The server and the watcher free what each request
// made, so there it's the heap, which they don't. As WebAssembly there's no heap to ask, and a run frees nothing, so it's the run's own
// memory: asking the heap there stops the compiler where it stands, which is what a page's Run met for any program with C behind it.
lasting_allocator :: proc() -> runtime.Allocator {
	when ODIN_OS == .WASI {
		return context.allocator
	} else {
		return runtime.heap_allocator()
	}
}

// What the runtime's C files that aren't in every program declare, as a test build's snapshots and `test.any`: they're no
// header a block could name, so each of their names is kept as `out` is.
pasted_c_names :: proc() -> map[string]bool {
	@(static) names: map[string]bool
	@(static) made: bool
	if made do return names
	names = make(map[string]bool, allocator = lasting_allocator())
	for text in ([]string{COUNTERS_C, SNAPSHOT_C, ANY_C, CUT_C}) do declared_in_c(text, &names)
	for name in runtime_c_names() do delete_key(&names, name)
	made = true
	return names
}

// Whether the compiler could call something of its own `name`.
is_generated_c_name :: proc(name: string) -> bool {
	for each in GENERATED_NAMES do if name == each do return true
	for each in GENERATED_FAMILIES do if strings.has_prefix(name, each) && !(name in runtime_c_names()) do return true
	if name in pasted_c_names() do return true
	digits :: proc(text: string) -> int {
		n := 0
		for n < len(text) && text[n] >= '0' && text[n] <= '9' do n += 1
		return n
	}
	for prefix in GENERATED_NUMBERED do if strings.has_prefix(name, prefix) && len(name) > len(prefix) && digits(name[len(prefix):]) == len(name) - len(prefix) do return true
	rest := name
	for {
		longest := ""
		for prefix in GENERATED_GLOBALS {
			if !strings.has_prefix(rest, prefix) do continue
			if digits(rest[len(prefix):]) > 0 do return true
			if len(prefix) > len(longest) do longest = prefix
		}
		if longest == "" do return false
		rest = rest[len(longest):]
	}
}

// Every name a runtime header declares where a program's C sees it: its functions, variables, types, a struct's, a union's or an enum's tag,
// an enum's values, and its macros. Worked out once from the headers built into the compiler, so it's always what they say.
runtime_c_names :: proc() -> map[string]bool {
	@(static) names: map[string]bool
	@(static) made: bool
	if made do return names
	names = make(map[string]bool, allocator = lasting_allocator())
	for header in ([]string{RUNTIME_H, TASKS_LIB.h, UNICODE_LIB.h, RUNTIME_DECIMAL_H, RUNTIME_DB_H, RUNTIME_PG_H, RUNTIME_SQLITE_H, RUNTIME_VECTOR_H, COUNTERS_H}) {
		declared_in_c(header, &names)
	}
	made = true
	return names
}

// Which of the runtime's headers declares `name`, for the help that says where to declare it.
runtime_header_of :: proc(name: string) -> string {
	texts := []string{RUNTIME_H, TASKS_LIB.h, UNICODE_LIB.h, RUNTIME_DECIMAL_H, RUNTIME_DB_H, RUNTIME_PG_H, RUNTIME_SQLITE_H, RUNTIME_VECTOR_H, COUNTERS_H}
	headers := RUNTIME_HEADERS
	for text, i in texts {
		names := make(map[string]bool, context.temp_allocator)
		declared_in_c(text, &names)
		if name in names do return headers[i]
	}
	return "sloppy.h"
}

// What C declares at the top of `text`, added to `names`. It reads C as tokens and doesn't expand macros, which is enough for a header: a
// name followed by `(` outside any brackets is a function or a macro called there, one followed by `;`, `=`, `,` or `[` is a variable or a
// typedef, `(*name)` is a pointer to a function, one after `struct`, `union` or `enum` and before `{` is a tag, and in an enum's braces each
// value is one. `#define`'s is a macro. Every `#if`'s branches are read but `#ifdef X_INTERNAL`'s, as http.h's, which is for its library's own
// C, which defines `X_INTERNAL` before it includes the header; a program's never does. What's in an initializer, as `PTHREAD_ONCE_INIT` after
// `=`, is only used there, and an `__attribute__((...))` or an `__asm__(...)` after a name is passed over to what follows it. Keywords and
// names starting `__`, as `__attribute__`, aren't counted.
declared_in_c :: proc(text: string, names: ^map[string]bool) {
	is_start :: proc(ch: u8) -> bool {return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')}
	is_part :: proc(ch: u8) -> bool {return is_start(ch) || (ch >= '0' && ch <= '9')}
	add :: proc(names: ^map[string]bool, name: string) {
		if strings.has_prefix(name, "__") do return
		for keyword in C_KEYWORDS do if name == keyword do return
		names[name] = true
	}
	braces, parens := 0, 0
	enum_depth := -1 // the depth of the braces of the enum being read, if one is
	tag_next := false // the last word was `struct`, `union` or `enum`
	enum_next := false // and it was `enum`
	last := u8(';') // the last thing that wasn't a space or a name
	before := u8(';') // and the one before it
	initializing := false // after a top-level `=`, until the `,` or `;` that ends what it gives
	line_start := true
	i := 0
	for i < len(text) {
		if braces > 0 && enum_depth < 0 {
			i = next_in_braces(text, i)
			if i == len(text) do break
			if text[i] == '#' do line_start = true
		}
		ch := text[i]
		switch {
		case ch == '\n':
			line_start = true
			i += 1
			continue
		case ch == ' ' || ch == '\t' || ch == '\r' || ch == '\\':
			i += 1
			continue
		case ch == '#' && line_start:
			// A directive: only `#define NAME` declares anything. It runs to the end of the line, and past it after a `\`.
			j := i + 1
			for j < len(text) && (text[j] == ' ' || text[j] == '\t') do j += 1
			// A header's part for its library's own C, which a program never sees: past it, to its `#else` or `#endif`.
			if strings.has_prefix(text[j:], "ifdef") {
				k := j + len("ifdef")
				for k < len(text) && (text[k] == ' ' || text[k] == '\t') do k += 1
				from := k
				for k < len(text) && is_part(text[k]) do k += 1
				if strings.has_suffix(text[from:k], "_INTERNAL") {
					depth := 0
					for k < len(text) {
						eol := strings.index_byte(text[k:], '\n')
						line := strings.trim_left(text[k:eol < 0 ? len(text) : k + eol], " \t")
						k = eol < 0 ? len(text) : k + eol + 1
						if !strings.has_prefix(line, "#") do continue
						directive := strings.trim_left(line[1:], " \t")
						if strings.has_prefix(directive, "if") do depth += 1
						else if strings.has_prefix(directive, "endif") {
							if depth == 0 do break
							depth -= 1
						} else if depth == 0 && (strings.has_prefix(directive, "else") || strings.has_prefix(directive, "elif")) do break
					}
					i = k
					line_start = true
					continue
				}
			}
			if strings.has_prefix(text[j:], "define") {
				j += len("define")
				for j < len(text) && (text[j] == ' ' || text[j] == '\t') do j += 1
				from := j
				for j < len(text) && is_part(text[j]) do j += 1
				if j > from do add(names, text[from:j])
			}
			for j < len(text) && text[j] != '\n' {
				if text[j] == '\\' && j + 1 < len(text) && text[j + 1] == '\n' do j += 1
				else if text[j] == '/' && j + 1 < len(text) && text[j + 1] == '*' {
					end := strings.index(text[j + 2:], "*/")
					j = end < 0 ? len(text) : j + 2 + end + 1
				}
				j += 1
			}
			i = j
			continue
		}
		line_start = false
		switch {
		case ch == '/' && i + 1 < len(text) && text[i + 1] == '/':
			end := strings.index_byte(text[i:], '\n')
			i = end < 0 ? len(text) : i + end
		case ch == '/' && i + 1 < len(text) && text[i + 1] == '*':
			end := strings.index(text[i + 2:], "*/")
			i = end < 0 ? len(text) : i + 2 + end + 2
		case ch == '"' || ch == '\'':
			j := i + 1
			for j < len(text) && text[j] != ch {
				if text[j] == '\\' do j += 1
				j += 1
			}
			i = j + 1
			last = ch
		case is_start(ch):
			from := i
			for i < len(text) && is_part(text[i]) do i += 1
			word := text[from:i]
			j := i
			for {
				for j < len(text) && (text[j] == ' ' || text[j] == '\t' || text[j] == '\n' || text[j] == '\r') do j += 1
				// `name __attribute__((weak));` is `name;`.
				said := ""
				if j < len(text) && text[j] == '_' do for each in ([]string{"__attribute__", "__asm__", "__asm"}) do if strings.has_prefix(text[j:], each) && (j + len(each) >= len(text) || !is_part(text[j + len(each)])) do said = each
				if said == "" || word == said do break
				j += len(said)
				for j < len(text) && (text[j] == ' ' || text[j] == '\t') do j += 1
				if j < len(text) && text[j] == '(' {
					depth := 0
					for j < len(text) {
						if text[j] == '(' do depth += 1
						if text[j] == ')' {
							depth -= 1
							if depth == 0 {
								j += 1
								break
							}
						}
						j += 1
					}
				}
			}
			after := j < len(text) ? text[j] : 0
			if initializing && braces == 0 {
				tag_next = false
				before, last = last, 'a'
				continue
			}
			switch {
			case word == "struct" || word == "union" || word == "enum":
				tag_next, enum_next = true, word == "enum"
				continue
			case tag_next:
				// Where it's defined, not `struct msghdr *` or `struct msghdr;` naming the system's.
				if braces == 0 && after == '{' do add(names, word)
			case enum_depth >= 0 && braces == enum_depth + 1 && parens == 0 && (last == '{' || last == ','):
				add(names, word)
			case braces == 0 && parens == 0 && after == '(':
				// Not the type a pointer to a function returns, as `int64_t` in `typedef int64_t (*SlStdinRead)(...)`.
				k := j + 1
				for k < len(text) && (text[k] == ' ' || text[k] == '\t') do k += 1
				if k >= len(text) || text[k] != '*' do add(names, word)
			case braces == 0 && parens == 0 && (after == ';' || after == '=' || after == ',' || after == '['):
				add(names, word)
			case braces == 0 && parens == 1 && before == '(' && last == '*' && after == ')':
				add(names, word)
			}
			tag_next = false
			before, last = last, 'a'
		case:
			switch ch {
			case '{':
				if enum_next && enum_depth < 0 do enum_depth = braces
				braces += 1
			case '}':
				braces -= 1
				if braces == enum_depth do enum_depth = -1
			case '(': parens += 1
			case ')': parens -= 1
			case '=':
				// An enum's value is `NAME = 1`: what follows isn't another value until the next `,`.
				if enum_depth >= 0 do last = '='
				if braces == 0 && parens == 0 && enum_depth < 0 do initializing = true
			case ',', ';':
				if braces == 0 && parens == 0 do initializing = false
			}
			// `enum Kind f(void) { ... }` is a function's body.
			if ch == '{' || ch == ';' || ch == '(' do enum_next = false
			tag_next = false
			if ch != '=' || enum_depth < 0 do before, last = last, ch
			i += 1
		}
	}
}

// Where the next thing is, from `i` on, that matters inside braces that aren't an enum's: a bracket, a `;`, a quote, a comment, a directive or an
// `enum`. A function's body and a table declare nothing else, and they're most of the headers, which are read whenever a program has an `extern`.
@(private = "file")
next_in_braces :: proc(text: string, i: int) -> int #no_bounds_check {
	i := i
	for {
		for i < len(text) && C_CHARACTERS[text[i]] <= .Digit do i += 1
		if i == len(text) || C_CHARACTERS[text[i]] == .Matters do return i
		from := i
		for i < len(text) && (C_CHARACTERS[text[i]] == .Letter || C_CHARACTERS[text[i]] == .Digit) do i += 1
		if text[from:i] == "enum" do return from
	}
}

@(private = "file")
C_Character :: enum u8 {Other, Digit, Letter, Matters} // up to a digit, each is passed over

@(rodata, private = "file")
C_CHARACTERS := #partial [256]C_Character {
	'0' ..= '9' = .Digit,
	'a' ..= 'z' = .Letter, 'A' ..= 'Z' = .Letter, '_' = .Letter,
	'{' = .Matters, '}' = .Matters, '(' = .Matters, ')' = .Matters, ';' = .Matters, '"' = .Matters, '\'' = .Matters, '/' = .Matters, '#' = .Matters,
}

// What C won't take as a name, which no header declares.
C_KEYWORDS :: []string{
	"auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline",
	"int", "long", "register", "restrict", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned",
	"void", "volatile", "while", "_Bool", "_Atomic", "_Thread_local", "_Static_assert", "_Alignas", "_Alignof", "_Noreturn", "_Generic",
	"typeof", "asm", "bool", "true", "false", "_Pragma",
}

// The headers of Sloppy's runtime, as a program's C includes them. An `extern` block that names one of these binds to what it declares, and
// a `checked` one has what it says compared with it, which is how the prelude and a standard library reach the runtime, and how any package can.
RUNTIME_HEADERS :: []string{"sloppy.h", "tasks.h", "sl_unicode.h", "sl_decimal.h", "sloppy_db.h", "sloppy_pg.h", "sloppy_sqlite.h", "sloppy_vector.h", "counters.h"}

// Why an `extern` block with `header` can't give C `name`, as a message and its help, or "" if it can.
extern_c_name_refused :: proc(name: string, header: string) -> (message, help: string) {
	WRAP :: "Give it another name in a header of your own, as a C function that calls it or a `typedef`, and declare that one here."
	if is_generated_c_name(name) {
		return strings.concatenate({"`", name, "` is a name the C Sloppy writes gives one of its own, so C's `", name, "` can't be reached from here"}, context.temp_allocator), WRAP
	}
	if name in runtime_c_names() && !slice.contains(RUNTIME_HEADERS, header) {
		return strings.concatenate({"`", name, "` is declared by Sloppy's runtime, in the C every program is compiled with, so another can't be declared here"}, context.temp_allocator), fmt.tprintf("To call the runtime's own, declare it in a block of its header: `extern \"%s\" checked {{ ... }}`. %s", runtime_header_of(name), WRAP)
	}
	return "", ""
}

// Each name in C's spelling of a type, as `timespec` in `struct timespec` and `off_t` in `off_t`, with keywords and `*` left out.
c_spelling_names :: proc(spelling: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(spelling); {
		ch := spelling[i]
		if !(ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {
			i += 1
			continue
		}
		from := i
		for i < len(spelling) && (spelling[i] == '_' || (spelling[i] >= 'a' && spelling[i] <= 'z') || (spelling[i] >= 'A' && spelling[i] <= 'Z') || (spelling[i] >= '0' && spelling[i] <= '9')) do i += 1
		word := spelling[from:i]
		keyword := false
		for k in C_KEYWORDS do keyword = keyword || k == word
		if !keyword do append(&out, word)
	}
	return out[:]
}

// Each C name a package's `extern` blocks give, refused where the C a program is compiled as has it already. The same for every package:
// the prelude and a standard library reach the runtime through a block of the runtime's own header, as a program can.
refuse_taken_c_names :: proc(ast: ^File_AST) {
	if c.pkg == nil || c.file == nil do return
	for n in extern_c_names(ast) {
		if message, help := extern_c_name_refused(n.name, n.header); message != "" do report(c.file, n.pos, n.end, message, help)
	}
}

// A C name an `extern` block gives, with the header the block names.
Extern_C_Name :: struct {
	name, header: string,
	pos:          Pos,
	end:          int,
}

// Each C name a file's `extern` blocks give: a function's or a constant's, what one frees, and what a type is called in C or `drops` with.
extern_c_names :: proc(ast: ^File_AST) -> []Extern_C_Name {
	out := make([dynamic]Extern_C_Name, context.temp_allocator)
	declared := make(map[string]bool, context.temp_allocator)
	for d in ast.fns {
		if !d.is_extern || d.drops_only do continue
		declared[d.name] = true
		// A constant is a function nobody can name, `$const_NAME`, whose name in C is the constant's.
		append(&out, Extern_C_Name{d.c_name != "" ? d.c_name : d.name, d.c_header, d.pos, d.end})
		if d.c_sig == nil do continue
		if d.c_sig.frees.text != "" do append(&out, Extern_C_Name{d.c_sig.frees.text, d.c_header, d.c_sig.frees.pos, d.c_sig.frees.end})
		for x in d.c_sig.params do if x.frees.text != "" do append(&out, Extern_C_Name{x.frees.text, d.c_header, x.frees.pos, x.frees.end})
	}
	for d in ast.types {
		if d.c_spelling != "" do for name in c_spelling_names(d.c_spelling) do append(&out, Extern_C_Name{name, d.c_header, d.pos, d.end})
		if d.c_number != "" do for name in c_spelling_names(d.c_number) do append(&out, Extern_C_Name{name, d.c_header, d.pos, d.end})
		if d.c_struct != nil do for name in c_spelling_names(d.c_struct.c_name) do append(&out, Extern_C_Name{name, d.c_header, d.pos, d.end})
		if d.drops.text != "" && !(d.drops.text in declared) do append(&out, Extern_C_Name{d.drops.text, d.c_header, d.drops.pos, d.drops.end})
	}
	return out[:]
}

// What the headers of the standard libraries a program imports declare: one of those names in
// a block of another header is refused in every package, as the runtime's are, once every package is checked and it's known which are
// imported. A block of the library's own header, as `extern "http.h" checked { ... }`, binds to what it declares. A file of the program's C
// includes a library's header only where it uses something of the library's, so this refuses more than clang would see today: whether the
// library is reached changes with any edit anywhere, and a name that built would fail when a call is added, far from the `extern`.
refuse_library_c_names :: proc() {
	declares := make(map[string]string, context.temp_allocator) // name: the header that has it
	for loaded in c.libraries {
		if loaded.lib.h == "" do continue
		header := strings.concatenate({loaded.lib.c_name, ".h"}, context.temp_allocator)
		names := make(map[string]bool, context.temp_allocator)
		declared_in_c(loaded.lib.h, &names)
		for name in names do if name not_in declares && name not_in runtime_c_names() do declares[name] = header
	}
	if len(declares) == 0 do return
	for pkg in c.packages {
		if pkg.ast == nil || pkg.file == nil do continue
		for n in extern_c_names(pkg.ast) {
			header, taken := declares[n.name]
			if !taken || header == n.header do continue
			report(pkg.file, n.pos, n.end, fmt.tprintf("`%s` is declared by `%s`, which a library this program imports has its C include, so another can't be declared here", n.name, header), fmt.tprintf("To call the library's own, declare it in a block of its header: `extern \"%s\" checked {{ ... }}`. Give it another name in a header of your own, as a C function that calls it or a `typedef`, and declare that one here.", header))
		}
	}
}
