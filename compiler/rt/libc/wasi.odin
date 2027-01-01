#+build wasi
// The names of unix.odin that a WebAssembly program has a use for, as wasi-libc declares them. It has numbers of its own for most of them, so what the runtime shares
// between systems is the names.
package rt_libc

import "base:runtime"
import "core:c"

FD :: distinct c.int
STDIN_FILENO :: 0
STDOUT_FILENO :: 1
STDERR_FILENO :: 2
result :: enum c.int {
	FAIL = -1,
	OK   = 0,
}

// Errors. `errno()` says the last one, and `errno(.NONE)` sets it.
Errno :: enum c.int {
	NONE            = 0,
	E2BIG           = 1,
	EACCES          = 2,
	EADDRINUSE      = 3,
	EADDRNOTAVAIL   = 4,
	EAFNOSUPPORT    = 5,
	EAGAIN          = 6,
	EWOULDBLOCK     = EAGAIN,
	EALREADY        = 7,
	EBADF           = 8,
	EBADMSG         = 9,
	EBUSY           = 10,
	ECANCELED       = 11,
	ECHILD          = 12,
	ECONNABORTED    = 13,
	ECONNREFUSED    = 14,
	ECONNRESET      = 15,
	EDEADLK         = 16,
	EDESTADDRREQ    = 17,
	EDOM            = 18,
	EDQUOT          = 19,
	EEXIST          = 20,
	EFAULT          = 21,
	EFBIG           = 22,
	EHOSTUNREACH    = 23,
	EIDRM           = 24,
	EILSEQ          = 25,
	EINPROGRESS     = 26,
	EINTR           = 27,
	EINVAL          = 28,
	EIO             = 29,
	EISCONN         = 30,
	EISDIR          = 31,
	ELOOP           = 32,
	EMFILE          = 33,
	EMLINK          = 34,
	EMSGSIZE        = 35,
	EMULTIHOP       = 36,
	ENAMETOOLONG    = 37,
	ENETDOWN        = 38,
	ENETRESET       = 39,
	ENETUNREACH     = 40,
	ENFILE          = 41,
	ENOBUFS         = 42,
	ENODEV          = 43,
	ENOENT          = 44,
	ENOEXEC         = 45,
	ENOLCK          = 46,
	ENOLINK         = 47,
	ENOMEM          = 48,
	ENOMSG          = 49,
	ENOPROTOOPT     = 50,
	ENOSPC          = 51,
	ENOSYS          = 52,
	ENOTCONN        = 53,
	ENOTDIR         = 54,
	ENOTEMPTY       = 55,
	ENOTRECOVERABLE = 56,
	ENOTSOCK        = 57,
	ENOTSUP         = 58,
	EOPNOTSUPP      = ENOTSUP,
	ENOTTY          = 59,
	ENXIO           = 60,
	EOVERFLOW       = 61,
	EOWNERDEAD      = 62,
	EPERM           = 63,
	EPIPE           = 64,
	EPROTO          = 65,
	EPROTONOSUPPORT = 66,
	EPROTOTYPE      = 67,
	ERANGE          = 68,
	EROFS           = 69,
	ESPIPE          = 70,
	ESRCH           = 71,
	ESTALE          = 72,
	ETIMEDOUT       = 73,
	ETXTBSY         = 74,
	EXDEV           = 75,
	ENOTCAPABLE     = 76,
}
errno :: proc {
	get_errno,
	set_errno,
}

@(no_instrumentation)
get_errno :: #force_inline proc "contextless" () -> Errno {
	return last_error
}

set_errno :: #force_inline proc "contextless" (error: Errno) {
	last_error = error
}

strerror :: #force_inline proc "contextless" (error: Maybe(Errno) = nil) -> cstring {
	return error_text(error.? or_else errno())
}

// Memory. Odin has these of its own in every WebAssembly object, and won't have them declared twice.
memcpy :: runtime.memcpy
memmove :: runtime.memmove
memset :: runtime.memset

// Text and numbers
FNM_NOMATCH :: 1
FNM_Flag_Bits :: enum c.int {
	PATHNAME = 0,
	NOESCAPE = 1,
	PERIOD   = 2,
}
FNM_Flags :: bit_set[FNM_Flag_Bits;c.int]

