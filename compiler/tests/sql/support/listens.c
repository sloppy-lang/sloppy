#include "listens.h"
#include <libpq-fe.h>
#include <poll.h>
#include <stdio.h>

static PGconn *conn;
static PGnotify *heard;

bool listens_to(const char *url, const char *name) {
    conn = PQconnectdb(url);
    char text[100];
    snprintf(text, sizeof text, "listen \"%s\"", name);
    PGresult *res = PQexec(conn, text);
    const bool listens = PQresultStatus(res) == PGRES_COMMAND_OK;
    PQclear(res);
    return listens;
}

const char *next_heard(int64_t ms) {
    PQfreemem(heard);
    while (!(heard = PQnotifies(conn))) {
        struct pollfd there = {.fd = PQsocket(conn), .events = POLLIN};
        if (poll(&there, 1, (int)ms) <= 0 || !PQconsumeInput(conn)) return NULL;
    }
    return heard->extra;
}
