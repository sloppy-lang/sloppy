#+build !wasi
package sloppy

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// A 2 MB file with every byte value in it comes out of the program exactly as it went in. A change to one byte, and a file added, each build the
// program again with what's there now.
@(test)
files_taken_in_come_back_exactly_and_build_again_when_they_change :: proc(t: ^testing.T) {
	dir :: "build/embedded_files"
	write_program(t, dir, {
		{"main.slop", `import std/build
import std/fs

let page = build.files("dist")

fn main(): Result<void> {
  try fs.writeBytes("out.bin", page.get("big.bin") ?? Bytes.new([]))
  print("${page.names().length} ${page.file("big.bin")?.tag ?? ""}")
  return Ok()
}
`},
		{"dist/note.txt", "first"},
	})
	big := make([]u8, 2 << 20)
	state: u64 = 0x9E3779B97F4A7C15
	for &b in big {
		state = state * 6364136223846793005 + 1442695040888963407
		b = u8(state >> 56)
	}
	testing.expect(t, os.write_entire_file(dir + "/dist/big.bin", big) == nil)

	code, output := sloppy_in(dir, "run", "main.slop")
	testing.expectf(t, code == 0 && len(output) > 2 && output[:2] == "2 ", "exit %d:\n%s", code, output)
	out, _ := os.read_entire_file(dir + "/out.bin", context.allocator)
	testing.expectf(t, bytes.equal(out, big), "%d bytes came out, and they aren't what went in", len(out))
	first := output

	big[len(big) / 2] ~= 0xFF
	testing.expect(t, os.write_entire_file(dir + "/dist/big.bin", big) == nil)
	code, output = sloppy_in(dir, "run", "main.slop")
	testing.expectf(t, code == 0 && output[:2] == "2 " && output != first, "after a byte changed, the tag should have. exit %d:\n%s", code, output)
	out, _ = os.read_entire_file(dir + "/out.bin", context.allocator)
	testing.expect(t, bytes.equal(out, big), "after a byte changed, what came out isn't what's there now")

	testing.expect(t, os.write_entire_file(dir + "/dist/more.txt", "more") == nil)
	code, output = sloppy_in(dir, "run", "main.slop")
	testing.expectf(t, code == 0 && output[:2] == "3 ", "after a file was added, exit %d:\n%s", code, output)

	// The same, with each way a C compiler that hasn't got `#embed` is given the bytes.
	for way in ([]string{"incbin", "literal"}) {
		_ = os.remove(dir + "/out.bin")
		code, output = sloppy_with_env(dir, {fmt.tprintf("SLOPPY_EMBED_BY=%s", way)}, "run", "main.slop")
		out, _ = os.read_entire_file(dir + "/out.bin", context.allocator)
		testing.expectf(t, code == 0 && output[:2] == "3 " && bytes.equal(out, big), "by %s, exit %d, %d bytes:\n%s", way, code, len(out), output)
	}
	_ = os.remove_all(dir)
}

