#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <float.h>
#include <inttypes.h>
#ifdef __APPLE__
#include <malloc/malloc.h>
#define malloc_usable_size malloc_size
#define st_mtim st_mtimespec
#define st_atim st_atimespec
#else
#include <malloc.h>
#endif
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#ifdef __linux__
#include <sched.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#endif
#include <time.h>
#include <unistd.h>
#ifndef __wasi__
#include <poll.h>
#endif
#if defined(__APPLE__) || defined(__wasi__)
#include <sys/random.h> /* getentropy */
#endif

#include "sloppy.h"
#include "sloppy_vector.h"

/* Plain increments that another thread can read: its total is only looked at when the program ends. */
static _Thread_local _Atomic uint64_t sl_alloc_count, sl_free_count;
#define SL_COUNT_ONE(c) atomic_store_explicit(&(c), atomic_load_explicit(&(c), memory_order_relaxed) + 1, memory_order_relaxed)
#define SL_COUNT_OF(c) atomic_load_explicit(&(c), memory_order_relaxed)

/*
 * Small objects come and go by the hundred per request, so they don't go through malloc: a free list per size, each a push and a pop, filled from 64 KiB
 * chunks. A freed block stays on its list for the next object of that size, so memory doesn't go back to malloc, and peak use is what's kept. Like the rest of
 * the state here, the lists are per thread, so an object goes back on the list of whichever thread let go of it last.
 *
 * Under ASan everything goes to malloc, so that it can still see a use after free.
 */
#ifdef SL_ASAN
#define SL_SANITIZED 1
#else
#define SL_SANITIZED 0
#endif

enum { SL_SIZE_CLASSES = SL_SANITIZED ? 0 : 16, SL_CHUNK_BYTES = 65536 };
typedef struct SlFreeBlock {
    struct SlFreeBlock *next;
} SlFreeBlock;
static _Thread_local SlFreeBlock *sl_free_lists[16];
static _Thread_local uint32_t sl_free_counts[16];
static _Thread_local char *sl_chunk_at, *sl_chunk_end;

/*
 * With more than one thread, one can make what another frees. Left alone, the first would go on carving chunks while the second's lists grew for ever. So a list that
 * gets long gives half of itself to a common stack of batches, where a thread with an empty list looks before carving. A program with one thread never gets here.
 */
enum { SL_FREE_KEEP = 16384 };
typedef struct SlFreeBatch {
    SlFreeBlock *blocks;
    struct SlFreeBatch *next;
} SlFreeBatch;
static _Atomic bool sl_many_threads;
static _Atomic(SlFreeBatch *) sl_batch_hint[16]; /* so an empty list doesn't take the lock when there's nothing there */
static pthread_mutex_t sl_batch_lock = PTHREAD_MUTEX_INITIALIZER;

void sl_threads_began(void) { atomic_store_explicit(&sl_many_threads, true, memory_order_relaxed); }
bool sl_threads_many(void) { return atomic_load_explicit(&sl_many_threads, memory_order_relaxed); }
_Thread_local bool sl_worker_thread;
_Thread_local bool sl_worker_printed;
void (*sl_before_crossing)(void);
bool (*sl_share_quietly)(SlObj *root);
void (*sl_share_loudly)(SlObj *root);

/* The batch's own record goes in its first block, which is at least 16 bytes. */
static void sl_free_spill(size_t size_class) {
    if (!atomic_load_explicit(&sl_many_threads, memory_order_relaxed)) return;
    SlFreeBlock *first = sl_free_lists[size_class], *last = first;
    for (int i = 1; i < SL_FREE_KEEP / 2; i++) last = last->next;
    sl_free_lists[size_class] = last->next;
    sl_free_counts[size_class] -= SL_FREE_KEEP / 2;
    last->next = NULL;
    SlFreeBatch *batch = (SlFreeBatch *)first;
    SlFreeBlock *blocks = first->next; /* one fewer than half, as the first holds the record until it's taken */
    batch->blocks = blocks;
    pthread_mutex_lock(&sl_batch_lock);
    batch->next = atomic_load_explicit(&sl_batch_hint[size_class], memory_order_relaxed);
    atomic_store_explicit(&sl_batch_hint[size_class], batch, memory_order_relaxed);
    pthread_mutex_unlock(&sl_batch_lock);
}

/* Takes a block off a batch from another thread and puts the rest of the batch on this thread's list, or returns NULL if there are none. */
static SlFreeBlock *sl_free_refill(size_t size_class) {
    if (!atomic_load_explicit(&sl_batch_hint[size_class], memory_order_relaxed)) return NULL;
    pthread_mutex_lock(&sl_batch_lock);
    SlFreeBatch *batch = atomic_load_explicit(&sl_batch_hint[size_class], memory_order_relaxed);
    if (batch) atomic_store_explicit(&sl_batch_hint[size_class], batch->next, memory_order_relaxed);
    pthread_mutex_unlock(&sl_batch_lock);
    if (!batch) return NULL;
    sl_free_lists[size_class] = batch->blocks;
    sl_free_counts[size_class] = SL_FREE_KEEP / 2 - 1;
    return (SlFreeBlock *)batch;
}

/*
 * The buffers behind strings, lists and maps, which a request also goes through by the dozen. On musl they're kept for next time rather than handed back: its malloc
 * gives memory back to the system when the last block in a group goes, so a program with little in use pays an mmap and a munmap for most of these. That made `work`
 * in benchmarks/http/micro 3 times slower than on glibc; this, with sl_copy_bytes, brings it to 1.14 times. glibc needs none of it, and is 5% slower with it. They're
 * still ordinary malloc blocks, so freeing one with `free` is right. A list holds so many of each size, and a larger block always goes to malloc, so this can only keep
 * about 1 MiB. It's per thread, as above.
 */
#if defined(__linux__) && !defined(__GLIBC__) && !SL_SANITIZED
#define SL_BUF_SIZES 8
#else
#define SL_BUF_SIZES 0
#endif
enum { SL_BUF_SMALLEST = 64, SL_BUF_KEPT = 64 };
static _Thread_local SlFreeBlock *sl_buf_lists[8];
static _Thread_local uint8_t sl_buf_counts[8];

void *sl_buf_alloc(size_t bytes) {
    for (int i = 0; i < SL_BUF_SIZES; i++) {
        size_t size = (size_t)SL_BUF_SMALLEST << i;
        if (bytes > size) continue;
        SlFreeBlock *block = sl_buf_lists[i];
        if (!block) return malloc(size);
        sl_buf_lists[i] = block->next;
        sl_buf_counts[i]--;
        return block;
    }
    return malloc(bytes);
}

/*
 * glibc only gives memory back from the top of its heap as things are freed, and each time it frees an mmapped block it raises its mmap threshold, so later large
 * blocks stay on the heap too. dbui's million rows, as a thousand batches of about 35 KB with what made them in between, left 18 MB of 78 behind that way after
 * they'd gone. So what's freed here is counted, and once it reaches 4 MiB, `malloc_trim` gives back every free page the next time there's nothing to do. That took
 * 1.2 ms after dbui's drop: its cost is what there is to give back, and freeing that much cost more. Fixing the mmap threshold instead made an allocation-heavy loop
 * 10% slower, as each large block then cost an mmap and its page faults. musl gives memory back as it goes.
 *
 * A trim comes at most once in SL_TRIM_GAP_NS. A client waiting for its next large body has nothing to do, so trimming each time gave back each body's pages for
 * the next to fault in again: an 8 MiB `get` went at 3003 MiB/s, and at 8485 with no trim. The first trim after a quiet spell still comes at once, and one that
 * has to wait for the gap asks the scheduler to be back for it, so a program that goes idle gives its memory back within the gap however busy it was.
 */
#if defined(__GLIBC__) && !SL_SANITIZED
#define SL_TRIM 1
enum { SL_TRIM_AFTER = 4 << 20 };
#define SL_TRIM_GAP_NS 250000000u
static _Thread_local size_t sl_freed_bytes;
static _Thread_local uint64_t sl_trimmed_at; /* when the last one began, on the monotonic clock, which is past the gap from 0 by the time anything runs */
#else
#define SL_TRIM 0
#endif

void sl_buf_free(void *block) {
    if (!SL_BUF_SIZES || !block) {
#if SL_TRIM
        if (block) sl_freed_bytes += malloc_usable_size(block);
#endif
        free(block);
        return;
    }
    size_t usable = malloc_usable_size(block);
    for (int i = SL_BUF_SIZES - 1; i >= 0; i--) {
        if (usable < (size_t)SL_BUF_SMALLEST << i || usable >= (size_t)SL_BUF_SMALLEST << (i + 1)) continue;
        if (sl_buf_counts[i] == SL_BUF_KEPT) break;
        SlFreeBlock *kept = block;
        kept->next = sl_buf_lists[i];
        sl_buf_lists[i] = kept;
        sl_buf_counts[i]++;
        return;
    }
    free(block);
}

/* Only for growing. A large block is `realloc`'s, which might manage it without copying. */
void *sl_buf_grow(void *block, size_t bytes) {
    if (!SL_BUF_SIZES || bytes > (size_t)SL_BUF_SMALLEST << 7) return realloc(block, bytes);
    void *grown = sl_buf_alloc(bytes);
    if (!grown) return NULL;
    size_t had = malloc_usable_size(block);
    memcpy(grown, block, had < bytes ? had : bytes);
    sl_buf_free(block);
    return grown;
}

/* Not cleared. Only `size_class` is set in the header. */
static inline SlObj *sl_new_block(size_t size) {
    size_t size_class = (size + 15) / 16;
    SlObj *o;
    if (size_class < SL_SIZE_CLASSES) {
        SlFreeBlock *block = sl_free_lists[size_class];
        if (SL_UNLIKELY(!block)) {
            block = sl_free_refill(size_class);
            if (block) {
                o = (SlObj *)block;
            } else {
                if ((size_t)(sl_chunk_end - sl_chunk_at) < size_class * 16) {
                    sl_chunk_at = malloc(SL_CHUNK_BYTES);
                    if (!sl_chunk_at) abort();
                    sl_chunk_end = sl_chunk_at + SL_CHUNK_BYTES;
                }
                o = (SlObj *)sl_chunk_at;
                sl_chunk_at += size_class * 16;
            }
        } else {
            /* What `sl_give_back` checks as a block goes on, as one comes off. Not in a release build: two instructions here were enough for clang to stop inlining this into a program's loops, and the word count took 7% longer. */
            SL_INVARIANT_SLOW(((uintptr_t)block->next & 15) == 0 && sl_free_counts[size_class] > 0);
            sl_free_lists[size_class] = block->next;
            sl_free_counts[size_class]--;
            o = (SlObj *)block;
        }
        o->size_class = (uint16_t)size_class;
    } else {
        o = sl_buf_alloc(size);
        if (!o) abort();
        o->size_class = 0;
    }
    return o;
}

static inline void *sl_start_object(SlObj *o, void (*drop)(SlObj *)) {
    o->rc = 1;
    o->flags = 0;
    o->drop = drop;
    SL_COUNT_ONE(sl_alloc_count);
    return o;
}

void *sl_alloc_more(size_t size, size_t more, void (*drop)(SlObj *)) {
    SlObj *o = sl_new_block(size + more);
    memset((char *)o + sizeof(SlObj), 0, size - sizeof(SlObj));
    return sl_start_object(o, drop);
}

void *sl_alloc(size_t size, void (*drop)(SlObj *)) { return sl_alloc_more(size, 0, drop); }

/* Doubles a list's items, moving them out of the list if that's where they are. */
void *sl_list_grow(void *items, int64_t *cap, const void *inside, size_t item_size) {
    SL_INVARIANT(*cap > 0); /* twice nothing is no room, and the item that's waiting would be written past it: an empty literal, which is never the only holder, has this */
    size_t bytes = item_size * (size_t)*cap;
    void *grown = items == inside ? sl_buf_alloc(bytes * 2) : sl_buf_grow(items, bytes * 2);
    if (!grown) abort();
    if (items == inside) memcpy(grown, inside, bytes);
    *cap *= 2;
    return grown;
}

static inline void sl_give_back(SlObj *o, size_t size_class) {
    if (size_class) {
        SlFreeBlock *block = (SlFreeBlock *)o;
        block->next = sl_free_lists[size_class];
        /* A freed block's first word is its link, where its count was. So a release or a retain of something already freed moves the link by one, and no block is at an address like that. It's found here, when the next of its size is freed: in the block at the front, or as the front itself if that block has been handed out since. */
        SL_INVARIANT(!block->next || (((uintptr_t)block->next | (uintptr_t)block->next->next) & 15) == 0);
        sl_free_lists[size_class] = block;
        if (SL_UNLIKELY(++sl_free_counts[size_class] > SL_FREE_KEEP)) sl_free_spill(size_class);
    } else {
        sl_buf_free(o);
    }
    SL_COUNT_ONE(sl_free_count);
}

/*
 * Freeing is iterative: releasing the head of a long chain would otherwise recurse once per object, and tasks have small
 * stacks. A dead object's header holds the link, so this needs no memory of its own. The link has to replace the size class, which goes in its low bits,
 * since objects are aligned to 16 bytes.
 */
static _Thread_local uintptr_t sl_dead_head;
_Thread_local bool sl_draining; /* in some object's `drop`, which can't start unwinding, and which puts this aside while it waits: see tasks.c */

void sl_free(SlObj *o) {
    /* A size class past the lists is a header that something wrote over, most likely the object before it running off its end. The count and the flag are the other side of the release that sent it here. Every object that dies comes through here, and one compare was 0.6% of the word count's instructions, so it's not in a release build. */
    SL_INVARIANT_SLOW(o->size_class < 16 && o->rc == 0 && !(o->flags & SL_IMMORTAL));
    if (!o->drop) { /* holds nothing, so nothing nests */
        sl_give_back(o, o->size_class);
        return;
    }
    uintptr_t link = (uintptr_t)o | o->size_class;
    o->next_dead = sl_dead_head;
    sl_dead_head = link;
    if (sl_draining) return;
    sl_draining = true;
    while (sl_dead_head) {
        SlObj *current = (SlObj *)(sl_dead_head & ~(uintptr_t)15);
        size_t size_class = sl_dead_head & 15;
        sl_dead_head = current->next_dead;
        current->drop(current);
        sl_give_back(current, size_class);
    }
    sl_draining = false;
}

/* Set by the first `Weak`. Not static, or the compiler would see the one thing ever put in it, call that directly, and link it into every program. */
void (*sl_weak_freed)(SlObj *o);

/* Any flag at all sends an object here, but only one that other threads hold needs its count changed atomically. */
void sl_retain_slow(SlObj *o) {
    if (o->flags & SL_IMMORTAL) return;
    if (o->flags & SL_SHARED) {
        __atomic_add_fetch(&o->rc, 1, __ATOMIC_RELAXED);
    } else {
        o->rc++;
    }
}

void sl_release_slow(SlObj *o) {
    if (o->flags & SL_IMMORTAL) return;
    if (o->flags & SL_SHARED ? __atomic_sub_fetch(&o->rc, 1, __ATOMIC_ACQ_REL) != 0 : --o->rc != 0) return;
    if (o->flags & SL_WEAK) sl_weak_freed(o);
    sl_free(o);
}

/*
 * An `Atom` that's gone to another core. One lock holds a value still just long enough to read and retain it, or replace it. The other makes an `update` the only one
 * for as long as what it was given runs, so it's held across code that isn't the runtime's. Nothing waits while holding either: what's given to `update` can't give way,
 * and changing another `Atom` from inside is refused, which is the only way two of these could be taken in opposite orders. Reading one from inside is fine, as that's
 * only the first lock. Each lock is one of a set, as most `Atom`s aren't shared and there can be a great many of them.
 */
enum { SL_ATOM_LOCKS = 256 };
static pthread_mutex_t sl_atom_values[SL_ATOM_LOCKS] = {[0 ... SL_ATOM_LOCKS - 1] = PTHREAD_MUTEX_INITIALIZER};
static pthread_mutex_t sl_atom_writers[SL_ATOM_LOCKS] = {[0 ... SL_ATOM_LOCKS - 1] = PTHREAD_MUTEX_INITIALIZER};
static _Thread_local bool sl_atom_writing;

static inline size_t sl_atom_lock_of(const void *cell) { return sl_hash_int((uintptr_t)cell) & (SL_ATOM_LOCKS - 1); }

void sl_atom_value_lock(void *cell) { pthread_mutex_lock(&sl_atom_values[sl_atom_lock_of(cell)]); }
void sl_atom_value_unlock(void *cell) { pthread_mutex_unlock(&sl_atom_values[sl_atom_lock_of(cell)]); }

static void sl_check_failed(const char *where, const char *why);

/* What an `Atom.leaf`'s cell is changed under, which `sl_atom_make_leaf` sets, so that a program that never makes one links none of it. */
static void (*sl_atom_leaf_begin)(void *cell);
static void (*sl_atom_leaf_end)(void *cell);

void sl_atom_write_begin(void *cell) {
    if (SL_UNLIKELY(((SlObj *)cell)->flags & SL_LEAF)) {
        __atomic_load_n(&sl_atom_leaf_begin, __ATOMIC_RELAXED)(cell);
        return;
    }
    if (sl_atom_writing) {
        sl_check_failed(sl_where, "this changes an `Atom` or a `SharedMap` that's shared with another core from inside an `update`, and if two cores did that the other way round they would wait for each other for good: work out the new value first, or keep what has to change together in one `Atom`");
        return;
    }
    pthread_mutex_lock(&sl_atom_writers[sl_atom_lock_of(cell)]);
    sl_atom_writing = true;
}

void sl_atom_write_end(void *cell) {
    if (SL_UNLIKELY(((SlObj *)cell)->flags & SL_LEAF)) {
        __atomic_load_n(&sl_atom_leaf_end, __ATOMIC_RELAXED)(cell);
        return;
    }
    sl_atom_writing = false;
    pthread_mutex_unlock(&sl_atom_writers[sl_atom_lock_of(cell)]);
}

/* A third set, for an `Atom.leaf`: taken from inside the `update` of anything, and held by nothing that takes another, so two of these can't wait for each
 * other. While one is held, `sl_atom_writing` says so too, so that changing any other `Atom` or `SharedMap` that's shared is refused as it is inside an `update`,
 * and `sl_atom_leaf_writing` refuses another leaf. Only the first set, a value's, can be taken inside it. */
enum { SL_ATOM_ALONE_LOCKS = 64 };
static pthread_mutex_t sl_atom_alone[SL_ATOM_ALONE_LOCKS] = {[0 ... SL_ATOM_ALONE_LOCKS - 1] = PTHREAD_MUTEX_INITIALIZER};
static _Thread_local bool sl_atom_leaf_writing, sl_atom_leaf_outer;

static void sl_atom_alone_begin(void *cell) {
    /* As an array, the text is left out of a program that never makes a leaf; a literal would stay with the rest. */
    static const char INSIDE[] = "this changes an `Atom.leaf` that's shared with another core from inside the `update` of one that is too, and a leaf's lock is taken last so that it can never wait for another: change it after, or count with a `Counter`, which any `update` can";
    if (sl_atom_leaf_writing) {
        sl_check_failed(sl_where, INSIDE);
        return;
    }
    pthread_mutex_lock(&sl_atom_alone[sl_atom_lock_of(cell) % SL_ATOM_ALONE_LOCKS]);
    sl_atom_leaf_writing = true;
    sl_atom_leaf_outer = sl_atom_writing;
    sl_atom_writing = true;
}

static void sl_atom_alone_end(void *cell) {
    sl_atom_writing = sl_atom_leaf_outer;
    sl_atom_leaf_writing = false;
    pthread_mutex_unlock(&sl_atom_alone[sl_atom_lock_of(cell) % SL_ATOM_ALONE_LOCKS]);
}

void sl_atom_make_leaf(void *cell) {
    ((SlObj *)cell)->flags |= SL_LEAF;
    __atomic_store_n(&sl_atom_leaf_begin, sl_atom_alone_begin, __ATOMIC_RELAXED);
    __atomic_store_n(&sl_atom_leaf_end, sl_atom_alone_end, __ATOMIC_RELAXED);
}

/* What the other threads that hold objects have counted. They stay until the program ends, so this only grows, and there's one of each at most for each thread. */
enum { SL_MAX_COUNTED = 512 };
static _Atomic uint64_t *sl_counted[SL_MAX_COUNTED][2];
static _Atomic int sl_counted_threads;

void sl_counts_share(void) {
    const int at = atomic_fetch_add(&sl_counted_threads, 1);
    if (at >= SL_MAX_COUNTED) abort();
    sl_counted[at][0] = &sl_alloc_count;
    sl_counted[at][1] = &sl_free_count;
}

/* What's reached from a value is marked, with everything it reaches: as shared, for what goes to another core (tasks.c's part), or as immortal, for a top-level `let`.
 * The function that says what an object holds is found from its `drop`, as each type and each closure has its own. One with no `drop`, or not in the table, holds
 * nothing counted. Only a program that has one of those has a table. */
static const SlShareType **sl_share_index;
static size_t sl_share_mask;
_Thread_local SlShareWork sl_share_work;
static _Thread_local bool sl_share_forever; /* marking as immortal, not as shared */

/* A release build has this file and a program's own C in one unit, where clang would put a copy of these in each type's `share_` and in the constructor: 8 KB on a
 * plain server. They lived in tasks.c, where it couldn't, and they're no slower called. */
__attribute__((noinline)) void sl_shares_use(const SlShareType *types, int count) {
    size_t cap = 16;
    while (cap < (size_t)count * 2) cap *= 2;
    sl_share_index = calloc(cap, sizeof *sl_share_index);
    if (!sl_share_index) abort();
    sl_share_mask = cap - 1;
    for (int i = 0; i < count; i++) {
        size_t at = sl_hash_int((uintptr_t)types[i].drop) & sl_share_mask;
        while (sl_share_index[at]) at = (at + 1) & sl_share_mask;
        sl_share_index[at] = &types[i];
    }
}

/* Only this thread can see it until it's marked, so an ordinary write will do. What's marked or immortal has been seen to already, or needn't be, though something
 * shared can still be made immortal. */
__attribute__((noinline)) void sl_share_add(SlObj *o) {
    if (!o) return;
    if (o->flags & (SL_SHARED | SL_IMMORTAL)) {
        if (!SL_UNLIKELY(sl_share_forever) || (o->flags & SL_IMMORTAL)) return;
    }
    o->flags |= sl_share_forever ? SL_IMMORTAL : SL_SHARED;
    if (sl_share_work.len == sl_share_work.cap) {
        sl_share_work.cap = sl_share_work.cap ? sl_share_work.cap * 2 : 256;
        sl_share_work.items = realloc(sl_share_work.items, sl_share_work.cap * sizeof *sl_share_work.items);
        if (!sl_share_work.items) abort();
    }
    sl_share_work.items[sl_share_work.len++] = o;
}

const SlShareType *sl_share_type(SlObj *o) {
    if (!sl_share_index) return NULL;
    for (size_t at = sl_hash_int((uintptr_t)o->drop) & sl_share_mask;; at = (at + 1) & sl_share_mask) {
        const SlShareType *t = sl_share_index[at];
        if (!t || t->drop == o->drop) return t;
    }
}

/* A very long list isn't kept. */
void sl_share_walked(void) {
    sl_share_work.len = 0;
    if (sl_share_work.cap > 1 << 16) {
        free(sl_share_work.items);
        sl_share_work.items = NULL;
        sl_share_work.cap = 0;
    }
}

const char *sl_starting;

void sl_immortal_begin(void) { sl_share_forever = true; }

/* What's immortal is never freed, so it isn't counted as alive at the end either. The compiler only lets a top-level `let` hold what every thread can, so nothing
 * here should be refused; if something is, it's reported. */
void sl_immortal_end(void) {
    const char *refused = NULL;
    for (size_t at = 0; at < sl_share_work.len; at++) {
        SlObj *o = sl_share_work.items[at];
        SL_COUNT_ONE(sl_free_count);
        if (!o->drop) continue;
        const SlShareType *type = sl_share_type(o);
        if (type && type->refuse) refused = type->refuse;
        else if (type) type->trace(o);
    }
    sl_share_forever = false;
    sl_share_walked();
    if (refused) {
        char why[200];
        snprintf(why, sizeof why, "%s is only safe on the thread that made it, so a top-level `let` can't hold it", refused);
        sl_panic(sl_where, why);
    }
}

int64_t sl_live_objects(void) {
    int64_t live = (int64_t)(SL_COUNT_OF(sl_alloc_count) - SL_COUNT_OF(sl_free_count));
    const int others = atomic_load(&sl_counted_threads);
    for (int i = 0; i < others; i++) {
        if (sl_counted[i][0] && sl_counted[i][0] != &sl_alloc_count) live += (int64_t)(atomic_load_explicit(sl_counted[i][0], memory_order_relaxed) - atomic_load_explicit(sl_counted[i][1], memory_order_relaxed));
    }
    return live;
}

/*
 * Weak references. An object that has any is marked SL_WEAK. That sends its retains and releases the slow way and makes it never unique, so it's never changed in
 * place. A table finds its slot, which every `Weak` to it shares and counts. Freeing the object empties the slot, and when the last `Weak` goes, so does the mark.
 * An object nobody holds weakly pays nothing, and neither does a program with no `Weak`, which links none of this.
 */
typedef struct SlWeakSlot {
    SlObj h;
    SlObj *target; /* NULL once it's been freed */
} SlWeakSlot;

/* Slots by what they refer to, open-addressed. An object with a `Weak` can still go to another core, so its last release can be on any thread. */
static SlWeakSlot **sl_weak_slots;
static size_t sl_weak_cap, sl_weak_count;
static pthread_mutex_t sl_weak_lock = PTHREAD_MUTEX_INITIALIZER;

static void sl_weak_place(SlWeakSlot *slot) {
    size_t mask = sl_weak_cap - 1, at = sl_hash_int((uintptr_t)slot->target) & mask;
    while (sl_weak_slots[at]) at = (at + 1) & mask;
    sl_weak_slots[at] = slot;
}

static void sl_weak_resize(size_t cap) {
    SlWeakSlot **old = sl_weak_slots;
    size_t old_cap = sl_weak_cap;
    sl_weak_slots = calloc(cap, sizeof *sl_weak_slots);
    if (!sl_weak_slots) abort();
    sl_weak_cap = cap;
    for (size_t i = 0; i < old_cap; i++) {
        if (old[i]) sl_weak_place(old[i]);
    }
    free(old);
}

/* Where the slot for this is, or -1. */
static ptrdiff_t sl_weak_find(SlObj *target) {
    if (!sl_weak_count) return -1;
    size_t mask = sl_weak_cap - 1;
    for (size_t at = sl_hash_int((uintptr_t)target) & mask; sl_weak_slots[at]; at = (at + 1) & mask) {
        if (sl_weak_slots[at]->target == target) return (ptrdiff_t)at;
    }
    return -1;
}

static void sl_weak_remove(size_t at) {
    size_t mask = sl_weak_cap - 1;
    SL_INVARIANT(at < sl_weak_cap && sl_weak_slots[at]); /* not found is -1, and that's outside the table */
    /* What comes after it moves back into the gap, unless that would put it before where it hashes to. */
    for (size_t next = (at + 1) & mask; sl_weak_slots[next]; next = (next + 1) & mask) {
        size_t home = sl_hash_int((uintptr_t)sl_weak_slots[next]->target) & mask;
        if (((next - home) & mask) >= ((next - at) & mask)) {
            sl_weak_slots[at] = sl_weak_slots[next];
            at = next;
        }
    }
    sl_weak_slots[at] = NULL;
    sl_weak_count--;
    if (sl_weak_cap > 64 && sl_weak_count * 8 < sl_weak_cap) sl_weak_resize(sl_weak_cap / 2);
}

void sl_weak_slot_drop(SlObj *o) {
    SlWeakSlot *slot = (SlWeakSlot *)o;
    pthread_mutex_lock(&sl_weak_lock);
    if (slot->target) {
        sl_weak_remove((size_t)sl_weak_find(slot->target));
        if (!(slot->target->flags & SL_IMMORTAL)) __atomic_fetch_and(&slot->target->flags, (uint16_t)~SL_WEAK, __ATOMIC_RELAXED);
    }
    pthread_mutex_unlock(&sl_weak_lock);
}

static void sl_weak_forget(SlObj *o) {
    pthread_mutex_lock(&sl_weak_lock);
    size_t at = (size_t)sl_weak_find(o);
    SL_INVARIANT(at < sl_weak_cap); /* it was marked as having a `Weak`, so it has a slot */
    sl_weak_slots[at]->target = NULL;
    sl_weak_remove(at);
    pthread_mutex_unlock(&sl_weak_lock);
    o->flags &= (uint16_t)~SL_WEAK;
}

void *sl_weak_new(SlObj *o) {
    pthread_mutex_lock(&sl_weak_lock);
    ptrdiff_t at = sl_weak_find(o);
    if (at >= 0) {
        SlWeakSlot *found = sl_weak_slots[at];
        sl_retain(found);
        pthread_mutex_unlock(&sl_weak_lock);
        return found;
    }
    SlWeakSlot *slot = sl_alloc(sizeof(SlWeakSlot), sl_weak_slot_drop);
    slot->target = o;
    if ((sl_weak_count + 1) * 2 > sl_weak_cap) sl_weak_resize(sl_weak_cap ? sl_weak_cap * 2 : 64);
    sl_weak_place(slot);
    sl_weak_count++;
    __atomic_store_n(&sl_weak_freed, sl_weak_forget, __ATOMIC_RELAXED);
    /* An immortal one is never freed, and may be read-only. One that's shared is being read by other threads, whoever holds it having it held while this goes on. */
    if (!(o->flags & SL_IMMORTAL)) __atomic_fetch_or(&o->flags, (uint16_t)SL_WEAK, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&sl_weak_lock);
    return slot;
}

