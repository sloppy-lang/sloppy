/*
 * What one file system call costs each way a runtime on one thread could make it: where it is, handed to a thread and woken through an eventfd on epoll as Sloppy's
 * blocking pool does, and through io_uring, one at a time and several to a submission. The ring is used through the system calls themselves, as the runtime would.
 *
 *   clang -O2 -pthread fsops.c -o fsops && taskset -c 16-19 ./fsops FILE
 *
 * FILE is a small file that exists. Each line is nanoseconds a call, for a stat and for reading the file whole, which is open, read and close.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/io_uring.h>
#include <linux/openat2.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

static const char *path;
static char buffer[65536];

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static void do_stat(void *unused) {
    (void)unused;
    struct stat info;
    if (stat(path, &info) != 0) abort();
}

static void do_read(void *unused) {
    (void)unused;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    struct stat info;
    if (fd < 0 || fstat(fd, &info) != 0) abort();
    while (read(fd, buffer, sizeof buffer) > 0) {}
    close(fd);
}

/* Without a ring or a thread: each step is asked for only if it can be had without waiting, which is what the ring tries first itself. A name that isn't in the
 * kernel's cache, or a page that isn't in memory, says EAGAIN, and that call would go to the pool. Here everything's in memory, so none does. */
static int would_wait;

static void try_stat(void *unused) {
    (void)unused;
    struct open_how how = {.flags = O_PATH | O_CLOEXEC, .resolve = RESOLVE_CACHED};
    int fd = (int)syscall(SYS_openat2, AT_FDCWD, path, &how, sizeof how);
    if (fd < 0 && errno == EAGAIN) {
        would_wait++;
        do_stat(NULL);
        return;
    }
    struct statx info;
    if (fd < 0 || statx(fd, "", AT_EMPTY_PATH | AT_STATX_DONT_SYNC, STATX_BASIC_STATS, &info) != 0) abort();
    close(fd);
}

static void try_read(void *unused) {
    (void)unused;
    struct open_how how = {.flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK, .resolve = RESOLVE_CACHED};
    int fd = (int)syscall(SYS_openat2, AT_FDCWD, path, &how, sizeof how);
    if (fd < 0 && errno == EAGAIN) {
        would_wait++;
        do_read(NULL);
        return;
    }
    struct stat info;
    if (fd < 0 || fstat(fd, &info) != 0) abort();
    struct iovec into = {buffer, sizeof buffer};
    for (;;) {
        ssize_t got = preadv2(fd, &into, 1, -1, RWF_NOWAIT);
        if (got < 0 && errno == EAGAIN) {
            would_wait++;
            got = read(fd, buffer, sizeof buffer);
        }
        if (got < 0) abort();
        if (got == 0) break;
    }
    close(fd);
}

/* The pool, as the runtime has it, in compiler/rt/tasks/pool.odin: a queue under a mutex, a condition to wake a thread, and an eventfd on the caller's epoll to say it's done. */
typedef struct Job {
    void (*fn)(void *);
    struct Job *next;
} Job;
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wake = PTHREAD_COND_INITIALIZER;
static Job *head, *tail;
static int wake_fd, epoll_fd, done_count;

static void *pool_thread(void *unused) {
    (void)unused;
    pthread_mutex_lock(&mutex);
    for (;;) {
        while (!head) pthread_cond_wait(&wake, &mutex);
        Job *job = head;
        head = job->next;
        if (!head) tail = NULL;
        pthread_mutex_unlock(&mutex);
        job->fn(NULL);
        pthread_mutex_lock(&mutex);
        done_count++;
        const uint64_t one = 1;
        (void)!write(wake_fd, &one, sizeof one);
    }
    return NULL;
}

static void pool_add(Job *job) {
    pthread_mutex_lock(&mutex);
    job->next = NULL;
    if (tail) tail->next = job;
    else head = job;
    tail = job;
    pthread_cond_signal(&wake);
    pthread_mutex_unlock(&mutex);
}

static void pool_wait(int wanted) {
    int seen = 0;
    while (seen < wanted) {
        struct epoll_event event;
        if (epoll_wait(epoll_fd, &event, 1, -1) < 1) continue;
        uint64_t count;
        (void)!read(wake_fd, &count, sizeof count);
        pthread_mutex_lock(&mutex);
        seen += done_count;
        done_count = 0;
        pthread_mutex_unlock(&mutex);
    }
}

/* The ring. */
static int ring_fd;
static unsigned *sq_tail, *sq_mask, *cq_head, *cq_tail, *cq_mask, *sq_array;
static struct io_uring_sqe *sqes;
static struct io_uring_cqe *cqes;
static unsigned queued;

static int ring_start(void) {
    struct io_uring_params p = {.flags = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN};
    ring_fd = (int)syscall(SYS_io_uring_setup, 256, &p);
    if (ring_fd < 0) return errno;
    size_t sq_size = p.sq_off.array + p.sq_entries * sizeof(unsigned), cq_size = p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe);
    if (cq_size > sq_size) sq_size = cq_size;
    char *sq = mmap(NULL, sq_size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, ring_fd, IORING_OFF_SQ_RING);
    sqes = mmap(NULL, p.sq_entries * sizeof(struct io_uring_sqe), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, ring_fd, IORING_OFF_SQES);
    if (sq == MAP_FAILED || sqes == MAP_FAILED) return errno;
    sq_tail = (unsigned *)(sq + p.sq_off.tail);
    sq_mask = (unsigned *)(sq + p.sq_off.ring_mask);
    sq_array = (unsigned *)(sq + p.sq_off.array);
    cq_head = (unsigned *)(sq + p.cq_off.head);
    cq_tail = (unsigned *)(sq + p.cq_off.tail);
    cq_mask = (unsigned *)(sq + p.cq_off.ring_mask);
    cqes = (struct io_uring_cqe *)(sq + p.cq_off.cqes);
    return 0;
}

