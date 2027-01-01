/* What blob.slop binds: C that reads `Bytes`, makes them, and gets the rules wrong on purpose. */
#ifndef BLOB_H
#define BLOB_H
#include "sloppy.h"

int64_t blob_sum(SlBytes data);
int64_t blob_length_or(SlBytes data, int64_t none);
SlBytes blob_reversed(SlBytes data);
SlBytes blob_filled(int64_t byte, int64_t count);
SlBytes blob_unless_empty(SlBytes data);
SlBytes blob_kept(SlBytes data, int64_t keep);
SlBytes blob_grown(int64_t count);
SlBytes blob_many(int64_t count);
SlBytes blob_nothing(void);
int64_t blob_slow_sum(SlBytes data, int64_t ms);
SlBytes blob_slow_reversed(SlBytes data, int64_t ms);
SlBytes blob_twice(void);
SlBytes blob_lent_back(SlBytes data);
SlBytes blob_too_long(void);
SlBytes blob_from_the_middle(void);
SlBytes blob_malloced(int64_t size);
SlBytes blob_page_start(void);
SlBytes blob_freed(int64_t size);
SlBytes blob_grown_away(void);
void blob_keep(SlBytes data);
int64_t blob_kept_sum(void);
int64_t blob_text_length(const char *text);
void blob_note(const uint8_t *data);
bool blob_is_noted(const char *text);
#endif
