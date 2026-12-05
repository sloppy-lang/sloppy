#include "tally.h"
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct Tally {
  char *name;
  int total;
};

static int open_now = 0;

Tally *tally_open(const char *name) {
  Tally *tally = malloc(sizeof(Tally));
  tally->name = strdup(name);
  tally->total = 0;
  open_now++;
  return tally;
}

void tally_add(Tally *tally, int n) { tally->total += n; }
int tally_total(Tally *tally) { return tally->total; }
const char *tally_name(Tally *tally) { return tally->name; }

int tally_count_slowly(Tally *tally, int ms) {
  usleep(ms * 1000);
  return tally->total;
}

void tally_close(Tally *tally) {
  free(tally->name);
  free(tally);
  open_now--;
}

int tallies_open(void) { return open_now; }
