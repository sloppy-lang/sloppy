#include <stdlib.h>
#include <string.h>

static int kept_text_count;

static inline char *kept_text(int n) {
    char *text = malloc((size_t)n + 1);
    memset(text, 'k', (size_t)n);
    text[n] = 0;
    kept_text_count++;
    return text;
}
static inline void kept_text_free(void *text) {
    if (text) kept_text_count--;
    free(text);
}
static inline int kept_text_live(void) { return kept_text_count; }
