#ifndef EXTERN_POINTERS_H
#define EXTERN_POINTERS_H
#include <stdbool.h>
#include <stdint.h>

// Three nodes that are never freed, each but the last with a next one.
typedef struct Node Node;

Node *node_first(void);
Node *node_next(Node *node);
int64_t node_number(const Node *node);
// How many there are from `first` on, which can be NULL.
int64_t node_count(const Node *first);
// Leaves the one with that number in `found`, and returns whether there's one.
bool node_find(int64_t number, Node **found);

#endif
