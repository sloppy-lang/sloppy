#+build linux, darwin
// What the runtime asks of the system's C library and of the kernel, by the names that `core:c/libc` and `core:sys/posix` have. Neither of those builds for WASI, and
// wasi.odin declares the same names there, so the rest of the runtime imports this package in place of both. What neither of them has is declared here, and so is what
// one of them has wrong.
package rt_libc

import "core:c"
import "core:c/libc"
import "core:sys/posix"

FD :: posix.FD
STDIN_FILENO :: posix.STDIN_FILENO
STDOUT_FILENO :: posix.STDOUT_FILENO
STDERR_FILENO :: posix.STDERR_FILENO
result :: posix.result

// Errors. `errno()` says the last one, and `errno(.NONE)` sets it. On macOS, EOPNOTSUPP is 102, and this has ENOTSUP's number for it, so it's only for Linux's calls.
Errno :: posix.Errno
errno :: posix.errno
strerror :: posix.strerror

// Memory
malloc :: libc.malloc
calloc :: libc.calloc
realloc :: libc.realloc
free :: libc.free
aligned_alloc :: libc.aligned_alloc
memchr :: libc.memchr
memcmp :: libc.memcmp
memcpy :: libc.memcpy
memmove :: libc.memmove

Prot_Flags :: posix.Prot_Flags
Prot_Flag_Bits :: posix.Prot_Flag_Bits
PROT_NONE :: posix.PROT_NONE
MAP_FAILED :: posix.MAP_FAILED
munmap :: posix.munmap
mprotect :: posix.mprotect

// With what a task's stack is mapped with besides. macOS has no flag for a stack, and needs none.
when ODIN_OS == .Linux {
	Map_Flag_Bits :: enum c.int {
		SHARED    = 0,
		PRIVATE   = 1,
		FIXED     = 4,
		ANONYMOUS = 5,
		NORESERVE = 14,
		STACK     = 17,
	}
	MAP_STACK :: Map_Flags{.STACK}
} else {
	Map_Flag_Bits :: enum c.int {
		SHARED    = 0,
		PRIVATE   = 1,
		FIXED     = 4,
		NORESERVE = 6,
		ANONYMOUS = 12,
	}
	MAP_STACK :: Map_Flags{}
}
Map_Flags :: bit_set[Map_Flag_Bits;c.int]
MADV_DONTNEED :: 4

// Text and numbers
isalnum :: libc.isalnum
strlen :: libc.strlen
strchr :: libc.strchr
strrchr :: libc.strrchr
strcmp :: libc.strcmp
strncmp :: libc.strncmp
strcpy :: libc.strcpy
strncpy :: libc.strncpy
strcspn :: libc.strcspn
strpbrk :: libc.strpbrk
atoi :: libc.atoi
strtod :: libc.strtod
strtof :: libc.strtof
strtol :: libc.strtol
strtoll :: libc.strtoll
strtoul :: libc.strtoul
strtoull :: libc.strtoull
FNM_Flags :: posix.FNM_Flags
FNM_Flag_Bits :: posix.FNM_Flag_Bits
FNM_NOMATCH :: posix.FNM_NOMATCH
fnmatch :: posix.fnmatch

// Streams
FILE :: libc.FILE
EOF :: libc.EOF
Whence :: libc.Whence
_IOFBF :: libc._IOFBF
_IOLBF :: libc._IOLBF
_IONBF :: libc._IONBF
fopen :: libc.fopen
fdopen :: posix.fdopen
tmpfile :: libc.tmpfile
open_memstream :: posix.open_memstream
fclose :: libc.fclose
fflush :: libc.fflush
ferror :: libc.ferror
feof :: libc.feof
fgetc :: libc.fgetc
fgets :: libc.fgets
getline :: posix.getline
fread :: libc.fread
fputc :: libc.fputc
fwrite :: libc.fwrite
fseek :: libc.fseek
ftell :: libc.ftell
rewind :: libc.rewind
setvbuf :: libc.setvbuf
fileno :: posix.fileno
flockfile :: posix.flockfile
funlockfile :: posix.funlockfile
printf :: libc.printf
fprintf :: libc.fprintf
dprintf :: posix.dprintf
sprintf :: posix.sprintf
snprintf :: libc.snprintf
sscanf :: libc.sscanf
fscanf :: libc.fscanf
popen :: posix.popen
pclose :: posix.pclose

