#include <stdint.h>
#include <stdbool.h>

// Functions that take `...`: how many follow, or what each is, as `how` says, one letter each.
int vcount(int n, ...);
int64_t vsum(int n, ...);
double vmean(int n, ...);
double vmix(const char *how, ...);
const char *vpick(int n, ...);

// r: the bytes of a buffer C reads, then how many; w: one it writes, then how many. Gives the sum of what it read and wrote.
int64_t vlent(const char *how, ...);

// l: an int64_t's slot, which becomes twice and one more; i: an int's, which becomes three times and seven more. Gives how many.
int vslots(const char *how, ...);

// v: a pair by value; p: the address of one. Gives the sum of each pair's a times its b.
typedef struct VPair { int64_t a; double b; } VPair;
double vpairs(const char *how, ...);

// s: a string's slot, left a literal; m: one left a string made for the caller, which vfree frees. Gives how many.
int vnames(const char *how, ...);
void vfree(void *made);