// Streams
FILE :: struct {}
EOF :: -1
Whence :: enum c.int {
	SET = 0,
	CUR = 1,
	END = 2,
}
_IOFBF :: 0
_IOLBF :: 1
_IONBF :: 2

// Files. WASI has a bit for reading, and RDWR is that and WRONLY's. It has none for CLOEXEC or NOCTTY, as a program there can't start another. Those three are bits
// here that it gives no meaning, and `open` and `openat` turn them into what it has. The rest are its own, as `fcntl` takes and gives them.
O_Flag_Bits :: enum c.int {
	APPEND    = 0,
	DSYNC     = 1,
	NONBLOCK  = 2,
	CREAT     = 12,
	DIRECTORY = 13,
	EXCL      = 14,
	TRUNC     = 15,
	NOFOLLOW  = 24,
	RDONLY    = 26,
	WRONLY    = 28,
	RDWR      = 29,
	CLOEXEC   = 30,
	NOCTTY    = 31,
}
O_Flags :: bit_set[O_Flag_Bits;c.int]

open :: proc "c" (path: cstring, flags: O_Flags, mode := mode_t{}) -> FD {
	return open_as_wasi(path, wasi_flags(flags), mode)
}

openat :: proc "c" (fd: FD, path: cstring, flags: O_Flags, mode := mode_t{}) -> FD {
	return openat_as_wasi(fd, path, wasi_flags(flags), mode)
}

@(private)
wasi_flags :: proc "contextless" (flags: O_Flags) -> O_Flags {
	own := flags - {.RDWR, .CLOEXEC, .NOCTTY}
	if .RDWR in flags do return own + {.RDONLY, .WRONLY}
	if .WRONLY in flags do return own
	return own + {.RDONLY}
}

FCNTL_Cmd :: enum c.int {
	GETFD = 1,
	SETFD = 2,
	GETFL = 3,
	SETFL = 4,
}
FD_CLOEXEC :: 1

AT_Flag_Bits :: enum c.int {
	SYMLINK_NOFOLLOW = 0,
	SYMLINK_FOLLOW   = 1,
	REMOVEDIR        = 2,
}
AT_Flags :: bit_set[AT_Flag_Bits;c.int]
AT_FDCWD :: FD(-2)

off_t :: distinct c.longlong
dev_t :: distinct c.ulonglong
ino_t :: distinct c.ulonglong
nlink_t :: distinct c.ulonglong
uid_t :: distinct c.uint
gid_t :: distinct c.uint
blksize_t :: distinct c.long
blkcnt_t :: distinct c.longlong

Mode_Bits :: enum c.uint {
	IXOTH = 0,
	IWOTH = 1,
	IROTH = 2,
	IXGRP = 3,
	IWGRP = 4,
	IRGRP = 5,
	IXUSR = 6,
	IWUSR = 7,
	IRUSR = 8,
	ISVXT = 9,
	ISGID = 10,
	ISUID = 11,
	IFIFO = 12,
	IFCHR = 13,
	IFDIR = 14,
	IFREG = 15,
}
mode_t :: bit_set[Mode_Bits;c.uint]
S_IFMT :: mode_t{.IFCHR, .IFREG, .IFDIR, .IFIFO}
S_IFSOCK :: mode_t{.IFREG, .IFDIR}
S_IFLNK :: mode_t{.IFREG, .IFCHR}
S_IFIFO :: mode_t{.IFIFO}
S_IFCHR :: mode_t{.IFCHR}
S_IFDIR :: mode_t{.IFDIR}
S_IFREG :: mode_t{.IFREG}

S_ISCHR :: #force_inline proc "contextless" (m: mode_t) -> bool {return m & S_IFMT == S_IFCHR}
S_ISDIR :: #force_inline proc "contextless" (m: mode_t) -> bool {return m & S_IFMT == S_IFDIR}
S_ISFIFO :: #force_inline proc "contextless" (m: mode_t) -> bool {return m & S_IFMT == S_IFIFO}
S_ISLNK :: #force_inline proc "contextless" (m: mode_t) -> bool {return m & S_IFMT == S_IFLNK}
S_ISREG :: #force_inline proc "contextless" (m: mode_t) -> bool {return m & S_IFMT == S_IFREG}
S_ISSOCK :: #force_inline proc "contextless" (m: mode_t) -> bool {return m & S_IFMT == S_IFSOCK}

