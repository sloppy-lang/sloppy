#include <stdlib.h>

int sl_ws_text(int n);
int sl_ws_message(int n);
char *make_text(void);
static inline void release_text(void *text) { free(text); }
