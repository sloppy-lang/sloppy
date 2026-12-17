#ifndef __wasi__
#include <unistd.h>
#endif
#ifdef __linux__
#include <errno.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>
#if defined(__x86_64__)
#define SL_LIMITED_ARCH 0xc000003eu
#elif defined(__aarch64__)
#define SL_LIMITED_ARCH 0xc00000b7u
#endif
// The kernel's sock_filter and sock_fprog, written out so no kernel headers are needed.
struct sl_bpf {
  unsigned short code;
  unsigned char yes, no;
  unsigned int k;
};
struct sl_bpf_program {
  unsigned short length;
  const struct sl_bpf *code;
};
static const char *sl_rules_limited(void) {
#ifndef SL_LIMITED_ARCH
  return "On Linux, only x86-64 and ARM64 are kept from them.";
#else
  // Landlock: every right that changes something, and no rule that gives one back. Truncating is only a right of its own since the third version.
  long version = syscall(444, NULL, 0, 1);
  if (version < 1) {
    if (errno == ENOSYS) return "This kernel has no Landlock, which Linux has from 5.13.";
    if (errno == EOPNOTSUPP) return "Landlock is off in this kernel. Add landlock to its lsm= boot option.";
    return "Landlock is refused, as an older Docker refuses it. Use a newer Docker, or run the container with --security-opt seccomp=unconfined.";
  }
  unsigned long long writing = (1ULL << 1) | (1ULL << 4) | (1ULL << 5) | (0x7fULL << 6) | (version >= 3 ? 1ULL << 14 : 0);
  int ruleset = (int)syscall(444, &writing, sizeof writing, 0);
  if (ruleset < 0) return "Landlock refused a ruleset.";
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return "Linux refused no_new_privs.";
  if (syscall(446, ruleset, 0) != 0) return "Landlock refused to limit the program.";
  close(ruleset);
  // Every way to a network starts with a new socket, as the ones it's given are connected already. A UNIX one is refused too, as a daemon
  // such as Docker's listens on one. What else could open one: io_uring makes sockets of its own, and request_key can have a helper outside
  // the program look a name up in DNS. A call made as another architecture, such as 32-bit x86 with its socketcall, numbers calls differently,
  // so it ends the program. x32's numbers are x86-64's with a high bit set, and are refused.
  static const struct sl_bpf refuse[] = {
    {0x20, 0, 0, 4}, // the call's architecture
    {0x15, 1, 0, SL_LIMITED_ARCH},
    {0x06, 0, 0, 0x80000000u}, // ends the program
    {0x20, 0, 0, 0}, // the call's number
    {0x35, 4, 0, 0x40000000u},
    {0x15, 3, 0, SYS_socket},
    {0x15, 2, 0, 425}, // io_uring_setup
    {0x15, 1, 0, SYS_request_key},
    {0x06, 0, 0, 0x7fff0000u}, // allowed
    {0x06, 0, 0, 0x00050000u | EACCES}, // refused
  };
  struct sl_bpf_program program = {sizeof refuse / sizeof refuse[0], refuse};
  if (prctl(PR_SET_SECCOMP, 2, &program, 0, 0) != 0) return "This kernel can't filter system calls, as it's built without seccomp.";
  return NULL;
#endif
}
#elif defined(__APPLE__)
#include <sandbox.h>
// The system's own sandbox, from a profile written here: everything but any network and any change to a file. What's open already, as
// the way the questions come in and the answers go out is, stays open.
static const char *sl_rules_limited(void) {
  char *why = NULL;
  return sandbox_init("(version 1)(allow default)(deny network*)(deny file-write*)", 0, &why) == 0 ? NULL : "The system's sandbox refused its profile.";
}
#else
static const char *sl_rules_limited(void) { return NULL; }
#endif