static struct io_uring_sqe *ring_sqe(void) {
    const unsigned at = *sq_tail & *sq_mask;
    struct io_uring_sqe *sqe = &sqes[at];
    memset(sqe, 0, sizeof *sqe);
    sq_array[at] = at;
    atomic_store_explicit((_Atomic unsigned *)sq_tail, *sq_tail + 1, memory_order_release);
    queued++;
    return sqe;
}

/* Submits what's queued and waits for `wanted` completions, giving the result of the last. */
static int ring_wait(unsigned wanted) {
    int result = 0;
    while (wanted > 0) {
        if (syscall(SYS_io_uring_enter, ring_fd, queued, wanted, IORING_ENTER_GETEVENTS, NULL, 0) < 0 && errno != EINTR) abort();
        queued = 0;
        unsigned at = *cq_head;
        const unsigned end = atomic_load_explicit((_Atomic unsigned *)cq_tail, memory_order_acquire);
        for (; at != end && wanted > 0; at++, wanted--) result = cqes[at & *cq_mask].res;
        atomic_store_explicit((_Atomic unsigned *)cq_head, at, memory_order_release);
    }
    return result;
}

static struct statx statx_out[64];

static void ring_stat(int slot) {
    struct io_uring_sqe *sqe = ring_sqe();
    sqe->opcode = IORING_OP_STATX;
    sqe->fd = AT_FDCWD;
    sqe->addr = (uint64_t)(uintptr_t)path;
    sqe->len = STATX_BASIC_STATS;
    sqe->off = (uint64_t)(uintptr_t)&statx_out[slot];
}

static void ring_read_whole(void) {
    struct io_uring_sqe *sqe = ring_sqe();
    sqe->opcode = IORING_OP_OPENAT;
    sqe->fd = AT_FDCWD;
    sqe->addr = (uint64_t)(uintptr_t)path;
    sqe->open_flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK;
    const int fd = ring_wait(1);
    if (fd < 0) abort();
    for (;;) {
        sqe = ring_sqe();
        sqe->opcode = IORING_OP_READ;
        sqe->fd = fd;
        sqe->addr = (uint64_t)(uintptr_t)buffer;
        sqe->len = sizeof buffer;
        sqe->off = (uint64_t)-1;
        if (ring_wait(1) <= 0) break;
    }
    sqe = ring_sqe();
    sqe->opcode = IORING_OP_CLOSE;
    sqe->fd = fd;
    ring_wait(1);
}

static void report(const char *what, uint64_t began, int calls) { printf("%-58s %7.0f ns\n", what, (double)(now() - began) / calls); }

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    path = argv[1];
    const int n = 200000;
    wake_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    epoll_fd = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event event = {.events = EPOLLIN, .data.fd = wake_fd};
    epoll_ctl(epoll_fd, EPOLL_CTL_ADD, wake_fd, &event);
    for (int i = 0; i < 4; i++) {
        pthread_t thread;
        pthread_create(&thread, NULL, pool_thread, NULL);
    }
    const int ring_error = ring_start();
    if (ring_error) fprintf(stderr, "no io_uring here: %s\n", strerror(ring_error));

    for (int round = 0; round < 3; round++) {
        uint64_t began = now();
        for (int i = 0; i < n; i++) do_stat(NULL);
        report("stat, where it is", began, n);
        began = now();
        for (int i = 0; i < n; i++) try_stat(NULL);
        report("stat, where it is, only from the kernel's cache", began, n);
        if (would_wait) printf("  %d of those would have waited\n", would_wait);
        would_wait = 0;
        began = now();
        for (int i = 0; i < n; i++) {
            Job job = {do_stat, NULL};
            pool_add(&job);
            pool_wait(1);
        }
        report("stat, on the pool, one at a time", began, n);
        began = now();
        for (int i = 0; i < n; i += 8) {
            Job jobs[8];
            for (int k = 0; k < 8; k++) {
                jobs[k].fn = do_stat;
                pool_add(&jobs[k]);
            }
            pool_wait(8);
        }
        report("stat, on the pool, 8 waiting at once", began, n);
        if (!ring_error) {
            began = now();
            for (int i = 0; i < n; i++) {
                ring_stat(0);
                if (ring_wait(1) != 0) abort();
            }
            report("stat, io_uring, one at a time", began, n);
            began = now();
            for (int i = 0; i < n; i += 8) {
                for (int k = 0; k < 8; k++) ring_stat(k);
                ring_wait(8);
            }
            report("stat, io_uring, 8 to a submission", began, n);
        }

        began = now();
        for (int i = 0; i < n; i++) do_read(NULL);
        report("read a file whole, where it is", began, n);
        began = now();
        for (int i = 0; i < n; i++) try_read(NULL);
        report("read a file whole, where it is, only from memory", began, n);
        if (would_wait) printf("  %d of those would have waited\n", would_wait);
        would_wait = 0;
        began = now();
        for (int i = 0; i < n; i++) {
            Job job = {do_read, NULL};
            pool_add(&job);
            pool_wait(1);
        }
        report("read a file whole, on the pool, one at a time", began, n);
        if (!ring_error) {
            began = now();
            for (int i = 0; i < n; i++) ring_read_whole();
            report("read a file whole, io_uring, a submission for each step", began, n);
        }
    }
    return 0;
}
