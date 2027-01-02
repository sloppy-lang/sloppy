/*
 * What generated code links against: reference counted objects, strings, and the checks the language promises.
 * Built at -O2 and linked into every program, including -O0 development builds.
 */
#ifndef SLOPPY_H
#define SLOPPY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* A program's C is compiled without `-w`, which would also silence the warnings its `extern` checks make errors with a `#pragma` of their own. So the
 * warnings are turned off here, for all that follows: the program's C, its `extern` headers, and a linked file that includes this. gcc has no one name for
 * them all, and what it still warns of is shown only if the build fails. Turning clang's off turns off what it makes an error by default too, which `-w`
 * didn't, so the ones C interop can meet are errors again: a call of a function no header declares, which would be taken to return an `int`, a number
 * where a pointer goes, a pointer to another type, and a `return` without a value. gcc 14 and clang 22 make all of them errors by default, and older
 * ones are held to that too. */
#ifdef __clang__
#pragma clang diagnostic ignored "-Weverything"
#pragma clang diagnostic error "-Wimplicit-function-declaration"
#pragma clang diagnostic error "-Wimplicit-int"
#pragma clang diagnostic error "-Wint-conversion"
#pragma clang diagnostic error "-Wincompatible-pointer-types"
#pragma clang diagnostic ignored "-Wincompatible-pointer-types-discards-qualifiers"
#if __has_warning("-Wreturn-mismatch")
#pragma clang diagnostic error "-Wreturn-mismatch"
#endif
#else
#pragma GCC diagnostic ignored "-Wattributes"
#pragma GCC diagnostic error "-Wimplicit-function-declaration"
#pragma GCC diagnostic error "-Wimplicit-int"
#pragma GCC diagnostic error "-Wint-conversion"
#pragma GCC diagnostic error "-Wincompatible-pointer-types"
#if __GNUC__ >= 14
#pragma GCC diagnostic error "-Wreturn-mismatch"
#endif
#endif

#define SL_UNLIKELY(x) __builtin_expect(!!(x), 0)

/* GCC at -O2 often leaves these byte loops at one load per back edge.
 * Two helps short runs as well as long scans, with less code growth than four.
 * This is a scheduling hint: iterations can still return or panic separately. */
#if defined(__x86_64__) && defined(__OPTIMIZE__) && !defined(__OPTIMIZE_SIZE__) && defined(__GNUC__) && __GNUC__ >= 8 && !defined(__clang__)
#define SL_BYTE_LOOP _Pragma("GCC unroll 2")
#else
#define SL_BYTE_LOOP
#endif

/*
 * What the runtime relies on being true of its own state, checked in every build, release included. A panic is the program's mistake and unwinds. A failed invariant
 * is the runtime's mistake, or that of C linked with it, and the state it would unwind through is what's wrong. So it says where and what, and stops there rather than
 * somewhere later that looks innocent. Each costs a compare, a branch that's never taken and one string for its place and text, so it's only for what's that cheap to check.
 */
_Noreturn void sl_invariant_failed(const char *what) __attribute__((cold, noinline));
#ifndef __FILE_NAME__
#define __FILE_NAME__ __FILE__ /* older compilers only have the full path */
#endif
#define SL_TEXT_OF_(x) #x
#define SL_TEXT_OF(x) SL_TEXT_OF_(x)
/* The text is its own array, not a literal: a literal stays in the program even when the function that used it is left out, and hello world would carry `Weak`'s texts. */
#define SL_INVARIANT(condition) do { if (SL_UNLIKELY(!(condition))) { static const char sl_what[] __attribute__((aligned(1))) = __FILE_NAME__ ":" SL_TEXT_OF(__LINE__) ": " #condition; sl_invariant_failed(sl_what); } } while (0)

/*
 * SL_ASAN and SL_TSAN are defined in a build under AddressSanitizer or ThreadSanitizer, and everything else asks these. gcc says so with a macro, and clang with
 * `__has_feature`, which gcc only has from 14. An `#if` is read whole even where `defined(__has_feature)` is false, so asking both on one line is an error in an
 * older gcc: `__has_feature` is only ever asked in an `#if` of its own.
 */
#if defined(__SANITIZE_ADDRESS__)
#define SL_ASAN 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define SL_ASAN 1
#endif
#endif
#if defined(__SANITIZE_THREAD__)
#define SL_TSAN 1
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define SL_TSAN 1
#endif
#endif

/* The same, for checks that showed up in a timing and would otherwise have to go: only a `--sanitize` build, which the tests run under, checks these. */
#if defined(SL_ASAN) || defined(SL_TSAN)
#define SL_INVARIANT_SLOW(condition) SL_INVARIANT(condition)
#endif
#ifndef SL_INVARIANT_SLOW
#define SL_INVARIANT_SLOW(condition) ((void)0)
#endif

enum {
    SL_SHARED = 1,   /* other threads may hold it, so counts are atomic */
    SL_IMMORTAL = 2, /* a literal or a singleton: never counted, never freed */
    SL_WEAK = 16,    /* a `Weak` refers to it. 4 and 8 are the cycle collector's, while it runs */
    SL_WAITED_ON = 32, /* a channel no other thread has, with tasks waiting on it, which are counted if it goes to another core */
    SL_LEAF = 64,      /* an `Atom.leaf`'s cell: see `sl_atom_make_leaf` */
};

/* A word for a pointer that a program compiled from its IR reads and writes as 8 bytes, as it does on a 64-bit machine, where C on
   wasm32 has 4: the address in the low half and 0 above it. So SlBuilder, SlShowing and SlClosure have the same layout on both. */
#if UINTPTR_MAX == 0xffffffffu
#define SL_WORD_POINTER(declared, word) union { declared; uint64_t word; }
#else
#define SL_WORD_POINTER(declared, word) declared
#endif

typedef struct SlObj {
    union {
        struct {
            uint32_t rc;
            uint16_t flags;
            uint16_t size_class; /* which free list it goes back on, in units of 16 bytes, or 0 if it came from malloc */
        };
        uintptr_t next_dead; /* once rc is zero, this links the objects waiting to be freed */
    };
    void (*drop)(struct SlObj *);
} SlObj;

/*
 * A `string` or `Bytes` as a program has it, which C is given where the header of a `checked` block takes `SlString *`. There's a 0 after its `len` bytes, and
 * there can be others among them. A `string?` or a `Bytes?` is NULL for `None`.
 *
 * Given: it's lent for the call, and C mustn't change it. C that keeps it calls `sl_retain`, and `sl_release` once it's done with it.
 *
 * Returned: it's the program's to release. `sl_string_copy` makes a new one. `sl_string_take` makes one of a block from `malloc`, which then belongs to it, and
 * the 0 after the bytes has to be there already. A `string` has to be valid UTF-8, and nobody checks that of one that C returns: `sl_string_copy_valid` copies
 * any bytes, with U+FFFD in place of what isn't valid.
 *
 * All of this is for the thread that called C, and not for one that C starts or one of the blocking pool's, as nothing there can count the program's objects.
 */
typedef struct SlString {
    SlObj h;
    int64_t len;
    const char *bytes;
} SlString;

typedef uint8_t SlUnit; /* the value of `void`, so generics don't need special cases */

void sl_free(SlObj *o);
void *sl_alloc(size_t size, void (*drop)(SlObj *)); /* all zero, apart from the header */
void *sl_alloc_more(size_t size, size_t more, void (*drop)(SlObj *)); /* the same, with room after it that isn't cleared */
void *sl_buf_alloc(size_t bytes); /* a buffer an object owns: a malloc block that's cheaper to get */
void *sl_buf_grow(void *block, size_t bytes);
void sl_buf_free(void *block);

/* A short list's items sit right after it, in one allocation. The room for them is what a small object has left beside the list. */
#define SL_LIST_INSIDE 192
void *sl_list_grow(void *items, int64_t *cap, const void *inside, size_t item_size);
typedef enum SlSortKey { SL_SORT_INT, SL_SORT_FLOAT, SL_SORT_STRING } SlSortKey;
int64_t *sl_sort_order(void *keys, int64_t n, SlSortKey by);
bool sl_table_long(const int32_t *index, int64_t cap, uint64_t at);
bool sl_table_index(int32_t *index, int64_t cap, uint8_t *fill, bool keyed, const void *entries, int64_t used, size_t stride, size_t offset);

