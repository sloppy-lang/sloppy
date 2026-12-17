#+build linux
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// C compiled by backend_lab_cc.odin does what clang's does. `tests/lab_cc` has files whose first part is declarations, and the rest one unit after each
// `/* --- */`. SLOPPY_LAB_PLUGIN says which writer. What `odd.c` has in it can be refused, as long as it's never wrong. SLOPPY_LAB_CC_FILES names a directory of others, as a fuzzer writes them.
@(test)
small_c_compiler_agrees_with_clang :: proc(t: ^testing.T) {
	when ODIN_ARCH != .amd64 do return
	else {
		cc_plugin = os.get_env("SLOPPY_LAB_PLUGIN", context.allocator)
		if cc_plugin == "" do return
		from := os.get_env("SLOPPY_LAB_CC_FILES", context.allocator)
		only_ours := from != ""
		if !only_ours do from = "tests/lab_cc"
		work := fmt.aprintf("%s/sloppy-lab-cc-%d", os.get_env("TMPDIR", context.allocator) != "" ? os.get_env("TMPDIR", context.allocator) : "/tmp", os.get_pid())
		if !testing.expect(t, os.make_directory(work) == nil) do return
		defer os.remove_all(work)
		entries, err := os.read_all_directory_by_path(from, context.allocator)
		if !testing.expect(t, err == nil) do return
		for entry in entries do if strings.has_suffix(entry.name, ".c") {
			run :: proc(command: ..string) -> (string, bool) {
				runs := run_children({command}, capture = true, timeout_seconds = 60)
				return strings.concatenate({string(runs[0].stdout), string(runs[0].stderr)}), runs[0].code == 0 && runs[0].cant_start == ""
			}
			source, _ := os.read_entire_file(entry.fullpath, context.allocator)
			parts := strings.split(string(source), "/* --- */\n")
			head := fmt.aprintf("%s/head.c", work)
			write_atomic(head, parts[0])
			includes, read := run("clang", "-std=gnu11", "-w", "-D_GNU_SOURCE", "-E", "-dD", "-P", head)
			if !testing.expectf(t, read, "%s", includes) do continue
			source_of := CC_Source{includes = includes, dir = work}
			source_of.find = proc(data: rawptr, name: string, nth: int) -> (text: string, decl: int, ok: bool) {return}
			source_of.state = proc(data: rawptr, name: string) -> u64 {return 0}
			names := make([]string, len(parts)-1)
			why := cc_compile(&source_of, names, parts[1:])
			// What's refused is clang's, as in a build.
			left := strings.builder_make()
			strings.write_string(&left, parts[0])
			for reason, i in why {
				if reason == "" do continue
				if !strings.contains(parts[i+1], "_is_for_clang") && entry.name != "odd.c" do testing.expectf(t, false, "%s: %s: %s", entry.name, reason, strings.trim_space(parts[i+1]))
				strings.write_string(&left, parts[i+1])
			}
			strings.write_string(&left, "_Thread_local int here;\n")
			if !testing.expect(t, len(cc_objects) > 0) do continue
			objects := strings.join(cc_objects, " ")
			rest, whole, ours, theirs := fmt.aprintf("%s/rest.c", work), fmt.aprintf("%s/whole.c", work), fmt.aprintf("%s/ours", work), fmt.aprintf("%s/theirs", work)
			write_atomic(rest, strings.to_string(left))
			write_atomic(whole, string(source), "_Thread_local int here;\n")
			said, linked := run("sh", "-c", fmt.aprintf("exec clang -std=gnu11 -w -D_GNU_SOURCE -fwrapv %s %s -o %s -lm", rest, objects, ours))
			testing.expectf(t, linked, "%s: %s", entry.name, said)
			said, linked = run("clang", "-std=gnu11", "-w", "-D_GNU_SOURCE", "-fwrapv", whole, "-o", theirs, "-lm")
			testing.expectf(t, linked, "%s: %s", entry.name, said)
			a, a_ok := run(ours)
			b, b_ok := run(theirs)
			testing.expectf(t, a_ok && b_ok && a == b && a != "", "%s: ours (%v):\n%s\nclang's (%v):\n%s", entry.name, a_ok, a, b_ok, b)
		}
	}
}