/* What it refers to may be on its way out on another thread, having reached zero and not yet got here to say so. That's nothing to get back. */
void *sl_weak_get(void *slot) {
    pthread_mutex_lock(&sl_weak_lock);
    SlObj *o = ((SlWeakSlot *)slot)->target;
    if (o && (o->flags & SL_SHARED)) {
        uint32_t count = __atomic_load_n(&o->rc, __ATOMIC_RELAXED);
        while (count != 0 && !__atomic_compare_exchange_n(&o->rc, &count, count + 1, true, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {}
        if (count == 0) o = NULL;
    } else {
        sl_retain(o);
    }
    pthread_mutex_unlock(&sl_weak_lock);
    return o;
}

/*
 * Cycles, by trial deletion: Bacon and Rajan's synchronous collector, started from the registered roots. Marking gray takes away every reference from inside what the
 * roots reach, and scanning finds what's left at zero: nothing outside holds it, so it's garbage. Anything else turns black again, with its counts put back. The
 * colours are in `flags` only while this runs, and nothing else runs meanwhile.
 *
 * What isn't in the table is never visited: it can't be on a cycle. Nor is anything immortal, which is never freed. A reference from either, or from a stack, a
 * channel or C, counts as one from outside, which can only keep something alive. A lent pointer isn't counted, but whoever lent it holds a counted reference for as
 * long as it's lent, from a stack or from an object held the same way, so what a parked task has lent is never found to be garbage. That makes it safe to run while
 * the scheduler waits, with every task parked partway through.
 */
enum { SL_GRAY = 4, SL_WHITE = 8, SL_CYCLE_BUDGET = 10000 };

typedef struct SlStack {
    SlObj **items;
    size_t len, cap;
} SlStack;

static void sl_push(SlStack *s, SlObj *o) {
    if (s->len == s->cap) {
        s->cap = s->cap ? s->cap * 2 : 256;
        s->items = realloc(s->items, s->cap * sizeof *s->items);
        if (!s->items) abort();
    }
    s->items[s->len++] = o;
}

static const SlCycleType **sl_type_index;
static size_t sl_type_mask;
/* Each thread has its own, as what's visited stays on the thread that made it. */
static _Thread_local SlStack sl_roots;
static _Thread_local uint32_t *sl_root_swept, sl_sweep = 1; /* beside each root, the last sweep that marked it */
static _Thread_local size_t sl_root_cursor;
static _Thread_local SlStack sl_work, sl_black, sl_candidates, sl_garbage;
static _Thread_local size_t sl_visits;
/* Not static, as with sl_weak_freed. */
int64_t (*sl_idle_hook)(SlRunElsewhere *elsewhere);
void (*sl_audit_hook)(void);

static const SlCycleType *sl_type_of(SlObj *o) {
    /* What's shared with another thread can't be gone through like this, so it counts as held from outside. An `Atom` that's on a cycle and has crossed is never collected. */
    if (!o || !o->drop || (o->flags & (SL_IMMORTAL | SL_SHARED))) return NULL;
    for (size_t at = sl_hash_int((uintptr_t)o->drop) & sl_type_mask;; at = (at + 1) & sl_type_mask) {
        const SlCycleType *t = sl_type_index[at];
        if (!t || t->drop == o->drop) return t;
    }
}

/* A root's place in the list of roots, which its type keeps right after the header, so removing it is a swap with the last. One never registered has 0. */
#define SL_ROOT_AT(o) (((size_t *)((SlObj *)(o) + 1))[0])

void *sl_cycle_root(void *o) {
    SL_ROOT_AT(o) = sl_roots.len;
    size_t had = sl_roots.cap;
    sl_push(&sl_roots, o);
    if (sl_roots.cap != had) {
        sl_root_swept = realloc(sl_root_swept, sl_roots.cap * sizeof *sl_root_swept);
        if (!sl_root_swept) abort();
    }
    sl_root_swept[sl_roots.len - 1] = 0;
    return o;
}

void sl_cycle_forget(SlObj *o) {
    size_t at = SL_ROOT_AT(o);
    if (at >= sl_roots.len || sl_roots.items[at] != o) return;
    SlObj *last = sl_roots.items[--sl_roots.len];
    sl_roots.items[at] = last;
    sl_root_swept[at] = sl_root_swept[sl_roots.len];
    SL_ROOT_AT(last) = at;
    if (sl_roots.cap > 4096 && sl_roots.len * 4 < sl_roots.cap) {
        sl_roots.cap /= 2;
        sl_roots.items = realloc(sl_roots.items, sl_roots.cap * sizeof *sl_roots.items);
        sl_root_swept = realloc(sl_root_swept, sl_roots.cap * sizeof *sl_root_swept);
    }
}

static void sl_visit_gray(SlObj *t, const char *label) {
    (void)label;
    if (!sl_type_of(t)) return;
    SL_INVARIANT(t->rc > 0); /* each reference a `trace` reports is one that's counted, so one more than the count is a `trace` that disagrees with its `drop` */
    t->rc--;
    if (!(t->flags & SL_GRAY)) {
        t->flags |= SL_GRAY;
        sl_push(&sl_work, t);
    }
}

static void sl_visit_black(SlObj *t, const char *label) {
    (void)label;
    if (!sl_type_of(t)) return;
    t->rc++;
    if (t->flags & (SL_GRAY | SL_WHITE)) {
        t->flags &= ~(SL_GRAY | SL_WHITE);
        sl_push(&sl_black, t);
    }
}

/* Puts back the counts of everything gray or white that this reaches, as it's held from outside. */
static void sl_scan_black(SlObj *s) {
    s->flags &= ~(SL_GRAY | SL_WHITE);
    sl_push(&sl_black, s);
    while (sl_black.len) {
        SlObj *o = sl_black.items[--sl_black.len];
        sl_type_of(o)->trace(o, sl_visit_black);
    }
}

static void sl_mark_gray(SlObj *root) {
    root->flags |= SL_GRAY;
    sl_push(&sl_work, root);
    while (sl_work.len) {
        SlObj *s = sl_work.items[--sl_work.len];
        const SlCycleType *type = sl_type_of(s);
        if (type->root && SL_ROOT_AT(s) < sl_roots.len && sl_roots.items[SL_ROOT_AT(s)] == s) sl_root_swept[SL_ROOT_AT(s)] = sl_sweep;
        sl_visits++;
        type->trace(s, sl_visit_gray);
    }
}

static void sl_visit_scan(SlObj *t, const char *label) {
    (void)label;
    if (sl_type_of(t)) sl_push(&sl_work, t);
}

static void sl_scan(SlObj *root) {
    sl_push(&sl_work, root);
    while (sl_work.len) {
        SlObj *s = sl_work.items[--sl_work.len];
        if (!(s->flags & SL_GRAY)) continue;
        if (s->rc > 0) {
            sl_scan_black(s);
        } else {
            s->flags = (uint16_t)((s->flags & ~SL_GRAY) | SL_WHITE);
            sl_type_of(s)->trace(s, sl_visit_scan);
        }
    }
}

static void sl_take_white(SlObj *o) {
    /* Nothing released it, so this is the only place that says it may go: nothing outside holds it, and it isn't something trial deletion never visits. */
    SL_INVARIANT(o->rc == 0 && !(o->flags & (SL_IMMORTAL | SL_SHARED | SL_GRAY)) && o->size_class < 16);
    o->flags &= ~SL_WHITE;
    sl_push(&sl_work, o);
    sl_push(&sl_garbage, o);
}

/* Puts back the count for a reference from garbage. `drop` lets go of it like any other, and what it refers to may still be in use. */
static void sl_visit_white(SlObj *t, const char *label) {
    (void)label;
    if (!sl_type_of(t)) return;
    if (t->flags & SL_WHITE) sl_take_white(t);
    t->rc++;
}

static void sl_collect_white(SlObj *root) {
    if (!(root->flags & SL_WHITE)) return;
    sl_take_white(root);
    while (sl_work.len) {
        SlObj *s = sl_work.items[--sl_work.len];
        sl_type_of(s)->trace(s, sl_visit_white);
    }
}

/* Nothing can reach what's in `sl_garbage` from here on. Each is held only by the others, so each is kept while they all let go of what they hold. */
static void sl_seal_garbage(void) {
    for (size_t i = 0; i < sl_garbage.len; i++) {
        SlObj *o = sl_garbage.items[i];
        if (o->flags & SL_WEAK) sl_weak_freed(o);
        o->rc = 1u << 30;
    }
}

/* Something a package's C cleans up can wait here, and other tasks run meanwhile. `sl_garbage` isn't empty until it's all done, and no sweep starts before that: it
 * would follow references to what's already been freed. */
static void sl_free_garbage(void *unused) {
    (void)unused;
    for (size_t i = 0; i < sl_garbage.len; i++) sl_garbage.items[i]->drop(sl_garbage.items[i]);
    for (size_t i = 0; i < sl_garbage.len; i++) sl_give_back(sl_garbage.items[i], sl_garbage.items[i]->size_class);
    sl_garbage.len = 0;
}

/* Marks from the roots after the cursor until about `budget` objects have been visited, and leaves what's garbage white. A root already reached from another this
 * sweep is skipped, so connected objects are marked once a sweep however many roots they have. The first root goes however much it reaches, so a large cycle is
 * still collected: a share is the budget or the largest thing one root reaches, whichever is more. */
static void sl_mark_from_roots(size_t budget) {
    sl_visits = 0;
    sl_candidates.len = 0;
    for (; sl_root_cursor < sl_roots.len; sl_root_cursor++) {
        SlObj *root = sl_roots.items[sl_root_cursor];
        if (sl_root_swept[sl_root_cursor] == sl_sweep || !sl_type_of(root)) continue;
        if (sl_visits >= budget) break;
        sl_mark_gray(root);
        sl_push(&sl_candidates, root);
    }
    for (size_t i = 0; i < sl_candidates.len; i++) sl_scan(sl_candidates.items[i]);
}

/* Tasks can read it from more than one thread, and one word means a reader never sees half of a change. */
static _Atomic int64_t sl_clock_still = INT64_MIN;

void sl_clock_hold(int64_t nanos) { atomic_store_explicit(&sl_clock_still, nanos, memory_order_relaxed); }

int64_t sl_clock_held(void) { return atomic_load_explicit(&sl_clock_still, memory_order_relaxed); }

void sl_clock_release(void) { sl_clock_hold(INT64_MIN); }

static SlString *sl_uuid_text(const unsigned char bytes[16]) {
    static const char DIGITS[] = "0123456789abcdef";
    char *out = sl_buf_alloc(37);
    int to = 0;
    for (int i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10) out[to++] = '-';
        out[to++] = DIGITS[bytes[i] >> 4];
        out[to++] = DIGITS[bytes[i] & 15];
    }
    out[36] = 0;
    return sl_string_take(out, 36);
}

/* RFC 9562's version 4, or 7: the milliseconds since 1970, then where in that millisecond, in 4096ths, as PostgreSQL 18 does, so ones made in order sort in
 * order to about a quarter of a microsecond. A test that holds the clock with `time.TestClock` holds this one too. */
SlString *sl_uuid_new(int64_t version) {
    unsigned char bytes[16];
    if (getentropy(bytes, sizeof bytes) != 0) return NULL;
    if (version == 7) {
        int64_t nanos = sl_clock_held();
        if (nanos == INT64_MIN) {
            struct timespec now;
            clock_gettime(CLOCK_REALTIME, &now);
            nanos = (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
        }
        if (nanos < 0) nanos = 0;
        uint64_t millis = (uint64_t)(nanos / 1000000);
        uint32_t fraction = (uint32_t)(nanos % 1000000 * 4096 / 1000000);
        for (int i = 0; i < 6; i++) bytes[i] = (unsigned char)(millis >> (40 - 8 * i));
        bytes[6] = (unsigned char)(fraction >> 8);
        bytes[7] = (unsigned char)fraction;
    }
    bytes[6] = (unsigned char)((bytes[6] & 0x0f) | (version == 7 ? 0x70 : 0x40));
    bytes[8] = (unsigned char)((bytes[8] & 0x3f) | 0x80);
    return sl_uuid_text(bytes);
}

/* Hex digits of either case, with the hyphens where they go, and nothing else. */
SlString *sl_uuid_parse(const SlString *text) {
    if (text->len != 36) return NULL;
    unsigned char bytes[16];
    int at = 0;
    for (int i = 0; i < 16; i++) {
        if (at == 8 || at == 13 || at == 18 || at == 23) {
            if (text->bytes[at] != '-') return NULL;
            at++;
        }
        int pair = 0;
        for (int half = 0; half < 2; half++, at++) {
            char c = text->bytes[at];
            int digit = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
            if (digit < 0) return NULL;
            pair = pair << 4 | digit;
        }
        bytes[i] = (unsigned char)pair;
    }
    return sl_uuid_text(bytes);
}

static uint64_t sl_clock_ns(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000u + (uint64_t)now.tv_nsec;
}

/*
 * When the program has nothing to do, a share of the roots is swept. Once a sweep has been round them all, another starts only if something's been made or freed
 * since it began. Each share is about SL_CYCLE_BUDGET objects, well under a millisecond, and the next waits 50 times as long as that one took, so this is at most
 * 2% of the time, not counting what freeing the garbage takes. An unfinished sweep says how long until it wants to go on, so a program about to wait for good is
 * woken for it.
 */
static _Thread_local uint64_t sl_sweep_began, sl_swept_at, sl_next_share;
static _Thread_local bool sl_sweeping;

static int64_t sl_cycles_idle(SlRunElsewhere *elsewhere) {
    if (sl_garbage.len) return -1; /* a cleanup is waiting for something, which is what the program waits for too */
    uint64_t activity = SL_COUNT_OF(sl_alloc_count) + SL_COUNT_OF(sl_free_count);
    if (!sl_sweeping) {
        if (activity == sl_swept_at || sl_roots.len == 0) return -1;
        sl_sweeping = true;
        sl_sweep_began = activity;
        sl_root_cursor = 0;
        sl_sweep++;
    }
    uint64_t started = sl_clock_ns();
    if (started >= sl_next_share) {
        sl_mark_from_roots(SL_CYCLE_BUDGET);
        for (size_t i = 0; i < sl_candidates.len; i++) sl_collect_white(sl_candidates.items[i]);
        sl_seal_garbage();
        const bool handed_on = sl_garbage.len && elsewhere && elsewhere(sl_free_garbage, NULL);
        if (!handed_on) sl_free_garbage(NULL);
        if (sl_root_cursor >= sl_roots.len) {
            sl_sweeping = false;
            sl_swept_at = sl_sweep_began;
        }
        uint64_t ended = sl_clock_ns();
        sl_next_share = ended + 50 * (ended - started);
        if (handed_on) return 0;
        started = ended;
        /* What it freed is something that happened, so there's one more sweep to see that nothing else came of it. */
        if (!sl_sweeping && SL_COUNT_OF(sl_alloc_count) + SL_COUNT_OF(sl_free_count) == sl_swept_at) return -1;
    }
    return (int64_t)((sl_next_share - started) / 1000000 + 1);
}

int64_t sl_idle(SlRunElsewhere *elsewhere) {
    int64_t again = sl_idle_hook ? sl_idle_hook(elsewhere) : -1;
#if SL_TRIM
    if (sl_freed_bytes >= SL_TRIM_AFTER) {
        const uint64_t now = sl_clock_ns(), since = now - sl_trimmed_at;
        if (since >= SL_TRIM_GAP_NS) {
            malloc_trim(0);
            sl_freed_bytes = 0;
            sl_trimmed_at = now;
        } else {
            const int64_t due = (int64_t)((SL_TRIM_GAP_NS - since) / 1000000 + 1);
            if (again < 0 || due < again) again = due;
        }
    }
#endif
    return again;
}

/* The way back from a white object to the root a search started at, by breadth, so the cycle reported is a short one. */
typedef struct SlTrail {
    SlObj *o, *parent;
    const char *label;
} SlTrail;
static SlTrail *sl_trail;
static size_t sl_trail_mask, sl_trail_count;
static SlObj *sl_trail_root, *sl_trail_from, *sl_trail_end;
static const char *sl_trail_end_label;

static SlTrail *sl_trail_find(SlObj *o) {
    for (size_t at = sl_hash_int((uintptr_t)o) & sl_trail_mask;; at = (at + 1) & sl_trail_mask) {
        if (!sl_trail[at].o || sl_trail[at].o == o) return &sl_trail[at];
    }
}

static void sl_visit_trail(SlObj *t, const char *label) {
    if (sl_trail_end || !sl_type_of(t) || !(t->flags & SL_WHITE)) return;
    if (t == sl_trail_root) {
        sl_trail_end = sl_trail_from;
        sl_trail_end_label = label;
        return;
    }
    SlTrail *at = sl_trail_find(t);
    if (at->o) return;
    *at = (SlTrail){t, sl_trail_from, label};
    sl_push(&sl_work, t);
    if (++sl_trail_count * 2 > sl_trail_mask) {
        SlTrail *old = sl_trail;
        size_t old_cap = sl_trail_mask + 1;
        sl_trail_mask = old_cap * 2 - 1;
        sl_trail = calloc(old_cap * 2, sizeof *sl_trail);
        if (!sl_trail) abort();
        for (size_t i = 0; i < old_cap; i++) {
            if (old[i].o) *sl_trail_find(old[i].o) = old[i];
        }
        free(old);
    }
}

static void sl_say_step(SlBuilder *b, SlObj *from, const char *label) {
    const char *name = sl_type_of(from)->name;
    if (!*name && !*label) return;
    if (b->len > 0) sl_b_text(b, " -> ");
    sl_b_text(b, name);
    sl_b_text(b, label);
}

/* At the end, under SLOPPY_CHECK_LEAKS: everything is a candidate, with no budget, and each cycle that's garbage is reported once, by its types and fields. */
static void sl_cycles_audit(void) {
    if (sl_garbage.len) return; /* the program ended while a cleanup waited, and what's half freed can't be gone through */
    sl_root_cursor = 0;
    sl_sweep++;
    sl_mark_from_roots(SIZE_MAX / 4);
    enum { SAID = 20, TRIED = 1000 };
    char *said[SAID];
    int said_count = 0, tried = 0;
    for (size_t i = 0; i < sl_roots.len && tried < TRIED && said_count < SAID; i++) {
        SlObj *root = sl_roots.items[i];
        if (!(root->flags & SL_WHITE)) continue;
        tried++;
        sl_trail_mask = 63;
        sl_trail_count = 0;
        sl_trail = calloc(64, sizeof *sl_trail);
        if (!sl_trail) abort();
        sl_trail_root = root;
        sl_trail_end = NULL;
        sl_push(&sl_work, root);
        for (size_t head = 0; head < sl_work.len && !sl_trail_end; head++) {
            sl_trail_from = sl_work.items[head];
            sl_type_of(sl_trail_from)->trace(sl_trail_from, sl_visit_trail);
        }
        sl_work.len = 0;
        if (sl_trail_end) {
            /* From the end back to the root, then printed the other way round, up to 64 steps. */
            SlStack path = {0};
            for (SlObj *o = sl_trail_end; path.len < 64; o = sl_trail_find(o)->parent) {
                sl_push(&path, o);
                if (o == root) break;
            }
            SlBuilder b;
            sl_b_init(&b);
            for (size_t k = path.len; k-- > 0;) {
                SlObj *o = path.items[k];
                const char *label = k == 0 ? sl_trail_end_label : sl_trail_find(path.items[k - 1])->label;
                sl_say_step(&b, o, label);
            }
            free(path.items);
            sl_b_bytes(&b, "", 1);
            bool again = false;
            for (int k = 0; k < said_count; k++) again = again || strcmp(said[k], b.bytes) == 0;
            if (again) {
                sl_b_free(&b);
            } else {
                fprintf(stderr, "leaked cycle: %s\n", b.bytes);
                said[said_count++] = strdup(b.bytes);
                sl_b_free(&b);
            }
        }
        free(sl_trail);
    }
    for (int k = 0; k < said_count; k++) free(said[k]);
}

void sl_cycles_use(const SlCycleType *types, int count) {
    size_t cap = 16;
    while (cap < (size_t)count * 2) cap *= 2;
    sl_type_index = calloc(cap, sizeof *sl_type_index);
    if (!sl_type_index) abort();
    sl_type_mask = cap - 1;
    for (int i = 0; i < count; i++) {
        size_t at = sl_hash_int((uintptr_t)types[i].drop) & sl_type_mask;
        while (sl_type_index[at]) at = (at + 1) & sl_type_mask;
        sl_type_index[at] = &types[i];
    }
    sl_idle_hook = sl_cycles_idle;
    sl_audit_hook = sl_cycles_audit;
}

void sl_report_leaks(void) {
    if (sl_audit_hook) sl_audit_hook();
    fprintf(stderr, "leaked %lld objects\n", (long long)sl_live_objects());
}

/* musl's memcpy is a `rep movs`, which is slow to get going, and most of what's copied here is a word or two. glibc's already does this. */
static inline void sl_copy_bytes(char *to, const char *from, size_t n) {
    if (SL_BUF_SIZES && n <= 32) {
        if (n >= 16) {
            char head[16], tail[16];
            __builtin_memcpy(head, from, 16);
            __builtin_memcpy(tail, from + n - 16, 16);
            __builtin_memcpy(to, head, 16);
            __builtin_memcpy(to + n - 16, tail, 16);
        } else if (n >= 8) {
            uint64_t head, tail;
            __builtin_memcpy(&head, from, 8);
            __builtin_memcpy(&tail, from + n - 8, 8);
            __builtin_memcpy(to, &head, 8);
            __builtin_memcpy(to + n - 8, &tail, 8);
        } else {
            for (size_t i = 0; i < n; i++) to[i] = from[i];
        }
        return;
    }
    memcpy(to, from, n);
}

static void sl_string_drop(SlObj *o) { sl_buf_free((void *)((SlString *)o)->bytes); }

struct SlJson {
    char *bytes;
    size_t size, capacity;
    int casing; /* a `json.Format`'s, by `Casing.__number`: 0 as written, then snake_case, kebab-case, PascalCase and camelCase */
    char *tag;  /* `"kind":`, written out, or NULL for `"type":` */
    size_t tag_size;
    bool numbers; /* a `Decimal` is a number, as `json.format(decimalForm: .Number)` has it */
    bool sparse;  /* a `None` in an object is left out with its key, as `json.format(noneForm: .LeftOut)` has it */
    int depth;    /* how many `{` and `[` are open, as `json_nest` counts them */
};

SlJson *sl_json_new(void) {
    SlJson *j = malloc(sizeof *j);
    if (!j) abort();
    *j = (SlJson){malloc(256), 0, 256, 0, NULL, 0, false, false, 0};
    if (!j->bytes) abort();
    return j;
}

/* Counts the levels a piece of what's written opens and closes, and panics instead of writing one too many. A writer opens a level with a piece
   that starts with `{` or `[` and doesn't end with `}` or `]`, and closes it with a piece that's only `}` or `]`; `| 0x20` makes a `[` a `{` and
   a `]` a `}`. Each level takes a writer's call or two, so a value nested deep enough would run out of stack, and 1000 is well inside a task's
   stack in a debug build. Returns whether to write the piece. The message is an array of its own, as a literal stays in a program that has
   no JSON, beside every other literal. */
static const char json_too_deep[] = "this is nested more than 1000 deep, which is too deep to write as JSON";
static bool json_nest(SlJson *j, const char *text, size_t len) {
    if (len == 0) return true;
    if ((text[0] | 0x20) == '{' && (text[len - 1] | 0x20) != '}') {
        if (j->depth >= 1000) {
            sl_check_failed(sl_where, json_too_deep);
            return false;
        }
        j->depth++;
    } else if (len == 1 && (text[0] | 0x20) == '}') {
        j->depth--;
    }
    return true;
}

void sl_json_free(SlJson *j) {
    free(j->bytes);
    free(j->tag);
    free(j);
}

static inline char *json_room(SlJson *j, size_t more) {
    if (j->capacity - j->size < more + 1) { /* + 1 for the NUL a string ends with */
        size_t capacity = j->capacity * 2;
        if (capacity < j->size + more + 1) capacity = j->size + more + 1;
        j->bytes = realloc(j->bytes, capacity);
        if (!j->bytes) abort();
        j->capacity = capacity;
    }
    return j->bytes + j->size;
}

/* A piece that starts with the `,` between two entries, where the entry before it was left out and it's now the object's first. */
static inline bool json_first_after_all(const SlJson *j, const char *text, size_t len) {
    return j->sparse && len > 0 && text[0] == ',' && j->size > 0 && j->bytes[j->size - 1] == '{';
}

void sl_json_raw(SlJson *j, const SlString *text) {
    if (!json_nest(j, text->bytes, (size_t)text->len)) return;
    const size_t skip = json_first_after_all(j, text->bytes, (size_t)text->len);
    memcpy(json_room(j, (size_t)text->len), text->bytes + skip, (size_t)text->len - skip);
    j->size += (size_t)text->len - skip;
}

/* A `None`: `null`, or nothing where a format leaves them out. In an object its key goes too, with the `,` before it: what's written ends
   with the key and its `:`, and a `"` inside a key has a `\` before it, so the key starts at the last `"` that has none. In a list it stays
   `null`, as leaving it out would move the rest. */
void sl_json_none(SlJson *j) {
    if (j->sparse && j->size > 2 && j->bytes[j->size - 1] == ':') {
        size_t at = j->size - 3;
        while (j->bytes[at] != '"' || j->bytes[at - 1] == '\\') at--;
        if (j->bytes[at - 1] == ',') at--;
        j->size = at;
        return;
    }
    char *to = json_room(j, 4);
    to[0] = 'n', to[1] = 'u', to[2] = 'l', to[3] = 'l';
    j->size += 4;
}

void sl_json_sparse(SlJson *j) { j->sparse = true; }

void sl_json_text(SlJson *j, const SlString *text) {
    static const char HEX[] = "0123456789abcdef";
    const unsigned char *in = (const unsigned char *)text->bytes;
    const size_t n = (size_t)text->len;
    char *to = json_room(j, n + 2); /* enough if nothing needs escaping, and each thing that does makes sure of the room again */
    *to++ = '"';
    const unsigned char *at = in, *const end = in + n;
    for (;;) {
        const unsigned char *const plain = sl_json_plain_end(at, end);
        memcpy(to, at, (size_t)(plain - at));
        to += plain - at;
        if (plain == end) break;
        const unsigned char b = *plain;
        at = plain + 1;
        j->size = (size_t)(to - j->bytes);
        to = json_room(j, 6 + (size_t)(end - at) + 1); /* the longest this one can be, what's left, and the quote */
        *to++ = '\\';
        switch (b) {
        case '"': *to++ = '"'; break;
        case '\\': *to++ = '\\'; break;
        case '\n': *to++ = 'n'; break;
        case '\r': *to++ = 'r'; break;
        case '\t': *to++ = 't'; break;
        default:
            memcpy(to, "u00", 3);
            to[3] = HEX[b >> 4];
            to[4] = HEX[b & 15];
            to += 5;
        }
    }
    *to++ = '"';
    j->size = (size_t)(to - j->bytes);
}

/* Between quotes, which is all it needs, as nothing in the alphabet is escaped. */
void sl_json_base64(SlJson *j, const SlString *data) {
    const size_t size = sl_base64_size((size_t)data->len, true);
    char *to = json_room(j, size + 2);
    *to = '"';
    sl_base64_into(to + 1, (const unsigned char *)data->bytes, (size_t)data->len, false, true);
    to[size + 1] = '"';
    j->size += size + 2;
}

void sl_json_int(SlJson *j, int64_t value) {
    char digits[24];
    int at = (int)sizeof digits;
    uint64_t rest = value < 0 ? 0u - (uint64_t)value : (uint64_t)value;
    do {
        digits[--at] = (char)('0' + rest % 10);
        rest /= 10;
    } while (rest);
    if (value < 0) digits[--at] = '-';
    const size_t count = sizeof digits - (size_t)at;
    memcpy(json_room(j, count), digits + at, count);
    j->size += count;
}

/* How a `json.Format` spells what's written from here on. Only a program that has one generates writers that ask. */
void sl_json_spell(SlJson *j, int64_t casing, const SlString *tag) {
    j->casing = (int)casing;
    const size_t at = j->size;
    sl_json_text(j, tag);
    *json_room(j, 1) = ':';
    j->size++;
    free(j->tag);
    j->tag_size = j->size - at;
    j->tag = malloc(j->tag_size);
    if (!j->tag) abort();
    memcpy(j->tag, j->bytes + at, j->tag_size);
    j->size = at;
}

void sl_json_numbers(SlJson *j) { j->numbers = true; }

/* A `Decimal`'s text has nothing to escape. */
void sl_json_decimal(SlJson *j, const SlString *text) {
    const size_t n = (size_t)text->len, quotes = j->numbers ? 0 : 1;
    char *to = json_room(j, n + 2 * quotes);
    if (quotes) *to++ = '"';
    memcpy(to, text->bytes, n);
    if (quotes) to[n] = '"';
    j->size += n + 2 * quotes;
}

/* A record's key, with what's around it, as each casing spells it, in `Casing.__number`'s order, separated by a 1 byte, which written JSON can't
   contain. One string, since each string passed is counted on the way in and out. */
void sl_json_key(SlJson *j, const SlString *spellings) {
    const char *at = spellings->bytes, *end = at + spellings->len;
    for (int skip = j->casing; skip > 0; skip--) at = (const char *)memchr(at, 1, (size_t)(end - at)) + 1;
    const char *stop = memchr(at, 1, (size_t)(end - at));
    const size_t n = (size_t)((stop ? stop : end) - at);
    if (!json_nest(j, at, n)) return;
    const size_t skip = json_first_after_all(j, at, n);
    memcpy(json_room(j, n), at + skip, n - skip);
    j->size += n - skip;
}

/* A variant's fields go beside its tag, so one that a format spells as the tag would be one key twice. `fields` are each field's three spellings, as `sl_json_key`
   has them, with a 2 byte between fields. Returns what's wrong, if anything, for the caller to panic with, so `catchPanic` can catch it. */
static SlString *json_tag_clash(int casing, const char *tag, size_t tag_len, const SlString *variant, const SlString *fields) {
    const char *at = fields->bytes, *end = at + fields->len;
    while (at < end) {
        const char *field_end = memchr(at, 2, (size_t)(end - at));
        if (!field_end) field_end = end;
        const char *spelling = at;
        for (int skip = casing; skip > 0 && spelling < field_end; skip--) {
            const char *next = memchr(spelling, 1, (size_t)(field_end - spelling));
            spelling = next ? next + 1 : field_end;
        }
        const char *stop = memchr(spelling, 1, (size_t)(field_end - spelling));
        const size_t n = (size_t)((stop ? stop : field_end) - spelling);
        if (n == tag_len && memcmp(spelling, tag, n) == 0) {
            char why[512];
            const int len = snprintf(why, sizeof why, "`%.*s` has a field that this format calls `%.*s`, which is what says which variant a union is, so one of the two needs another name", (int)variant->len, variant->bytes, (int)tag_len, tag);
            return sl_string_copy(why, len < (int)sizeof why ? len : (int)sizeof why - 1);
        }
        at = field_end + 1;
    }
    return NULL;
}

/* The key that says which variant a union is, between what goes before and after it, for a variant with these fields. NULL once it's written, or why it can't be. */
SlString *sl_json_tag(SlJson *j, const SlString *before, const SlString *after, const SlString *fields) {
    if (fields->len > 0) {
        /* `after` is the variant's name in quotes. */
        const SlString variant = {.len = after->len - 2, .bytes = after->bytes + 1};
        SlString *why = j->tag ? json_tag_clash(j->casing, j->tag + 1, j->tag_size - 3, &variant, fields) : json_tag_clash(j->casing, "type", 4, &variant, fields);
        if (why) return why;
    }
    sl_json_raw(j, before);
    if (j->tag) {
        memcpy(json_room(j, j->tag_size), j->tag, j->tag_size);
        j->size += j->tag_size;
    } else {
        memcpy(json_room(j, 7), "\"type\":", 7);
        j->size += 7;
    }
    sl_json_raw(j, after);
    return NULL;
}

SlString *sl_json_take(SlJson *j) {
    char *bytes = j->bytes;
    const size_t size = j->size;
    bytes[size] = 0;
    j->bytes = NULL;
    j->size = j->capacity = 0;
    return sl_string_take(bytes, (int64_t)size);
}

/* All open objects share one fixed stack of notes for finding duplicate keys. The notes
   point into the input or, for escaped keys, into separately allocated buffers. */
enum { JSON_SEEN_KEYS = 256 };

typedef struct JsonKeyBuffer {
    struct JsonKeyBuffer *previous;
    size_t room;
    int slot;
    char bytes[];
} JsonKeyBuffer;

struct SlJsonIn {
    const unsigned char *at, *end;
    const unsigned char *key;
    size_t key_len;
    int64_t depth, max_depth; /* `json.decode`'s `maxDepth` */
    int seen;
    bool first, failed;
    int casing;      /* as `SlJson`'s */
    const SlString *tag; /* or NULL for `type` */
    JsonKeyBuffer *escaped;
    struct {
        const unsigned char *at;
        size_t len;
    } seen_keys[JSON_SEEN_KEYS];
    /* As `sl_string_hash` has it, so keys a map can't tell apart cost what they cost there. Only past an object's 64th key, and apart from the
       rest, which are compared more often and so are packed together. */
    uint64_t seen_hash[JSON_SEEN_KEYS];
};

SlJsonIn *sl_json_in_new(const SlString *text, int64_t max_depth) {
    SlJsonIn *r = malloc(sizeof *r);
    if (!r) abort();
    r->at = (const unsigned char *)text->bytes;
    r->end = r->at + text->len;
    r->depth = 0;
    r->max_depth = max_depth;
    r->seen = 0;
    r->first = r->failed = false;
    r->key = NULL;
    r->key_len = 0;
    r->casing = 0;
    r->tag = NULL;
    r->escaped = NULL;
    return r;
}

static void json_drop_key(SlJsonIn *r) {
    JsonKeyBuffer *key = r->escaped;
    r->escaped = key->previous;
    free(key);
}

void sl_json_in_free(SlJsonIn *r) {
    while (r->escaped) json_drop_key(r);
    free(r);
}

/* The text ends in a NUL, which nothing here takes for the start of anything, so running into it stops whatever's reading. */
static inline void json_space(SlJsonIn *r) {
    while (*r->at == ' ' || *r->at == '\n' || *r->at == '\t' || *r->at == '\r') r->at++;
}

bool sl_json_in_finished(SlJsonIn *r) {
    json_space(r);
    return !r->failed && r->at == r->end;
}

bool sl_json_in_failed(SlJsonIn *r) { return r->failed; }

static bool json_open(SlJsonIn *r, unsigned char c) {
    json_space(r);
    if (*r->at != c || r->depth >= r->max_depth) return false;
    r->at++;
    r->depth++;
    r->first = true;
    return true;
}

bool sl_json_in_object(SlJsonIn *r) { return json_open(r, '{'); }
bool sl_json_in_array(SlJsonIn *r) { return json_open(r, '['); }

/* Whether there's another thing before `close`, past the comma if there is one. */
static int64_t json_more(SlJsonIn *r, unsigned char close) {
    json_space(r);
    if (*r->at == close) {
        r->at++;
        r->depth--;
        r->first = false;
        return 0;
    }
    if (r->first) {
        r->first = false;
        return 1;
    }
    if (*r->at != ',') return -1;
    r->at++;
    json_space(r);
    return 1;
}

int64_t sl_json_in_item(SlJsonIn *r) {
    const int64_t more = json_more(r, ']');
    if (more <= 0) return more;
    return 1 + (r->end - r->at);
}

int64_t sl_json_in_left(SlJsonIn *r) { return r->end - r->at; }

/* Just past a complete item in the outermost list. An abandoned reader may have been
   several objects deep; none of their keys are needed for the next item. */
void sl_json_in_resume_list(SlJsonIn *r, int64_t left) {
    r->at = r->end - left;
    r->depth = 1;
    r->first = r->failed = false;
    r->seen = 0;
}

static bool json_escaped_key(SlJsonIn *r, const unsigned char *start);

int64_t sl_json_in_key(SlJsonIn *r) {
    const int64_t more = json_more(r, '}');
    if (more <= 0) return more;
    if (*r->at != '"') return -1;
    const unsigned char *start = ++r->at;
    r->at = sl_json_plain_end(start, r->end);
    if (*r->at == '"') {
        r->key = start;
        r->key_len = (size_t)(r->at - start);
        r->at++;
    } else if (!json_escaped_key(r, start)) return -1;
    json_space(r);
    if (*r->at != ':') return -1;
    r->at++;
    return 1;
}

bool sl_json_in_key_is(SlJsonIn *r, const SlString *name) { return r->key_len == (size_t)name->len && memcmp(r->key, name->bytes, r->key_len) == 0; }

void sl_json_in_spell(SlJsonIn *r, int64_t casing, const SlString *tag) {
    r->casing = (int)casing;
    r->tag = tag;
}

bool sl_json_in_key_spelled(SlJsonIn *r, const SlString *spellings) {
    const char *at = spellings->bytes, *end = at + spellings->len;
    for (int skip = r->casing; skip > 0; skip--) at = (const char *)memchr(at, 1, (size_t)(end - at)) + 1;
    /* An unescaped key can itself contain the separator, so compare just this spelling. */
    const char *stop = memchr(at, 1, (size_t)(end - at));
    return r->key_len == (size_t)((stop ? stop : end) - at) && memcmp(r->key, at, r->key_len) == 0;
}

SlString *sl_json_in_tag_free(SlJsonIn *r, const SlString *variant, const SlString *fields) {
    return r->tag ? json_tag_clash(r->casing, r->tag->bytes, (size_t)r->tag->len, variant, fields) : json_tag_clash(r->casing, "type", 4, variant, fields);
}

bool sl_json_in_tag_is(SlJsonIn *r) {
    if (!r->tag) return r->key_len == 4 && memcmp(r->key, "type", 4) == 0;
    return r->key_len == (size_t)r->tag->len && memcmp(r->key, r->tag->bytes, r->key_len) == 0;
}

int64_t sl_json_in_mark(SlJsonIn *r) { return r->seen; }

/* An object's first 64 keys, counted from its own mark, are compared by decoded bytes: there are seldom more, and a hash
   of each costs more than those comparisons. From its 65th the search is by hash, out of line, one copy for the program, so a search of 256 is a
   comparison of numbers. */
enum { JSON_PLAIN_KEYS = 64 };

static uint64_t json_key_hash(const unsigned char *key, size_t len) {
    uint64_t hash = 1469598103934665603ull;
    for (size_t i = 0; i < len; i++) hash = (hash ^ key[i]) * 1099511628211ull;
    return hash;
}

__attribute__((noinline)) static bool json_note_hashed(SlJsonIn *r, int mark) {
    if (r->seen - mark == JSON_PLAIN_KEYS) { /* the first key past them, so the ones before get their hashes now */
        for (int i = mark; i < r->seen; i++) r->seen_hash[i] = json_key_hash(r->seen_keys[i].at, r->seen_keys[i].len);
    }
    const uint64_t hash = json_key_hash(r->key, r->key_len);
    for (int i = mark; i < r->seen; i++) {
        if (r->seen_hash[i] == hash && r->seen_keys[i].len == r->key_len && memcmp(r->seen_keys[i].at, r->key, r->key_len) == 0) return false;
    }
    if (r->seen == JSON_SEEN_KEYS) return false;
    r->seen_keys[r->seen].at = r->key;
    r->seen_keys[r->seen].len = r->key_len;
    r->seen_hash[r->seen++] = hash;
    return true;
}

bool sl_json_in_note(SlJsonIn *r, int64_t mark) {
    if (r->seen - (int)mark >= JSON_PLAIN_KEYS) return json_note_hashed(r, (int)mark);
    for (int i = (int)mark; i < r->seen; i++) {
        if (r->seen_keys[i].len == r->key_len && memcmp(r->seen_keys[i].at, r->key, r->key_len) == 0) return false;
    }
    if (r->seen == JSON_SEEN_KEYS) return false;
    r->seen_keys[r->seen].at = r->key;
    r->seen_keys[r->seen++].len = r->key_len;
    return true;
}

void sl_json_in_leave(SlJsonIn *r, int64_t mark) { r->seen = (int)mark; }

static bool json_number(SlJsonIn *r, bool *whole) {
    const unsigned char *p = r->at;
    if (*p == '-') p++;
    if (*p < '0' || *p > '9' || (*p == '0' && p[1] >= '0' && p[1] <= '9')) return false;
    while (*p >= '0' && *p <= '9') p++;
    *whole = *p != '.' && *p != 'e' && *p != 'E';
    if (*p == '.') {
        p++;
        if (*p < '0' || *p > '9') return false;
        while (*p >= '0' && *p <= '9') p++;
    }
    if (*p == 'e' || *p == 'E') {
        p++;
        if (*p == '+' || *p == '-') p++;
        if (*p < '0' || *p > '9') return false;
        while (*p >= '0' && *p <= '9') p++;
    }
    r->key = p; /* where it ends, which the caller moves to */
    return true;
}

/* A whole number of 19 digits or more, which may be past an `int`'s range; one of 18 never comes here. */
__attribute__((noinline, cold)) static int64_t json_int19(SlJsonIn *r, const unsigned char *digits, bool negative) {
    if (r->key - digits > 19) {
        r->failed = true;
        return 0;
    }
    uint64_t value = 0; /* 19 digits are less than 2^64, so this can't wrap */
    for (const unsigned char *p = digits; p < r->key; p++) value = value * 10 + (uint64_t)(*p - '0');
    if (value > (uint64_t)INT64_MAX + negative) { /* one more for a negative, which reaches -2^63 */
        r->failed = true;
        return 0;
    }
    r->at = r->key;
    if (!negative) return (int64_t)value;
    return value == (uint64_t)INT64_MAX + 1 ? INT64_MIN : -(int64_t)value;
}

int64_t sl_json_in_int(SlJsonIn *r) {
    json_space(r);
    bool whole;
    const unsigned char *const start = r->at;
    if (!json_number(r, &whole) || !whole) {
        r->failed = true;
        return 0;
    }
    const unsigned char *p = start + (*start == '-');
    if (r->key - p > 18) return json_int19(r, p, *start == '-');
    int64_t value = 0;
    for (; p < r->key; p++) value = value * 10 + (*p - '0');
    r->at = r->key;
    return *start == '-' ? -value : value;
}

/* A `u64`, up to 20 digits, compared as it's added up. `-0` is 0, as the long way reads it, and anything else negative is refused. */
uint64_t sl_json_in_u64(SlJsonIn *r) {
    json_space(r);
    bool whole;
    const unsigned char *const start = r->at;
    if (!json_number(r, &whole) || !whole || (*start == '-' && (r->key - start != 2 || start[1] != '0')) || r->key - start > 20) {
        r->failed = true;
        return 0;
    }
    uint64_t value = 0;
    for (const unsigned char *p = start + (*start == '-'); p < r->key; p++) {
        const uint64_t digit = (uint64_t)(*p - '0');
        if (value > (UINT64_MAX - digit) / 10) {
            r->failed = true;
            return 0;
        }
        value = value * 10 + digit;
    }
    r->at = r->key;
    return value;
}

/* The nearest `float` to a number from `p` to `end`, whose shape has been checked, if that takes one rounding: whole numbers up to 2^53 and powers
   of ten up to 10^22 are floats exactly, so one times or divided by the other rounds as `strtod` does, at a tenth of the work. A number that's too
   long for that isn't read to find out, as one with all the digits a float can have never fits. */
static inline bool number_short(const char *p, const char *end, double *out) {
    static const double tens[] = {1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
                                  1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22};
    const bool negative = *p == '-';
    if (negative || *p == '+') p++;
    const char *point = NULL;
    for (; p < end && (*p == '0' || *p == '.'); p++)
        if (*p == '.') point = p;
    if (end - p > (point ? 16 : 17)) return false;
    uint64_t digits = 0;
    for (; p < end && (*p | 0x20) != 'e'; p++) {
        if (*p == '.') point = p;
        else digits = digits * 10 + (uint64_t)(*p - '0');
    }
    int64_t power = point ? point + 1 - p : 0;
    if (p < end) {
        const bool below = *++p == '-';
        if (below || *p == '+') p++;
        int64_t n = 0;
        for (; p < end; p++) n = n * 10 + (*p - '0');
        power += below ? -n : n;
    }
    if (digits > (uint64_t)1 << 53 || power < -22 || power > 22) return false;
    const double value = power < 0 ? (double)digits / tens[-power] : (double)digits * tens[power];
    *out = negative ? -value : value;
    return true;
}

double sl_json_in_float(SlJsonIn *r) {
    json_space(r);
    bool whole;
    if (!json_number(r, &whole)) {
        r->failed = true;
        return 0;
    }
    double value;
    if (!number_short((const char *)r->at, (const char *)r->key, &value)) value = strtod((const char *)r->at, NULL);
    if (value > 1.7976931348623157e308 || value < -1.7976931348623157e308) {
        r->failed = true;
        return 0;
    }
    r->at = r->key;
    return value;
}

/* For a `Decimal`, which is read from a number's text, so nothing goes through a float. */
SlString *sl_json_in_number_or_text(SlJsonIn *r) {
    json_space(r);
    if (*r->at == '"') return sl_json_in_text(r);
    bool whole;
    const unsigned char *const start = r->at;
    if (!json_number(r, &whole)) {
        r->failed = true;
        return NULL;
    }
    r->at = r->key;
    return sl_string_copy((const char *)start, (int64_t)(r->at - start));
}

bool sl_json_in_bool(SlJsonIn *r) {
    json_space(r);
    if (memcmp(r->at, "true", r->end - r->at >= 4 ? 4 : 0) == 0 && r->end - r->at >= 4) {
        r->at += 4;
        return true;
    }
    if (r->end - r->at >= 5 && memcmp(r->at, "false", 5) == 0) {
        r->at += 5;
        return false;
    }
    r->failed = true;
    return false;
}

/* `json.Value`'s reader asks this to know which kind of value to read. The text ends in a NUL, which starts none. */
int64_t sl_json_in_peek(SlJsonIn *r) {
    json_space(r);
    return *r->at;
}

bool sl_json_in_null(SlJsonIn *r) {
    json_space(r);
    if (r->end - r->at >= 4 && memcmp(r->at, "null", 4) == 0) {
        r->at += 4;
        return true;
    }
    return false;
}

static int json_hex(const unsigned char *p) {
    int value = 0;
    for (int i = 0; i < 4; i++) {
        const int c = p[i], digit = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
        if (digit < 0) return -1;
        value = value * 16 + digit;
    }
    return value;
}

/* Past a string that starts at `at`, or NULL if it's wrong. `out` is where to unescape it to, if anywhere. `end` is the end of the text, where there's a NUL. */
static const unsigned char *json_string(const unsigned char *at, const unsigned char *end, char *out, size_t *size) {
    size_t to = 0;
    for (;;) {
        const unsigned char *const run = sl_json_plain_end(at, end);
        if (out) memcpy(out + to, at, (size_t)(run - at));
        to += (size_t)(run - at);
        at = run;
        unsigned char c = *at;
        if (c == '"') {
            if (size) *size = to;
            return at + 1;
        }
        if (c < 0x20) return NULL;
        at++;
        c = *at++;
        char plain;
        switch (c) {
        case '"': plain = '"'; break;
        case '\\': plain = '\\'; break;
        case '/': plain = '/'; break;
        case 'b': plain = 8; break;
        case 'f': plain = 12; break;
        case 'n': plain = '\n'; break;
        case 'r': plain = '\r'; break;
        case 't': plain = '\t'; break;
        case 'u': {
            int point = json_hex(at);
            if (point <= 0 || (point >= 0xDC00 && point <= 0xDFFF)) return NULL; /* a NUL, or half of a pair with no first half: the long way can decide */
            at += 4;
            if (point >= 0xD800 && point <= 0xDBFF) {
                if (at[0] != '\\' || at[1] != 'u') return NULL;
                const int low = json_hex(at + 2);
                if (low < 0xDC00 || low > 0xDFFF) return NULL;
                at += 6;
                point = 0x10000 + ((point - 0xD800) << 10) + (low - 0xDC00);
            }
            char utf8[4];
            int n;
            if (point < 0x80) {
                utf8[0] = (char)point;
                n = 1;
            } else if (point < 0x800) {
                utf8[0] = (char)(0xC0 | point >> 6);
                utf8[1] = (char)(0x80 | (point & 63));
                n = 2;
            } else if (point < 0x10000) {
                utf8[0] = (char)(0xE0 | point >> 12);
                utf8[1] = (char)(0x80 | (point >> 6 & 63));
                utf8[2] = (char)(0x80 | (point & 63));
                n = 3;
            } else {
                utf8[0] = (char)(0xF0 | point >> 18);
                utf8[1] = (char)(0x80 | (point >> 12 & 63));
                utf8[2] = (char)(0x80 | (point >> 6 & 63));
                utf8[3] = (char)(0x80 | (point & 63));
                n = 4;
            }
            if (out) memcpy(out + to, utf8, (size_t)n);
            to += (size_t)n;
            continue;
        }
        default: return NULL;
        }
        if (out) out[to] = plain;
        to++;
    }
}

/* Known fields only compare the key, and maps take a copy. Only a note keeps a pointer into the buffer, and it advances `seen`, so the
   next escaped key can reuse this slot unless it's still noted. Unwind on the next escape, keeping plain keys and object ends cheap. */
__attribute__((noinline)) static bool json_escaped_key(SlJsonIn *r, const unsigned char *start) {
    size_t size;
    const unsigned char *after = json_string(start, r->end, NULL, &size);
    if (!after) return false;
    while (r->escaped && r->escaped->slot > r->seen) json_drop_key(r);
    if (r->escaped && r->escaped->slot == r->seen && r->escaped->room < size) json_drop_key(r);
    if (!r->escaped || r->escaped->slot < r->seen) {
        JsonKeyBuffer *key = malloc(sizeof *key + size);
        if (!key) abort();
        key->previous = r->escaped;
        key->slot = r->seen;
        key->room = size;
        r->escaped = key;
    }
    json_string(start, r->end, r->escaped->bytes, NULL);
    r->key = (const unsigned char *)r->escaped->bytes;
    r->key_len = size;
    r->at = after;
    return true;
}

SlString *sl_json_in_text(SlJsonIn *r) {
    json_space(r);
    if (*r->at != '"') {
        r->failed = true;
        return NULL;
    }
    const unsigned char *start = r->at + 1, *p = sl_json_plain_end(start, r->end);
    if (*p == '"') {
        r->at = p + 1;
        return sl_string_copy((const char *)start, (int64_t)(p - start));
    }
    size_t size;
    const unsigned char *const after = json_string(start, r->end, NULL, &size);
    if (!after) {
        r->failed = true;
        return NULL;
    }
    char *out = sl_buf_alloc(size + 1);
    json_string(start, r->end, out, NULL);
    out[size] = 0;
    r->at = after;
    return sl_string_take(out, (int64_t)size);
}

SlString *sl_json_in_last_key(SlJsonIn *r) { return sl_string_copy((const char *)r->key, (int64_t)r->key_len); }

/* Whether what's next is text that reads as `***`, which is what a `Redacted` was written as and can't be read back as; or text that's wrong,
   which the reader gives up on anyway. Nothing is read. */
bool sl_json_in_hidden(SlJsonIn *r) {
    json_space(r);
    if (*r->at != '"') return false;
    size_t size;
    if (!json_string(r->at + 1, r->end, NULL, &size)) return true;
    if (size != 3) return false;
    char text[3];
    json_string(r->at + 1, r->end, text, NULL);
    return text[0] == '*' && text[1] == '*' && text[2] == '*'; /* not a string literal, which every program would hold */
}

/* Past a value that isn't wanted, which still has to be valid. */
static bool json_skip(SlJsonIn *r) {
    json_space(r);
    const unsigned char c = *r->at;
    if (c == '"') {
        const unsigned char *const after = json_string(r->at + 1, r->end, NULL, NULL);
        if (after) r->at = after;
        return after != NULL;
    }
    if (c == '{') {
        if (!json_open(r, '{')) return false;
        const int mark = r->seen;
        for (;;) {
            const int64_t more = sl_json_in_key(r);
            if (more == 0) break;
            if (more < 0 || !sl_json_in_note(r, mark) || !json_skip(r)) return false;
        }
        r->seen = mark;
        return true;
    }
    if (c == '[') {
        if (!json_open(r, '[')) return false;
        for (;;) {
            const int64_t more = json_more(r, ']');
            if (more == 0) return true;
            if (more < 0 || !json_skip(r)) return false;
        }
    }
    if (c == 't' || c == 'f') {
        (void)sl_json_in_bool(r);
        return !r->failed;
    }
    if (sl_json_in_null(r)) return true;
    bool whole;
    if (!json_number(r, &whole)) return false;
    r->at = r->key;
    return true;
}

bool sl_json_in_skip(SlJsonIn *r, int64_t mark) {
    (void)mark;
    return json_skip(r);
}

SlString *sl_string_take(char *bytes, int64_t len) {
    SL_INVARIANT(len >= 0);
    SlString *s = sl_alloc(sizeof(SlString), sl_string_drop);
    s->bytes = bytes;
    s->len = len;
    return s;
}

/*
 * Room that a program's own C fills and returns as `Bytes`: a string's object with the room right after it, as `sl_string_copy` lays one out, so what comes back
 * becomes a `Bytes` without a copy. It's malloc's, not the free lists', as it can be made on the blocking pool, and it's only counted once it's returned.
 *
 * What's out with C is in a set by address, so what C returns or hands back is known to be room before anything at it is read: a pointer that isn't room can be
 * the first byte of a mapping, and room that's been freed or moved by `grow` can be anything by then. Any thread can make room, so the set has a lock. Addresses are
 * kept inverted, so that LeakSanitizer doesn't take the set for a reference to room that C never returned or freed, and still reports it.
 */
static pthread_mutex_t sl_rooms_lock = PTHREAD_MUTEX_INITIALIZER;
static uintptr_t *sl_rooms; /* 0 is a slot never used, and 1 one whose room has gone */
static size_t sl_rooms_cap, sl_rooms_used, sl_rooms_live; /* `used` counts both */

/* With the lock held. Aborts if there's no memory for the set itself, as a few words a room is all it ever takes. */
static void sl_rooms_add(const uint8_t *data) {
    if ((sl_rooms_used + 1) * 4 > sl_rooms_cap * 3) {
        size_t cap = 16;
        while (cap < (sl_rooms_live + 1) * 2) cap *= 2;
        uintptr_t *grown = calloc(cap, sizeof *grown);
        if (!grown) abort();
        for (size_t i = 0; i < sl_rooms_cap; i++) {
            if (sl_rooms[i] <= 1) continue;
            size_t at = sl_hash_int(~sl_rooms[i]) & (cap - 1);
            while (grown[at]) at = (at + 1) & (cap - 1);
            grown[at] = sl_rooms[i];
        }
        free(sl_rooms);
        sl_rooms = grown;
        sl_rooms_cap = cap;
        sl_rooms_used = sl_rooms_live;
    }
    size_t at = sl_hash_int((uintptr_t)data) & (sl_rooms_cap - 1);
    while (sl_rooms[at] > 1) at = (at + 1) & (sl_rooms_cap - 1);
    if (sl_rooms[at] == 0) sl_rooms_used++;
    sl_rooms[at] = ~(uintptr_t)data;
    sl_rooms_live++;
}

/* With the lock held: whether it was out with C, and if it was, it isn't now. */
static bool sl_rooms_take(const uint8_t *data) {
    if (!sl_rooms_cap) return false;
    for (size_t at = sl_hash_int((uintptr_t)data) & (sl_rooms_cap - 1); sl_rooms[at]; at = (at + 1) & (sl_rooms_cap - 1)) {
        if (sl_rooms[at] != ~(uintptr_t)data) continue;
        sl_rooms[at] = 1;
        sl_rooms_live--;
        return true;
    }
    return false;
}

static bool sl_rooms_have(const uint8_t *data) {
    pthread_mutex_lock(&sl_rooms_lock);
    bool had = sl_rooms_take(data);
    pthread_mutex_unlock(&sl_rooms_lock);
    return had;
}

static bool sl_bytes_fit(int64_t len) { return len >= 0 && (uint64_t)len <= (uint64_t)PTRDIFF_MAX - sizeof(SlString) - 1; }

uint8_t *sl_bytes_alloc(int64_t len) {
    if (!sl_bytes_fit(len)) return NULL;
    SlString *s = malloc(sizeof(SlString) + (size_t)len + 1);
    if (!s) return NULL;
    memset(&s->h, 0, sizeof s->h);
    s->len = len;
    s->bytes = (const char *)(s + 1);
    pthread_mutex_lock(&sl_rooms_lock);
    sl_rooms_add((uint8_t *)(s + 1));
    pthread_mutex_unlock(&sl_rooms_lock);
    return (uint8_t *)(s + 1);
}

/* The lock is held across the `realloc`, so the address it frees can't be made into room again by another thread while the set still has it. */
uint8_t *sl_bytes_grow(uint8_t *data, int64_t len) {
    if (!data) return sl_bytes_alloc(len);
    if (!sl_bytes_fit(len)) return NULL;
    pthread_mutex_lock(&sl_rooms_lock);
    if (!sl_rooms_take(data)) {
        pthread_mutex_unlock(&sl_rooms_lock);
        sl_invariant_failed("sl_bytes_grow was given what sl_bytes_alloc didn't make, or what was already returned, freed or grown");
    }
    SlString *grown = realloc((SlString *)data - 1, sizeof(SlString) + (size_t)len + 1);
    if (!grown) {
        sl_rooms_add(data); /* still where it was, and still C's */
        pthread_mutex_unlock(&sl_rooms_lock);
        return NULL;
    }
    grown->len = len;
    grown->bytes = (const char *)(grown + 1);
    sl_rooms_add((uint8_t *)(grown + 1));
    pthread_mutex_unlock(&sl_rooms_lock);
    return (uint8_t *)(grown + 1);
}

void sl_bytes_free(uint8_t *data) {
    if (!data) return;
    if (!sl_rooms_have(data)) sl_invariant_failed("sl_bytes_free was given what sl_bytes_alloc didn't make, or what was already returned, freed or grown");
    free((SlString *)data - 1);
}

SlString *sl_bytes_adopt(SlBytes made, const char *where, const char *fn) {
    char why[200];
    /* A panic in a program with tasks unwinds from after this returns, so it returns something harmless. */
    if (!sl_rooms_have(made.data)) {
        snprintf(why, sizeof why, "`%s` returned bytes that `sl_bytes_alloc` didn't make, or that were already returned, freed or grown", fn);
        sl_check_failed(where, why);
        return sl_string_copy("", 0);
    }
    SlString *s = (SlString *)made.data - 1;
    if (made.len < 0 || made.len > s->len) {
        snprintf(why, sizeof why, "`%s` returned %" PRId64 " bytes from room for %" PRId64, fn, made.len, s->len);
        free(s);
        sl_check_failed(where, why);
        return sl_string_copy("", 0);
    }
    /* Most of the room left unused is given back, as a guess at the size can be far over. */
    if (s->len - made.len > 4096 && made.len < s->len / 2) {
        SlString *smaller = realloc(s, sizeof(SlString) + (size_t)made.len + 1);
        if (smaller) {
            s = smaller;
            s->bytes = (const char *)(s + 1);
        }
    }
    s->len = made.len;
    ((char *)(s + 1))[made.len] = 0;
    sl_start_object(&s->h, NULL);
    return s;
}

/* The text sits right after the object, so a string is one allocation, and freeing it needs no drop function. */
SlString *sl_string_copy(const char *bytes, int64_t len) {
    SL_INVARIANT(len >= 0); /* a length worked out from two places in C that came out backwards: -1 would put the NUL in the string's own fields */
    SlString *s = sl_start_object(sl_new_block(sizeof(SlString) + (size_t)len + 1), NULL);
    char *text = (char *)(s + 1);
    if (len > 0) sl_copy_bytes(text, bytes, (size_t)len);
    text[len] = 0;
    s->bytes = text;
    s->len = len;
    return s;
}

int sl_string_cmp(const SlString *a, const SlString *b) {
    int64_t shared = a->len < b->len ? a->len : b->len;
    int order = shared > 0 ? memcmp(a->bytes, b->bytes, (size_t)shared) : 0;
    if (order) return order;
    return a->len < b->len ? -1 : a->len > b->len;
}

bool sl_string_eq(const SlString *a, const SlString *b) {
    return a == b || (a->len == b->len && (a->len == 0 || memcmp(a->bytes, b->bytes, (size_t)a->len) == 0));
}

uint64_t sl_string_hash(const SlString *s) {
    uint64_t h = 1469598103934665603ull;
    for (int64_t i = 0; i < s->len; i++) h = (h ^ (unsigned char)s->bytes[i]) * 1099511628211ull;
    return h;
}

/* Both rounds of MurmurHash3's finish. With only the first, numbers a stride apart, as even ones or multiples of 65,536 are, get homes nearly a stride
   apart too, and fill a map's index in runs long enough to turn it to its keyed hash: see SL_TABLE_BLOCK. */
uint64_t sl_hash_int(uint64_t x) {
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdull;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53ull;
    x ^= x >> 33;
    return x;
}

uint64_t sl_hash_combine(uint64_t a, uint64_t b) { return (a ^ b) * 1099511628211ull + 0x9e3779b97f4a7c15ull; }

/* A letter's case is one bit, and this has no branch to get wrong, so the C compiler makes it 16 or more bytes at a time. `restrict` and the length passed
 * in are what let it: otherwise a store through `out` could be to `in` or to the length, as far as it knows. */
static void sl_change_case_into(unsigned char *restrict out, const unsigned char *restrict in, int64_t n, unsigned char from) {
    for (int64_t i = 0; i < n; i++) out[i] = (unsigned char)(in[i] ^ (unsigned char)(((unsigned char)(in[i] - from) < 26) << 5));
}

static void sl_change_case_in_place(unsigned char *bytes, int64_t n, unsigned char from) {
    for (int64_t i = 0; i < n; i++) bytes[i] = (unsigned char)(bytes[i] ^ (unsigned char)(((unsigned char)(bytes[i] - from) < 26) << 5));
}

/* Reuses the text if nothing else holds it, which is what a last-use move makes possible. */
static SlString *sl_change_case(SlString *s, unsigned char from) { /* `from` is the first letter of the case being changed: 'A' or 'a' */
    const int64_t n = s->len;
    if (sl_is_unique(s)) {
        sl_change_case_in_place((unsigned char *)s->bytes, n, from);
        return s;
    }
    unsigned char *const out = malloc((size_t)n + 1);
    if (!out) abort();
    sl_change_case_into(out, (const unsigned char *)s->bytes, n, from);
    out[n] = 0;
    SlString *copy = sl_string_take((char *)out, n);
    sl_release(s);
    return copy;
}

SlString *sl_string_lower(SlString *s) { return sl_change_case(s, 'A'); }
SlString *sl_string_upper(SlString *s) { return sl_change_case(s, 'a'); }

SlString *sl_string_trim_ends(const SlString *s, bool start, bool end) {
    int64_t from = 0, to = s->len;
    while (start && from < to && isspace((unsigned char)s->bytes[from])) from++;
    while (end && to > from && isspace((unsigned char)s->bytes[to - 1])) to--;
    return sl_string_copy(s->bytes + from, to - from);
}

SlString *sl_string_trim(const SlString *s) { return sl_string_trim_ends(s, true, true); }

static int64_t sl_find_bytes(const SlString *s, const SlString *part, int64_t from);

bool sl_string_contains(const SlString *s, const SlString *part) { return sl_find_bytes(s, part, 0) >= 0; }

static int64_t sl_find_bytes(const SlString *s, const SlString *part, int64_t from) {
    if (part->len == 0) return from;
    if (s->len - from < part->len) return -1;
    if (part->len == 1) { /* memmem starts up more than this needs, for what's usually a separator */
        const char *byte = memchr(s->bytes + from, part->bytes[0], (size_t)(s->len - from));
        return byte ? byte - s->bytes : -1;
    }
    const char *at = memmem(s->bytes + from, (size_t)(s->len - from), part->bytes, (size_t)part->len);
    return at ? at - s->bytes : -1;
}

bool sl_string_starts_with(const SlString *s, const SlString *part) {
    return s->len >= part->len && memcmp(s->bytes, part->bytes, (size_t)part->len) == 0;
}

bool sl_string_ends_with(const SlString *s, const SlString *part) {
    return s->len >= part->len && memcmp(s->bytes + s->len - part->len, part->bytes, (size_t)part->len) == 0;
}

/* From a byte offset, and past the end there's nothing to find, not even an empty string. */
int64_t sl_string_index_of(const SlString *s, const SlString *part, int64_t from) {
    if (from < 0) from = 0;
    return from > s->len ? -1 : sl_find_bytes(s, part, from);
}

int64_t sl_string_last_index_of(const SlString *s, const SlString *part) {
    int64_t at = s->len - part->len;
    while (at >= 0 && (part->len > 0 && memcmp(s->bytes + at, part->bytes, (size_t)part->len) != 0)) at--;
    return at;
}

/* Every match, left to right, with no overlaps. An empty `from` matches nothing, so the text comes back as it was. */
SlString *sl_string_replace(SlString *s, SlString *from, SlString *to) {
    int64_t at = from->len > 0 ? sl_find_bytes(s, from, 0) : -1;
    SlString *out = s;
    if (at >= 0) {
        SlBuilder b;
        sl_b_init(&b);
        int64_t done = 0;
        for (; at >= 0; at = sl_find_bytes(s, from, done)) {
            sl_b_bytes(&b, s->bytes + done, at - done);
            sl_b_string(&b, to);
            done = at + from->len;
        }
        sl_b_bytes(&b, s->bytes + done, s->len - done);
        out = sl_b_finish(&b);
        sl_release(s);
    }
    sl_release(from);
    sl_release(to);
    return out;
}

/* Nearly everything that comes in is ASCII, and this is on every request. See sloppy_vector.h. */
bool sl_utf8_valid(const char *bytes, int64_t len) { return sl_utf8_valid_bytes((const unsigned char *)bytes, len); }

/* Bytes that aren't valid UTF-8 as text, with each byte that isn't part of a character as U+FFFD. Runs of characters go by a memcpy each, with ASCII looked at 8
 * bytes at a time. It's written once into room for the most it can be, 3 bytes for each byte, and what's left over is given back: only what's written is touched,
 * so the room costs no memory, where a builder would copy it again each time it doubled. Kept small, as every program has it and few reach it. */
__attribute__((cold, noinline)) static SlString *sl_lossy_copy(const char *bytes, int64_t len) {
    const unsigned char *s = (const unsigned char *)bytes;
    char *out = sl_buf_alloc((size_t)len * 3 + 1);
    if (!out) abort();
    int64_t made = 0, from = 0;
    for (int64_t i = 0, n; i <= len; i += n) {
        uint64_t word;
        if (len - i >= 8 && (memcpy(&word, s + i, 8), (word & 0x8080808080808080ull) == 0)) {
            n = 8;
            continue;
        }
        if (i < len && (n = sl_utf8_step(s + i, len - i))) continue;
        /* A byte that isn't part of a character, or the end, which ends the run before it. */
        if (i > from) memcpy(out + made, s + from, (size_t)(i - from));
        made += i - from;
        if (i == len) break;
        out[made] = (char)0xEF;
        out[made + 1] = (char)0xBF;
        out[made + 2] = (char)0xBD;
        made += 3;
        from = i + 1;
        n = 1;
    }
    out[made] = 0;
    if (len * 3 - made > 4096) {
        char *smaller = realloc(out, (size_t)made + 1);
        if (smaller) out = smaller;
    }
    return sl_string_take(out, made);
}

SlString *sl_string_copy_valid(const char *bytes, int64_t len) { return sl_utf8_valid(bytes, len) ? sl_string_copy(bytes, len) : sl_lossy_copy(bytes, len); }

/* Valid text is the same object, so `Bytes.toTextLossy` copies nothing then. */
SlString *sl_string_make_valid(SlString *s) {
    if (sl_utf8_valid(s->bytes, s->len)) return s;
    SlString *out = sl_lossy_copy(s->bytes, s->len);
    sl_release(s);
    return out;
}

/* A string is always valid, but `Bytes` go through `string` code, and this stops a mistake there from reading past the end. */
uint32_t sl_char_decode(const SlString *s, int64_t at, int64_t *next) {
    const unsigned char *p = (const unsigned char *)s->bytes + at;
    int64_t n = sl_utf8_step(p, s->len - at);
    *next = at + (n ? n : 1);
    switch (n) {
    case 1: return p[0];
    case 2: return (uint32_t)(p[0] & 0x1F) << 6 | (p[1] & 0x3F);
    case 3: return (uint32_t)(p[0] & 0x0F) << 12 | (uint32_t)(p[1] & 0x3F) << 6 | (p[2] & 0x3F);
    case 4: return (uint32_t)(p[0] & 0x07) << 18 | (uint32_t)(p[1] & 0x3F) << 12 | (uint32_t)(p[2] & 0x3F) << 6 | (p[3] & 0x3F);
    }
    return 0xFFFD;
}

static inline void sl_push_string(SlStringList *out, SlString *s) {
    if (out->length == out->cap) out->items = sl_list_grow(out->items, &out->cap, out + 1, sizeof(SlString *));
    out->items[out->length++] = s;
}

/* Like JavaScript's: "a,b,".split(",") ends with an empty string, "".split(",") is one empty string, and an empty separator
 * gives the characters. */
void sl_string_split_on(const SlString *s, const SlString *sep, SlStringList *out) {
    if (sep->len == 0) {
        for (int64_t i = 0, next = 0; i < s->len; i = next) {
            sl_char_at(s, i, &next);
            sl_push_string(out, sl_string_copy(s->bytes + i, next - i));
        }
        return;
    }
    int64_t done = 0;
    for (int64_t at = sl_find_bytes(s, sep, 0); at >= 0; at = sl_find_bytes(s, sep, done)) {
        sl_push_string(out, sl_string_copy(s->bytes + done, at - done));
        done = at + sep->len;
    }
    sl_push_string(out, sl_string_copy(s->bytes + done, s->len - done));
}

/* A program with tasks sets this as it starts. There a failed check has to unwind like any other panic: it returns, and generated code checks
 * right after. So the code here returns something harmless instead of relying on never returning. A pointer, because macOS's linker won't leave
 * a weak symbol undefined. */
void (*sl_panic_soft_hook)(const char *where, const char *why);

/* The same for a frame loop that shares the scheduler's thread, which Gooey's does: set by a program with tasks, and NULL in one without. */
int (*sl_frame_tasks_hook)(int64_t wait_ms, int64_t *due_ms, int *reactor_fd);

static void sl_check_failed(const char *where, const char *why) {
    if (sl_panic_soft_hook) sl_panic_soft_hook(where, why);
    else sl_panic(where, why);
}

/* Where no built-in function has said, which a fatal signal doesn't name: user code sets nothing as it goes, as that would cost every call. */
static const char sl_nowhere[] = "a built-in function";
_Thread_local const char *sl_where = sl_nowhere;

/* Whether too many places in a row are taken around one in a map's index: see SL_TABLE_BLOCK. */
bool sl_table_long(const int32_t *index, int64_t cap, uint64_t at) {
    uint64_t mask = (uint64_t)cap - 1, run = 1;
    for (uint64_t b = (at - 1) & mask; index[b] >= 0 && run <= SL_TABLE_RUN; b = (b - 1) & mask) run++;
    for (uint64_t a = (at + 1) & mask; index[a] >= 0 && run <= SL_TABLE_RUN; a = (a + 1) & mask) run++;
    return run > SL_TABLE_RUN;
}

/* Fills a map's index from its entries, reading only their hashes, and says if too many in a row are taken. */
bool sl_table_index(int32_t *index, int64_t cap, uint8_t *fill, bool keyed, const void *entries, int64_t used, size_t stride, size_t offset) {
    memset(index, keyed ? 0xfe : 0xff, sizeof(int32_t) * (size_t)cap);
    uint64_t mask = (uint64_t)cap - 1;
    if (cap > SL_TABLE_SMALL) memset(fill, 0, SL_TABLE_FILL_BYTES(cap));
    for (int64_t i = 0; i < used; i++) {
        uint64_t hash;
        memcpy(&hash, (const unsigned char *)entries + (size_t)i * stride + offset, sizeof hash);
        if (hash & SL_ENTRY_DEAD) continue;
        uint64_t at = hash & mask;
        while (index[at] >= 0) at = (at + 1) & mask;
        index[at] = (int32_t)i;
        if (cap > SL_TABLE_SMALL) fill[at / SL_TABLE_BLOCK]++;
    }
    if (!keyed && cap > SL_TABLE_SMALL) {
        for (int64_t b = 0; b < cap / SL_TABLE_BLOCK; b++) {
            if (fill[b] == SL_TABLE_BLOCK && sl_table_long(index, cap, (uint64_t)b * SL_TABLE_BLOCK)) return true;
        }
    }
    return false;
}

/* Puts numbers of values in the order of their keys. There are n + 1 keys of 8 bytes, then room for two lists of as many numbers, and what's given
 * back is one of those lists. Two with the same key stay as they were, and NaN goes after every other number. */
#define SL_SORT(T, BEFORE) do { \
    T const *key = keys; \
    for (int64_t width = 1; width < n; width *= 2) { \
        for (int64_t lo = 0; lo < n; lo += 2 * width) { \
            int64_t mid = lo + width < n ? lo + width : n, hi = lo + 2 * width < n ? lo + 2 * width : n; \
            int64_t i = lo, j = mid, k = lo; \
            while (i < mid && j < hi) { \
                T const a = key[order[j]]; T const b = key[order[i]]; \
                scratch[k++] = (BEFORE) ? order[j++] : order[i++]; \
            } \
            while (i < mid) scratch[k++] = order[i++]; \
            while (j < hi) scratch[k++] = order[j++]; \
        } \
        int64_t *swap = order; order = scratch; scratch = swap; \
    } \
} while (0)

int64_t *sl_sort_order(void *keys, int64_t n, SlSortKey by) {
    int64_t *order = (int64_t *)keys + n + 1, *scratch = order + n + 1;
    for (int64_t i = 0; i < n; i++) order[i] = i;
    switch (by) {
    case SL_SORT_INT: SL_SORT(int64_t, a < b); break;
    case SL_SORT_FLOAT: SL_SORT(double, a < b || (a == a && b != b)); break;
    case SL_SORT_STRING: SL_SORT(SlString *, sl_string_cmp(a, b) < 0); break;
    }
    return order;
}

void sl_index_unfit(const char *where, int64_t index, int64_t length) {
    char why[128];
    snprintf(why, sizeof why, "index %" PRId64 " is out of range for a list of %" PRId64 " item%s", index, length, length == 1 ? "" : "s");
    sl_check_failed(where, why);
}

void sl_float_unfit(const char *where, double value, const char *type) {
    char why[128];
    snprintf(why, sizeof why, "%g doesn't fit in `%s`", isnan(value) ? fabs(value) : value, type); /* a NaN from dividing has its sign bit set on x86, and it means nothing */
    sl_check_failed(where, why);
}

int64_t sl_string_byte_at(const SlString *s, int64_t at) {
    if ((uint64_t)at < (uint64_t)s->len) return (unsigned char)s->bytes[at];
    char why[128];
    snprintf(why, sizeof why, "byte %" PRId64 " is out of range for a string of %" PRId64 " bytes", at, s->len);
    sl_check_failed(sl_where, why);
    return 0;
}

/* For a program that's built without C, which can't have what the header writes out where it's called. */
SlString *sl_out_base64(const SlString *data, bool url, bool padding) { return sl_bytes_base64(data, url, padding); }
SlString *sl_out_base32(const SlString *data, bool padding) { return sl_bytes_base32(data, padding); }
SlString *sl_out_hex(const SlString *data) { return sl_bytes_hex(data); }
SlString *sl_out_unbase(const SlString *text, int64_t kind) { return sl_bytes_unbase(text, kind); }
int64_t sl_out_unbase_fault(const SlString *text, int64_t kind) { return sl_bytes_unbase_fault(text, kind); }
int64_t sl_out_div(int64_t a, int64_t b) { return a / b; } /* by neither 0 nor -1, which are seen to where it's called */
int64_t sl_out_rem(int64_t a, int64_t b) { return a % b; }
SlString *sl_out_env_name(int64_t at) { /* of one of the environment's variables, or NULL past the last */
#ifdef __wasi__
    (void)at;
    return NULL;
#else
    extern char **environ;
    for (int64_t i = 0; at >= 0 && environ && environ[i]; i++) {
        if (i < at) continue;
        const char *equals = strchr(environ[i], '=');
        return sl_string_copy(environ[i], equals ? (int64_t)(equals - environ[i]) : 0);
    }
    return NULL;
#endif
}
SlString *sl_out_quoted(const SlString *s) { return sl_string_quoted(s); }
/* What `main` failed with, as `debug` wrote it, with the name of its type first: `sl_main_named`, where the program's own C has that. */
void sl_out_named(SlBuilder *b, SlString *name, SlString *text) {
    const char *rest = text->bytes;
    int64_t length = text->len;
    if (name) {
        const char *end = memchr(name->bytes, '<', (size_t)name->len), *bare;
        if (!end) end = name->bytes + name->len;
        for (bare = end; bare > name->bytes && bare[-1] != '.';) bare--;
        const int64_t n = end - bare;
        sl_b_string(b, name);
        if (length >= n && memcmp(rest, bare, (size_t)n) == 0 && (length == n || rest[n] == ' ' || rest[n] == '(')) rest += n, length -= n;
        else sl_b_text(b, ": ");
    }
    sl_b_bytes(b, rest, length);
    sl_release(text);
}
void sl_out_failed(SlString *why) { /* what `main` failed with */
    fflush(stdout);
    fprintf(stderr, "error: %.*s\n", (int)why->len, why->bytes);
    sl_release(why);
}
int sl_out_end(bool panicked) {
    fflush(stdout);
    if (getenv("SLOPPY_CHECK_LEAKS") && sl_live_objects() != 0) {
        sl_report_leaks();
        return 99;
    }
    return panicked ? 101 : 0;
}
void sl_out_drop_cell(SlObj *cell) { sl_release(*(void **)(cell + 1)); } /* a header and one reference */

uint32_t sl_string_char_at(const SlString *s, int64_t at) {
    char why[128];
    if ((uint64_t)at >= (uint64_t)s->len) {
        snprintf(why, sizeof why, "byte %" PRId64 " is out of range for a string of %" PRId64 " bytes", at, s->len);
    } else if (((unsigned char)s->bytes[at] & 0xC0) == 0x80) {
        snprintf(why, sizeof why, "byte %" PRId64 " is in the middle of a character", at);
    } else {
        int64_t next;
        return sl_char_at(s, at, &next);
    }
    sl_check_failed(sl_where, why);
    return 0;
}

SlString *sl_bytes_of(const int64_t *values, int64_t count) {
    SlBuilder b;
    sl_b_init(&b);
    for (int64_t i = 0; i < count; i++) {
        if (values[i] < 0 || values[i] > 255) {
            char why[64];
            snprintf(why, sizeof why, "%" PRId64 " doesn't fit in a byte", values[i]);
            sl_check_failed(sl_where, why);
            break;
        }
        char byte = (char)values[i];
        sl_b_bytes(&b, &byte, 1);
    }
    return sl_b_finish(&b);
}

/* A `string`'s or a `Bytes`' bytes from `from` to `to`, with a panic that names which it is. */
static SlString *slice_of(const SlString *s, int64_t from, int64_t to, bool text) {
    if (to == INT64_MAX) to = s->len;
    if (from < 0 || to > s->len || from > to) {
        char why[128];
        snprintf(why, sizeof why, "slice(%" PRId64 ", %" PRId64 ") is out of range for %s%" PRId64 " byte%s", from, to, text ? "a string of " : "", s->len, s->len == 1 && !text ? "" : "s");
        sl_check_failed(sl_where, why);
        return sl_string_copy("", 0);
    }
    return sl_string_copy(s->bytes + from, to - from);
}

SlString *sl_bytes_slice(const SlString *s, int64_t from, int64_t to) { return slice_of(s, from, to, false); }

void sl_byte_unfit(const char *where, int64_t value) {
    char why[64];
    snprintf(why, sizeof why, "%" PRId64 " doesn't fit in a byte", value);
    sl_check_failed(where, why);
}

void sl_bytes_index_unfit(const char *where, int64_t at, int64_t len) {
    char why[128];
    snprintf(why, sizeof why, "byte %" PRId64 " is out of range for %" PRId64 " byte%s", at, len, len == 1 ? "" : "s");
    sl_check_failed(where, why);
}

/* What these and the two after them say is in arrays of their own, not string literals: the linker keeps every literal of a file that has one in use,
 * and a program that calls no C and makes no `MutBytes` would carry these. */
void sl_c_unfit(const char *where, int64_t value, const char *what) {
    char why[256];
    static const char said[] = "%" PRId64 " doesn't fit %s";
    snprintf(why, sizeof why, said, value, what);
    sl_check_failed(where, why);
}

void sl_c_unfit_back(const char *where, uint64_t value, const char *what) {
    char why[256];
    static const char said[] = "%" PRIu64 " doesn't fit an `int`, and %s";
    snprintf(why, sizeof why, said, value, what);
    sl_check_failed(where, why);
}

/* The room is a buffer of its own, so it can grow, and `freeze` leaves it to the string the object then is, which frees it as any string's. The word after
 * the object, which nothing else reads, says how big the room is. */
static SlString *mutbytes_make(const char *bytes, int64_t len, int64_t room) {
    if (room < 24) room = 24;
    SlString *b = sl_alloc(sizeof(SlString) + sizeof(int64_t), sl_string_drop);
    char *made = sl_buf_alloc((size_t)room + 1);
    if (!made) {
        /* A panic in a program with tasks unwinds from after this returns, so what it returns is still a `MutBytes`, if an empty one. */
        sl_check_failed(sl_where, "there's no memory for that many bytes");
        room = 24;
        len = 0;
        made = sl_buf_alloc((size_t)room + 1);
        if (!made) abort();
    }
    if (len > 0) memcpy(made, bytes, (size_t)len);
    b->bytes = made;
    b->len = len;
    *sl_mutbytes_room(b) = room;
    return b;
}

SlString *sl_mutbytes_of(const char *bytes, int64_t len) {
    return mutbytes_make(bytes, len, len);
}

SlString *sl_mutbytes_capacity(int64_t room) {
    /* Share zeroed's diagnostic and valid empty result on unwind. */
    if (room < 0 || room > PTRDIFF_MAX - 1) return sl_mutbytes_zeroed(room);
    return mutbytes_make(NULL, 0, room);
}

SlString *sl_mutbytes_zeroed(int64_t len) {
    SlString *b = sl_mutbytes_of(NULL, 0);
    if (len < 0 || len > PTRDIFF_MAX - 1) {
        char why[96];
        static const char said[] = "a `MutBytes` can't have %" PRId64 " bytes";
        snprintf(why, sizeof why, said, len);
        sl_check_failed(sl_where, why);
        return b;
    }
    if (len <= *sl_mutbytes_room(b)) {
        memset((char *)b->bytes, 0, (size_t)len);
        b->len = len;
        return b;
    }
    /* From `calloc`, so a large one's pages aren't touched until something is written there, and by the thread that writes it: a buffer lent to a
     * `blocking` C function costs the task that made it nothing to clear. */
    char *made = calloc(1, (size_t)len + 1);
    if (!made) {
        static const char said[] = "there's no memory for that many bytes";
        sl_check_failed(sl_where, said);
        return b;
    }
    sl_buf_free((void *)b->bytes);
    b->bytes = made;
    b->len = len;
    *sl_mutbytes_room(b) = len;
    return b;
}

void sl_mutbytes_truncate(SlString *b, int64_t len) {
    if (len < 0 || len > b->len) {
        char why[128];
        static const char said[] = "can't keep the first %" PRId64 " of %" PRId64 " byte%s";
        snprintf(why, sizeof why, said, len, b->len, b->len == 1 ? "" : "s");
        sl_check_failed(sl_where, why);
        return;
    }
    b->len = len;
}

bool sl_mutbytes_reserve(SlString *b, int64_t more) {
    int64_t room = *sl_mutbytes_room(b), need;
    if (__builtin_add_overflow(b->len, more, &need) || need > PTRDIFF_MAX - 1) {
        sl_check_failed(sl_where, "there's no room for that many bytes");
        return false;
    }
    if (need <= room) return true;
    while (room < need) room = room > PTRDIFF_MAX / 2 ? need : room * 2;
    char *grown = sl_buf_grow((void *)b->bytes, (size_t)room + 1);
    if (!grown && room > need) grown = sl_buf_grow((void *)b->bytes, (size_t)(room = need) + 1); /* what's needed may fit where twice what it had doesn't */
    if (!grown) {
        sl_check_failed(sl_where, "there's no memory for that many bytes");
        return false;
    }
    b->bytes = grown;
    *sl_mutbytes_room(b) = room;
    return true;
}

SlString *sl_mutbytes_freeze(SlString *b) {
    if (!sl_is_unique(b)) {
        SlString *copy = sl_string_copy(b->bytes, b->len);
        sl_release(b);
        return copy;
    }
    ((char *)b->bytes)[b->len] = 0;
    return b;
}

SlString *sl_string_slice(const SlString *s, int64_t from, int64_t to) {
    if (to == INT64_MAX) to = s->len; /* what leaving it out means */
    for (int i = 0; from >= 0 && to <= s->len && from <= to && i < 2; i++) {
        int64_t at = i == 0 ? from : to;
        if (at < s->len && ((unsigned char)s->bytes[at] & 0xC0) == 0x80) {
            char why[128];
            snprintf(why, sizeof why, "byte %" PRId64 " is in the middle of a character", at);
            sl_check_failed(sl_where, why);
            return sl_string_copy("", 0);
        }
    }
    return slice_of(s, from, to, true);
}

static bool radix_ok(int64_t radix) {
    if (radix >= 2 && radix <= 36) return true;
    char why[96];
    snprintf(why, sizeof why, "a radix of %" PRId64 " is out of range: it goes from 2 to 36", radix);
    sl_check_failed(sl_where, why);
    return false;
}

/* The whole string has to be a number: an optional sign and digits of the radix, in either case, so no spaces, `0x` or trailing junk, and no overflow. */
bool sl_string_to_int(const SlString *s, int64_t radix, int64_t *out) {
    if (!radix_ok(radix)) return false;
    int64_t i = 0;
    bool negative = false;
    if (s->len > 0 && (s->bytes[0] == '-' || s->bytes[0] == '+')) negative = s->bytes[i++] == '-';
    bool ok = i < s->len;
    int64_t value = 0;
    for (; ok && i < s->len; i++) {
        unsigned char c = (unsigned char)s->bytes[i];
        int digit = c >= '0' && c <= '9' ? c - '0' : (c | 0x20) >= 'a' && (c | 0x20) <= 'z' ? (c | 0x20) - 'a' + 10 : 99;
        /* Built downwards, because the most negative number has no positive counterpart. */
        ok = digit < radix && !__builtin_mul_overflow(value, radix, &value) && !__builtin_sub_overflow(value, digit, &value);
    }
    if (ok && !negative) ok = !__builtin_sub_overflow((int64_t)0, value, &value);
    if (ok) *out = value;
    return ok;
}

SlString *sl_int_radix(int64_t value, int64_t radix) {
    if (!radix_ok(radix)) return sl_string_copy("", 0);
    char text[66]; /* 64 binary digits and a sign */
    char *at = text + sizeof text;
    uint64_t left = value < 0 ? -(uint64_t)value : (uint64_t)value;
    do {
        *--at = "0123456789abcdefghijklmnopqrstuvwxyz"[left % (uint64_t)radix];
        left /= (uint64_t)radix;
    } while (left);
    if (value < 0) *--at = '-';
    return sl_string_copy(at, text + sizeof text - at);
}

/* Decimal only, and the "nan", "inf" and "-inf" that a float's text writes. strtod takes hex and other spellings of those too, so the shape is
   checked first. Too big is refused; too small becomes 0. The three words are compared a byte at a time, and strtod reads them, as a literal or
   a constant would stay in every program, used or not. */
bool sl_string_to_float(const SlString *s, double *out) {
    const char *p = s->bytes, *end = s->bytes + s->len;
    const char *inf = s->len == 4 && p[0] == '-' ? p + 1 : s->len == 3 ? p : NULL;
    if (inf && ((inf == p && p[0] == 'n' && p[1] == 'a' && p[2] == 'n') || (inf[0] == 'i' && inf[1] == 'n' && inf[2] == 'f'))) return *out = strtod(p, NULL), true;
    if (p < end && (*p == '-' || *p == '+')) p++;
    int64_t digits = 0;
    while (p < end && isdigit((unsigned char)*p)) p++, digits++;
    if (p < end && *p == '.') {
        p++;
        while (p < end && isdigit((unsigned char)*p)) p++, digits++;
    }
    bool ok = digits > 0;
    if (ok && p < end && (*p == 'e' || *p == 'E')) {
        p++;
        if (p < end && (*p == '-' || *p == '+')) p++;
        ok = p < end;
        while (p < end && isdigit((unsigned char)*p)) p++;
    }
    ok = ok && p == end;
    if (ok) {
        if (!number_short(s->bytes, end, out)) *out = strtod(s->bytes, NULL);
        ok = !isinf(*out);
    }
    return ok;
}

/* C's rounding: on the exact binary value, with exact ties going to the even digit, so 2.5 with no digits is "2". */
SlString *sl_float_fixed(double value, int64_t digits) {
    if (digits < 0 || digits > 1000) {
        char why[64];
        snprintf(why, sizeof why, "%" PRId64 " digits is out of range", digits);
        sl_check_failed(sl_where, why);
        return sl_string_copy("", 0);
    }
    if (isnan(value)) value = fabs(value); /* its sign means nothing, and dividing on x86 gives one */
    int n = snprintf(NULL, 0, "%.*f", (int)digits, value);
    char *text = malloc((size_t)n + 1);
    if (!text) abort();
    snprintf(text, (size_t)n + 1, "%.*f", (int)digits, value);
    return sl_string_take(text, n);
}

void sl_string_split(const SlString *s, bool lines, SlStringList *out) {
    int64_t i = 0;
    while (i < s->len) {
        if (lines) {
            int64_t from = i;
            while (i < s->len && s->bytes[i] != '\n') i++;
            int64_t end = i < s->len && i > from && s->bytes[i - 1] == '\r' ? i - 1 : i; /* `\r\n` ends a line as `\n` does */
            sl_push_string(out, sl_string_copy(s->bytes + from, end - from));
            i++;
        } else {
            while (i < s->len && isspace((unsigned char)s->bytes[i])) i++;
            int64_t from = i;
            while (i < s->len && !isspace((unsigned char)s->bytes[i])) i++;
            if (i > from) sl_push_string(out, sl_string_copy(s->bytes + from, i - from));
        }
    }
}

void sl_b_init(SlBuilder *b) {
    b->cap = (int64_t)sizeof b->small;
    sl_b_unshown(b);
    b->len = 0;
    b->bytes = b->small;
}

void sl_b_free(SlBuilder *b) {
    if (b->bytes != b->small) sl_buf_free(b->bytes);
}

void sl_b_adopt(SlBuilder *b, SlString *s) {
    if (sl_is_unique(s) && s->h.drop == sl_string_drop) {
        b->bytes = (char *)s->bytes;
        b->len = s->len;
        b->cap = (int64_t)malloc_usable_size(b->bytes); /* the builder that made it had doubled to this, so appending stays linear */
        sl_b_unshown(b);
        SL_INVARIANT(b->len >= 0 && b->len <= b->cap); /* or the string said it was longer than the block its bytes are in */
        s->h.drop = NULL;
        sl_release(s);
        return;
    }
    sl_b_init(b);
    sl_b_string(b, s);
    sl_release(s);
}

void sl_b_bytes(SlBuilder *b, const char *bytes, int64_t len) {
    SL_INVARIANT_SLOW(len >= 0); /* a length that came out negative would move the end back, and the next thing written would start before the buffer does */
    SL_INVARIANT_SLOW(b->len >= 0 && b->len <= b->cap); /* a builder that was never started, or has been written over */
    if (b->len + len + 1 > b->cap) {
        SL_INVARIANT(b->cap > 0); /* doubling nothing never gets there */
        while (b->len + len + 1 > b->cap) b->cap *= 2;
        bool on_stack = b->bytes == b->small;
        char *grown = on_stack ? sl_buf_alloc((size_t)b->cap) : sl_buf_grow(b->bytes, (size_t)b->cap);
        if (!grown) abort();
        if (on_stack) memcpy(grown, b->small, (size_t)b->len);
        b->bytes = grown;
    }
    if (len > 0) sl_copy_bytes(b->bytes + b->len, bytes, (size_t)len);
    b->len += len;
}

void sl_b_text(SlBuilder *b, const char *text) { sl_b_bytes(b, text, (int64_t)strlen(text)); }
void sl_b_string(SlBuilder *b, const SlString *s) { sl_b_bytes(b, s->bytes, s->len); }

/* How a literal would write a character between `quote`s, or NULL for one written as itself. `hex` holds a `\x1B`. */
static const char *quoted_escape(unsigned char c, char quote, bool before_brace, char hex[5]) {
    switch (c) {
    case '\\': return "\\\\";
    case '\n': return "\\n";
    case '\t': return "\\t";
    case '\r': return "\\r";
    case 0: return "\\0";
    case 0x1B: return "\\e";
    case '"': return quote == '"' ? "\\\"" : NULL;
    case '\'': return quote == '\'' ? "\\'" : NULL;
    case '$': return before_brace ? "\\$" : NULL;
    }
    if (c >= 0x20 && c != 0x7F) return NULL;
    static const char digits[] = "0123456789ABCDEF";
    hex[0] = '\\', hex[1] = 'x', hex[2] = digits[c >> 4], hex[3] = digits[c & 15], hex[4] = 0;
    return hex;
}

/* A string inside another value, as a literal writes it, so a quote or a line break in it can't pass for where it ends. */
void sl_b_quoted(SlBuilder *b, const SlString *s) {
    sl_b_text(b, "\"");
    const char *from = s->bytes, *end = s->bytes + s->len;
    char hex[5];
    for (const char *at = from; at < end; at++) {
        const char *escape = quoted_escape((unsigned char)*at, '"', at + 1 < end && at[1] == '{', hex);
        if (!escape) continue;
        sl_b_bytes(b, from, at - from);
        sl_b_text(b, escape);
        from = at + 1;
    }
    sl_b_bytes(b, from, end - from);
    sl_b_text(b, "\"");
}

/* By hand, since snprintf costs about 20 ns a number and a route can show dozens. */
void sl_b_uint(SlBuilder *b, uint64_t value) {
    char text[20];
    char *at = text + sizeof text;
    do *--at = (char)('0' + value % 10);
    while (value /= 10);
    sl_b_bytes(b, at, text + sizeof text - at);
}

void sl_b_int(SlBuilder *b, int64_t value) {
    if (value < 0) sl_b_bytes(b, "-", 1);
    sl_b_uint(b, value < 0 ? 0 - (uint64_t)value : (uint64_t)value);
}

/*
 * The shortest digits that read back as the same value, laid out as JavaScript does: plain from 1e-6 up to 1e21, otherwise with an
 * exponent. Unlike JavaScript, a whole number keeps its ".0", so a float never reads as an int. There are `n` digits, the last one not a zero
 * unless it's the only one, and the first is worth ten to the `exponent`.
 */
static void show_digits(SlBuilder *b, const char *digits, int n, int exponent) {
    if (exponent < -6 || exponent >= 21) {
        sl_b_bytes(b, digits, 1);
        if (n > 1) {
            sl_b_text(b, ".");
            sl_b_bytes(b, digits + 1, n - 1);
        }
        char tail[16];
        sl_b_bytes(b, tail, snprintf(tail, sizeof tail, "e%+d", exponent));
    } else if (exponent < 0) {
        sl_b_text(b, "0.");
        for (int i = -1; i > exponent; i--) sl_b_text(b, "0");
        sl_b_bytes(b, digits, n);
    } else if (n <= exponent + 1) {
        sl_b_bytes(b, digits, n);
        for (int i = n; i <= exponent; i++) sl_b_text(b, "0");
        sl_b_text(b, ".0");
    } else {
        sl_b_bytes(b, digits, exponent + 1);
        sl_b_text(b, ".");
        sl_b_bytes(b, digits + exponent + 1, n - exponent - 1);
    }
}

/* From snprintf's "d.ddde+xx". */
static void sl_show_float(SlBuilder *b, const char *text) {
    if (!isdigit((unsigned char)text[text[0] == '-'])) { /* inf and -inf, and nan, whose sign means nothing */
        sl_b_text(b, strstr(text, "nan") ? "nan" : text);
        return;
    }
    const char *p = text;
    if (*p == '-') sl_b_text(b, "-"), p++;
    char digits[32];
    int n = 0;
    for (; *p != 'e'; p++) {
        if (*p != '.') digits[n++] = *p;
    }
    while (n > 1 && digits[n - 1] == '0') n--;
    show_digits(b, digits, n, atoi(p + 1));
}

/* The digits of a `value` that isn't negative, without zeros at the end, and what power of ten the first is worth: 15 of them, or 16 or 17 where fewer
   don't read back as it. This is exact, so they're the ones `sl_b_float` finds with snprintf and strtod, for a small part of the work. From 1e-10 up to
   1e17, a float times the power of ten that leaves 17 digits before the point is a whole number over a power of two, and both fit in 128 bits. */
static bool float_digits(double value, uint64_t *digits, int *exponent) {
    static const uint64_t fives[] = {1, 5, 25, 125, 625, 3125, 15625, 78125, 390625, 1953125, 9765625, 48828125, 244140625, 1220703125, 6103515625,
                                     30517578125, 152587890625, 762939453125, 3814697265625, 19073486328125, 95367431640625, 476837158203125,
                                     2384185791015625, 11920928955078125, 59604644775390625, 298023223876953125, 1490116119384765625, 7450580596923828125};
    if (!(value >= 1e-10 && value < 1e17)) return *digits = 0, *exponent = 0, value == 0;
    uint64_t bits;
    memcpy(&bits, &value, sizeof bits);
    const uint64_t top = (uint64_t)1 << 52, whole = (bits & (top - 1)) | top;
    const int power = (int)(bits >> 52) - 1075; /* `value` is `whole` times two to this */
    const uint64_t limit = 100000000000000000;
    unsigned __int128 scaled;
    uint64_t before; /* the point: `scaled` is over two to the `shift` */
    int shift, first = (power + 52) * 78913 >> 18; /* 78913 / 2^18 is the logarithm of 2, so this is the first digit's power of ten, or one less */
    for (;; first++) {
        scaled = (unsigned __int128)whole * fives[16 - first] << 8;
        shift = 8 - power - (16 - first);
        before = (uint64_t)(scaled >> shift);
        if (before < limit) break;
    }
    /* What's nearer to this than to the next float reads back as it, and so does what's half way if its last bit is 0. The one below a power of two is only
       half as far off as the one above. */
    const unsigned __int128 above = (unsigned __int128)fives[16 - first] << 7, below = whole == top ? above / 2 : above;
    for (uint64_t unit = 100;; unit /= 10) {
        uint64_t count = before / unit;
        const unsigned __int128 step = (unsigned __int128)unit << shift, rest = scaled - count * step;
        const bool up = rest > step / 2 || (rest == step / 2 && count % 2 == 1);
        const unsigned __int128 off = up ? step - rest : rest, reach = up ? above : below;
        if (unit > 1 && (off > reach || (off == reach && whole % 2 == 1))) continue;
        count += up;
        if (count == limit / unit) first++;
        if (count % 100000000 == 0) count /= 100000000;
        if (count % 10000 == 0) count /= 10000;
        if (count % 100 == 0) count /= 100;
        if (count % 10 == 0) count /= 10;
        return *digits = count, *exponent = first, true;
    }
}

/* What float_digits leaves, the very large, the very small and what isn't a number, tries 15, 16 and 17 digits. Right next to a power of two either can
   print one digit more than a Ryu would. It always reads back exactly. */
void sl_b_float(SlBuilder *b, double value) {
    uint64_t found;
    int exponent;
    if (float_digits(fabs(value), &found, &exponent)) {
        char digits[20], *at = digits + sizeof digits;
        do *--at = (char)('0' + found % 10);
        while (found /= 10);
        if (signbit(value)) sl_b_text(b, "-");
        show_digits(b, at, (int)(digits + sizeof digits - at), exponent);
        return;
    }
    char text[64];
    /* Up to 15 digits always survive the trip, so 15 is the shortest and only needs its zeros dropped. Subnormals have fewer. */
    for (int precision = fabs(value) < DBL_MIN ? 0 : 14; precision <= 16; precision++) {
        snprintf(text, sizeof text, "%.*e", precision, value);
        if (strtod(text, NULL) == value) break;
    }
    sl_show_float(b, text);
}

void sl_b_f32(SlBuilder *b, float value) {
    char text[64];
    for (int precision = fabsf(value) < FLT_MIN ? 0 : 5; precision <= 8; precision++) {
        snprintf(text, sizeof text, "%.*e", precision, (double)value);
        if (strtof(text, NULL) == value) break;
    }
    sl_show_float(b, text);
}

void sl_b_bool(SlBuilder *b, bool value) { sl_b_text(b, value ? "true" : "false"); }

void sl_b_char(SlBuilder *b, uint32_t c) {
    char text[4];
    int n = 0;
    if (c < 0x80) {
        text[n++] = (char)c;
    } else if (c < 0x800) {
        text[n++] = (char)(0xC0 | c >> 6);
        text[n++] = (char)(0x80 | (c & 0x3F));
    } else if (c < 0x10000) {
        text[n++] = (char)(0xE0 | c >> 12);
        text[n++] = (char)(0x80 | (c >> 6 & 0x3F));
        text[n++] = (char)(0x80 | (c & 0x3F));
    } else {
        text[n++] = (char)(0xF0 | c >> 18);
        text[n++] = (char)(0x80 | (c >> 12 & 0x3F));
        text[n++] = (char)(0x80 | (c >> 6 & 0x3F));
        text[n++] = (char)(0x80 | (c & 0x3F));
    }
    sl_b_bytes(b, text, n);
}

/* A `Char` inside another value, as a literal writes it: `'\''`. */
void sl_b_char_quoted(SlBuilder *b, uint32_t c) {
    char hex[5];
    const char *escape = c < 0x80 ? quoted_escape((unsigned char)c, '\'', false, hex) : NULL;
    sl_b_text(b, "'");
    if (escape) sl_b_text(b, escape);
    else sl_b_char(b, c);
    sl_b_text(b, "'");
}

SlString *sl_b_finish(SlBuilder *b) {
    if (b->bytes == b->small) return sl_string_copy(b->small, b->len);
    b->bytes[b->len] = 0;
    return sl_string_take(b->bytes, b->len);
}

/* With SLOPPY_BACKTRACE set, prints the call stack by name after a panic's message. Only a build that kept its symbols has this. It asks `addr2line`, which a program that's ending can afford. */
#if defined(SL_TRACE) && defined(__GLIBC__)
#include <execinfo.h>
#include <link.h>

static int sl_first_object(struct dl_phdr_info *info, size_t size, void *base) {
    (void)size;
    *(uintptr_t *)base = info->dlpi_addr;
    return 1; /* the program is the first */
}

/* `fn_123_f_total_lent` is `total`, and a closure's `lambda_fn_123_f_total_4` is one in `total`. A strict build's functions have the
   source's names in its debug information, `Order.total` and `closure in total`, which addr2line gives with a place in a `.slop` file, or
   in the prelude for one of its functions. Either is said without the type a method is of. */
static void sl_print_frame(const char *symbol, const char *place) {
    const char *name = strstr(symbol, "_f_");
    if (!name) {
        if (!strstr(place, ".slop:") && !strstr(place, "<prelude>:")) return; /* the runtime's, or C's, which are nothing to do with what the program was doing */
        const bool closure = strncmp(symbol, "closure in ", 11) == 0;
        name = closure ? symbol + 11 : symbol;
        const char *dot = strrchr(name, '.');
        fprintf(stderr, "  in %s%s\n", closure ? "a closure in " : "", dot ? dot + 1 : name);
        return;
    }
    name += 3;
    size_t length = strlen(name);
    if (length > 5 && strcmp(name + length - 5, "_lent") == 0) length -= 5;
    const bool closure = strncmp(symbol, "lambda_", 7) == 0;
    if (closure) {
        while (length > 0 && name[length - 1] >= '0' && name[length - 1] <= '9') length--;
        if (length > 0 && name[length - 1] == '_') length--;
    }
    fprintf(stderr, "  in %s%.*s\n", closure ? "a closure in " : "", (int)length, name);
}

void sl_print_trace(void) {
    if (!getenv("SLOPPY_BACKTRACE")) return;
    void *frames[64];
    const int count = backtrace(frames, 64);
    uintptr_t base = 0;
    dl_iterate_phdr(sl_first_object, &base);
    char self[4096]; /* the program's own name, as `/proc/self` in what's started would be that */
    const ssize_t size = readlink("/proc/self/exe", self, sizeof self - 1);
    if (size <= 0 || memchr(self, '\'', (size_t)size)) return;
    self[size] = 0;
    char command[64 * 24 + sizeof self + 80];
    int used = snprintf(command, sizeof command, "addr2line -f -i -e '%s'", self); /* `-i`, as a release build has inlined most of what's interesting */
    for (int i = 0; i < count; i++) used += snprintf(command + used, sizeof command - (size_t)used, " 0x%llx", (unsigned long long)((uintptr_t)frames[i] - base - 1));
    /* binutils' addr2line complains of DWARF 5's file 0, which clang's line tables use, and answers anyway */
    snprintf(command + used, sizeof command - (size_t)used, " 2>/dev/null");
    FILE *lines = popen(command, "r");
    if (!lines) return;
    char symbol[512], place[1024];
    while (fgets(symbol, sizeof symbol, lines) && fgets(place, sizeof place, lines)) {
        symbol[strcspn(symbol, "\n")] = 0;
        sl_print_frame(symbol, place);
    }
    pclose(lines);
}
#else
#ifdef SL_LAB_RELEASE
/* A strict release build with `-g` links the kit's trace.o, this file's part above with SL_TRACE, whose definition takes this one's place. */
__attribute__((weak))
#endif
void sl_print_trace(void) {}
#endif

/* Dying of a signal would otherwise say nothing, and a program with no one watching has only what it wrote down. ASan has its own, which says more. */
/* WebAssembly has no signals: a trap there ends the module, and the host says why. */
#if !defined(SL_ASAN) && !defined(__wasi__)
#include <signal.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/prctl.h>
#else
#include <sys/resource.h>
#endif

static char sl_fatal_stack[32 * 1024];
static uintptr_t sl_main_top;

static void sl_say(const char *text) { (void)!write(2, text, strlen(text)); }

/* SA_RESETHAND has reset the signal to its default by now, so sending it again ends the program; returning from one that someone else sent wouldn't. */
static void sl_on_fatal(int sig, siginfo_t *info, void *context) {
    (void)context;
    const uintptr_t at = (uintptr_t)info->si_addr;
    if (sig == SIGABRT || info->si_code > 0) { /* one from another process is an order to go, and nothing to report */
        sl_say("sloppy: ");
        if (sig == SIGABRT) sl_say("the program stopped: it ran out of memory, or the runtime couldn't go on");
        else if (at < sl_main_top && sl_main_top - at < 128 * 1024 * 1024) { /* the gap below a stack is at least that */
            sl_say("stack overflow: too much recursion");
            /* Recursion is the program's own mistake, as a panic is, and a core dump of it would only be stack. */
#ifdef __linux__
            prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
#else
            setrlimit(RLIMIT_CORE, &(struct rlimit){0, 0});
#endif
        } else sl_say("the program touched memory it doesn't have, which is a bug in the runtime or in C it calls");
        if (sl_where != sl_nowhere) {
            sl_say(", and the last built-in function was called at ");
            sl_say(sl_where);
        }
        sl_say("\n");
    }
    raise(sig);
}

__attribute__((constructor)) static void sl_report_fatal_signals(void) {
    int here;
    sl_main_top = (uintptr_t)&here;
    stack_t alt = {.ss_sp = sl_fatal_stack, .ss_size = sizeof sl_fatal_stack};
    sigaltstack(&alt, NULL);
    struct sigaction action = {.sa_sigaction = sl_on_fatal, .sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESETHAND};
    sigemptyset(&action.sa_mask);
    sigaction(SIGSEGV, &action, NULL);
    sigaction(SIGBUS, &action, NULL);
    sigaction(SIGABRT, &action, NULL);
}
#endif

/* The message is written without stdio, as nothing about the program's state can be trusted by now. It ends as the scheduler's `die` does: no unwinding, no `defer`s, 101. */
_Noreturn void sl_invariant_failed(const char *what) {
    fflush(stdout);
    static const char WHY[] = "sloppy: the runtime's own state is wrong, which is a bug in it or in C it was linked with, at ";
    (void)!write(2, WHY, sizeof WHY - 1);
    (void)!write(2, what, strlen(what));
    (void)!write(2, "\n", 1);
    if (sl_before_quick_exit) sl_before_quick_exit();
    _exit(101);
}

_Noreturn void sl_panic(const char *where, const char *why) {
    fflush(stdout);
    fprintf(stderr, "%s: panic: %s\n", where, why);
    if (sl_starting) fprintf(stderr, "while starting `%s`, before `main`\n", sl_starting);
    sl_print_trace();
    exit(101);
}

_Noreturn void sl_panic_string(const char *where, SlString *why) {
    fflush(stdout);
    fprintf(stderr, "%s: panic: %.*s\n", where, (int)why->len, why->bytes);
    if (sl_starting) fprintf(stderr, "while starting `%s`, before `main`\n", sl_starting);
    sl_print_trace();
    exit(101);
}

void sl_print(SlString *text) {
    flockfile(stdout); /* so a line from another core can't land between these */
    fwrite(text->bytes, 1, (size_t)text->len, stdout);
    fputc('\n', stdout);
    funlockfile(stdout);
    if (sl_worker_thread) sl_worker_printed = true;
    sl_release(text);
}

static SlString *sl_path_error(const char *what, const SlString *path, const char *why) {
    char text[1200];
    /* Cut short so that the reason fits. snprintf returns how much it wanted to write, not how much it did. */
    int shown = path->len > 1024 ? 1024 : (int)path->len;
    int n = snprintf(text, sizeof text, "%s %.*s: %s", what, shown, path->bytes, why);
    if (n >= (int)sizeof text) n = (int)sizeof text - 1;
    return sl_string_copy_valid(text, n < 0 ? 0 : n);
}

SlString *sl_file_error(const char *what, const SlString *path, int code) { return sl_path_error(what, path, strerror(code)); }

SlString *sl_not_text_error(const SlString *path) {
    return sl_path_error("can't read", path, "it isn't valid UTF-8 text, so read it with `fs.readBytes`");
}

/* A release build compiles this file with the program, and one without tasks defines SLOPPY_NO_TASKS first, so its file system calls are made right here with
 * nothing in between, as they always were. */
#ifdef SLOPPY_NO_TASKS
#define sl_fs_run(on, fn, arg) fn(arg)
#else
static inline void sl_fs_run(SlBlocking on, void (*fn)(void *), void *arg) {
    if (on) on(fn, arg);
    else fn(arg);
}
#endif

int64_t (*sl_fd_io_hook)(int fd, void *bytes, size_t len, bool write);

/* On the blocking pool, a FIFO or a device that never answers would hold one of its few threads for good, and a path can come from a
 * client. So there, opening doesn't wait, and only regular files go on. A directory gets on to the error reading it gives. Where `waits` is
 * given, a FIFO, a socket or a terminal is opened too, and `*waits` says so: the task that asked reads or writes it, through `sl_fd_io_hook`,
 * which parks only that task until it's ready. Any other device is still refused, as one such as /dev/zero would be read without end. */
static int sl_open_file(const char *path, int flags, bool on_pool, bool *waits) {
    int fd = open(path, flags | O_CLOEXEC | (on_pool ? O_NONBLOCK : 0), 0666);
    if (fd < 0 || !on_pool) return fd;
    struct stat info;
    const bool known = fstat(fd, &info) == 0;
    if (known && (S_ISREG(info.st_mode) || S_ISDIR(info.st_mode))) return fd;
    if (known && waits && sl_fd_io_hook && (S_ISFIFO(info.st_mode) || S_ISSOCK(info.st_mode) || (S_ISCHR(info.st_mode) && isatty(fd)))) {
        *waits = true;
        return fd;
    }
    close(fd);
    errno = EINVAL;
    return -1;
}

/* All of what a descriptor `sl_open_file` said waits has to give, read by the task that asked, and then closed. 0 or why not. */
static int sl_read_waiting(int fd, char **out, int64_t *out_len) {
    int64_t cap = 4096, len = 0;
    char *buffer = malloc((size_t)cap);
    int code = buffer ? 0 : ENOMEM;
    /* A FIFO opened without waiting reads as ended until something opens it to write, where opening it to wait for that would have waited. So the first end
     * that comes before anything's been read waits for a writer, once. */
    struct stat info;
    bool for_writer = fstat(fd, &info) == 0 && S_ISFIFO(info.st_mode);
    while (!code) {
        const int64_t got = sl_fd_io_hook(fd, buffer + len, (size_t)(cap - len - 1), false);
        if (got == 0 && for_writer && len == 0) {
            for_writer = false;
            if (sl_fd_io_hook(fd, buffer, 0, false) < 0) code = errno;
            continue;
        }
        if (got == 0) break;
        if (got < 0) {
            if (errno != EINTR) code = errno;
            continue;
        }
        len += got;
        if (len + 1 == cap) {
            char *grown = realloc(buffer, (size_t)cap * 2);
            if (grown) {
                buffer = grown;
                cap *= 2;
            } else {
                code = ENOMEM;
            }
        }
    }
    sl_fd_io_hook(fd, NULL, 0, false);
    close(fd);
    if (code) {
        free(buffer);
        return code;
    }
    buffer[len] = 0;
    *out = buffer;
    *out_len = len;
    return 0;
}

/* The same for writing all of `text`. */
static int sl_write_waiting(int fd, const char *text, int64_t len) {
    int code = 0;
    for (int64_t done = 0; done < len && !code;) {
        const int64_t n = sl_fd_io_hook(fd, (void *)(text + done), (size_t)(len - done), true);
        if (n > 0) done += n;
        else if (n == 0) code = EIO;
        else if (errno != EINTR) code = errno;
    }
    sl_fd_io_hook(fd, NULL, 0, true);
    if (close(fd) != 0 && !code) code = errno;
    return code;
}

/* The pool adds about 7 µs to a call, waking a thread and being woken by it, where a `stat` is under 1 µs and reading a small file is 3. Most of what a program asks
 * for is already in the kernel's memory, and Linux can be asked for only that: a name from its name cache, and bytes from its page cache. So a call that would go to
 * the pool is first tried that way, here, and only one that would have had to wait for the disk goes across. io_uring makes the same try before handing a call to a
 * thread of its own, and came out no quicker: benchmarks/io has the numbers. Writing, listing and anything that makes or removes a name can't be asked for this way,
 * and still go to the pool. */
#if defined(__linux__) && !defined(SLOPPY_NO_TASKS) && defined(SYS_preadv2)
#define SL_QUICK_MOST 262144 /* a read of more than this is long enough to keep the other tasks waiting, in memory or not */
#ifndef SYS_openat2
#define SYS_openat2 437
#endif

/* Whether this call would go to the pool, which is when there's something to gain by trying first. */
static bool sl_fs_quick(SlBlocking on) {
    bool yes = false;
    if (on) on(NULL, &yes);
    return yes;
}

/* `open`, if every part of the path is in the kernel's name cache, and otherwise EAGAIN. The numbers are `struct open_how` and RESOLVE_CACHED, which Linux has had
 * since 5.12, written out because not every libc's headers have them. An older kernel, or a sandbox that refuses the call, fails some other way and goes to the pool
 * like any other. */
static int sl_open_cached(const char *path, int flags) {
    struct {
        uint64_t flags, mode, resolve;
    } how = {(uint64_t)(flags | O_CLOEXEC), 0, 0x20};
    return (int)syscall(SYS_openat2, AT_FDCWD, path, &how, sizeof how);
}

/* The failures that are an answer whichever way it was asked: the cache also remembers what isn't there. Anything else is left for the pool to say. */
static bool sl_cached_answer(int code) { return code == ENOENT || code == ENOTDIR || code == EACCES; }

/* `stat`, if it can be had without waiting, and false if it can't. */
static bool sl_stat_quick(SlBlocking on, const char *path, struct stat *info, int *error) {
    if (!sl_fs_quick(on)) return false;
    const int fd = sl_open_cached(path, O_PATH);
    if (fd < 0) {
        *error = errno;
        return sl_cached_answer(errno);
    }
    *error = fstat(fd, info) == 0 ? 0 : errno;
    close(fd);
    return true;
}

/* A regular file opened to read, if that took no waiting, with how big it is. Otherwise -1, and `error` is why if that's the answer, or 0 if the pool has to be asked. */
static int sl_open_quick(SlBlocking on, const char *path, int64_t *size, int *error) {
    *error = 0;
    if (!sl_fs_quick(on)) return -1;
    const int fd = sl_open_cached(path, O_RDONLY | O_NONBLOCK);
    if (fd < 0) {
        if (sl_cached_answer(errno)) *error = errno;
        return -1;
    }
    struct stat info;
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode)) {
        *size = (int64_t)info.st_size;
        return fd;
    }
    close(fd);
    return -1;
}

