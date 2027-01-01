#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// `sloppy __kit` prepares each C file that std's packages link, for each runtime of a kit. A kit goes to other machines, so what a build reads of it names
// nothing of this one's. Run again, it makes nothing again, and only asks about what can't be compiled here, as that may have changed.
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
		ast := parse_file(&source)
		for l in ast.links do if lab_ir_compiled(l.path) do append(&linked, fmt.aprintf("%s/%s", STD_DIR, l.path))
		for header in ast.includes do if _, own := std_file(header); !own do append(&linked, fmt.aprintf("<%s>", header))
	}
	slice.sort(linked[:])
	sources := slice.unique(linked[:])
	testing.expect(t, len(sources) > 0)
	lacking := make(map[string]bool)
	for at in RUNTIMES {
		std := fmt.tprintf("%s/%s/%s", kit, at, LAB_IR_STD)
		id, _ := os.read_entire_file(fmt.tprintf("%s/%s", std, LAB_IR_STD_ID), context.allocator)
		testing.expect_value(t, string(id), lab_std_id())
		prepared := make([dynamic]string)
		entries, _ := os.read_all_directory_by_path(std, context.allocator)
		for entry in entries do if entry.type == .Directory {
			lacks := false // what this machine can't compile, as Argon2id with an OpenSSL before 3.2
			system := false
			for name in ([]string{"manifest.txt", "objects.txt", "facts.txt"}) do if !lacks && !(system && name == "objects.txt") {
				text, err := os.read_entire_file(fmt.tprintf("%s/%s", entry.fullpath, name), context.allocator)
				testing.expectf(t, err == nil, "%s has no %s", entry.fullpath, name)
				for line in strings.split_lines(string(text)) {
					testing.expectf(t, !strings.contains(line, "\t/"), "%s in %s names a file of this machine's: %s", name, entry.fullpath, line)
					fields := strings.split(line, "\t")
					if name == "manifest.txt" && fields[0] == "source" do append(&prepared, fields[1])
					if name == "manifest.txt" && fields[0] == "system" {
						system = true
						append(&prepared, fmt.aprintf("<%s>", fields[1]))
					}
					lacks ||= fields[0] == "lacks"
				}
			}
			if lacks do lacking[prepared[len(prepared) - 1]] = true
		}
		slice.sort(prepared[:])
		testing.expectf(t, slice.equal(prepared[:], sources), "%s has %v, and std links %v", std, prepared, sources)
	}

	prepare(t, env)
	started, _ := os.read_entire_file(log, context.allocator)
	which := 0 // which clang it is
	for command in strings.split_lines(strings.trim_space(string(started))) {
		if command == "--version" do which += 1
		else do testing.expectf(t, command[strings.last_index_byte(command, ' ') + 1:] in lacking, "nothing changed, and it ran clang %s", command)
	}
	testing.expect_value(t, which, 1)
}

// The compiler, run in `dir` with that kit.
@(private = "file")
run_with_kit :: proc(dir, kit: string, args: ..string) -> (code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	environ, _ := os.environ(context.allocator)
	command := slice.concatenate([][]string{{fmt.tprintf("%s/build/sloppy", cwd)}, args})
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command, working_dir = dir, env = overriding(environ, {fmt.tprintf("SLOPPY_KIT=%s", kit)})})
	return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
}

