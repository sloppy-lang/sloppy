/*
 * The C half of `import std/regex`. A pattern is parsed to a tree and compiled to instructions for a Pike VM, which follows every way a match could go at once, so
 * no pattern can take exponential time on any text. That's why there are no backreferences or lookaround. Patterns come from Sloppy strings, so they're valid UTF-8.
 */
#include "sl_regex.h"

#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { MAX_INSTS = 20000, MAX_REPEAT = 1000, MAX_DEPTH = 100, MAX_GROUPS = 1000, UNBOUNDED = -1, MAX_RUNE = 0x10FFFF };
enum { OP_CHAR, OP_CHAR_FOLD, OP_ANY, OP_ANY_BUT_LINE, OP_CLASS, OP_MATCH, OP_JUMP, OP_SPLIT, OP_SAVE, OP_ASSERT };
enum { AT_TEXT_START, AT_TEXT_END, AT_LINE_START, AT_LINE_END, AT_WORD_EDGE, AT_NOT_WORD_EDGE };
enum { FLAG_FOLD = 1, FLAG_MULTILINE = 2, FLAG_DOT_ALL = 4 };

/* A program is inside a string, which needn't be aligned for these. */
typedef struct __attribute__((packed)) Inst {
    uint32_t op, x, y;
} Inst;
typedef struct __attribute__((packed)) Range {
    uint32_t lo, hi;
} Range;
typedef struct __attribute__((packed)) Header {
    uint32_t insts, groups, ranges, prefix, starts_at_start, names; /* then that many instructions, ranges, bytes of prefix and bytes of names */
} Header;

typedef enum Kind { N_EMPTY, N_CHAR, N_ANY, N_CLASS, N_ASSERT, N_CAT, N_ALT, N_REPEAT, N_GROUP } Kind;

typedef struct Node Node;
struct Node {
    Kind kind;
    bool flag; /* N_CHAR: ignoring case. N_ANY: including line breaks. N_REPEAT: lazy */
    uint32_t value; /* N_CHAR: the character. N_ASSERT: which. N_GROUP: its number */
    int min, max, count; /* N_REPEAT's bounds. `count`, of `kids` or `ranges` */
    int placed; /* N_CLASS: where its ranges are in the program, or -1 */
    Node **kids;
    Range *ranges;
};

typedef struct Chunk {
    struct Chunk *next;
    char bytes[];
} Chunk;

typedef struct Parser {
    const char *text;
    int64_t at, length;
    int flags, groups, depth;
    Chunk *chunks;
    char *names;
    size_t names_size;
    jmp_buf out;
    Inst *insts;
    int inst_count;
    Range *ranges;
    int range_count, range_capacity;
} Parser;

typedef struct Set {
    Range *items;
    int count, capacity;
} Set;

static _Thread_local char error_text[256];

__attribute__((noreturn)) __attribute__((format(printf, 2, 3))) static void refuse(Parser *p, const char *format, ...) {
    va_list args;
    va_start(args, format);
    vsnprintf(error_text, sizeof error_text, format, args);
    va_end(args);
    longjmp(p->out, 1);
}

static void *arena(Parser *p, size_t size) {
    Chunk *chunk = malloc(sizeof(Chunk) + size);
    if (!chunk) sl_panic("regex", "out of memory");
    chunk->next = p->chunks;
    p->chunks = chunk;
    return chunk->bytes;
}

static Node *node(Parser *p, Kind kind) {
    Node *n = arena(p, sizeof *n);
    memset(n, 0, sizeof *n);
    n->kind = kind;
    n->placed = -1;
    return n;
}

static uint32_t decode(const char *text, int64_t length, int64_t at, int *width) {
    const unsigned char *s = (const unsigned char *)text + at;
    const int64_t left = length - at;
    const unsigned char c = s[0];
    if (c < 0x80) {
        *width = 1;
        return c;
    }
    if (c >= 0xF0 && left >= 4) {
        *width = 4;
        return (uint32_t)(c & 7) << 18 | (uint32_t)(s[1] & 63) << 12 | (uint32_t)(s[2] & 63) << 6 | (s[3] & 63);
    }
    if (c >= 0xE0 && left >= 3) {
        *width = 3;
        return (uint32_t)(c & 15) << 12 | (uint32_t)(s[1] & 63) << 6 | (s[2] & 63);
    }
    if (c >= 0xC0 && left >= 2) {
        *width = 2;
        return (uint32_t)(c & 31) << 6 | (s[1] & 63);
    }
    *width = 1; /* only `Bytes` could get here, and each stray byte is one character */
    return c;
}

static int encode(uint32_t rune, char *out) {
    if (rune < 0x80) {
        out[0] = (char)rune;
        return 1;
    }
    if (rune < 0x800) {
        out[0] = (char)(0xC0 | rune >> 6);
        out[1] = (char)(0x80 | (rune & 63));
        return 2;
    }
    if (rune < 0x10000) {
        out[0] = (char)(0xE0 | rune >> 12);
        out[1] = (char)(0x80 | (rune >> 6 & 63));
        out[2] = (char)(0x80 | (rune & 63));
        return 3;
    }
    out[0] = (char)(0xF0 | rune >> 18);
    out[1] = (char)(0x80 | (rune >> 12 & 63));
    out[2] = (char)(0x80 | (rune >> 6 & 63));
    out[3] = (char)(0x80 | (rune & 63));
    return 4;
}

