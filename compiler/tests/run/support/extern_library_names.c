#include "extern_library_names.h"
#include <stdlib.h>

struct HttpMultipart {
	int64_t count;
};

HttpMultipart *multipart_of(int64_t count) {
	HttpMultipart *parts = malloc(sizeof(HttpMultipart));
	parts->count = count;
	return parts;
}

int64_t multipart_count(const HttpMultipart *parts) { return parts->count; }
void multipart_free(HttpMultipart *parts) { free(parts); }
int64_t total_cost(HttpConn conn) { return conn.hops * conn.cost; }
