#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:log"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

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
run_made_project :: proc(dir: string, also: ..string) -> (code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/.cache", cwd, dir))
	append(&env, ..also)
	environ, _ := os.environ(context.allocator)
	outer: for each in environ {
		for name in also do if strings.has_prefix(each, name[:strings.index_byte(name, '=') + 1]) do continue outer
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

	// Editing the named input should replace the package, just as editing
	// a transitive input does. Reverting it must restore the original result.
	write_atomic(dir + "/first.txt", "extra.txt")
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "more one more\n", "named input changed, exit %d:\n%s", code, output)
	write_atomic(dir + "/first.txt", "second.txt")
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "goodbye one more\n", "named input restored, exit %d:\n%s", code, output)

	// Unchanged, it's what's in the cache: one made package, whose list has each file once after its header.
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "goodbye one more\n", "unchanged, exit %d:\n%s", code, output)
	made, _ := os.read_all_directory_by_path(dir + "/.cache/sloppy/mapper", context.allocator)
	testing.expectf(t, len(made) == 1, "one made package should be in the cache, and %d are", len(made))
	if len(made) == 1 {
		reads, _ := os.read_entire_file(fmt.tprintf("%s/reads", made[0].fullpath), context.allocator)
		testing.expectf(t, strings.count(string(reads), "\n") == 4 && strings.contains(string(reads), "/second.txt\n") && strings.contains(string(reads), "/extra.txt\n"), "the list:\n%s", string(reads))
		// An interrupted update left a different output beside this manifest.
		write_atomic(fmt.tprintf("%s/made/made.slop", made[0].fullpath), "bad source")
		code, output = run_made_project(dir)
		testing.expectf(t, code == 0 && output == "goodbye one more\n", "damaged package, exit %d:\n%s", code, output)
	}
	_ = os.remove_all(dir)
}

// The maker's Sloppy sources and call are identical across the edit.
// When its input changes, building it again must notice new embedded
// data too, even though the old program is still in the cache.
@(test)
a_maker_rebuilds_with_what_it_embeds :: proc(t: ^testing.T) {
	dir :: "build/made_embeds"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import maker\nlet made = maker.make(\"input.txt\")\nfn main() { print(\"${made.n()}\") }\n"},
		{"input.txt", "a"},
		{"maker/data/count", "1"},
		{"maker/make.slop", `import std/build
import std/fs

let data = build.files("data")
pub fn make(path: string): Result<build.PackageSource> {
  let input = try fs.readText(path)
  let count = data.text("count") ?? "0"
  return Ok(build.PackageSource.of("pub fn n(): int { return ${count} + ${input.length} }"))
}
`},
	})
	defer os.remove_all(dir)
	code, output := run_made_project(dir)
	testing.expectf(t, code == 0 && output == "2\n", "exit %d:\n%s", code, output)
	write_atomic(dir + "/maker/data/count", "5")
	write_atomic(dir + "/input.txt", "ab")
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "7\n", "after an input edit, exit %d:\n%s", code, output)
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

