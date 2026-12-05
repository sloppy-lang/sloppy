typedef struct Tally Tally;

Tally *tally_open(const char *name);
void tally_add(Tally *tally, int n);
int tally_total(Tally *tally);
const char *tally_name(Tally *tally);
int tally_count_slowly(Tally *tally, int ms);
void tally_close(Tally *tally);
int tallies_open(void);