static bool is_one_of(char c, const char *these) { return c != 0 && strchr(these, c) != NULL; } /* the NUL that ends `these` isn't one of them */
static bool more(const Parser *p) { return p->at < p->length; }
static char peek(const Parser *p) { return more(p) ? p->text[p->at] : 0; }
static bool looking_at(const Parser *p, const char *what) {
    const int64_t size = (int64_t)strlen(what);
    return p->length - p->at >= size && memcmp(p->text + p->at, what, (size_t)size) == 0;
}

static uint32_t next_rune(Parser *p) {
    int width;
    const uint32_t rune = decode(p->text, p->length, p->at, &width);
    p->at += width;
    return rune;
}

/* In the arena, so refusing a pattern partway through has nothing to clean up. */
static void set_add(Parser *p, Set *set, uint32_t lo, uint32_t hi) {
    if (set->count == set->capacity) {
        set->capacity = set->capacity ? set->capacity * 2 : 8;
        Range *grown = arena(p, sizeof(Range) * (size_t)set->capacity);
        if (set->count) memcpy(grown, set->items, sizeof(Range) * (size_t)set->count);
        set->items = grown;
    }
    set->items[set->count++] = (Range){lo, hi};
}

static int compare_ranges(const void *a, const void *b) {
    const uint32_t x = ((const Range *)a)->lo, y = ((const Range *)b)->lo;
    return x < y ? -1 : x > y;
}

static void set_tidy(Set *set) {
    if (set->count == 0) return;
    qsort(set->items, (size_t)set->count, sizeof(Range), compare_ranges);
    int kept = 0;
    for (int i = 1; i < set->count; i++) {
        const Range r = set->items[i];
        if (r.lo <= set->items[kept].hi + 1) {
            if (r.hi > set->items[kept].hi) set->items[kept].hi = r.hi;
        } else {
            set->items[++kept] = r;
        }
    }
    set->count = kept + 1;
}

/* Everything that's not in it, which is left in order and tidy. */
static void set_invert(Parser *p, Set *set) {
    set_tidy(set);
    Set out = {0};
    uint32_t from = 0;
    for (int i = 0; i < set->count; i++) {
        if (set->items[i].lo > from) set_add(p, &out, from, set->items[i].lo - 1);
        from = set->items[i].hi + 1;
    }
    if (from <= MAX_RUNE) set_add(p, &out, from, MAX_RUNE);
    *set = out;
}

/* An ASCII letter in either case is both. Only ASCII, as folding the rest of Unicode needs tables a program using this shouldn't have to carry. */
static void set_fold(Parser *p, Set *set) {
    const int before = set->count;
    for (int i = 0; i < before; i++) {
        const Range r = set->items[i];
        if (r.lo <= 'z' && r.hi >= 'a') set_add(p, set, (r.lo < 'a' ? 'a' : r.lo) - 32, (r.hi > 'z' ? 'z' : r.hi) - 32);
        if (r.lo <= 'Z' && r.hi >= 'A') set_add(p, set, (r.lo < 'A' ? 'A' : r.lo) + 32, (r.hi > 'Z' ? 'Z' : r.hi) + 32);
    }
}

static void add_perl_class(Parser *p, Set *set, char which) {
    Set own = {0};
    const char lower = (char)(which | 32);
    if (lower == 'd') {
        set_add(p, &own, '0', '9');
    } else if (lower == 'w') {
        set_add(p, &own, '0', '9');
        set_add(p, &own, 'A', 'Z');
        set_add(p, &own, '_', '_');
        set_add(p, &own, 'a', 'z');
    } else {
        set_add(p, &own, '\t', '\r');
        set_add(p, &own, ' ', ' ');
    }
    if (which != lower) set_invert(p, &own);
    for (int i = 0; i < own.count; i++) set_add(p, set, own.items[i].lo, own.items[i].hi);
}

static Node *class_node(Parser *p, Set *set, bool negated) {
    if (p->flags & FLAG_FOLD) set_fold(p, set);
    if (negated) set_invert(p, set);
    else set_tidy(set);
    Node *n = node(p, N_CLASS);
    n->count = set->count;
    n->ranges = arena(p, sizeof(Range) * (size_t)(set->count + 1));
    if (set->count) memcpy(n->ranges, set->items, sizeof(Range) * (size_t)set->count);
    return n;
}

