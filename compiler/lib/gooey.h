/*
 * Gooey's C layer: layer-shell surfaces, ordinary windows or headless canvases, SDL input, Clay layout, CPU drawing and background streams, in
 * plain numbers and strings that Sloppy's `extern` can call. Sloppy decides what's on screen; this only carries it out. A string is read up to
 * its first NUL byte, as SDL reads one.
 */
#ifndef GOOEY_H
#define GOOEY_H

#include "sloppy.h"

void gooey_open(void);
void gooey_close(void);
void gooey_quit(void);
bool gooey_frame_begin(void); /* waits until a frame is needed; false means stop */
void gooey_frame_end(void);
double gooey_frame_ms(void); /* the average frame time; 0 in a replay */
bool gooey_replaying(void); /* a replay is driving it */

/*
 * Surfaces, declared between frame_begin and frame_end. A name not declared in a frame is destroyed at its end. Everything
 * between begin and end goes to that surface, and a surface can be declared inside another.
 * Layer: 0 background, 1 bottom, 2 top, 3 overlay. Anchor: bits 1 top, 2 bottom, 4 left, 8 right.
 * Keyboard: 0 none, 1 on-demand, 2 exclusive. Size 0 stretches between anchors. Output: -1 lets the compositor choose.
 * Input, where it takes the pointer: 0 all of it, 1 what's drawn, 2 nowhere. The size, margins, exclusive zone, keyboard and input
 * change on the existing surface; changing anything else makes a new one.
 */
void gooey_surface_begin(const SlString *name, int64_t layer, int64_t anchor, int64_t width, int64_t height, int64_t margin_top, int64_t margin_right, int64_t margin_bottom, int64_t margin_left, int64_t exclusive, int64_t keyboard, int64_t output, bool dismissible, int64_t input);
void gooey_surface_end(void);
/* An ordinary window, on anything SDL runs on. `name` identifies it from frame to frame, and the size is its starting size, in points. It's ended like a surface. */
void gooey_window_begin(const SlString *name, const SlString *title, int64_t width, int64_t height, bool resizable);
void gooey_window_min_size(int64_t width, int64_t height);
int64_t gooey_window_drops(void); /* how many files have been dropped on it since it was last asked */
const char *gooey_window_drop(int64_t index);
void gooey_dialog_filter(const SlString *name, const SlString *pattern);
int64_t gooey_dialog_start(int64_t kind, bool many, const SlString *from);
bool gooey_dialog_answered(int64_t id);
int64_t gooey_dialog_count(int64_t id);
const char *gooey_dialog_path(int64_t id, int64_t index);
const char *gooey_dialog_failure(int64_t id);
void gooey_dialog_free(int64_t id);
bool gooey_surface_dismissed(void); /* Escape, a press outside it, the compositor closing it, or a window's close button or the system asking the program to quit; true once */
int64_t gooey_output_count(void);
const char *gooey_output_name(int64_t index);

int64_t gooey_width(void);
bool gooey_window_shown(void);
int64_t gooey_height(void);
double gooey_time(void);
void gooey_wake_at(double time); /* the earliest request in a frame wins, and each frame starts with none */
double gooey_ease(const SlString *key, bool on, double from, double seconds); /* 0 to 1, easing towards 1 while `on`. It asks for its own frames until it's there, and works outside a surface too */
double gooey_opacity_push(double alpha); /* what's declared until the pop is that much fainter; gives what to pop back to */
void gooey_opacity_pop(double was);
double gooey_wheel_smooth(void); /* `gooey_wheel`, with whole notches spread over the frames they take to ease in */
double gooey_wheel_smooth_x(void);
int64_t gooey_mix_color(int64_t from, int64_t to, double t);
int64_t gooey_resolve_color(int64_t c);
void gooey_palette_clear(void);
void gooey_palette_set(int64_t slot, int64_t rgba);
void gooey_reduce_motion(bool on);
double gooey_wake_requested(void); /* what this frame has asked for so far, or 0 */
void gooey_set_caret(double x, double y);

