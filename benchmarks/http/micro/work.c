/* The handler behind `POST /work` in the C server, on its own, with no sockets. See ../README.md. Built with clang -O2. */
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct Tally {
    const char *sku;
    size_t sku_len;
    long quantity, cents;
} Tally;

static int by_cents_then_sku(const void *a, const void *b) {
    const Tally *x = a, *y = b;
    if (x->cents != y->cents) return x->cents > y->cents ? -1 : 1;
    size_t shared = x->sku_len < y->sku_len ? x->sku_len : y->sku_len;
    int order = memcmp(x->sku, y->sku, shared);
    return order != 0 ? order : (x->sku_len > y->sku_len) - (x->sku_len < y->sku_len);
}

/* The same as ../c/server.c, writing to `out` and giving back how long it is. */
__attribute__((noinline)) static size_t work(const char *body, size_t body_len, char *out, size_t cap) {
    unsigned long digest = 2166136261ul;
    for (int pass = 0; pass < 4; pass++) {
        for (size_t i = 0; i < body_len; i++) digest = ((digest ^ (unsigned char)body[i]) * 16777619ul) & 0xFFFFFFFFul;
    }
    Tally tallies[64];
    int count = 0;
    long lines = 0, total = 0;
    const char *at = body, *end = body + body_len;
    while (at < end) {
        const char *line_end = memchr(at, '\n', (size_t)(end - at));
        if (!line_end) line_end = end;
        if (line_end > at) {
            const char *comma = memchr(at, ',', (size_t)(line_end - at));
            if (!comma) return 0;
            char *rest;
            long quantity = strtol(comma + 1, &rest, 10);
            long cents = strtol(rest + 1, NULL, 10);
            size_t sku_len = (size_t)(comma - at);
            int found = 0;
            while (found < count && (tallies[found].sku_len != sku_len || memcmp(tallies[found].sku, at, sku_len) != 0)) found++;
            if (found == count) {
                if (count == 64) return 0;
                tallies[count++] = (Tally){at, sku_len, 0, 0};
            }
            tallies[found].quantity += quantity;
            tallies[found].cents += quantity * cents;
            lines++;
            total += quantity * cents;
        }
        at = line_end + 1;
    }
    qsort(tallies, (size_t)count, sizeof *tallies, by_cents_then_sku);
    size_t n = (size_t)snprintf(out, cap, "{\"lines\":%ld,\"total\":%ld,\"digest\":%lu,\"items\":[", lines, total, digest);
    for (int i = 0; i < count; i++) {
        n += (size_t)snprintf(out + n, cap - n, "%s{\"sku\":\"%.*s\",\"quantity\":%ld,\"cents\":%ld}", i ? "," : "", (int)tallies[i].sku_len, tallies[i].sku, tallies[i].quantity, tallies[i].cents);
    }
    n += (size_t)snprintf(out + n, cap - n, "]}");
    return n;
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    char body[8192], out[8192];
    FILE *f = fopen(argv[1], "r");
    if (!f) return 1;
    size_t body_len = fread(body, 1, sizeof body, f);
    fclose(f);
    long count = atol(argv[2]);
    struct timespec from, to;
    clock_gettime(CLOCK_REALTIME, &from);
    size_t length = 0;
    for (long i = 0; i < count; i++) length += work(body, body_len, out, sizeof out);
    clock_gettime(CLOCK_REALTIME, &to);
    printf("work: %ld ns, answers %zu bytes\n", ((to.tv_sec - from.tv_sec) * 1000000000L + to.tv_nsec - from.tv_nsec) / count, length / (size_t)count);
    return 0;
}
