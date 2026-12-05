#include "h.h"
#include <signal.h>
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

void queue_test_signal(int64_t pid, int64_t sig) { kill((pid_t)pid, (int)sig); }
