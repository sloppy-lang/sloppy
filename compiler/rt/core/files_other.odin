#+build !linux
package core

import "../abi"
import "../libc"

// What files_linux.odin has. Only Linux can be asked for what's in memory, so here every call goes where it would have, and none of the first five has an answer.

@(private)
stat_quick :: proc "contextless" (on: abi.Blocking, path: cstring, info: ^libc.stat_t) -> (error: libc.Errno, answered: bool) {
	return
}

@(private)
open_quick :: proc "contextless" (on: abi.Blocking, path: cstring) -> (fd: libc.FD, size: i64, error: libc.Errno) {
	return -1, 0, nil
}

@(private)
read_quick :: proc "contextless" (on: abi.Blocking, job: ^Read_Job) -> (answered: bool) {
	return
}

@(private)
range_quick :: proc "contextless" (on: abi.Blocking, job: ^Range_Job) -> (answered: bool) {
	return
}

@(private)
read_cached_first :: proc "contextless" (on: abi.Blocking, fd: libc.FD, into: []u8, at: i64) -> (got: int, done: bool) {
	return 0, len(into) == 0
}

@(private)
rename_if_new :: proc "contextless" (from, to: cstring) -> (error: libc.Errno, can: bool) {
	when ODIN_OS == .Darwin {
		RENAME_EXCL :: 4
		if renamex_np(from, to, RENAME_EXCL) == .OK do return .NONE, true
		error = libc.errno()
		return error, error != .ENOTSUP
	} else {
		return .ENOSYS, false
	}
}

when ODIN_OS == .Darwin {
	@(private = "file", default_calling_convention = "c")
	foreign _ {
		renamex_np :: proc(from, to: cstring, flags: u32) -> libc.result ---
	}
}

@(private)
copy_in_kernel :: proc "contextless" (from, to: libc.FD, offset: i64, most: int) -> (n: int, error: libc.Errno) {
	return -1, .ENOSYS
}
