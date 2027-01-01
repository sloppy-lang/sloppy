#include <unistd.h>

__attribute__((constructor)) static void start(void) {
    static const char said[] = "starts.c ran first\n";
    if (write(1, said, sizeof said - 1) < 0) _exit(1);
}