// Files. ARM64's Linux has numbers of its own for two of the flags, which `core:sys/posix` gives x86's.
when ODIN_OS == .Linux {
	O_Flag_Bits :: enum c.int {
		WRONLY    = 0,
		RDWR      = 1,
		CREAT     = 6,
		EXCL      = 7,
		NOCTTY    = 8,
		TRUNC     = 9,
		APPEND    = 10,
		NONBLOCK  = 11,
		DSYNC     = 12,
		DIRECTORY = 14 when ODIN_ARCH == .arm64 else 16,
		NOFOLLOW  = 15 when ODIN_ARCH == .arm64 else 17,
		CLOEXEC   = 19,
		PATH      = 21,
	}
	O_Flags :: bit_set[O_Flag_Bits;c.int]
} else {
	O_Flags :: posix.O_Flags
	O_Flag_Bits :: posix.O_Flag_Bits
}
FCNTL_Cmd :: posix.FCNTL_Cmd
FD_CLOEXEC :: posix.FD_CLOEXEC
AT_Flags :: posix.AT_Flags
AT_Flag_Bits :: posix.AT_Flag_Bits
AT_FDCWD :: posix.AT_FDCWD
off_t :: posix.off_t
mode_t :: posix.mode_t
Mode_Bits :: posix.Mode_Bits
dev_t :: posix.dev_t
ino_t :: posix.ino_t
stat_t :: posix.stat_t
S_IFMT :: posix.S_IFMT
S_IFDIR :: posix.S_IFDIR
S_IFREG :: posix.S_IFREG
S_IFLNK :: posix.S_IFLNK
S_ISCHR :: posix.S_ISCHR
S_ISDIR :: posix.S_ISDIR
S_ISFIFO :: posix.S_ISFIFO
S_ISLNK :: posix.S_ISLNK
S_ISREG :: posix.S_ISREG
S_ISSOCK :: posix.S_ISSOCK
UTIME_NOW :: 0x3fffffff when ODIN_OS == .Linux else -1
UTIME_OMIT :: 0x3ffffffe when ODIN_OS == .Linux else -2
fcntl :: posix.fcntl
close :: posix.close
read :: posix.read
pread :: posix.pread
write :: posix.write
pwrite :: posix.pwrite
lseek :: posix.lseek
fsync :: posix.fsync
ftruncate :: posix.ftruncate
stat :: posix.stat
fstat :: posix.fstat
lstat :: posix.lstat
fstatat :: posix.fstatat
chmod :: posix.chmod
fchmod :: posix.fchmod
fchmodat :: posix.fchmodat
mkdir :: posix.mkdir
mkfifo :: posix.mkfifo
mknod :: posix.mknod
symlink :: posix.symlink
readlink :: posix.readlink
readlinkat :: posix.readlinkat
unlink :: posix.unlink
unlinkat :: posix.unlinkat
rename :: libc.rename
remove :: libc.remove
getcwd :: posix.getcwd
futimens :: posix.futimens
utimensat :: posix.utimensat
statvfs_t :: posix.statvfs_t
statvfs :: posix.statvfs
isatty :: posix.isatty

DIR :: posix.DIR
D_Type :: posix.D_Type
dirent :: posix.dirent
opendir :: posix.opendir
fdopendir :: posix.fdopendir
readdir :: posix.readdir
closedir :: posix.closedir
dirfd :: posix.dirfd

// Waiting
nfds_t :: posix.nfds_t
Poll_Event :: posix.Poll_Event
Poll_Event_Bits :: posix.Poll_Event_Bits
pollfd :: posix.pollfd
poll :: posix.poll
fd_set :: posix.fd_set
FD_ZERO :: posix.FD_ZERO
FD_SET :: posix.FD_SET
select :: posix.select

// Time
time_t :: posix.time_t
timespec :: posix.timespec
timeval :: posix.timeval
Clock :: posix.Clock
clock_gettime :: posix.clock_gettime
nanosleep :: posix.nanosleep

// The process, and others
pid_t :: posix.pid_t
SC :: posix.SC
abort :: libc.abort
atexit :: libc.atexit
exit :: libc.exit
_exit :: posix._exit
getenv :: libc.getenv
setenv :: posix.setenv
qsort :: libc.qsort
sysconf :: posix.sysconf
getpid :: posix.getpid
fork :: posix.fork
pipe :: posix.pipe
dup :: posix.dup
dup2 :: posix.dup2
Wait_Flags :: posix.Wait_Flags
Wait_Flag_Bits :: posix.Wait_Flag_Bits
waitpid :: posix.waitpid
WIFEXITED :: posix.WIFEXITED
WEXITSTATUS :: posix.WEXITSTATUS
WTERMSIG :: posix.WTERMSIG
rlimit :: posix.rlimit
Resource :: posix.Resource
getrlimit :: posix.getrlimit
setrlimit :: posix.setrlimit