static int hex_value(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static uint32_t parse_hex(Parser *p) {
    uint32_t value = 0;
    if (peek(p) == '{') {
        p->at++;
        int digits = 0;
        while (more(p) && peek(p) != '}') {
            const int digit = hex_value(peek(p));
            if (digit < 0 || ++digits > 6) refuse(p, "at byte %lld: `\\x{...}` takes up to 6 hex digits", (long long)p->at);
            value = value * 16 + (uint32_t)digit;
            p->at++;
        }
        if (!more(p) || digits == 0) refuse(p, "at byte %lld: `\\x{` needs hex digits and a `}`", (long long)p->at);
        p->at++;
    } else {
        for (int i = 0; i < 2; i++) {
            const int digit = hex_value(peek(p));
            if (digit < 0) refuse(p, "at byte %lld: `\\x` takes 2 hex digits, or `\\x{...}`", (long long)p->at);
            value = value * 16 + (uint32_t)digit;
            p->at++;
        }
    }
    if (value > MAX_RUNE || (value >= 0xD800 && value <= 0xDFFF)) refuse(p, "at byte %lld: that's not a character", (long long)p->at);
    return value;
}

/* An escape that stands for one character, the same inside a class and out. */
static uint32_t parse_escaped_rune(Parser *p) {
    if (!more(p)) refuse(p, "there's nothing after the `\\` at the end");
    const int64_t at = p->at;
    const char c = peek(p);
    if (c >= '1' && c <= '9') refuse(p, "at byte %lld: there are no backreferences, which is what keeps matching linear", (long long)at);
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '0') {
        p->at++;
        switch (c) {
        case 'n': return '\n';
        case 't': return '\t';
        case 'r': return '\r';
        case 'f': return '\f';
        case 'v': return '\v';
        case 'a': return 7;
        case 'x': return parse_hex(p);
        case 'p':
        case 'P': refuse(p, "at byte %lld: Unicode properties aren't supported, so write the ranges, as `[\\x{370}-\\x{3FF}]`", (long long)at);
        default: refuse(p, "at byte %lld: `\\%c` isn't an escape here", (long long)at, c);
        }
    }
    return next_rune(p); /* punctuation, or anything that isn't ASCII, is itself */
}

static Node *parse_class(Parser *p) {
    const int64_t opened = p->at - 1;
    const bool negated = peek(p) == '^';
    if (negated) p->at++;
    Set set = {0};
    bool first = true;
    for (;;) {
        if (!more(p)) refuse(p, "the `[` at byte %lld is never closed", (long long)opened);
        if (peek(p) == ']' && !first) break;
        first = false;
        if (looking_at(p, "[:")) refuse(p, "at byte %lld: POSIX classes aren't supported, so write the ranges, as `[a-zA-Z]`", (long long)p->at);
        if (peek(p) == '\\' && p->at + 1 < p->length && is_one_of(p->text[p->at + 1], "dDwWsS")) {
            add_perl_class(p, &set, p->text[p->at + 1]);
            p->at += 2;
            continue;
        }
        uint32_t lo;
        if (peek(p) == '\\') {
            p->at++;
            lo = parse_escaped_rune(p);
        } else {
            lo = next_rune(p);
        }
        uint32_t hi = lo;
        if (peek(p) == '-' && p->at + 1 < p->length && p->text[p->at + 1] != ']') {
            p->at++;
            if (peek(p) == '\\') {
                p->at++;
                hi = parse_escaped_rune(p);
            } else {
                hi = next_rune(p);
            }
            if (hi < lo) refuse(p, "at byte %lld: this range goes backwards", (long long)p->at);
        }
        set_add(p, &set, lo, hi);
    }
    p->at++;
    return class_node(p, &set, negated);
}

static Node *assertion(Parser *p, uint32_t which) {
    Node *n = node(p, N_ASSERT);
    n->value = which;
    return n;
}

static Node *char_node(Parser *p, uint32_t rune) {
    Node *n = node(p, N_CHAR);
    const bool letter = (rune >= 'a' && rune <= 'z') || (rune >= 'A' && rune <= 'Z');
    n->flag = letter && (p->flags & FLAG_FOLD);
    n->value = n->flag ? (rune | 32) : rune;
    return n;
}

static Node *parse_alternation(Parser *p);

static void parse_flags(Parser *p, int *flags) {
    bool on = true;
    while (more(p) && peek(p) != ')' && peek(p) != ':') {
        const char c = peek(p);
        int flag = 0;
        if (c == '-') {
            on = false;
        } else if (c == 'i') {
            flag = FLAG_FOLD;
        } else if (c == 'm') {
            flag = FLAG_MULTILINE;
        } else if (c == 's') {
            flag = FLAG_DOT_ALL;
        } else {
            int size = 1; /* the whole character, which may be more than this byte, so the message is still text */
            while (p->at + size < p->length && ((unsigned char)p->text[p->at + size] & 0xC0) == 0x80) size++;
            refuse(p, "at byte %lld: `%.*s` isn't a flag here, which can be i, m or s", (long long)p->at, size, p->text + p->at);
        }
        if (on) *flags |= flag;
        else *flags &= ~flag;
        p->at++;
    }
    if (!more(p)) refuse(p, "the flags at byte %lld are never closed", (long long)p->at);
}

static void add_name(Parser *p, const char *name, size_t size) {
    /* Written in order, so each group from 1 up has a string here, and it's empty if it has no name. */
    const size_t needed = p->names_size + size + 1;
    p->names = realloc(p->names, needed);
    if (!p->names) sl_panic("regex", "out of memory");
    memcpy(p->names + p->names_size, name, size);
    p->names[needed - 1] = 0;
    p->names_size = needed;
}

static bool name_is_taken(const Parser *p, const char *name, size_t size) {
    for (size_t at = 0; at < p->names_size;) {
        const size_t here = strlen(p->names + at);
        if (here == size && memcmp(p->names + at, name, size) == 0) return true;
        at += here + 1;
    }
    return false;
}

