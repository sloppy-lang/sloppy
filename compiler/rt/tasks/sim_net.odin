#+build linux, darwin
package tasks

import "../core"
import "../libc"

// A simulated test's network: what tasks.h has in place of each system call on a stream socket.
//
// A socket here is the system's own, between two ends in this process, named after the port it was asked for. So nothing leaves the process, two tests can't
// meet, and a port is free however many runs want it. The system still holds what's been written and says who can read, so the libraries above run as they do
// against a real peer. What's simulated is the rest: the clock, whose turn it is, and reads and writes that take less than they were offered. One address is as
// good as another here, so a name is only a port.

@(private = "file")
Sim_Socket :: struct {
	made:      bool,
	shut:      bool, // it's been shut down, which a listener of the system's own kind doesn't say the way TCP's does
	port:      u16, // 0 while it has none
	peer_port: u16,
}

@(private = "file", thread_local = "localexec")
sim_sockets: []Sim_Socket // by descriptor
@(private = "file", thread_local = "localexec")
sim_next_port: u16

@(private)
sim_net_clear :: proc "contextless" () {
	sim_next_port = 40000
	for &socket in sim_sockets do socket = {}
}

@(private = "file")
sim_socket :: proc "contextless" (fd: i32) -> ^Sim_Socket {
	if int(fd) >= len(sim_sockets) {
		room := max(len(sim_sockets), 64)
		for room <= int(fd) do room *= 2
		grow(&sim_sockets, room)
	}
	return &sim_sockets[fd]
}

// Whether it's one of these, and not a descriptor of something real.
@(private)
sim_made :: proc "contextless" (fd: i32) -> bool {
	return sim.on && fd >= 0 && int(fd) < len(sim_sockets) && sim_sockets[fd].made
}

@(private = "file")
sim_free_port :: proc "contextless" () -> u16 {
	defer sim_next_port += 1
	return sim_next_port
}

// An IPv6 address has its port in the same place as an IPv4 one, which is all that's read of either.
@(private = "file")
port_of :: proc "contextless" (address: ^libc.sockaddr) -> u16 {
	return u16((^libc.sockaddr_in)(address).sin_port)
}

// Linux has names that aren't files, which go when the socket does. Elsewhere it's a file, short enough for the 104 bytes a path gets on macOS.
@(private = "file")
sim_name :: proc "contextless" (port: u16) -> (name: libc.sockaddr_un, size: libc.socklen_t) {
	name.sun_family = .UNIX
	when ODIN_OS == .Linux {
		path := name.sun_path[1:]
		length := libc.snprintf(raw_data(path), len(path), "sloppy-sim-%d-%llu-%u", i32(libc.getpid()), sim.seed, u32(port))
		return name, libc.socklen_t(offset_of(libc.sockaddr_un, sun_path) + 1 + uintptr(length))
	} else {
		libc.snprintf(raw_data(name.sun_path[:]), len(name.sun_path), "/tmp/sloppy-sim-%d-%llu-%u", i32(libc.getpid()), sim.seed, u32(port))
		return name, size_of(name)
	}
}

@(export = core.SIM)
sl_io_socket :: proc "c" (family, type: i32) -> i32 {
	if !sim.on do return i32(libc.socket(libc.AF(family), libc.Sock(type)))
	if type != i32(libc.Sock.STREAM) { // a datagram is sent to an address, and there are none here
		libc.errno(.EPROTONOSUPPORT)
		return -1
	}
	fd := i32(libc.socket(.UNIX, .STREAM))
	if fd >= 0 do sim_socket(fd)^ = {made = true}
	return fd
}

@(export = core.SIM)
sl_io_bind :: proc "c" (fd: i32, at: ^libc.sockaddr, length: libc.socklen_t) -> i32 {
	if !sim_made(fd) do return i32(libc.bind(libc.FD(fd), at, length))
	port := port_of(at)
	if port == 0 do port = sim_free_port()
	name, size := sim_name(port)
	when ODIN_OS != .Linux do libc.unlink(cstring(raw_data(name.sun_path[:])))
	if libc.bind(libc.FD(fd), (^libc.sockaddr)(&name), size) != .OK do return -1
	sim_socket(fd).port = port
	return 0
}

@(export = core.SIM)
sl_io_listen :: proc "c" (fd, backlog: i32) -> i32 {
	return i32(libc.listen(libc.FD(fd), backlog))
}

@(export = core.SIM)
sl_io_connect :: proc "c" (fd: i32, to: ^libc.sockaddr, length: libc.socklen_t) -> i32 {
	if !sim_made(fd) do return i32(libc.connect(libc.FD(fd), to, length))
	port := port_of(to)
	name, size := sim_name(port)
	if libc.connect(libc.FD(fd), (^libc.sockaddr)(&name), size) != .OK {
		if libc.errno() == .ENOENT do libc.errno(.ECONNREFUSED) // nobody's listening, said the way a file says it
		return -1
	}
	s := sim_socket(fd)
	s.peer_port = port
	if s.port == 0 do s.port = sim_free_port()
	return 0
}

@(export = core.SIM)
sl_io_accept :: proc "c" (fd: i32) -> i32 {
	return sim_accepted(fd, i32(libc.accept(libc.FD(fd), nil, nil)))
}

when ODIN_OS == .Linux {
	// It doesn't block, and closes on exec, already.
	@(export = core.SIM)
	sl_io_accept_ready :: proc "c" (fd: i32) -> i32 {
		return sim_accepted(fd, i32(libc.accept4(libc.FD(fd), nil, nil, libc.SOCK_NONBLOCK | libc.SOCK_CLOEXEC)))
	}
}

