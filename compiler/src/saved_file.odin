#+build !wasi
package sloppy

import "core:c"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"

// A file that's only ever added to, or replaced whole, so what's read from it while another build adds to it stays as it was.

// The file as it is now. What's read of it is fetched then, so one with much that's no longer used costs no more.
saved_file_open :: proc(path: string) -> []u8 {
	data, err := virtual.map_file_from_path(path, {.Read})
	return err == nil ? data : nil
}

// Puts `pieces` after the `size` bytes the file had when it was read, and then `head` at its start, which is what makes them count. Not if
// it isn't the same file any more, or another build is at it: what it adds is as good, and this one's can be added another time.
saved_file_add :: proc(path: string, size: int, was, head: []u8, pieces: ..[]u8) -> bool {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.RDWR, .CLOEXEC})
	if fd < 0 do return false
	defer posix.close(fd)
	if !hold_if_free(fd) do return false
	there: posix.stat_t
	if posix.fstat(fd, &there) != .OK || int(there.st_size) != size do return false
	now: [64]u8
	if len(was) > len(now) || posix.pread(fd, &now[0], len(was), 0) != c.ssize_t(len(was)) || string(now[:len(was)]) != string(was) do return false
	at := size
	for piece in pieces {
		rest := piece
		for len(rest) > 0 {
			n := posix.pwrite(fd, raw_data(rest), len(rest), posix.off_t(at))
			if n <= 0 do return false
			at += int(n)
			rest = rest[n:]
		}
	}
	return posix.pwrite(fd, raw_data(head), len(head), 0) == c.ssize_t(len(head))
}
