/* What `import std/archive` keeps in C: the directory an archive is unpacked under. See lib/archive.slop. */
#ifndef SL_ARCHIVE_H
#define SL_ARCHIVE_H

#include "sloppy.h"

typedef struct SlArchiveDir SlArchiveDir;

/* How a call went. `SL_ARCHIVE_FAILED` is anything the system refused for a reason of its own, which `sl_archive_error` says. */
enum { SL_ARCHIVE_OK, SL_ARCHIVE_THROUGH_LINK, SL_ARCHIVE_IN_THE_WAY, SL_ARCHIVE_FAILED, SL_ARCHIVE_NOT_A_FILE };

SlArchiveDir *sl_archive_dir(const SlString *path); /* `path` has to be a directory; if it isn't, every call after fails */
void sl_archive_free(SlArchiveDir *d);
SlString *sl_archive_error(SlArchiveDir *d);

/* Makes what's at `name`, a path under the directory with `/` between its parts, and the directories on the way to it. No part of the way is ever a link that's followed, and nothing
 * that's there is replaced. `kind` is 0 for a file, which is then open for `sl_archive_write`, 1 for a directory, 2 for a symbolic link to `target` as it's written, and 3 for a hard
 * link to `target`, another such path. */
int64_t sl_archive_make(SlArchiveDir *d, const SlString *name, int64_t kind, int64_t mode, const SlString *target);
int64_t sl_archive_write(SlArchiveDir *d, const SlString *data);
int64_t sl_archive_close(SlArchiveDir *d, int64_t modified); /* the open file, with when it last changed, in nanoseconds since 1970 */
int64_t sl_archive_now(void);                                /* nanoseconds since 1970 */

#endif
