#include <stddef.h>
#include "extern_pointers.h"

struct Node {
	int64_t number;
	Node *next;
};

static Node nodes[3] = {{1, &nodes[1]}, {2, &nodes[2]}, {3, NULL}};

Node *node_first(void) { return &nodes[0]; }

Node *node_next(Node *node) { return node->next; }

int64_t node_number(const Node *node) { return node->number; }

int64_t node_count(const Node *first) {
	int64_t n = 0;
	for (; first; first = first->next) n++;
	return n;
}

bool node_find(int64_t number, Node **found) {
	for (Node *n = nodes; n; n = n->next) {
		if (n->number != number) continue;
		*found = n;
		return true;
	}
	return false;
}