/* `pread`, of only what's in memory already: EAGAIN if any of it isn't, and EOPNOTSUPP from a file system that can't say. */
static ssize_t sl_pread_cached(int fd, char *into, size_t room, int64_t at) {
    struct iovec to = {into, room};
    return syscall(SYS_preadv2, fd, &to, 1, (long)at, 0L, 0x8 /* RWF_NOWAIT */);
}

/* A whole file, if it's small and in memory, into a buffer of its size with a NUL after it. Otherwise false, with `fd` left open for the pool to read from if it got that
 * far. That saves opening it twice, and leaves closing it to the pool as well, since a file system that can't answer from memory might wait even for that. */
static bool sl_read_quick(SlBlocking on, const char *path, int *fd, char **out, int64_t *out_len, int *error) {
    int64_t size = 0, len = 0;
    *fd = sl_open_quick(on, path, &size, error);
    if (*fd < 0) return *error != 0;
    char *buffer = size <= SL_QUICK_MOST ? malloc((size_t)size + 1) : NULL;
    if (!buffer) return false;
    for (;;) {
        /* Once it's full, one more byte says whether that was all of it. A file that has grown since, or one in /proc that says it's empty and isn't, is the pool's. */
        char more;
        const ssize_t got = len < size ? sl_pread_cached(*fd, buffer + len, (size_t)(size - len), len) : sl_pread_cached(*fd, &more, 1, len);
        if (got == 0) break;
        if (got < 0 && errno == EINTR) continue;
        if (got < 0 || len == size) {
            free(buffer);
            return false;
        }
        len += got;
    }
    close(*fd);
    buffer[len] = 0;
    *out = buffer;
    *out_len = len;
    return true;
}

