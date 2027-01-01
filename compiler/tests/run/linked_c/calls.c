#include "calls.h"
#include <stdlib.h>
#include <string.h>

__attribute__((weak)) int64_t hook(int64_t n) { return n; }

int64_t calls_hook(int64_t n) { return hook(n) + 1; }

LISTED(own, "calls.c");
extern const char *const __start_calls_words[], *const __stop_calls_words[];

static int by_text(const void *a, const void *b) { return strcmp(*(const char *const *)a, *(const char *const *)b); }

const char *calls_listed(void) {
    static char said[100];
    const char *words[4];
    size_t count = 0;
    for (const char *const *word = __start_calls_words; word < __stop_calls_words && count < 4; word++) words[count++] = *word;
    // They're in the order the files were linked in.
    qsort(words, count, sizeof *words, by_text);
    strcpy(said, "from ");
    for (size_t i = 0; i < count; i++) {
        if (i > 0) strcat(said, " and ");
        strcat(said, words[i]);
    }
    return said;
}
