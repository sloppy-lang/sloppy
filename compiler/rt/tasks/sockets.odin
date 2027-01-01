package tasks

import "../abi"
import "../core"
import "../libc"

// What's said of a socket here and not by a system call. A package's C has the rest in tasks.h, where each is just the call it's named for, except in the
// program of a simulated test. Those are in sim_net.odin.

// What became of a connect that had to wait: 0, or why not.
@(export)
sl_io_error :: proc "c" (fd: i32) -> i32 {
	when WASI {
		return i32(libc.Errno.ENOTSUP)
	} else {
		failed: i32
		size := libc.socklen_t(size_of(failed))
		if libc.getsockopt(libc.FD(fd), libc.SOL_SOCKET, .ERROR, &failed, &size) != .OK do return i32(libc.errno())
		return failed
	}
}

// How much written to the socket the other end hasn't taken yet, or -1 where the system can't say. Linux has what's queued that the other end hasn't
// acknowledged, for TCP, or hasn't read, for a Unix socket as a simulated test has. macOS has what's in the socket's buffer. Either goes down as the other end
// takes it.
@(export)
sl_io_unsent :: proc "c" (fd: i32) -> i64 {
	when ODIN_OS == .Linux {
		queued: i32
		return libc.ioctl(libc.FD(fd), libc.TIOCOUTQ, &queued) == 0 ? i64(queued) : -1
	} else when ODIN_OS == .Darwin {
		SO_NWRITE :: libc.Sock_Option(0x1024)
		queued: i32
		size := libc.socklen_t(size_of(queued))
		return libc.getsockopt(libc.FD(fd), libc.SOL_SOCKET, SO_NWRITE, &queued, &size) == .OK ? i64(queued) : -1
	} else {
		return -1
	}
}

// For a connect that said EINPROGRESS: waits until it's connected, or has failed with `failed` saying why, or until the deadline. A wake while it's still
// connecting, which `sl_io_error` doesn't tell from a connection, waits again.
@(export)
sl_fd_wait_connect :: proc "c" (fd: i32, deadline_ns: u64, failed: ^i32) -> abi.Fd_Wait {
	failed^ = 0
	for {
		waited := sl_fd_wait(fd, true, deadline_ns)
		if waited != .Ready do return waited
		failed^ = sl_io_error(fd)
		if failed^ != 0 do return waited
		when WASI {
			return waited
		} else {
			peer: libc.sockaddr_storage = ---
			size := libc.socklen_t(size_of(peer))
			if io_getpeername(fd, (^libc.sockaddr)(&peer), &size) == 0 do return waited
			if why := libc.errno(); why != .ENOTCONN {
				failed^ = i32(why)
				return waited
			}
		}
	}
}

// The two of a socket's calls that the runtime makes itself.
when core.SIM {
	@(private)
	io_getpeername :: proc "contextless" (fd: i32, into: ^libc.sockaddr, length: ^libc.socklen_t) -> i32 {
		return sl_io_getpeername(fd, into, length)
	}

	@(private)
	io_sendfile :: proc "contextless" (fd, file: i32, at: ^i64, length: uint) -> i64 {
		return sl_io_sendfile(fd, file, at, length)
	}
} else when !WASI {
	@(private)
	io_getpeername :: proc "contextless" (fd: i32, into: ^libc.sockaddr, length: ^libc.socklen_t) -> i32 {
		return i32(libc.getpeername(libc.FD(fd), into, length))
	}

	// Bytes of a file to a stream socket, which the kernel moves without them passing through the program. It raises SIGPIPE, as there's no flag to ask it not
	// to.
	@(private)
	io_sendfile :: proc "contextless" (fd, file: i32, at: ^i64, length: uint) -> i64 {
		when ODIN_OS == .Linux {
			return i64(libc.sendfile(libc.FD(fd), libc.FD(file), (^libc.off_t)(at), length))
		} else {
			libc.errno(.ENOSYS)
			return -1
		}
	}
}
