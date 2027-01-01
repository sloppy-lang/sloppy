#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// `sloppy __kit` prepares each C file that std's packages link, for each runtime of a kit. A kit goes to other machines, so what a build reads of it names
// nothing of this one's. Run again, it makes nothing again.
@(test)
a_kit_has_what_std_links_prepared_for_any_machine :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	kit :: "build/kit-std-test"
	_ = os.remove_all(kit)
	defer os.remove_all(kit)
	RUNTIMES := []string{"runtime", "runtime/sim"}
	for at in RUNTIMES {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", kit, at))
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s/runtime.id", kit, at), lab_runtime_id()) == nil)
	}
	environ, _ := os.environ(context.allocator)
	env, log := watched_clang(t, environ, kit)
	prepare :: proc(t: ^testing.T, env: []string) {
		command := []string{"build/sloppy", KIT_COMMAND, kit, "."}
		state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = command, env = env})
		testing.expectf(t, err == nil && state.exit_code == 0, "exit %d, %v:\n%s%s", state.exit_code, err, string(stdout), string(stderr))
	}
	prepare(t, env)
	testing.expect(t, clang_starts(log) > 1)

	linked := make([dynamic]string)
	for lib in LIBRARIES {
		source := Source_File{path = fmt.tprintf("<%s>", lib.name), text = all_with(lib), internal = true}
		for l in parse_file(&source).links do if lab_ir_compiled(l.path) do append(&linked, fmt.aprintf("%s/%s", STD_DIR, l.path))
	}
	slice.sort(linked[:])
	sources := slice.unique(linked[:])
	testing.expect(t, len(sources) > 0)
	for at in RUNTIMES {
		std := fmt.tprintf("%s/%s/%s", kit, at, LAB_IR_STD)
		id, _ := os.read_entire_file(fmt.tprintf("%s/%s", std, LAB_IR_STD_ID), context.allocator)
		testing.expect_value(t, string(id), lab_std_id())
		prepared := make([dynamic]string)
		entries, _ := os.read_all_directory_by_path(std, context.allocator)
		for entry in entries do if entry.type == .Directory do for name in ([]string{"manifest.txt", "objects.txt", "facts.txt"}) {
			text, err := os.read_entire_file(fmt.tprintf("%s/%s", entry.fullpath, name), context.allocator)
			testing.expectf(t, err == nil, "%s has no %s", entry.fullpath, name)
			for line in strings.split_lines(string(text)) {
				testing.expectf(t, !strings.contains(line, "\t/"), "%s in %s names a file of this machine's: %s", name, entry.fullpath, line)
				fields := strings.split(line, "\t")
				if name == "manifest.txt" && fields[0] == "source" do append(&prepared, fields[1])
			}
		}
		slice.sort(prepared[:])
		testing.expectf(t, slice.equal(prepared[:], sources), "%s has %v, and std links %v", std, prepared, sources)
	}

	prepare(t, env)
	testing.expect_value(t, clang_starts(log), 1) // which clang it is
}

// A build takes what the kit has of std's C only if it was made from this compiler's, and says to build the kit again. A check, which can do without what the
// kit has, says nothing.
@(test)
a_kit_with_other_c_of_std_is_refused :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	if !path_exists("build/kit/runtime/runtime.id") do return
	dir :: "build/kit_other_std"
	write_program(t, dir, {{"a.slop", "import std/random\n\nfn main() {\n  print(\"${random.number(1..2)}\")\n}\n"}})
	defer os.remove_all(dir)
	kit := kit_without(t, dir, "other-std", {LAB_IR_STD})
	std := fmt.tprintf("%s/runtime/%s", kit, LAB_IR_STD)
	testing.expect(t, os.make_directory_all(std) == nil && os.write_entire_file(fmt.tprintf("%s/%s", std, LAB_IR_STD_ID), "another") == nil)
	environ, _ := os.environ(context.allocator)
	env := overriding(environ, {fmt.tprintf("SLOPPY_KIT=%s", kit)})
	run :: proc(env: []string, args: ..string) -> (code: int, output: string) {
		cwd, _ := os.get_working_directory(context.allocator)
		command := slice.concatenate([][]string{{fmt.tprintf("%s/build/sloppy", cwd)}, args})
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command, working_dir = dir, env = env})
		return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
	}
	code, output := run(env, "build", "-o", "out", "a.slop")
	testing.expectf(t, code != 0 && strings.contains(output, "out of date") && strings.contains(output, "`compiler/kit/build.sh` builds it again."), "exit %d:\n%s", code, output)
	code, output = run(env, "check", "a.slop")
	testing.expectf(t, code == 0 && output == "", "exit %d:\n%s", code, output)
}