stat_t :: struct {
	st_dev:     dev_t,
	st_ino:     ino_t,
	st_nlink:   nlink_t,
	st_mode:    mode_t,
	st_uid:     uid_t,
	st_gid:     gid_t,
	_:          c.uint,
	st_rdev:    dev_t,
	st_size:    off_t,
	st_blksize: blksize_t,
	st_blocks:  blkcnt_t,
	st_atim:    timespec,
	st_mtim:    timespec,
	st_ctim:    timespec,
	_:          [3]c.longlong,
}
UTIME_NOW :: -1
UTIME_OMIT :: -2

fsblkcnt_t :: distinct c.ulonglong
VFS_Flag_Bits :: enum c.ulong {
	RDONLY = 0,
	NOSUID = 1,
}
VFS_Flags :: bit_set[VFS_Flag_Bits;c.ulong]
statvfs_t :: struct {
	f_bsize:   c.ulong,
	f_frsize:  c.ulong,
	f_blocks:  fsblkcnt_t,
	f_bfree:   fsblkcnt_t,
	f_bavail:  fsblkcnt_t,
	f_files:   fsblkcnt_t,
	f_ffree:   fsblkcnt_t,
	f_favail:  fsblkcnt_t,
	f_fsid:    c.ulong,
	_:         [2 * size_of(c.int) - size_of(c.long)]byte,
	f_flag:    VFS_Flags,
	f_namemax: c.ulong,
	f_type:    c.uint,
	_:         [5]c.int,
}

DIR :: distinct rawptr
D_Type :: enum u8 {
	UNKNOWN = 0,
	BLK     = 1,
	CHR     = 2,
	DIR     = 3,
	REG     = 4,
	FIFO    = 6,
	LNK     = 7,
	SOCK    = 20,
}
// The name is as long as it is and ends with a 0, so an entry may be shorter than this.
dirent :: struct {
	d_ino:  ino_t,
	d_type: D_Type,
	d_name: [256]c.char,
}

// Waiting
nfds_t :: c.ulong
Poll_Event_Bits :: enum c.short {
	IN   = 0,
	OUT  = 1,
	PRI  = 9,
	ERR  = 12,
	HUP  = 13,
	NVAL = 14,
}
Poll_Event :: bit_set[Poll_Event_Bits;c.short]
pollfd :: struct {
	fd:      FD,
	events:  Poll_Event,
	revents: Poll_Event,
}

// Time. WASI knows a clock by its address.
time_t :: distinct c.longlong
timespec :: struct {
	tv_sec:  time_t,
	tv_nsec: c.long,
}
Clock :: enum c.int {
	REALTIME,
	MONOTONIC,
}

clock_gettime :: proc "c" (clock: Clock, now: ^timespec) -> result {
	return wasi_clock_gettime(&monotonic_clock if clock == .MONOTONIC else &realtime_clock, now)
}

// The process
pid_t :: distinct c.int
SC :: enum c.int {
	_PAGESIZE = 30,
}
_SC_NPROCESSORS_ONLN :: SC(84)

@(private)
Wasi_Clock :: struct {}