void sl_retain_slow(SlObj *o);
void sl_release_slow(SlObj *o);

static inline void sl_retain(void *p) {
    SlObj *o = p;
    if (!o) return;
    if (SL_UNLIKELY(o->flags)) {
        sl_retain_slow(o);
    } else {
        o->rc++;
    }
}

static inline void sl_release(void *p) {
    SlObj *o = p;
    if (!o) return;
    if (SL_UNLIKELY(o->flags)) {
        sl_release_slow(o);
    } else if (--o->rc == 0) {
        sl_free(o);
    }
}

/* Whether nothing else holds this, so it can be updated in place. Immortal objects never are. */
static inline bool sl_is_unique(void *p) {
    SlObj *o = p;
    return o->flags == 0 && o->rc == 1;
}

/*
 * Cycles. Only something that can change after it's made can close one: a `mutable` object, a captured `var`'s box, or an `Atom`'s cell (also a mutable object).
 * The compiler registers the live ones whose contents could lead back to them with `sl_cycle_root`, and trial deletion starts from those. The others, and every
 * type that can't reach one, are never visited. `trace` calls `visit` with each counted reference an object holds that could be on a cycle, and a label for
 * reports. A program with none of those has no table, and links none of this.
 */
typedef void (*SlVisit)(SlObj *child, const char *label);
typedef struct SlCycleType {
    void (*drop)(SlObj *);
    void (*trace)(SlObj *, SlVisit);
    const char *name;
    bool root; /* registered, with its place in the list of roots right after the header */
} SlCycleType;

/*
 * What can go to another core is marked, with everything it reaches, by a walk. `trace` tells it what an object holds, calling `sl_share_add` on each. `refuse`,
 * instead, names a type that's only safe on one thread. Only a program that runs something on another core has a table of these.
 */
typedef struct SlShareType {
    void (*drop)(SlObj *);
    void (*trace)(SlObj *);
    const char *refuse;
} SlShareType;
void sl_shares_use(const SlShareType *types, int count);
void sl_share_add(SlObj *o);
const SlShareType *sl_share_type(SlObj *o); /* what says what this holds, or NULL if it holds nothing counted */
/* What the walk has marked and is still to look inside, in order, on this thread. `sl_share_walked` empties it once it's done. */
typedef struct SlShareWork {
    SlObj **items;
    size_t len, cap;
} SlShareWork;
extern _Thread_local SlShareWork sl_share_work;
void sl_share_walked(void);
/* A top-level `let` worked out at start: once it's made, the same walk makes what it holds immortal, so reading it never counts, on any thread. What's marked
 * between these two calls becomes immortal. A panic while one is being made names it, through `sl_starting`. */
void sl_immortal_begin(void);
void sl_immortal_end(void);
extern const char *sl_starting;
void sl_threads_began(void); /* the first time a second thread is going to hold objects, so freed blocks start going where other threads can have them */
bool sl_threads_many(void); /* whether that's happened, for what can do without a lock until it has */
extern _Thread_local bool sl_worker_thread; /* one of the threads that work sent to another core runs on */
int64_t sl_task_core(void); /* `Task.core()`: 0 on the first thread, and from 1 on the workers */
extern _Thread_local bool sl_worker_printed; /* that worker has something in stdout's buffer to write out once it's idle */
/* For a library holding Sloppy objects that a task on another core could ask for. `sl_before_crossing` is called each time anything's about to go there, and
 * `sl_share_quietly` says whether `root` can too, marking it if so. They're pointers so a program that sends nothing anywhere doesn't link what they call. */
extern void (*sl_before_crossing)(void);
extern bool (*sl_share_quietly)(SlObj *root);
extern void (*sl_share_loudly)(SlObj *root); /* the same, and it's a panic if it can't */
void sl_counts_share(void); /* a thread that's going to hold objects says so, so its counts are in `sl_live_objects` */

void sl_atom_value_lock(void *cell);
void sl_atom_value_unlock(void *cell);
void sl_atom_write_begin(void *cell); /* an `update` or `set` on a shared `Atom`. It can start a panic, and then there's nothing to end */
void sl_atom_write_end(void *cell);
/* Makes this cell an `Atom.leaf`'s, whose lock `sl_atom_write_begin` takes from a set of its own, always last: nothing else shared can be changed while it's held.
 * Only a program that makes one links that set. */
void sl_atom_make_leaf(void *cell);

void sl_cycles_use(const SlCycleType *types, int count);
void sl_weak_slot_drop(SlObj *o);
void *sl_weak_new(SlObj *o); /* a slot that every `Weak` to `o` shares, counted, and lent `o` */
void *sl_weak_get(void *slot); /* what it refers to, retained, or NULL */
void *sl_cycle_root(void *o);
void sl_cycle_forget(SlObj *o);
/* Has `f` run soon, where it can wait for something. False if it can't. */
typedef bool SlRunElsewhere(void (*f)(void *), void *arg);
/* Nothing to run, and the scheduler or frame loop is about to wait: returns how long at most, in ms, or -1 for no limit. It can free things whose cleanup waits, so
 * a caller that can't wait itself says where to do that. */
int64_t sl_idle(SlRunElsewhere *elsewhere);
void sl_report_leaks(void); /* for SLOPPY_CHECK_LEAKS, when objects are still alive at the end */

/* An `extern` type that `drops`: a counted object around C's pointer. Its last release closes the pointer, unless dropping it by hand already did and left it NULL. */
typedef struct SlHandle {
    SlObj h;
    void *handle;
} SlHandle;

/* In a map or set entry, in place of its hash: the entry was removed, and walks over the entries skip it. A real hash has this bit cleared. */
#define SL_ENTRY_DEAD ((uint64_t)1 << 63)
/* A map counts the taken places in each SL_TABLE_BLOCK of its index. When a put fills one, or a rebuild finds one full, and the run of taken places through
   it is longer than SL_TABLE_RUN, the map takes its keys to have been chosen to collide and turns to its hash keyed for this run. A run with no full block
   in it is at most 126 long, and one with a single full block 190, so no lookup or put in a map with the hash every run shares walks further than that.
   With random hashes a map of 8 million has no run much past 60, and rarely fills a block. */
#define SL_TABLE_BLOCK 64
#define SL_TABLE_RUN 100
/* An index this small holds at most 64 keys, so no run in it can be longer: it keeps no counts. */
#define SL_TABLE_SMALL 128
#define SL_TABLE_FILL_BYTES(cap) ((size_t)(cap) / SL_TABLE_BLOCK)
#define SL_TABLE_KEYED ((int32_t)0xfefefefe) /* an empty place in a keyed map's index */
/* What a map's lookup calls only when the map has turned keyed: under clang on x86-64, it keeps the registers it uses, so the lookup
   around the call needn't save any and is as quick as one with no call in it. That's only worth asking for in an optimised build. */
#if defined(__clang__) && defined(__x86_64__) && defined(__OPTIMIZE__)
#define SL_TABLE_SLOW __attribute__((noinline, preserve_most))
#else
#define SL_TABLE_SLOW __attribute__((noinline))
#endif

/* What `__writeJson` writes into. See src/prelude.slop. */
typedef struct SlJson SlJson;
SlJson *sl_json_new(void);
void sl_json_free(SlJson *j);
void sl_json_raw(SlJson *j, const SlString *text);
void sl_json_text(SlJson *j, const SlString *text); /* between quotes, and escaped */
void sl_json_int(SlJson *j, int64_t value);
void sl_json_base64(SlJson *j, const SlString *data); /* `Bytes`, as standard base64 between quotes */
void sl_json_spell(SlJson *j, int64_t casing, const SlString *tag); /* how a `json.Format` spells what's written after this */
bool sl_json_spells(const SlJson *j); /* whether names are spelled in a casing, and not as they're written */
void sl_json_key(SlJson *j, const SlString *spellings); /* as written, snake_case and kebab-case, with a 1 byte between each */
void sl_json_numbers(SlJson *j); /* a `Decimal` written after this is a number, not text */
void sl_json_sparse(SlJson *j); /* a `None` written after this is left out of an object, with its key */
void sl_json_none(SlJson *j); /* `null`, unless `sl_json_sparse` came first and it's an object's */
void sl_json_decimal(SlJson *j, const SlString *text); /* a `Decimal`'s text, quoted unless `sl_json_numbers` came first */
SlString *sl_json_tag(SlJson *j, const SlString *before, const SlString *after, const SlString *fields); /* NULL, or why one of the variant's `fields` is the tag */
SlString *sl_json_take(SlJson *j);

