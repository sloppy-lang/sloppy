/* A test's `snapshot`, which only a test program has: codegen.odin writes this into it, so no other program pays for it. */
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

const char *sl_test_source;
bool sl_snapshot_differs;

/* The line of `text` that starts at `from`, and where the next one starts. */
static int64_t sl_line_end(const char *text, int64_t len, int64_t from) {
    const char *nl = from < len ? memchr(text + from, '\n', (size_t)(len - from)) : NULL;
    return nl ? nl - text : len;
}

/* A test's `snapshot(name, text)`. The snapshot is the file `snapshots/SOURCE/NAME.txt` beside the test's source, with whatever couldn't be
 * in a file's name written as `_`. One that isn't there yet is written, except where `CI` is set, as a snapshot nobody has looked at
 * holds nothing to. `sloppy test --update` sets SLOPPY_SNAPSHOT_UPDATE, and then one that differs is written again. */
bool sl_snapshot(SlString *name, SlString *text) {
    const char *source = sl_test_source ? sl_test_source : "test";
    const char *slash = strrchr(source, '/');
    int dir = slash ? (int)(slash - source) + 1 : 0;
    const char *base = source + dir;
    const char *dot = strrchr(base, '.');
    int stem = dot ? (int)(dot - base) : (int)strlen(base);
    char path[4096];
    int n = snprintf(path, sizeof path, "%.*ssnapshots/%.*s/", dir, source, stem, base);
    if (n < 0 || (size_t)n + (size_t)name->len + 5 > sizeof path) {
        fprintf(stderr, "the snapshot `%.*s` would have a path that's too long\n", (int)name->len, name->bytes);
        return false;
    }
    for (int64_t i = 0; i < name->len; i++) {
        unsigned char c = (unsigned char)name->bytes[i];
        path[n++] = isalnum(c) || c == '-' || c == '_' || c == '.' || c >= 0x80 ? (char)c : '_';
    }
    memcpy(path + n, ".txt", 5);
    if (sl_test_reads) sl_test_reads(path, (int64_t)strlen(path));
    bool update = getenv("SLOPPY_SNAPSHOT_UPDATE") != NULL;
    char *kept = NULL;
    int64_t kept_len = -1;
    FILE *f = fopen(path, "rb");
    struct stat st;
    /* Only one that isn't there is made. One that can't be read is somebody's, and isn't written over. */
    if (f && fstat(fileno(f), &st) == 0 && S_ISREG(st.st_mode) && (kept = malloc((size_t)st.st_size + 1)) != NULL) kept_len = (int64_t)fread(kept, 1, (size_t)st.st_size, f);
    bool unread = f ? kept_len < 0 || ferror(f) : errno != ENOENT;
    int why = f ? (kept == NULL && S_ISREG(st.st_mode) ? ENOMEM : S_ISREG(st.st_mode) ? EIO : EISDIR) : errno;
    if (f) fclose(f);
    if (unread) {
        free(kept);
        fprintf(stderr, "the snapshot `%.*s` can't be read: %s: %s\n", (int)name->len, name->bytes, path, strerror(why));
        return false;
    }
    if (kept_len == text->len && memcmp(kept, text->bytes, (size_t)kept_len) == 0) {
        free(kept);
        return true;
    }
    if (kept_len < 0 || update) {
        free(kept);
        if (kept_len < 0 && !update && getenv("CI")) {
            fprintf(stderr, "there's no snapshot `%.*s` yet, and none is made where `CI` is set: %s\n", (int)name->len, name->bytes, path);
            return false;
        }
        for (char *at = path + dir; (at = strchr(at, '/')) != NULL; at++) {
            *at = 0;
            mkdir(path, 0777);
            *at = '/';
        }
        /* Written beside it and moved over it, so a test running at the same time reads all of the old one or all of the new. */
        char fresh[sizeof path + 16];
        snprintf(fresh, sizeof fresh, "%s.%d.new", path, (int)getpid());
        f = fopen(fresh, "wb");
        bool written = f && fwrite(text->bytes, 1, (size_t)text->len, f) == (size_t)text->len;
        if (f && fclose(f) != 0) written = false;
        if (written && rename(fresh, path) != 0) written = false;
        if (!written) unlink(fresh);
        if (!written) {
            fprintf(stderr, "the snapshot `%.*s` can't be written: %s: %s\n", (int)name->len, name->bytes, path, strerror(errno));
            return false;
        }
        printf("%s snapshot %s\n", kept_len < 0 ? "new    " : "updated", path);
        return true;
    }
    /* The first line that differs, as each has it. */
    int64_t a = 0, b = 0;
    int line = 1;
    for (;; line++) {
        int64_t a_end = sl_line_end(kept, kept_len, a), b_end = sl_line_end(text->bytes, text->len, b);
        bool same = a_end - a == b_end - b && memcmp(kept + a, text->bytes + b, (size_t)(a_end - a)) == 0;
        if (!same || a_end >= kept_len || b_end >= text->len) {
            if (same) a = a_end, b = b_end; /* one has more lines, or ends without the other's line break */
            a_end = sl_line_end(kept, kept_len, a), b_end = sl_line_end(text->bytes, text->len, b);
            fprintf(stderr, "%s:%d: the snapshot `%.*s` differs\n  kept: %.*s%s\n  now:  %.*s%s\n  help: `sloppy test --update` keeps what it is now.\n", path, same ? line + 1 : line,
                    (int)name->len, name->bytes, (int)(a_end - a), kept + a, a >= kept_len ? "(it ends here)" : "", (int)(b_end - b), text->bytes + b, b >= text->len ? "(it ends here)" : "");
            break;
        }
        a = a_end + 1, b = b_end + 1;
    }
    free(kept);
    return false;
}

/* What a test gave, unless a snapshot in it differed where nothing looked: one called through a function's value has no check after it. */
bool sl_snapshot_checked(bool passed) {
    bool differs = sl_snapshot_differs;
    sl_snapshot_differs = false;
    return passed && !differs;
}