static Node *parse_group(Parser *p) {
    const int64_t opened = p->at - 1;
    if (++p->depth > MAX_DEPTH) refuse(p, "at byte %lld: groups are nested too deeply", (long long)opened);
    const int outer = p->flags;
    int number = -1;
    const char *name = "";
    size_t name_size = 0;
    if (looking_at(p, "?=") || looking_at(p, "?!") || looking_at(p, "?<=") || looking_at(p, "?<!")) {
        refuse(p, "at byte %lld: there's no lookaround, which is what keeps matching linear", (long long)opened);
    }
    if (looking_at(p, "?P<") || looking_at(p, "?<")) {
        p->at += looking_at(p, "?P<") ? 3 : 2;
        name = p->text + p->at;
        while (more(p) && peek(p) != '>') {
            const char c = peek(p);
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_')) {
                refuse(p, "at byte %lld: a group's name is letters, digits and `_`", (long long)p->at);
            }
            p->at++;
            name_size++;
        }
        if (!more(p) || name_size == 0) refuse(p, "the name at byte %lld needs something in it and a `>`", (long long)opened);
        if (name_is_taken(p, name, name_size)) refuse(p, "at byte %lld: there are two groups called `%.*s`", (long long)opened, (int)name_size, name);
        p->at++;
        number = 0;
    } else if (peek(p) == '?') {
        p->at++;
        int flags = p->flags;
        parse_flags(p, &flags);
        p->flags = flags;
        if (peek(p) == ')') { /* `(?i)`: from here to the end of the group this is in, so it's not put back */
            p->at++;
            p->depth--;
            return node(p, N_EMPTY);
        }
        p->at++; /* the `:` */
    } else {
        number = 0;
    }
    if (number == 0) {
        if (++p->groups > MAX_GROUPS) refuse(p, "at byte %lld: that's too many groups", (long long)opened);
        number = p->groups;
        add_name(p, name, name_size);
    }
    Node *inside = parse_alternation(p);
    if (peek(p) != ')' || !more(p)) refuse(p, "the `(` at byte %lld is never closed", (long long)opened);
    p->at++;
    p->flags = outer;
    p->depth--;
    if (number < 0) return inside;
    Node *n = node(p, N_GROUP);
    n->value = (uint32_t)number;
    n->kids = arena(p, sizeof(Node *));
    n->kids[0] = inside;
    n->count = 1;
    return n;
}

static Node *parse_atom(Parser *p) {
    const int64_t at = p->at;
    const char c = peek(p);
    switch (c) {
    case '(':
        p->at++;
        return parse_group(p);
    case '[':
        p->at++;
        return parse_class(p);
    case '.': {
        p->at++;
        Node *n = node(p, N_ANY);
        n->flag = (p->flags & FLAG_DOT_ALL) != 0;
        return n;
    }
    case '^':
        p->at++;
        return assertion(p, (p->flags & FLAG_MULTILINE) ? AT_LINE_START : AT_TEXT_START);
    case '$':
        p->at++;
        return assertion(p, (p->flags & FLAG_MULTILINE) ? AT_LINE_END : AT_TEXT_END);
    case '*':
    case '+':
    case '?':
        refuse(p, "at byte %lld: `%c` has nothing to repeat, so write `\\%c` for the character", (long long)at, c, c);
    case '\\': {
        p->at++;
        const char e = peek(p);
        if (more(p) && is_one_of(e, "dDwWsS")) {
            p->at++;
            Set set = {0};
            add_perl_class(p, &set, e);
            return class_node(p, &set, false);
        }
        if (more(p) && is_one_of(e, "bBAz")) {
            p->at++;
            return assertion(p, e == 'b' ? AT_WORD_EDGE : e == 'B' ? AT_NOT_WORD_EDGE : e == 'A' ? AT_TEXT_START : AT_TEXT_END);
        }
        return char_node(p, parse_escaped_rune(p));
    }
    default:
        return char_node(p, next_rune(p));
    }
}

/* `{2}`, `{2,}` or `{2,5}` at `at`, and anything else starting with a brace is just a brace. */
static bool parse_bounds(Parser *p, int *min, int *max) {
    int64_t at = p->at + 1;
    int value = 0, digits = 0;
    while (at < p->length && p->text[at] >= '0' && p->text[at] <= '9') {
        if (value <= MAX_REPEAT) value = value * 10 + (p->text[at] - '0');
        at++;
        digits++;
    }
    if (digits == 0) return false;
    *min = *max = value;
    if (at < p->length && p->text[at] == ',') {
        at++;
        value = 0;
        digits = 0;
        while (at < p->length && p->text[at] >= '0' && p->text[at] <= '9') {
            if (value <= MAX_REPEAT) value = value * 10 + (p->text[at] - '0');
            at++;
            digits++;
        }
        *max = digits ? value : UNBOUNDED;
    }
    if (at >= p->length || p->text[at] != '}') return false;
    if (*min > MAX_REPEAT || *max > MAX_REPEAT) refuse(p, "at byte %lld: a repeat can be up to %d", (long long)p->at, MAX_REPEAT);
    if (*max != UNBOUNDED && *max < *min) refuse(p, "at byte %lld: this repeat's bounds are backwards", (long long)p->at);
    p->at = at + 1;
    return true;
}

