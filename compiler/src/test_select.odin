#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// `sloppy test --watch` running only the tests an edit could have changed. A test program built for a watcher sets a byte for each function as it's entered, in memory
// shared with its forks, and after each test records which were set. A test whose functions are all unchanged would do the same again, so it's skipped: what "unchanged"
// means for a function is in backend_lab_cover_hashes.odin. It goes by what ran, not by what could be called, since a test that builds a whole service can reach every
// handler through a function value yet enter few of them: over dbui's 350 tests, an edit to one function reruns a median of 1.4% of them, against 57% by what
// could be called.
//
// What it can't see is always run, as "Watching" in site/src/content/docs/running-tests.mdx says. A full run is always one key away.

@(private = "file")
Ran :: struct {
	kind, status, name: string,
	slots:              string,
}

// After a test program is built and before it runs: writes which of its tests are unchanged since they last passed to the file the program is told to skip
// them from, and counts how many of the tests asked for that is. The rest's records are dropped here, so a run stopped part way still has them to run.
select_tests :: proc(path: string, tests: []^Test_Decl, file: ^Source_File) -> (leave: string, left, asked: int) {
	dir := os.get_env("SLOPPY_TEST_SELECT", context.allocator)
	whole, err := absolute_path(path, context.allocator)
	if err != nil do whole = path
	stem := fmt.aprintf("%s/%016x", dir, hash.fnv64a(transmute([]u8)whole))
	ran_path := fmt.aprintf("%s.ran", stem)
	hashes_path := fmt.aprintf("%s.hashes", stem)
	leave = fmt.aprintf("%s.leave", stem)

	changed := make([]bool, COVER_SLOTS)
	before, read_err := os.read_entire_file(hashes_path, context.allocator)
	everything := read_err != nil || len(before) != COVER_SLOTS * size_of(u64) || os.get_env("SLOPPY_TEST_SELECT_ALL", context.temp_allocator) != ""
	if !everything {
		was := mem.slice_data_cast([]u64, before)
		for now, slot in test_cover_hashes do changed[slot] = now != was[slot]
	}

	// The latest record for each, since a test that runs again records it after its earlier result.
	records := make([dynamic]Ran)
	at := make(map[string]int)
	if text, ran_err := os.read_entire_file(ran_path, context.allocator); ran_err == nil && !everything {
		rest := string(text)
		for line in strings.split_lines_iterator(&rest) {
			fields := strings.split_n(line, "\t", 4)
			if len(fields) != 4 || (fields[0] != "test" && fields[0] != "start") do continue
			record := Ran{fields[0], fields[1], fields[3], fields[2]}
			key := fmt.aprintf("%s\t%s", record.kind, record.name)
			if where_, seen := at[key]; seen {
				records[where_] = record
			} else {
				at[key] = len(records)
				append(&records, record)
			}
		}
	}
	as_it_was :: proc(record: Ran, changed: []bool) -> bool {
		if record.status != "pass" do return false
		slots := record.slots
		for word in strings.fields_iterator(&slots) {
			slot, ok := strconv.parse_int(word)
			if !ok || slot <= 0 || slot >= COVER_SLOTS || changed[slot] do return false
		}
		return true
	}
	// What ran before the first test counts as part of every test.
	start_holds := false
	for record in records do start_holds = start_holds || (record.kind == "start" && as_it_was(record, changed))

	kept := strings.builder_make()
	names := strings.builder_make()
	strings.write_byte(&names, '\n')
	leaving := make(map[string]bool)
	for record in records {
		if !start_holds || !as_it_was(record, changed) do continue
		fmt.sbprintf(&kept, "%s\t%s\t%s\t%s\n", record.kind, record.status, record.slots, record.name)
		if record.kind != "test" do continue
		leaving[record.name] = true
		fmt.sbprintf(&names, "%s\n", record.name)
	}
	wrote := os.write_entire_file(ran_path, strings.to_string(kept)) == nil
	wrote = wrote && os.write_entire_file(hashes_path, mem.slice_to_bytes(test_cover_hashes)) == nil
	wrote = wrote && os.write_entire_file(leave, strings.to_string(names)) == nil
	if !wrote {
		// With nowhere to keep records, every test runs, as it would without this.
		posix.unsetenv("SLOPPY_TEST_COVER")
		return "", 0, 0
	}
	posix.setenv("SLOPPY_TEST_COVER", strings.clone_to_cstring(ran_path), true)
	// A file a test reads is covered like its code if the watcher reruns everything when it changes, which is what `rerunOn` declares.
	if root, manifest, ok := project_test_section(path); ok && len(manifest.rerun_on) > 0 {
		said := strings.builder_make()
		strings.write_string(&said, root)
		for pattern in manifest.rerun_on do fmt.sbprintf(&said, "\n%s", pattern)
		posix.setenv("SLOPPY_TEST_RERUN_ON", strings.clone_to_cstring(strings.to_string(said)), true)
	}
	for test in tests {
		in_files := len(test_files) == 0
		for name in test_files do in_files = in_files || name == base_name(path_at(file, test.pos.offset))
		if !in_files || !strings.contains(test.name, test_filter) || !tags_choose(test.tags) do continue
		asked += 1
		if leaving[test.name] do left += 1
	}
	return
}

// A watcher's records, in a directory named for it, so the next watcher finds and removes what a killed one left behind.
make_select_dir :: proc() -> string {
	base := os.get_env("TMPDIR", context.allocator)
	if base == "" do base = "/tmp"
	if entries, err := os.read_all_directory_by_path(base, context.temp_allocator); err == nil {
		for entry in entries {
			owner := strings.trim_prefix(entry.name, "sloppy-select-")
			if owner == entry.name do continue
			pid, is_pid := strconv.parse_int(owner)
			if is_pid && pid > 0 && posix.kill(posix.pid_t(pid), .NONE) != .OK && posix.errno() == .ESRCH do remove_select_dir(fmt.tprintf("%s/%s", base, entry.name))
		}
	}
	dir := fmt.aprintf("%s/sloppy-select-%d", base, posix.getpid())
	remove_select_dir(dir)
	if posix.mkdir(strings.clone_to_cstring(dir), {.IRUSR, .IWUSR, .IXUSR}) != .OK do return ""
	return dir
}

remove_select_dir :: proc(dir: string) {
	if dir == "" do return
	if entries, err := os.read_all_directory_by_path(dir, context.temp_allocator); err == nil {
		for entry in entries do posix.unlink(fmt.ctprintf("%s/%s", dir, entry.name))
	}
	posix.rmdir(strings.clone_to_cstring(dir, context.temp_allocator))
}

@(private = "file")
base_name :: proc(path: string) -> string {
	return path[strings.last_index_byte(path, '/') + 1:]
}