@(private = "file")
sim_accepted :: proc "contextless" (fd, taken: i32) -> i32 {
	if !sim_made(fd) do return taken
	if taken >= 0 {
		port := sim_socket(fd).port
		sim_socket(taken)^ = {made = true, port = port, peer_port = sim_free_port()}
	} else if libc.errno() == .EAGAIN && sim_socket(fd).shut {
		// A TCP listener that's been shut down refuses with EINVAL, which is how a server hears it's been stopped. This kind only says there's nobody yet, for
		// good.
		libc.errno(.EINVAL)
	}
	return taken
}

@(export = core.SIM)
sl_io_getsockname :: proc "c" (fd: i32, into: ^libc.sockaddr, length: ^libc.socklen_t) -> i32 {
	if !sim_made(fd) do return i32(libc.getsockname(libc.FD(fd), into, length))
	sim_address(sim_socket(fd).port, into, length)
	return 0
}

@(export = core.SIM)
sl_io_getpeername :: proc "c" (fd: i32, into: ^libc.sockaddr, length: ^libc.socklen_t) -> i32 {
	if !sim_made(fd) do return i32(libc.getpeername(libc.FD(fd), into, length))
	port := sim_socket(fd).peer_port
	if port == 0 {
		libc.errno(.ENOTCONN)
		return -1
	}
	sim_address(port, into, length)
	return 0
}

// The address with that port, as the system would say it.
@(private = "file")
sim_address :: proc "contextless" (port: u16, into: ^libc.sockaddr, length: ^libc.socklen_t) {
	address := libc.sockaddr_in {
		sin_family = .INET,
		sin_port   = u16be(port),
		sin_addr   = {s_addr = libc.INADDR_LOOPBACK},
	}
	libc.memcpy(into, &address, uint(min(length^, size_of(address))))
	length^ = size_of(address)
}

// One time in four, less is taken than there was room for, as a network may do. The reactor only says when a socket changes, and this one hasn't: the rest is
// still there. So it's marked ready again, or whoever waits for more would wait for good.
@(private = "file")
sim_less :: proc "contextless" (fd: i32, most: uint, write: bool) -> uint {
	if most < 2 || !sim_made(fd) || sim_random() % 4 != 0 do return most
	if int(fd) < len(scheduler.fds) && scheduler.fds[fd].registered {
		if write do scheduler.fds[fd].write_ready = true
		else do scheduler.fds[fd].read_ready = true
	}
	return 1 + uint(sim_random() % u64(most - 1))
}

@(export = core.SIM)
sl_io_read :: proc "c" (fd: i32, into: [^]u8, room: uint) -> i64 {
	return i64(libc.read(libc.FD(fd), into, sim_less(fd, room, false)))
}

@(export = core.SIM)
sl_io_peek :: proc "c" (fd: i32, into: [^]u8, room: uint) -> i64 {
	return i64(libc.recv(libc.FD(fd), into, room, {.PEEK, .DONTWAIT}))
}

@(export = core.SIM)
sl_io_write :: proc "c" (fd: i32, from: [^]u8, length: uint) -> i64 {
	return i64(libc.send(libc.FD(fd), from, sim_less(fd, length, true), {.NOSIGNAL}))
}

// Several pieces at once go as they are, or as some of the first of them.
@(export = core.SIM)
sl_io_sendmsg :: proc "c" (fd: i32, message: ^libc.msghdr) -> i64 {
	if message.msg_iovlen > 0 && message.msg_iov[0].iov_len > 1 {
		first := message.msg_iov[0]
		some := sim_less(fd, first.iov_len, true)
		if some < first.iov_len do return i64(libc.send(libc.FD(fd), first.iov_base, some, {.NOSIGNAL}))
	}
	return i64(libc.sendmsg(libc.FD(fd), message, {.NOSIGNAL}))
}

@(export = core.SIM)
sl_io_write_more :: proc "c" (fd: i32, from: [^]u8, length: uint) -> i64 {
	return sl_io_write(fd, from, length)
}

// The file is read here and written as any write is, so a peer gets it in the pieces a simulated network makes. What a piece doesn't get written is read again
// next time, as the system's own call leaves `at` after only what went.
@(export = core.SIM)
sl_io_sendfile :: proc "c" (fd, file: i32, at: ^i64, length: uint) -> i64 {
	@(thread_local)
	piece: [16384]u8 // not on the stack, which is a task's
	got := libc.pread(libc.FD(file), raw_data(piece[:]), min(length, len(piece)), libc.off_t(at^))
	if got <= 0 do return i64(got)
	sent := sl_io_write(fd, raw_data(piece[:]), uint(got))
	if sent > 0 do at^ += sent
	return sent
}

@(export = core.SIM)
sl_io_shutdown :: proc "c" (fd, how: i32) -> i32 {
	if sim_made(fd) do sim_socket(fd).shut = true
	return i32(libc.shutdown(libc.FD(fd), libc.Shut(how)))
}

@(export = core.SIM)
sl_io_close :: proc "c" (fd: i32) -> i32 {
	if sim_made(fd) {
		s := sim_socket(fd)
		when ODIN_OS != .Linux {
			// Only the one that listens there has the file: what it accepted has the port too.
			bound: libc.sockaddr_un
			size := libc.socklen_t(size_of(bound))
			if s.port != 0 && libc.getsockname(libc.FD(fd), (^libc.sockaddr)(&bound), &size) == .OK && bound.sun_path[0] != 0 {
				name, _ := sim_name(s.port)
				libc.unlink(cstring(raw_data(name.sun_path[:])))
			}
		}
		s^ = {}
	}
	return i32(libc.close(libc.FD(fd)))
}
