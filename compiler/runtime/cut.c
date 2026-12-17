/* `debug(value, depth:, items:, chars:, total:)`, which only a program that gives `debug` a limit has: codegen.odin writes this into it,
 * after its includes, so no other program pays for it, and each function `need_cut` makes for a type writes through these. A value is cut
 * short as it's written: past `depth` values inside one another, `items` of a list, a map or a record, `chars` characters of a string and
 * `total` bytes in all, each cut said with `…`. `in` is how deep it is now, and `full` that `total` was reached, after which nothing more
 * is written or walked. Each file of a split program that uses them has its own, and each is called, not copied where it's called, which
 * kept a server's code for each type of error it logs to a third. */
/* A single-translation-unit release can already have the runtime's copy. */
#ifndef SLOPPY_CUT_INCLUDED
#define SLOPPY_CUT_INCLUDED
#define SL_CUT __attribute__((noinline, unused))

typedef struct SlCut {
    int64_t depth, items, chars, total, in;
    bool full;
} SlCut;

/* `debug` with limits, where one that isn't given is `INT64_MAX`, and one below nought is nought. */
static inline void sl_cut_start(SlCut *c, int64_t depth, int64_t items, int64_t chars, int64_t total) {
    c->depth = depth < 0 ? 0 : depth;
    c->items = items < 0 ? 0 : items;
    c->chars = chars < 0 ? 0 : chars;
    c->total = total < 0 ? 0 : total;
    c->in = 0;
    c->full = false;
}

/* Past `total` bytes, what's written is cut at the last whole character before it, and `…` said in its place. */
static SL_CUT void sl_cut_over(SlBuilder *b, SlCut *c) {
    if (c->full || b->len <= c->total) return;
    int64_t at = c->total;
    while (at > 0 && ((unsigned char)b->bytes[at] & 0xC0) == 0x80) at--;
    b->len = at;
    sl_b_text(b, "…");
    c->full = true;
}

static SL_CUT void sl_cut_text(SlBuilder *b, SlCut *c, const char *text) {
    if (c->full) return;
    sl_b_text(b, text);
    sl_cut_over(b, c);
}

/* How many bytes `s`'s first `n` characters are. */
static inline int64_t sl_cut_chars(const SlString *s, int64_t n) {
    int64_t at = 0;
    for (; at < s->len; at++) {
        if (((unsigned char)s->bytes[at] & 0xC0) == 0x80) continue;
        if (n-- == 0) break;
    }
    return at;
}

/* No more of a string than `chars` characters, or than is left of `total`, so a long one is never copied. */
static inline int64_t sl_cut_most(const SlBuilder *b, const SlCut *c) {
    int64_t room = c->total - b->len;
    return room < c->chars ? room : c->chars;
}

/* A string as itself, as `debug` shows one that isn't inside anything. */
static SL_CUT void sl_cut_string(SlBuilder *b, SlCut *c, const SlString *s) {
    if (c->full) return;
    int64_t end = sl_cut_chars(s, sl_cut_most(b, c));
    sl_b_bytes(b, s->bytes, end);
    if (end < s->len) sl_b_text(b, "…");
    sl_cut_over(b, c);
}

/* A string inside another value, quoted as `sl_b_quoted` does, with `…` inside the quotes where it's cut. */
static SL_CUT void sl_cut_quoted(SlBuilder *b, SlCut *c, const SlString *s) {
    if (c->full) return;
    SlString part = *s;
    part.len = sl_cut_chars(s, sl_cut_most(b, c));
    sl_b_quoted(b, &part);
    if (part.len < s->len) {
        b->len--;
        sl_b_text(b, "…\"");
    }
    sl_cut_over(b, c);
}

/* Into a value inside another, after `open`, which has its name in it, as `Quiet { `, unless that's already `depth` deep, when it's `…` and
 * `close`, and false. */
static SL_CUT bool sl_cut_open(SlBuilder *b, SlCut *c, const char *open, const char *close) {
    sl_cut_text(b, c, open);
    if (c->full) return false;
    if (c->in >= c->depth) {
        sl_cut_text(b, c, "…");
        sl_cut_text(b, c, close);
        return false;
    }
    c->in++;
    return true;
}

static inline void sl_cut_close(SlBuilder *b, SlCut *c, const char *close) {
    c->in--;
    sl_cut_text(b, c, close);
}

/* Whether the `at`th item of a list, a map or a record is shown, after `before`, as `, n: `: not past `items`, where `…` is said, nor once
 * `total` is reached. So a value is only walked while it's being written. */
static SL_CUT bool sl_cut_next(SlBuilder *b, SlCut *c, int64_t at, const char *before) {
    if (c->full) return false;
    if (at >= c->items) {
        sl_cut_text(b, c, at > 0 ? ", …" : "…");
        return false;
    }
    sl_cut_text(b, c, before);
    return !c->full;
}

/* A record's field for `sl_cut_record`: how far into the record it is, and how it's written: as a string, an `int`, the `..` of a C
 * struct's rest, which is only its name, or, from `SL_CUT_BY` on, by the record's `how - SL_CUT_BY`th function, given where it is. Both
 * are 32 bits, and codegen.odin's `cut_record` has C check each table fits them, so neither wraps for any record. */
enum { SL_CUT_QUOTED, SL_CUT_INT, SL_CUT_REST, SL_CUT_BY };
typedef struct SlCutField {
    uint32_t at, how;
} SlCutField;

/* A record, as `Quiet { a: 1, b: "x" }`, from its table: `names` is what opens it, then what's before each field, each after the NUL of
 * the one before. codegen.odin's `cut_record` makes the table, so a type costs that and a call, not a function's worth of calls. */
static SL_CUT void sl_cut_record(SlBuilder *b, SlCut *c, const char *record, const char *names, const SlCutField *fields, int64_t n, void (*const *by)(SlBuilder *, SlCut *, const void *)) {
    if (!sl_cut_open(b, c, names, " }")) return;
    const char *before = names;
    for (int64_t i = 0; i < n; i++) {
        before += strlen(before) + 1;
        if (!sl_cut_next(b, c, i, before)) break;
        const void *at = record + fields[i].at;
        uint32_t how = fields[i].how;
        if (how >= SL_CUT_BY) by[how - SL_CUT_BY](b, c, at);
        else if (how == SL_CUT_QUOTED) sl_cut_quoted(b, c, *(SlString *const *)at);
        else if (how == SL_CUT_INT) {
            sl_b_int(b, *(const int64_t *)at);
            sl_cut_over(b, c);
        }
    }
    sl_cut_close(b, c, " }");
}

/* `debug` with limits of a value that `write` writes, as codegen.odin makes one for each type. */
static SL_CUT SlString *sl_cut_debug(void (*write)(SlBuilder *, SlCut *, const void *), const void *value, int64_t depth, int64_t items, int64_t chars, int64_t total) {
    SlBuilder b;
    sl_b_init(&b);
    SlCut c;
    sl_cut_start(&c, depth, items, chars, total);
    write(&b, &c, value);
    return sl_b_finish(&b);
}
#endif
