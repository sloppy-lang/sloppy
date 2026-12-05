#include "spin.h"

void workers_spin(void) {
    for (volatile int i = 0;;) i = i + 1;
}