/* What reads JSON straight into a type. See src/prelude.slop. */
typedef struct SlJsonIn SlJsonIn;
SlJsonIn *sl_json_in_new(const SlString *text, int64_t max_depth); /* nested past `max_depth` is refused */
void sl_json_in_free(SlJsonIn *r);
bool sl_json_in_finished(SlJsonIn *r);
bool sl_json_in_failed(SlJsonIn *r);
bool sl_json_in_object(SlJsonIn *r);
bool sl_json_in_array(SlJsonIn *r);
int64_t sl_json_in_key(SlJsonIn *r); /* 1 for a key, 0 at the end, and -1 if it's wrong */
int64_t sl_json_in_item(SlJsonIn *r); /* 1 + bytes left from the start of the item, 0 at `]`, -1 on error */
int64_t sl_json_in_left(SlJsonIn *r);
void sl_json_in_resume_list(SlJsonIn *r, int64_t left);
bool sl_json_in_key_is(SlJsonIn *r, const SlString *name);
void sl_json_in_spell(SlJsonIn *r, int64_t casing, const SlString *tag); /* how a `json.Format` spells what's read, with `tag` held, not kept */
bool sl_json_in_key_spelled(SlJsonIn *r, const SlString *spellings); /* as `sl_json_key` has them */
bool sl_json_in_tag_is(SlJsonIn *r);
SlString *sl_json_in_tag_free(SlJsonIn *r, const SlString *variant, const SlString *fields); /* the same, for reading */
int64_t sl_json_in_mark(SlJsonIn *r);
bool sl_json_in_note(SlJsonIn *r, int64_t mark);
bool sl_json_in_skip(SlJsonIn *r, int64_t mark);
void sl_json_in_leave(SlJsonIn *r, int64_t mark);
bool sl_json_in_null(SlJsonIn *r);
int64_t sl_json_in_peek(SlJsonIn *r); /* the first byte of what comes next, past any space, for a reader that takes whatever is there */
int64_t sl_json_in_int(SlJsonIn *r);
uint64_t sl_json_in_u64(SlJsonIn *r); /* up to 20 digits; `-0` is 0 */
bool sl_json_in_hidden(SlJsonIn *r); /* whether what's next is text reading `***`, as a `Redacted` is written; nothing is read */
SlString *sl_json_in_number_or_text(SlJsonIn *r); /* a number as written, or a string, or NULL */
double sl_json_in_float(SlJsonIn *r);
bool sl_json_in_bool(SlJsonIn *r);
SlString *sl_json_in_text(SlJsonIn *r);
SlString *sl_json_in_last_key(SlJsonIn *r);

/* Closures all start like this. `fn` is called with the closure as its first argument. */
typedef struct SlClosure {
    SlObj h;
    SL_WORD_POINTER(void *fn, fn_word); /* at 16 on wasm32 too, where a program compiled from its IR puts it */
} SlClosure;

#define SL_LITERAL(text) {{{{1, SL_IMMORTAL}}, NULL}, (int64_t)sizeof(text) - 1, text}

SlString *sl_string_copy(const char *bytes, int64_t len);
SlString *sl_string_take(char *bytes, int64_t len);
bool sl_string_eq(const SlString *a, const SlString *b);
int sl_string_cmp(const SlString *a, const SlString *b);
/* The same in every run: `hashOf`'s, and the runtime's own tables of addresses. */
uint64_t sl_string_hash(const SlString *s);
uint64_t sl_hash_int(uint64_t value);
uint64_t sl_hash_combine(uint64_t a, uint64_t b);
/* What a map places a key by once it has seen a long run of keys that collide: SipHash-1-3 under a key the process makes the first time a map turns to
   it, so which keys share a place can't be worked out without the key. A map keeps its entries in the order they went in, so nothing a program prints
   depends on which hash it has. */
uint64_t sl_map_hash_bytes(const void *bytes, size_t len);
uint64_t sl_map_hash_int(uint64_t value);
uint64_t sl_map_hash_unequal(void);
static inline uint64_t sl_map_hash_string(const SlString *s) { return sl_map_hash_bytes(s->bytes, (size_t)s->len); }

/* These take ownership of the text, so that it can be reused if nothing else holds it. These two are ASCII's. */
SlString *sl_string_lower(SlString *s);
SlString *sl_string_upper(SlString *s);
/* Unicode's, whose tables only a program that calls one of them has. The first three take the text, and the rest lend it. */
SlString *sl_unicode_lower(SlString *s);
SlString *sl_unicode_upper(SlString *s);
SlString *sl_unicode_fold(SlString *s);
bool sl_unicode_equal_folded(const SlString *a, const SlString *b);
SlString *sl_unicode_trim(const SlString *s, bool start, bool end);
SlString *sl_unicode_normalize(const SlString *s, int64_t form);
uint32_t sl_unicode_char_case(uint32_t c, bool upper);
bool sl_unicode_white(uint32_t c);
int64_t sl_unicode_props(uint32_t c);
int64_t sl_grapheme_end(const SlString *s, int64_t at);
SlString *sl_grapheme_at(const SlString *s, int64_t at, int64_t *next);
SlString *sl_string_replace(SlString *s, SlString *from, SlString *to);
/* These only read what they're lent, and keep nothing. */
SlString *sl_string_trim(const SlString *s);
SlString *sl_string_trim_ends(const SlString *s, bool start, bool end);
int64_t sl_string_last_index_of(const SlString *s, const SlString *part); /* -1 if it isn't there */
bool sl_string_contains(const SlString *s, const SlString *part);
bool sl_string_starts_with(const SlString *s, const SlString *part);
bool sl_string_ends_with(const SlString *s, const SlString *part);
int64_t sl_string_index_of(const SlString *s, const SlString *part, int64_t from); /* -1 if it isn't there */
SlString *sl_string_slice(const SlString *s, int64_t from, int64_t to);
bool sl_string_to_int(const SlString *s, int64_t radix, int64_t *out); /* a radix outside 2 to 36 is a check that fails */
bool sl_string_to_float(const SlString *s, double *out);
SlString *sl_float_fixed(double value, int64_t digits);
SlString *sl_int_radix(int64_t value, int64_t radix); /* in digits and lowercase letters, with `-` if negative */

/* Builds strings for interpolation and for showing values. Most are short, so they start here on the stack and end up as one allocation. So `bytes` can
 * point into the builder, which therefore can't be copied or returned. */
/* A mutable value being shown, and the one it's inside, on the C stack of the functions showing them, so a cycle through one ends. */

typedef struct SlShowing {
    SL_WORD_POINTER(const void *value, value_word);
    SL_WORD_POINTER(const struct SlShowing *outer, outer_word);
} SlShowing;

typedef struct SlBuilder {
    char *bytes;
    int64_t len, cap;
    SL_WORD_POINTER(const SlShowing *showing, showing_word); /* written with sl_b_unshown, so all of its word is 0 */
    char small[112];
} SlBuilder;

static inline void sl_b_unshown(SlBuilder *b) {
#if UINTPTR_MAX == 0xffffffffu
    b->showing_word = 0;
#else
    b->showing = NULL;
#endif
}

/* Whether `value` is already being shown into `b`, further out. */
static inline bool sl_b_showing(const SlBuilder *b, const void *value) {
    for (const SlShowing *s = b->showing; s; s = s->outer) {
        if (s->value == value) return true;
    }
    return false;
}

void sl_b_init(SlBuilder *b);
void sl_b_free(SlBuilder *b); /* gives up what's been built */
void sl_b_adopt(SlBuilder *b, SlString *s); /* starts with this text, reusing its bytes if nothing else holds it */
void sl_b_bytes(SlBuilder *b, const char *bytes, int64_t len);
void sl_b_text(SlBuilder *b, const char *text);
void sl_b_string(SlBuilder *b, const SlString *s);
void sl_b_quoted(SlBuilder *b, const SlString *s);
void sl_b_int(SlBuilder *b, int64_t value);
void sl_b_uint(SlBuilder *b, uint64_t value);
void sl_b_float(SlBuilder *b, double value);
void sl_b_f32(SlBuilder *b, float value);
void sl_b_bool(SlBuilder *b, bool value);
void sl_b_char(SlBuilder *b, uint32_t c);
void sl_b_char_quoted(SlBuilder *b, uint32_t c);
SlString *sl_b_finish(SlBuilder *b);

