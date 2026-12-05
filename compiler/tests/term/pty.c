/* Runs a program on a pseudo-terminal of its own, for tests/term/test.sh, so nothing it does reaches the terminal the tests were started from.
 *
 *   pty SCRIPT OUTPUT COLUMNS ROWS -- PROGRAM ARGS...
 *
 * Everything the program writes goes to OUTPUT. SCRIPT has a step a line:
 *
 *   send TEXT       types TEXT, with \e, \r, \n, \t, \\ and \xHH
 *   wait TEXT       waits up to 20 s for TEXT in what's been written since the last `wait` found its text
 *   pause MS        waits that long
 *   expect MODE     the terminal is `raw`, `noecho` or `cooked`, which is as it started, within 5 s
 *   signal NAME     sends TERM, INT, HUP, TSTP or CONT
 *   resize C R      makes the terminal that size, which also sends SIGWINCH
 *
 * Then it waits up to 20 s for the program to end, and prints `exit N` or `signal N`, and whether the terminal is as it started. It exits with 0 if each step
 * went as it says and the terminal is as it started, and 1 if not. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static int master = -1, slave = -1, out = -1;
static pid_t child;
static char *seen;
static size_t seen_len, seen_cap, looked_from;
static struct termios started;
static int failures;

static long long now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

/* Takes what's been written, waiting up to `ms` for some. */
static void take(int ms) {
    struct pollfd p = {.fd = master, .events = POLLIN};
    if (poll(&p, 1, ms) <= 0) return;
    char buffer[4096];
    const ssize_t got = read(master, buffer, sizeof buffer);
    if (got <= 0) return;
    if (write(out, buffer, (size_t)got) != got) perror("pty: output");
    if (seen_len + (size_t)got + 1 > seen_cap) {
        seen_cap = (seen_len + (size_t)got + 1) * 2;
        seen = realloc(seen, seen_cap);
        if (!seen) abort();
    }
    memcpy(seen + seen_len, buffer, (size_t)got);
    seen_len += (size_t)got;
    seen[seen_len] = 0;
}

static size_t unescaped(const char *from, char *into) {
    size_t n = 0;
    for (const char *c = from; *c; c++) {
        if (*c != '\\' || !c[1]) {
            into[n++] = *c;
            continue;
        }
        c++;
        switch (*c) {
        case 'e': into[n++] = 27; break;
        case 'r': into[n++] = '\r'; break;
        case 'n': into[n++] = '\n'; break;
        case 't': into[n++] = '\t'; break;
        case 'x': {
            char hex[3] = {c[1], c[1] ? c[2] : 0, 0};
            into[n++] = (char)strtol(hex, NULL, 16);
            c += 2;
            break;
        }
        default: into[n++] = *c;
        }
    }
    return n;
}

static const char *mode_now(void) {
    struct termios t;
    if (tcgetattr(slave, &t) != 0) return "unknown";
    if (t.c_iflag == started.c_iflag && t.c_oflag == started.c_oflag && t.c_cflag == started.c_cflag && t.c_lflag == started.c_lflag) return "cooked";
    if (!(t.c_lflag & (ECHO | ICANON | ISIG))) return "raw";
    if (!(t.c_lflag & ECHO) && (t.c_lflag & ICANON)) return "noecho";
    return "changed";
}

