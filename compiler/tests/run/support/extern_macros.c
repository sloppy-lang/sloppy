#include <stdlib.h>
#include <time.h>
#include "extern_macros.h"

struct Box { int64_t v; };

Box *box_new(int64_t v) {
  Box *b = malloc(sizeof *b);
  if (b) b->v = v;
  return b;
}

int64_t box_get(Box *b) { return b->v; }
void box_free(Box *b) { free(b); }
void box_add(Box *b, int64_t v) { b->v += v; }

// The function a macro of its name hides: C calls the macro, which calls this.
int64_t (scaled)(int64_t a) { return a * 10; }

long slow_add(long a, long b) {
  struct timespec t = {0, 1000000};
  nanosleep(&t, NULL);
  return a + b;
}

static int64_t count;
int64_t counted(void) { return count; }
void count_by(int n) { count += n; }