_Noreturn void sl_panic(const char *where, const char *why) __attribute__((cold));
void sl_print_trace(void); /* prints the call stack with SLOPPY_BACKTRACE set, in a build with symbols. Every panic calls it after its message, so it's where a debugger stops one */
_Noreturn void sl_panic_string(const char *where, SlString *why) __attribute__((cold));
void sl_print(SlString *text); /* takes ownership, like every parameter */

/* Integer overflow traps; `+%` and friends wrap. The where-string names the line. A debugger shouldn't list these macros' temporaries among a function's locals. */
#define SL_QUIET __attribute__((nodebug))
#define SL_ADD(T, a, b, where) ({ T sl_r SL_QUIET; if (__builtin_add_overflow((T)(a), (T)(b), &sl_r)) sl_panic(where, "integer overflow in +"); sl_r; })
#define SL_SUB(T, a, b, where) ({ T sl_r SL_QUIET; if (__builtin_sub_overflow((T)(a), (T)(b), &sl_r)) sl_panic(where, "integer overflow in -"); sl_r; })
#define SL_MUL(T, a, b, where) ({ T sl_r SL_QUIET; if (__builtin_mul_overflow((T)(a), (T)(b), &sl_r)) sl_panic(where, "integer overflow in *"); sl_r; })
#define SL_DIV(T, a, b, where) ({ T sl_n SL_QUIET = (a); T sl_d SL_QUIET = (b); T sl_r SL_QUIET; if (sl_d == 0) { sl_panic(where, "division by zero"); sl_r = 0; } else if (sl_d == (T)-1) { if (__builtin_mul_overflow(sl_n, (T)-1, &sl_r)) sl_panic(where, "integer overflow in /"); } else { sl_r = (T)(sl_n / sl_d); } sl_r; })
#define SL_REM(T, a, b, where) ({ T sl_d SL_QUIET = (b); T sl_r SL_QUIET = 0; if (sl_d == 0) sl_panic(where, "remainder by zero"); else if (sl_d != (T)-1) sl_r = (T)((a) % sl_d); sl_r; })
#define SL_NEG(T, a, where) ({ T sl_r SL_QUIET; if (__builtin_sub_overflow((T)0, (T)(a), &sl_r)) sl_panic(where, "integer overflow in -"); sl_r; })
/* Shifting by the type's width or more, or by a negative amount, traps. What's shifted off the end is just gone. */
#define SL_SHL(T, a, n, where) ({ uint64_t sl_n SL_QUIET = (uint64_t)(n); T sl_r SL_QUIET = 0; if (sl_n >= sizeof(T) * 8) sl_panic(where, "a shift has to be by less than the type's width, and not negative"); else sl_r = (T)((uint64_t)(a) << sl_n); sl_r; })
#define SL_SHR(T, a, n, where) ({ uint64_t sl_n SL_QUIET = (uint64_t)(n); T sl_r SL_QUIET = 0; if (sl_n >= sizeof(T) * 8) sl_panic(where, "a shift has to be by less than the type's width, and not negative"); else sl_r = (T)((T)(a) >> sl_n); sl_r; })
/* A `Range`'s `.length`: how many numbers a `for` over it gets. Only `0..=int.max` and the like have too many to count in an `int`. */
#define SL_RANGE_LENGTH(from, to, inclusive, where) ({ int64_t sl_f SL_QUIET = (from), sl_t SL_QUIET = (to), sl_r SL_QUIET = 0; bool sl_i SL_QUIET = (inclusive); \
    if (sl_t > sl_f || (sl_i && sl_t == sl_f)) { if (__builtin_sub_overflow(sl_t, sl_f, &sl_r) || (sl_i && __builtin_add_overflow(sl_r, (int64_t)1, &sl_r))) sl_panic(where, "this range has more numbers in it than an `int` can count"); } sl_r; })
/* A narrowing conversion that doesn't fit traps too. */
#define SL_CONVERT(T, a, where) ({ __typeof__(a) sl_v SL_QUIET = (a); T sl_r SL_QUIET = (T)sl_v; if ((__typeof__(a))sl_r != sl_v || ((sl_r < (T)0) != (sl_v < (__typeof__(a))0))) sl_panic(where, "the value doesn't fit in the type it was converted to"); sl_r; })

/* So does a float that doesn't fit or isn't a number. C leaves that cast undefined, so nothing is left to chance. */
__attribute__((cold)) void sl_float_unfit(const char *where, double value, const char *type);
#define SL_FLOAT_TO_INT(T, a, lo, hi, type, where) ({ double sl_v SL_QUIET = (a); double sl_t SL_QUIET = __builtin_trunc(sl_v); T sl_r SL_QUIET = 0; if (sl_t >= (lo) && sl_t < (hi)) sl_r = (T)sl_t; else sl_float_unfit(where, sl_v, type); sl_r; })

/* The same checks, each writing its answer to `out` and true if it panicked, for generated code to put what comes after a panic in the branch that
 * panicked: a task's way out, as there a panic returns, or `__builtin_unreachable()` in a program without tasks, where it never does. So a check that
 * passes is followed by nothing, and a loop goes on only from there. What's written to `out` is what the macros above give. */
#define SL_ADD_FAILS(T, a, b, out, where) (__builtin_add_overflow((T)(a), (T)(b), (out)) ? (sl_panic(where, "integer overflow in +"), true) : false)
#define SL_SUB_FAILS(T, a, b, out, where) (__builtin_sub_overflow((T)(a), (T)(b), (out)) ? (sl_panic(where, "integer overflow in -"), true) : false)
#define SL_MUL_FAILS(T, a, b, out, where) (__builtin_mul_overflow((T)(a), (T)(b), (out)) ? (sl_panic(where, "integer overflow in *"), true) : false)
#define SL_NEG_FAILS(T, a, out, where) (__builtin_sub_overflow((T)0, (T)(a), (out)) ? (sl_panic(where, "integer overflow in -"), true) : false)
#define SL_DIV_FAILS(T, a, b, out, where) ({ T sl_n SL_QUIET = (a); T sl_d SL_QUIET = (b); T sl_r SL_QUIET = 0; bool sl_f SL_QUIET = false; \
    if (sl_d == 0) { sl_panic(where, "division by zero"); sl_f = true; } else if (sl_d == (T)-1) { if (__builtin_mul_overflow(sl_n, (T)-1, &sl_r)) { sl_panic(where, "integer overflow in /"); sl_f = true; } } else { sl_r = (T)(sl_n / sl_d); } \
    *(out) = sl_r; sl_f; })
#define SL_REM_FAILS(T, a, b, out, where) ({ T sl_d SL_QUIET = (b); T sl_r SL_QUIET = 0; bool sl_f SL_QUIET = sl_d == 0; if (sl_f) sl_panic(where, "remainder by zero"); else if (sl_d != (T)-1) sl_r = (T)((a) % sl_d); *(out) = sl_r; sl_f; })
#define SL_SHL_FAILS(T, a, n, out, where) ({ uint64_t sl_n SL_QUIET = (uint64_t)(n); T sl_r SL_QUIET = 0; bool sl_f SL_QUIET = sl_n >= sizeof(T) * 8; if (sl_f) sl_panic(where, "a shift has to be by less than the type's width, and not negative"); else sl_r = (T)((uint64_t)(a) << sl_n); *(out) = sl_r; sl_f; })
#define SL_SHR_FAILS(T, a, n, out, where) ({ uint64_t sl_n SL_QUIET = (uint64_t)(n); T sl_r SL_QUIET = 0; bool sl_f SL_QUIET = sl_n >= sizeof(T) * 8; if (sl_f) sl_panic(where, "a shift has to be by less than the type's width, and not negative"); else sl_r = (T)((T)(a) >> sl_n); *(out) = sl_r; sl_f; })
#define SL_CONVERT_FAILS(T, a, out, where) ({ __typeof__(a) sl_v SL_QUIET = (a); T sl_r SL_QUIET = (T)sl_v; bool sl_f SL_QUIET = (__typeof__(a))sl_r != sl_v || ((sl_r < (T)0) != (sl_v < (__typeof__(a))0)); if (sl_f) sl_panic(where, "the value doesn't fit in the type it was converted to"); *(out) = sl_r; sl_f; })
#define SL_FLOAT_TO_F32_FAILS(a, out, where) ({ double sl_v SL_QUIET = (a); float sl_r SL_QUIET = (float)sl_v; bool sl_f SL_QUIET = __builtin_isfinite(sl_v) && !__builtin_isfinite(sl_r); if (sl_f) sl_float_unfit(where, sl_v, "f32"); *(out) = sl_r; sl_f; })
#define SL_FLOAT_TO_INT_FAILS(T, a, lo, hi, type, out, where) ({ double sl_v SL_QUIET = (a); double sl_t SL_QUIET = __builtin_trunc(sl_v); T sl_r SL_QUIET = 0; bool sl_f SL_QUIET = !(sl_t >= (lo) && sl_t < (hi)); if (sl_f) sl_float_unfit(where, sl_v, type); else sl_r = (T)sl_t; *(out) = sl_r; sl_f; })

