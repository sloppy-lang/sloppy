#include "h.h"
#include <signal.h>
#include <sqlite3.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

#include "tasks.h"

/* Only the forking task is left, and the pool and reactor it inherited don't exist in the child. */
int64_t queue_test_fork(void) {
    const pid_t pid = fork();
    if (pid == 0) sl_tasks_after_fork();
    return pid;
}

int64_t queue_test_wait(int64_t pid) {
    int status = 0;
    if (waitpid((pid_t)pid, &status, 0) < 0) return -1;
    return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : WEXITSTATUS(status);
}

/* Nothing gets to tidy up. */
void queue_test_die(void) { raise(SIGKILL); }

int64_t queue_test_hold_exclusive(const char *path, const char *ready, int64_t ms) {
    sqlite3 *db = NULL;
    if (sqlite3_open(path, &db) != SQLITE_OK || sqlite3_exec(db, "begin exclusive", NULL, NULL, NULL) != SQLITE_OK) return 1;
    FILE *said = fopen(ready, "w");
    if (said) fclose(said);
    usleep((useconds_t)(ms * 1000));
    sqlite3_exec(db, "commit", NULL, NULL, NULL);
    sqlite3_close(db);
    return 0;
}
