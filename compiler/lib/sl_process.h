/* What `import std/process` keeps in C. See lib/process.slop. */
#ifndef SL_PROCESS_H
#define SL_PROCESS_H

#include "tasks.h"

typedef struct SlProcess SlProcess;

SlProcess *sl_process_new(void);
void sl_process_free(SlProcess *p); /* kills it if it's still running */
void sl_process_arg(SlProcess *p, const SlString *arg);
void sl_process_env(SlProcess *p, const SlString *name, const SlString *value);
void sl_process_dir(SlProcess *p, const SlString *path);
/* Each is 0 to inherit this program's, 1 for a pipe, or 2 for nothing at all. */
void sl_process_start(SlProcess *p, int64_t in, int64_t out, int64_t err);
/* The same, with stderr where stdout goes. */
void sl_process_start_merged(SlProcess *p, int64_t in, int64_t out);
/* The same, for a child that leads a process group of its own, with stderr where stdout goes if `merged`. */
void sl_process_start_group(SlProcess *p, int64_t in, int64_t out, int64_t err, bool merged);
/* After `start`, for the guard in a child's group that stops the group when this program has gone. */
void sl_process_guard(SlProcess *p);
SlString *sl_process_failure(SlProcess *p); /* why it didn't start, or NULL if it did */

/* These park the task. 0 is its output and 1 its error output. */
int64_t sl_process_handle(SlProcess *p); /* shared by the tasks of one `run`; valid only while something holds `p` */
bool sl_process_drain(int64_t handle, int64_t stream, int64_t max); /* false if it wrote more than `max` bytes, and it has then been killed */
void sl_process_feed(int64_t handle, const SlString *data); /* all of it, or as much as it'll read, then ends its input */
SlString *sl_process_drained(SlProcess *p, int64_t stream); /* what `drain` got, as text */
SlString *sl_process_read_line(SlProcess *p, int64_t stream); /* NULL at the end */
SlString *sl_process_read(SlProcess *p, int64_t stream); /* what's arrived, as it came, or NULL at the end */
SlString *sl_process_read_either(SlProcess *p); /* what's arrived on either, or NULL once both have ended; `read_from` says which */
int64_t sl_process_read_from(SlProcess *p);
int64_t sl_process_pid(SlProcess *p); /* its process id, which with a group is also the group's, or 0 once it's been waited for */
bool sl_process_stopped(SlProcess *p); /* whether it's stopped by a signal now, as one that read the terminal is; if it has ended, as `ended` */
int64_t sl_process_ended(SlProcess *p); /* its exit code if it has ended, reaping it, or -1 if it's still running; never waits */
bool sl_process_write(SlProcess *p, const SlString *data); /* false if it's stopped reading */
void sl_process_close_input(SlProcess *p);
int64_t sl_process_wait(SlProcess *p); /* its exit code, 128 + the signal that killed it, or -1 if this task was cancelled */
void sl_process_signal(SlProcess *p, bool hard); /* to its group, if it has one */
void sl_process_send(SlProcess *p, int64_t signal); /* any signal, as process.slop's `Signal.code` numbers it, the same way */
void sl_process_lend_terminal(bool lend); /* around `call`: `sl_terminal_lend` */

/* A signal here is its number in process.slop's `Signal.code`. `kill` gives 0, or the errno that says why not. */
int64_t sl_process_kill(int64_t pid, int64_t signal);
/* `onSignal`: a slot that hears SIGHUP, SIGUSR1 or SIGUSR2 from now on, or -1 if there's no room. `wait` parks until it has, and is false once the task is
 * cancelled. `unlisten` gives the slot back, on the thread that waited. */
int64_t sl_process_listen(int64_t signal);
bool sl_process_signal_wait(int64_t slot);
void sl_process_signal_end(int64_t slot);
void sl_process_unlisten(int64_t slot);

#endif
