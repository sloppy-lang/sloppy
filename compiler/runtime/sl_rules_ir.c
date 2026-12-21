/* Fixed transport for build-time evaluation. The IR owns dispatch,
 * constructs the typed argument lists and runs the checked functions. */
#include "sloppy.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "sl_rules_limits.h"
#include "sl_limited_reads.h"

/* Package makers and literal checkers keep ordinary stdio. Register
 * the dependency recorder before the sandbox closes write access. */
int64_t sl_ir_limited_start(void) {
    sl_limited_reads_start();
    const char *why = sl_rules_limited();
    if (!why) return 1;
    fprintf(stderr, "sloppy: --limited can't keep this program from the network and from changing files. %s\n", why);
    return 0;
}

static FILE *questions, *answers;
static char *line, **parts;
static size_t room;
static int64_t count;

/* Must precede even the first top-level initializer. Keep the protocol
 * separate from anything the program prints or tries to read. */
int64_t sl_ir_rules_start(void) {
    if (sl_rules_limited()) {
        fputs("\x1e!\n", stdout);
        fflush(stdout);
        return 0;
    }
#ifdef __wasi__
    /* In the page, which has no descriptors to copy: the questions are all of standard input, and an answer is told from what the program
       prints by the mark it starts with, as the page reads it (site/src/compiler.ts). */
    answers = stdout;
    questions = stdin;
    return 1;
#else
    answers = fdopen(dup(1), "w");
    questions = fdopen(dup(0), "r");
    int nothing = open("/dev/null", O_RDONLY);
    if (!answers || !questions || nothing < 0 || dup2(2, 1) < 0 || dup2(nothing, 0) < 0) return 0;
    close(nothing);
    return 1;
#endif
}

/* Reuse the argv conversion in the writer. Slot zero is the dispatch
 * number. Decode machine_text in place, after splitting the fields. */
int64_t sl_ir_rules_next(void) {
    ssize_t n = getline(&line, &room, questions);
    if (n <= 0) return -1;
    if (line[n - 1] == '\n') line[--n] = 0;
    count = 1;
    for (char *p = line; *p; p++) if (*p == '\t') count++;
    char **next = reallocarray(parts, count, sizeof(*parts));
    if (!next) return -1;
    parts = next;
    char *at = line;
    for (int64_t i = 0; i < count; i++) {
        parts[i] = at;
        char *end = strchr(at, '\t');
        if (end) *end = 0;
        char *dst = at;
        while (*at) {
            char ch = *at++;
            if (ch == '\\' && *at) {
                ch = *at++;
                ch = ch == 'n' ? '\n' : ch == 'r' ? '\r' : ch == 't' ? '\t' : ch;
            }
            *dst++ = ch;
        }
        *dst = 0;
        if (end) at = end + 1;
    }
    return strtoll(parts[0], NULL, 10);
}

int64_t sl_ir_rules_count(void) { return count; }
#if UINTPTR_MAX == 0xffffffffu
/* On wasm32 each address in 8 bytes, as the IR reads an `argv` (see `__main_argc_argv` in backend_lab_ll.odin). */
uint64_t *sl_ir_rules_parts(void) {
    static uint64_t *wide;
    static int64_t wide_room;
    if (count > wide_room) {
        uint64_t *more = realloc(wide, (size_t)count * sizeof *wide);
        if (!more) abort();
        wide = more;
        wide_room = count;
    }
    for (int64_t i = 0; i < count; i++) wide[i] = (uintptr_t)parts[i];
    return wide;
}
#else
char **sl_ir_rules_parts(void) { return parts; }
#endif

void sl_ir_rules_answer(const SlString *said) {
    fflush(stdout);
    fputc(0x1e, answers);
    fwrite(said->bytes, 1, (size_t)said->len, answers);
    fputc('\n', answers);
    fflush(answers);
}
