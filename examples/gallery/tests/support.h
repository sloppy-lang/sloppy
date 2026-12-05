#ifndef STREAMS_SUPPORT_H
#define STREAMS_SUPPORT_H
#include <stdbool.h>
#include <stdint.h>
int64_t test_fd_count(void);
int64_t test_child_count(void);
void test_serve(const char *path, const char *text);
void test_serve_stop(const char *path);
void test_ignore_sigpipe(void);
bool test_alive(const char *pid_file);
void test_exit_now(void);
void test_leak_fd(void);
void test_leave_zombie(void);
int64_t test_rss_mb(void);
void test_ignore_sigchld(void);
void test_sleep_ms(int64_t ms);
void test_leave_group_and_wait(const char *pid_file);
void test_fail_forks_after(int64_t count);
#endif