/* The line that called a built-in function, for its panic message. Set right before the call. */
extern _Thread_local const char *sl_where;
__attribute__((cold)) void sl_index_unfit(const char *where, int64_t index, int64_t length);

/* A string lent to C through `extern` must be the whole string, so a program's own `extern` functions check for this first. */
static inline bool sl_has_nul(const SlString *s) { return memchr(s->bytes, 0, (size_t)s->len) != NULL; }

typedef struct SlFileResult {
    SlString *text; /* NULL on failure */
    SlString *error;
} SlFileResult;

/* What makes a file system call: NULL to make it here, or `sl_blocking` in a program with tasks. That makes it on the blocking pool and parks the task until it's
 * done, so a slow disk holds up that task, not the thread that the other tasks, the reactor and a frame loop share. What runs there gets plain C strings and
 * buffers, held by the task while it waits, since Sloppy's counts aren't atomic. Every function here that touches the disk takes one. Given no function, it's asked
 * whether it would go to the pool, and answers in the `bool` it's handed; `sl_blocking_fs` says what that's for. */
typedef void (*SlBlocking)(void (*fn)(void *), void *arg);

SlFileResult sl_read_file(SlString *path, bool text, SlBlocking on); /* `text`: it has to be valid UTF-8 */
/* A program with tasks sets this as it starts: `read` or `write` of a descriptor that doesn't wait, such as a FIFO's, which parks only the task until it's ready.
 * `fs` reads and writes what isn't a file or a directory through it, in the task that asked, as a pool thread could wait on it for good. With `bytes` NULL it's
 * done with the descriptor, before it's closed, and with `len` 0 it only waits until there's something to read or the other end has gone. -1 with ECANCELED if
 * the task was stopped while it waited. */
extern int64_t (*sl_fd_io_hook)(int fd, void *bytes, size_t len, bool write);
/* Set only by a test program that `sloppy test --watch` is choosing tests from, and by a program run `--limited` to make a package. It's told each path that's
 * looked at or read, before it is, and when a process is started, the program it runs with its length negated, or NULL where that's looked for on PATH: a test
 * that depends on those can't be skipped just because its code is unchanged. */
extern void (*sl_test_reads)(const char *path, int64_t len);
#define SL_TEST_READS(path) do { if (sl_test_reads) sl_test_reads((path)->bytes, (path)->len); } while (0)
/* How a write treats what's at the path: writes over it, writes only if nothing is there (failing otherwise), or appends. */
typedef enum SlWriteHow { SL_WRITE_OVER, SL_WRITE_CREATE, SL_WRITE_APPEND } SlWriteHow;
SlString *sl_write_file(SlString *path, SlString *text, SlWriteHow how, SlBlocking on); /* NULL on success, otherwise why not */
SlString *sl_write_atomic(SlString *path, SlString *text, SlBlocking on); /* the same, replacing the file in one step */
SlString *sl_fs_temp(SlString *dir, SlString *prefix, bool directory, SlString **error, SlBlocking on); /* the new file's or directory's path, or NULL and why not */

SlString *sl_file_error(const char *what, const SlString *path, int code);
SlString *sl_not_text_error(const SlString *path);

/* What a generated `List<string>` is in memory, for what here makes one. */
typedef struct SlStringList {
    SlObj h;
    int64_t length, cap;
    SlString **items;
} SlStringList;

SlString *sl_list_dir(SlString *path, bool marked, SlStringList *out, SlBlocking on); /* NULL on success, otherwise why not. `marked` puts a `/` after each directory's name */
bool sl_path_exists(SlString *path, SlBlocking on);
bool sl_path_is_file(SlString *path, SlBlocking on);
SlString *sl_env_get(SlString *name); /* NULL if it isn't set */
int64_t sl_cpus(void); /* the CPUs this process may use, by its affinity and its cgroup */
int sl_read_small(const char *path, char *into, size_t room); /* a small file's start, ended with a NUL, and its length, or -1 */
SlString *sl_fs_rename(SlString *from, SlString *to, SlBlocking on); /* these three are NULL on success, otherwise why not */
SlString *sl_fs_remove(SlString *path, SlBlocking on);
SlString *sl_fs_mkdir(SlString *path, SlBlocking on);
SlString *sl_fs_mtime(SlString *path, int64_t *nanoseconds, SlBlocking on);
SlString *sl_fs_size(SlString *path, int64_t *bytes, SlBlocking on);
SlFileResult sl_read_range(SlString *path, int64_t at, int64_t len, SlBlocking on); /* up to `len` bytes from byte `at` */
/* A regular file opened to read, for a library that sends it itself, with its size: the descriptor, or -1 with `errno` saying why. Closing it is the caller's. */
int sl_fs_open_read(SlString *path, int64_t *size, SlBlocking on);
/* `len` bytes of an open file from `at`, or fewer at its end or on an error: how many. What's in memory is read without waiting, and only the rest on the pool. */
int64_t sl_fs_pread(int fd, char *into, size_t len, int64_t at, SlBlocking on);
SlString *sl_fs_sync(SlString *path, SlBlocking on); /* fsync: what's been written to it, on the disk */
bool sl_path_is_dir(SlString *path, SlBlocking on);
SlString *sl_fs_real_path(SlString *path, SlString **error, SlBlocking on);

/* `fs`'s longer work: a job the prelude makes, runs a step at a time and then reads; see rt/core/file_jobs.odin. Arguments are lent, and what these return is
 * the caller's. `kind` is a `Job_Kind` there. */
typedef struct SlFsJob SlFsJob;
SlFsJob *sl_fs_job_new(int64_t kind, SlString *path, SlString *to, int64_t number, bool replace);
void sl_fs_job_free(SlFsJob *j); /* undoing a copy or a move that didn't finish, here and now */
bool sl_fs_job_begun(SlFsJob *j); /* and isn't done */
bool sl_fs_job_run(SlFsJob *j, SlBlocking on); /* one step, and whether there's more */
void sl_fs_job_undo(SlFsJob *j); /* has the steps that follow remove what an unfinished copy made */
SlString *sl_fs_job_error(SlFsJob *j); /* NULL if nothing went wrong */
int64_t sl_fs_job_count(SlFsJob *j);
SlString *sl_fs_job_name(SlFsJob *j, int64_t at);
int64_t sl_fs_job_kind(SlFsJob *j, int64_t at);
int64_t sl_fs_job_target_kind(SlFsJob *j, int64_t at); /* -1 for a link with nothing at its end, or what isn't a link */
int64_t sl_fs_job_size(SlFsJob *j, int64_t at);
int64_t sl_fs_job_mtime(SlFsJob *j, int64_t at);
int64_t sl_fs_job_mode(SlFsJob *j, int64_t at);
int64_t sl_fs_job_allocated(SlFsJob *j, int64_t at); /* st_blocks, in bytes */
int64_t sl_fs_job_device(SlFsJob *j, int64_t at);
int64_t sl_fs_job_inode(SlFsJob *j, int64_t at);
int64_t sl_fs_job_links(SlFsJob *j, int64_t at);
SlString *sl_fs_job_target(SlFsJob *j, int64_t at); /* NULL for what isn't a link */
int64_t sl_fs_job_bytes(SlFsJob *j);
int64_t sl_fs_job_total_bytes(SlFsJob *j);
int64_t sl_fs_job_used_bytes(SlFsJob *j);
int64_t sl_fs_job_items(SlFsJob *j);
int64_t sl_fs_job_total_items(SlFsJob *j);
bool sl_fs_job_counting(SlFsJob *j);
bool sl_fs_job_reports(SlFsJob *j);

