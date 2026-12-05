#include "support.h"

#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>

/* As asked by the environment, so that one fixture can be every case in test.sh. */
void proc_hang(void) {
    if (getenv("PROC_IGNORE_TERM")) signal(SIGTERM, SIG_IGN);
    proc_start_child();
    proc_ready();
    for (volatile int i = 0;;) i = i + 1;
}

/* Starts $PROC_CHILD with sh, in this process's group, or in a session of its own if $PROC_ESCAPE is set, which nothing can be expected to find by group. */
void proc_start_child(void) {
    const char *command = getenv("PROC_CHILD");
    if (!command) return;
    if (fork() == 0) {
        if (getenv("PROC_ESCAPE")) setsid();
        execl("/bin/sh", "sh", "-c", command, (char *)NULL);
        _exit(127);
    }
}

void proc_ready(void) {
    const char *path = getenv("PROC_READY");
    if (path) close(open(path, O_CREAT | O_WRONLY | O_CLOEXEC, 0600));
}

void proc_die_of_a_signal(void) {
    raise(SIGABRT);
}

/* What a read of stdin gets: 0 at its end, or it's stopped by the terminal if it's in a background group and that's where stdin is. */
int64_t proc_read_stdin(void) {
    char byte;
    return (int64_t)read(0, &byte, 1);
}
