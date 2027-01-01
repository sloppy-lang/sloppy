/* What `import std/system` asks the system. See lib/system.slop. */
#ifndef SL_SYSTEM_H
#define SL_SYSTEM_H

#include "sloppy.h"

int64_t sl_system_cpus(void); /* as the runtime counts them for its own threads */
int64_t sl_system_os(void); /* 0 for Linux, 1 for macOS, 2 for WASI */
int64_t sl_system_arch(void); /* 0 for x86-64, 1 for arm64, 2 for 32-bit WebAssembly */
SlString *sl_system_hostname(void);
SlString *sl_system_cwd(void); /* NULL if it's been removed */
SlString *sl_system_home(void); /* this user's home directory from the user database, which may ask a server, or NULL if it has none */

#endif