/* For a library that buffers, which otherwise only hears about the end through atexit: what to call before an `_exit`, and the handler it may have put on SIGTERM and
 * SIGINT. Anything else that wants those signals may replace that handler. */
extern void (*sl_before_quick_exit)(void);
extern void (*sl_flushing_signal_handler)(int);
/* Set by `import std/term` while it has the terminal: a handler that puts the terminal back, then passes the signal on. Something that would take SIGTERM or SIGINT asks
 * this first, and if it says true, `next` is where the signal goes on to, from then on. Without `always`, only in place of SIG_DFL or the flushing handler. */
extern bool (*sl_signal_passer)(int sig, void (*next)(int), bool always);
/* Also `import std/term`'s: puts the terminal back as it was for a program `process.call` runs on it, and changes it again after. */
extern void (*sl_terminal_lend)(bool lend);
/* Whether text going to `fd` should have colors: on if FORCE_COLOR is set and isn't `0` or `false`, else off if NO_COLOR is set, if TERM is `dumb`, or if `fd`
 * isn't a terminal. */
bool sl_colors_for(int fd);

/* Around anything that asks libc about the system's time zone, as `tzset` and `localtime_r` do. libc has a lock of its own for that, but ThreadSanitizer can't
 * see it, so without this, `log` and `time` used from two cores at once look to it like a race. */
void sl_zone_lock(void);
void sl_zone_unlock(void);
/* Under `sl_zone_lock`, before libc is asked about the system's zone: tells `sl_test_reads` the file libc reads it from, the first time and when that changes.
 * That's TZ's where TZ is set, under TZDIR or /usr/share/zoneinfo unless it's a whole path, as glibc and musl look for it, and otherwise /etc/localtime. An empty
 * TZ is UTC, which is no file. A rule such as `EST5EDT` is looked for as a file first, so it's told too. */
void sl_zone_read(void);


_Noreturn void sl_exit(int64_t code);
void sl_stdout_write(SlString *text);
void sl_stdout_flush(void);
void sl_stderr_write(SlString *text, bool newline);
/* What reads stdin: NULL for a plain `read`, or `sl_stdin_read` in a program with tasks, which parks only the task. Returns what `read` does, or -2 if the task was stopped first. */
typedef int64_t (*SlStdinRead)(char *into, size_t room);
SlString *sl_stdin_line(SlStdinRead on); /* NULL at the end of the input */
SlFileResult sl_stdin_all(bool text, SlStdinRead on);
/* For C that reads stdin itself, such as the keys of a terminal. Returns the next byte, or -1 if there's no more to read, because the input has ended or the task
 * was cancelled. It returns -2 if nothing came within `wait_ns` nanoseconds. If `wait_ns` is negative, there's no limit. While it waits, the program's other tasks
 * run, as with `sl_wait_fd` below. It shares what has been read ahead with `stdin.readLine`, so a program can use both. */
int64_t sl_stdin_byte(int64_t wait_ns);

/* Words split on whitespace, for `string.words`, appended to a list. These only read what they're lent. */
void sl_string_split(const SlString *s, bool lines, SlStringList *out);
void sl_string_split_on(const SlString *s, const SlString *sep, SlStringList *out);

/* Every string is valid UTF-8, so what comes from outside gets checked on the way in. The `_valid` ones replace what isn't with U+FFFD. */
bool sl_utf8_valid(const char *bytes, int64_t len);
SlString *sl_string_copy_valid(const char *bytes, int64_t len);
SlString *sl_string_make_valid(SlString *s);
int64_t sl_string_byte_at(const SlString *s, int64_t at);
uint32_t sl_string_char_at(const SlString *s, int64_t at);
SlString *sl_bytes_slice(const SlString *s, int64_t from, int64_t to);
SlString *sl_bytes_of(const int64_t *values, int64_t count);
__attribute__((cold)) void sl_byte_unfit(const char *where, int64_t value);
__attribute__((cold)) void sl_bytes_index_unfit(const char *where, int64_t at, int64_t len);
/* A number that doesn't fit where an `extern` declaration says it goes: an `int` into one of C's number types, and one of those back into an `int`. */
__attribute__((cold)) void sl_c_unfit(const char *where, int64_t value, const char *what);
__attribute__((cold)) void sl_c_unfit_back(const char *where, uint64_t value, const char *what);

/* `MutBytes`: a string's object that changes in place, with how much room its bytes have in the word after it. There's a byte more than that, for the 0
 * that every string has after its bytes, which `freeze` puts there. */
static inline int64_t *sl_mutbytes_room(SlString *b) { return (int64_t *)(b + 1); }
SlString *sl_mutbytes_of(const char *bytes, int64_t len); /* a new one, holding a copy of these */
SlString *sl_mutbytes_capacity(int64_t room); /* empty, with at least this much room */
SlString *sl_mutbytes_zeroed(int64_t len); /* a new one, of that many zeros */
void sl_mutbytes_truncate(SlString *b, int64_t len); /* keeps the first `len`, or panics if it holds fewer */
bool sl_mutbytes_reserve(SlString *b, int64_t more); /* room for `more` past what it holds, or a panic that says why not, and false */
SlString *sl_mutbytes_freeze(SlString *b); /* takes it, and is the same object if nothing else held it */

uint32_t sl_char_decode(const SlString *s, int64_t at, int64_t *next);

/* The character at a byte offset, and where the next one starts. */
static inline uint32_t sl_char_at(const SlString *s, int64_t at, int64_t *next) {
    unsigned char lead = (unsigned char)s->bytes[at];
    if (lead < 0x80) {
        *next = at + 1;
        return lead;
    }
    return sl_char_decode(s, at, next);
}

/* Reports objects still alive at the end of a test run. */
int64_t sl_live_objects(void);

/* For C that keeps one of the program's values after the call that lent it: the function given here is called at the end of the program, to release it. Any value
 * that's still alive after that is a leak, which a run with SLOPPY_CHECK_LEAKS set reports. The last function given is called first. One that's given while
 * they run is called too. Any thread can call this.
 *
 * A program can also end without calling them: by `exit`, by a panic, or by an error that `main` returns. So give `atexit` what has to happen then too, such as
 * writing out a buffer. */
void sl_at_end(void (*release)(void));

/* What `time.Now` returns while a test holds the clock still with `time.TestClock`, in nanoseconds since 1970, or INT64_MIN while it's the
 * system clock. It's here, not in `sl_time.c`, so a test run can release it after each test whether or not the program has `import std/time`. */
void sl_clock_hold(int64_t nanos);
int64_t sl_clock_held(void);
void sl_clock_release(void);

/* `Uuid`'s: a new one of version 4 or 7, or NULL if the system won't give random bytes, and the canonical text of one, or NULL if it isn't one. */
SlString *sl_uuid_new(int64_t version);
SlString *sl_uuid_parse(const SlString *text);

/*
 * `Bytes` in a program's or a package's own C, which includes this header for it. An `extern` function given `Bytes` gets an `SlBytes`, and one that returns
 * `Bytes` returns one. A `Bytes?` is the same, with `data` NULL for `None`.
 *
 * Given: the bytes are lent for the call. C reads `len` of them from `data`, which is never NULL, and mustn't write to them or keep the pointer after it
 * returns. A `blocking` function runs on another thread while its task waits, and they stay where they are until it's back, even if the task is cancelled
 * meanwhile.
 *
 * Returned: `data` is what `sl_bytes_alloc` or `sl_bytes_grow` gave, with `len` no more than was asked for, and the program owns it from then on. NULL is
 * `None`, or a panic if the declaration doesn't allow that. Anything else is a panic, as is room returned twice, freed, or that `grow` has moved. Room that isn't
 * returned after all goes back with `sl_bytes_free`. `sl_bytes_grow` and `sl_bytes_free` stop the program if given what isn't room. All three work on any
 * thread, including the blocking pool's.
 */
typedef struct SlBytes {
    const uint8_t *data;
    int64_t len;
} SlBytes;
uint8_t *sl_bytes_alloc(int64_t len); /* room for `len` bytes, not cleared, or NULL if there's no memory for it */
uint8_t *sl_bytes_grow(uint8_t *data, int64_t len); /* the same room made `len` long, keeping what's in it, or NULL as `realloc` would. It may move */
void sl_bytes_free(uint8_t *data);
SlString *sl_bytes_adopt(SlBytes made, const char *where, const char *fn); /* the generated code's: what C returned, now a `Bytes` */

