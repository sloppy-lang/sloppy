#+build !wasi
package core

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

import "../abi"
import "../libc"

// Runs a job to its end, and says how it failed, without `folder` in it.
@(private)
done :: proc(job: ^Fs_Job, folder := "", on: abi.Blocking = nil) -> string {
	for sl_fs_job_run(job, on) {}
	defer sl_fs_job_free(job)
	return said(sl_fs_job_error(job), folder)
}

@(private)
start :: proc(kind: Job_Kind, folder, from: string, to := "", replace := false, number := i64(0)) -> ^Fs_Job {
	path, target := path_in(folder, from), path_in(folder, to)
	defer release(path)
	defer release(target)
	return sl_fs_job_new(i64(kind), path, target, number, replace)
}

// One of everything that a program without rights of its own can make, with modes and times that a new one wouldn't have.
@(private)
make_tree :: proc(t: ^testing.T, folder, name: string) {
	at :: proc(folder, name, under: string) -> cstring {return fmt.ctprintf("%s/%s/%s", folder, name, under)}
	testing.expect_value(t, said(sl_fs_mkdir(path_in(folder, fmt.tprintf("%s/read-only/empty", name)), nil)), "")
	write_here(t, folder, fmt.tprintf("%s/some text", name), strings.repeat("some text", 20000, context.temp_allocator))
	write_here(t, folder, fmt.tprintf("%s/read-only/program", name), "")
	libc.chmod(at(folder, name, "read-only/program"), mode_of(0o4755))
	libc.chmod(at(folder, name, "some text"), mode_of(0o604))
	libc.symlink("some text", at(folder, name, "link"))
	libc.symlink("nothing", at(folder, name, "broken link"))
	libc.mkfifo(at(folder, name, "fifo"), mode_of(0o600))
	libc.chmod(at(folder, name, "fifo"), mode_of(0o622))
	for under, i in ([?]string{"some text", "link", "broken link", "fifo", "read-only/empty", "read-only/program", "read-only", "."}) {
		times := [2]libc.timespec{{1e9, 5}, {libc.time_t(1e9 + i), 123456789}}
		libc.utimensat(libc.AT_FDCWD, at(folder, name, under), &times, {.SYMLINK_NOFOLLOW})
	}
	libc.chmod(at(folder, name, "read-only"), mode_of(0o550))
}

// Lets what's in the folder that can't be changed be removed.
@(private)
unlock_tree :: proc(folder, name: string) {
	libc.chmod(fmt.ctprintf("%s/%s/read-only", folder, name), mode_of(0o750))
}

// Everything that `fs.info` and `fs.entries` say of a tree, but for what two copies of it don't share.
@(private)
shown_tree :: proc(t: ^testing.T, folder, name: string) -> string {
	text := strings.builder_make(context.temp_allocator)
	show :: proc(text: ^strings.Builder, job: ^Fs_Job, at: i64) {
		fmt.sbprintf(text, " %v %v %o %d", sl_fs_job_kind(job, at), sl_fs_job_target_kind(job, at), sl_fs_job_mode(job, at), sl_fs_job_mtime(job, at))
		if sl_fs_job_kind(job, at) == 0 do fmt.sbprintf(text, " %d bytes", sl_fs_job_size(job, at))
		fmt.sbprintln(text, "", said(sl_fs_job_target(job, at)))
	}
	list :: proc(t: ^testing.T, text: ^strings.Builder, folder, name: string, depth: int) {
		job := start(.List, folder, name)
		testing.expect(t, !sl_fs_job_run(job, nil))
		testing.expect_value(t, said(sl_fs_job_error(job)), "")
		for at in 0 ..< sl_fs_job_count(job) {
			entry := said(sl_fs_job_name(job, at))
			fmt.sbprintf(text, "%d %s", depth, entry)
			show(text, job, at)
			if sl_fs_job_kind(job, at) == 1 do list(t, text, folder, fmt.tprintf("%s/%s", name, entry), depth + 1)
		}
		sl_fs_job_free(job)
	}
	job := start(.Info, folder, name)
	sl_fs_job_run(job, nil)
	show(&text, job, 0)
	sl_fs_job_free(job)
	list(t, &text, folder, name, 0)
	return strings.to_string(text)
}

@(test)
copies_keep_modes_times_and_links :: proc(t: ^testing.T) {
	folder := test_folder()
	make_tree(t, folder, "tree")
	before := shown_tree(t, folder, "tree")
	testing.expect_value(t, strings.count(before, "\n"), 8)
	for on in WAYS {
		testing.expect_value(t, done(start(.Copy, folder, "tree", "copy"), folder, on), "")
		testing.expect_value(t, shown_tree(t, folder, "copy"), before)
		testing.expect_value(t, done(start(.Move, folder, "copy", "moved"), folder, on), "")
		testing.expect_value(t, shown_tree(t, folder, "moved"), before)
		testing.expect_value(t, names_in(t, folder), "moved/ tree/")

		// Nothing's replaced unless that's asked for, and then a whole directory is, by a file too.
		testing.expect_value(t, done(start(.Copy, folder, "tree", "moved"), folder, on), "can't copy to moved: File exists")
		unlock_tree(folder, "moved")
		testing.expect_value(t, done(start(.Copy, folder, "tree/fifo", "moved", replace = true), folder, on), "")
		testing.expect_value(t, names_in(t, folder), "moved tree/")
		testing.expect_value(t, done(start(.Remove, folder, "moved"), folder, on), "")
	}
}

