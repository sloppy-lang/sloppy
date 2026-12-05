#include <pthread.h>
#include <signal.h>
#include <unistd.h>

#include "workers.h"

int64_t workers_thread(void) { return (int64_t)(intptr_t)pthread_self(); }
void workers_die(void) { raise(SIGKILL); }
void workers_signal_self(int64_t sig) { kill(getpid(), (int)sig); }