/* Up to `len` bytes from `at`, the same way. */
static bool sl_range_quick(SlBlocking on, const char *path, int64_t at, int64_t len, int *fd, char **out, int64_t *out_len, int *error) {
    *fd = -1;
    *error = 0;
    if (len > SL_QUICK_MOST) return false;
    int64_t size = 0, done = 0;
    *fd = sl_open_quick(on, path, &size, error);
    if (*fd < 0) return *error != 0;
    char *buffer = malloc((size_t)len + 1);
    if (!buffer) return false;
    while (done < len) {
        const ssize_t got = sl_pread_cached(*fd, buffer + done, (size_t)(len - done), at + done);
        if (got == 0) break;
        if (got < 0 && errno == EINTR) continue;
        if (got < 0) {
            free(buffer);
            return false;
        }
        done += got;
    }
    close(*fd);
    buffer[done] = 0;
    *out = buffer;
    *out_len = done;
    return true;
}
#else
#define sl_stat_quick(on, path, info, error) false
#define sl_read_quick(on, path, fd, out, out_len, error) (*(fd) = -1, false)
#define sl_range_quick(on, path, at, len, fd, out, out_len, error) (*(fd) = -1, false)
#endif

typedef struct SlOpenJob {
    const char *path;
    int fd, error;
    int64_t size;
} SlOpenJob;