// A kit can be made where part of std's C can't be compiled, as OpenSSL 3.0 has no Argon2id. A program that needs that part is refused where it imports the library,
// with what to do, and one that needs nothing of it is built.
@(test)
what_a_kit_was_made_without_is_said :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	if !path_exists("build/kit/runtime/runtime.id") do return
	dir :: "build/kit_lacks"
	write_program(t, dir, {
		{"hashes.slop", "import std/crypto\n\nfn main() {\n  print(crypto.sha256(\"a\").toHex())\n}\n"},
		{"passwords.slop", "import std/crypto\n\nfn main() {\n  print(crypto.hashPassword(\"a\"))\n}\n"},
		{"parses.slop", "import std/pgparse\n\nfn main() {\n  print(debug(pgparse.parses(\"select 1\")))\n}\n"},
	})
	defer os.remove_all(dir)
	kit := kit_without(t, dir, "older-openssl", {LAB_IR_STD, "libpg_query.a"})
	for target in KIT_TARGETS do _ = os.remove(fmt.tprintf("%s/%s", kit, target.triple)) // each a link to the kit's here
	std := fmt.tprintf("%s/runtime/%s", kit, LAB_IR_STD)
	testing.expect(t, os.make_directory_all(std) == nil)
	SOURCE :: "source\t" + STD_DIR + "/sl_crypto_argon2.c\t"
	has: string // what the kit here says of that file, and what an older OpenSSL's would
	entries, _ := os.read_all_directory_by_path("build/kit/runtime/" + LAB_IR_STD, context.allocator)
	for entry in entries {
		manifest, _ := os.read_entire_file(fmt.tprintf("%s/manifest.txt", entry.fullpath), context.allocator)
		if !strings.contains(string(manifest), SOURCE) {
			testing.expect(t, os.symlink(entry.fullpath, fmt.tprintf("%s/%s", std, entry.name)) == nil)
			continue
		}
		has = string(manifest)
		lacks := make([dynamic]string)
		for line, i in strings.split_lines(has) {
			kind, _, _ := strings.partition(line, "\t")
			if i == 0 || slice.contains([]string{"target", "source", "package", "root"}, kind) do append(&lacks, line)
		}
		append(&lacks, "lacks\tsays\t" + STD_DIR + "/sl_crypto_argon2.c:18\tcrypto.hashPassword and crypto.verifyPassword need OpenSSL 3.2 or newer\n")
		at := fmt.tprintf("%s/%s", std, entry.name)
		testing.expect(t, os.make_directory_all(at) == nil && os.write_entire_file(fmt.tprintf("%s/manifest.txt", at), strings.join(lacks[:], "\n")) == nil)
	}
	testing.expect(t, has != "", "the kit has nothing of sl_crypto_argon2.c")

	code, output := run_with_kit(dir, kit, "run", "hashes.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb"), "exit %d:\n%s", code, output)
	SAID :: "passwords.slop:1:8: error: what this program uses of `std/crypto` isn't in this compiler's kit: crypto.hashPassword and crypto.verifyPassword need OpenSSL 3.2 or newer"
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "passwords.slop")
	testing.expectf(t, code != 0 && strings.contains(output, SAID) && strings.contains(output, "help: Install what it takes, then build the compiler and its kit here with install.sh."), "exit %d:\n%s", code, output)
	// So is one that imports a package of std's whose archive isn't there.
	PARSES :: "parses.slop:1:8: error: `std/pgparse` isn't in this compiler's kit: it takes `libpg_query.a`"
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "parses.slop")
	testing.expectf(t, code != 0 && strings.contains(output, PARSES), "exit %d:\n%s", code, output)
	// A release's kit can build it as a static program, with the OpenSSL it has for those.
	HELD :: "help: Build it with `--target x86_64-linux-musl`, whose part of the kit has it."
	target := fmt.tprintf("%s/x86_64-linux-musl/runtime", kit)
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s/%s/1", target, LAB_IR_STD)) == nil && os.write_entire_file(fmt.tprintf("%s/runtime.id", target), "") == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s/1/manifest.txt", target, LAB_IR_STD), fmt.tprintf("%s\n%s0\n", LAB_IR_PREPARED_FORMAT, SOURCE)) == nil)
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "passwords.slop")
	testing.expectf(t, code != 0 && strings.contains(output, SAID) && strings.contains(output, HELD), "exit %d:\n%s", code, output)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/libpg_query.a", target), "!<arch>\n") == nil)
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "parses.slop")
	testing.expectf(t, code != 0 && strings.contains(output, PARSES) && strings.contains(output, HELD), "exit %d:\n%s", code, output)

	// With the archive it's built, and one that isn't as the kit's manifest has it is refused, as the runtime is.
	archive, _ := os.read_entire_file("build/kit/runtime/libpg_query.a", context.allocator)
	at := fmt.tprintf("%s/runtime/libpg_query.a", kit)
	testing.expect(t, len(archive) > 0 && os.write_entire_file(at, archive) == nil)
	code, output = run_with_kit(dir, kit, "run", "parses.slop")
	testing.expectf(t, code == 0 && output == "true\n", "exit %d:\n%s", code, output)
	archive[len(archive) / 2] ~= 1
	testing.expect(t, os.write_entire_file(at, archive) == nil)
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "parses.slop")
	testing.expectf(t, code != 0 && strings.contains(output, "missing or stale libpg_query.a"), "exit %d:\n%s", code, output)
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
	code, output := run_with_kit(dir, kit, "build", "-o", "out", "a.slop")
	testing.expectf(t, code != 0 && strings.contains(output, "out of date") && strings.contains(output, "`compiler/kit/build.sh` builds it again."), "exit %d:\n%s", code, output)
	code, output = run_with_kit(dir, kit, "check", "a.slop")
	testing.expectf(t, code == 0 && output == "", "exit %d:\n%s", code, output)
}
