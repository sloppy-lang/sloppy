/* What `import std/term` keeps in C: the terminal's settings and putting them back, and keys read from stdin. See lib/term.slop. */
#ifndef SL_TERM_H
#define SL_TERM_H

#include "sloppy.h"

bool sl_term_is_terminal(int64_t fd);
bool sl_term_colors(int64_t fd); /* `sl_colors_for`, asked once for each of stdin, stdout and stderr */
int64_t sl_term_size(void); /* columns << 32 | rows, of the first of stdout, stderr and stdin that's a terminal, or -1 */
/* Sets stdin's terminal to 0 for as it was, 1 for raw or 2 for no echo, and gives the mode it had. Nothing changes if stdin isn't a terminal. It's put back as
 * it was at the end of the program, however that comes, and while a signal is passed on. */
int64_t sl_term_mode(int64_t mode);
/* The next key, as its kind << 24 | a character or number, or -1 at the end of the input. See `keyOf` in lib/term.slop. */
int64_t sl_term_read_key(void);
void sl_term_interrupt(void); /* what Ctrl+C does when it isn't a key: SIGINT, after the terminal is put back */

#endif
