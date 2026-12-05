/* What `import std/pgparse` keeps in C. See lib/pgparse.slop. */
#ifndef SL_PGPARSE_H
#define SL_PGPARSE_H

#include "sloppy.h"

bool sl_pgparse_parses(const SlString *sql);
bool sl_pgparse_is_read_only_select(const SlString *sql);
SlString *sl_pgparse_tree(const SlString *sql);
SlString *sl_pgparse_error_message(void);
int64_t sl_pgparse_error_offset(void);
void sl_pgparse_finish(void);

#endif
