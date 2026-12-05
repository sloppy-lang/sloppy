// What testing a server's workers needs that Sloppy can't say itself.
#ifndef WORKERS_H
#define WORKERS_H
#include <stdint.h>
int64_t workers_thread(void); // which thread this is
void workers_die(void); // as a crash would, with nothing else getting a say
void workers_signal_self(int64_t sig);
#endif