double gooey_mouse_x(void);
double gooey_mouse_y(void);
/* 0 left, 1 middle, 2 right. */
bool gooey_mouse_down(int64_t button);
bool gooey_mouse_pressed(int64_t button);
bool gooey_mouse_released(int64_t button);
/* 0 arrow, 1 text, 2 left-right resize, 3 up-down resize, 4 not allowed. It goes back to the arrow if nothing asks for another. */
void gooey_cursor(int64_t shape);
bool gooey_shift_held(void); /* now, for what a press means, which keys don't say */
bool gooey_ctrl_held(void); /* the same, and Command on a Mac */
double gooey_wheel(void);
double gooey_wheel_x(void);
int64_t gooey_key_count(void);
int64_t gooey_key(int64_t index);
bool gooey_key_ctrl(int64_t index);
bool gooey_key_shift(int64_t index);
bool gooey_key_alt(int64_t index);
bool gooey_key_super(int64_t index);
const char *gooey_text_input(void);
const char *gooey_composition(void);
const char *gooey_clipboard(void);
void gooey_clipboard_set(const SlString *text);
void gooey_clipboard_files_add(const SlString *path); /* one more for the next `gooey_clipboard_files_set` */
void gooey_clipboard_files_set(bool cut);
int64_t gooey_clipboard_files(void); /* reads the clipboard and returns how many files it holds */
const char *gooey_clipboard_file(int64_t index);
bool gooey_clipboard_files_cut(void);

/*
 * Interaction, from last frame's layout. `gooey_interact` names the next box declared, by its position among its siblings, and
 * `gooey_interact_key` by its parent and a key, whatever comes before it. Only ids declared last frame can be hovered, and a press
 * stays with its id until the button comes up.
 */
int64_t gooey_interact(void);
int64_t gooey_interact_key(const SlString *key);
bool gooey_in_column(void);
bool gooey_hovered(int64_t id);
bool gooey_held(int64_t id);
bool gooey_pressed(int64_t id); /* went down this frame */
bool gooey_clicked(int64_t id); /* came up this frame, over the id it went down on */
double gooey_item_x(int64_t id); /* last frame's box, or -1 if it wasn't declared */
double gooey_item_y(int64_t id);
double gooey_item_w(int64_t id);
double gooey_item_h(int64_t id);
double gooey_item_whole_x(int64_t id);
double gooey_item_whole_y(int64_t id);
double gooey_item_whole_w(int64_t id);
double gooey_item_whole_h(int64_t id);
int64_t gooey_focus(void);
void gooey_set_focus(int64_t id);

/* The focused text field's edit state. There's one per surface, because only the focused field has a caret. */
void gooey_field_sync(int64_t id, const SlString *text, double time);
int64_t gooey_field_caret(void);
int64_t gooey_field_anchor(void);
double gooey_field_since(void);
void gooey_field_store(const SlString *text, int64_t caret, int64_t anchor, double since);
int64_t gooey_text_index_at(const SlString *text, int64_t font, double x);

/* Sizing modes: 0 fit, 1 grow, 2 fixed, 3 percent. Direction: 0 row, 1 column. Alignment: 0 start, 1 center, 2 end, and across a row 3 for its text's baseline. Colours: 0xRRGGBBAA. */
void gooey_box_open(int64_t width_mode, double width, int64_t height_mode, double height, int64_t pad_left, int64_t pad_right, int64_t pad_top, int64_t pad_bottom, int64_t gap, int64_t direction, int64_t align_x, int64_t align_y, int64_t color, int64_t border, double radius_tl, double radius_tr, double radius_br, double radius_bl, bool clip_x, bool clip_y, double offset_x, double offset_y);
void gooey_box_close(void);
void gooey_next_shadow(int64_t color, double blur, double y); /* for the next box: a soft shadow under it, its blur in points as in CSS, moved down by y */
void gooey_next_gradient(int64_t from, int64_t to, bool across); /* and a gradient over its background, top to bottom or, if across, left to right */
void gooey_float_open(double x, double y, bool clip, bool in_window); /* placed relative to its parent, over what's there and taking no room in it, and cut by its clips if `clip` */
void gooey_icon(int64_t icon, double size, int64_t color, double stroke); /* its number is its place in `ICONS` */
/*
 * A box a program draws in itself: one box to Clay, however much goes in it. What's added goes to the last one declared, at positions from its top left corner,
 * in points. Text is on a grid of whole pixels, a cell wide per column, with its capitals centred in a line that tall. Tabs and line breaks in it mean nothing.
 */