// What the maker said of each file as it was about to read it is held up against the file once it's been hashed. A file saved while it ran,
// one it read twice and found changed, and one it said was changed too lately to tell, are each kept as never the same, so what was made
// is made again next time. What it couldn't follow says why, and is never the same either: a program it started and didn't read, one it
// looked for on PATH, and a path too long for the list.
@(test)
a_read_list_keeps_only_what_stayed_the_same_while_it_was_made :: proc(t: ^testing.T) {
	dir :: "build/made_told"
	write_program(t, dir, {{"same.txt", "same\n"}, {"saved.txt", "before\n"}, {"twice.txt", "twice\n"}, {"helper", "#!/bin/sh\n"}})
	told := dir + "/told"
	tell :: proc(t: ^testing.T, told, text: string) -> (manifest, untracked: string) {
		testing.expect(t, os.write_entire_file(told, text) == nil)
		return reads_as_they_are(told)
	}
	saved_then := read_identity(dir + "/saved.txt")
	// Saved as an editor saves, by renaming a new file over it, so it's another file whatever the clock says.
	testing.expect(t, os.write_entire_file(dir + "/saved.new", "after!\n") == nil)
	testing.expect(t, os.rename(dir + "/saved.new", dir + "/saved.txt") == nil)
	twice := read_identity(dir + "/twice.txt")
	manifest, untracked := tell(t, told, fmt.tprintf("%s\t%s/same.txt\n%s\t%s/saved.txt\n%s\t%s/twice.txt\n0.0.0.0.0.0.0\t%s/twice.txt\n?\t%s/same.txt2\n-\t%s/missing.txt\n%s\t%s/same.txt\n",
		read_identity(dir + "/same.txt"), dir, saved_then, dir, twice, dir, dir, dir, dir, read_identity(dir + "/same.txt"), dir))
	want := fmt.tprintf("%x\t%s/same.txt\n?\t%s/saved.txt\n?\t%s/twice.txt\n?\t%s/same.txt2\n-\t%s/missing.txt\n", hash.fnv64a(transmute([]u8)string("same\n")), dir, dir, dir, dir, dir)
	testing.expectf(t, manifest == want && untracked == "", "the list:\n%s\nwanted:\n%s\nuntracked: %s", manifest, want, untracked)

	// A program it started is followed when it read it too, by any spelling of its path.
	helper := read_identity(dir + "/helper")
	manifest, untracked = tell(t, told, fmt.tprintf("!start\t%s/./helper\n%s\t%s/helper\n", dir, helper, dir))
	testing.expectf(t, untracked == "" && !strings.contains(manifest, "?"), "a program it read:\n%s%s", manifest, untracked)

	manifest, untracked = tell(t, told, fmt.tprintf("!start\t%s/helper\n", dir))
	testing.expectf(t, strings.contains(untracked, "/helper` and didn't read it") && manifest == "?\t\n", "a program it didn't read:\n%s%s", manifest, untracked)
	manifest, untracked = tell(t, told, fmt.tprintf("!start\n%s\t%s/helper\n", helper, dir))
	testing.expectf(t, strings.contains(untracked, "on PATH") && strings.has_suffix(manifest, "?\t\n"), "a program looked for on PATH:\n%s%s", manifest, untracked)
	manifest, untracked = tell(t, told, "!path\n")
	testing.expectf(t, strings.contains(untracked, "too long") && manifest == "?\t\n", "a path that couldn't be kept:\n%s%s", manifest, untracked)
	_ = os.remove_all(dir)
}

@(private = "file")
SAVED_DIR :: "build/made_saved"

@(private = "file")
Saving :: struct {
	saved: bool,
}

// Waits until the maker has read `input.txt`, then saves it as an editor does, and lets the maker finish by making `go`. It says which file it reads
// just before it does, so its first look for `go`, which comes after, is what shows that it has.
@(private = "file")
save_while_it_runs :: proc(s: ^Saving) {
	mapper := SAVED_DIR + "/.cache/sloppy/mapper"
	started := time.tick_now()
	for !s.saved && time.tick_since(started) < 120 * time.Second {
		made, _ := os.read_all_directory_by_path(mapper, context.temp_allocator)
		for each in made {
			inside, _ := os.read_all_directory_by_path(each.fullpath, context.temp_allocator)
			for f in inside {
				if !strings.has_prefix(f.name, "reads.told") do continue
				told, _ := os.read_entire_file(f.fullpath, context.temp_allocator)
				if !strings.contains(string(told), "/go\n") do continue
				_ = os.write_entire_file(SAVED_DIR + "/input.new", "new!\n")
				_ = os.rename(SAVED_DIR + "/input.new", SAVED_DIR + "/input.txt")
				s.saved = true
			}
		}
		free_all(context.temp_allocator)
		time.sleep(2 * time.Millisecond)
	}
	_ = os.write_entire_file(SAVED_DIR + "/go", "")
}

