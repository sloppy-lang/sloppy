// What the streams test checks from inside its own process, and a small socket server standing in for Hyprland's.
#include "support.h"

#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

int64_t test_fd_count(void) {
    DIR *d = opendir("/proc/self/fd");
    int64_t count = 0;
    while (readdir(d)) count++;
    closedir(d);
    return count;
}

// Whether any child exists, running or a zombie, without reaping it: the zombie check must leave zombies there to be seen.
int64_t test_child_count(void) {
    siginfo_t info;
    memset(&info, 0, sizeof info);
    return waitid(P_ALL, 0, &info, WEXITED | WNOHANG | WNOWAIT) == 0 ? 1 : 0;
}

typedef struct Server {
    int fd;
    char *text;
} Server;

static pthread_t server_thread;

static void *serve(void *arg) {
    Server *server = arg;
    int client = accept(server->fd, NULL, NULL);
    if (client >= 0) {
        write(client, server->text, strlen(server->text));
        close(client);
    }
    close(server->fd);
    free(server->text);
    free(server);
    return NULL;
}

void test_serve(const char *path, const char *text) {
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (strlen(path) >= sizeof address.sun_path) {
        fprintf(stderr, "test_serve: %s is %zu bytes, and a socket's path can only be %zu.\n", path, strlen(path), sizeof address.sun_path - 1);
        exit(1);
    }
    strcpy(address.sun_path, path);
    unlink(path);
    Server *server = malloc(sizeof *server);
    server->fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    server->text = strdup(text);
    if (bind(server->fd, (struct sockaddr *)&address, sizeof address) < 0 || listen(server->fd, 1) < 0) {
        perror("test_serve");
        exit(1);
    }
    pthread_create(&server_thread, NULL, serve, server);
}

void test_serve_stop(const char *path) {
    pthread_join(server_thread, NULL);
    unlink(path);
}

void test_ignore_sigpipe(void) { signal(SIGPIPE, SIG_IGN); }

bool test_alive(const char *pid_file) {
    FILE *f = fopen(pid_file, "r");
    if (!f) return false;
    int pid = 0;
    const int found = fscanf(f, "%d", &pid);
    fclose(f);
    return found == 1 && kill(pid, 0) == 0;
}

void test_exit_now(void) { _exit(9); }

// For the negative controls: the checks must see these.
void test_leak_fd(void) { open("/dev/null", O_RDONLY | O_CLOEXEC); }

void test_leave_zombie(void) {
    if (fork() == 0) _exit(0);
    usleep(50000);
}

int64_t test_rss_mb(void) {
    FILE *f = fopen("/proc/self/statm", "r");
    long size = 0, resident = 0;
    fscanf(f, "%ld %ld", &size, &resident);
    fclose(f);
    return resident * sysconf(_SC_PAGESIZE) / (1024 * 1024);
}

void test_ignore_sigchld(void) { signal(SIGCHLD, SIG_IGN); }

void test_sleep_ms(int64_t ms) { usleep((useconds_t)ms * 1000); }

// A process that moves out of the group it was started in, as one that takes over its own job control does.
void test_leave_group_and_wait(const char *pid_file) {
    signal(SIGTERM, SIG_IGN); /* so only a SIGKILL sent to it outside its group stops it, not the parent-death SIGTERM when the stream's thread gives up */
    setpgid(0, getpgid(getppid()));
    FILE *f = fopen(pid_file, "w");
    fprintf(f, "%d\n", getpid());
    fclose(f);
    write(1, "ready\n", 6);
    pause();
}

// This program's fork, ahead of libc's, so a test can make one fail. It counts in the child as well, which is what reaches a second fork.
static int forks_left = -1;

pid_t fork(void) {
    static pid_t (*real)(void);
    if (!real) real = (pid_t (*)(void))dlsym(RTLD_NEXT, "fork");
    if (forks_left == 0) {
        errno = EAGAIN;
        return -1;
    }
    if (forks_left > 0) forks_left--;
    return real();
}

void test_fail_forks_after(int64_t count) { forks_left = (int)count; }