// `core:sys/posix`'s says that an exit with 0 was a signal, as its subtraction has a sign where C's has none.
WIFSIGNALED :: #force_inline proc "contextless" (status: c.int) -> bool {
	return u32(status & 0xffff) - 1 < 0xff
}

// Signals
Signal :: posix.Signal
Sig :: posix.Sig
SIG_DFL :: posix.SIG_DFL
SIG_IGN :: posix.SIG_IGN
SA_Flags :: posix.SA_Flags
SA_Flags_Bits :: posix.SA_Flags_Bits
SS_Flags :: posix.SS_Flags
SS_Flag_Bits :: posix.SS_Flag_Bits
sigset_t :: posix.sigset_t
siginfo_t :: posix.siginfo_t
sigaction_t :: posix.sigaction_t
stack_t :: posix.stack_t
kill :: posix.kill
raise :: posix.raise
strsignal :: posix.strsignal
sigaction :: posix.sigaction
sigaltstack :: posix.sigaltstack
sigemptyset :: posix.sigemptyset
sigfillset :: posix.sigfillset
sigaddset :: posix.sigaddset
sigdelset :: posix.sigdelset
sigismember :: posix.sigismember
sigpending :: posix.sigpending
pthread_sigmask :: posix.pthread_sigmask

// Threads. The runtime's locks are `core:sync`'s, so there are none here.
pthread_t :: posix.pthread_t
pthread_create :: posix.pthread_create
pthread_detach :: posix.pthread_detach

// Sockets
AF :: posix.AF
Sock :: posix.Sock
Protocol :: posix.Protocol
Shut :: posix.Shut
Sock_Option :: posix.Sock_Option
SOL_SOCKET :: posix.SOL_SOCKET
socklen_t :: posix.socklen_t
sockaddr :: posix.sockaddr
sockaddr_in :: posix.sockaddr_in
sockaddr_un :: posix.sockaddr_un
sockaddr_storage :: posix.sockaddr_storage
in_addr :: posix.in_addr
in_addr_t :: posix.in_addr_t
in_port_t :: posix.in_port_t
iovec :: posix.iovec
writev :: posix.writev
msghdr :: posix.msghdr
socket :: posix.socket
bind :: posix.bind
listen :: posix.listen
accept :: posix.accept
connect :: posix.connect
shutdown :: posix.shutdown
getpeername :: posix.getpeername
getsockname :: posix.getsockname
getsockopt :: posix.getsockopt
setsockopt :: posix.setsockopt

INADDR_LOOPBACK :: 0x7f000001

// With two that aren't POSIX's. macOS has no flag that says more follows, and the first of two sends is a packet of its own there.
when ODIN_OS == .Linux {
	Msg_Flag_Bits :: enum c.int {
		PEEK     = 1,
		DONTWAIT = 6,
		NOSIGNAL = 14,
		MORE     = 15,
	}
	MSG_MORE :: Msg_Flags{.MORE}
} else {
	Msg_Flag_Bits :: enum c.int {
		PEEK     = 1,
		DONTWAIT = 7,
		NOSIGNAL = 19,
	}
	MSG_MORE :: Msg_Flags{}
}
Msg_Flags :: bit_set[Msg_Flag_Bits;c.int]