static void sl_open_job(void *arg) {
    SlOpenJob *job = arg;
    job->fd = sl_open_file(job->path, O_RDONLY | O_NONBLOCK, true, NULL);
    struct stat info;
    if (job->fd >= 0 && fstat(job->fd, &info) == 0 && S_ISREG(info.st_mode)) {
        job->size = (int64_t)info.st_size;
        return;
    }
    job->error = job->fd < 0 ? errno : EISDIR;
    if (job->fd >= 0) close(job->fd);
    job->fd = -1;
}

typedef struct SlPreadJob {
    int fd;
    char *into;
    size_t len, got;
    int64_t at;
} SlPreadJob;

static void sl_pread_job(void *arg) {
    SlPreadJob *job = arg;
    while (job->got < job->len) {
        const ssize_t got = pread(job->fd, job->into + job->got, job->len - job->got, (off_t)(job->at + (int64_t)job->got));
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return;
        job->got += (size_t)got;
    }
}

int64_t sl_fs_pread(int fd, char *into, size_t len, int64_t at, SlBlocking on) {
    SlPreadJob job = {fd, into, len, 0, at};
#if defined(__linux__) && !defined(SLOPPY_NO_TASKS) && defined(SYS_preadv2)
    /* What's in memory first, here, and only the rest on the pool. */
    if (sl_fs_quick(on)) {
        while (job.got < len) {
            const ssize_t got = sl_pread_cached(fd, into + job.got, len - job.got, at + (int64_t)job.got);
            if (got < 0 && errno == EINTR) continue;
            if (got == 0) return (int64_t)job.got;
            if (got < 0) break;
            job.got += (size_t)got;
        }
    }
#endif
    if (job.got < len) sl_fs_run(on, sl_pread_job, &job);
    return (int64_t)job.got;
}

