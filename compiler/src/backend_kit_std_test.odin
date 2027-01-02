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
	dir :: "build/kit-std-test"
	kit :: dir + "/kit"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	for at in KIT_TEST_RUNTIMES {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", kit, at))
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s/runtime.id", kit, at), lab_runtime_id()) == nil)
	}
	environ, _ := os.environ(context.allocator)
	env, log := watched_clang(t, environ, dir)
	kit_has_what_std_links(t, kit, env, log)

	// And as on a machine without SDL, whether this one has it or not. What's made of Gooey's C goes first, as it's kept while nothing it's made from changes.
	gooeys := make([dynamic]string)
	for at in KIT_TEST_RUNTIMES do for each in kit_prepared_of_std(t, kit, at) do if strings.has_prefix(each.source, STD_DIR + "/gooey.") do append(&gooeys, each.dir)
	for made in gooeys do os.remove_all(made)
	testing.expect(t, os.make_directory_all(dir + "/old/SDL3") == nil)
	testing.expect(t, os.write_entire_file(dir + "/old/SDL3/SDL.h", "#include <SDL3/of_another_version.h>\n") == nil)
	cwd, _ := os.get_working_directory(context.allocator)
	lacking := kit_has_what_std_links(t, kit, overriding(env, {fmt.tprintf("CPATH=%s/%s/old", cwd, dir)}), log)
	testing.expect(t, STD_DIR + "/gooey.c" in lacking)
}

@(private = "file", rodata)
KIT_TEST_RUNTIMES := []string{"runtime", "runtime/sim"}

// Runs `sloppy __kit` twice, sees to what the kit has of std's C after the first and what the second asks, and gives what can't be compiled here: Gooey's
// C without SDL, and Argon2id with an OpenSSL before 3.2.
@(private = "file")
kit_has_what_std_links :: proc(t: ^testing.T, kit: string, env: []string, log: string) -> (lacking: map[string]bool) {
	prepare :: proc(t: ^testing.T, kit: string, env: []string) {
		state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = {"build/sloppy", KIT_COMMAND, kit, "."}, env = env})
		testing.expectf(t, err == nil && state.exit_code == 0, "exit %d, %v:\n%s%s", state.exit_code, err, string(stdout), string(stderr))
	}
	prepare(t, kit, env)
	made, _ := os.read_entire_file(log, context.allocator)
	_ = os.remove(log)
	commands := strings.split_lines(strings.trim_space(string(made)))
	testing.expect(t, len(commands) > 1)
	// None of it links a program, as the kit's own clang has no sanitizer's runtime to link with.
	for command in commands {
		links := true
		for word in strings.fields(command) do switch word {
		case "-c", "-S", "-E", "-M", "-fsyntax-only", "-dumpmachine", "--version": links = false
		case: if strings.has_prefix(word, "-print-") do links = false
		}
		testing.expectf(t, !links, "preparing C linked a program: clang %s", command)
	}

	linked := make([dynamic]string)
	headers := make(map[string][dynamic]string) // of a C file's library, by the C file
	texts := make([dynamic]string)
	for lib in LIBRARIES do append(&texts, all_with(lib), lib.sqlite, lib.postgres)
	append(&texts, PRELUDE_SQL, PRELUDE_PG, strings.concatenate({PRELUDE_SQLITE, PRELUDE_SQLITE_NOTIFY, "link \"sl_sqlite_decimal.c\"\n"}))
	for text in texts {
		source := Source_File{path = "<std>", text = text, internal = true}
		ast := parse_file(&source)
		for l in ast.links do if lab_ir_compiled(l.path) do append(&linked, fmt.aprintf("%s/%s", STD_DIR, l.path))
		for header in ast.includes {
			if _, own := std_file(header); !own do append(&linked, fmt.aprintf("<%s>", header))
			else do for l in ast.links {
				name := fmt.aprintf("%s/%s", STD_DIR, l.path)
				if name not_in headers do headers[name] = make([dynamic]string)
				append(&headers[name], fmt.aprintf("%s/%s", STD_DIR, header))
			}
		}
	}
	slice.sort(linked[:])
	sources := slice.unique(linked[:])
	testing.expect(t, len(sources) > 0)
	for at in KIT_TEST_RUNTIMES {
		id, _ := os.read_entire_file(fmt.tprintf("%s/%s/%s/%s", kit, at, LAB_IR_STD, LAB_IR_STD_ID), context.allocator)
		testing.expect_value(t, string(id), lab_std_id())
		prepared := kit_prepared_of_std(t, kit, at)
		// A header goes with the C that includes it, and by itself where that can't be compiled.
		alone := make(map[string]bool)
		for each in prepared do if each.lacks {
			lacking[each.source] = true
			for header in headers[each.source] do alone[header] = true
		}
		has := make([dynamic]string)
		for each in prepared do if each.source not_in alone do append(&has, each.source)
		slice.sort(has[:])
		testing.expectf(t, slice.equal(has[:], sources), "%s/%s has %v, and std links %v", kit, at, has, sources)
	}

	prepare(t, kit, env)
	started, _ := os.read_entire_file(log, context.allocator)
	_ = os.remove(log)
	which := 0 // which clang it is
	for command in strings.split_lines(strings.trim_space(string(started))) {
		if command == "--version" do which += 1
		else do testing.expectf(t, command[strings.last_index_byte(command, ' ') + 1:] in lacking, "nothing changed, and it ran clang %s", command)
	}
	testing.expect_value(t, which, 1)
	return
}

@(private = "file")
Prepared_Of_Std :: struct {
	source, dir: string,
	lacks:       bool, // it can't be compiled here
}

