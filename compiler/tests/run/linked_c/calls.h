#include <stdint.h>

// A list that any file can add to, as the linker puts all of a section's entries in one place.
#define LISTED(name, text) \
    __attribute__((used, retain, section("calls_words"))) static const char *const name = text

int64_t calls_hook(int64_t n);
const char *calls_listed(void);