void gooey_paint(int64_t width_mode, double width, int64_t height_mode, double height);
void gooey_paint_rect(double x, double y, double w, double h, int64_t color, double radius);
void gooey_paint_mono(const SlString *text, double x, double y, int64_t font, int64_t color, int64_t line_height);
/* A PNG or SVG, read in the background the first time its path is asked for, then kept, and fitted into the box keeping its shape. Nothing is drawn until it's ready, and then a frame comes. */
void gooey_paint_image(const SlString *path, double x, double y, double w, double h);
void gooey_paint_image_grey(const SlString *path, double x, double y, double w, double h);
void gooey_paint_image_part(const SlString *path, double x, double y, double w, double h, double u0, double v0, double u1, double v1, int64_t ink, bool inked);
void gooey_image_forget(const SlString *path);
void gooey_paint_lines(int64_t color, double width);
void gooey_paint_triangles(int64_t color);
void gooey_paint_point(double x, double y);
void gooey_paint_break(bool closed);
void gooey_paint_points_end(void);
/* A picture a program works out itself, each pixel premultiplied, from 0 to 1, and dithered down to 8 bits. It's read when the frame is drawn. Past its edges a pixel is ignored. */
typedef struct GooeyPixels GooeyPixels;
GooeyPixels *gooey_pixels_new(int64_t w, int64_t h);
void gooey_pixels_free(GooeyPixels *p);
void gooey_pixels_clear(GooeyPixels *p);
void gooey_pixels_set(GooeyPixels *p, int64_t x, int64_t y, double r, double g, double b, double a);
void gooey_paint_pixels(GooeyPixels *p, double x, double y);
double gooey_scale(void); /* how many pixels a point is on the current surface */
/* Fragment shaders, as SPIR-V in hex, run one after another on the GPU into a picture. It starts the first time it's asked if it's ready, on a thread of its own. */
typedef struct GooeyGpu GooeyGpu;
GooeyGpu *gooey_gpu_new(void);
void gooey_gpu_free(GooeyGpu *g);
void gooey_gpu_pass(GooeyGpu *g, const SlString *spirv, bool floats);
bool gooey_gpu_ready(GooeyGpu *g);
void gooey_gpu_set(GooeyGpu *g, int64_t slot, double a, double b, double c, double d);
void gooey_gpu_add(GooeyGpu *g, double a, double b, double c, double d);
bool gooey_gpu_render(GooeyGpu *g, GooeyPixels *into);
bool gooey_paint_kept_begin(int64_t key, int64_t ground);
void gooey_paint_kept_end(void);
int64_t gooey_image_state(const SlString *path); /* 0 being read, 1 ready, 2 can't be shown */
double gooey_mono_cell(int64_t font); /* how wide a column is, in points */
int64_t gooey_rune_columns(int64_t rune); /* 0 for what goes on top of the last one, 2 for what's wide, and otherwise 1 */

/* Fonts: face 0 Geist, 1 Geist Medium, 2 JetBrains Mono, 3 JetBrains Mono Medium, in `gooey_font(face, size, tracking)`. Opened on first use. */
int64_t gooey_font(int64_t face, int64_t size, int64_t tracking);
void gooey_text(const SlString *text, int64_t font, int64_t color, int64_t line_height);
void gooey_paragraph(const SlString *text, int64_t font, int64_t color, int64_t line_height);
void gooey_text_fit(const SlString *text, int64_t font, int64_t color, int64_t max_width, int64_t line_height);
void gooey_text_shorten(const SlString *text, int64_t font, int64_t color, int64_t line_height, int64_t where);
int64_t gooey_text_width(const SlString *text, int64_t font);
void gooey_focusable(void);
bool gooey_focus_visible(void);
void gooey_focus_move(int64_t step);
void gooey_focus_on(int64_t id);
double gooey_kept_get(int64_t id, const SlString *name, double initial);
void gooey_kept_set(int64_t id, const SlString *name, double value);
int64_t gooey_here(const SlString *key);
void gooey_layer_open(void);
void gooey_modal_open(void);
bool gooey_modal_shown(void);
void gooey_anchored_open(int64_t to, int64_t side, int64_t align, double gap, bool flip, bool in_window);

