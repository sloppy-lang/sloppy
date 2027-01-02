// What the C library's headers say of each layout and number in this package. check.sh compiles it to LLVM's text for every system, where a variable's name is an
// expression in Odin and its value is what that has to be, and has `odin check` compare the two. Nothing here runs, so any system can be checked from any other. It
// compiles it again with the procedures the package declares as CALLS, for their signatures.
#ifndef __APPLE__ // where the headers leave out what isn't POSIX's once they're asked for POSIX's
#define _GNU_SOURCE
#endif
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <poll.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <malloc/malloc.h>
#include <sys/random.h>
#else
#include <malloc.h>
#include <stdio_ext.h>
#endif
#ifndef __wasi__
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#endif
#ifdef __linux__
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/prctl.h>
#include <sys/sendfile.h>
#endif

#define IS(odin, c) NUMBERED(__COUNTER__, odin, c)
#define NUMBERED(n, odin, c) NAMED(n, odin, c)
#define NAMED(n, odin, c) const long long fact_##n __asm__(odin) = (long long)(c);

#define SIZE(odin, c) IS("size_of(libc." #odin ")", sizeof(c)) IS("align_of(libc." #odin ")", _Alignof(c))
#define FIELD_AS(odin, name, c, theirs)                                                                                                                                  \
    IS("offset_of(libc." #odin ", " #name ")", offsetof(c, theirs)) IS("size_of(type_of(libc." #odin "{}." #name "))", sizeof((c){0}.theirs))
#define NUMBER(name) IS("libc." #name, name)
// These two take the name as text, as some are macros of their own in some headers.
#define VALUE(type, name, c) IS("int(libc." #type "." name ")", c)
#define BIT(type, name, c) IS("1 << uint(libc." #type "." name ")", (unsigned)(c))

SIZE(off_t, off_t) SIZE(mode_t, mode_t) SIZE(dev_t, dev_t) SIZE(ino_t, ino_t) SIZE(pid_t, pid_t) SIZE(time_t, time_t) SIZE(nfds_t, nfds_t)

// Errors
#define E(name) VALUE(Errno, #name, name)
E(E2BIG) E(EACCES) E(EADDRINUSE) E(EADDRNOTAVAIL) E(EAFNOSUPPORT) E(EAGAIN) E(EALREADY) E(EBADF) E(EBADMSG) E(EBUSY) E(ECANCELED) E(ECHILD) E(ECONNABORTED)
E(ECONNREFUSED) E(ECONNRESET) E(EDEADLK) E(EDESTADDRREQ) E(EDOM) E(EDQUOT) E(EEXIST) E(EFAULT) E(EFBIG) E(EHOSTUNREACH) E(EIDRM) E(EILSEQ) E(EINPROGRESS)
E(EINTR) E(EINVAL) E(EIO) E(EISCONN) E(EISDIR) E(ELOOP) E(EMFILE) E(EMLINK) E(EMSGSIZE) E(EMULTIHOP) E(ENAMETOOLONG) E(ENETDOWN) E(ENETRESET) E(ENETUNREACH)
E(ENFILE) E(ENOBUFS) E(ENODEV) E(ENOENT) E(ENOEXEC) E(ENOLCK) E(ENOLINK) E(ENOMEM) E(ENOMSG) E(ENOPROTOOPT) E(ENOSPC) E(ENOSYS) E(ENOTCONN) E(ENOTDIR)
E(ENOTEMPTY) E(ENOTRECOVERABLE) E(ENOTSOCK) E(ENOTSUP) E(ENOTTY) E(ENXIO) E(EOVERFLOW) E(EOWNERDEAD) E(EPERM) E(EPIPE) E(EPROTO)
E(EPROTONOSUPPORT) E(EPROTOTYPE) E(ERANGE) E(EROFS) E(ESPIPE) E(ESRCH) E(ESTALE) E(ETIMEDOUT) E(ETXTBSY) E(EWOULDBLOCK) E(EXDEV)
#ifndef __APPLE__
E(EOPNOTSUPP)
#endif
#ifdef __wasi__
E(ENOTCAPABLE)
#endif

// Text
#define FNM(name) BIT(FNM_Flag_Bits, #name, FNM_##name)
FNM(PATHNAME) FNM(NOESCAPE) FNM(PERIOD) NUMBER(FNM_NOMATCH)

// Streams
NUMBER(EOF) NUMBER(_IOFBF) NUMBER(_IOLBF) NUMBER(_IONBF) VALUE(Whence, "SET", SEEK_SET) VALUE(Whence, "CUR", SEEK_CUR) VALUE(Whence, "END", SEEK_END)

// Files
#define O(name) BIT(O_Flag_Bits, #name, O_##name)
O(CREAT) O(EXCL) O(TRUNC) O(APPEND) O(NONBLOCK) O(DSYNC) O(DIRECTORY) O(NOFOLLOW) O(WRONLY)
#ifdef __wasi__
O(RDONLY)
// Three bits are this package's own, which `open` in wasi.odin turns into these.
VALUE(O_Flag_Bits, "RDWR", 29) VALUE(O_Flag_Bits, "CLOEXEC", 30) VALUE(O_Flag_Bits, "NOCTTY", 31)
_Static_assert(((unsigned)(O_ACCMODE | O_NOFOLLOW | O_TRUNC) >> 29) == 0, "none of the three is WASI's");
_Static_assert(O_RDWR == (O_RDONLY | O_WRONLY) && O_CLOEXEC == 0 && O_NOCTTY == 0, "what they're turned into");
#else
O(RDWR) O(CLOEXEC) O(NOCTTY)
_Static_assert(O_RDONLY == 0, "reading is what's left when no flag says otherwise");
#endif
#ifdef __linux__
O(PATH)
#endif
VALUE(FCNTL_Cmd, "GETFD", F_GETFD) VALUE(FCNTL_Cmd, "SETFD", F_SETFD) VALUE(FCNTL_Cmd, "GETFL", F_GETFL) VALUE(FCNTL_Cmd, "SETFL", F_SETFL) NUMBER(FD_CLOEXEC)
#define AT(name) BIT(AT_Flag_Bits, #name, AT_##name)
AT(SYMLINK_NOFOLLOW) AT(SYMLINK_FOLLOW) AT(REMOVEDIR) IS("int(libc.AT_FDCWD)", AT_FDCWD)
#define S(name) BIT(Mode_Bits, #name, S_##name)
S(IXOTH) S(IWOTH) S(IROTH) S(IXGRP) S(IWGRP) S(IRGRP) S(IXUSR) S(IWUSR) S(IRUSR) S(ISGID) S(ISUID) S(IFIFO) S(IFCHR) S(IFDIR) S(IFREG) BIT(Mode_Bits, "ISVXT", S_ISVTX)
NUMBER(UTIME_NOW) NUMBER(UTIME_OMIT)
#define STAT(name) FIELD_AS(stat_t, name, struct stat, name)
#ifdef __APPLE__
#define STAT_TIME(name) FIELD_AS(stat_t, name, struct stat, name##espec)
#else
#define STAT_TIME(name) STAT(name)
#endif
SIZE(stat_t, struct stat) STAT(st_dev) STAT(st_ino) STAT(st_nlink) STAT(st_mode) STAT(st_uid) STAT(st_gid) STAT(st_rdev) STAT(st_size) STAT(st_blksize) STAT(st_blocks)
STAT_TIME(st_atim) STAT_TIME(st_mtim) STAT_TIME(st_ctim)
#define STATVFS(name) FIELD_AS(statvfs_t, name, struct statvfs, name)
SIZE(statvfs_t, struct statvfs) STATVFS(f_bsize) STATVFS(f_frsize) STATVFS(f_blocks) STATVFS(f_bfree) STATVFS(f_bavail) STATVFS(f_files) STATVFS(f_ffree)
STATVFS(f_favail) STATVFS(f_fsid) STATVFS(f_flag) STATVFS(f_namemax)
#define DT(name) VALUE(D_Type, #name, DT_##name)
DT(UNKNOWN) DT(FIFO) DT(CHR) DT(DIR) DT(BLK) DT(REG) DT(LNK) DT(SOCK)
IS("offset_of(libc.dirent, d_ino)", offsetof(struct dirent, d_ino)) IS("offset_of(libc.dirent, d_type)", offsetof(struct dirent, d_type))
IS("offset_of(libc.dirent, d_name)", offsetof(struct dirent, d_name))

// Waiting
#define POLL(name) BIT(Poll_Event_Bits, #name, POLL##name)
POLL(IN) POLL(OUT) POLL(PRI) POLL(ERR) POLL(HUP) POLL(NVAL)
#define POLLFD(name) FIELD_AS(pollfd, name, struct pollfd, name)
SIZE(pollfd, struct pollfd) POLLFD(fd) POLLFD(events) POLLFD(revents)

// Time, and the process
#define TIMESPEC(name) FIELD_AS(timespec, name, struct timespec, name)
SIZE(timespec, struct timespec) TIMESPEC(tv_sec) TIMESPEC(tv_nsec)
VALUE(SC, "_PAGESIZE", _SC_PAGESIZE) IS("int(libc._SC_NPROCESSORS_ONLN)", _SC_NPROCESSORS_ONLN)

#ifndef __wasi__
VALUE(Clock, "REALTIME", CLOCK_REALTIME) VALUE(Clock, "MONOTONIC", CLOCK_MONOTONIC)
#define TIMEVAL(name) FIELD_AS(timeval, name, struct timeval, name)
SIZE(timeval, struct timeval) TIMEVAL(tv_sec) TIMEVAL(tv_usec)
BIT(Wait_Flag_Bits, "NOHANG", WNOHANG)
#define RLIMIT(name) VALUE(Resource, #name, RLIMIT_##name)
RLIMIT(CORE) RLIMIT(CPU) RLIMIT(DATA) RLIMIT(FSIZE) RLIMIT(NOFILE) RLIMIT(STACK) RLIMIT(AS)
SIZE(rlimit, struct rlimit) FIELD_AS(rlimit, rlim_cur, struct rlimit, rlim_cur) FIELD_AS(rlimit, rlim_max, struct rlimit, rlim_max)

// Memory
#define PROT(name) BIT(Prot_Flag_Bits, #name, PROT_##name)
#define MAP(name) BIT(Map_Flag_Bits, #name, MAP_##name)
PROT(READ) PROT(WRITE) PROT(EXEC) MAP(SHARED) MAP(PRIVATE) MAP(FIXED) MAP(ANONYMOUS) MAP(NORESERVE) NUMBER(MADV_DONTNEED)
IS("transmute(int)uintptr(libc.MAP_FAILED)", -1)

// Signals
#define SIGNAL(name) VALUE(Signal, #name, name)
SIGNAL(SIGABRT) SIGNAL(SIGALRM) SIGNAL(SIGBUS) SIGNAL(SIGCHLD) SIGNAL(SIGCONT) SIGNAL(SIGFPE) SIGNAL(SIGHUP) SIGNAL(SIGILL) SIGNAL(SIGINT) SIGNAL(SIGKILL)
SIGNAL(SIGPIPE) SIGNAL(SIGQUIT) SIGNAL(SIGSEGV) SIGNAL(SIGSTOP) SIGNAL(SIGTERM) SIGNAL(SIGTRAP) SIGNAL(SIGTSTP) SIGNAL(SIGTTIN) SIGNAL(SIGTTOU) SIGNAL(SIGUSR1)
SIGNAL(SIGUSR2) SIGNAL(SIGSYS)
VALUE(Sig, "BLOCK", SIG_BLOCK) VALUE(Sig, "UNBLOCK", SIG_UNBLOCK) VALUE(Sig, "SETMASK", SIG_SETMASK)
#define SA(name) BIT(SA_Flags_Bits, #name, SA_##name)
SA(NOCLDSTOP) SA(ONSTACK) SA(RESETHAND) SA(RESTART) SA(SIGINFO) BIT(SS_Flag_Bits, "ONSTACK", SS_ONSTACK) BIT(SS_Flag_Bits, "DISABLE", SS_DISABLE)
SIZE(sigset_t, sigset_t) SIZE(siginfo_t, siginfo_t) FIELD_AS(siginfo_t, si_signo, siginfo_t, si_signo) FIELD_AS(siginfo_t, si_addr, siginfo_t, si_addr)
FIELD_AS(siginfo_t, si_code, siginfo_t, si_code) SIZE(sigaction_t, struct sigaction) FIELD_AS(sigaction_t, sa_handler, struct sigaction, sa_handler)
FIELD_AS(sigaction_t, sa_sigaction, struct sigaction, sa_sigaction) FIELD_AS(sigaction_t, sa_mask, struct sigaction, sa_mask)
FIELD_AS(sigaction_t, sa_flags, struct sigaction, sa_flags) SIZE(stack_t, stack_t) FIELD_AS(stack_t, ss_sp, stack_t, ss_sp)
FIELD_AS(stack_t, ss_size, stack_t, ss_size) FIELD_AS(stack_t, ss_flags, stack_t, ss_flags)

// Threads
SIZE(pthread_t, pthread_t)

// Sockets
VALUE(AF, "UNIX", AF_UNIX) VALUE(AF, "INET", AF_INET) VALUE(AF, "INET6", AF_INET6) VALUE(Sock, "STREAM", SOCK_STREAM) VALUE(Sock, "DGRAM", SOCK_DGRAM)
VALUE(Protocol, "IP", IPPROTO_IP) VALUE(Protocol, "TCP", IPPROTO_TCP) VALUE(Shut, "RD", SHUT_RD) VALUE(Shut, "WR", SHUT_WR) VALUE(Shut, "RDWR", SHUT_RDWR)
VALUE(Sock_Option, "ERROR", SO_ERROR) VALUE(Sock_Option, "REUSEADDR", SO_REUSEADDR) VALUE(Sock_Option, "KEEPALIVE", SO_KEEPALIVE) NUMBER(SOL_SOCKET) NUMBER(INADDR_LOOPBACK)
#define MSG(name) BIT(Msg_Flag_Bits, #name, MSG_##name)
MSG(PEEK) MSG(DONTWAIT) MSG(NOSIGNAL) SIZE(socklen_t, socklen_t) SIZE(sockaddr, struct sockaddr) SIZE(sockaddr_storage, struct sockaddr_storage)
#define SOCKADDR_IN(name) FIELD_AS(sockaddr_in, name, struct sockaddr_in, name)
SIZE(sockaddr_in, struct sockaddr_in) SOCKADDR_IN(sin_family) SOCKADDR_IN(sin_port) SOCKADDR_IN(sin_addr)
SIZE(sockaddr_un, struct sockaddr_un) FIELD_AS(sockaddr_un, sun_family, struct sockaddr_un, sun_family) FIELD_AS(sockaddr_un, sun_path, struct sockaddr_un, sun_path)
SIZE(iovec, struct iovec) FIELD_AS(iovec, iov_base, struct iovec, iov_base) FIELD_AS(iovec, iov_len, struct iovec, iov_len)
// musl has the two lengths as half a word and padding, which is the same to who writes a whole one.
#define MSGHDR(name) IS("offset_of(libc.msghdr, " #name ")", offsetof(struct msghdr, name))
SIZE(msghdr, struct msghdr) MSGHDR(msg_name) MSGHDR(msg_namelen) MSGHDR(msg_iov) MSGHDR(msg_iovlen) MSGHDR(msg_control) MSGHDR(msg_controllen) MSGHDR(msg_flags)
#endif

#ifdef __linux__
MAP(STACK) MSG(MORE) NUMBER(TIOCOUTQ) NUMBER(SOCK_NONBLOCK) NUMBER(SOCK_CLOEXEC) IS("int(libc.CLOCK_MONOTONIC_COARSE)", CLOCK_MONOTONIC_COARSE)
#define EPOLL(name) BIT(Epoll_Event_Bits, #name, EPOLL##name)
EPOLL(IN) EPOLL(OUT) EPOLL(ERR) EPOLL(HUP) EPOLL(RDHUP) EPOLL(ONESHOT) EPOLL(ET) NUMBER(EPOLL_CLOEXEC) NUMBER(EPOLL_CTL_ADD) NUMBER(EPOLL_CTL_DEL) NUMBER(EPOLL_CTL_MOD)
SIZE(epoll_event, struct epoll_event) FIELD_AS(epoll_event, events, struct epoll_event, events) FIELD_AS(epoll_event, data, struct epoll_event, data)
NUMBER(EFD_CLOEXEC) NUMBER(EFD_NONBLOCK)
#endif

#ifdef CALLS
#define CALL(name) (const void *)name,
const void *const calls[] = {CALLS};
#endif
