#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// The runtime is every folder of rt. If this compiler doesn't have one, its stamp leaves that out, and a kit made before a change there passes for a new one.
@(test)
every_package_of_the_runtime_is_built_in :: proc(t: ^testing.T) {
	found, err := os.read_all_directory_by_path("rt", context.temp_allocator)
	testing.expect(t, err == nil && len(found) > 0, "rt should be there")
	for each in found do if each.type == .Directory {
		built_in := false
		for from in RUNTIME_PACKAGES do built_in ||= from.name == tprintf("rt/%s", each.name)
		testing.expectf(t, built_in, "RUNTIME_PACKAGES doesn't have rt/%s", each.name)
	}
}

// A call of the runtime's C is made as the prelude declares it, and no build looks at the header. So clang holds all of those declarations to it here.
@(test)
the_prelude_declares_what_the_runtimes_header_does :: proc(t: ^testing.T) {
	in_c :: proc(t: ^Type, f: ^Fn_Info, returned: bool) -> string {
		t := prune(t)
		if returned && lab_ref_option(t) do t = t.args[0]
		switch {
		case t == t_void: return "void"
		case t == t_int: return "int64_t"
		case t == t_bool: return "bool"
		case lab_u64_type(t): return "uint64_t"
		case lab_float_type(t): return "double"
		case lab_json_in(t): return "SlJsonIn *"
		case lab_json_out(t): return f.name == "sl_json_spells" ? "const SlJson *" : "SlJson *"
		case lab_extern_handle(t): return "SlFsJob *"
		case t == t_string, lab_bytes(t): return returned || strings.has_prefix(f.name, "sl_fs_job_") ? "SlString *" : "const SlString *"
		}
		return type_name(t) // which C has no name for
	}
	check_program(join_files("dir", {"dir/a.slop"}, {"fn main() {}\n"}))
	source := strings.builder_make()
	strings.write_string(&source, "#include \"sloppy.h\"\n")
	held := 0
	for name, f in c.prelude.fns do if lab_ir_runtimes(f) {
		params := make([]string, len(f.params))
		for p, i in f.params do params[i] = in_c(p.type, f, false)
		symbol, _ := strings.replace(name, "sl_bytes_", "sl_out_", 1)
		fmt.sbprintfln(&source, "_Static_assert(__builtin_types_compatible_p(__typeof__(%s), %s(%s)), \"the prelude declares it otherwise\");",
		               symbol, in_c(f.ret, f, true), len(params) == 0 ? "void" : strings.join(params, ", "))
		held += 1
	}
	testing.expectf(t, held > 70, "only %d of the prelude's functions are the runtime's", held)
	path := "build/prelude_declares.c"
	_ = os.write_entire_file(path, strings.to_string(source))
	said := run_child({"clang", "-std=gnu11", "-fsyntax-only", "-Iruntime", path}, capture = true)
	testing.expectf(t, said.cant_start == "" && said.code == 0, "%s%s", said.cant_start, string(said.stderr))
}