// A file saved after the maker read it, and before it ended, isn't kept as what it read. What it made is used this once, as it was made
// from what was there when it read it, and it's made again the next time, from what's there then.
@(test)
a_file_saved_while_its_package_is_made_makes_it_again :: proc(t: ^testing.T) {
	dir :: SAVED_DIR
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import maker\n\nlet made = maker.make(\"none\")\n\nfn main() { print(made.said()) }\n"},
		{"input.txt", "old!\n"},
	})
	add_package(t, dir, "maker", `import std/build
import std/fs

pub fn make(path: string): Result<build.PackageSource, Error> {
  // A file the call doesn't name, so the read list is all that tracks it.
  let said = (try fs.readText("input.txt")).trim()
  while !fs.exists("go") { sleep(Duration.millis(5)) }
  return Ok(build.PackageSource.of("pub fn said(): string { return \"${said}\" }\n"))
}
`)
	saving: Saving
	saver := thread.create_and_start_with_poly_data(&saving, save_while_it_runs)
	code, output := run_made_project(dir)
	thread.join(saver)
	thread.destroy(saver)
	testing.expectf(t, saving.saved, "the maker never looked for `go`:\n%s", output)
	testing.expectf(t, code == 0 && output == "old!\n", "made from what it read, exit %d:\n%s", code, output)
	made, _ := os.read_all_directory_by_path(dir + "/.cache/sloppy/mapper", context.allocator)
	if testing.expectf(t, len(made) == 1, "one made package should be in the cache, and %d are", len(made)) {
		reads, _ := os.read_entire_file(fmt.tprintf("%s/reads", made[0].fullpath), context.allocator)
		testing.expectf(t, strings.contains(string(reads), "/input.txt\n"), "the list:\n%s", string(reads))
		lines := string(reads)
		for line in strings.split_lines_iterator(&lines) {
			if strings.has_suffix(line, "/input.txt") do testing.expectf(t, strings.has_prefix(line, "?\t"), "input.txt is kept as never the same: %s", line)
		}
	}

	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "new!\n", "made again, exit %d:\n%s", code, output)
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output == "new!\n", "unchanged, exit %d:\n%s", code, output)
	again, _ := os.read_all_directory_by_path(dir + "/.cache/sloppy/mapper", context.allocator)
	testing.expectf(t, len(again) == 1, "still one made package, and there are %d", len(again))
	if len(made) == 1 {
		reads, _ := os.read_entire_file(fmt.tprintf("%s/reads", made[0].fullpath), context.allocator)
		testing.expectf(t, !strings.contains(string(reads), "?"), "once nothing changes while it's made, it's kept:\n%s", string(reads))
	}
	_ = os.remove_all(dir)
}

// A maker that starts a program and doesn't read it, or reads a path too long for the list, is made again on every build, and says so.
// One that reads what it starts is kept.
@(test)
a_maker_that_cant_be_followed_is_made_every_time :: proc(t: ^testing.T) {
	dir :: "build/made_untracked"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import maker\n\nlet unread = maker.started(false)\nlet named = maker.started(true)\nlet far = maker.far(\"a\")\n\nfn main() { print(\"${unread.n()} ${named.n()} ${far.n()}\") }\n"},
	})
	add_package(t, dir, "maker", `import std/build
import std/fs
import std/process

pub fn started(read: bool): Result<build.PackageSource, Error> {
  if read { let _ = try fs.readAt("/bin/sh", 0, 1) }
  let said = (try process.text(["/bin/sh", "-c", "echo hi"])).trim()
  return Ok(build.PackageSource.of("pub fn n(): string { return \"${said}\" }\n"))
}

pub fn far(path: string): Result<build.PackageSource, Error> {
  let there = fs.exists("x".repeat(5000))
  return Ok(build.PackageSource.of("pub fn n(): string { return \"${there}\" }\n"))
}
`)
	for run in 1 ..= 2 {
		code, output := run_made_project(dir)
		testing.expectf(t, code == 0 && strings.has_prefix(output, "hi hi false\n"), "run %d, exit %d:\n%s", run, code, output)
		testing.expectf(t, strings.contains(output, "main.slop:3:5: warning: `unread` is made again on every build, as `maker.started` can't be followed: it started `/bin/sh` and didn't read it\n"), "run %d, a program it didn't read:\n%s", run, output)
		testing.expectf(t, strings.contains(output, "main.slop:5:5: warning: `far` is made again on every build, as `maker.far` can't be followed: it read a path too long to keep"), "run %d, a path too long:\n%s", run, output)
		testing.expectf(t, !strings.contains(output, "`named`"), "run %d, a program it read:\n%s", run, output)
	}
	_ = os.remove_all(dir)
}

