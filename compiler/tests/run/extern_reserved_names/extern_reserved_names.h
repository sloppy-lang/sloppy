#include <stdlib.h>

int sl_shelf_count(int n);
int lab_shelf_count(int n);
char *fn_shelf_name(void);

static inline int shelf_count(int n) { return sl_shelf_count(n); }
static inline int other_shelf_count(int n) { return lab_shelf_count(n); }
static inline char *shelf_name(void) { return fn_shelf_name(); }
static inline void release_name(void *name) { free(name); }