/*
 * Streams: a command, a unix socket or a directory, read on a background thread. Lines wait in a queue, the frame loop is woken, and the frame
 * drains them, so nothing here blocks. A command's stderr goes to the same place as its stdout. Ids stay safe after closing: a
 * closed id reads as finished with no lines. Closing kills what's still running: its process group gets SIGTERM, then SIGKILL.
 * So does what a command leaves in its group when it exits, unless it's said to daemonize.
 */
void gooey_stream_arg(const SlString *arg); /* builds the next command's arguments */
void gooey_stream_input(const SlString *text); /* what the next command gets on stdin; otherwise it gets /dev/null */
int64_t gooey_stream_command(bool daemonizes); /* with it, what's left in its group when it exits stays there */
int64_t gooey_stream_refused(void); /* a stream that says it couldn't start, for what can't be passed to C */
bool gooey_start_detached(void); /* takes the same arguments */
int64_t gooey_stream_socket(const SlString *path);
int64_t gooey_stream_directory(const SlString *path); /* a line for each thing in it, in no particular order, with a `/` after a directory */
const char *gooey_stream_next(int64_t id); /* the next line, or NULL for none yet */
int64_t gooey_stream_exit(int64_t id);     /* -2 while running or with lines unread; a signal is 128+n; a socket's end is 0; can't start is -1 or 127 */
void gooey_stream_close(int64_t id);

/*
 * A test driving the frame loop itself, with no display: `gooey_frame_begin` takes what `gooey_test_input` queued, a replay's line at a time, and `gooey_test_still`
 * queues a frame with the clock held where it is. What's on screen is known by its text, as last frame showed it.
 */
typedef struct GooeyTest GooeyTest;
GooeyTest *gooey_test_open(void);
void gooey_test_close(GooeyTest *t); /* and everything Gooey had, so the next test starts afresh */
void gooey_test_drop(GooeyTest *t, const SlString *path);
bool gooey_test_dialog_open(GooeyTest *t);
void gooey_test_dialog_path(GooeyTest *t, const SlString *path);
void gooey_test_dialog_answer(GooeyTest *t);
bool gooey_test_input(GooeyTest *t, const SlString *line); /* false if it isn't a replay's line */
bool gooey_test_pending(GooeyTest *t);
void gooey_test_still(GooeyTest *t);
bool gooey_test_changed(GooeyTest *t); /* the last frame looked different from the one before */
void gooey_test_wait_begin(GooeyTest *t); /* GOOEY_AWAIT_SECONDS from now, 10 unless set */
bool gooey_test_waited_out(GooeyTest *t);
bool gooey_test_shows(GooeyTest *t, const SlString *role, const SlString *needle); /* with a role, by a box's name, and with "", by text */
bool gooey_test_point(GooeyTest *t, const SlString *role, const SlString *needle, int64_t nth, int64_t at, const SlString *how, const SlString *hold); /* false if nothing shows it */
const char *gooey_test_value(GooeyTest *t, const SlString *role, const SlString *needle, int64_t nth);
int64_t gooey_test_states(GooeyTest *t, const SlString *role, const SlString *needle, int64_t nth); /* bits: 1 focused, 2 disabled, 4 selected; -1 if it isn't showing */
const char *gooey_test_error(GooeyTest *t); /* why a replay line couldn't be carried out, once, or "" */
bool gooey_test_open_now(void);
const char *gooey_test_tree(GooeyTest *t);
const char *gooey_test_compare(GooeyTest *t, const SlString *name, const SlString *golden, int64_t within, double share); /* "" if it looks like it, or why not */

/* What a box is, for tests and replays, which are all that keep it: an ARIA role, its name and value, and states as `gooey_test_states` has them. */
bool gooey_recording(void);
void gooey_describe(int64_t id, const SlString *role, const SlString *name, const SlString *value, int64_t states);
void gooey_describe_next(const SlString *role, const SlString *name, const SlString *value, int64_t states); /* the next box, which nothing can press */
void gooey_test_within(GooeyTest *t, const SlString *role, const SlString *name); /* what the next search looks inside; "" for everywhere */

/* Where the caret goes, by byte offset, always on character boundaries. */
int64_t gooey_str_prev(const SlString *text, int64_t at);
int64_t gooey_str_next(const SlString *text, int64_t at);
int64_t gooey_str_word_start(const SlString *text, int64_t at);
int64_t gooey_str_word_end(const SlString *text, int64_t at);

#endif
