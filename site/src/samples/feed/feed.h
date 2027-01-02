#include <stddef.h>
#include <stdint.h>

typedef struct Feed Feed;

Feed *feed_open(void);
int feed_read(Feed *feed, uint8_t *into, size_t room); // how many bytes were read, or -1
void feed_close(Feed *feed);

// Stands in for a server at the other end.
void feed_send(const char *text);