static void step(char *line) {
    char *arg = strchr(line, ' ');
    if (arg) *arg++ = 0;
    else arg = line + strlen(line);
    if (!strcmp(line, "send")) {
        char text[1024];
        const size_t n = unescaped(arg, text);
        if (write(master, text, n) != (ssize_t)n) perror("pty: send");
    } else if (!strcmp(line, "wait")) {
        char text[1024];
        const size_t n = unescaped(arg, text);
        text[n] = 0;
        const long long until = now_ms() + 20000;
        for (;;) {
            char *found = seen ? strstr(seen + looked_from, text) : NULL;
            if (found) {
                looked_from = (size_t)(found - seen) + n;
                return;
            }
            if (now_ms() > until) {
                printf("never saw `%s`\n", arg);
                failures++;
                return;
            }
            take(50);
        }
    } else if (!strcmp(line, "pause")) {
        const long long until = now_ms() + atoi(arg);
        while (now_ms() < until) take((int)(until - now_ms()));
    } else if (!strcmp(line, "expect")) {
        /* It can say what it's about to do before it does it. */
        const long long until = now_ms() + 5000;
        while (strcmp(mode_now(), arg) && now_ms() < until) take(10);
        if (strcmp(mode_now(), arg)) {
            printf("the terminal is %s, not %s\n", mode_now(), arg);
            failures++;
        }
    } else if (!strcmp(line, "signal")) {
        const int sig = !strcmp(arg, "TERM") ? SIGTERM : !strcmp(arg, "INT") ? SIGINT : !strcmp(arg, "HUP") ? SIGHUP : !strcmp(arg, "TSTP") ? SIGTSTP : !strcmp(arg, "CONT") ? SIGCONT : 0;
        if (!sig || kill(child, sig) != 0) {
            printf("can't send %s\n", arg);
            failures++;
        }
    } else if (!strcmp(line, "resize")) {
        struct winsize size = {0};
        if (sscanf(arg, "%hu %hu", &size.ws_col, &size.ws_row) != 2 || ioctl(master, TIOCSWINSZ, &size) != 0) {
            printf("can't resize to %s\n", arg);
            failures++;
        }
    } else if (*line && *line != '#') {
        printf("pty: no step called `%s`\n", line);
        failures++;
    }
}

int main(int argc, char **argv) {
    if (argc < 7 || strcmp(argv[5], "--")) {
        fprintf(stderr, "usage: pty SCRIPT OUTPUT COLUMNS ROWS -- PROGRAM ARGS...\n");
        return 2;
    }
    FILE *script = fopen(argv[1], "r");
    out = open(argv[2], O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (!script || out < 0) {
        perror("pty");
        return 2;
    }
    master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master < 0 || grantpt(master) != 0 || unlockpt(master) != 0) {
        perror("pty: posix_openpt");
        return 2;
    }
    const char *name = ptsname(master);
    struct winsize size = {.ws_col = (unsigned short)atoi(argv[3]), .ws_row = (unsigned short)atoi(argv[4])};
    ioctl(master, TIOCSWINSZ, &size);
    /* Held here too, so its settings can still be asked after the program has ended. */
    slave = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave < 0 || tcgetattr(slave, &started) != 0) {
        perror("pty: the other end");
        return 2;
    }
    child = fork();
    if (child == 0) {
        setsid();
        const int tty = open(name, O_RDWR); /* the first terminal a session leader opens is its own */
        if (tty < 0) _exit(126);
        ioctl(tty, TIOCSCTTY, 0);
        dup2(tty, 0);
        dup2(tty, 1);
        dup2(tty, 2);
        if (tty > 2) close(tty);
        signal(SIGINT, SIG_DFL);
        execvp(argv[6], argv + 6);
        _exit(127);
    }
    char line[2048];
    while (fgets(line, sizeof line, script)) {
        line[strcspn(line, "\n")] = 0;
        step(line);
    }
    int status = 0;
    const long long until = now_ms() + 20000;
    for (;;) {
        take(20);
        const pid_t done = waitpid(child, &status, WNOHANG);
        if (done == child) break;
        if (now_ms() > until) {
            printf("it didn't end, so it was killed\n");
            failures++;
            kill(child, SIGKILL);
            waitpid(child, &status, 0);
            break;
        }
    }
    take(50);
    if (WIFSIGNALED(status)) printf("signal %d\n", WTERMSIG(status));
    else printf("exit %d\n", WEXITSTATUS(status));
    if (strcmp(mode_now(), "cooked")) {
        printf("the terminal was left %s\n", mode_now());
        failures++;
    } else {
        printf("the terminal is as it was\n");
    }
    return failures ? 1 : 0;
}