/*
 * For C that's declared as a `blocking fn` and can take long: whether the task that called it was cancelled, such as by a time limit. If it's true, clean up and
 * return. The task stops as soon as your function has returned, and the program never sees what it returned. If that's a handle, it's closed.
 *
 * It's true too if the task was cancelled before the call. It's false in a plain `fn`, on a thread that C started, and in a program without tasks. It's also
 * false inside a `defer` and inside an `Atom`'s `update`, where the task can't stop. It only reads a flag, so a loop can ask every time round.
 */
bool sl_cancelled(void);

/*
 * For C that waits, such as for a socket or a timer. While a task waits in one of these, the program's other tasks run. In a program without tasks, the thread
 * waits.
 *
 *     while ((n = recv(fd, into, size, 0)) < 0 && errno == EAGAIN) {
 *         if (sl_wait_fd(fd, SL_TO_READ, -1) == SL_CANCELLED) return -1;
 *     }
 *
 * This reads from a non-blocking socket, and waits until something arrives. If the task is cancelled before that, the wait ends early.
 *
 * If a function says that the task was cancelled, clean up and return. The task stops as soon as your function has returned, and the program never sees what it
 * returned. If that's a handle, it's closed.
 *
 * Hold no lock while you wait, because another task can call the same C.
 *
 * C that's declared as a `blocking fn` doesn't need these, because it doesn't hold up the other tasks. It can ask `sl_cancelled` instead.
 *
 * - Inside a `defer`, and in the function that `drops` names, a cancel doesn't end a wait, and no function says that the task was cancelled.
 * - It's the same in a `blocking` call and on a thread that C started. There the thread waits.
 * - Inside an `Atom`'s `update`, no other task can run. So `sl_wait_fd` and `sl_stdin_byte` panic there, because what they wait for can depend on another task.
 *   `sl_wait_turn` returns at once. `sl_wait_ns` and `sl_wait_call` hold up the thread.
 */
bool sl_wait_turn(void); /* Lets the other tasks run. In a long computation, call it about once a millisecond. Returns false if the task was cancelled. */
bool sl_wait_ns(int64_t ns); /* Waits for `ns` nanoseconds. Returns false if the task was cancelled. */
typedef enum SlWaited { SL_READY, SL_TIMED_OUT, SL_CANCELLED } SlWaited;
enum { SL_TO_READ = 1, SL_TO_WRITE = 2, SL_ANYWAY = 4 };
/*
 * Waits until `fd` can be read or written, for at most `ns` nanoseconds. If `ns` is negative, there's no limit. If it's 0, this only checks, and no other task
 * runs. `what` is SL_TO_READ or SL_TO_WRITE, or `SL_TO_READ | SL_TO_WRITE` to wait for the first of the two. SL_READY doesn't say which one it was.
 *
 * If `fd` is ready already, this returns at once. The other tasks still get a turn about once a millisecond, so a loop that reads a lot doesn't have to call
 * `sl_wait_turn` too.
 *
 * Make `fd` non-blocking, because SL_READY can come too soon. If `recv` still fails with EAGAIN then, wait again. SL_READY also comes when the other end hangs
 * up. It comes at once for a descriptor that can't be waited for, such as a file, a closed one or -1. Your next call on it says what's wrong, if anything is.
 *
 * Add SL_ANYWAY for what C has to finish even if the task is cancelled. A cancel then doesn't end the wait, and SL_CANCELLED is never returned. The task stops
 * later, at its next wait in Sloppy.
 *
 * One task can wait to read while another waits to write. If two tasks wait to read from the same descriptor, or to write to it, the second one panics. Don't
 * close a descriptor that a task is waiting for, because that doesn't end the wait.
 */
SlWaited sl_wait_fd(int fd, int what, int64_t ns);
/* Calls `call(arg)`, and returns once that has returned. Use it for a call that blocks, such as `fsync`. If other tasks could run meanwhile, it's made on
 * another thread. It's made even if the task was cancelled, and a cancel doesn't cut it short. Returns false if the task was cancelled. */
bool sl_wait_call(void (*call)(void *), void *arg);
/* The time in nanoseconds, on the clock that these wait by. Use it to measure how long something takes. In a simulated test it's the test's clock. */
uint64_t sl_now_ns(void);

/* The first byte from `p` that can't be in an HTTP field's value, or `end`: a control character other than a tab, or DEL. */
const unsigned char *sl_field_unsafe_at(const unsigned char *p, const unsigned char *end);

/* Set by a program with tasks, for a library that has a loop of its own on the program's thread, as std/gooey does for its frames: runs the tasks that can
 * run and returns whether any did, or -1 if the one that called is unwinding. It waits for `wait_ms` at most. `due_ms` gets when one of their timers is due,
 * or -1, and `reactor_fd` a descriptor that can be read when a task waiting on a file or a socket can run. */
extern int (*sl_frame_tasks_hook)(int64_t wait_ms, int64_t *due_ms, int *reactor_fd);

/* Bytes as text, as RFC 4648 has it: hex, base32 and base64 in both its alphabets, for `Bytes.toHex` and the rest, for `Bytes` on the wire, and for the
 * libraries that send them. They're here, each `static inline`, so a library that calls none of them has none of them. The encoders take the length as a
 * number and their bytes through `restrict` pointers. Otherwise a store through `out` could be to the length or to `in`, as far as the C compiler knows, so
 * it would read the length again for each byte and couldn't use vectors. */
