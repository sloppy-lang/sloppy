package sloppy

import "core:strings"

// The C names an `extern` can't give, because the C a program is compiled as has them already: what the generator calls its own. C has one
// space of names for functions, variables, types and macros, so a C function of the same name is never reached from a program, and its
// header fails to compile beside the generated C. Each one is refused at the declaration.

// What the generator calls a local or a parameter in a function a program wrote, where an `extern` is called, and its types: each a prefix
// and a number and nothing more, as `t12`, `a0` and `T12`, from `local_name`, the parameters' `a%d` and the `T%d` of a type.
// `c_names_follow_the_generator` in c_names_test.odin finds each prefix in codegen.odin.
GENERATED_NUMBERED :: []string{"a", "b", "c", "e", "h", "i", "it", "m", "n", "o", "p", "r", "s", "t", "u", "v", "sl_a", "T", "D", "E", "Box", "Held"}

// And what it calls its own functions and data: a prefix, a number and maybe more, as `fn_12_f_main` and `show_12`, or a prefix and another
// of them, as `lambda_fn_12_f_main_3`.
GENERATED_GLOBALS :: []string{
	"Env_", "env_", "fn_", "let_", "start_let_", "thunk_", "test_", "lambda_", "closure_", "closure_obj_", "rel_", "ret_", "lit_", "drop_", "match_",
	"if_", "list_new_", "list_push_", "list_copy_", "show_", "shv_", "eq_", "hash_", "cmp_", "cmp_v", "conv_", "const_", "declit_", "items_", "unit_",
	"share_", "trace_", "trv_", "clone_", "dyn_", "vt_", "record_", "blocking_", "table_find_", "table_put_", "table_new_", "table_index_",
	"table_copy_", "table_take_", "sl_extern_check_", "sl_extern_field_", "sl_extern_whole_",
}

// And the names it gives that have no number in them.
GENERATED_NAMES :: []string{
	"main", "out", "env", "self", "sl_where", "sl_freed", "sl_start_lets", "sl_test_chosen", "sl_test_tagged", "sl_test_source", "sl_snapshot_checked",
	"sl_gdb_script", "SL_LIBRARY_ENDS",
}

// Whether the generator could call something of its own `name`.
is_generated_c_name :: proc(name: string) -> bool {
	for each in GENERATED_NAMES do if name == each do return true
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

// What C won't take as a name.
C_KEYWORDS :: []string{
	"auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline",
	"int", "long", "register", "restrict", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned",
	"void", "volatile", "while", "_Bool", "_Atomic", "_Thread_local", "_Static_assert", "_Alignas", "_Alignof", "_Noreturn", "_Generic",
	"typeof", "asm", "bool", "true", "false",
}

// Why an `extern` can't give C `name`, as a message and its help, or "" if it can.
extern_c_name_refused :: proc(name: string) -> (message, help: string) {
	WRAP :: "Give it another name in a header of your own, as a C function that calls it or a `typedef`, and declare that one here."
	if is_generated_c_name(name) {
		return strings.concatenate({"`", name, "` is a name the C Sloppy writes gives one of its own, so C's `", name, "` can't be reached from here"}, context.temp_allocator), WRAP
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

// Each C name a program's `extern` blocks give, refused where the C a program is compiled as has it already. The prelude's, a standard
// library's and an SQL prelude's are the runtime's own, and left alone.
refuse_taken_c_names :: proc(ast: ^File_AST) {
	if c.in_prelude || c.pkg == nil || c.pkg.lib != nil || c.file == nil || c.file.internal || c.file.made do return
	refuse :: proc(name: string, pos: Pos, end: int) {
		if message, help := extern_c_name_refused(name); message != "" do report(c.file, pos, end, message, help)
	}
	declared := make(map[string]bool, context.temp_allocator)
	for d in ast.fns {
		if !d.is_extern || d.drops_only do continue
		declared[d.name] = true
		// A constant is a function nobody can name, `$const_NAME`, whose name in C is the constant's.
		refuse(d.c_name != "" ? d.c_name : d.name, d.pos, d.end)
		if d.c_sig == nil do continue
		if d.c_sig.frees.text != "" do refuse(d.c_sig.frees.text, d.c_sig.frees.pos, d.c_sig.frees.end)
		for x in d.c_sig.params do if x.frees.text != "" do refuse(x.frees.text, x.frees.pos, x.frees.end)
	}
	for d in ast.types {
		if d.c_spelling != "" do for name in c_spelling_names(d.c_spelling) do refuse(name, d.pos, d.end)
		if d.c_number != "" do for name in c_spelling_names(d.c_number) do refuse(name, d.pos, d.end)
		if d.c_struct != nil do for name in c_spelling_names(d.c_struct.c_name) do refuse(name, d.pos, d.end)
		if d.drops.text != "" && !(d.drops.text in declared) do refuse(d.drops.text, d.drops.pos, d.drops.end)
	}
}
