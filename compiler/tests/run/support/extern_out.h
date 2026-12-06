#include <stdbool.h>
#include <stddef.h>

#define OUT_ANSWER 42
#define OUT_BIG 0xFFFFFFFFu
#define OUT_GREETING "hello"
enum OutColor { OUT_RED, OUT_GREEN = 7 };
static const double OUT_HALF = 0.5;
extern int out_live;

typedef void *out_handle;
typedef struct OutBox OutBox;

out_handle out_open(int n);
int out_close(out_handle h);
int out_value(out_handle h);
int out_dims(out_handle h, int *width, long *height, bool *wide);
void out_only(short n, unsigned short *twice);
void out_pair(int *a, int *b);
unsigned long out_huge(void);
size_t out_count(const char *text, size_t n);
int out_box_open(const char *name, OutBox **box);
int out_box_size(const OutBox *box);
void out_box_close(OutBox *box);
int out_fill(unsigned char *into, size_t *len);
long out_sum(const unsigned char *data, size_t n);
int out_grow(int *n);
char *out_made(const char *name);
char *out_made_or_not(int make);
void out_free(void *made);
int out_slow_fill(unsigned char *into, unsigned long n, int *written);
char *out_slow_made(int n, long *twice);
int out_name(int n, const char **name);
int out_message(int n, char **message);

typedef long long out_offset;
typedef unsigned long long out_serial;
enum OutColor out_next(enum OutColor color);
out_offset out_seek(out_offset by, out_offset *at);
out_serial out_last(void);
int out_total(int n, ...);
#define OUT_TWICE(x) ((x) * 2)
int out_join(const char *a, char *b, const char *c, const char *d, const char *e, const char *f, const unsigned char *g, const void *h, const unsigned char *i, const char *j, void *k, char *l);
int out_slow_box(int ms, OutBox **box);
long out_slow_add(long a, long b);