static const char SL_BASE64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
static const char SL_BASE64URL[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

static inline size_t sl_base64_size(size_t len, bool padding) { return padding ? (len + 2) / 3 * 4 : len / 3 * 4 + (len % 3 == 0 ? 0 : len % 3 + 1); }

static inline size_t sl_base64_into(char *restrict out, const unsigned char *restrict in, size_t len, bool url, bool padding) {
    const char *alphabet = url ? SL_BASE64URL : SL_BASE64;
    /* Counted in whole groups: with `-fwrapv`, `i + 3 <= len` could wrap, and the C compiler couldn't tell how many times the loop goes round. */
    const size_t groups = len / 3;
    for (size_t g = 0; g < groups; g++) {
        const unsigned char *at = in + g * 3;
        const uint32_t group = (uint32_t)at[0] << 16 | (uint32_t)at[1] << 8 | at[2];
        char *to = out + g * 4;
        to[0] = alphabet[group >> 18];
        to[1] = alphabet[group >> 12 & 63];
        to[2] = alphabet[group >> 6 & 63];
        to[3] = alphabet[group & 63];
    }
    const size_t i = groups * 3;
    char *to = out + groups * 4;
    if (i < len) {
        const uint32_t group = (uint32_t)in[i] << 16 | (i + 1 < len ? (uint32_t)in[i + 1] << 8 : 0);
        *to++ = alphabet[group >> 18];
        *to++ = alphabet[group >> 12 & 63];
        if (i + 1 < len) *to++ = alphabet[group >> 6 & 63];
        else if (padding) *to++ = '=';
        if (padding) *to++ = '=';
    }
    return (size_t)(to - out);
}

static inline SlString *sl_bytes_base64(const SlString *data, bool url, bool padding) {
    const size_t size = sl_base64_size((size_t)data->len, padding);
    char *out = sl_buf_alloc(size + 1);
    sl_base64_into(out, (const unsigned char *)data->bytes, (size_t)data->len, url, padding);
    out[size] = 0;
    return sl_string_take(out, (int64_t)size);
}

/* Text as a literal writes it, in quotes, as `debug` shows a string inside another value. */
static inline SlString *sl_string_quoted(const SlString *s) {
    SlBuilder b;
    sl_b_init(&b);
    sl_b_quoted(&b, s);
    return sl_b_finish(&b);
}

SlString *sl_out_quoted(const SlString *s); /* the same with a name to link to, for native code */

/* A digit is worked out rather than looked up, so this is 16 or more bytes at a time. */
static inline SlString *sl_bytes_hex(const SlString *data) {
    const int64_t n = data->len;
    char *restrict out = sl_buf_alloc((size_t)n * 2 + 1);
    const unsigned char *restrict in = (const unsigned char *)data->bytes;
    for (int64_t i = 0; i < n; i++) {
        const unsigned char high = in[i] >> 4, low = in[i] & 15;
        out[i * 2] = (char)(high + (high < 10 ? '0' : 'a' - 10));
        out[i * 2 + 1] = (char)(low + (low < 10 ? '0' : 'a' - 10));
    }
    out[n * 2] = 0;
    return sl_string_take(out, n * 2);
}

/* In capitals, with `=` up to a whole group of 8 if asked. Five whole bytes are eight letters, and what's left over goes a bit at a time. */
static inline SlString *sl_bytes_base32(const SlString *data, bool padding) {
    static const char LETTERS[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    const int64_t n = data->len;
    const int64_t size = padding ? (n + 4) / 5 * 8 : (n * 8 + 4) / 5;
    char *restrict out = sl_buf_alloc((size_t)size + 1);
    const unsigned char *restrict in = (const unsigned char *)data->bytes;
    const int64_t groups = n / 5;
    for (int64_t g = 0; g < groups; g++) {
        const unsigned char *at = in + g * 5;
        const uint64_t group = (uint64_t)at[0] << 32 | (uint64_t)at[1] << 24 | (uint64_t)at[2] << 16 | (uint64_t)at[3] << 8 | at[4];
        for (int k = 0; k < 8; k++) out[g * 8 + k] = LETTERS[group >> (35 - 5 * k) & 31];
    }
    int64_t to = groups * 8;
    uint32_t held = 0;
    int bits = 0;
    for (int64_t i = groups * 5; i < n; i++) {
        held = held << 8 | in[i];
        bits += 8;
        while (bits >= 5) {
            bits -= 5;
            out[to++] = LETTERS[held >> bits & 31];
        }
    }
    if (bits > 0) out[to++] = LETTERS[held << (5 - bits) & 31];
    while (to < size) out[to++] = '=';
    out[to] = 0;
    return sl_string_take(out, to);
}

/* What each character is worth, or 0xFF for one that isn't in the alphabet. Hex and base32 take either case. Base64's covers both alphabets: `+` and `/` have
 * 0x40 set too, as only the standard one has them, and `-` and `_` have 0x80, as only the URL-safe one has. 0xFF has both, so one test turns away anything else. */
#define SL_NOT 0xFF
#define SL_STD 0x40
#define SL_URL 0x80
static const unsigned char SL_HEX_VALUE[256] = {
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, 10, 11, 12, 13, 14, 15, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, 10, 11, 12, 13, 14, 15, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
};
static const unsigned char SL_BASE32_VALUE[256] = {
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, 26, 27, 28, 29, 30, 31, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14,
    15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14,
    15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
};
static const unsigned char SL_BASE64_VALUE[256] = {
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, 62 | SL_STD, SL_NOT, 62 | SL_URL, SL_NOT, 63 | SL_STD,
    52, 53, 54, 55, 56, 57, 58, 59, 60, 61, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14,
    15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, SL_NOT, SL_NOT, SL_NOT, SL_NOT, 63 | SL_URL,
    SL_NOT, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40,
    41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
    SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT, SL_NOT,
};
#undef SL_NOT
#undef SL_STD
#undef SL_URL

/* What's wrong with text that isn't the encoding, by its number in the prelude's `__unbased`. */
enum { SL_NOT_IN_ALPHABET = 1, SL_CUT_SHORT = 2, SL_BAD_PADDING = 3, SL_STRAY_BITS = 4 };

/* Hex for a `kind` of 4, base32 for 5, standard base64 for 6, and base64url for 7, which is 6 bits a character in the other alphabet. All but hex can be padded
 * with `=` to a whole group, or not at all. The bytes go to `out`, if there is one, and their count comes back. Text that isn't it gives a number under zero:
 * the byte it went wrong at times 8, plus what was wrong, negated. There's one way to write each value apart from its padding and, for hex and base32, its case:
 * nothing from outside the alphabet, a length some number of bytes could have, padding that's all there or not at all, and none of the bits left over at the
 * end set. `out` has room for `len * kind / 8 + 1` bytes. */
static inline int64_t sl_unbase_into(const unsigned char *in, int64_t len, int64_t kind, char *out) {
    const int width = kind == 7 ? 6 : (int)kind;
    const bool padded = kind != 4;
    const int64_t group = width == 4 ? 2 : width == 5 ? 8 : 4;
    const unsigned char *values = width == 4 ? SL_HEX_VALUE : width == 5 ? SL_BASE32_VALUE : SL_BASE64_VALUE;
    const unsigned char wrong = kind == 7 ? 0x40 : 0x80;
    int64_t n = 0, to = 0;
    /* Whole groups at once, up to the first that has anything else in it, `=` included. The loop a character at a time below goes on from there, at the start
     * of a group, where no bits are held, and says what's wrong. */
    const int64_t groups = len / group;
    if (width == 6) {
        for (int64_t g = 0; g < groups; g++, n += 4) {
            const unsigned char a = values[in[n]], b = values[in[n + 1]], c = values[in[n + 2]], d = values[in[n + 3]];
            if ((a | b | c | d) & wrong) break;
            const uint32_t v = (uint32_t)(a & 63) << 18 | (uint32_t)(b & 63) << 12 | (uint32_t)(c & 63) << 6 | (uint32_t)(d & 63);
            if (out) {
                out[to] = (char)(v >> 16);
                out[to + 1] = (char)(v >> 8);
                out[to + 2] = (char)v;
            }
            to += 3;
        }
    } else if (width == 4) {
        for (int64_t g = 0; g < groups; g++, n += 2) {
            const unsigned char a = values[in[n]], b = values[in[n + 1]];
            if ((a | b) & wrong) break;
            if (out) out[to] = (char)(a << 4 | b);
            to++;
        }
    } else {
        for (int64_t g = 0; g < groups; g++, n += 8) {
            uint64_t v = 0;
            unsigned char seen = 0;
            for (int k = 0; k < 8; k++) {
                const unsigned char x = values[in[n + k]];
                seen |= x;
                v = v << 5 | (x & 31);
            }
            if (seen & wrong) break;
            if (out) {
                for (int k = 0; k < 5; k++) out[to + k] = (char)(v >> (32 - 8 * k));
            }
            to += 5;
        }
    }
    uint32_t held = 0;
    int bits = 0;
    for (; n < len && !(padded && in[n] == '='); n++) {
        const unsigned char value = values[in[n]];
        if (value & wrong) return -(n * 8 + SL_NOT_IN_ALPHABET);
        held = (held & 0xFF) << width | (uint32_t)(value & 63);
        bits += width;
        if (bits >= 8) {
            bits -= 8;
            if (out) out[to] = (char)(held >> bits);
            to++;
        }
    }
    if (bits >= width) return -(n * 8 + SL_CUT_SHORT);
    for (int64_t i = n; i < len; i++) {
        if (in[i] != '=') return -(i * 8 + SL_BAD_PADDING);
    }
    if (n < len && (n % group == 0 || len - n != group - n % group)) return -(n * 8 + SL_BAD_PADDING);
    if ((held & ((1u << bits) - 1)) != 0) return -((n - 1) * 8 + SL_STRAY_BITS);
    return to;
}

static inline SlString *sl_bytes_unbase(const SlString *text, int64_t kind) {
    char *out = sl_buf_alloc((size_t)(text->len * kind / 8 + 1));
    const int64_t size = sl_unbase_into((const unsigned char *)text->bytes, text->len, kind, out);
    if (size < 0) {
        sl_buf_free(out);
        return NULL;
    }
    out[size] = 0;
    return sl_string_take(out, size);
}

/* For text `sl_bytes_unbase` gave NULL for: where it went wrong times 8, plus what was wrong. */
static inline int64_t sl_bytes_unbase_fault(const SlString *text, int64_t kind) {
    const int64_t said = sl_unbase_into((const unsigned char *)text->bytes, text->len, kind, NULL);
    return said < 0 ? -said : 0;
}

/* The same, for a program that's built without C. */
SlString *sl_out_base64(const SlString *data, bool url, bool padding);
SlString *sl_out_base32(const SlString *data, bool padding);
SlString *sl_out_hex(const SlString *data);
SlString *sl_out_unbase(const SlString *text, int64_t kind);
int64_t sl_out_unbase_fault(const SlString *text, int64_t kind);
int64_t sl_out_div(int64_t a, int64_t b);
int64_t sl_out_rem(int64_t a, int64_t b);
void sl_out_drop_cell(SlObj *cell);

#endif
