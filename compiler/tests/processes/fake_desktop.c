// A socket that looks like a compositor's and answers nothing. Each connection it gets is a line in the file it's given.
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (strlen(argv[1]) >= sizeof address.sun_path) {
        fprintf(stderr, "%s is too long for a socket\n", argv[1]);
        return 2;
    }
    strcpy(address.sun_path, argv[1]);
    if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0 || listen(listener, 8) != 0) {
        perror("fake desktop");
        return 2;
    }
    for (;;) {
        int connection = accept(listener, NULL, NULL);
        if (connection < 0) return 1;
        int log = open(argv[2], O_WRONLY | O_CREAT | O_APPEND, 0600);
        (void)!write(log, "connected\n", 10);
        close(log);
        // Held open: a client that's told the connection ended would only say so and go, and it's the connecting that matters.
    }
}
