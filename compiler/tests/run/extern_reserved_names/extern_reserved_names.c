#include "extern_reserved_names.h"
#include <string.h>

int sl_shelf_count(int n) { return n; }
int lab_shelf_count(int n) { return n + 9; }
char *fn_shelf_name(void) { return strdup("ok"); }
