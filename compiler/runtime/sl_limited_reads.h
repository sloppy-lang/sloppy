#ifndef __wasi__
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#ifdef __APPLE__
#define SL_LIMITED_MTIME st_mtimespec
#define SL_LIMITED_CTIME st_ctimespec
#else
#define SL_LIMITED_MTIME st_mtim
#define SL_LIMITED_CTIME st_ctim
#endif
static int sl_limited_reads_to = -1;
/* How long before it's read a file's last change has to be for its times to show the next one. A file system without fine-grained timestamps
 * stamps a change with the time of the last tick, at most a tick, 10 milliseconds at 100 Hz, behind, so a later change in the same tick
 * would look the same. A file changed more lately than this is waited for until it's that old, as it's not read yet, and said again. */
#define SL_LIMITED_RACY_NS 20000000LL
static void sl_limited_read(const char *path, int64_t len) {
  /* A process started: the runtime gives the program it runs as a negative length when it's named with a slash, and otherwise NULL. */
  bool started = !path || len < 0;
  if (len < 0) len = -len;
  /* What can't be a path fails before anything's read. */
  if (path && (len == 0 || memchr(path, 0, (size_t)len))) return;
  char line[8400], said[210];
  size_t at = 220, n = at; /* the path goes from at, and what stat said of it just before */
  if (!path || len > 4000 || memchr(path, '\n', (size_t)len)) goto untracked;
  if (path[0] != '/') {
    if (!getcwd(line + n, 4096)) goto untracked;
    n += strlen(line + n);
    line[n++] = '/';
  }
  memcpy(line + n, path, (size_t)len);
  n += (size_t)len;
  line[n] = 0;
  if (started) strcpy(said, "!start");
  for (int tries = 0; !started; tries++) {
    struct stat info;
    struct timespec now;
    if (stat(line + at, &info) != 0) {
      strcpy(said, "-");
      break;
    }
    long long changed = (long long)info.SL_LIMITED_CTIME.tv_sec * 1000000000LL + info.SL_LIMITED_CTIME.tv_nsec;
    long long late = clock_gettime(CLOCK_REALTIME, &now) != 0 ? SL_LIMITED_RACY_NS : changed + SL_LIMITED_RACY_NS - ((long long)now.tv_sec * 1000000000LL + now.tv_nsec);
    if (late < 0) {
      snprintf(said, sizeof said, "%llx.%llx.%llx.%llx.%llx.%llx.%llx", (unsigned long long)(long long)info.st_size,
        (unsigned long long)(long long)info.SL_LIMITED_MTIME.tv_sec, (unsigned long long)(long long)info.SL_LIMITED_MTIME.tv_nsec,
        (unsigned long long)(long long)info.SL_LIMITED_CTIME.tv_sec, (unsigned long long)(long long)info.SL_LIMITED_CTIME.tv_nsec,
        (unsigned long long)(long long)info.st_ino, (unsigned long long)(long long)info.st_dev);
      break;
    }
    /* Still changing, or changed in what this clock calls the future. */
    if (tries == 5) {
      strcpy(said, "?");
      break;
    }
    struct timespec wait = {0, (long)(late < SL_LIMITED_RACY_NS ? late : SL_LIMITED_RACY_NS) + 1000000};
    nanosleep(&wait, NULL);
  }
  size_t size = strlen(said);
  at -= size + 1;
  memcpy(line + at, said, size);
  line[at + size] = '\t';
  line[n++] = '\n';
  if (write(sl_limited_reads_to, line + at, n - at) < 0) return;
  return;
untracked:
  if (write(sl_limited_reads_to, started ? "!start\n" : "!path\n", started ? 7 : 6) < 0) return;
}
static void sl_limited_reads_start(void) {
  const char *to = getenv("SLOPPY_MAPPER_READS");
  if (!to || !*to) return;
  sl_limited_reads_to = open(to, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
  if (sl_limited_reads_to >= 0) sl_test_reads = sl_limited_read;
}
#else
static void sl_limited_reads_start(void) {}
#endif