int sl_fs_open_read(SlString *path, int64_t *size, SlBlocking on) {
    if (strlen(path->bytes) != (size_t)path->len) {
        errno = EINVAL;
        return -1;
    }
    SL_TEST_READS(path);
    SlOpenJob job = {path->bytes, -1, 0, 0};
#if defined(__linux__) && !defined(SLOPPY_NO_TASKS) && defined(SYS_preadv2)
    job.fd = sl_open_quick(on, path->bytes, &job.size, &job.error);
    if (job.fd < 0 && !job.error) sl_fs_run(on, sl_open_job, &job);
#else
    sl_fs_run(on, sl_open_job, &job);
#endif
    *size = job.size;
    errno = job.error;
    return job.fd;
}

/* `fd` is the file if it's open already, and -1 if it isn't. */
static int sl_read_bytes(const char *path, bool on_pool, int fd, char **out, int64_t *out_len) {
    if (fd < 0) fd = sl_open_file(path, O_RDONLY, on_pool, NULL);
    if (fd < 0) return errno;
    int64_t cap = 65536, len = 0;
    char *buffer = malloc((size_t)cap);
    int code = buffer ? 0 : ENOMEM;
    while (!code) {
        ssize_t got = read(fd, buffer + len, (size_t)(cap - len - 1));
        if (got == 0) break;
        if (got < 0) {
            if (errno != EINTR) code = errno;
            continue;
        }
        len += got;
        if (len + 1 == cap) {
            char *grown = realloc(buffer, (size_t)cap * 2);
            if (grown) {
                buffer = grown;
                cap *= 2;
            } else {
                code = ENOMEM;
            }
        }
    }
    close(fd);
    if (code) {
        free(buffer);
        return code;
    }
    buffer[len] = 0;
    *out = buffer;
    *out_len = len;
    return 0;
}

/* `*waiting` is the descriptor, left open, if it's one that `sl_open_file` says waits: see `sl_write_waiting`. */
static int sl_write_bytes(const char *path, bool on_pool, const char *text, int64_t len, int how, int *waiting) {
    bool waits = false;
    int fd = sl_open_file(path, O_WRONLY | O_CREAT | how, on_pool, &waits);
    if (fd < 0) return errno;
    if (waits) {
        *waiting = fd;
        return 0;
    }
    int code = 0;
    for (int64_t done = 0; done < len && !code;) {
        ssize_t n = write(fd, text + done, (size_t)(len - done));
        if (n > 0) done += n;
        else if (n == 0) code = EIO;
        else if (errno != EINTR) code = errno;
    }
    if (close(fd) != 0 && !code) code = errno;
    return code;
}

typedef struct SlFileJob {
    const char *path;
    const char *text;
    int64_t len;
    char *out;
    int64_t out_len;
    int error;
    bool on_pool;
    int fd; /* open already, by a try that got no further, or -1 */
    int how; /* O_TRUNC to write over what's there, O_EXCL to make it only if nothing is, or O_APPEND to add to it */
    int waiting; /* open, and for the task that asked to read or write, as `sl_open_file` says: or -1 */
} SlFileJob;

static void sl_read_job(void *arg) {
    SlFileJob *job = arg;
    if (job->fd < 0 && job->on_pool) {
        bool waits = false;
        job->fd = sl_open_file(job->path, O_RDONLY, true, &waits);
        if (job->fd < 0) {
            job->error = errno;
            return;
        }
        if (waits) {
            job->waiting = job->fd;
            job->error = 0;
            return;
        }
    }
    job->error = sl_read_bytes(job->path, job->on_pool, job->fd, &job->out, &job->out_len);
}

static void sl_write_job(void *arg) {
    SlFileJob *job = arg;
    job->error = sl_write_bytes(job->path, job->on_pool, job->text, job->len, job->how, &job->waiting);
}

/* A path can't cross into C with a NUL in it: C would stop there, so `/etc/passwd\0.png` would pass a check for `.png` and read
 * /etc/passwd. A request's decoded `%00` is exactly that. */
void (*sl_test_reads)(const char *path, int64_t len);
unsigned char *sl_cover;

SlFileResult sl_read_file(SlString *path, bool want_text, SlBlocking on) {
    SL_TEST_READS(path);
    SlFileJob job = {.path = path->bytes, .error = EINVAL, .on_pool = on != NULL, .fd = -1, .waiting = -1};
    if (!sl_has_nul(path) && !sl_read_quick(on, job.path, &job.fd, &job.out, &job.out_len, &job.error)) sl_fs_run(on, sl_read_job, &job);
    if (job.waiting >= 0) job.error = sl_read_waiting(job.waiting, &job.out, &job.out_len);
    SlFileResult out = {0};
    if (job.error) {
        out.error = sl_file_error("can't read", path, job.error);
    } else if (want_text && !sl_utf8_valid(job.out, job.out_len)) {
        out.error = sl_not_text_error(path);
        free(job.out);
    } else {
        out.text = sl_string_take(job.out, job.out_len);
    }
    sl_release(path);
    return out;
}

SlString *sl_write_file(SlString *path, SlString *text, SlWriteHow how, SlBlocking on) {
    static const int flags[] = {O_TRUNC, O_EXCL, O_APPEND};
    static const char *const failures[] = {"can't write", "can't create", "can't append to"};
    SlFileJob job = {.path = path->bytes, .text = text->bytes, .len = text->len, .error = EINVAL, .on_pool = on != NULL, .how = flags[how], .waiting = -1};
    if (!sl_has_nul(path)) sl_fs_run(on, sl_write_job, &job);
    if (job.waiting >= 0) job.error = sl_write_waiting(job.waiting, job.text, job.len);
    SlString *error = job.error ? sl_file_error(failures[how], path, job.error) : NULL;
    sl_release(path);
    sl_release(text);
    return error;
}

/* A release build of a program that reaches neither defines SL_NO_ATOMIC_OR_TEMP, and leaves these out: unused, they'd still change what gcc inlines. */
#ifndef SL_NO_ATOMIC_OR_TEMP
/* `fs.writeText(path, text, atomic: true)`. The text goes to a hidden file beside `path`, which is synced and renamed over it, and then the directory is synced
 * so the new name lasts through a crash too. It has the mode of the file it replaces, and through a link, the file at the end of it is replaced. Until the
 * rename, `path` is as it was, and anything that fails removes the hidden file. 0 or why not. */
static int sl_write_atomic_bytes(const char *path, const char *text, int64_t len) {
    struct stat old;
    char *real = NULL;
    bool had = lstat(path, &old) == 0;
    if (had && S_ISLNK(old.st_mode)) {
        real = realpath(path, NULL);
        if (real) path = real;
        had = real && stat(path, &old) == 0;
    }
    const char *slash = strrchr(path, '/');
    const int dir_len = slash ? (int)(slash - path) : 0;
    const size_t room = strlen(path) + 64;
    char *temp = malloc(room);
    if (!temp) abort();
    static _Atomic uint32_t made;
    int fd = -1;
    for (int tries = 0; fd < 0 && tries < 100; tries++) {
        snprintf(temp, room, "%.*s%s.%.100s.sloppy-write-%ld-%u", dir_len, path, slash ? "/" : "", slash ? slash + 1 : path, (long)getpid(), (unsigned)atomic_fetch_add(&made, 1));
        fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, had ? old.st_mode & 07777 : 0666);
        if (fd < 0 && errno != EEXIST) break;
    }
    int code = fd < 0 ? errno : 0;
    if (fd >= 0) {
        if (had && fchmod(fd, old.st_mode & 07777) != 0) code = errno; /* the umask took bits away */
        for (int64_t done = 0; done < len && !code;) {
            ssize_t n = write(fd, text + done, (size_t)(len - done));
            if (n > 0) done += n;
            else if (n == 0) code = EIO;
            else if (errno != EINTR) code = errno;
        }
        if (!code && fsync(fd) != 0) code = errno;
        if (close(fd) != 0 && !code) code = errno;
        if (!code && rename(temp, path) != 0) code = errno;
        if (code) {
            unlink(temp);
        } else {
            snprintf(temp, room, "%.*s", dir_len, path);
            const int dir = open(!slash ? "." : dir_len ? temp : "/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            if (dir >= 0) {
                if (fsync(dir) != 0 && errno != EINVAL) code = errno; /* some file systems can't sync a directory, and say EINVAL */
                close(dir);
            }
        }
    }
    free(temp);
    free(real);
    return code;
}

static void sl_write_atomic_job(void *arg) {
    SlFileJob *job = arg;
    job->error = sl_write_atomic_bytes(job->path, job->text, job->len);
}

SlString *sl_write_atomic(SlString *path, SlString *text, SlBlocking on) {
    SlFileJob job = {.path = path->bytes, .text = text->bytes, .len = text->len, .error = EINVAL};
    if (!sl_has_nul(path)) sl_fs_run(on, sl_write_atomic_job, &job);
    SlString *error = job.error ? sl_file_error("can't write", path, job.error) : NULL;
    sl_release(path);
    sl_release(text);
    return error;
}

/* `fs.createTempFile` and `fs.createTempDir`: a new file or directory in `dir`, named `prefix` and ten random letters and digits. It's made only if nothing has that name, so
 * no one else can have put something there first. Only its owner can read it or go into it. */
typedef struct SlTempJob {
    const char *dir, *prefix;
    bool directory;
    char *made;
    int error;
} SlTempJob;