// A maker that asks about time zones depends on the files they're read from: the system's, which libc reads where TZ says, and another
// one's in the database TZDIR names. A link is as it was only while it points where it did, even to a file that's the same, as the system's
// zone is named for where /etc/localtime points.
@(test)
a_made_package_is_made_again_when_a_time_zone_it_read_changes :: proc(t: ^testing.T) {
	dir :: "build/made_zones"
	oslo, oslo_err := os.read_entire_file("/usr/share/zoneinfo/Europe/Oslo", context.allocator)
	tokyo, tokyo_err := os.read_entire_file("/usr/share/zoneinfo/Asia/Tokyo", context.allocator)
	if oslo_err != nil || tokyo_err != nil {
		log.warn("skipped, as there's no zone database in /usr/share/zoneinfo")
		return
	}
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import maker\n\nlet made = maker.make(\"none\")\n\nfn main() { print(made.said()) }\n"},
		{"zones/Here", string(oslo)},
		{"zones/Local", string(oslo)},
	})
	add_package(t, dir, "maker", `import std/build
import std/time

pub fn make(path: string): Result<build.PackageSource, Error> {
  let here = (try time.TimeZone.of("Here")).offsetSecondsAtEpoch(0)
  let local = time.TimeZone.system().offsetSecondsAtEpoch(0)
  return Ok(build.PackageSource.of("pub fn said(): string { return \"${here} ${local}\" }\n"))
}
`)
	cwd, _ := os.get_working_directory(context.allocator)
	zones := fmt.aprintf("TZDIR=%s/%s/zones", cwd, dir)
	local := fmt.aprintf("TZ=:%s/%s/zones/Local", cwd, dir)
	code, output := run_made_project(dir, zones, local)
	testing.expectf(t, code == 0 && output == "3600 3600\n", "exit %d:\n%s", code, output)
	testing.expect(t, os.write_entire_file(dir + "/zones/Here", tokyo) == nil)
	code, output = run_made_project(dir, zones, local)
	testing.expectf(t, code == 0 && output == "32400 3600\n", "after the zone it named changed, exit %d:\n%s", code, output)
	testing.expect(t, os.write_entire_file(dir + "/zones/Local", tokyo) == nil)
	code, output = run_made_project(dir, zones, local)
	testing.expectf(t, code == 0 && output == "32400 32400\n", "after the system's zone changed, exit %d:\n%s", code, output)
	made, _ := os.read_all_directory_by_path(dir + "/.cache/sloppy/mapper", context.allocator)
	if testing.expectf(t, len(made) == 1, "one made package should be in the cache, and %d are", len(made)) {
		reads, _ := os.read_entire_file(fmt.tprintf("%s/reads", made[0].fullpath), context.allocator)
		testing.expectf(t, strings.contains(string(reads), "/zones/Here\n") && strings.contains(string(reads), "/zones/Local\n") && !strings.contains(string(reads), "?"), "the list:\n%s", string(reads))
	}

	// The list as it's kept, of a link to a file, then of the link pointing to another file that's the same.
	testing.expect(t, os.write_entire_file(dir + "/zones/Copy", tokyo) == nil)
	link := strings.clone_to_cstring(dir + "/zones/Link", context.allocator)
	testing.expect(t, posix.symlink("Here", link) == .OK)
	told := dir + "/told"
	testing.expect(t, os.write_entire_file(told, fmt.tprintf("%s\t%s/zones/Link\n", read_identity(dir + "/zones/Link"), dir)) == nil)
	before, _ := reads_as_they_are(told)
	testing.expect(t, posix.unlink(link) == .OK && posix.symlink("Copy", link) == .OK)
	testing.expect(t, os.write_entire_file(told, fmt.tprintf("%s\t%s/zones/Link\n", read_identity(dir + "/zones/Link"), dir)) == nil)
	after, _ := reads_as_they_are(told)
	testing.expectf(t, strings.contains(before, ">") && before != after && !strings.contains(after, "?"), "a link, before and after it points elsewhere:\n%s%s", before, after)
	_ = os.remove_all(dir)
}

// A file hashed by `crypto.hashFile`, which reads it without `fs`, is one the maker read.
@(test)
a_made_package_is_made_again_when_a_file_it_hashed_changes :: proc(t: ^testing.T) {
	dir :: "build/made_hashed"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import maker\n\nlet made = maker.make(\"none\")\n\nfn main() { print(made.said()) }\n"},
		{"input.txt", "one\n"},
	})
	add_package(t, dir, "maker", `import std/build
import std/crypto

pub fn make(path: string): Result<build.PackageSource, Error> {
  let said = (try crypto.hashFile(.Sha256, "input.txt")).toBase64()
  return Ok(build.PackageSource.of("pub fn said(): string { return \"${said}\" }\n"))
}
`)
	code, first := run_made_project(dir)
	testing.expectf(t, code == 0 && first != "", "exit %d:\n%s", code, first)
	testing.expect(t, os.write_entire_file(dir + "/input.txt", "two\n") == nil)
	output: string
	code, output = run_made_project(dir)
	testing.expectf(t, code == 0 && output != first, "after the file changed, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}
