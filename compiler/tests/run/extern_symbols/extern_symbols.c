#include "extern_symbols.h"
#include <string.h>

int sl_ws_text(int n) { return n; }
int sl_ws_message(int n) { return n + 9; }
char *make_text(void) { return strdup("ok"); }
