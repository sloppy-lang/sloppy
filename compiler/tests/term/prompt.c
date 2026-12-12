/* Asks for a password as `getpass`, `ssh-keygen` and `git` do, for tests/term/test.sh: it turns the terminal's echo off, reads a line from it, and puts the
 * echo back. It says how far it got, and exits with 0 if it read a line. */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

int main(int argc, char **argv) {
    const int tty = open("/dev/tty", O_RDWR);
    if (tty < 0) {
        perror("prompt: /dev/tty");
        return 2;
    }
    /* Read without changing the settings. A shell's `read` can poll first and wait forever on an empty terminal. */
    if (argc == 2 && !strcmp(argv[1], "read")) {
        char byte;
        if (read(tty, &byte, 1) != -1 || errno != EIO) return 5;
        puts("read gave EIO");
        struct termios settings;
        if (tcgetattr(tty, &settings) != 0) return 6;
        puts("settings read");
        return 0;
    }
    struct termios was;
    if (tcgetattr(tty, &was) != 0) {
        perror("prompt: tcgetattr");
        return 3;
    }
    struct termios quiet = was;
    quiet.c_lflag &= ~(tcflag_t)ECHO;
    if (tcsetattr(tty, TCSAFLUSH, &quiet) != 0) {
        perror("prompt: tcsetattr");
        return 4;
    }
    printf("echo off\n");
    fflush(stdout);
    char line[128];
    const ssize_t got = read(tty, line, sizeof line);
    tcsetattr(tty, TCSAFLUSH, &was);
    printf("read %zd\n", got);
    return got > 0 ? 0 : 1;
}
