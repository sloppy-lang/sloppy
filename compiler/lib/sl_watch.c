/* The C half of `import std/watch`: inotify on the reactor. watch.slop decides what to watch and what the events mean. Where there's no inotify this says so, and watch.slop looks instead. */
#include "sl_watch.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { KIND_MADE, KIND_CHANGED, KIND_GONE, KIND_ITSELF_GONE, KIND_LOST };

#ifdef __linux__
#include <sys/inotify.h>

/* On directories, since an editor saves by renaming over a file, which would leave a watch on the file looking at what's gone. CLOSE_WRITE, not MODIFY, so a file being written is one change, seen when it's done. */
enum { WANTED = IN_CLOSE_WRITE | IN_ATTRIB | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR | IN_DONT_FOLLOW };

struct SlWatch {
    int fd;
    ssize_t filled, at;
    int64_t event, kind;
    bool is_dir;
    SlString *name;
    char buffer[64 * 1024] __attribute__((aligned(__alignof__(struct inotify_event))));
};

SlWatch *sl_watch_new(void) {
    SlWatch *w = calloc(1, sizeof *w);
    if (!w) sl_panic("watch", "out of memory");
    w->fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (w->fd >= 0) sl_fd_register(w->fd);
    return w;
}

void sl_watch_free(SlWatch *w) {
    if (w->fd >= 0) {
        sl_fd_forget(w->fd);
        close(w->fd);
    }
    sl_release(w->name);
    free(w);
}

bool sl_watch_usable(SlWatch *w) { return w->fd >= 0; }

int64_t sl_watch_add(SlWatch *w, const SlString *directory) { return inotify_add_watch(w->fd, directory->bytes, WANTED); }

void sl_watch_remove(SlWatch *w, int64_t watch) { inotify_rm_watch(w->fd, (int)watch); }

static int64_t kind_of(uint32_t mask) {
    if (mask & IN_Q_OVERFLOW) return KIND_LOST;
    if (mask & (IN_CREATE | IN_MOVED_TO)) return KIND_MADE;
    if (mask & (IN_DELETE | IN_MOVED_FROM)) return KIND_GONE;
    if (mask & (IN_DELETE_SELF | IN_MOVE_SELF)) return KIND_ITSELF_GONE;
    return KIND_CHANGED;
}

bool sl_watch_next(SlWatch *w, int64_t ns) {
    const uint64_t deadline = ns < 0 ? 0 : sl_deadline_ns(ns);
    for (;;) {
        while (w->at < w->filled) {
            const struct inotify_event *e = (const struct inotify_event *)(w->buffer + w->at);
            w->at += (ssize_t)(sizeof *e + e->len);
            if (e->mask & IN_IGNORED) continue; /* what's left of a removed watch, already reported */
            sl_release(w->name);
            w->name = sl_string_copy_valid(e->len ? e->name : "", e->len ? (int64_t)strlen(e->name) : 0);
            w->event = e->wd;
            w->kind = kind_of(e->mask);
            w->is_dir = (e->mask & IN_ISDIR) != 0;
            return true;
        }
        const ssize_t got = read(w->fd, w->buffer, sizeof w->buffer);
        if (got > 0) {
            w->filled = got;
            w->at = 0;
        } else if (got < 0 && errno == EAGAIN) {
            if (sl_fd_wait(w->fd, false, deadline) != SL_FD_READY) return false;
        } else if (!(got < 0 && errno == EINTR)) {
            return false;
        }
    }
}

int64_t sl_watch_event(SlWatch *w) { return w->event; }
int64_t sl_watch_kind(SlWatch *w) { return w->kind; }
bool sl_watch_is_dir(SlWatch *w) { return w->is_dir; }

SlString *sl_watch_name(SlWatch *w) {
    sl_retain(w->name);
    return w->name;
}

#else

struct SlWatch {
    int unused;
};

SlWatch *sl_watch_new(void) {
    SlWatch *w = calloc(1, sizeof *w);
    if (!w) sl_panic("watch", "out of memory");
    return w;
}

void sl_watch_free(SlWatch *w) { free(w); }
bool sl_watch_usable(SlWatch *w) { return false; }
int64_t sl_watch_add(SlWatch *w, const SlString *directory) { return -1; }
void sl_watch_remove(SlWatch *w, int64_t watch) {}
bool sl_watch_next(SlWatch *w, int64_t ns) { return false; }
int64_t sl_watch_event(SlWatch *w) { return -1; }
int64_t sl_watch_kind(SlWatch *w) { return KIND_LOST; }
bool sl_watch_is_dir(SlWatch *w) { return false; }
SlString *sl_watch_name(SlWatch *w) { return sl_string_copy("", 0); }

#endif

int64_t sl_watch_now(void) { return (int64_t)sl_now_ns(); }
