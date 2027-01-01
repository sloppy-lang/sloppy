#+build !wasi
package core

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

import "../abi"
import "../libc"

// The ways a call can go: here, as in a program without tasks, or on a pool, with or without first asking Linux for only what's in memory.
@(private, rodata)
WAYS := [3]abi.Blocking{nil, pool_tried_first, pool}

@(private = "file")
pool :: proc "c" (work: proc "c" (rawptr), argument: rawptr) {
	if work != nil do work(argument)
}

@(private = "file")
pool_tried_first :: proc "c" (work: proc "c" (rawptr), argument: rawptr) {
	if work != nil do work(argument)
	else do (^bool)(argument)^ = true
}

// A folder of the test's own, which goes as the test ends.
@(private, deferred_out = remove_test_folder)
test_folder :: proc(within := "") -> string {
	folder, error := os.make_directory_temp(within, "runtime-test-*", context.allocator)
	fmt.assertf(error == nil, "can't make a folder to test in: %v", error)
	return folder
}

@(private = "file")
remove_test_folder :: proc(folder: string) {
	make_writable(folder)
	os.remove_all(folder)
	delete(folder)
}

// A folder that can't be written to can't be emptied either, and the tests make some.
@(private = "file")
make_writable :: proc(folder: string) {
	libc.chmod(fmt.ctprint(folder), mode_of(0o700))
	entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	for entry in entries do if entry.type == .Directory do make_writable(entry.fullpath)
}

// The path of something in the test's folder, as a program would give it. Who's given it lets go of it.
@(private)
path_in :: proc(folder, name: string) -> ^abi.String {
	return program_text(fmt.tprintf("%s/%s", folder, name) if name != "" else folder)
}

@(private)
program_text :: proc(text: string) -> ^abi.String {
	return sl_string_copy(raw_data(text), i64(len(text)))
}

// What a call gave, without `folder` in it, and it let go of.
@(private)
said :: proc(given: ^abi.String, folder := "") -> string {
	if given == nil do return ""
	defer release(given)
	text := strings.clone(text_of(given), context.temp_allocator)
	if folder != "" do text, _ = strings.replace_all(text, fmt.tprintf("%s/", folder), "", context.temp_allocator)
	return text
}

@(private)
write_here :: proc(t: ^testing.T, folder, name, text: string, loc := #caller_location) {
	testing.expect_value(t, said(sl_write_file(path_in(folder, name), program_text(text), .Over, nil), folder), "", loc)
}

// What's in a directory: its names as `fs.list` has them, with a space between.
@(private)
names_in :: proc(t: ^testing.T, folder: string, name := "", on: abi.Blocking = nil, loc := #caller_location) -> string {
	list: struct {
		using list: abi.String_List,
		inside:     [4]abi.Word(^abi.String),
	}
	list.items, list.cap = raw_data(list.inside[:]), len(list.inside)
	defer if list.items != raw_data(list.inside[:]) do sl_buf_free(list.items) // it has grown out of its first room
	testing.expect_value(t, said(sl_list_dir(path_in(folder, name), true, &list, on), folder), "", loc)
	names := make([]string, list.length, context.temp_allocator)
	for &text, i in names do text = said(list.items[i].value)
	return strings.join(names, " ", context.temp_allocator)
}