static bool at_quantifier(Parser *p, int *min, int *max) {
    switch (peek(p)) {
    case '*':
        p->at++;
        *min = 0;
        *max = UNBOUNDED;
        return true;
    case '+':
        p->at++;
        *min = 1;
        *max = UNBOUNDED;
        return true;
    case '?':
        p->at++;
        *min = 0;
        *max = 1;
        return true;
    case '{': return parse_bounds(p, min, max);
    default: return false;
    }
}

static Node *parse_repeat(Parser *p) {
    Node *atom = parse_atom(p);
    int min, max;
    if (!more(p) || !at_quantifier(p, &min, &max)) return atom;
    Node *n = node(p, N_REPEAT);
    n->min = min;
    n->max = max;
    n->flag = peek(p) == '?' && more(p);
    if (n->flag) p->at++;
    n->kids = arena(p, sizeof(Node *));
    n->kids[0] = atom;
    n->count = 1;
    int ignored_min, ignored_max;
    const int64_t at = p->at;
    if (more(p) && at_quantifier(p, &ignored_min, &ignored_max)) refuse(p, "at byte %lld: this repeats a repeat, so put the first in a group, as `(?:a+)*`", (long long)at);
    return n;
}

static Node *list_node(Parser *p, Kind kind, Node **items, int count) {
    Node *n = node(p, kind);
    n->count = count;
    n->kids = arena(p, sizeof(Node *) * (size_t)(count + 1));
    if (count) memcpy(n->kids, items, sizeof(Node *) * (size_t)count);
    return n;
}

static Node *parse_sequence(Parser *p) {
    Node **items = NULL;
    int count = 0, capacity = 0;
    while (more(p) && peek(p) != '|' && peek(p) != ')') {
        Node *item = parse_repeat(p);
        if (count == capacity) {
            capacity = capacity ? capacity * 2 : 8;
            Node **grown = arena(p, sizeof(Node *) * (size_t)capacity);
            if (count) memcpy(grown, items, sizeof(Node *) * (size_t)count);
            items = grown;
        }
        items[count++] = item;
    }
    if (count == 0) return node(p, N_EMPTY);
    return count == 1 ? items[0] : list_node(p, N_CAT, items, count);
}

static Node *parse_alternation(Parser *p) {
    Node *first = parse_sequence(p);
    if (peek(p) != '|' || !more(p)) return first;
    Node **items = arena(p, sizeof(Node *) * 8);
    int count = 1, capacity = 8;
    items[0] = first;
    while (more(p) && peek(p) == '|') {
        p->at++;
        Node *item = parse_sequence(p);
        if (count == capacity) {
            capacity *= 2;
            Node **grown = arena(p, sizeof(Node *) * (size_t)capacity);
            memcpy(grown, items, sizeof(Node *) * (size_t)count);
            items = grown;
        }
        items[count++] = item;
    }
    return list_node(p, N_ALT, items, count);
}

static uint32_t emit(Parser *p, uint32_t op, uint32_t x, uint32_t y) {
    if (p->inst_count == MAX_INSTS) refuse(p, "this pattern is too big, as its repeats multiply out to more than %d steps", MAX_INSTS);
    p->insts[p->inst_count] = (Inst){op, x, y};
    return (uint32_t)p->inst_count++;
}

static void place_ranges(Parser *p, Node *n) {
    if (n->placed >= 0) return;
    if (p->range_count + n->count > p->range_capacity) {
        p->range_capacity = (p->range_count + n->count) * 2;
        p->ranges = realloc(p->ranges, sizeof(Range) * (size_t)p->range_capacity);
        if (!p->ranges) sl_panic("regex", "out of memory");
    }
    if (n->count) memcpy(p->ranges + p->range_count, n->ranges, sizeof(Range) * (size_t)n->count);
    n->placed = p->range_count;
    p->range_count += n->count;
}

static void split_targets(Inst *inst, uint32_t body, uint32_t leave, bool lazy) {
    inst->x = lazy ? leave : body;
    inst->y = lazy ? body : leave;
}

static bool nullable(const Node *n) { /* whether it can match without using up a character */
    switch (n->kind) {
    case N_EMPTY:
    case N_ASSERT: return true;
    case N_CHAR:
    case N_ANY:
    case N_CLASS: return false;
    case N_GROUP: return nullable(n->kids[0]);
    case N_REPEAT: return n->min == 0 || nullable(n->kids[0]);
    case N_ALT:
        for (int i = 0; i < n->count; i++) {
            if (nullable(n->kids[i])) return true;
        }
        return false;
    case N_CAT:
        for (int i = 0; i < n->count; i++) {
            if (!nullable(n->kids[i])) return false;
        }
        return true;
    }
    return false;
}

