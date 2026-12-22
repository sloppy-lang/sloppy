#pragma once
#include <stdio.h>
#include <stdlib.h>

char *name_of(int n);
int name_into(int n, char **name);
char *slow_of(int n);
int slow_into(int n, char **name);

/* Only here, so no object file has it. */
static inline void name_free(void *name) { printf("frees %s\n", (char *)name); fflush(stdout); free(name); }
/* Linked by another name than C calls it by. */
void name_let_go(char *name) __asm__("names_v2_let_go");
void name_count_free(char *name, int *count);
extern int names_freed;
#define name_counted(name) name_count_free((name), &names_freed)