@(test)
copies_what_says_it_is_empty :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		folder := test_folder()
		from, to := program_text("/proc/self/limits"), path_in(folder, "limits")
		testing.expect_value(t, done(sl_fs_job_new(i64(Job_Kind.Copy), from, to, 0, false)), "")
		testing.expect(t, strings.has_prefix(said(sl_read_file(to, true, nil).text), "Limit "))
		release(from)
	}
}

// Under a name of its own until it's whole, which is removed if it's stopped first, whether the steps that do that are run or it's just freed.
@(test)
a_stopped_copy_leaves_nothing :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 20 * time.Second)
	folder := test_folder()
	make_tree(t, folder, "tree")
	big := libc.open(fmt.ctprintf("%s/tree/zeros", folder), {.WRONLY, .CREAT}, mode_of(0o600))
	libc.ftruncate(big, 3 * STEP_BYTES) // and a step copies one
	libc.close(big)
	for stopped_after in 1 ..= 2 do for undone in ([?]bool{true, false}) {
		job := start(.Copy, folder, "tree", "copy")
		for _ in 0 ..< stopped_after do testing.expect(t, sl_fs_job_run(job, nil))
		testing.expect(t, sl_fs_job_begun(job) && sl_fs_job_reports(job) && !sl_fs_job_counting(job))
		testing.expect(t, sl_fs_job_bytes(job) > 0 && sl_fs_job_bytes(job) < sl_fs_job_total_bytes(job))
		testing.expect(t, strings.has_prefix(names_in(t, folder), ".copy.sloppy-partial-"))
		if undone {
			sl_fs_job_undo(job)
			testing.expect(t, !sl_fs_job_reports(job))
			for sl_fs_job_run(job, nil) {}
			testing.expect_value(t, names_in(t, folder), "tree/")
			testing.expect_value(t, said(sl_fs_job_error(job)), "")
		}
		sl_fs_job_free(job)
		testing.expect_value(t, names_in(t, folder), "tree/")
	}
}

@(test)
says_why_a_job_could_not :: proc(t: ^testing.T) {
	folder := test_folder()
	make_tree(t, folder, "tree")
	Case :: struct {
		kind:           Job_Kind,
		from, to, want: string,
		number:         i64,
	}
	cases := []Case {
		{.Info, "no", "", "can't look at no: No such file or directory", 0},
		{.List, "tree/link", "", "can't list tree/link: Not a directory", 0},
		{.Mode, "tree/link", "", "can't change the mode of tree/link: Invalid argument", 0o10000},
		{.Mode, "tree/broken link", "", "can't change the mode of tree/broken link: No such file or directory", 0o600},
		{.Remove, "no", "", "can't remove no: No such file or directory", 0},
		{.Remove, "tree/..", "", "can't remove tree/..: a path that ends in `.` or `..` isn't removed", 0},
		{.Copy, "no", "b", "can't copy no: No such file or directory", 0},
		{.Copy, "tree", "no/b", "can't copy to no/b: No such file or directory", 0},
		{.Copy, "tree", "tree/read-only/../copy", "can't copy tree: a directory can't go inside itself", 0},
		{.Move, "tree", "tree/", "can't move tree: it's the same file as where it's going", 0},
		{.Move, "tree\x00", "b", "can't move tree: Invalid argument", 0},
		{.Move, "tree", "b\x00", "can't move to b: Invalid argument", 0},
	}
	for on in WAYS do for c in cases do testing.expect_value(t, done(start(c.kind, folder, c.from, c.to, number = c.number), folder, on), c.want)
}

// Only asked, and never tried.
@(test)
never_removes_the_whole_file_system :: proc(t: ^testing.T) {
	folder := test_folder()
	link := fmt.ctprintf("%s/link", folder)
	libc.symlink("/", link)
	for path in ([?]cstring{"/", "//", "///", "/.", "/..", "/../", "..", ".", "./", "a/..", "", fmt.ctprintf("%s/", link)}) {
		_, refused := removal_refused(path)
		testing.expectf(t, refused, "%q would be removed", path)
	}
	for path in ([?]cstring{"/tmp", "a", "./a", "../a", "a/", "..a", "...", fmt.ctprint(folder)}) {
		_, refused := removal_refused(path)
		testing.expectf(t, !refused, "%q is refused", path)
	}
}

@(test)
removes_all_it_can_and_names_the_rest :: proc(t: ^testing.T) {
	folder := test_folder()
	make_tree(t, folder, "tree")
	if said(sl_write_file(path_in(folder, "tree/read-only/new"), program_text(""), .Over, nil)) == "" do return // for root, who can remove anything
	error := done(start(.Remove, folder, "tree"), folder)
	testing.expectf(t, strings.has_prefix(error, "can't remove all of tree: tree/read-only/") && strings.count(error, ": Permission denied") == 2, "%q", error)
	testing.expect_value(t, names_in(t, folder, "tree"), "read-only/")
	unlock_tree(folder, "tree")
	for i in 0 ..< 10 do write_here(t, folder, fmt.tprintf("tree/read-only/%d", i), "")
	libc.chmod(fmt.ctprintf("%s/tree/read-only", folder), mode_of(0o500))
	testing.expect(t, strings.has_suffix(done(start(.Remove, folder, "tree"), folder), ": Permission denied, and 7 more"))
	unlock_tree(folder, "tree")
	testing.expect_value(t, done(start(.Remove, folder, "tree"), folder), "")
	testing.expect_value(t, names_in(t, folder), "")
}