static void generate(Parser *p, Node *n) {
    switch (n->kind) {
    case N_EMPTY: break;
    case N_CHAR: emit(p, n->flag ? OP_CHAR_FOLD : OP_CHAR, n->value, 0); break;
    case N_ANY: emit(p, n->flag ? OP_ANY : OP_ANY_BUT_LINE, 0, 0); break;
    case N_CLASS:
        place_ranges(p, n);
        emit(p, OP_CLASS, (uint32_t)n->placed, (uint32_t)n->count);
        break;
    case N_ASSERT: emit(p, OP_ASSERT, n->value, 0); break;
    case N_CAT:
        for (int i = 0; i < n->count; i++) generate(p, n->kids[i]);
        break;
    case N_ALT: {
        uint32_t *jumps = arena(p, sizeof(uint32_t) * (size_t)n->count);
        for (int i = 0; i < n->count - 1; i++) {
            const uint32_t split = emit(p, OP_SPLIT, 0, 0);
            generate(p, n->kids[i]);
            jumps[i] = emit(p, OP_JUMP, 0, 0);
            split_targets(&p->insts[split], split + 1, (uint32_t)p->inst_count, false);
        }
        generate(p, n->kids[n->count - 1]);
        for (int i = 0; i < n->count - 1; i++) p->insts[jumps[i]].x = (uint32_t)p->inst_count;
        break;
    }
    case N_GROUP:
        emit(p, OP_SAVE, n->value * 2, 0);
        generate(p, n->kids[0]);
        emit(p, OP_SAVE, n->value * 2 + 1, 0);
        break;
    case N_REPEAT: {
        if (n->max == UNBOUNDED && (n->min > 0 || nullable(n->kids[0]))) {
            /* `x+` is one copy that loops back to itself. With a split first, `x*` for an `x` that can match nothing is `(x+)?`, or that empty way round
             * the loop would be seen as already visited, and whatever comes after it in `x` would be preferred to what's before it. */
            const int skip = n->min == 0 ? (int)emit(p, OP_SPLIT, 0, 0) : -1;
            for (int i = 1; i < n->min; i++) generate(p, n->kids[0]);
            const uint32_t body = (uint32_t)p->inst_count;
            generate(p, n->kids[0]);
            const uint32_t split = emit(p, OP_SPLIT, 0, 0);
            split_targets(&p->insts[split], body, (uint32_t)p->inst_count, n->flag);
            if (skip >= 0) split_targets(&p->insts[skip], (uint32_t)skip + 1, (uint32_t)p->inst_count, n->flag);
            break;
        }
        for (int i = 0; i < n->min; i++) generate(p, n->kids[0]);
        if (n->max == UNBOUNDED) {
            const uint32_t split = emit(p, OP_SPLIT, 0, 0);
            generate(p, n->kids[0]);
            emit(p, OP_JUMP, split, 0);
            split_targets(&p->insts[split], split + 1, (uint32_t)p->inst_count, n->flag);
        } else if (n->max > n->min) {
            const int optional = n->max - n->min;
            uint32_t *splits = arena(p, sizeof(uint32_t) * (size_t)optional);
            for (int i = 0; i < optional; i++) {
                splits[i] = emit(p, OP_SPLIT, 0, 0);
                generate(p, n->kids[0]);
            }
            for (int i = 0; i < optional; i++) split_targets(&p->insts[splits[i]], splits[i] + 1, (uint32_t)p->inst_count, n->flag);
        }
        break;
    }
    }
}

/* What every match has to start with, so most of a long text can be skipped by `memmem`. */
static int literal_prefix(Node *root, char *out, int capacity) {
    Node **items = root->kind == N_CAT ? root->kids : &root;
    const int count = root->kind == N_CAT ? root->count : 1;
    int size = 0;
    for (int i = 0; i < count; i++) {
        if (items[i]->kind != N_CHAR || items[i]->flag || size + 4 > capacity) break;
        size += encode(items[i]->value, out + size);
    }
    return size;
}

static bool starts_at_text_start(Node *root) {
    Node *first = root->kind == N_CAT ? root->kids[0] : root;
    return first->kind == N_ASSERT && first->value == AT_TEXT_START;
}

SlString *sl_regex_compile(const SlString *pattern) {
    Parser p = {.text = pattern->bytes, .length = pattern->len};
    SlString *program = NULL;
    p.insts = malloc(sizeof(Inst) * MAX_INSTS);
    if (!p.insts) sl_panic("regex", "out of memory");
    if (setjmp(p.out) == 0) {
        Node *root = parse_alternation(&p);
        if (more(&p)) refuse(&p, "the `)` at byte %lld was never opened", (long long)p.at);
        emit(&p, OP_SAVE, 0, 0);
        generate(&p, root);
        emit(&p, OP_SAVE, 1, 0);
        emit(&p, OP_MATCH, 0, 0);
        char prefix[256];
        const int prefix_size = literal_prefix(root, prefix, (int)sizeof prefix);
        const Header header = {(uint32_t)p.inst_count, (uint32_t)p.groups, (uint32_t)p.range_count, (uint32_t)prefix_size, starts_at_text_start(root), (uint32_t)p.names_size};
        const size_t insts = sizeof(Inst) * (size_t)p.inst_count, ranges = sizeof(Range) * (size_t)p.range_count;
        const size_t size = sizeof header + insts + ranges + (size_t)prefix_size + p.names_size;
        char *block = malloc(size + 1), *to = block;
        if (!block) sl_panic("regex", "out of memory");
        memcpy(to, &header, sizeof header);
        to += sizeof header;
        memcpy(to, p.insts, insts);
        to += insts;
        if (ranges) memcpy(to, p.ranges, ranges);
        to += ranges;
        memcpy(to, prefix, (size_t)prefix_size);
        to += prefix_size;
        if (p.names_size) memcpy(to, p.names, p.names_size);
        program = sl_string_copy(block, (int64_t)size);
        free(block);
    }
    while (p.chunks) {
        Chunk *next = p.chunks->next;
        free(p.chunks);
        p.chunks = next;
    }
    free(p.names);
    free(p.insts);
    free(p.ranges);
    return program;
}

