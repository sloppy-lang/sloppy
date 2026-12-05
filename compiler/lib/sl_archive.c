/* The C half of `import std/archive`: files made under one directory, by descriptor, so that no link in the way is ever followed. */
#include "sl_archive.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

struct SlArchiveDir {
    int root, file;
    char error[256];
};

static int64_t failed(SlArchiveDir *d, const char *doing) {
    snprintf(d->error, sizeof d->error, "%s: %s", doing, strerror(errno));
    return SL_ARCHIVE_FAILED;
}

SlArchiveDir *sl_archive_dir(const SlString *path) {
    SlArchiveDir *d = calloc(1, sizeof *d);
    if (!d) abort();
    d->file = -1;
    d->root = (int64_t)strlen(path->bytes) == path->len ? open(path->bytes, O_RDONLY | O_DIRECTORY | O_CLOEXEC) : -1;
    if (d->root < 0) failed(d, "can't open the directory");
    return d;
}

void sl_archive_free(SlArchiveDir *d) {
    if (d->file >= 0) close(d->file);
    if (d->root >= 0) close(d->root);
    free(d);
}

SlString *sl_archive_error(SlArchiveDir *d) { return sl_string_copy_valid(d->error, (int64_t)strlen(d->error)); }

/* Why `name` in `at` couldn't be gone into or made: a link there is one answer, anything else another. */
static int64_t whats_there(SlArchiveDir *d, int at, const char *name, const char *doing) {
    const int why = errno;
    struct stat st;
    if (fstatat(at, name, &st, AT_SYMLINK_NOFOLLOW) == 0) return S_ISLNK(st.st_mode) ? SL_ARCHIVE_THROUGH_LINK : SL_ARCHIVE_IN_THE_WAY;
    errno = why;
    return failed(d, doing);
}

/* The directory `path`'s last part is in, open, with that part at `*last`. `path` is changed. Each part on the way is made if `make`, and opened without following a link. */
static int64_t parent_of(SlArchiveDir *d, char *path, bool make, int *parent, char **last) {
    if (d->root < 0) return SL_ARCHIVE_FAILED;
    int at = dup(d->root);
    if (at < 0) return failed(d, "can't open the directory");
    char *part = path;
    for (;;) {
        char *slash = strchr(part, '/');
        if (slash) *slash = 0;
        if (!*part || !strcmp(part, ".") || !strcmp(part, "..")) { /* the caller has checked, so this is only for a caller that's wrong */
            close(at);
            snprintf(d->error, sizeof d->error, "a part of the path is empty, `.` or `..`");
            return SL_ARCHIVE_FAILED;
        }
        if (!slash) break;
        if (make && mkdirat(at, part, 0755) != 0 && errno != EEXIST) {
            const int64_t code = failed(d, "can't make a directory");
            close(at);
            return code;
        }
        const int next = openat(at, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (next < 0) {
            const int64_t code = whats_there(d, at, part, "can't open a directory");
            close(at);
            return code;
        }
        close(at);
        at = next;
        part = slash + 1;
    }
    *parent = at;
    *last = part;
    return SL_ARCHIVE_OK;
}

static char *terminated(const SlString *s) { /* NULL for one with a NUL in it, which no path can have */
    if (memchr(s->bytes, 0, (size_t)s->len)) return NULL;
    char *copy = malloc((size_t)s->len + 1);
    if (!copy) abort();
    memcpy(copy, s->bytes, (size_t)s->len);
    copy[s->len] = 0;
    return copy;
}

int64_t sl_archive_make(SlArchiveDir *d, const SlString *name, int64_t kind, int64_t mode, const SlString *target) {
    if (d->file >= 0) {
        close(d->file);
        d->file = -1;
    }
    char *path = terminated(name), *to = terminated(target), *last = NULL, *to_last = NULL;
    int parent = -1, to_parent = -1;
    int64_t code = SL_ARCHIVE_FAILED;
    if (!path || !to) {
        snprintf(d->error, sizeof d->error, "a path has a NUL in it");
        goto done;
    }
    code = parent_of(d, path, true, &parent, &last);
    if (code != SL_ARCHIVE_OK) goto done;
    if (kind == 0) {
        d->file = openat(parent, last, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, (mode_t)(mode & 0777));
        if (d->file < 0) code = errno == EEXIST ? SL_ARCHIVE_IN_THE_WAY : failed(d, "can't make the file");
    } else if (kind == 1) {
        if (mkdirat(parent, last, 0755) != 0) {
            struct stat st;
            if (errno != EEXIST) code = failed(d, "can't make the directory");
            else if (fstatat(parent, last, &st, AT_SYMLINK_NOFOLLOW) != 0) code = failed(d, "can't look at what's there");
            else if (S_ISLNK(st.st_mode)) code = SL_ARCHIVE_THROUGH_LINK;
            else if (!S_ISDIR(st.st_mode)) code = SL_ARCHIVE_IN_THE_WAY;
        }
    } else if (kind == 2) {
        if (symlinkat(to, parent, last) != 0) code = errno == EEXIST ? SL_ARCHIVE_IN_THE_WAY : failed(d, "can't make the link");
    } else {
        code = parent_of(d, to, false, &to_parent, &to_last);
        if (code == SL_ARCHIVE_FAILED || code == SL_ARCHIVE_IN_THE_WAY) code = SL_ARCHIVE_NOT_A_FILE;
        if (code != SL_ARCHIVE_OK) goto done;
        struct stat st;
        if (fstatat(to_parent, to_last, &st, AT_SYMLINK_NOFOLLOW) != 0 || !S_ISREG(st.st_mode)) code = SL_ARCHIVE_NOT_A_FILE;
        else if (linkat(to_parent, to_last, parent, last, 0) != 0) code = errno == EEXIST ? SL_ARCHIVE_IN_THE_WAY : failed(d, "can't make the link");
    }
done:
    if (parent >= 0) close(parent);
    if (to_parent >= 0) close(to_parent);
    free(path);
    free(to);
    return code;
}

int64_t sl_archive_write(SlArchiveDir *d, const SlString *data) {
    if (d->file < 0) {
        snprintf(d->error, sizeof d->error, "no file is open");
        return SL_ARCHIVE_FAILED;
    }
    for (int64_t at = 0; at < data->len;) {
        const ssize_t wrote = write(d->file, data->bytes + at, (size_t)(data->len - at));
        if (wrote < 0) {
            if (errno == EINTR) continue;
            return failed(d, "can't write the file");
        }
        at += wrote;
    }
    return SL_ARCHIVE_OK;
}

int64_t sl_archive_close(SlArchiveDir *d, int64_t modified) {
    if (d->file < 0) return SL_ARCHIVE_OK;
    const struct timespec times[2] = {{.tv_nsec = UTIME_OMIT}, {.tv_sec = (time_t)(modified / 1000000000 - (modified % 1000000000 < 0)), .tv_nsec = (long)((modified % 1000000000 + 1000000000) % 1000000000)}};
    futimens(d->file, times); /* a time that won't set isn't worth failing over */
    const int closed = close(d->file);
    d->file = -1;
    return closed == 0 ? SL_ARCHIVE_OK : failed(d, "can't finish the file");
}

int64_t sl_archive_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}