@(test)
reads_back_what_it_writes :: proc(t: ^testing.T) {
	folder := test_folder()
	for on in WAYS {
		// Around what the first buffer holds, and the most that's read without waiting.
		for size in ([?]int{0, 1, 65534, 65535, 65536, 262144, 262145, 1000000}) {
			text := strings.repeat("0123456789", size / 10 + 1, context.temp_allocator)[:size]
			testing.expect_value(t, said(sl_write_file(path_in(folder, "a"), program_text(text), .Over, on)), "")
			read := sl_read_file(path_in(folder, "a"), true, on)
			testing.expect_value(t, said(read.error), "")
			testing.expectf(t, said(read.text) == text, "%d bytes came back as something else", size)
			for at in ([?]int{0, 7, size / 2, size, size + 5}) {
				part := sl_read_range(path_in(folder, "a"), i64(at), 262144, on)
				testing.expect_value(t, said(part.error), "")
				testing.expectf(t, said(part.text) == text[min(at, size):min(at + 262144, size)], "%d bytes from %d", size, at)
			}
		}
		write_here(t, folder, "b", "one")
		testing.expect_value(t, said(sl_write_file(path_in(folder, "b"), program_text(", two"), .Append, on)), "")
		testing.expect_value(t, said(sl_write_file(path_in(folder, "b"), program_text("three"), .Create, on), folder), "can't create b: File exists")
		testing.expect_value(t, said(sl_read_file(path_in(folder, "b"), true, on).text), "one, two")
	}
}

@(test)
says_why_it_could_not :: proc(t: ^testing.T) {
	folder := test_folder()
	write_here(t, folder, "file", "\xFF")
	for on in WAYS {
		read :: proc(folder, name: string, on: abi.Blocking) -> string {
			return said(sl_read_file(path_in(folder, name), true, on).error, folder)
		}
		testing.expect_value(t, read(folder, "missing", on), "can't read missing: No such file or directory")
		testing.expect_value(t, read(folder, "file/under", on), "can't read file/under: Not a directory")
		testing.expect_value(t, read(folder, ".", on), "can't read .: Is a directory")
		testing.expect_value(t, read(folder, "file", on), "can't read file: it isn't valid UTF-8 text, so read it with `fs.readBytes`")
		// The system would stop at the NUL, and read what's called `file`.
		testing.expect_value(t, read(folder, "file\x00.txt", on), "can't read file: Invalid argument")
		testing.expect_value(t, said(sl_read_range(path_in(folder, "file"), -1, 1, on).error, folder), "can't read file: Invalid argument")
		testing.expect_value(t, said(sl_fs_mkdir(path_in(folder, "file/under"), on), folder), "can't make file/under: Not a directory")
		testing.expect_value(t, said(sl_fs_remove(path_in(folder, "missing"), on), folder), "can't delete missing: No such file or directory")
		renamed := said(sl_fs_rename(path_in(folder, "missing"), path_in(folder, "b"), on), folder)
		testing.expect_value(t, renamed, "can't rename missing: No such file or directory")
		size: i64
		testing.expect_value(t, said(sl_fs_size(path_in(folder, "missing"), &size, on), folder), "can't look at missing: No such file or directory")
		// A long path is cut short so that the reason fits, and never through a character.
		long := strings.repeat("\u20AC", 400, context.temp_allocator)
		error := said(sl_read_file(program_text(long), true, on).error)
		too_long := libc.strerror(.ENAMETOOLONG) // musl has words of its own for it
		testing.expect_value(t, error, fmt.tprintf("can't read %s\uFFFD: %s", long[:1023], too_long))
	}
}

@(test)
replaces_a_file_in_one_step :: proc(t: ^testing.T) {
	folder := test_folder()
	write_here(t, folder, "real", "before")
	real, link := fmt.ctprintf("%s/real", folder), fmt.ctprintf("%s/link", folder)
	libc.chmod(real, mode_of(0o751))
	libc.symlink("real", link)
	for on in WAYS {
		testing.expect_value(t, said(sl_write_atomic(path_in(folder, "link"), program_text("after"), on)), "")
		testing.expect_value(t, said(sl_read_file(path_in(folder, "real"), true, on).text), "after")
		info: libc.stat_t
		libc.lstat(real, &info)
		testing.expect_value(t, permissions(info.st_mode), mode_of(0o751))
		libc.lstat(link, &info)
		testing.expect(t, libc.S_ISLNK(info.st_mode))
		nowhere := said(sl_write_atomic(path_in(folder, "no/where"), program_text("after"), on), folder)
		testing.expect_value(t, nowhere, "can't write no/where: No such file or directory")
		testing.expect_value(t, names_in(t, folder, on = on), "link real")
	}
}