SlString *sl_regex_error(void) { return sl_string_copy_valid(error_text, (int64_t)strlen(error_text)); } /* valid even where the buffer cut a character */

static Header header_of(const SlString *program) {
    Header h;
    memcpy(&h, program->bytes, sizeof h);
    return h;
}

int64_t sl_regex_groups(const SlString *program) { return header_of(program).groups; }

SlString *sl_regex_name(const SlString *program, int64_t group) {
    const Header h = header_of(program);
    const char *name = program->bytes + sizeof h + sizeof(Inst) * h.insts + sizeof(Range) * h.ranges + h.prefix;
    for (int64_t i = 1; i < group; i++) name += strlen(name) + 1;
    return *name ? sl_string_copy(name, (int64_t)strlen(name)) : NULL;
}

/* Whether a match can get to the end without going through the group's start. Every step is taken as possible, an assertion included, so this
 * says yes for a few groups that can't be skipped, as in `$x|(a)`, and never no for one that can. */
bool sl_regex_can_skip(const SlString *program, int64_t group) {
    const Header h = header_of(program);
    const char *insts = program->bytes + sizeof h;
    bool *seen = calloc(h.insts + 1, 1);
    uint32_t *todo = malloc(sizeof(uint32_t) * (h.insts + 1));
    if (!seen || !todo) sl_panic("regex", "out of memory");
    uint32_t count = 0;
    bool skipped = false;
    todo[count++] = 0;
    seen[0] = true;
    while (count > 0 && !skipped) {
        const uint32_t pc = todo[--count];
        Inst inst;
        memcpy(&inst, insts + sizeof(Inst) * pc, sizeof inst);
        uint32_t next[2] = {pc + 1, UINT32_MAX};
        switch (inst.op) {
        case OP_MATCH: skipped = true; continue;
        case OP_JUMP: next[0] = inst.x; break;
        case OP_SPLIT: next[0] = inst.x, next[1] = inst.y; break;
        case OP_SAVE:
            if (inst.x == (uint32_t)group * 2) continue;
            break;
        default: break;
        }
        for (int i = 0; i < 2; i++) {
            if (next[i] < h.insts && !seen[next[i]]) {
                seen[next[i]] = true;
                todo[count++] = next[i];
            }
        }
    }
    free(seen);
    free(todo);
    return skipped;
}

typedef struct List {
    uint32_t count;
    uint32_t *threads; /* in priority order */
    uint64_t *marks; /* the last step that's been at each instruction */
    int64_t *saves; /* `save_count` for each thread */
} List;

typedef struct Pending {
    int32_t pc, slot; /* a `slot` of 0 or more puts `old` back in it, and is otherwise a place to go */
    int64_t old;
} Pending;

/* Memory for matching, kept between `find`s so a program making many allocates for none of them. */
static _Thread_local struct {
    char *memory;
    size_t size;
    int64_t *result;
} scratch;

typedef struct Run {
    const Inst *insts;
    const Range *ranges;
    const char *text;
    int64_t length;
    int save_count;
    uint64_t mark;
    int64_t *current;
    Pending *stack;
} Run;

