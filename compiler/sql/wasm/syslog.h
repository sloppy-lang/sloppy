/* WASI's libc has no syslog.h. PostgreSQL's parser only names a default facility, and never logs there. */
#define LOG_LOCAL0 (16 << 3)