// A directory taken in is from the file that names it, as a made package's files are, and not from the project's root: so a server in `src` names
// its page as `../web/dist`. One that isn't there says where that was.
@(test)
a_directory_taken_in_is_from_the_file_that_names_it :: proc(t: ^testing.T) {
	dir :: "build/embedded_from_the_file"
	program :: proc(named: string) -> string {
		return fmt.tprintf("import std/build\n\nlet page = build.files(\"%s\")\n\nfn main() {{\n  print(page.text(\"index.html\") ?? \"none\")\n}}\n", named)
	}
	write_program(t, dir, {{"sloppy.scoop", ""}, {"src/main.slop", program("../web/dist")}, {"web/dist/index.html", "the page"}})
	code, output := sloppy_in(dir, "run", ".")
	testing.expectf(t, code == 0 && strings.contains(output, "the page"), "exit %d:\n%s", code, output)

	testing.expect(t, os.write_entire_file(dir + "/src/main.slop", program("web/dist")) == nil)
	code, output = sloppy_in(dir, "check", ".")
	testing.expectf(t, code != 0 && strings.contains(output, "`web/dist` isn't there, so `page` can't be made") && strings.contains(output, "so this is `src/web/dist`"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// A directory that's a link to one is taken in as the directory it points at, with each file named from there, whatever the link is called:
// a longer name than the directory's, and a shorter one. A link in it to a file in it is that file, and one to a directory, in it or outside, is
// left out, as is one to a file outside.
@(test)
a_directory_that_is_a_link_is_followed :: proc(t: ^testing.T) {
	dir :: "build/embedded_through_a_link"
	program :: proc(named: string) -> string {
		return fmt.tprintf("import std/build\n\nlet page = build.files(\"%s\")\n\nfn main() {{\n  print(page.names().join(\" \"))\n  print(page.text(\"sub/more.txt\") ?? \"none\")\n}}\n", named)
	}
	write_program(t, dir, {{"main.slop", program("dist")}, {"dist/index.html", "the page"}, {"dist/sub/more.txt", "more of it"}, {"outside/secret.txt", "not this"}})
	testing.expect(t, os.symlink("dist", dir + "/a-link-with-a-longer-name-than-what-it-points-at") == nil)
	testing.expect(t, os.symlink("dist", dir + "/l") == nil)
	testing.expect(t, os.symlink("index.html", dir + "/dist/same.html") == nil)
	testing.expect(t, os.symlink("sub", dir + "/dist/again") == nil)
	testing.expect(t, os.symlink("../outside", dir + "/dist/out") == nil)
	testing.expect(t, os.symlink("../outside/secret.txt", dir + "/dist/secret.txt") == nil)
	for named in ([]string{"dist", "a-link-with-a-longer-name-than-what-it-points-at", "l"}) {
		testing.expect(t, os.write_entire_file(dir + "/main.slop", program(named)) == nil)
		code, output := sloppy_in(dir, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "index.html same.html sub/more.txt\nmore of it\n", "through `%s`, exit %d:\n%s", named, code, output)
	}
	_ = os.remove_all(dir)
}

// `sloppy_in`, with these added to the environment.
sloppy_with_env :: proc(dir: string, more: []string, args: ..string) -> (exit_code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	command := make([dynamic]string)
	append(&command, fmt.aprintf("%s/build/sloppy", cwd))
	append(&command, ..args)
	environ, _ := os.environ(context.allocator)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], working_dir = dir, env = overriding(environ, more)})
	return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
}

// An inherited SLOPPY_CC (as in the Alpine suite) mustn't win over the one a test asks for.
overriding :: proc(env, more: []string) -> []string {
	result := make([dynamic]string)
	entries: for entry in env {
		for setting in more {
			if i := strings.index(setting, "="); i >= 0 && strings.has_prefix(entry, setting[:i+1]) do continue entries
		}
		append(&result, entry)
	}
	append(&result, ..more)
	return result[:]
}

// A C compiler is asked which way it takes bytes: `#embed` if it has it, as clang 19 and gcc 15 do, then the assembler's `.incbin`, as gcc 14
// in Alpine 3.22 has, then escaped text. These stand in for compilers that lack one and then both. The answer is kept until the compiler changes.
@(test)
a_c_compiler_is_asked_how_it_takes_bytes_once :: proc(t: ^testing.T) {
	dir :: "build/embed_ways"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	cwd, _ := os.get_working_directory(context.allocator)
	refusing :: proc(t: ^testing.T, path, words: string) {
		script := fmt.tprintf("#!/bin/sh\nfor a; do case $a in *.c) grep -qE '%s' \"$a\" && {{ echo 'error: refused' >&2; exit 1; }};; esac; done\nexec cc \"$@\"\n", words)
		testing.expect(t, os.write_entire_file(path, script) == nil)
		testing.expect(t, os.chmod(path, {.Read_User, .Write_User, .Execute_User}) == nil)
	}
	refusing(t, dir + "/no_embed", "#embed")
	refusing(t, dir + "/neither", "#embed|incbin")
	testing.expect(t, os.write_entire_file(dir + "/sloppy.h", RUNTIME_H) == nil)
	no_embed := C_Compiler{cache = dir, words = {fmt.tprintf("%s/%s/no_embed", cwd, dir)}}
	testing.expect(t, embed_way(no_embed) == .Incbin, "a compiler with no `#embed` should take bytes by `.incbin`")
	testing.expect(t, embed_way(C_Compiler{cache = dir, words = {fmt.tprintf("%s/%s/neither", cwd, dir)}}) == .Literal, "one with neither should take escaped text")
	kept, _ := os.read_all_directory_by_path(dir, context.allocator)
	answers := 0
	for entry in kept do if strings.has_prefix(entry.name, "embed-way-") do answers += 1
	testing.expectf(t, answers == 2, "each compiler's answer should be kept, and %d are", answers)
	// The same compiler, changed so it has neither, is asked again. What `cc` is varies, so this doesn't count on it having `#embed`.
	refusing(t, dir + "/no_embed", "#embed|incbin|nothing else")
	again := embed_way(no_embed)
	testing.expectf(t, again == .Literal, "a compiler that changed should be asked again, and it says %v", again)
	_ = os.remove_all(dir)
}
