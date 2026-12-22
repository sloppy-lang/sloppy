#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

double split(double x, double *whole, float *part);
float turn(float *x, double *y);
int8_t count(int64_t *n, int16_t *half, bool *odd);
int64_t weigh(const char *text, size_t n);
int trim(uint8_t *data, int *n, double *share);
char *name_of(int n, double *score);
void name_free(char *name);
bool same(const int *a, int64_t b);
