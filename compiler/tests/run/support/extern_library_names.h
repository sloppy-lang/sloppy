// Names that `http.h`, which std/http's C has, gives other things.
#include <stdint.h>

typedef enum HttpTlsIo { HTTP_TLS_OK = 41, HTTP_TLS_EOF } HttpTlsIo;

typedef struct HttpConn {
	int64_t hops, cost;
} HttpConn;

typedef struct HttpMultipart HttpMultipart;
HttpMultipart *multipart_of(int64_t count);
int64_t multipart_count(const HttpMultipart *parts);
void multipart_free(HttpMultipart *parts);
int64_t total_cost(HttpConn conn);
