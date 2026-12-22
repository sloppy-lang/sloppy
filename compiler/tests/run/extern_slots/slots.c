#include "slots.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

double split(double x, double *whole, float *part) { *whole = (double)(long)x; *part = (float)(x - *whole); return -x; }
float turn(float *x, double *y) { float was = *x; *x = (float)*y; *y = was; return was + *x; }
int8_t count(int64_t *n, int16_t *half, bool *odd) { *odd = *n % 2 != 0; *half = (int16_t)(*n / 2); *n = -*n; return -8; }
int64_t weigh(const char *text, size_t n) { int64_t t = 0; for (size_t i = 0; i < n; i++) t = t * 3 + (unsigned char)text[i]; return t; }
int trim(uint8_t *data, int *n, double *share) { int was = *n; while (*n > 0 && data[*n - 1] == 0) *n -= 1; data[0] = 9; *share = (double)*n / was; return was; }
char *name_of(int n, double *score) {
	*score = n * 0.25;
	if (n == 0) return NULL;
	char *name = malloc(8);
	snprintf(name, 8, "no. %d", n);
	return name;
}
void name_free(char *name) { printf("frees %s\n", name); fflush(stdout); free(name); }
bool same(const int *a, int64_t b) { return *a == b; }
