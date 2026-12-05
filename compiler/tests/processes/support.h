#ifndef PROCESSES_SUPPORT_H
#define PROCESSES_SUPPORT_H
#include <stdint.h>
void proc_hang(void);
void proc_start_child(void);
void proc_ready(void);
void proc_die_of_a_signal(void);
int64_t proc_read_stdin(void);
#endif