@(private, default_calling_convention = "c")
foreign _ {
	@(link_name = "errno")
	last_error: Errno
	@(link_name = "strerror")
	error_text :: proc(error: Errno) -> cstring ---
	@(link_name = "open")
	open_as_wasi :: proc(path: cstring, flags: O_Flags, #c_vararg mode: ..mode_t) -> FD ---
	@(link_name = "openat")
	openat_as_wasi :: proc(fd: FD, path: cstring, flags: O_Flags, #c_vararg mode: ..mode_t) -> FD ---
	@(link_name = "_CLOCK_REALTIME")
	realtime_clock: Wasi_Clock
	@(link_name = "_CLOCK_MONOTONIC")
	monotonic_clock: Wasi_Clock
	@(link_name = "clock_gettime")
	wasi_clock_gettime :: proc(clock: ^Wasi_Clock, now: ^timespec) -> result ---
}

@(default_calling_convention = "c")
foreign _ {
	malloc :: proc(size: c.size_t) -> rawptr ---
	calloc :: proc(count, size: c.size_t) -> rawptr ---
	realloc :: proc(ptr: rawptr, size: c.size_t) -> rawptr ---
	free :: proc(ptr: rawptr) ---
	aligned_alloc :: proc(alignment, size: c.size_t) -> rawptr ---
	malloc_usable_size :: proc(ptr: rawptr) -> c.size_t ---
	memchr :: proc(s: rawptr, byte: c.int, n: c.size_t) -> rawptr ---
	memcmp :: proc(s1, s2: rawptr, n: c.size_t) -> c.int ---
	memmem :: proc(s: rawptr, n: c.size_t, what: rawptr, what_n: c.size_t) -> rawptr ---

	isalnum :: proc(char: c.int) -> c.int ---
	strlen :: proc(s: cstring) -> c.size_t ---
	strchr :: proc(s: cstring, char: c.int) -> [^]c.char ---
	strrchr :: proc(s: [^]c.char, char: c.int) -> [^]c.char ---
	strstr :: proc(s, what: cstring) -> cstring ---
	strcmp :: proc(s1, s2: cstring) -> c.int ---
	strncmp :: proc(s1, s2: cstring, n: c.size_t) -> c.int ---
	strncasecmp :: proc(s1, s2: cstring, n: c.size_t) -> c.int ---
	strcpy :: proc(to: [^]c.char, from: cstring) -> [^]c.char ---
	strncpy :: proc(to: [^]c.char, from: cstring, n: c.size_t) -> [^]c.char ---
	strcspn :: proc(s1, s2: cstring) -> c.size_t ---
	strpbrk :: proc(s1, s2: cstring) -> [^]c.char ---
	strdup :: proc(s: cstring) -> cstring ---
	strndup :: proc(s: cstring, n: c.size_t) -> cstring ---
	atoi :: proc(s: cstring) -> c.int ---
	strtod :: proc(s: cstring, end: ^[^]c.char) -> c.double ---
	strtof :: proc(s: cstring, end: ^[^]c.char) -> c.float ---
	strtol :: proc(s: cstring, end: ^[^]c.char, base: c.int) -> c.long ---
	strtoll :: proc(s: cstring, end: ^[^]c.char, base: c.int) -> c.longlong ---
	strtoul :: proc(s: cstring, end: ^[^]c.char, base: c.int) -> c.ulong ---
	strtoull :: proc(s: cstring, end: ^[^]c.char, base: c.int) -> c.ulonglong ---
	fnmatch :: proc(pattern, s: cstring, flags: FNM_Flags) -> c.int ---

	stdin: ^FILE
	stdout: ^FILE
	stderr: ^FILE
	fopen :: proc(path, mode: cstring) -> ^FILE ---
	fdopen :: proc(fd: FD, mode: cstring) -> ^FILE ---
	fclose :: proc(stream: ^FILE) -> c.int ---
	fflush :: proc(stream: ^FILE) -> c.int ---
	ferror :: proc(stream: ^FILE) -> c.int ---
	feof :: proc(stream: ^FILE) -> c.int ---
	fgetc :: proc(stream: ^FILE) -> c.int ---
	fgets :: proc(s: [^]c.char, n: c.int, stream: ^FILE) -> [^]c.char ---
	getline :: proc(line: ^cstring, room: ^c.size_t, stream: ^FILE) -> c.ssize_t ---
	fread :: proc(ptr: rawptr, size, count: c.size_t, stream: ^FILE) -> c.size_t ---
	fputc :: proc(char: c.int, stream: ^FILE) -> c.int ---
	open_memstream :: proc(text: ^[^]u8, length: ^c.size_t) -> ^FILE ---
	fputs :: proc(s: cstring, stream: ^FILE) -> c.int ---
	fwrite :: proc(ptr: rawptr, size, count: c.size_t, stream: ^FILE) -> c.size_t ---
	fseek :: proc(stream: ^FILE, offset: c.long, whence: Whence) -> c.int ---
	ftell :: proc(stream: ^FILE) -> c.long ---
	rewind :: proc(stream: ^FILE) ---
	setvbuf :: proc(stream: ^FILE, buffer: [^]c.char, mode: c.int, size: c.size_t) -> c.int ---
	fileno :: proc(stream: ^FILE) -> FD ---
	flockfile :: proc(stream: ^FILE) ---
	funlockfile :: proc(stream: ^FILE) ---
	// What a stream holds that isn't written yet.
	__fpending :: proc(stream: ^FILE) -> c.size_t ---
	printf :: proc(format: cstring, #c_vararg args: ..any) -> c.int ---
	fprintf :: proc(stream: ^FILE, format: cstring, #c_vararg args: ..any) -> c.int ---
	dprintf :: proc(fd: FD, format: cstring, #c_vararg args: ..any) -> c.int ---
	sprintf :: proc(s: [^]c.char, format: cstring, #c_vararg args: ..any) -> c.int ---
	snprintf :: proc(s: [^]c.char, n: c.size_t, format: cstring, #c_vararg args: ..any) -> c.int ---
	sscanf :: proc(s, format: cstring, #c_vararg args: ..any) -> c.int ---
	fscanf :: proc(stream: ^FILE, format: cstring, #c_vararg args: ..any) -> c.int ---

	fcntl :: proc(fd: FD, cmd: FCNTL_Cmd, #c_vararg args: ..any) -> c.int ---
	close :: proc(fd: FD) -> result ---
	read :: proc(fd: FD, into: [^]byte, n: c.size_t) -> c.ssize_t ---
	pread :: proc(fd: FD, into: [^]byte, n: c.size_t, offset: off_t) -> c.ssize_t ---
	write :: proc(fd: FD, from: [^]byte, n: c.size_t) -> c.ssize_t ---
	pwrite :: proc(fd: FD, from: [^]byte, n: c.size_t, offset: off_t) -> c.ssize_t ---
	lseek :: proc(fd: FD, offset: off_t, whence: Whence) -> off_t ---
	fsync :: proc(fd: FD) -> result ---
	ftruncate :: proc(fd: FD, length: off_t) -> result ---
	stat :: proc(path: cstring, into: ^stat_t) -> result ---
	fstat :: proc(fd: FD, into: ^stat_t) -> result ---
	lstat :: proc(path: cstring, into: ^stat_t) -> result ---
	fstatat :: proc(fd: FD, path: cstring, into: ^stat_t, flags: AT_Flags) -> result ---
	chmod :: proc(path: cstring, mode: mode_t) -> result ---
	fchmod :: proc(fd: FD, mode: mode_t) -> result ---
	fchmodat :: proc(fd: FD, path: cstring, mode: mode_t, flags: AT_Flags) -> result ---
	mkdir :: proc(path: cstring, mode: mode_t) -> result ---
	symlink :: proc(to, path: cstring) -> result ---
	readlink :: proc(path: cstring, into: [^]byte, n: c.size_t) -> c.ssize_t ---
	readlinkat :: proc(fd: FD, path: cstring, into: [^]byte, n: c.size_t) -> c.ssize_t ---
	unlink :: proc(path: cstring) -> result ---
	unlinkat :: proc(fd: FD, path: cstring, flags: AT_Flags) -> result ---
	rename :: proc(from, to: cstring) -> c.int ---
	remove :: proc(path: cstring) -> c.int ---
	realpath :: proc(path: cstring, into: [^]byte = nil) -> cstring ---
	getcwd :: proc(into: [^]c.char, n: c.size_t) -> cstring ---
	futimens :: proc(fd: FD, times: ^[2]timespec) -> result ---
	utimensat :: proc(fd: FD, path: cstring, times: ^[2]timespec, flags: AT_Flags) -> result ---
	statvfs :: proc(path: cstring, into: ^statvfs_t) -> result ---
	isatty :: proc(fd: FD) -> b32 ---
	opendir :: proc(path: cstring) -> DIR ---
	fdopendir :: proc(fd: FD) -> DIR ---
	readdir :: proc(dir: DIR) -> ^dirent ---
	closedir :: proc(dir: DIR) -> result ---
	dirfd :: proc(dir: DIR) -> FD ---

	poll :: proc(fds: [^]pollfd, n: nfds_t, timeout: c.int) -> c.int ---
	nanosleep :: proc(time: ^timespec, left: ^timespec) -> result ---

	abort :: proc() -> ! ---
	atexit :: proc(call: proc "c" ()) -> c.int ---
	exit :: proc(status: c.int) -> ! ---
	_exit :: proc(status: c.int) -> ! ---
	getenv :: proc(name: cstring) -> cstring ---
	qsort :: proc(items: rawptr, count, size: c.size_t, compare: proc "c" (a, b: rawptr) -> c.int) ---
	sysconf :: proc(name: SC) -> c.long ---
	getpid :: proc() -> pid_t ---
	getentropy :: proc(buffer: rawptr, length: c.size_t) -> result ---
}
