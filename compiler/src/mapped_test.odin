#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// A project whose `main.slop` has `let made = maker.make("first.txt")`, where `maker` reads the file `first.txt` names and imports `words`.
@(private = "file")
write_made_project :: proc(t: ^testing.T, dir: string) {
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import maker\n\nlet made = maker.make(\"first.txt\")\n\nfn main() { print(made.greeting()) }\n"},
		{"first.txt", "second.txt"},
		{"second.txt", "hello\n"},
	})
	add_package(t, dir, "maker", `import std/build
import words
import std/fs

pub fn make(path: string): Result<build.PackageSource, Error> {
  let second = (try fs.readText(try fs.readText(path))).trim()
  let extra = if fs.exists("extra.txt") { (try fs.readText("extra.txt")).trim() } else { "none" }
  return Ok(build.PackageSource.of("pub fn greeting(): string { return \"${second} ${words.tail()} ${extra}\" }\n"))
}
`)
	add_package(t, dir, "words", "pub fn tail(): string { return \"one\" }\n")
}

// `sloppy run main.slop` in the project, with a cache of its own.
@(private = "file")
run_made_project :: proc(dir: string) -> (code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/.cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, "XDG_CACHE_HOME=") && !strings.has_prefix(each, MAPPER_READS_VARIABLE + "=") do append(&env, each)
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {fmt.aprintf("%s/build/sloppy", cwd), "run", "main.slop"}, working_dir = dir, env = env[:]})
	return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
}

// A file the function reads that the call doesn't name is part of what it made: when it changes, or one it looked for and didn't find
// appears, the package is made again, and when nothing has, it isn't.
@(test)
a_made_package_is_made_again_when_a_file_it_read_changes :: proc(t: ^testing.T) {
	dir :: "build/made_reads"
	write_made_project(t, dir)
	code, output := run_made_project(dir)
	testing.expectf(t, code == 0 && output == "hello one none\n", "exit %d:\n%s", code, output)

	testing.expect(t, os.write_entire_file(dir + "/second.txt", "goodbye\n") == nil)
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "goodbye one none\n", "after the second file changed, exit %d:\n%s", code, output)

	testing.expect(t, os.write_entire_file(dir + "/extra.txt", "more\n") == nil)
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "goodbye one more\n", "after a file it looked for appeared, exit %d:\n%s", code, output)

	// Unchanged, it's what's in the cache: one made package, whose list has each file once and the missing one as it is now.
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "goodbye one more\n", "unchanged, exit %d:\n%s", code, output)
	made, _ := os.read_all_directory_by_path(dir + "/.cache/sloppy/mapper", context.allocator)
	testing.expectf(t, len(made) == 1, "one made package should be in the cache, and %d are", len(made))
	if len(made) == 1 {
		reads, _ := os.read_entire_file(fmt.tprintf("%s/reads", made[0].fullpath), context.allocator)
		testing.expectf(t, strings.count(string(reads), "\n") == 3 && strings.contains(string(reads), "/second.txt\n") && strings.contains(string(reads), "/extra.txt\n"), "the list:\n%s", string(reads))
	}
	_ = os.remove_all(dir)
}

// A function that never ends is stopped, and said to be at its `let`. A mistake in what one made is said in the file in the cache, which points back
// to the `let`, and one that imports the project's own package is told what it can import.
@(test)
a_made_package_that_cant_be_made_says_where_it_was_asked_for :: proc(t: ^testing.T) {
	dir :: "build/made_wrong"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import maker\n\nlet stuck = maker.forever(\"a\")\nlet wrong = maker.wrong(\"b\")\nlet lost = maker.lost(\"c\")\n\nfn main() { print(\"${wrong.n()}${lost.n()}\") }\n"},
	})
	add_package(t, dir, "maker", `import std/build

pub fn forever(path: string): Result<build.PackageSource, Error> {
  var n = 0
  while n < 10 { n = n % 5 + 1 }
  return Ok(build.PackageSource.of(""))
}

pub fn wrong(path: string): Result<build.PackageSource, Error> { return Ok(build.PackageSource.of("pub fn n(): int { return \"x\" }\n")) }

pub fn lost(path: string): Result<build.PackageSource, Error> { return Ok(build.PackageSource.of("import maker\npub fn n(): int { return 1 }\n")) }
`)
	code, output := run_made_project(dir)
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "main.slop:3:5: error: `stuck` can't be made: `maker.forever` didn't finish in 10 seconds\n"), "a function that never ends:\n%s", output)
	testing.expectf(t, strings.contains(output, "/wrong/wrong.slop:1:26: error: this return: expected `int`, but this is `string`") && strings.contains(output, "main.slop:4:5: `wrong` was made by this when the program was built"), "a mistake in what was made:\n%s", output)
	testing.expectf(t, strings.contains(output, "/lost/lost.slop:1:8: error: there's no package called `maker`") && strings.contains(output, "main.slop:5:5: `lost` was made by this when the program was built") && strings.contains(output, "Import only standard libraries here"), "an import it can't have:\n%s", output)
	_ = os.remove_all(dir)
}

// A package the function's package imports is part of what made it too.
@(test)
a_made_package_is_made_again_when_a_package_its_maker_imports_changes :: proc(t: ^testing.T) {
	dir :: "build/made_imports"
	write_made_project(t, dir)
	code, output := run_made_project(dir)
	testing.expectf(t, code == 0 && output == "hello one none\n", "exit %d:\n%s", code, output)

	testing.expect(t, os.write_entire_file(dir + "/words/code.slop", "pub fn tail(): string { return \"two\" }\n") == nil)
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "hello two none\n", "after `words` changed, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}
