/* Asks for a password as `getpass`, `ssh-keygen` and `git` do, for tests/term/test.sh: it turns the terminal's echo off, reads a line from it, and puts the
 * echo back. It says how far it got, and exits with 0 if it read a line. */
#include <fcntl.h>
#include <stdio.h>
#include <termios.h>
#include <unistd.h>

int main(void) {
    const int tty = open("/dev/tty", O_RDWR);
    if (tty < 0) {
        perror("prompt: /dev/tty");
        return 2;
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
