#include "names.h"

int names_freed;
char *name_of(int n) {
	if (n == 0) return NULL;
	char *name = malloc(8);
	snprintf(name, 8, "no. %d", n);
	return name;
}
int name_into(int n, char **name) { *name = name_of(n); return n * 2; }
char *slow_of(int n) { return name_of(n + 10); }
int slow_into(int n, char **name) { return name_into(n + 10, name); }
void name_let_go(char *name) { printf("lets %s go\n", name); fflush(stdout); free(name); }
void name_count_free(char *name, int *count) { *count += 1; printf("frees %s, %d so far\n", name, *count); fflush(stdout); free(name); }
