/* cut.c's for a program that's built without C, which can't have them written into it. The runtime has these after its own C. */
void sl_out_cut_text(SlBuilder *b, SlCut *c, const char *text) { sl_cut_text(b, c, text); }
void sl_out_cut_over(SlBuilder *b, SlCut *c) { sl_cut_over(b, c); }
void sl_out_cut_string(SlBuilder *b, SlCut *c, const SlString *s) { sl_cut_string(b, c, s); }
void sl_out_cut_quoted(SlBuilder *b, SlCut *c, const SlString *s) { sl_cut_quoted(b, c, s); }
int64_t sl_out_cut_open(SlBuilder *b, SlCut *c, const char *open, const char *close) { return sl_cut_open(b, c, open, close); }
int64_t sl_out_cut_next(SlBuilder *b, SlCut *c, int64_t at, const char *before) { return sl_cut_next(b, c, at, before); }
void sl_out_cut_close(SlBuilder *b, SlCut *c, const char *close) { sl_cut_close(b, c, close); }
int64_t sl_out_cut_full(const SlCut *c) { return c->full; }
SlString *sl_out_cut_debug(void (*write)(SlBuilder *, SlCut *, const void *), const void *value, int64_t depth, int64_t items, int64_t chars, int64_t total) { return sl_cut_debug(write, value, depth, items, chars, total); }
