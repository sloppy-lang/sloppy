// What test_alpine.sh builds in the image, which has no C compiler of the system's and no pkg-config: the kit's clang compiles this, with its own
// headers, musl's and SQLite's, and the program links the kit's SQLite.
#include "own.h"
#include <float.h>
#include <sqlite3.h>
#include <stdio.h>
#ifdef __x86_64__
#include <immintrin.h>
#endif

int own_digits(void) {
    char text[64];
    snprintf(text, sizeof text, "%.*g", DBL_DIG, 0.1);
    return text[0] == '0' ? DBL_DIG : -1;
}
int own_sqlite(void) { return sqlite3_libversion_number() == SQLITE_VERSION_NUMBER ? SQLITE_VERSION_NUMBER / 1000000 : -1; }