static void sl_temp_job(void *arg) {
    static const char LETTERS[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    SlTempJob *job = arg;
    const size_t dir_len = strlen(job->dir);
    const char *slash = dir_len && job->dir[dir_len - 1] == '/' ? "" : "/";
    const size_t room = dir_len + strlen(job->prefix) + 16;
    char *name = malloc(room);
    if (!name) abort();
    job->error = EEXIST;
    for (int tries = 0; tries < 100 && job->error == EEXIST; tries++) {
        unsigned char random[10];
        if (getentropy(random, sizeof random) != 0) {
            job->error = errno;
            break;
        }
        char *at = name + snprintf(name, room, "%s%s%s", job->dir, slash, job->prefix);
        for (size_t i = 0; i < sizeof random; i++) *at++ = LETTERS[random[i] % 62];
        *at = 0;
        if (job->directory) {
            job->error = mkdir(name, 0700) == 0 ? 0 : errno;
        } else {
            const int fd = open(name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
            job->error = fd >= 0 ? 0 : errno;
            if (fd >= 0) close(fd);
        }
    }
    if (job->error) free(name);
    else job->made = name;
}

SlString *sl_fs_temp(SlString *dir, SlString *prefix, bool directory, SlString **error, SlBlocking on) {
    SlTempJob job = {.dir = dir->bytes, .prefix = prefix->bytes, .directory = directory, .error = EINVAL};
    if (!sl_has_nul(dir) && !sl_has_nul(prefix)) sl_fs_run(on, sl_temp_job, &job);
    SlString *out = NULL;
    if (job.made) {
        out = sl_string_copy_valid(job.made, (int64_t)strlen(job.made));
        free(job.made);
    } else {
        *error = sl_file_error(directory ? "can't make a directory in" : "can't make a file in", dir, job.error);
    }
    sl_release(dir);
    sl_release(prefix);
    return out;
}
#endif

static int sl_compare_names(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }

typedef struct SlListJob {
    const char *path;
    char **names;
    size_t count;
    int error;
    bool marked;
} SlListJob;

/* What `readdir` already knows, so that walking a tree doesn't take a `stat` for every file. A link isn't a directory, whatever's at the other end of it. */
static bool sl_entry_is_dir(DIR *dir, const struct dirent *entry) {
#ifdef DT_DIR
    if (entry->d_type == DT_DIR) return true;
    if (entry->d_type != DT_UNKNOWN) return false;
#endif
    struct stat info;
    return fstatat(dirfd(dir), entry->d_name, &info, AT_SYMLINK_NOFOLLOW) == 0 && S_ISDIR(info.st_mode);
}

static void sl_list_job(void *arg) {
    SlListJob *job = arg;
    DIR *dir = opendir(job->path);
    if (!dir) {
        job->error = errno;
        return;
    }
    size_t cap = 0;
    struct dirent *entry;
    errno = 0;
    while ((entry = readdir(dir))) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
        if (job->count == cap) {
            cap = cap ? cap * 2 : 32;
            job->names = realloc(job->names, cap * sizeof(char *));
            if (!job->names) abort();
        }
        job->names[job->count] = malloc(strlen(entry->d_name) + 2);
        if (!job->names[job->count]) abort();
        strcpy(job->names[job->count], entry->d_name);
        if (job->marked && sl_entry_is_dir(dir, entry)) strcat(job->names[job->count], "/");
        job->count++;
    }
    job->error = errno;
    closedir(dir);
    if (job->names) qsort(job->names, job->count, sizeof(char *), sl_compare_names);
}

/* Sorted, so a program behaves the same on every file system, and without `.` and `..`. */
SlString *sl_list_dir(SlString *path, bool marked, SlStringList *out, SlBlocking on) {
    SL_TEST_READS(path);
    SlListJob job = {.path = path->bytes, .error = EINVAL, .marked = marked};
    if (!sl_has_nul(path)) sl_fs_run(on, sl_list_job, &job);
    SlString *error = job.error ? sl_file_error("can't list", path, job.error) : NULL;
    for (size_t i = 0; i < job.count; i++) {
        if (!error) sl_push_string(out, sl_string_copy_valid(job.names[i], (int64_t)strlen(job.names[i])));
        free(job.names[i]);
    }
    free(job.names);
    sl_release(path);
    return error;
}

/* One path, or two for a rename, and what came of it. */
typedef struct SlPathJob {
    const char *path, *to;
    struct stat *info;
    char *resolved;
    int error;
} SlPathJob;

static void sl_stat_job(void *arg) {
    SlPathJob *job = arg;
    job->error = stat(job->path, job->info) == 0 ? 0 : errno;
}

/* 0 or an errno, with what `stat` said in `info`. */
static int sl_stat(SlString *path, struct stat *info, SlBlocking on) {
    SL_TEST_READS(path);
    SlPathJob job = {.path = path->bytes, .info = info, .error = EINVAL};
    if (!sl_has_nul(path) && !sl_stat_quick(on, job.path, info, &job.error)) sl_fs_run(on, sl_stat_job, &job);
    return job.error;
}

bool sl_path_exists(SlString *path, SlBlocking on) {
    struct stat info;
    bool yes = sl_stat(path, &info, on) == 0;
    sl_release(path);
    return yes;
}

bool sl_path_is_file(SlString *path, SlBlocking on) {
    struct stat info;
    bool yes = sl_stat(path, &info, on) == 0 && S_ISREG(info.st_mode);
    sl_release(path);
    return yes;
}

bool sl_path_is_dir(SlString *path, SlBlocking on) {
    struct stat info;
    bool yes = sl_stat(path, &info, on) == 0 && S_ISDIR(info.st_mode);
    sl_release(path);
    return yes;
}

static void sl_real_path_job(void *arg) {
    SlPathJob *job = arg;
    job->resolved = realpath(job->path, NULL);
    job->error = job->resolved ? 0 : errno;
}

SlString *sl_fs_real_path(SlString *path, SlString **error, SlBlocking on) {
    SL_TEST_READS(path);
    SlPathJob job = {.path = path->bytes, .error = EINVAL};
    if (!sl_has_nul(path)) sl_fs_run(on, sl_real_path_job, &job);
    SlString *out = NULL;
    if (job.resolved) {
        out = sl_string_copy_valid(job.resolved, (int64_t)strlen(job.resolved));
        free(job.resolved);
    } else {
        *error = sl_file_error("can't find", path, job.error);
    }
    sl_release(path);
    return out;
}

static void sl_rename_job(void *arg) {
    SlPathJob *job = arg;
    job->error = rename(job->path, job->to) == 0 ? 0 : errno;
}

SlString *sl_fs_rename(SlString *from, SlString *to, SlBlocking on) {
    SlPathJob job = {.path = from->bytes, .to = to->bytes, .error = EINVAL};
    if (!sl_has_nul(from) && !sl_has_nul(to)) sl_fs_run(on, sl_rename_job, &job);
    SlString *error = job.error ? sl_file_error("can't rename", from, job.error) : NULL;
    sl_release(from);
    sl_release(to);
    return error;
}

static void sl_delete_job(void *arg) {
    SlPathJob *job = arg;
    job->error = remove(job->path) == 0 ? 0 : errno;
}

SlString *sl_fs_remove(SlString *path, SlBlocking on) {
    SlPathJob job = {.path = path->bytes, .error = EINVAL};
    if (!sl_has_nul(path)) sl_fs_run(on, sl_delete_job, &job);
    SlString *error = job.error ? sl_file_error("can't delete", path, job.error) : NULL;
    sl_release(path);
    return error;
}

/* Each level in turn, where one that's already there is fine. Only the last has to end up being a directory, and if an earlier one
 * isn't, making what's under it says so. */
static void sl_mkdir_job(void *arg) {
    SlPathJob *job = arg;
    char *copy = strdup(job->path);
    if (!copy) abort();
    int code = 0;
    for (char *at = copy + 1; !code && *at; at++) {
        if (*at != '/') continue;
        *at = 0;
        if (mkdir(copy, 0777) != 0 && errno != EEXIST) code = errno;
        *at = '/';
    }
    if (!code && mkdir(copy, 0777) != 0) {
        struct stat info;
        code = errno;
        if (code == EEXIST && stat(copy, &info) == 0 && S_ISDIR(info.st_mode)) code = 0;
    }
    free(copy);
    job->error = code;
}

SlString *sl_fs_mkdir(SlString *path, SlBlocking on) {
    SlPathJob job = {.path = path->bytes, .error = sl_has_nul(path) ? EINVAL : ENOENT};
    if (!sl_has_nul(path) && path->len > 0) sl_fs_run(on, sl_mkdir_job, &job);
    SlString *error = job.error ? sl_file_error("can't make", path, job.error) : NULL;
    sl_release(path);
    return error;
}

SlString *sl_fs_mtime(SlString *path, int64_t *nanoseconds, SlBlocking on) {
    struct stat info;
    int code = sl_stat(path, &info, on);
    SlString *error = code ? sl_file_error("can't look at", path, code) : NULL;
    if (!code) *nanoseconds = (int64_t)info.st_mtim.tv_sec * 1000000000 + info.st_mtim.tv_nsec;
    sl_release(path);
    return error;
}

SlString *sl_fs_size(SlString *path, int64_t *bytes, SlBlocking on) {
    struct stat info;
    int code = sl_stat(path, &info, on);
    SlString *error = code ? sl_file_error("can't look at", path, code) : NULL;
    if (!code) *bytes = (int64_t)info.st_size;
    sl_release(path);
    return error;
}

typedef struct SlRangeJob {
    const char *path;
    int64_t at, len;
    char *out;
    int64_t out_len;
    int error;
    bool on_pool;
    int fd; /* open already, by a try that got no further, or -1 */
} SlRangeJob;

/* Up to `len` bytes from `at`, as many as the file has there, so a file still being written is read to where it ends. */
static void sl_range_job(void *arg) {
    SlRangeJob *job = arg;
    int fd = job->fd >= 0 ? job->fd : sl_open_file(job->path, O_RDONLY, job->on_pool, NULL);
    if (fd < 0) {
        job->error = errno;
        return;
    }
    char *buffer = malloc((size_t)job->len + 1);
    if (!buffer) abort();
    int64_t done = 0;
    while (done < job->len) {
        ssize_t got = pread(fd, buffer + done, (size_t)(job->len - done), (off_t)(job->at + done));
        if (got == 0) break;
        if (got < 0) {
            if (errno == EINTR) continue;
            job->error = errno;
            break;
        }
        done += got;
    }
    close(fd);
    if (job->error) {
        free(buffer);
        return;
    }
    buffer[done] = 0;
    job->out = buffer;
    job->out_len = done;
}

SlFileResult sl_read_range(SlString *path, int64_t at, int64_t len, SlBlocking on) {
    SL_TEST_READS(path);
    SlRangeJob job = {.path = path->bytes, .at = at, .len = len, .error = EINVAL, .on_pool = on != NULL, .fd = -1};
    SlFileResult out = {0};
    if (!sl_has_nul(path) && at >= 0 && len >= 0 && !sl_range_quick(on, job.path, at, len, &job.fd, &job.out, &job.out_len, &job.error)) {
        job.error = 0;
        sl_fs_run(on, sl_range_job, &job);
    }
    if (job.error) out.error = sl_file_error("can't read", path, job.error);
    else out.text = sl_string_take(job.out, job.out_len);
    sl_release(path);
    return out;
}

static void sl_sync_job(void *arg) {
    SlPathJob *job = arg;
    int fd = sl_open_file(job->path, O_RDONLY, true, NULL);
    if (fd < 0) {
        job->error = errno;
        return;
    }
    job->error = fsync(fd) == 0 ? 0 : errno;
    close(fd);
}

SlString *sl_fs_sync(SlString *path, SlBlocking on) {
    SlPathJob job = {.path = path->bytes, .error = EINVAL};
    if (!sl_has_nul(path)) sl_fs_run(on, sl_sync_job, &job);
    SlString *error = job.error ? sl_file_error("can't sync", path, job.error) : NULL;
    sl_release(path);
    return error;
}

/* `fs`'s longer work: what's at a path or at every entry of a directory, a file system's space, a change of mode, removing a tree, and a copy or a move. The
 * prelude makes a job, runs it a step at a time with `sl_fs_job_run`, and reads what came of it. A step is made on the blocking pool, with plain C memory like
 * the calls above, and stops after SL_FS_STEP_NS, or once a copy has moved SL_FS_STEP_BYTES. Between two steps a copy says how far it's got and the task gives
 * way, and a cancelled one stops there. A look, a listing, a space and a mode are one step each.
 *
 * A copy is made under a hidden name beside where it's going, and takes its real name only once it's whole, so nothing half-written is ever at `to`, whatever
 * stops it. Stopping part-way removes what it made: `sl_fs_job_undo` has the steps after it do that, which the prelude runs as it unwinds, so the other tasks
 * run meanwhile. A job freed before then does it all at once. Nothing here follows a link, except to say what's at the end of one. */
enum { SL_FS_JOB_INFO, SL_FS_JOB_LIST, SL_FS_JOB_SPACE, SL_FS_JOB_MODE, SL_FS_JOB_REMOVE, SL_FS_JOB_COPY, SL_FS_JOB_MOVE };
enum { SL_FS_FILE, SL_FS_DIR, SL_FS_LINK, SL_FS_OTHER };
/* Where a job has got to. A copy goes through these in order as far as CLEAR, which is only for what it replaced. A move that had to copy then removes what it
 * moved, in SOURCE, which is also all a removal is. UNDO is what a copy stopped part-way does instead. The rest go from START to DONE in one step. */
typedef enum { SL_FS_START, SL_FS_SCAN, SL_FS_COPY, SL_FS_SETTLE, SL_FS_PLACE, SL_FS_CLEAR, SL_FS_SOURCE, SL_FS_UNDO, SL_FS_DONE } SlFsStage;
#define SL_FS_STEP_NS 50000000
#define SL_FS_STEP_BYTES ((int64_t)16 << 20)
#define SL_FS_CHUNK ((size_t)4 << 20) /* asked of copy_file_range at once */
#define SL_FS_BUFFER ((size_t)1 << 20) /* read and written at once where it can't */
#define SL_FS_SHOWN 5 /* failures a removal names, before saying how many more there were */
#define SL_FS_SIM_OPS 1000 /* entries a step looks at in a simulated test, in place of a time */

typedef struct SlFsEntry {
    char *name, *target; /* `target` only for a link */
    int64_t size, mtime;
    int64_t allocated, device, inode, links; /* st_blocks in bytes, st_dev, st_ino and st_nlink */
    int32_t mode;
    int8_t kind, target_kind; /* -1 for a link with nothing at its end */
} SlFsEntry;

/* One thing found under what's copied, as it was when it was found. */
typedef struct SlFsItem {
    char *rel; /* its path under what's copied, and "" for that itself */
    mode_t mode;
    dev_t device;
    int64_t size;
    struct timespec atime, mtime;
} SlFsItem;

typedef struct SlFsPath {
    char *text;
    size_t len, cap;
} SlFsPath;

/* A directory open in a walk: how long the path was at it, and where its entries' names start after that. */
typedef struct SlFsFrame {
    DIR *dir;
    size_t len, names;
} SlFsFrame;

/* Where a walk down a tree has got to, so a step can stop anywhere in it and the next go on. */
typedef struct SlFsWalk {
    SlFsPath path;
    SlFsFrame *frames;
    size_t depth, cap;
    bool started;
    bool own; /* a tree this made, whose directories it can make writable to empty them */
} SlFsWalk;

struct SlFsJob {
    int kind;
    SlFsStage stage;
    char *path, *to; /* what it was given: a path, or where a copy or a move is from and to */
    char *error; /* why it failed, once it has */
    int64_t number; /* a mode to set */
    bool replace, begun, copying, stopping;
    SlFsEntry *entries;
    size_t count;
    int64_t bytes, total_bytes, used_bytes; /* copied so far and in all, or a file system's free, total and used space */
    SlFsItem *items;
    size_t item_count, item_cap, at, settle, items_done, rel_at;
    char *to_dir, *to_base; /* where the hidden names go, and what they start with */
    char *temp; /* the hidden name a copy is made under, until it has its own */
    char *aside; /* what was at `to` before, moved out of the way to be removed */
    int from_fd, to_fd; /* the file being copied, part-way */
    int64_t offset, step_bytes, step_ops;
    bool plain; /* copy_file_range couldn't, so it's read and written */
    char *buffer;
    SlFsPath src, dst;
    SlFsWalk walk;
    int64_t failures; /* what a removal couldn't remove, and the first few of them in words */
    SlFsPath failed;
};

static int64_t sl_fs_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

/* Whether this step has done its share. In a simulated test that's a count and never the clock, so a seed takes the same steps each time it's run. */
static bool sl_fs_spent(SlFsJob *j, int64_t until) {
    if (j->step_bytes >= SL_FS_STEP_BYTES) return true;
#ifdef SL_SIM
    (void)until;
    return ++j->step_ops > SL_FS_SIM_OPS;
#else
    return sl_fs_now() >= until;
#endif
}

static void sl_fs_path_cut(SlFsPath *p, size_t len) {
    p->len = len;
    p->text[len] = 0;
}

static void sl_fs_path_put(SlFsPath *p, const char *text) {
    const size_t more = strlen(text);
    if (p->len + more + 1 > p->cap) {
        p->cap = (p->len + more + 1) * 2;
        p->text = realloc(p->text, p->cap);
        if (!p->text) abort();
    }
    memcpy(p->text + p->len, text, more + 1);
    p->len += more;
}

static void sl_fs_path_set(SlFsPath *p, const char *text) {
    p->len = 0;
    sl_fs_path_put(p, text);
}

/* `base`, and `rel` under it if there is one. */
static void sl_fs_join(SlFsPath *p, const char *base, const char *rel) {
    sl_fs_path_set(p, base);
    if (!*rel) return;
    if (p->len == 0 || p->text[p->len - 1] != '/') sl_fs_path_put(p, "/");
    sl_fs_path_put(p, rel);
}

static int sl_fs_kind(mode_t mode) {
    if (S_ISREG(mode)) return SL_FS_FILE;
    if (S_ISDIR(mode)) return SL_FS_DIR;
    if (S_ISLNK(mode)) return SL_FS_LINK;
    return SL_FS_OTHER;
}

static char *sl_fs_copy_text(const char *text) {
    char *out = strdup(text);
    if (!out) abort();
    return out;
}

/* "what path: why", with the path cut short so the reason fits, as `sl_path_error` has it. Only the first is kept. */
static void sl_fs_fail_why(SlFsJob *j, const char *what, const char *path, const char *why) {
    if (j->error) return;
    const int shown = strlen(path) > 1024 ? 1024 : (int)strlen(path);
    const int n = snprintf(NULL, 0, "%s %.*s: %s", what, shown, path, why);
    j->error = malloc((size_t)n + 1);
    if (!j->error) abort();
    snprintf(j->error, (size_t)n + 1, "%s %.*s: %s", what, shown, path, why);
}

static void sl_fs_fail(SlFsJob *j, const char *what, const char *path, int code) { sl_fs_fail_why(j, what, path, strerror(code)); }

static const char *sl_fs_what(const SlFsJob *j, bool to) {
    switch (j->kind) {
    case SL_FS_JOB_LIST: return "can't list";
    case SL_FS_JOB_MODE: return "can't change the mode of";
    case SL_FS_JOB_REMOVE: return "can't remove";
    case SL_FS_JOB_COPY: return to ? "can't copy to" : "can't copy";
    case SL_FS_JOB_MOVE: return to ? "can't move to" : "can't move";
    default: return "can't look at";
    }
}

/* What a link says, as it was written, or NULL if it can't be read. A link's own size is how long that is, except on a file system that says 0. */
static char *sl_fs_read_link(int at, const char *name, int64_t size) {
    size_t cap = size > 0 ? (size_t)size + 1 : 256;
    for (;;) {
        char *text = malloc(cap);
        if (!text) abort();
        const ssize_t n = readlinkat(at, name, text, cap);
        if (n >= 0 && (size_t)n < cap) {
            text[n] = 0;
            return text;
        }
        const int code = errno;
        free(text);
        if (n < 0) {
            errno = code;
            return NULL;
        }
        cap *= 2;
    }
}

/* What's at `name` in `at`, without following it if it's a link, and what's at the end of it if it is. 0 or why not. */
static int sl_fs_entry_at(int at, const char *name, SlFsEntry *e) {
    struct stat info;
    if (fstatat(at, name, &info, AT_SYMLINK_NOFOLLOW) != 0) return errno;
    e->kind = (int8_t)sl_fs_kind(info.st_mode);
    e->size = (int64_t)info.st_size;
    e->mtime = (int64_t)info.st_mtim.tv_sec * 1000000000 + info.st_mtim.tv_nsec;
    e->mode = (int32_t)(info.st_mode & 07777);
    e->allocated = (int64_t)info.st_blocks * 512;
    e->device = (int64_t)info.st_dev;
    e->inode = (int64_t)info.st_ino;
    e->links = (int64_t)info.st_nlink;
    e->target_kind = -1;
    if (e->kind == SL_FS_LINK) {
        e->target = sl_fs_read_link(at, name, e->size);
        struct stat end;
        if (fstatat(at, name, &end, 0) == 0) e->target_kind = (int8_t)sl_fs_kind(end.st_mode);
    }
    return 0;
}

static void sl_fs_entry_free(SlFsEntry *e) {
    free(e->name);
    free(e->target);
}

static int sl_fs_compare_entries(const void *a, const void *b) { return strcmp(((const SlFsEntry *)a)->name, ((const SlFsEntry *)b)->name); }

/* One `opendir` and one `fstatat` for each entry, all on this one trip to the pool, and a `readlink` and a `stat` more for each link. An entry that's gone
 * between being listed and being looked at isn't there. Sorted as `fs.list` is. */
static void sl_fs_list(SlFsJob *j) {
    const int fd = open(j->path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    DIR *dir = fd >= 0 ? fdopendir(fd) : NULL;
    if (!dir) {
        sl_fs_fail(j, "can't list", j->path, errno);
        if (fd >= 0) close(fd);
        return;
    }
    size_t cap = 0;
    struct dirent *entry;
    for (;;) {
        errno = 0;
        if (!(entry = readdir(dir))) break;
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
        if (j->count == cap) {
            cap = cap ? cap * 2 : 64;
            j->entries = realloc(j->entries, cap * sizeof *j->entries);
            if (!j->entries) abort();
        }
        SlFsEntry *e = &j->entries[j->count];
        *e = (SlFsEntry){.name = sl_fs_copy_text(entry->d_name)};
        const int code = sl_fs_entry_at(dirfd(dir), entry->d_name, e);
        if (code == 0) {
            j->count++;
            continue;
        }
        sl_fs_entry_free(e);
        if (code == ENOENT) continue;
        errno = code;
        break;
    }
    if (errno) sl_fs_fail(j, "can't list", j->path, errno);
    closedir(dir);
    if (j->count) qsort(j->entries, j->count, sizeof *j->entries, sl_fs_compare_entries);
}

/* Its last name, without the `/`s after it, and `/` for `/` itself. */
static char *sl_fs_last_name(const char *path) {
    size_t end = strlen(path);
    while (end > 1 && path[end - 1] == '/') end--;
    size_t start = end;
    while (start > 0 && path[start - 1] != '/') start--;
    if (start == end && end > 0) start = end - 1;
    char *out = strndup(path + start, end - start);
    if (!out) abort();
    return out;
}

static void sl_fs_walk_close(SlFsWalk *w) {
    while (w->depth > 0) closedir(w->frames[--w->depth].dir);
}

static void sl_fs_walk_begin(SlFsWalk *w, const char *root, bool own) {
    sl_fs_walk_close(w);
    sl_fs_path_set(&w->path, root);
    w->started = false;
    w->own = own;
}

/* Opens the directory `name` in `at`, whose path is the walk's now, without following a link, as the next level down. False, with `errno` set, if it can't. */
static bool sl_fs_walk_push(SlFsWalk *w, int at, const char *name) {
    int fd = openat(at, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0 && errno == EACCES && w->own && fchmodat(at, name, 0700, 0) == 0) fd = openat(at, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    if (w->own) (void)fchmod(fd, 0700);
    DIR *dir = fdopendir(fd);
    if (!dir) {
        const int code = errno;
        close(fd);
        errno = code;
        return false;
    }
    if (w->depth == w->cap) {
        w->cap = w->cap ? w->cap * 2 : 16;
        w->frames = realloc(w->frames, w->cap * sizeof *w->frames);
        if (!w->frames) abort();
    }
    const bool slash = w->path.len > 0 && w->path.text[w->path.len - 1] == '/';
    w->frames[w->depth++] = (SlFsFrame){dir, w->path.len, w->path.len + (slash ? 0 : 1)};
    return true;
}

/* The next entry of the deepest directory, with its name added to the path, or NULL once it's been read, with that directory closed, the path its own, and
 * `errno` 0 or why reading it failed. */
static struct dirent *sl_fs_walk_next(SlFsWalk *w) {
    SlFsFrame *top = &w->frames[w->depth - 1];
    sl_fs_path_cut(&w->path, top->len);
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(top->dir);
        if (!entry) {
            const int code = errno;
            closedir(top->dir);
            w->depth--;
            errno = code;
            return NULL;
        }
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
        if (top->names > top->len) sl_fs_path_put(&w->path, "/");
        sl_fs_path_put(&w->path, entry->d_name);
        return entry;
    }
}

/* Notes what a removal couldn't remove; the first few are named. */
static void sl_fs_note(SlFsJob *j, const char *path, int code) {
    if (j->failures++ >= SL_FS_SHOWN) return;
    if (j->failed.len) sl_fs_path_put(&j->failed, ", ");
    sl_fs_path_put(&j->failed, path);
    sl_fs_path_put(&j->failed, ": ");
    sl_fs_path_put(&j->failed, strerror(code));
}

/* Removes `name` in `at`, whose path is the walk's now, or for a directory opens it to empty it first. True if it opened one. */
static bool sl_fs_remove_entry(SlFsJob *j, SlFsWalk *w, int at, const char *name, bool dir) {
    if (!dir) {
        if (unlinkat(at, name, 0) != 0 && errno != ENOENT) sl_fs_note(j, w->path.text, errno);
        return false;
    }
    if (sl_fs_walk_push(w, at, name)) return true;
    const int code = errno;
    /* One that can't be read can still go if it's empty. */
    if (unlinkat(at, name, AT_REMOVEDIR) != 0 && errno != ENOENT) sl_fs_note(j, w->path.text, code);
    return false;
}

/* Removes what's at the walk's path and everything under it, as far as it gets before `until`, and says whether that's all. What it can't remove is noted, and it
 * goes on with the rest. */
static bool sl_fs_remove_some(SlFsJob *j, SlFsWalk *w, int64_t until) {
    if (!w->started) {
        w->started = true;
        struct stat info;
        if (lstat(w->path.text, &info) != 0) {
            sl_fs_note(j, w->path.text, errno);
            return true;
        }
        sl_fs_remove_entry(j, w, AT_FDCWD, w->path.text, S_ISDIR(info.st_mode));
    }
    while (w->depth > 0) {
        if (sl_fs_spent(j, until)) return false;
        DIR *dir = w->frames[w->depth - 1].dir;
        struct dirent *entry = sl_fs_walk_next(w);
        if (entry) {
            sl_fs_remove_entry(j, w, dirfd(dir), entry->d_name, sl_entry_is_dir(dir, entry));
            continue;
        }
        if (errno) sl_fs_note(j, w->path.text, errno);
        /* Emptied, unless something in it couldn't go, which has been noted already. */
        const int at = w->depth ? dirfd(w->frames[w->depth - 1].dir) : AT_FDCWD;
        const char *name = w->depth ? w->path.text + w->frames[w->depth - 1].names : w->path.text;
        if (unlinkat(at, name, AT_REMOVEDIR) != 0 && errno != ENOENT && !(j->failures && (errno == ENOTEMPTY || errno == EEXIST))) sl_fs_note(j, w->path.text, errno);
    }
    return true;
}

/* Says what a removal couldn't do, if anything. */
static void sl_fs_removal_failed(SlFsJob *j, const char *what, const char *path) {
    if (!j->failures) return;
    SlFsPath *why = &j->failed;
    if (j->failures > SL_FS_SHOWN) {
        char more[64];
        snprintf(more, sizeof more, ", and %lld more", (long long)(j->failures - SL_FS_SHOWN));
        sl_fs_path_put(why, more);
    }
    sl_fs_fail_why(j, what, path, why->text);
}

/* `/`, however it's written, and an empty path are never removed, and nor is a path that ends in `.` or `..`, as `rm` has it. */
static const char *sl_fs_refusal(const char *path) {
    if (!*path) return "an empty path";
    size_t end = strlen(path);
    while (end > 1 && path[end - 1] == '/') end--;
    if (end == 1 && path[0] == '/') return "that's the whole file system";
    size_t start = end;
    while (start > 0 && path[start - 1] != '/') start--;
    if ((end - start == 1 && path[start] == '.') || (end - start == 2 && path[start] == '.' && path[start + 1] == '.')) return "a path that ends in `.` or `..` isn't removed";
    char *real = realpath(path, NULL);
    const bool root = real && strcmp(real, "/") == 0;
    free(real);
    return root ? "that's the whole file system" : NULL;
}

/* A name of its own beside `to`, starting with a `.` so it's hidden, for a copy to be made under or for what it replaces to be moved to. */
static void sl_fs_hidden(SlFsJob *j, SlFsPath *p, const char *what) {
    static _Atomic uint32_t made;
    char name[200];
    snprintf(name, sizeof name, "/.%.100s.sloppy-%s-%ld-%u", j->to_base, what, (long)getpid(), (unsigned)atomic_fetch_add(&made, 1));
    sl_fs_path_set(p, j->to_dir);
    sl_fs_path_put(p, name);
}

/* `rename`, failing with EEXIST if anything is at `to`, in one step where the system can say that. */
static int sl_fs_rename_new(const char *from, const char *to) {
#if defined(__linux__) && defined(SYS_renameat2)
    if (syscall(SYS_renameat2, AT_FDCWD, from, AT_FDCWD, to, 1 /* RENAME_NOREPLACE */) == 0) return 0;
    if (errno != EINVAL && errno != ENOSYS && errno != EOPNOTSUPP) return errno;
#elif defined(__APPLE__)
    if (renamex_np(from, to, RENAME_EXCL) == 0) return 0;
    if (errno != ENOTSUP) return errno;
#endif
    struct stat info;
    if (lstat(to, &info) == 0) return EEXIST;
    return rename(from, to) == 0 ? 0 : errno;
}

/* Gives what's at `from` the name `to`. When replacing, a file or a link takes the place of another in one step. When either is a directory, what's at `to` is
 * moved aside first, to be removed after. 0 or why not. */
static int sl_fs_place(SlFsJob *j, const char *from) {
    if (!j->replace) return sl_fs_rename_new(from, j->to);
    struct stat there, here;
    if (lstat(j->to, &there) != 0) return errno == ENOENT ? (rename(from, j->to) == 0 ? 0 : errno) : errno;
    if (lstat(from, &here) != 0) return errno;
    if (!S_ISDIR(there.st_mode) && !S_ISDIR(here.st_mode)) return rename(from, j->to) == 0 ? 0 : errno;
    SlFsPath aside = {0};
    int code = EEXIST;
    for (int tries = 0; tries < 100 && code == EEXIST; tries++) {
        sl_fs_hidden(j, &aside, "old");
        code = sl_fs_rename_new(j->to, aside.text);
    }
    if (code) {
        free(aside.text);
        return code;
    }
    if (rename(from, j->to) != 0) {
        code = errno;
        (void)rename(aside.text, j->to);
        free(aside.text);
        return code;
    }
    j->aside = aside.text;
    sl_fs_walk_begin(&j->walk, j->aside, false);
    return 0;
}

/* The checks a copy or a move makes first: that there's something to copy, that `to` is free or may be replaced, and isn't `from` or inside it. */
static bool sl_fs_copy_checks(SlFsJob *j) {
    struct stat from, to;
    if (lstat(j->path, &from) != 0) {
        sl_fs_fail(j, sl_fs_what(j, false), j->path, errno);
        return false;
    }
    if (!*j->to) {
        sl_fs_fail(j, sl_fs_what(j, true), j->to, ENOENT);
        return false;
    }
    if (lstat(j->to, &to) == 0) {
        if (to.st_dev == from.st_dev && to.st_ino == from.st_ino) {
            sl_fs_fail_why(j, sl_fs_what(j, false), j->path, "it's the same file as where it's going");
            return false;
        }
        if (!j->replace) {
            sl_fs_fail(j, sl_fs_what(j, true), j->to, EEXIST);
            return false;
        }
    } else if (errno != ENOENT) {
        sl_fs_fail(j, sl_fs_what(j, true), j->to, errno);
        return false;
    }
    char *last = sl_fs_last_name(j->to);
    size_t end = strlen(j->to);
    while (end > 1 && j->to[end - 1] == '/') end--;
    while (end > 0 && j->to[end - 1] != '/') end--;
    while (end > 1 && j->to[end - 1] == '/') end--;
    j->to_dir = end == 0 ? sl_fs_copy_text(".") : strndup(j->to, end);
    if (!j->to_dir) abort();
    j->to_base = last;
    if (S_ISDIR(from.st_mode)) {
        char *inside = realpath(j->to_dir, NULL), *real = realpath(j->path, NULL);
        const size_t n = real ? strlen(real) : 0;
        const bool into = inside && real && strncmp(inside, real, n) == 0 && (inside[n] == 0 || inside[n] == '/' || n == 1);
        free(inside);
        free(real);
        if (into) {
            sl_fs_fail_why(j, sl_fs_what(j, false), j->path, "a directory can't go inside itself");
            return false;
        }
    }
    return true;
}

static void sl_fs_add_item(SlFsJob *j, const char *rel, const struct stat *info) {
    if (j->item_count == j->item_cap) {
        j->item_cap = j->item_cap ? j->item_cap * 2 : 64;
        j->items = realloc(j->items, j->item_cap * sizeof *j->items);
        if (!j->items) abort();
    }
    j->items[j->item_count++] = (SlFsItem){sl_fs_copy_text(rel), info->st_mode, info->st_rdev, (int64_t)info->st_size, info->st_atim, info->st_mtim};
    if (S_ISREG(info->st_mode)) j->total_bytes += (int64_t)info->st_size;
}

/* Finds everything there is to copy, before any of it is, so a copy knows how much it has to do. */
static bool sl_fs_scan_some(SlFsJob *j, int64_t until) {
    SlFsWalk *w = &j->walk;
    if (!w->started) {
        sl_fs_walk_begin(w, j->path, false);
        w->started = true;
        struct stat info;
        if (lstat(j->path, &info) != 0) {
            sl_fs_fail(j, sl_fs_what(j, false), j->path, errno);
            return true;
        }
        sl_fs_add_item(j, "", &info);
        if (!S_ISDIR(info.st_mode)) return true;
        if (!sl_fs_walk_push(w, AT_FDCWD, j->path)) {
            sl_fs_fail(j, sl_fs_what(j, false), j->path, errno);
            return true;
        }
        j->rel_at = w->frames[0].names;
    }
    while (w->depth > 0) {
        if (sl_fs_spent(j, until)) return false;
        DIR *dir = w->frames[w->depth - 1].dir;
        struct dirent *entry = sl_fs_walk_next(w);
        if (!entry) {
            if (errno) {
                sl_fs_fail(j, sl_fs_what(j, false), w->path.text, errno);
                return true;
            }
            continue;
        }
        struct stat info;
        if (fstatat(dirfd(dir), entry->d_name, &info, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno == ENOENT) continue; /* gone since it was listed */
            sl_fs_fail(j, sl_fs_what(j, false), w->path.text, errno);
            return true;
        }
        sl_fs_add_item(j, w->path.text + j->rel_at, &info);
        if (S_ISDIR(info.st_mode) && !sl_fs_walk_push(w, dirfd(dir), entry->d_name)) {
            sl_fs_fail(j, sl_fs_what(j, false), w->path.text, errno);
            return true;
        }
    }
    return true;
}

/* A regular file to read, without waiting on a FIFO or following a link that's taken its place since it was looked at. */
static int sl_fs_open_regular(const char *path) {
    const int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat info;
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode)) return fd;
    close(fd);
    errno = EINVAL;
    return -1;
}

/* Makes `item` at `dst`: a directory to fill in, a file opened to copy into, a link to `target`, or a FIFO, socket or device. Each is only the copy's own until
 * it's finished, and a directory gets its mode and times once what's in it has been made. 0 or why not. */