@(default_calling_convention = "c")
foreign _ {
	@(link_name = "stdin" when ODIN_OS == .Linux else "__stdinp")
	stdin: ^FILE
	@(link_name = "stdout" when ODIN_OS == .Linux else "__stdoutp")
	stdout: ^FILE
	@(link_name = "stderr" when ODIN_OS == .Linux else "__stderrp")
	stderr: ^FILE
	environ: [^]cstring

	memset :: proc(s: rawptr, byte: c.int, n: c.size_t) -> rawptr ---
	fputs :: proc(s: cstring, stream: ^FILE) -> c.int ---
	strstr :: proc(s, what: cstring) -> cstring ---
	strncasecmp :: proc(s1, s2: cstring, n: c.size_t) -> c.int ---
	strdup :: proc(s: cstring) -> cstring ---
	strndup :: proc(s: cstring, n: c.size_t) -> cstring ---
	memmem :: proc(s: rawptr, n: c.size_t, what: rawptr, what_n: c.size_t) -> rawptr ---

	open :: proc(path: cstring, flags: O_Flags, #c_vararg mode: ..mode_t) -> FD ---
	openat :: proc(fd: FD, path: cstring, flags: O_Flags, #c_vararg mode: ..mode_t) -> FD ---
	mmap :: proc(addr: rawptr, len: c.size_t, prot: Prot_Flags, flags: Map_Flags, fd: FD = -1, off: off_t = 0) -> rawptr ---
	madvise :: proc(addr: rawptr, len: c.size_t, advice: c.int) -> result ---
	recv :: proc(socket: FD, buffer: rawptr, length: c.size_t, flags: Msg_Flags) -> c.ssize_t ---
	send :: proc(socket: FD, buffer: rawptr, length: c.size_t, flags: Msg_Flags) -> c.ssize_t ---
	sendmsg :: proc(socket: FD, message: ^msghdr, flags: Msg_Flags) -> c.ssize_t ---
	ioctl :: proc(fd: FD, request: c.ulong, #c_vararg args: ..any) -> c.int ---
	getentropy :: proc(buffer: rawptr, length: c.size_t) -> result ---
}

when ODIN_OS == .Linux {
	realpath :: posix.realpath

	_SC_NPROCESSORS_ONLN :: SC(84)
	CLOCK_MONOTONIC_COARSE :: Clock(6)
	TIOCOUTQ :: 0x5411
	// Of `Sock`'s, for `accept4` and `socket`.
	SOCK_NONBLOCK :: 0o4000
	SOCK_CLOEXEC :: 0o2000000

	Epoll_Event_Bits :: enum u32 {
		IN      = 0,
		OUT     = 2,
		ERR     = 3,
		HUP     = 4,
		RDHUP   = 13,
		ONESHOT = 30,
		ET      = 31,
	}
	Epoll_Events :: bit_set[Epoll_Event_Bits;u32]
	epoll_data :: struct #raw_union {
		ptr: rawptr,
		fd:  FD,
		u32: u32,
		u64: u64,
	}
	// Packed on x86-64, so a 32-bit program's is the same.
	when ODIN_ARCH == .amd64 {
		epoll_event :: struct #packed {
			events: Epoll_Events,
			data:   epoll_data,
		}
	} else {
		epoll_event :: struct {
			events: Epoll_Events,
			data:   epoll_data,
		}
	}
	EPOLL_CLOEXEC :: 0o2000000
	EPOLL_CTL_ADD :: 1
	EPOLL_CTL_DEL :: 2
	EPOLL_CTL_MOD :: 3
	EFD_CLOEXEC :: 0o2000000
	EFD_NONBLOCK :: 0o4000

	@(default_calling_convention = "c")
	foreign _ {
		accept4 :: proc(socket: FD, address: ^sockaddr, address_len: ^socklen_t, flags: c.int) -> FD ---
		epoll_create1 :: proc(flags: c.int) -> FD ---
		epoll_ctl :: proc(epoll: FD, op: c.int, fd: FD, event: ^epoll_event) -> result ---
		epoll_wait :: proc(epoll: FD, events: [^]epoll_event, max: c.int, timeout: c.int) -> c.int ---
		eventfd :: proc(first: c.uint, flags: c.int) -> FD ---
		prctl :: proc(option: c.int, #c_vararg args: ..any) -> c.int ---
		sched_getaffinity :: proc(pid: pid_t, size: c.size_t, set: rawptr) -> result ---
		sendfile :: proc(out, from: FD, offset: ^off_t, count: c.size_t) -> c.ssize_t ---
		sigtimedwait :: proc(set: ^sigset_t, info: ^siginfo_t, timeout: ^timespec) -> c.int ---
		syscall :: proc(number: c.long, #c_vararg args: ..any) -> c.long ---
		malloc_usable_size :: proc(ptr: rawptr) -> c.size_t ---
		// What a stream holds that isn't written yet.
		__fpending :: proc(stream: ^FILE) -> c.size_t ---
	}
} else {
	_SC_NPROCESSORS_ONLN :: SC(58)

	@(default_calling_convention = "c")
	foreign _ {
		@(link_name = "malloc_size")
		malloc_usable_size :: proc(ptr: rawptr) -> c.size_t ---
		// C gets it by this name, where `core:sys/posix` has the plain one.
		@(link_name = "realpath$DARWIN_EXTSN")
		realpath :: proc(file_name: cstring, resolved_name: [^]byte = nil) -> cstring ---
	}
}