static bool is_word(unsigned char c) { return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'; }

static bool holds(const Run *r, uint32_t which, int64_t at) {
    switch (which) {
    case AT_TEXT_START: return at == 0;
    case AT_TEXT_END: return at == r->length;
    case AT_LINE_START: return at == 0 || r->text[at - 1] == '\n';
    case AT_LINE_END: return at == r->length || r->text[at] == '\n';
    default: {
        const bool before = at > 0 && is_word((unsigned char)r->text[at - 1]), after = at < r->length && is_word((unsigned char)r->text[at]);
        return (before != after) == (which == AT_WORD_EDGE);
    }
    }
}

/* Follows everything from `pc` that doesn't use up a character, in priority order, leaving a thread at each place that does. On the heap, not the stack, since a task's stack is small and a program can be long. */
static void add(Run *r, List *list, uint32_t pc_start, int64_t at) {
    int top = 0;
    r->stack[top++] = (Pending){(int32_t)pc_start, -1, 0};
    while (top > 0) {
        const Pending e = r->stack[--top];
        if (e.slot >= 0) {
            r->current[e.slot] = e.old;
            continue;
        }
        uint32_t pc = (uint32_t)e.pc;
        for (;;) {
            if (list->marks[pc] == r->mark) break;
            list->marks[pc] = r->mark;
            const Inst inst = r->insts[pc];
            if (inst.op == OP_JUMP) {
                pc = inst.x;
            } else if (inst.op == OP_SPLIT) {
                r->stack[top++] = (Pending){(int32_t)inst.y, -1, 0};
                pc = inst.x;
            } else if (inst.op == OP_SAVE) {
                if ((int)inst.x < r->save_count) {
                    r->stack[top++] = (Pending){0, (int32_t)inst.x, r->current[inst.x]};
                    r->current[inst.x] = at;
                }
                pc++;
            } else if (inst.op == OP_ASSERT) {
                if (!holds(r, inst.x, at)) break;
                pc++;
            } else {
                memcpy(list->saves + (size_t)list->count * (size_t)r->save_count, r->current, sizeof(int64_t) * (size_t)r->save_count);
                list->threads[list->count++] = pc;
                break;
            }
        }
    }
}

static bool in_class(const Run *r, const Inst *inst, uint32_t c) {
    const Range *ranges = r->ranges + inst->x;
    int lo = 0, hi = (int)inst->y - 1;
    while (lo <= hi) {
        const int middle = (lo + hi) / 2;
        const Range range = ranges[middle];
        if (c < range.lo) hi = middle - 1;
        else if (c > range.hi) lo = middle + 1;
        else return true;
    }
    return false;
}

bool sl_regex_find(const SlString *program, const SlString *text, int64_t from, bool groups) {
    const Header h = header_of(program);
    const char *at = program->bytes + sizeof h;
    const size_t insts = h.insts, all_saves = 2 * ((size_t)h.groups + 1);
    const int save_count = groups ? (int)all_saves : 2;
    const size_t saves = insts * (size_t)save_count * sizeof(int64_t), marks = insts * sizeof(uint64_t), threads = (insts + 1) * sizeof(uint64_t); /* a size that keeps what's after it aligned */
    const size_t needed = 2 * (threads + marks + saves) + (size_t)save_count * sizeof(int64_t) + all_saves * sizeof(int64_t) + (3 * insts + 3) * sizeof(Pending);
    if (scratch.size < needed) {
        free(scratch.memory);
        scratch.memory = malloc(needed);
        if (!scratch.memory) sl_panic("regex", "out of memory");
        scratch.size = needed;
    }
    char *memory = scratch.memory;
    List lists[2];
    for (int i = 0; i < 2; i++) {
        lists[i].count = 0;
        lists[i].threads = (uint32_t *)memory;
        memory += threads;
        lists[i].marks = (uint64_t *)memory;
        memset(memory, 0, marks);
        memory += marks;
        lists[i].saves = (int64_t *)memory;
        memory += saves;
    }
    Run r = {.insts = (const Inst *)at, .ranges = (const Range *)(at + sizeof(Inst) * insts), .text = text->bytes, .length = text->len, .save_count = save_count, .mark = 0};
    r.current = (int64_t *)memory;
    memory += (size_t)save_count * sizeof(int64_t);
    int64_t *best = (int64_t *)memory;
    memory += all_saves * sizeof(int64_t);
    r.stack = (Pending *)memory;
    scratch.result = best;
    const char *prefix = at + sizeof(Inst) * insts + sizeof(Range) * h.ranges;

    List *now = &lists[0], *next = &lists[1];
    uint64_t mark_now = 1, mark_next = 2, step = 2;
    bool matched = false;
    int64_t position = from;
    for (;;) {
        if (now->count == 0) {
            if (matched || (h.starts_at_start && position > 0)) break;
            if (h.prefix) {
                const char *found = memmem(text->bytes + position, (size_t)(text->len - position), prefix, h.prefix);
                if (!found) break;
                position = found - text->bytes;
            }
        }
        if (!matched && (!h.starts_at_start || position == 0)) {
            for (int i = 0; i < save_count; i++) r.current[i] = -1;
            r.mark = mark_now;
            add(&r, now, 0, position);
        }
        int width = 1;
        const bool ended = position >= text->len;
        const uint32_t c = ended ? 0 : decode(text->bytes, text->len, position, &width);
        r.mark = mark_next;
        for (uint32_t i = 0; i < now->count; i++) {
            const uint32_t pc = now->threads[i];
            const Inst *inst = &r.insts[pc];
            const int64_t *saved = now->saves + (size_t)i * (size_t)save_count;
            if (inst->op == OP_MATCH) {
                memcpy(best, saved, sizeof(int64_t) * (size_t)save_count);
                matched = true;
                break; /* what's left is what this was preferred to */
            }
            bool taken = false;
            if (!ended) {
                switch (inst->op) {
                case OP_CHAR: taken = c == inst->x; break;
                case OP_CHAR_FOLD: taken = (c >= 'A' && c <= 'Z' ? c | 32 : c) == inst->x; break;
                case OP_ANY: taken = true; break;
                case OP_ANY_BUT_LINE: taken = c != '\n'; break;
                case OP_CLASS: taken = in_class(&r, inst, c); break;
                }
            }
            if (taken) {
                memcpy(r.current, saved, sizeof(int64_t) * (size_t)save_count);
                add(&r, next, pc + 1, position + width);
            }
        }
        if (ended) break;
        position += width;
        List *swapped = now;
        now = next;
        next = swapped;
        next->count = 0;
        mark_now = mark_next;
        mark_next = ++step;
    }
    if (!matched) return false;
    for (size_t i = (size_t)save_count; i < all_saves; i++) best[i] = -1;
    return true;
}

int64_t sl_regex_at(int64_t slot) { return scratch.result[slot]; }

int64_t sl_regex_next(const SlString *text, int64_t at) {
    if (at >= text->len) return text->len + 1;
    int width;
    decode(text->bytes, text->len, at, &width);
    return at + width;
}