static int sl_fs_make(SlFsJob *j, const SlFsItem *item, const char *target, const char *dst) {
    const struct timespec times[2] = {item->atime, item->mtime};
    switch (item->mode & S_IFMT) {
    case S_IFDIR: return mkdir(dst, 0700) == 0 ? 0 : errno;
    case S_IFREG:
        j->to_fd = open(dst, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        return j->to_fd >= 0 ? 0 : errno;
    case S_IFLNK:
        if (symlink(target, dst) != 0) return errno;
        (void)utimensat(AT_FDCWD, dst, times, AT_SYMLINK_NOFOLLOW);
        return 0;
    default:
#ifdef __wasi__
        return ENOTSUP; /* WASI has no FIFOs or devices to make */
#else
        if (S_ISFIFO(item->mode) ? mkfifo(dst, 0600) != 0 : mknod(dst, (item->mode & S_IFMT) | 0600, item->device) != 0) return errno;
        (void)chmod(dst, item->mode & 07777);
        (void)utimensat(AT_FDCWD, dst, times, 0);
        return 0;
#endif
    }
}


/* Where `rel` will be once the copy has its name, for saying what went wrong there. */
static const char *sl_fs_shown_to(SlFsJob *j, const char *rel) {
    sl_fs_join(&j->dst, j->to, rel);
    return j->dst.text;
}

/* Copies as much of the file as there's time for: true once it's all there, and false to be come back to, or with the job failed. copy_file_range lets the
 * kernel do it, sharing the blocks on a file system that can, such as Btrfs and XFS, or copying on the server for NFS. */
static bool sl_fs_copy_data(SlFsJob *j, const SlFsItem *item, int64_t until) {
    for (;;) {
        ssize_t n = 0;
        bool their_side = false; /* the failure was writing, not reading */
#if defined(__linux__) && defined(SYS_copy_file_range)
        if (!j->plain) {
            int64_t in = j->offset, out = j->offset;
            n = (ssize_t)syscall(SYS_copy_file_range, j->from_fd, &in, j->to_fd, &out, SL_FS_CHUNK, 0);
            if (n < 0 && errno == EINTR) continue;
            /* Not every pair of file systems can, and some say a file is empty when it isn't, so only reading it says for certain. */
            if ((n < 0 && (errno == EXDEV || errno == EINVAL || errno == ENOSYS || errno == EOPNOTSUPP || errno == EBADF || errno == EPERM || errno == ETXTBSY)) || (n == 0 && j->offset == 0)) {
                j->plain = true;
                continue;
            }
            their_side = n < 0 && (errno == ENOSPC || errno == EDQUOT || errno == EFBIG || errno == EROFS);
        } else
#endif
        {
            if (!j->buffer && !(j->buffer = malloc(SL_FS_BUFFER))) abort();
            n = pread(j->from_fd, j->buffer, SL_FS_BUFFER, (off_t)j->offset);
            if (n < 0 && errno == EINTR) continue;
            for (ssize_t done = 0; n > 0 && done < n;) {
                const ssize_t wrote = pwrite(j->to_fd, j->buffer + done, (size_t)(n - done), (off_t)(j->offset + done));
                if (wrote > 0) done += wrote;
                else if (wrote == 0 || errno != EINTR) {
                    if (wrote == 0) errno = EIO;
                    n = -1;
                    their_side = true;
                }
            }
        }
        if (n < 0) {
            const int code = errno;
            if (their_side) sl_fs_fail(j, sl_fs_what(j, true), sl_fs_shown_to(j, item->rel), code);
            else sl_fs_fail(j, sl_fs_what(j, false), j->src.text, code);
            return false;
        }
        if (n == 0) return true;
        j->offset += n;
        j->bytes += n;
        j->step_bytes += n;
        if (sl_fs_spent(j, until)) return false;
    }
}

static void sl_fs_close_files(SlFsJob *j) {
    if (j->from_fd >= 0) close(j->from_fd);
    if (j->to_fd >= 0) close(j->to_fd);
    j->from_fd = j->to_fd = -1;
}

/* Copies what was found, in the order it was, so each directory is made before what's in it. */
static bool sl_fs_copy_some(SlFsJob *j, int64_t until) {
    while (j->at < j->item_count) {
        if (sl_fs_spent(j, until)) return false;
        SlFsItem *item = &j->items[j->at];
        sl_fs_join(&j->src, j->path, item->rel);
        if (j->to_fd < 0) {
            char *target = NULL;
            if (S_ISREG(item->mode) && (j->from_fd = sl_fs_open_regular(j->src.text)) < 0) {
                sl_fs_fail(j, sl_fs_what(j, false), j->src.text, errno);
                return true;
            }
            if (S_ISLNK(item->mode) && !(target = sl_fs_read_link(AT_FDCWD, j->src.text, item->size))) {
                sl_fs_fail(j, sl_fs_what(j, false), j->src.text, errno);
                return true;
            }
            int code = EEXIST;
            if (j->at > 0) {
                sl_fs_join(&j->dst, j->temp, item->rel);
                code = sl_fs_make(j, item, target, j->dst.text);
            } else {
                for (int tries = 0; tries < 100 && code == EEXIST; tries++) {
                    sl_fs_hidden(j, &j->dst, "partial");
                    code = sl_fs_make(j, item, target, j->dst.text);
                }
                if (!code) j->temp = sl_fs_copy_text(j->dst.text);
            }
            free(target);
            if (code) {
                sl_fs_fail(j, sl_fs_what(j, true), sl_fs_shown_to(j, item->rel), code);
                return true;
            }
            j->offset = 0;
            j->plain = false;
            if (!S_ISREG(item->mode)) {
                j->at++;
                j->items_done++;
                continue;
            }
        }
        if (!sl_fs_copy_data(j, item, until)) return j->error != NULL;
        /* A file system that has no modes or times, as FAT doesn't, still gets the file. */
        const struct timespec times[2] = {item->atime, item->mtime};
        (void)fchmod(j->to_fd, item->mode & 07777);
        (void)futimens(j->to_fd, times);
        const int closed = close(j->to_fd) == 0 ? 0 : errno;
        j->to_fd = -1;
        sl_fs_close_files(j);
        if (closed) {
            sl_fs_fail(j, sl_fs_what(j, true), sl_fs_shown_to(j, item->rel), closed);
            return true;
        }
        j->at++;
        j->items_done++;
    }
    return true;
}

/* Each directory's mode and times, deepest first, now that nothing more will be made in it. */
static bool sl_fs_settle_some(SlFsJob *j, int64_t until) {
    while (j->settle > 0) {
        if (sl_fs_spent(j, until)) return false;
        const SlFsItem *item = &j->items[--j->settle];
        if (!S_ISDIR(item->mode)) continue;
        const struct timespec times[2] = {item->atime, item->mtime};
        sl_fs_join(&j->dst, j->temp, item->rel);
        (void)chmod(j->dst.text, item->mode & 07777);
        (void)utimensat(AT_FDCWD, j->dst.text, times, 0);
    }
    return true;
}

/* What's left of a copy that's stopping is removed: its hidden copy, or if it's replaced something already, what it replaced. Once it's placed, a move that
 * stops leaves both. */
static void sl_fs_stop(SlFsJob *j) {
    switch (j->stage) {
    case SL_FS_START: j->stage = SL_FS_DONE; break;
    case SL_FS_SCAN:
    case SL_FS_COPY:
    case SL_FS_SETTLE:
    case SL_FS_PLACE:
        sl_fs_close_files(j);
        if (j->temp) {
            sl_fs_walk_begin(&j->walk, j->temp, true);
            j->stage = SL_FS_UNDO;
        } else {
            sl_fs_walk_close(&j->walk);
            j->stage = SL_FS_DONE;
        }
        break;
    case SL_FS_CLEAR: break;
    case SL_FS_SOURCE: sl_fs_walk_close(&j->walk); j->stage = SL_FS_DONE; break;
    case SL_FS_UNDO:
    case SL_FS_DONE: break;
    }
}

/* A copy or a move, stage by stage, until it's done or its time is up. */
static void sl_fs_copy_work(SlFsJob *j, int64_t until) {
    while (j->stage != SL_FS_DONE) {
        switch (j->stage) {
        case SL_FS_START:
            if (!sl_fs_copy_checks(j)) break;
            j->stage = SL_FS_SCAN;
            j->copying = true;
            if (j->kind == SL_FS_JOB_MOVE) {
                /* Where it can, a move is a rename, in one step, and only across file systems does it copy. */
                const int code = sl_fs_place(j, j->path);
                j->copying = code == EXDEV;
                if (code && code != EXDEV) sl_fs_fail(j, sl_fs_what(j, code == EEXIST || code == ENOTEMPTY), code == EEXIST || code == ENOTEMPTY ? j->to : j->path, code);
                else if (!code) j->stage = j->aside ? SL_FS_CLEAR : SL_FS_DONE;
            }
            break;
        case SL_FS_SCAN:
            if (!sl_fs_scan_some(j, until)) return;
            sl_fs_walk_close(&j->walk);
            j->stage = SL_FS_COPY;
            break;
        case SL_FS_COPY:
            if (!sl_fs_copy_some(j, until)) return;
            j->settle = j->item_count;
            j->stage = SL_FS_SETTLE;
            break;
        case SL_FS_SETTLE:
            if (!sl_fs_settle_some(j, until)) return;
            j->stage = SL_FS_PLACE;
            break;
        case SL_FS_PLACE: {
            const int code = sl_fs_place(j, j->temp);
            if (code) {
                sl_fs_fail(j, sl_fs_what(j, true), j->to, code);
                break;
            }
            free(j->temp);
            j->temp = NULL;
            j->stage = SL_FS_CLEAR;
            break;
        }
        case SL_FS_CLEAR:
            if (j->aside) {
                if (!sl_fs_remove_some(j, &j->walk, until)) return;
                if (j->failures) {
                    char what[1100];
                    snprintf(what, sizeof what, "can't remove all of what was at %.1024s, which is now at", j->to);
                    sl_fs_removal_failed(j, what, j->aside);
                }
                free(j->aside);
                j->aside = NULL;
            }
            j->stage = j->kind == SL_FS_JOB_MOVE && j->copying && !j->stopping && !j->error ? SL_FS_SOURCE : SL_FS_DONE;
            if (j->stage == SL_FS_SOURCE) sl_fs_walk_begin(&j->walk, j->path, false);
            break;
        case SL_FS_SOURCE:
            if (!sl_fs_remove_some(j, &j->walk, until)) return;
            if (j->failures) {
                char what[1100];
                snprintf(what, sizeof what, "copied to %.1024s, but can't remove all of", j->to);
                sl_fs_removal_failed(j, what, j->path);
            }
            j->stage = SL_FS_DONE;
            break;
        case SL_FS_UNDO:
            if (!sl_fs_remove_some(j, &j->walk, until)) return;
            free(j->temp);
            j->temp = NULL;
            j->stage = SL_FS_DONE;
            break;
        case SL_FS_DONE: return;
        }
        if (j->error && j->stage <= SL_FS_PLACE) sl_fs_stop(j);
        if (sl_fs_spent(j, until)) return;
    }
}

static void sl_fs_job_work(SlFsJob *j, int64_t until) {
    if (j->kind >= SL_FS_JOB_COPY) {
        sl_fs_copy_work(j, until);
        return;
    }
    switch (j->kind) {
    case SL_FS_JOB_INFO: {
        j->entries = calloc(1, sizeof *j->entries);
        if (!j->entries) abort();
        j->entries[0].name = sl_fs_last_name(j->path);
        const int code = sl_fs_entry_at(AT_FDCWD, j->path, &j->entries[0]);
        if (code) sl_fs_fail(j, "can't look at", j->path, code);
        j->count = 1; /* so that what it has is freed, and it's only read without an error */
        break;
    }
    case SL_FS_JOB_LIST: sl_fs_list(j); break;
    case SL_FS_JOB_SPACE: {
        struct statvfs info;
        if (statvfs(j->path, &info) != 0) {
            sl_fs_fail(j, "can't look at", j->path, errno);
            break;
        }
        j->bytes = (int64_t)info.f_bavail * (int64_t)info.f_frsize;
        j->total_bytes = (int64_t)info.f_blocks * (int64_t)info.f_frsize;
        /* What's taken is all of it less what's free to anyone, root's share too, as `df` says it. */
        j->used_bytes = (int64_t)(info.f_blocks - info.f_bfree) * (int64_t)info.f_frsize;
        break;
    }
    case SL_FS_JOB_MODE:
        if (j->number < 0 || j->number > 07777 || chmod(j->path, (mode_t)j->number) != 0) sl_fs_fail(j, "can't change the mode of", j->path, j->number < 0 || j->number > 07777 ? EINVAL : errno);
        break;
    case SL_FS_JOB_REMOVE:
        if (j->stage == SL_FS_START) {
            const char *why = sl_fs_refusal(j->path);
            struct stat info;
            if (why && *j->path) sl_fs_fail_why(j, "can't remove", j->path, why);
            else if (why) j->error = sl_fs_copy_text("can't remove an empty path");
            /* What isn't there, or is one thing that can't go, is reported as any other call would report it. */
            else if (lstat(j->path, &info) != 0 || (!S_ISDIR(info.st_mode) && unlink(j->path) != 0)) sl_fs_fail(j, "can't remove", j->path, errno);
            if (j->error || !S_ISDIR(info.st_mode)) break;
            sl_fs_walk_begin(&j->walk, j->path, false);
            j->stage = SL_FS_SOURCE;
        }
        if (!sl_fs_remove_some(j, &j->walk, until)) return;
        sl_fs_removal_failed(j, "can't remove all of", j->path);
        break;
    }
    j->stage = SL_FS_DONE;
}

static void sl_fs_job_step(void *arg) {
    SlFsJob *j = arg;
    j->step_bytes = j->step_ops = 0;
    sl_fs_job_work(j, sl_fs_now() + SL_FS_STEP_NS);
}

/* A path with a NUL in it is refused, as C would stop at it. */
SlFsJob *sl_fs_job_new(int64_t kind, SlString *path, SlString *to, int64_t number, bool replace) {
    SL_TEST_READS(path);
    SlFsJob *j = calloc(1, sizeof *j);
    if (!j) abort();
    j->kind = (int)kind;
    j->path = sl_fs_copy_text(path->bytes);
    j->to = sl_fs_copy_text(to->bytes);
    j->number = number;
    j->replace = replace;
    j->from_fd = j->to_fd = -1;
    if (sl_has_nul(path) || sl_has_nul(to)) {
        sl_fs_fail(j, sl_fs_what(j, !sl_has_nul(path)), sl_has_nul(path) ? j->path : j->to, EINVAL);
        j->stage = SL_FS_DONE;
    }
    return j;
}

/* Whether it's between two steps, where a task gives way. */
bool sl_fs_job_begun(SlFsJob *j) { return j->begun && j->stage != SL_FS_DONE; }

/* One step, on the pool in a program with tasks, and whether there's more. */
bool sl_fs_job_run(SlFsJob *j, SlBlocking on) {
    j->begun = true;
    if (j->stage != SL_FS_DONE) sl_fs_run(on, sl_fs_job_step, j);
    return j->stage != SL_FS_DONE;
}

void sl_fs_job_undo(SlFsJob *j) {
    j->stopping = true;
    sl_fs_stop(j);
}

void sl_fs_job_free(SlFsJob *j) {
    sl_fs_job_undo(j);
    while (j->kind >= SL_FS_JOB_COPY && j->stage != SL_FS_DONE) sl_fs_job_work(j, INT64_MAX);
    sl_fs_close_files(j);
    sl_fs_walk_close(&j->walk);
    for (size_t i = 0; i < j->count; i++) sl_fs_entry_free(&j->entries[i]);
    for (size_t i = 0; i < j->item_count; i++) free(j->items[i].rel);
    free(j->entries);
    free(j->items);
    free(j->walk.frames);
    free(j->walk.path.text);
    free(j->src.text);
    free(j->dst.text);
    free(j->failed.text);
    free(j->buffer);
    free(j->path);
    free(j->to);
    free(j->to_dir);
    free(j->to_base);
    free(j->temp);
    free(j->aside);
    free(j->error);
    free(j);
}

SlString *sl_fs_job_error(SlFsJob *j) { return j->error ? sl_string_copy_valid(j->error, (int64_t)strlen(j->error)) : NULL; }
int64_t sl_fs_job_count(SlFsJob *j) { return (int64_t)j->count; }
SlString *sl_fs_job_name(SlFsJob *j, int64_t at) { return sl_string_copy_valid(j->entries[at].name, (int64_t)strlen(j->entries[at].name)); }
int64_t sl_fs_job_kind(SlFsJob *j, int64_t at) { return j->entries[at].kind; }
int64_t sl_fs_job_target_kind(SlFsJob *j, int64_t at) { return j->entries[at].target_kind; }
int64_t sl_fs_job_size(SlFsJob *j, int64_t at) { return j->entries[at].size; }
int64_t sl_fs_job_mtime(SlFsJob *j, int64_t at) { return j->entries[at].mtime; }
int64_t sl_fs_job_mode(SlFsJob *j, int64_t at) { return j->entries[at].mode; }
int64_t sl_fs_job_allocated(SlFsJob *j, int64_t at) { return j->entries[at].allocated; }
int64_t sl_fs_job_device(SlFsJob *j, int64_t at) { return j->entries[at].device; }
int64_t sl_fs_job_inode(SlFsJob *j, int64_t at) { return j->entries[at].inode; }
int64_t sl_fs_job_links(SlFsJob *j, int64_t at) { return j->entries[at].links; }
SlString *sl_fs_job_target(SlFsJob *j, int64_t at) {
    const char *target = j->entries[at].target;
    return target ? sl_string_copy_valid(target, (int64_t)strlen(target)) : NULL;
}
int64_t sl_fs_job_bytes(SlFsJob *j) { return j->bytes; }
/* A file that grew while it was copied makes more than was counted. */
int64_t sl_fs_job_total_bytes(SlFsJob *j) { return j->total_bytes > j->bytes ? j->total_bytes : j->bytes; }
int64_t sl_fs_job_used_bytes(SlFsJob *j) { return j->used_bytes; }
int64_t sl_fs_job_items(SlFsJob *j) { return (int64_t)j->items_done; }
int64_t sl_fs_job_total_items(SlFsJob *j) { return (int64_t)j->item_count; }
bool sl_fs_job_counting(SlFsJob *j) { return j->stage <= SL_FS_SCAN; }
/* Whether there's progress to say: a copy's, while it's going and once it's done, and not a move that was a rename, or one that's stopping. */
bool sl_fs_job_reports(SlFsJob *j) { return j->copying && !j->error && !j->stopping && j->stage != SL_FS_UNDO; }

void (*sl_before_quick_exit)(void);
void (*sl_flushing_signal_handler)(int);
bool (*sl_signal_passer)(int sig, void (*next)(int), bool always);
void (*sl_terminal_lend)(bool lend);

bool sl_colors_for(int fd) {
    const char *force = getenv("FORCE_COLOR");
    if (force && *force) return strcmp(force, "0") != 0 && strcmp(force, "false") != 0;
    const char *none = getenv("NO_COLOR"), *term = getenv("TERM");
    if ((none && *none) || (term && !strcmp(term, "dumb"))) return false;
    return isatty(fd);
}

static pthread_mutex_t sl_zone_mutex = PTHREAD_MUTEX_INITIALIZER;
void sl_zone_lock(void) { pthread_mutex_lock(&sl_zone_mutex); }
void sl_zone_unlock(void) { pthread_mutex_unlock(&sl_zone_mutex); }

void sl_zone_read(void) {
    if (!sl_test_reads) return;
    static char told[4096];
    char path[4096];
    const char *tz = getenv("TZ");
    int n;
    if (!tz) {
        n = snprintf(path, sizeof path, "/etc/localtime");
    } else {
        if (*tz == ':') tz++;
        if (!*tz) return; /* UTC, which is no file */
        const char *dir = getenv("TZDIR");
        n = *tz == '/' ? snprintf(path, sizeof path, "%s", tz) : snprintf(path, sizeof path, "%s/%s", dir && *dir ? dir : "/usr/share/zoneinfo", tz);
    }
    if (n < 0) return;
    /* Too long to have been cut short here, and too long for the hook, which says it couldn't note it. */
    if ((size_t)n >= sizeof path) n = 4001;
    if (strcmp(path, told) == 0) return;
    memcpy(told, path, strlen(path) + 1);
    sl_test_reads(path, n);
}

_Noreturn void sl_exit(int64_t code) {
    fflush(stdout);
    exit((int)code);
}

void sl_stdout_write(SlString *text) {
    fwrite(text->bytes, 1, (size_t)text->len, stdout);
    if (sl_worker_thread) sl_worker_printed = true;
    sl_release(text);
}

void sl_stdout_flush(void) { fflush(stdout); }

void sl_stderr_write(SlString *text, bool newline) {
    flockfile(stderr);
    fwrite(text->bytes, 1, (size_t)text->len, stderr);
    if (newline) fputc('\n', stderr);
    funlockfile(stderr);
    sl_release(text);
}

/* stdin is read here, not through stdio, so it's known what's been read already, and a program with tasks waits for the rest without holding its thread. What's
 * between `at` and `len` hasn't been given to anyone yet. */
static struct {
    char *bytes;
    size_t at, len, cap;
    bool ended;
    bool reading; /* a task is waiting in `on`, which reads into `bytes` */
    int error;
} sl_in;

/* Reads some more, and is false at the end of the input, or if `on` said the task was stopped while it waited. */
static bool sl_stdin_more(SlStdinRead on) {
    for (;;) {
        if (sl_in.ended) return false;
        /* Making room would move what that task's read is going into. */
        if (sl_in.reading) sl_panic("stdin", "two tasks are reading stdin at once: have one read it, and send what it reads to the others");
        if (sl_in.at > 0) {
            memmove(sl_in.bytes, sl_in.bytes + sl_in.at, sl_in.len - sl_in.at);
            sl_in.len -= sl_in.at;
            sl_in.at = 0;
        }
        if (sl_in.cap - sl_in.len < 65536) {
            sl_in.cap = sl_in.cap * 2 + 65536;
            sl_in.bytes = realloc(sl_in.bytes, sl_in.cap);
            if (!sl_in.bytes) abort();
        }
        sl_in.reading = on != NULL;
        const ssize_t got = on ? (ssize_t)on(sl_in.bytes + sl_in.len, sl_in.cap - sl_in.len) : read(STDIN_FILENO, sl_in.bytes + sl_in.len, sl_in.cap - sl_in.len);
        sl_in.reading = false;
        if (got == -2) return false;
        if (got > 0) {
            sl_in.len += (size_t)got;
            return true;
        }
        if (got < 0 && (errno == EINTR || (errno == EAGAIN && on))) continue;
        sl_in.ended = true;
        sl_in.error = got < 0 ? errno : 0;
        return false;
    }
}

SlString *sl_stdin_line(SlStdinRead on) {
    fflush(stdout);
    size_t looked = 0; /* how much of what's waiting has no line break */
    for (;;) {
        const char *from = sl_in.bytes ? sl_in.bytes + sl_in.at : "";
        const size_t waiting = sl_in.len - sl_in.at;
        const char *end = waiting > looked ? memchr(from + looked, '\n', waiting - looked) : NULL;
        if (end || (sl_in.ended && waiting > 0)) {
            const size_t length = end ? (size_t)(end - from) : waiting;
            sl_in.at += length + (end ? 1 : 0);
            return sl_string_copy_valid(from, (int64_t)length);
        }
        looked = waiting;
        if (!sl_stdin_more(on)) {
            if (sl_in.ended && sl_in.len > sl_in.at) continue;
            return NULL;
        }
    }
}

int (*sl_stdin_wait_hook)(int64_t ns);
SlStdinRead sl_stdin_read_hook;

int64_t sl_stdin_byte(int64_t wait_ns) {
    for (;;) {
        if (sl_in.at < sl_in.len) return (uint8_t)sl_in.bytes[sl_in.at++];
        if (sl_in.ended) return -1;
        if (wait_ns >= 0 && sl_stdin_wait_hook) {
            const int waited = sl_stdin_wait_hook(wait_ns);
            if (waited) return waited == 1 ? -2 : -1;
        } else if (wait_ns >= 0) {
#ifndef __wasi__
            struct pollfd in = {.fd = STDIN_FILENO, .events = POLLIN};
            const int ready = poll(&in, 1, (int)(wait_ns / 1000000));
            if (ready == 0 || (ready < 0 && errno == EINTR)) return -2;
#endif
        }
        if (!sl_stdin_more(sl_stdin_read_hook) && sl_in.at == sl_in.len) return -1;
    }
}

SlFileResult sl_stdin_all(bool want_text, SlStdinRead on) {
    fflush(stdout);
    while (sl_stdin_more(on)) {}
    SlFileResult out = {0};
    const char *from = sl_in.bytes ? sl_in.bytes + sl_in.at : "";
    const int64_t waiting = (int64_t)(sl_in.len - sl_in.at);
    const char *why = NULL;
    if (!sl_in.ended) {
        why = "it was stopped";
    } else if (sl_in.error) {
        why = strerror(sl_in.error);
    } else if (want_text && !sl_utf8_valid(from, waiting)) {
        why = "stdin isn't valid UTF-8 text, so read it with `stdin.readBytes`";
    }
    if (why) {
        out.error = sl_string_copy(why, (int64_t)strlen(why));
    } else {
        out.text = sl_string_copy(from, waiting);
    }
    if (sl_in.ended) sl_in.at = sl_in.len;
    return out;
}

SlString *sl_env_get(SlString *name) {
    const char *value = !sl_has_nul(name) ? getenv(name->bytes) : NULL;
    sl_release(name);
    return value ? sl_string_copy_valid(value, (int64_t)strlen(value)) : NULL;
}

int sl_read_small(const char *path, char *into, size_t room) {
    const int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    const ssize_t got = read(fd, into, room - 1);
    close(fd);
    if (got < 0) return -1;
    into[got] = 0;
    return (int)got;
}

#ifdef __linux__
/* The smallest quota on this process's cgroup or any above it, in whole CPUs and rounded up, or 0 for none. A container that's allowed two CPUs on a machine with
 * 64 would otherwise start 64 threads, and be throttled for it. */
static int sl_cgroup_cpus(void) {
    char text[4096], own[4096], path[4200];
    if (sl_read_small("/proc/self/cgroup", text, sizeof text) < 0) return 0;
    char *line = strstr(text, "0::");
    if (!line || (line != text && line[-1] != '\n')) return 0;
    line += 3;
    size_t length = strcspn(line, "\n");
    if (length >= sizeof own) return 0;
    memcpy(own, line, length);
    own[length] = 0;
    int least = 0;
    for (;;) {
        snprintf(path, sizeof path, "/sys/fs/cgroup%s/cpu.max", strcmp(own, "/") == 0 ? "" : own);
        if (sl_read_small(path, text, sizeof text) > 0 && strncmp(text, "max", 3) != 0) {
            char *after;
            const long long quota = strtoll(text, &after, 10);
            const long long period = strtoll(after, NULL, 10);
            if (quota > 0 && period > 0) {
                const int cpus = (int)((quota + period - 1) / period);
                if (least == 0 || cpus < least) least = cpus;
            }
        }
        char *slash = strrchr(own, '/');
        if (!slash || slash == own) break;
        *slash = 0;
    }
    return least;
}
#endif

/* The CPUs this process may use, and at least one: those it may run on, and no more than its cgroup's quota. Found once. */
int64_t sl_cpus(void) {
    static _Atomic int known;
    int cpus = atomic_load_explicit(&known, memory_order_relaxed);
    if (cpus) return cpus;
    long online = sysconf(_SC_NPROCESSORS_ONLN);
    cpus = online > 0 ? (int)online : 1;
#ifdef __linux__
    cpu_set_t allowed;
    if (sched_getaffinity(0, sizeof allowed, &allowed) == 0) cpus = CPU_COUNT(&allowed);
    const int quota = sl_cgroup_cpus();
    if (quota > 0 && quota < cpus) cpus = quota;
#endif
    if (cpus < 1) cpus = 1;
    atomic_store_explicit(&known, cpus, memory_order_relaxed);
    return cpus;
}

bool sl_json_spells(const SlJson *j) { return j->casing != 0; }

/* The hash a map turns to once a run in its index is too long: see SL_TABLE_BLOCK. With a hash anyone can work out, keys that all land in one place are found
 * offline, and each insert walks all of them before it: 100,000 in a 2 MB JSON object cost seconds of a core. A random start for FNV-1a isn't enough, as a
 * table takes a key's place from the low bits, and those depend only on the low bits of the start: 17 bits of key for a table of 100,000, few enough to
 * find by timing. SipHash is a function of the whole key, made for this: without the key, which keys collide is as hard to say as guessing it. Its 1-3
 * form, one round a word and three at the end, is enough here. Integers have it too: anything quicker that's linear in the key, as the usual
 * multiply-and-shift is, gives away the next collision with the first, and a record of two of them would collide wherever their fields do.
 * The 128 bits come from the system once, the first time a map turns to this hash, so a program whose maps never do never asks. In a simulated test
 * they're fixed, so a seed replays exactly; and a map's order is the order things went in, whichever hash it has. */
#define SL_ROTL(x, b) (((x) << (b)) | ((x) >> (64 - (b))))
#define SL_SIP_ROUND(v0, v1, v2, v3)                                                                                                                                 \
    do {                                                                                                                                                             \
        v0 += v1, v1 = SL_ROTL(v1, 13), v1 ^= v0, v0 = SL_ROTL(v0, 32);                                                                                              \
        v2 += v3, v3 = SL_ROTL(v3, 16), v3 ^= v2;                                                                                                                    \
        v0 += v3, v3 = SL_ROTL(v3, 21), v3 ^= v0;                                                                                                                    \
        v2 += v1, v1 = SL_ROTL(v1, 17), v1 ^= v2, v2 = SL_ROTL(v2, 32);                                                                                              \
    } while (0)

static uint64_t sl_map_start[4]; /* SipHash's four words once the key is in them */
static int sl_map_keyed;         /* 0, 1 while a thread makes the key, 2 once it's made */

__attribute__((cold, noinline)) static void sl_map_key_make(void) {
    int none = 0;
    if (__atomic_compare_exchange_n(&sl_map_keyed, &none, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_ACQUIRE)) {
        uint64_t k[2];
#ifdef SL_SIM
        k[0] = 1, k[1] = 2;
#else
        /* Only a system with no random source at all fails this. What's left to go on then is the time and where things are, which is better than nothing. */
        if (getentropy(k, sizeof k) != 0) {
            struct timespec now;
            clock_gettime(CLOCK_REALTIME, &now);
            k[0] = (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
            k[1] = (uint64_t)(uintptr_t)&now ^ ((uint64_t)getpid() << 32) ^ (uint64_t)(uintptr_t)&sl_map_keyed;
        }
#endif
        sl_map_start[0] = k[0] ^ 0x736f6d6570736575ull;
        sl_map_start[1] = k[1] ^ 0x646f72616e646f6dull;
        sl_map_start[2] = k[0] ^ 0x6c7967656e657261ull;
        sl_map_start[3] = k[1] ^ 0x7465646279746573ull;
        __atomic_store_n(&sl_map_keyed, 2, __ATOMIC_RELEASE);
        return;
    }
    while (__atomic_load_n(&sl_map_keyed, __ATOMIC_ACQUIRE) != 2) {
    } /* another thread is making it, which takes a system call's time */
}

static inline const uint64_t *sl_map_key(void) {
    if (SL_UNLIKELY(__atomic_load_n(&sl_map_keyed, __ATOMIC_ACQUIRE) != 2)) sl_map_key_make();
    return sl_map_start;
}

static inline uint64_t sl_map_word(const unsigned char *at) {
    uint64_t w;
    memcpy(&w, at, 8);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    w = __builtin_bswap64(w); /* SipHash reads its words little-end first */
#endif
    return w;
}

uint64_t sl_map_hash_bytes(const void *bytes, size_t len) {
    const uint64_t *k = sl_map_key();
    uint64_t v0 = k[0], v1 = k[1], v2 = k[2], v3 = k[3];
    const unsigned char *at = bytes, *whole = at + (len & ~(size_t)7);
    for (; at < whole; at += 8) {
        const uint64_t m = sl_map_word(at);
        v3 ^= m;
        SL_SIP_ROUND(v0, v1, v2, v3);
        v0 ^= m;
    }
    uint64_t last = (uint64_t)len << 56;
    switch (len & 7) {
    case 7: last |= (uint64_t)at[6] << 48; /* fallthrough */
    case 6: last |= (uint64_t)at[5] << 40; /* fallthrough */
    case 5: last |= (uint64_t)at[4] << 32; /* fallthrough */
    case 4: last |= (uint64_t)at[3] << 24; /* fallthrough */
    case 3: last |= (uint64_t)at[2] << 16; /* fallthrough */
    case 2: last |= (uint64_t)at[1] << 8; /* fallthrough */
    case 1: last |= (uint64_t)at[0];
    }
    v3 ^= last;
    SL_SIP_ROUND(v0, v1, v2, v3);
    v0 ^= last;
    v2 ^= 0xff;
    SL_SIP_ROUND(v0, v1, v2, v3);
    SL_SIP_ROUND(v0, v1, v2, v3);
    SL_SIP_ROUND(v0, v1, v2, v3);
    return v0 ^ v1 ^ v2 ^ v3;
}

/* What a keyed map places a key equal to nothing by, as NaN is: a different number each time, so such keys spread over its index instead of making one run
   that grows with each. Any place is right for a key no lookup can find. */
uint64_t sl_map_hash_unequal(void) {
    static uint64_t count;
    return sl_map_hash_int(__atomic_fetch_add(&count, 1, __ATOMIC_RELAXED));
}

/* The same as `sl_map_hash_bytes` of its 8 bytes, little-end first. */
uint64_t sl_map_hash_int(uint64_t x) {
    const uint64_t *k = sl_map_key();
    uint64_t v0 = k[0], v1 = k[1], v2 = k[2], v3 = k[3];
    const uint64_t last = (uint64_t)8 << 56;
    v3 ^= x;
    SL_SIP_ROUND(v0, v1, v2, v3);
    v0 ^= x;
    v3 ^= last;
    SL_SIP_ROUND(v0, v1, v2, v3);
    v0 ^= last;
    v2 ^= 0xff;
    SL_SIP_ROUND(v0, v1, v2, v3);
    SL_SIP_ROUND(v0, v1, v2, v3);
    SL_SIP_ROUND(v0, v1, v2, v3);
    return v0 ^ v1 ^ v2 ^ v3;
}

#ifdef SL_LAB_RELEASE
/*
 * The kit's release runtime, which a strict release build's writer inlines from. It inlines functions of about 30 instructions, and
 * those marked always_inline, and sl_alloc_more is more than twice that, so every allocation would be a call. These sl_alloc and
 * sl_alloc_more are the usual path, a block off its size's free list, which the writer inlines: with a constant size the clearing is a
 * few stores. For sl_alloc_more, another block, a refill or the chunk's,
 * is a call that gives the block, so the clearing and the header stay here, where LLVM sees what they write (a list's length, say) on
 * either path; sl_alloc doing the same made records19 2% slower, so it calls the plain one for that. The
 * kit compiles this file with -Dsl_alloc=sl_alloc_plain and -Dsl_alloc_more=sl_alloc_more_plain, so the runtime's own calls keep the
 * plain ones, and it's at the end, so no line moves.
 */
__attribute__((noinline)) SlObj *sl_new_block_called(size_t size) { return sl_new_block(size); }

/* sl_start_object without the count of objects made, which these make before they write to the object: the writer's parts see
 * sl_alloc_count as anyone's, so a store to it among or after the object's would keep LLVM from merging those and make it read the
 * object's fields again, where clang, seeing the whole runtime, knows they're what was just written. */
static inline void *sl_start_counted(SlObj *o, size_t size, void (*drop)(SlObj *)) {
    memset((char *)o + sizeof(SlObj), 0, size - sizeof(SlObj));
    o->rc = 1;
    o->flags = 0;
    o->drop = drop;
    return o;
}

#undef sl_alloc_more
void *sl_alloc_more(size_t size, size_t more, void (*drop)(SlObj *));
__attribute__((always_inline)) void *sl_alloc_more(size_t size, size_t more, void (*drop)(SlObj *)) {
    SL_COUNT_ONE(sl_alloc_count);
    size_t size_class = (size + more + 15) / 16;
    SlFreeBlock *block = size_class < SL_SIZE_CLASSES ? sl_free_lists[size_class] : NULL;
    SlObj *o;
    if (!SL_UNLIKELY(!block)) {
        sl_free_lists[size_class] = block->next;
        sl_free_counts[size_class]--;
        o = (SlObj *)block;
        o->size_class = (uint16_t)size_class;
    } else {
        o = sl_new_block_called(size + more);
    }
    return sl_start_counted(o, size, drop);
}

#undef sl_alloc
void *sl_alloc(size_t size, void (*drop)(SlObj *));
__attribute__((always_inline)) void *sl_alloc(size_t size, void (*drop)(SlObj *)) {
    size_t size_class = (size + 15) / 16;
    SlFreeBlock *block = size_class < SL_SIZE_CLASSES ? sl_free_lists[size_class] : NULL;
    if (SL_UNLIKELY(!block)) return sl_alloc_more_plain(size, 0, drop);
    SL_COUNT_ONE(sl_alloc_count);
    sl_free_lists[size_class] = block->next;
    sl_free_counts[size_class]--;
    SlObj *o = (SlObj *)block;
    o->size_class = (uint16_t)size_class;
    return sl_start_counted(o, size, drop);
}

/* sl_retain's other path, whose test for a literal or a singleton the writer inlines, with what another core has
 * left to a call. The kit compiles this file with -Dsl_retain_slow=sl_retain_plain_slow, for the runtime's own. sl_release_slow stays out of line. */
__attribute__((noinline)) void sl_retain_counted_slow(SlObj *o) {
    if (o->flags & SL_SHARED) {
        __atomic_add_fetch(&o->rc, 1, __ATOMIC_RELAXED);
    } else {
        o->rc++;
    }
}
#undef sl_retain_slow
void sl_retain_slow(SlObj *o);
__attribute__((always_inline)) void sl_retain_slow(SlObj *o) {
    /* Read again, not the value sl_retain tested, which would cost the usual path a separate load and test. */
    if (__atomic_load_n(&o->flags, __ATOMIC_RELAXED) & SL_IMMORTAL) return;
    sl_retain_counted_slow(o);
}

/* Text added to a builder, which is inlined, as interpolation and JSON writing do several times a value: what fits is copied
 * here, the writer inlining it, and only growing the buffer is a call. The kit compiles this file with -Dsl_b_bytes=sl_b_bytes_plain and
 * -Dsl_b_string=sl_b_string_plain, for the runtime's own. */
#undef sl_b_bytes
#undef sl_b_string
void sl_b_bytes(SlBuilder *b, const char *bytes, int64_t len);
void sl_b_string(SlBuilder *b, const SlString *s);
__attribute__((always_inline)) void sl_b_bytes(SlBuilder *b, const char *bytes, int64_t len) {
    if (SL_UNLIKELY(b->len + len + 1 > b->cap)) {
        sl_b_bytes_plain(b, bytes, len);
        return;
    }
    if (len > 0) sl_copy_bytes(b->bytes + b->len, bytes, (size_t)len);
    b->len += len;
}
__attribute__((always_inline)) void sl_b_string(SlBuilder *b, const SlString *s) { sl_b_bytes(b, s->bytes, s->len); }
#endif

#if defined(__aarch64__) && defined(__linux__)
/* Calls a C function that gives back a struct of two to four floats or doubles, which AAPCS64 puts in v0 to v3, a register each, and which a
 * strict build's IR has no result for. Everything the function takes is where C has it, on the stack too, so this has no frame: x8, which
 * such a function isn't given anything in, is the address of the function, two words to keep x19 and the return address in, and four for
 * what comes back. See floats_back in src/backend_lab_outside.odin, which reads the address below rather than naming the function: its
 * calls pass different things to it, and LLVM would make a call to a function it can see agree with it. */
void sl_call_floats(void);
__attribute__((naked)) void sl_call_floats(void) {
    __asm__("stp x19, x30, [x8, #8]\n"
            "mov x19, x8\n"
            "ldr x9, [x8]\n"
            "blr x9\n"
            "stp d0, d1, [x19, #24]\n"
            "stp d2, d3, [x19, #40]\n"
            "ldp x19, x30, [x19, #8]\n"
            "ret\n");
}
extern void (*sl_call_floats_at)(void);
void (*sl_call_floats_at)(void) = sl_call_floats;
#endif
