/*
 * Runs a command and says on stderr what it used, since `time` as a program isn't on this machine: its own user and system seconds, over all its threads, and how
 * often one of them gave up the processor to wait.
 *
 *   rusage COMMAND...
 */
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    const pid_t child = fork();
    if (child == 0) {
        execvp(argv[1], argv + 1);
        _exit(127);
    }
    int status;
    struct rusage used;
    if (wait4(child, &status, 0, &used) < 0) return 1;
    fprintf(stderr, "user_s=%.3f system_s=%.3f switches=%ld\n", (double)used.ru_utime.tv_sec + (double)used.ru_utime.tv_usec / 1e6,
            (double)used.ru_stime.tv_sec + (double)used.ru_stime.tv_usec / 1e6, used.ru_nvcsw);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