// What a kit's runtime has of std's C, none of which names a file of this machine's.
@(private = "file")
kit_prepared_of_std :: proc(t: ^testing.T, kit, at: string) -> []Prepared_Of_Std {
	found := make([dynamic]Prepared_Of_Std)
	entries, _ := os.read_all_directory_by_path(fmt.tprintf("%s/%s/%s", kit, at, LAB_IR_STD), context.allocator)
	for entry in entries do if entry.type == .Directory {
		made := Prepared_Of_Std{dir = entry.fullpath}
		system := false
		for name in ([]string{"manifest.txt", "objects.txt", "facts.txt"}) do if !made.lacks && !(system && name == "objects.txt") {
			text, err := os.read_entire_file(fmt.tprintf("%s/%s", entry.fullpath, name), context.allocator)
			testing.expectf(t, err == nil, "%s has no %s", entry.fullpath, name)
			for line in strings.split_lines(string(text)) {
				fields := strings.split(line, "\t")
				if name == "manifest.txt" do switch fields[0] {
				case "source": made.source = fields[1]
				case "system": made.source, system = fmt.aprintf("<%s>", fields[1]), true
				case "lacks":
					made.lacks = true
					continue // which can name what includes what's missing, for who makes the kit
				}
				testing.expectf(t, !strings.contains(line, "\t/"), "%s in %s names a file of this machine's: %s", name, entry.fullpath, line)
			}
		}
		append(&found, made)
	}
	return found[:]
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
		{"window.slop", "import std/gooey.*\n\nfn main() {\n  runSurfaces(() => Window(\"window\", width: 320, height: 160) { Text(\"hello\") })\n}\n"},
		{"no_window.slop", "import std/gooey.*\n\nfn main() {\n  print(debug(Direction.Row))\n}\n"},
		{"old/SDL3/SDL.h", "#include <SDL3/of_another_version.h>\n"},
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
		if strings.contains(string(manifest), "source\t" + STD_DIR + "/gooey.") do continue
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
	// Gooey's as the kit's build prepares it with an SDL that isn't whole.
	testing.expect(t, kit_write_std(dir))
	cwd, _ := os.get_working_directory(context.allocator)
	environ, _ := os.environ(context.allocator)
	prepared, stdout, stderr, _ := exec_through_signals(os.Process_Desc{
		command = {fmt.tprintf("%s/build/sloppy", cwd), KIT_C_COMMAND, kit, "runtime", "import std/gooey\n"},
		working_dir = dir,
		env = overriding(environ, {fmt.tprintf("SLOPPY_KIT=%s", kit), fmt.tprintf("CPATH=%s/%s/old", cwd, dir)}),
	})
	testing.expectf(t, prepared.exit_code == 0 && strings.contains(string(stdout), "needs `<SDL3/of_another_version.h>`, which isn't there"), "exit %d:\n%s%s", prepared.exit_code, string(stdout), string(stderr))

	code, output := run_with_kit(dir, kit, "run", "hashes.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb"), "exit %d:\n%s", code, output)
	SAID :: "passwords.slop:1:8: error: what this program uses of `std/crypto` isn't in this compiler's kit: crypto.hashPassword and crypto.verifyPassword need OpenSSL 3.2 or newer"
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "passwords.slop")
	testing.expectf(t, code != 0 && strings.contains(output, SAID) && strings.contains(output, "help: Install what it takes, then build the compiler and its kit here with install.sh."), "exit %d:\n%s", code, output)
	// So is one that imports a package of std's whose archive isn't there.
	PARSES :: "parses.slop:1:8: error: `std/pgparse` isn't in this compiler's kit: it takes `libpg_query.a`"
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "parses.slop")
	testing.expectf(t, code != 0 && strings.contains(output, PARSES), "exit %d:\n%s", code, output)
	// What a window takes has a help of its own, as it's more than one library.
	WINDOW :: "window.slop:1:8: error: what this program uses of `std/gooey` isn't in this compiler's kit: it takes `<SDL3/of_another_version.h>`"
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "window.slop")
	testing.expectf(t, code != 0 && strings.contains(output, WINDOW) && strings.contains(output, "help: Install SDL 3.4 or newer, SDL_ttf and libwayland-client, with their headers, then build"), "exit %d:\n%s", code, output)
	code, output = run_with_kit(dir, kit, "run", "no_window.slop")
	testing.expectf(t, code == 0 && output == "Row\n", "exit %d:\n%s", code, output)
	// A release's kit can build each for another target, with the libraries it has for that.
	holds :: proc(t: ^testing.T, runtime, source: string) {
		at := fmt.tprintf("%s/%s/1", runtime, LAB_IR_STD)
		testing.expect(t, os.make_directory_all(at) == nil && os.write_entire_file(fmt.tprintf("%s/runtime.id", runtime), "") == nil)
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/manifest.txt", at), fmt.tprintf("%s\n%s0\n", LAB_IR_PREPARED_FORMAT, source)) == nil)
	}
	holds(t, fmt.tprintf("%s/x86_64-linux-gnu/runtime", kit), "source\t" + STD_DIR + "/gooey.c\t")
	code, output = run_with_kit(dir, kit, "build", "-o", "out", "window.slop")
	testing.expectf(t, code != 0 && strings.contains(output, WINDOW) && strings.contains(output, "help: Build it with `--target x86_64-linux-gnu`, which puts SDL in it, for a Linux desktop with glibc 2.31 or newer.\n"), "exit %d:\n%s", code, output)
	HELD :: "help: Build it with `--target x86_64-linux-musl`, whose part of the kit has it."
	target := fmt.tprintf("%s/x86_64-linux-musl/runtime", kit)
	holds(t, target, SOURCE)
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
