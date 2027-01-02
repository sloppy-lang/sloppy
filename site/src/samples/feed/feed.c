#include "feed.h"
#include "sloppy.h"
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

struct Feed { int socket; };

static int server = -1;

Feed *feed_open(void) {
    int ends[2] = {-1, -1};
    socketpair(AF_UNIX, SOCK_STREAM, 0, ends);
    fcntl(ends[0], F_SETFL, O_NONBLOCK);
    server = ends[1];
    Feed *feed = malloc(sizeof(Feed));
    feed->socket = ends[0];
    return feed;
}

int feed_read(Feed *feed, uint8_t *into, size_t room) {
    int n;
    while ((n = recv(feed->socket, into, room, 0)) < 0 && errno == EAGAIN) {
        if (sl_wait_fd(feed->socket, SL_TO_READ, -1) == SL_CANCELLED) return -1;
    }
    return n;
}

void feed_close(Feed *feed) {
    close(feed->socket);
    close(server);
    free(feed);
}

void feed_send(const char *text) { send(server, text, strlen(text), 0); }