@(test)
lists_by_name_and_makes_what_is_missing :: proc(t: ^testing.T) {
	folder := test_folder()
	for on in WAYS {
		testing.expect_value(t, said(sl_fs_mkdir(path_in(folder, "b/c//d/"), on)), "")
		testing.expect_value(t, said(sl_fs_mkdir(path_in(folder, "b/c"), on)), "")
		for name in ([?]string{"b.txt", "a", "B", "c", ".hidden"}) do write_here(t, folder, name, "")
		libc.symlink("b", fmt.ctprintf("%s/link", folder)) // which isn't a directory, whatever it leads to
		testing.expect_value(t, names_in(t, folder, on = on), ".hidden B a b.txt b/ c link")
		testing.expect_value(t, names_in(t, folder, "b/c/d", on), "")
		testing.expect(t, sl_path_is_dir(path_in(folder, "link"), on) && !sl_path_is_file(path_in(folder, "link"), on))
		testing.expect(t, sl_path_is_file(path_in(folder, "a"), on) && !sl_path_exists(path_in(folder, "d"), on))
	}
}

@(test)
temporary_ones_are_only_their_owners :: proc(t: ^testing.T) {
	folder := test_folder()
	for on in WAYS do for directory in ([?]bool{false, true}) {
		error: ^abi.String
		made := sl_fs_temp(path_in(folder, ""), program_text("kept-"), directory, &error, on)
		testing.expect_value(t, said(error), "")
		path := said(made)
		testing.expectf(t, strings.has_prefix(path, fmt.tprintf("%s/kept-", folder)) && len(path) == len(folder) + len("/kept-") + 10, "%q", path)
		info: libc.stat_t
		testing.expect(t, libc.lstat(strings.clone_to_cstring(path, context.temp_allocator), &info) == .OK)
		testing.expect_value(t, permissions(info.st_mode), mode_of(0o700 if directory else 0o600))
		testing.expect_value(t, bool(libc.S_ISDIR(info.st_mode)), directory)
	}
}

// What isn't a file is opened on the pool without waiting, and read and written through `sl_fd_io_hook` by the task that asked.
@(test)
what_waits_goes_through_the_hook :: proc(t: ^testing.T) {
	folder := test_folder()
	fifo := fmt.ctprintf("%s/fifo", folder)
	libc.mkfifo(fifo, mode_of(0o600))
	unread := said(sl_write_file(path_in(folder, "fifo"), program_text("x"), .Over, pool), folder)
	NOBODY_READS :: "can't write fifo: Device not configured" when ODIN_OS == .Darwin else "can't write fifo: No such device or address"
	testing.expect_value(t, unread, NOBODY_READS)
	sl_fd_io_hook = proc "c" (fd: i32, bytes: rawptr, len: uint, write: bool) -> i64 {
		if bytes == nil do return 0
		for {
			ready := libc.pollfd{libc.FD(fd), {.OUT} if write else {.IN}, {}}
			libc.poll(&ready, 1, -1)
			if len == 0 do return 0
			some, text := min(len, 5), ([^]u8)(bytes) // as less than what's asked is an answer too
			n := libc.write(libc.FD(fd), text, some) if write else libc.read(libc.FD(fd), text, some)
			// Linux can say that a FIFO has hung up while its writer is still opening it, and then there's nothing to read yet.
			if n >= 0 || libc.errno() != .EAGAIN do return i64(n)
		}
	}
	other_end := thread.create_and_start_with_poly_data(fifo, proc(fifo: cstring) {
		fd := libc.open(fifo, {.WRONLY}) // which waits for the reader: what's written before there's one goes when this closes it
		libc.write(fd, raw_data(string("from the other end")), 18)
		libc.close(fd)
	})
	read := sl_read_file(path_in(folder, "fifo"), true, pool)
	testing.expect_value(t, said(read.error), "")
	testing.expect_value(t, said(read.text), "from the other end")
	thread.destroy(other_end)
}
