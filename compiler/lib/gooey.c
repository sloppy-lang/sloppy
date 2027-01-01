#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include <SDL3/SDL.h>
#include <SDL3_ttf/SDL_ttf.h>
#if !SDL_VERSION_ATLEAST(3, 4, 0)
#error "Gooey takes SDL 3.4 or newer"
#endif
#ifdef __SSE2__
#include <emmintrin.h>
#endif

#include "gooey.h"

/* Layer-shell surfaces are Wayland's, so they're only built on Linux. Normal windows use SDL and need none of this. */
#ifdef __linux__
#define GOOEY_WAYLAND
#include <linux/close_range.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <wayland-client.h>
#if WAYLAND_VERSION_MAJOR == 1 && WAYLAND_VERSION_MINOR < 20
#error "Gooey takes libwayland-client 1.20 or newer"
#endif

#include "gooey_wayland.h"
#else
#include <sys/event.h>
#endif

/* Clay and NanoSVG, whose names are kept to this file, so a program can link its own copy of either. What they include is included above. */
#pragma clang attribute push(__attribute__((internal_linkage)), apply_to = any(function, variable(is_global)))
#define CLAY_DISABLE_SIMD
#define CLAY_IMPLEMENTATION
#include "clay.h"
#define NANOSVG_IMPLEMENTATION
#include "nanosvg.h"
#define NANOSVGRAST_IMPLEMENTATION
#include "nanosvgrast.h"
#pragma clang attribute pop

/* From the runtime, for when there's nothing to do: it gives memory back and looks for garbage cycles. */
extern int64_t sl_idle(bool (*elsewhere)(void (*f)(void *), void *arg));

/* Embedded, so a program has nothing to find at run time. */
static const unsigned char FONT_SANS[] = {
#embed "Geist-Regular.ttf"
};
static const unsigned char FONT_SANS_MEDIUM[] = {
#embed "Geist-Medium.ttf"
};
static const unsigned char FONT_MONO[] = {
#embed "JetBrainsMonoNL-Regular.ttf"
};
static const unsigned char FONT_MONO_MEDIUM[] = {
#embed "JetBrainsMonoNL-Medium.ttf"
};

enum { FACE_SANS, FACE_SANS_MEDIUM, FACE_MONO, FACE_MONO_MEDIUM, FACE_COUNT };
/* A surface starts with room for FIRST_BOXES boxes and pieces of text and doubles it when it runs out, up to MAX_BOXES, which is under Clay's limit for one parent. */
enum { MAX_FONT_SIZE = 64, MAX_PIXEL_SIZE = 256, FIRST_BOXES = 1024, MAX_BOXES = 1 << 15, MAX_DEPTH = 64, MAX_OUTPUTS = 8, MAX_FALLBACKS = 8, BAND_ROWS = 16, TILE_COLUMNS = 128, MAX_CHANGED = 8 };

static const float EASE_SECONDS = 0.025f; /* within 1% in about 115 ms */
static const float EASE_LONGEST_STEP = 1.0f / 60.0f;

typedef struct Ease {
    uint64_t key, frame;
    float value;
} Ease;

/* A value `gooey_kept_get` keeps for an element: its id and the value's name, hashed, and the last frame it was asked for. */
typedef struct KeptValue {
    uint64_t key, frame;
    double value;
} KeptValue;

typedef struct KeyEvent {
    SDL_Keycode key;
    bool ctrl, shift, alt, super;
} KeyEvent;

typedef struct Input {
    double time;
    float mouse_x, mouse_y;
    bool mouse_down; /* the left button, as the one-change-a-frame rule has it */
    uint8_t buttons_down, buttons_pressed, buttons_released; /* left, middle, right, back and forward as bits, for the pointer as a whole */
    bool shift_held; /* now, for what a press means */
    bool ctrl_held; /* the same, and Command on a Mac */
    float wheel, wheel_x;
    KeyEvent keys[16];
    int key_count;
    char text[128];
    char composition[128];
} Input;

/* The target of a replay line that names it, such as `click "Copy as CSV"` or `click menuitem "Copy"`: a box that said it's that `role` with
 * that name, or, with no role, any box or piece of text with that name. It's looked up when the line is reached, in what the previous frame drew. */
typedef struct Aim {
    char role[32];
    char *name;
} Aim;

typedef struct ReplayLine {
    Input in;        /* a pointer at NaN is where the last `Aim` was found */
    Aim *aim;        /* this line finds it, and owns it */
    char *target;    /* the surface this line's input goes to; NULL is the first one declared */
    bool scrim;      /* it goes to what's around that surface */
    bool required;   /* it's input, so the surface it's for must be there */
    char *snapshot;  /* save the target's picture as this name */
    int resize_w, resize_h; /* the window was made this size */
    float scale;     /* it's now on a display with this many pixels to a point */
    bool close;      /* the window's close button was pressed */
    int hidden;      /* 1: the window was hidden or minimized, 2: it was shown again */
    char *clipboard; /* put this on the in-memory clipboard first */
    char *expect;    /* the surfaces that must be declared this frame, comma separated */
    int await;       /* wait until this many stream events have happened in total */
    char *outputs;   /* with no display, the outputs there are from this frame on */
    char *tree;      /* write what the screen shows, as `ui.tree()` says it, to this name */
    bool settle;     /* run frames, with time standing still, until no stream has said anything for a while */
    int wait_ms;     /* run frames, with time standing still, for this long in real time */
    bool motion;     /* from here on things ease, on the replay's clock; otherwise nothing eases in a replay */
} ReplayLine;

typedef struct TextBlock {
    struct TextBlock *next;
    size_t used, cap;
    char bytes[];
} TextBlock;

typedef struct ShmBuffer {
    struct wl_buffer *buffer;
    void *pixels;
    SDL_Surface *canvas;
    bool busy;
    /* For a window: what changed on the canvas since this buffer last went to the compositor, so only that is copied into it. */
    SDL_Rect stale[MAX_CHANGED];
    int stale_count;
    bool stale_all;
} ShmBuffer;

typedef struct Item {
    uint32_t id;
    int clip; /* index of the item whose box clips this one, or -1 */
    bool hit;  /* false for a clip that only exists to clip others */
    bool over; /* in an `Absolute`, which Clay draws over every box that isn't, whenever that's declared */
    bool focusable; /* Tab can reach it: `gooey_focus_move` steps through last frame's, in the order they were declared */
    int modal; /* how many modal `Overlay`s it's in: while there's one, Tab reaches only what's in the topmost */
    float x, y, w, h;
    float whole_x, whole_y, whole_w, whole_h; /* as laid out, before what clips it */
} Item;

typedef struct SurfaceOptions {
    int window, resizable; /* an ordinary window; then the only other options that matter are its starting size */
    int layer, anchor, width, height, margin_top, margin_right, margin_bottom, margin_left, exclusive, keyboard, output, dismissible; /* all int, so there's no padding to differ under memcmp */
    int input; /* where it takes the pointer: INPUT_WHOLE, INPUT_DRAWN or INPUT_NONE */
} SurfaceOptions;

enum { INPUT_WHOLE, INPUT_DRAWN, INPUT_NONE };

/* A full-screen layer surface under a dismissible one, there only to catch presses. It holds a 1x1 buffer scaled up, so it costs nothing to keep. */
typedef struct Scrim {
    SDL_Window *window;
    struct wl_surface *surface;
    struct zwlr_layer_surface_v1 *layer;
    struct wp_viewport *viewport;
    bool own_viewport;
} Scrim;

typedef struct Surface {
    struct Surface *next, *parent;
    char *name;
    char *title;
    SurfaceOptions options;
    uint64_t frame; /* the last frame it was declared in */
    int width, height; /* in points, like everything a program says. Layout uses points too; only measuring and drawing use pixels */
    float scale;       /* pixels per point: 1 except in a window on a HiDPI display */
    Clay_Context *clay;
    void *clay_memory;
    uint32_t clay_size;
    int max_boxes;

    SDL_Window *window;
    int min_width, min_height; /* the minimum size the window was last given */
    struct wl_surface *surface;
    struct zwlr_layer_surface_v1 *layer;
    Scrim scrims[MAX_OUTPUTS];
    int scrim_count;
    bool configured;
    ShmBuffer buffers[2];
    void *mapping;
    size_t mapping_size;
    /* The buffers of the size before, kept until a picture at the new one is committed, so what's on screen stays there meanwhile. */
    ShmBuffer old_buffers[2];
    void *old_mapping;
    size_t old_mapping_size;
    uint32_t input_hash; /* the rectangles `INPUT_DRAWN` last gave the compositor, or 0 for none yet */
    SDL_Surface *canvas; /* where it's drawn when there's no display or it's a window, in pixels */
    SDL_Surface *drawn;  /* the last picture finished */
    bool shm_window;     /* a window on Wayland, whose canvas goes to the compositor in `buffers`, not through SDL's window surface */
    ShmBuffer *shown;    /* and the buffer it last sent */

    uint64_t drawn_hash; /* what the picture shows, so a frame that changes nothing commits nothing */
    uint64_t *bands;     /* the same for each tile of a canvas, band after band: the last picture's, then this frame's */
    int band_count, band_tiles;
    bool force_draw, pending_draw;
    struct wl_callback *frame_callback; /* the compositor's signal that it's time for the next picture, requested with a picture */
    Uint64 frame_asked;
    bool paced_by_compositor;           /* its last picture requested that signal, so what moves waits for it */
    bool dry;            /* this frame's input can change what's already been declared, so it's the next frame that's drawn */
    bool smooth_asked;
    float wheel_left, wheel_left_x, smooth_wheel, smooth_wheel_x; /* what's still to come of the wheel's notches, and this frame's share */

    Input in;
    float mouse_x, mouse_y;
    bool mouse_down, release_next, press_next; /* a frame sees each change, however many came in at once */
    uint8_t buttons_down, buttons_pressed, buttons_released; /* the buttons other than the left, which don't hold anything */
    int cursor, shown_cursor;
    bool leave_next;                           /* the pointer left, which waits for the button to come up */
    /* The pointer's left a dismissible surface and hasn't moved back. Hyprland gives a surface with an exclusive keyboard the pointer wherever it goes, so a press outside comes here and no scrim
       hears it. SDL calls that leaving, and for the press says the pointer's back, at `moved_x` and `moved_y`, on the edge it crossed, which could be a part that's drawn. */
    bool beyond;
    float moved_x, moved_y;
    char composition[128];
    char **drops; /* files dropped on it, until the view asks */
    int drop_count;
    bool dismissed;
    bool hidden;      /* a window that's hidden, minimized or covered, as SDL says, or after a replay's `hide` */
    bool lost;       /* its output went, or the compositor closed it, so it has to be made again */
    double remake_at; /* not before this, if the compositor might only close it again */

    struct {
        uint32_t hash, children;
        int clip;
        bool baseline;                /* its text sits on one baseline */
        bool column;                  /* it stacks what's in it, top to bottom, rather than lining it up */
        bool floating;                /* it's in an `Absolute` */
        int layer;                    /* how many `Anchored` and `Overlay`s it's in: each draws over the one it's declared in */
        int modal;                    /* how many of those are modal */
        uint32_t ground;              /* the box whose flat, square, opaque background is what's under this one, or 0 if that isn't known */
        Clay_Color ground_color;      /* and its colour */
        int above;                    /* the most any of that text has above the baseline */
        Clay_TextElementConfig *line; /* that text, linked through `userData` until the box closes */
    } stack[MAX_DEPTH];
    int depth;
    Item *items, *hits; /* being declared, and last frame's */
    int item_count, items_room, hit_count, hits_room;
    struct TestText *texts; /* in a `UiTest` or a replay, the text last frame showed */
    struct TestNode *nodes; /* and what its interactive boxes said they were */
    int node_count, nodes_room;
    int text_count, texts_room;
    bool next_item, unknown_item;
    bool next_kept; /* the next box was described, so its place is kept, though nothing can press it */
    bool next_focusable; /* the next box can have the keyboard's focus */
    bool focus_visible;  /* the focus was moved by the keyboard, so it's shown; any press of the pointer hides it again */
    struct Look *next_look; /* the next box's shadow and gradient */
    uint32_t next_id; /* the next box's id from a key, or 0 for its place */
    struct Paint *paint; /* what `gooey_paint_*` adds to, in this frame */
    struct PaintOp *kept_open; /* a `gooey_paint_kept_begin` that hasn't ended, whose ops go in it rather than in the paint */
    struct Kept *kept;          /* the pictures `gooey_paint_kept_begin` keeps, each let go at the end of the first frame that doesn't declare it */
    uint32_t hot, active, pressed_id, clicked_id, focus;
    bool was_down;
    struct {
        uint32_t id;
        uint64_t hash;
        int64_t caret, anchor;
        double since;
    } field;
} Surface;

typedef struct Stream {
    struct Stream *next;
    int64_t id;
    char **argv; /* a command, or */
    char *path;  /* a socket, or */
    char *directory;
    pthread_t thread;
    int ctl, ctl_write; /* a pipe that tells the thread to look again: it's closing, or there's room in the queue */
    pthread_mutex_t lock;
    char *queue; /* lines, each ending in a zero */
    size_t head, used, cap;
    int exit_code;
    bool finished;
    atomic_bool closing, thread_done;
    bool daemonizes; /* what it leaves behind when it exits is meant to stay */
    pid_t guard;  /* stops its process group if this program dies; 0 or less if there's none */
    char *input;  /* what's still to go to a command's stdin, or NULL for none */
    size_t input_left;
    char *current;
    uint64_t drain_frame;
    int drained;
} Stream;

typedef struct {
    char **items;
    int count;
} Files; /* paths, for the clipboard */

static struct {
    bool headless, inert, no_exclusive, quit, dirty, want_one_more, in_frame, report, check_fit;
    bool wayland; /* layer-shell surfaces are possible, which needs Linux and SDL's Wayland driver */
    float headless_scale;
    SDL_Window *idle_window; /* SDL only sleeps properly with a window, which matters when no surface is up */
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct zwlr_layer_shell_v1 *layer_shell;
    struct wp_viewporter *viewporter;
    struct wl_buffer *scrim_buffer;
    TTF_Font *fonts[FACE_COUNT][MAX_PIXEL_SIZE];
    uint8_t caps[FACE_COUNT][MAX_PIXEL_SIZE]; /* how tall an H is, as hinted */
    uint8_t cells[FACE_COUNT][MAX_PIXEL_SIZE]; /* how wide a character is on a grid of whole pixels */
    struct GlyphAtlas *glyphs[FACE_COUNT][MAX_PIXEL_SIZE]; /* ASCII, each character as what it covers, so a screenful of code is neither shaped nor blitted a glyph at a time every frame */
    TTF_TextEngine *engine;
    _Atomic Uint32 wake_event;
    int reactor_fd, watch_pipe[2]; /* the scheduler's reactor (with tasks), and the pipe that tells the thread watching it that the loop has looked */
    bool watching;
    pthread_t watcher;
    atomic_bool watch_told;
    Uint64 started, frame_start, frame_ns, worst_ns, frames, commits, frame_no;
    double time, wake_at, wake_next;
    double frame_average_ms; /* frame time, averaged as dbui's status bar does: 95% of the old value plus 5% of the last frame */
    Uint64 frame_present_ns; /* how long handing this frame's pictures to the display took; the average leaves it out, as dbui's does */
    Surface *surfaces, *current, *first;
    char *clipboard;
    char *memory_clipboard;
    Files files; /* the files the clipboard was last found to hold, or with no display the ones put there */
    bool files_cut;
    TextBlock *text;
    ReplayLine *replay;
    int replay_count, replay_position;
    ReplayLine *line;
    bool line_taken;
    float aim_x, aim_y; /* where the last line that named what it points at found it */
    const char *snapshot_dir, *headless_outputs;
    bool ready;
    struct {
        char file[512];
        int index;
        TTF_Font *at_size[MAX_PIXEL_SIZE];
    } fallbacks[MAX_FALLBACKS];
    int fallback_count;
    uint8_t fallbacks_attached[FACE_COUNT][MAX_PIXEL_SIZE]; /* a bit for each fallback */
    TTF_Font *pictures; /* a colour emoji font, which isn't a fallback: see `next_stretch` */
    uint8_t no_font_has[0x110000 / 8]; /* a bit for every character, which costs no memory until it's used */
    Stream *streams, *closing_streams;
    int64_t next_stream_id;
    char **args;
    int arg_count;
    char *stream_input;
    atomic_bool stream_pending;
    atomic_long stream_events;
    atomic_int listings; /* directories still being read, which a replay waits for */
    struct IconMask *icon_masks;
    const struct IconShape *icons; /* the table of icons, once one has been declared */
    struct Image *images; /* every image asked for, read or not */
    struct FrameLog *log; /* only with GOOEY_FRAME_LOG */
    struct Ease *eases;   /* what `gooey_ease` was asked for last frame */
    int ease_count, eases_room;
    struct KeptValue *kept_values; /* what `gooey_kept_get` and `gooey_kept_set` were asked for last frame */
    int kept_value_count, kept_values_room;
    double ease_time;     /* when things last moved */
    float ease_dt;
    bool settled;         /* nothing eases: a replay's pictures, or GOOEY_NO_MOTION */
    bool reduce_motion;   /* nothing eases, as a program's reduce-motion setting asks */
    bool moving, was_moving, was_dry;
    bool motion;          /* GOOEY_MOTION, until it starts */
    bool paced_more;      /* the next frame is for what moves, which comes a refresh at a time */
    Uint64 told_at;       /* when the compositor last said it was ready for a picture, which is where its refreshes are */
    bool test;            /* a `UiTest` is driving it, a line at a time */
    uint64_t test_hash, test_last_hash; /* what this frame and the last one showed, everywhere */
    bool test_changed;    /* the last frame showed something the one before it didn't */
    Uint64 test_deadline; /* when a `UiTest` stops waiting for something to show */
    char *test_screen;
    char *test_error;     /* why a `UiTest`'s replay line couldn't be carried out, which its step panics with */
    const ReplayLine *settling; /* the `settle` or `wait 300ms` going on, and since when, with how many stream events then */
    long settle_seen;
    Uint64 settle_since;
    float *path_points;   /* this frame's lines and triangles, as pairs of points, with NaN where a line breaks */
    size_t path_length, path_room;
    uint64_t kept_gen;    /* counts the pictures kept and let go, so one that's made again never hashes as the one before it */
} G;

static void die(const char *what) {
    fprintf(stderr, "gooey: %s: %s\n", what, SDL_GetError());
    exit(1);
}

/* A replay that can't go on. A file's ends the program, and a `UiTest`'s fails its step, with the first reason. */
static void replay_fail(const char *format, ...) {
    va_list args;
    va_start(args, format);
    if (G.test) {
        if (!G.test_error && SDL_vasprintf(&G.test_error, format, args) < 0) G.test_error = NULL;
        va_end(args);
        return;
    }
    fputs("gooey: replay: ", stderr);
    vfprintf(stderr, format, args);
    fputc('\n', stderr);
    va_end(args);
    /* `_exit`: this is mid-frame and every task still holds its memory, so LeakSanitizer's report at exit would list that, not a
       real leak. One such report once sent a track looking for a lost connection. */
    fflush(stdout);
    _exit(4);
}

static void *must_alloc(void *memory) {
    if (!memory) {
        fprintf(stderr, "gooey: out of memory\n");
        exit(1);
    }
    return memory;
}

static Files files_pending; /* what `gooey_clipboard_files_add` has been given, until `gooey_clipboard_files_set` */

static void files_add(Files *files, const char *path, size_t length) {
    files->items = must_alloc(realloc(files->items, sizeof(char *) * (size_t)(files->count + 1)));
    char *copy = must_alloc(malloc(length + 1));
    memcpy(copy, path, length);
    copy[length] = 0;
    files->items[files->count++] = copy;
}

static void files_clear(Files *files) {
    for (int i = 0; i < files->count; i++) free(files->items[i]);
    free(files->items);
    *files = (Files){0};
}

/* A replay's state, carried from one line to the next: the pointer, its button, the surface they're for, what's held and what's being composed. */
static struct {
    float x, y;
    bool down, last_down;
    char target[64];
    char composing[sizeof ((Input *)0)->composition];
    bool has_target, scrim, shift_held, ctrl_held;
    int clock;  /* lines on the replay's clock, which moves 1/60 s a line */
    bool still; /* lines added now don't move the clock */
} R = {.x = -1, .y = -1};

static ReplayLine *replay_add(const char *target, bool scrim, float x, float y, bool down, bool required) {
    G.replay = must_alloc(realloc(G.replay, sizeof(ReplayLine) * (size_t)(G.replay_count + 1)));
    ReplayLine *line = &G.replay[G.replay_count];
    memset(line, 0, sizeof *line);
    line->in.time = (double)(R.still && R.clock > 0 ? R.clock - 1 : R.clock++) / 60.0;
    line->in.mouse_x = x;
    line->in.mouse_y = y;
    line->in.mouse_down = down;
    /* The left button's bits, worked out as a live frame does, so mouseDown and mousePressed agree with `interact` in a replay too. */
    const bool was_down = R.last_down;
    R.last_down = down;
    line->in.buttons_down = down ? 1 : 0;
    line->in.buttons_pressed = down && !was_down ? 1 : 0;
    line->in.buttons_released = !down && was_down ? 1 : 0;
    line->target = target ? must_alloc(strdup(target)) : NULL;
    line->scrim = scrim;
    line->required = required;
    SDL_strlcpy(line->in.composition, R.composing, sizeof line->in.composition);
    line->in.shift_held = R.shift_held;
    line->in.ctrl_held = R.ctrl_held;
    G.replay_count++;
    return line;
}

/* The button bit for a replay verb other than the left button's: `rightclick`, `middleclick`, `backclick` and `forwardclick`. */
static uint8_t replay_button_bit(const char *verb) {
    return verb[0] == 'r' ? 4 : verb[0] == 'm' ? 2 : verb[0] == 'b' ? 8 : 16;
}

/* `click`, `rightclick`, `middleclick`, `backclick`, `forwardclick` or `move`, then an optional role, then a quoted name. The target is found by these when the line is reached,
 * and the pointer stays there for later lines until one gives a position. NULL if `args` isn't that. */
static Aim *aim_parse(const char *args) {
    while (*args == ' ') args++;
    const char *open = strchr(args, '"');
    const char *close = open ? strrchr(open + 1, '"') : NULL;
    if (!close || close[strspn(close + 1, " ") + 1] != 0) return NULL;
    size_t role = (size_t)(open - args);
    while (role > 0 && args[role - 1] == ' ') role--;
    if (role >= sizeof ((Aim *)0)->role || memchr(args, ' ', role)) return NULL;
    Aim *aim = must_alloc(calloc(1, sizeof *aim));
    memcpy(aim->role, args, role);
    aim->name = must_alloc(strndup(open + 1, (size_t)(close - open - 1)));
    return aim;
}

/* One line of the launcher spike's format, optionally starting with `@name` or `@name/scrim`, which holds until the next one. False, after saying why, if it can't be read. */
static bool replay_parse(char *line) {
    while (*line == ' ') line++;
    if (!line[0] || line[0] == '#') return true;
    if (line[0] == '@') {
        line++;
        char previous[64];
        memcpy(previous, R.target, sizeof previous);
        const bool was_scrim = R.scrim;
        size_t length = strcspn(line, " /");
        if (length >= sizeof R.target) length = sizeof R.target - 1;
        memcpy(R.target, line, length);
        R.target[length] = 0;
        line += length;
        R.scrim = strncmp(line, "/scrim", 6) == 0;
        if (R.scrim) line += 6;
        /* There's only one pointer, so it starts afresh when it goes to another surface. */
        if (!R.has_target || strcmp(previous, R.target) != 0 || was_scrim != R.scrim) {
            R.x = R.y = -1;
            R.down = false;
        }
        R.has_target = true;
        while (*line == ' ') line++;
        if (!line[0]) return true;
    }
    const char *on = R.has_target ? R.target : NULL;
    const bool scrim = R.scrim;
    float a, b;
    int n, second;
    char unit[4];
    const char *verb = strncmp(line, "click ", 6) == 0          ? "click"
                       : strncmp(line, "rightclick ", 11) == 0   ? "rightclick"
                       : strncmp(line, "middleclick ", 12) == 0  ? "middleclick"
                       : strncmp(line, "backclick ", 10) == 0    ? "backclick"
                       : strncmp(line, "forwardclick ", 13) == 0 ? "forwardclick"
                       : strncmp(line, "move ", 5) == 0          ? "move"
                                                                 : NULL;
    if (verb && strchr(line, '"')) {
        Aim *aim = aim_parse(line + strlen(verb));
        if (!aim) {
            fprintf(stderr, "gooey: replay: can't read: %s\n", line);
            return false;
        }
        R.x = R.y = NAN;
        ReplayLine *first = replay_add(on, scrim, R.x, R.y, R.down, true);
        first->aim = aim;
        if (verb[0] == 'c') {
            replay_add(on, scrim, R.x, R.y, false, true);
            replay_add(on, scrim, R.x, R.y, true, true);
            replay_add(on, scrim, R.x, R.y, false, false); /* the press may well have closed it */
        } else if (strcmp(verb, "move") != 0) {
            const uint8_t bit = replay_button_bit(verb);
            first->in.buttons_down |= bit;
            first->in.buttons_pressed |= bit;
            replay_add(on, scrim, R.x, R.y, R.down, true)->in.buttons_released |= bit;
        }
        return true;
    }
    if (sscanf(line, "move %f %f", &a, &b) == 2) {
        R.x = a; R.y = b;
        replay_add(on, scrim, R.x, R.y, R.down, true);
    } else if (sscanf(line, "click %f %f", &a, &b) == 2) {
        R.x = a; R.y = b;
        replay_add(on, scrim, R.x, R.y, false, true);
        replay_add(on, scrim, R.x, R.y, false, true);
        replay_add(on, scrim, R.x, R.y, true, true);
        replay_add(on, scrim, R.x, R.y, false, false); /* the press may well have closed it */
    } else if (sscanf(line, "down %f %f", &a, &b) == 2) {
        R.x = a; R.y = b; R.down = true;
        replay_add(on, scrim, R.x, R.y, false, true);
        replay_add(on, scrim, R.x, R.y, false, true);
        replay_add(on, scrim, R.x, R.y, true, true);
    } else if (sscanf(line, "up %f %f", &a, &b) == 2) {
        R.x = a; R.y = b; R.down = false;
        replay_add(on, scrim, R.x, R.y, false, false);
    } else if (sscanf(line, "rightdown %f %f", &a, &b) == 2) {
        R.x = a; R.y = b;
        ReplayLine *added = replay_add(on, scrim, R.x, R.y, R.down, true);
        added->in.buttons_down |= 4;
        added->in.buttons_pressed |= 4;
    } else if (sscanf(line, "rightup %f %f", &a, &b) == 2) {
        R.x = a; R.y = b;
        replay_add(on, scrim, R.x, R.y, R.down, true)->in.buttons_released |= 4;
    } else if (sscanf(line, "backclick %f %f", &a, &b) == 2 || sscanf(line, "forwardclick %f %f", &a, &b) == 2) {
        /* A side button down and up. No `interact` sees it: only the left button clicks. */
        R.x = a; R.y = b;
        const uint8_t bit = replay_button_bit(line);
        ReplayLine *added = replay_add(on, scrim, R.x, R.y, R.down, true);
        added->in.buttons_down |= bit;
        added->in.buttons_pressed |= bit;
        replay_add(on, scrim, R.x, R.y, R.down, true)->in.buttons_released |= bit;
    } else if (sscanf(line, "middledown %f %f", &a, &b) == 2) {
        R.x = a; R.y = b;
        ReplayLine *added = replay_add(on, scrim, R.x, R.y, R.down, true);
        added->in.buttons_down |= 2;
        added->in.buttons_pressed |= 2;
    } else if (sscanf(line, "middleup %f %f", &a, &b) == 2) {
        R.x = a; R.y = b;
        replay_add(on, scrim, R.x, R.y, R.down, true)->in.buttons_released |= 2;
    } else if (sscanf(line, "wheel %f", &a) == 1) {
        replay_add(on, scrim, R.x, R.y, R.down, true)->in.wheel = a;
    } else if (sscanf(line, "wheelx %f", &a) == 1) {
        replay_add(on, scrim, R.x, R.y, R.down, true)->in.wheel_x = a;
    } else if (strcmp(line, "hold Shift") == 0 || strcmp(line, "hold Ctrl") == 0 || strcmp(line, "hold none") == 0) {
        R.shift_held = line[5] == 'S';
        R.ctrl_held = line[5] == 'C';
        replay_add(on, scrim, R.x, R.y, R.down, false);
    } else if (sscanf(line, "wait %d%3s", &n, unit) == 2) {
        if (n < 0 || (strcmp(unit, "ms") != 0 && strcmp(unit, "s") != 0)) {
            fprintf(stderr, "gooey: replay: can't read: %s\n", line);
            return false;
        }
        replay_add(on, scrim, R.x, R.y, R.down, false)->wait_ms = unit[0] == 's' ? n * 1000 : n;
    } else if (sscanf(line, "advance %d%3s", &n, unit) == 2) {
        /* The clock jumps that far ahead for the next frame, as if that long had passed with nothing happening. A timer or countdown
         * gets there in one frame, where `wait` would draw a frame for every 1/60 s of it. */
        if (n < 0 || (strcmp(unit, "ms") != 0 && strcmp(unit, "s") != 0)) {
            fprintf(stderr, "gooey: replay: can't read: %s\n", line);
            return false;
        }
        R.clock += (int)((unit[0] == 's' ? (int64_t)n * 1000 : n) * 60 / 1000);
        replay_add(on, scrim, R.x, R.y, R.down, false);
    } else if (sscanf(line, "wait %d", &n) == 1) {
        for (int i = 0; i < n; i++) replay_add(on, scrim, R.x, R.y, R.down, false);
    } else if (strcmp(line, "settle") == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, false)->settle = true;
    } else if (strcmp(line, "motion") == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, false)->motion = true;
    } else if (strncmp(line, "outputs ", 8) == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, false)->outputs = must_alloc(strdup(line + 8));
    } else if (sscanf(line, "await %d", &n) == 1) {
        replay_add(on, scrim, R.x, R.y, R.down, false)->await = n;
    } else if (sscanf(line, "resize %d %d", &n, &second) == 2) {
        ReplayLine *added = replay_add(on, scrim, R.x, R.y, R.down, true);
        added->resize_w = n;
        added->resize_h = second;
    } else if (sscanf(line, "scale %f", &a) == 1) {
        replay_add(on, scrim, R.x, R.y, R.down, true)->scale = a;
    } else if (strcmp(line, "close") == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, true)->close = true;
    } else if (strcmp(line, "hide") == 0 || strcmp(line, "show") == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, true)->hidden = line[0] == 'h' ? 1 : 2;
    } else if (strncmp(line, "snapshot ", 9) == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, false)->snapshot = must_alloc(strdup(line + 9));
    } else if (strncmp(line, "tree ", 5) == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, false)->tree = must_alloc(strdup(line + 5));
    } else if (strncmp(line, "expect ", 7) == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, false)->expect = must_alloc(strdup(line + 7));
    } else if (strncmp(line, "clipboard ", 10) == 0) {
        replay_add(on, scrim, R.x, R.y, R.down, false)->clipboard = must_alloc(strdup(line + 10));
    } else if (strncmp(line, "type ", 5) == 0) {
        const size_t length = strlen(line + 5), most = sizeof ((Input *)0)->text - 1;
        if (length > most) {
            fprintf(stderr, "gooey: replay: a `type` line holds at most %zu bytes, and this one has %zu, so write it as more than one: %s\n", most, length, line);
            return false;
        }
        R.composing[0] = 0;
        SDL_strlcpy(replay_add(on, scrim, R.x, R.y, R.down, true)->in.text, line + 5, sizeof ((Input *)0)->text);
    } else if (strncmp(line, "compose ", 8) == 0) {
        /* It stays until the text arrives, as with a real input method. */
        SDL_utf8strlcpy(R.composing, line + 8, sizeof R.composing);
        replay_add(on, scrim, R.x, R.y, R.down, true);
    } else if (strncmp(line, "key ", 4) == 0) {
        const char *name = line + 4;
        bool ctrl = false, shift = false, alt = false, super = false;
        for (;;) {
            if (strncmp(name, "Ctrl+", 5) == 0) { ctrl = true; name += 5; }
            else if (strncmp(name, "Shift+", 6) == 0) { shift = true; name += 6; }
            else if (strncmp(name, "Alt+", 4) == 0) { alt = true; name += 4; }
            else if (strncmp(name, "Super+", 6) == 0) { super = true; name += 6; }
            else break;
        }
        const SDL_Keycode key = SDL_GetKeyFromName(strcmp(name, "Enter") == 0 ? "Return" : name);
        if (key == SDLK_UNKNOWN) {
            fprintf(stderr, "gooey: replay: unknown key: %s\n", name);
            return false;
        }
        ReplayLine *added = replay_add(on, scrim, R.x, R.y, R.down, true);
        added->in.keys[0] = (KeyEvent){key, ctrl, shift, alt, super};
        added->in.key_count = 1;
    } else {
        fprintf(stderr, "gooey: replay: can't read: %s\n", line);
        return false;
    }
    return true;
}

static void replay_load(const char *path) {
    char *text = SDL_LoadFile(path, NULL);
    if (!text) die("replay");
    char *save = NULL;
    for (char *line = strtok_r(text, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        if (!replay_parse(line)) exit(1);
    }
    SDL_free(text);
}

static void replay_free(void) {
    for (int i = 0; i < G.replay_count; i++) {
        if (G.replay[i].aim) free(G.replay[i].aim->name);
        free(G.replay[i].aim);
        free(G.replay[i].target);
        free(G.replay[i].snapshot);
        free(G.replay[i].clipboard);
        free(G.replay[i].expect);
        free(G.replay[i].outputs);
        free(G.replay[i].tree);
    }
    free(G.replay);
}

#ifdef GOOEY_WAYLAND

static void buffer_release(void *data, struct wl_buffer *buffer) {
    (void)buffer;
    ((ShmBuffer *)data)->busy = false;
}

static const struct wl_buffer_listener buffer_listener = {.release = buffer_release};

static void buffer_pair_free(ShmBuffer buffers[2], void **mapping, size_t size) {
    for (int i = 0; i < 2; i++) {
        if (buffers[i].canvas) SDL_DestroySurface(buffers[i].canvas);
        if (buffers[i].buffer) wl_buffer_destroy(buffers[i].buffer);
        buffers[i] = (ShmBuffer){0};
    }
    if (*mapping) munmap(*mapping, size);
    *mapping = NULL;
}

/* After a picture at the new size has been committed, what was shown before it can go. */
static void old_buffers_free(Surface *s) {
    if (s->old_mapping) buffer_pair_free(s->old_buffers, &s->old_mapping, s->old_mapping_size);
}

static void buffers_free(Surface *s) {
    old_buffers_free(s);
    buffer_pair_free(s->buffers, &s->mapping, s->mapping_size);
    s->drawn = NULL;
    s->shown = NULL;
}

/* The old buffers stay with the compositor, which may still be showing one, until the first picture in the new ones is committed. */
static void buffers_alloc(Surface *s, int width, int height) {
    old_buffers_free(s);
    if (s->mapping) {
        for (int i = 0; i < 2; i++) {
            s->old_buffers[i] = s->buffers[i];
            if (s->old_buffers[i].buffer) wl_buffer_set_user_data(s->old_buffers[i].buffer, &s->old_buffers[i]);
            s->buffers[i] = (ShmBuffer){0};
        }
        s->old_mapping = s->mapping;
        s->old_mapping_size = s->mapping_size;
        s->mapping = NULL;
        s->drawn = NULL;
        s->shown = NULL;
    }
    int stride = width * 4;
    size_t one = (size_t)stride * (size_t)height;
    s->mapping_size = one * 2;
    int fd = memfd_create("gooey", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, (off_t)s->mapping_size) < 0) die(strerror(errno));
    s->mapping = mmap(NULL, s->mapping_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (s->mapping == MAP_FAILED) die(strerror(errno));
    struct wl_shm_pool *pool = wl_shm_create_pool(G.shm, fd, (int32_t)s->mapping_size);
    for (int i = 0; i < 2; i++) {
        ShmBuffer *b = &s->buffers[i];
        b->pixels = (char *)s->mapping + (size_t)i * one;
        b->buffer = wl_shm_pool_create_buffer(pool, (int32_t)((size_t)i * one), width, height, stride, WL_SHM_FORMAT_ARGB8888);
        wl_buffer_add_listener(b->buffer, &buffer_listener, b);
        b->canvas = SDL_CreateSurfaceFrom(width, height, SDL_PIXELFORMAT_ARGB8888, b->pixels, stride);
        if (!b->canvas) die("canvas");
        b->stale_all = true;
    }
    wl_shm_pool_destroy(pool);
    close(fd);
}

#endif

/* For news a listener gets that no SDL event carries; otherwise the frame loop's wait would only notice when it next timed out. */
static void frame_loop_wake(void) {
    const Uint32 event = atomic_load(&G.wake_event);
    if (event) {
        SDL_Event e;
        SDL_zero(e);
        e.type = event;
        SDL_PushEvent(&e);
    }
}

/* A task waiting on a socket, a timer or the blocking pool only wakes when the frame loop asks the scheduler, which it does before waiting.
 * So while the loop waits for SDL, this thread waits on the reactor's descriptor and wakes the loop the way a stream does. It touches none of
 * the program's data, since none of it can cross threads. Once it has woken the loop, it waits until the loop has looked; otherwise the
 * descriptor would still be readable and it would wake it again and again. `watch_told` is set before the wake-up, so the loop can't look without seeing it. */
static void *reactor_watch(void *unused) {
    (void)unused;
    bool told = false;
    for (;;) {
        struct pollfd fds[2] = {{.fd = G.watch_pipe[0], .events = POLLIN}, {.fd = told ? -1 : G.reactor_fd, .events = POLLIN}};
        if (poll(fds, 2, -1) < 0) continue;
        if (fds[0].revents) {
            char looked[64];
            if (read(G.watch_pipe[0], looked, sizeof looked) <= 0) return NULL; /* closed: the loop is over */
            told = false;
        }
        if (fds[1].revents && !told) {
            atomic_store(&G.watch_told, true);
            frame_loop_wake();
            told = true;
        }
    }
}

/* Runs the tasks that can run and returns whether any did, or -1 if this one is unwinding. `due_ms` gets when one of their timers is due, or -1. */
static int frame_tasks(bool replaying, int64_t *due_ms) {
    *due_ms = -1;
    if (!sl_frame_tasks_hook) return 0;
    int fd = -1;
    const int ran = sl_frame_tasks_hook(replaying ? 1 : 0, due_ms, &fd);
    if (ran < 0 || fd < 0) return ran;
    if (!G.watching && pipe(G.watch_pipe) == 0) {
        fcntl(G.watch_pipe[0], F_SETFD, FD_CLOEXEC);
        fcntl(G.watch_pipe[1], F_SETFD, FD_CLOEXEC);
        G.reactor_fd = fd;
        G.watching = pthread_create(&G.watcher, NULL, reactor_watch, NULL) == 0;
        if (!G.watching) die("can't start a thread to watch for tasks");
    } else if (G.watching && atomic_exchange(&G.watch_told, false)) {
        (void)!write(G.watch_pipe[1], "", 1);
    }
    return ran;
}

static void reactor_watch_stop(void) {
    if (!G.watching) return;
    close(G.watch_pipe[1]);
    pthread_join(G.watcher, NULL);
    close(G.watch_pipe[0]);
    G.watching = false;
    atomic_store(&G.watch_told, false);
}

#ifdef GOOEY_WAYLAND

static void layer_configure(void *data, struct zwlr_layer_surface_v1 *layer, uint32_t serial, uint32_t width, uint32_t height) {
    Surface *s = data;
    zwlr_layer_surface_v1_ack_configure(layer, serial);
    int w = width ? (int)width : s->width, h = height ? (int)height : s->height;
    if (!s->configured || w != s->width || h != s->height) {
        s->width = w;
        s->height = h;
        SDL_SetWindowSize(s->window, w, h);
        buffers_alloc(s, w, h);
    }
    s->configured = true;
    s->force_draw = true;
    G.dirty = true;
    frame_loop_wake();
}

static void layer_closed(void *data, struct zwlr_layer_surface_v1 *layer) {
    Surface *s = data;
    (void)layer;
    /* Its output went, or the compositor doesn't want it there. It's made again if still declared, but not at once, since the compositor might only close it again. */
    s->lost = true;
    s->remake_at = (double)(SDL_GetTicksNS() - G.started) / 1e9 + 1.0;
    s->configured = false;
    s->dismissed = s->options.dismissible;
    G.dirty = true;
    frame_loop_wake();
}

static const struct zwlr_layer_surface_v1_listener layer_listener = {.configure = layer_configure, .closed = layer_closed};

static void scrim_configure(void *data, struct zwlr_layer_surface_v1 *layer, uint32_t serial, uint32_t width, uint32_t height) {
    Scrim *scrim = data;
    zwlr_layer_surface_v1_ack_configure(layer, serial);
    if (width && height) wp_viewport_set_destination(scrim->viewport, (int32_t)width, (int32_t)height); /* 0 would be a protocol error */
    wl_surface_attach(scrim->surface, G.scrim_buffer, 0, 0);
    wl_surface_damage_buffer(scrim->surface, 0, 0, 1, 1);
    wl_surface_commit(scrim->surface);
}

static void scrim_closed(void *data, struct zwlr_layer_surface_v1 *layer) {
    (void)data;
    (void)layer;
}

static const struct zwlr_layer_surface_v1_listener scrim_listener = {.configure = scrim_configure, .closed = scrim_closed};

static void registry_global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    (void)data;
    if (strcmp(interface, wl_compositor_interface.name) == 0) {
        G.compositor = wl_registry_bind(registry, name, &wl_compositor_interface, version < 4 ? version : 4);
    } else if (strcmp(interface, wl_shm_interface.name) == 0) {
        G.shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
    } else if (strcmp(interface, zwlr_layer_shell_v1_interface.name) == 0) {
        G.layer_shell = wl_registry_bind(registry, name, &zwlr_layer_shell_v1_interface, version < 4 ? version : 4);
    } else if (strcmp(interface, wp_viewporter_interface.name) == 0) {
        G.viewporter = wl_registry_bind(registry, name, &wp_viewporter_interface, 1);
    }
}

static void registry_global_remove(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data;
    (void)registry;
    (void)name;
}

static const struct wl_registry_listener registry_listener = {.global = registry_global, .global_remove = registry_global_remove};

static SDL_Window *custom_window(int width, int height, const char *name) {
    SDL_PropertiesID props = SDL_CreateProperties();
    SDL_SetBooleanProperty(props, SDL_PROP_WINDOW_CREATE_WAYLAND_SURFACE_ROLE_CUSTOM_BOOLEAN, true);
    SDL_SetNumberProperty(props, SDL_PROP_WINDOW_CREATE_WIDTH_NUMBER, width);
    SDL_SetNumberProperty(props, SDL_PROP_WINDOW_CREATE_HEIGHT_NUMBER, height);
    SDL_SetStringProperty(props, SDL_PROP_WINDOW_CREATE_TITLE_STRING, name);
    SDL_Window *window = SDL_CreateWindowWithProperties(props);
    SDL_DestroyProperties(props);
    if (!window) die("window");
    return window;
}

/* A window with no role isn't shown, and costs a wl_surface, for SDL to sleep on when there are no surfaces and for finding the display. */
static void wayland_connect(void) {
    G.idle_window = custom_window(1, 1, "gooey");
    G.display = SDL_GetPointerProperty(SDL_GetWindowProperties(G.idle_window), SDL_PROP_WINDOW_WAYLAND_DISPLAY_POINTER, NULL);
    if (!G.display) die("Wayland handles");
    struct wl_registry *registry = wl_display_get_registry(G.display);
    wl_registry_add_listener(registry, &registry_listener, NULL);
    wl_display_roundtrip(G.display);
    wl_registry_destroy(registry);
}

static void set_click_through(struct wl_surface *surface) {
    struct wl_region *nothing = wl_compositor_create_region(G.compositor);
    wl_surface_set_input_region(surface, nothing);
    wl_region_destroy(nothing);
}

static struct wl_output *output_at(int index) {
    int count = 0;
    SDL_DisplayID *displays = SDL_GetDisplays(&count);
    struct wl_output *output = index >= 0 && index < count ? SDL_GetPointerProperty(SDL_GetDisplayProperties(displays[index]), SDL_PROP_DISPLAY_WAYLAND_WL_OUTPUT_POINTER, NULL) : NULL;
    SDL_free(displays);
    return output;
}

#endif

/* With no display, GOOEY_HEADLESS_OUTPUTS and the replay line `outputs` name them, comma separated, or `none`. Otherwise there's one with no name. */
int64_t gooey_output_count(void) {
    int count = 0;
    if (G.headless) {
        if (!G.headless_outputs) return 1;
        if (strcmp(G.headless_outputs, "none") == 0) return 0;
        count = 1;
        for (const char *c = G.headless_outputs; *c; c++) count += *c == ',';
        return count;
    }
    SDL_free(SDL_GetDisplays(&count));
    return count;
}

/* The compositor's description of it: on Hyprland, `Make Model Serial (DP-1)`. Empty if there's no such output. */
const char *gooey_output_name(int64_t index) {
    static char name[256];
    name[0] = 0;
    if (index < 0 || index >= gooey_output_count()) return name;
    if (G.headless) {
        const char *at = G.headless_outputs ? G.headless_outputs : "";
        for (int64_t i = 0; i < index; i++) at = strchr(at, ',') + 1;
        SDL_snprintf(name, sizeof name, "%.*s", (int)strcspn(at, ","), at);
        return name;
    }
    int count = 0;
    SDL_DisplayID *displays = SDL_GetDisplays(&count);
    const char *found = displays && index < count ? SDL_GetDisplayName(displays[index]) : NULL;
    SDL_strlcpy(name, found ? found : "", sizeof name);
    SDL_free(displays);
    return name;
}

#ifdef GOOEY_WAYLAND

static void scrim_buffer_make(void) {
    if (G.scrim_buffer) return;
    int fd = memfd_create("gooey-scrim", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, 4) < 0) die(strerror(errno));
    struct wl_shm_pool *pool = wl_shm_create_pool(G.shm, fd, 4);
    G.scrim_buffer = wl_shm_pool_create_buffer(pool, 0, 1, 1, 4, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
}

/* One for each output, because a press on another monitor is just as much outside. They're made first, so what they're under stacks above them. */
static void scrims_make(Surface *s) {
    if (!G.viewporter) {
        fprintf(stderr, "gooey: the compositor doesn't offer wp_viewporter, so clicks outside `%s` can't be seen\n", s->name);
        return;
    }
    scrim_buffer_make();
    int count = (int)gooey_output_count();
    if (count > MAX_OUTPUTS) count = MAX_OUTPUTS;
    for (int i = 0; i < count; i++) {
        Scrim *scrim = &s->scrims[s->scrim_count];
        scrim->window = custom_window(1, 1, s->name);
        scrim->surface = SDL_GetPointerProperty(SDL_GetWindowProperties(scrim->window), SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, NULL);
        scrim->viewport = SDL_GetPointerProperty(SDL_GetWindowProperties(scrim->window), SDL_PROP_WINDOW_WAYLAND_VIEWPORT_POINTER, NULL);
        if (!scrim->viewport) {
            scrim->viewport = wp_viewporter_get_viewport(G.viewporter, scrim->surface);
            scrim->own_viewport = true;
        }
        scrim->layer = zwlr_layer_shell_v1_get_layer_surface(G.layer_shell, scrim->surface, output_at(i), (uint32_t)s->options.layer, "gooey-scrim");
        zwlr_layer_surface_v1_add_listener(scrim->layer, &scrim_listener, scrim);
        zwlr_layer_surface_v1_set_anchor(scrim->layer, 15);
        zwlr_layer_surface_v1_set_size(scrim->layer, 0, 0);
        zwlr_layer_surface_v1_set_exclusive_zone(scrim->layer, -1);
        zwlr_layer_surface_v1_set_keyboard_interactivity(scrim->layer, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
        if (G.inert) set_click_through(scrim->surface);
        wl_surface_commit(scrim->surface);
        s->scrim_count++;
    }
}

static void wayland_surface_make(Surface *s) {
    if (!G.wayland || !G.layer_shell || !G.compositor || !G.shm) {
        fprintf(stderr, "gooey: `Surface(\"%s\")` needs wlr-layer-shell, and the compositor doesn't offer it. A `Window` works anywhere\n", s->name);
        exit(1);
    }
    const SurfaceOptions *o = &s->options;
    s->window = custom_window(s->width, s->height, s->name);
    s->surface = SDL_GetPointerProperty(SDL_GetWindowProperties(s->window), SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, NULL);
    if (!s->surface) die("Wayland handles");
    if (o->dismissible) scrims_make(s);
    s->layer = zwlr_layer_shell_v1_get_layer_surface(G.layer_shell, s->surface, output_at(o->output), (uint32_t)o->layer, s->name);
    zwlr_layer_surface_v1_add_listener(s->layer, &layer_listener, s);
    zwlr_layer_surface_v1_set_size(s->layer, (uint32_t)o->width, (uint32_t)o->height);
    zwlr_layer_surface_v1_set_anchor(s->layer, (uint32_t)o->anchor);
    zwlr_layer_surface_v1_set_margin(s->layer, o->margin_top, o->margin_right, o->margin_bottom, o->margin_left);
    zwlr_layer_surface_v1_set_exclusive_zone(s->layer, G.inert || G.no_exclusive ? 0 : o->exclusive);
    const int keyboard = G.inert ? 0 : o->keyboard;
    zwlr_layer_surface_v1_set_keyboard_interactivity(s->layer, keyboard == 2 ? ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE : keyboard == 1 ? ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND : ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
    if (G.inert || o->input == INPUT_NONE) set_click_through(s->surface);
    wl_surface_commit(s->surface);
    wl_display_roundtrip(G.display);
    if (keyboard) SDL_StartTextInput(s->window);
}

/*
 * The changes layer shell allows on an existing surface. They're requested and committed with the picture already up, so that stays on
 * screen. A new size only takes once the compositor's configure says so, so nothing's drawn until then; a round trip makes that now.
 * `width` and `height` are the size to reach, or -1 when the compositor decides.
 */
static void wayland_surface_adjust(Surface *s, const SurfaceOptions *was, int width, int height) {
    const SurfaceOptions *o = &s->options;
    if (o->width != was->width || o->height != was->height) zwlr_layer_surface_v1_set_size(s->layer, (uint32_t)o->width, (uint32_t)o->height);
    if (o->margin_top != was->margin_top || o->margin_right != was->margin_right || o->margin_bottom != was->margin_bottom || o->margin_left != was->margin_left) {
        zwlr_layer_surface_v1_set_margin(s->layer, o->margin_top, o->margin_right, o->margin_bottom, o->margin_left);
    }
    if (o->exclusive != was->exclusive && !G.inert && !G.no_exclusive) zwlr_layer_surface_v1_set_exclusive_zone(s->layer, o->exclusive);
    if (o->keyboard != was->keyboard && !G.inert) {
        zwlr_layer_surface_v1_set_keyboard_interactivity(s->layer, o->keyboard == 2 ? ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE : o->keyboard == 1 ? ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND : ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
        if (o->keyboard) SDL_StartTextInput(s->window);
        else SDL_StopTextInput(s->window);
    }
    if (o->input != was->input && !G.inert) {
        if (o->input == INPUT_NONE) set_click_through(s->surface);
        else wl_surface_set_input_region(s->surface, NULL); /* the whole of it, until a picture says what's drawn */
        s->input_hash = 0;
        s->force_draw = true;
    }
    const bool resized = width != s->width || height != s->height;
    if (resized) s->configured = false;
    wl_surface_commit(s->surface);
    if (resized) wl_display_roundtrip(G.display);
    else wl_display_flush(G.display);
}

/* `INPUT_DRAWN`: the pointer is taken only on what's drawn, as a few rectangles. Each is something painted (a box's background, its
 * border, a picture or text) as far as its clips show it, and includes what's inside it. Past `MAX_INPUT_RECTS`, the last one grows to
 * cover the rest. The region is set with the picture it comes from, and only when it changed. */
enum { MAX_INPUT_RECTS = 32 };

static uint32_t hash_bytes(uint32_t hash, const void *data, size_t size);

static void input_region_drawn(Surface *s, Clay_RenderCommandArray commands) {
    SDL_Rect rects[MAX_INPUT_RECTS];
    int count = 0;
    Clay_BoundingBox clips[MAX_DEPTH], clip = {-1e9f, -1e9f, 2e9f, 2e9f};
    int depth = 0;
    for (int32_t i = 0; i < commands.length; i++) {
        const Clay_RenderCommand *c = Clay_RenderCommandArray_Get(&commands, i);
        const Clay_BoundingBox b = c->boundingBox;
        const float x0 = fmaxf(clip.x, b.x), y0 = fmaxf(clip.y, b.y), x1 = fminf(clip.x + clip.width, b.x + b.width), y1 = fminf(clip.y + clip.height, b.y + b.height);
        if (c->commandType == CLAY_RENDER_COMMAND_TYPE_SCISSOR_START) {
            if (depth < MAX_DEPTH) clips[depth++] = clip;
            clip = (Clay_BoundingBox){x0, y0, x1 - x0, y1 - y0};
            continue;
        }
        if (c->commandType == CLAY_RENDER_COMMAND_TYPE_SCISSOR_END) {
            if (depth > 0) clip = clips[--depth];
            continue;
        }
        if (c->commandType == CLAY_RENDER_COMMAND_TYPE_NONE) continue;
        const SDL_Rect r = {(int)floorf(x0), (int)floorf(y0), (int)ceilf(x1) - (int)floorf(x0), (int)ceilf(y1) - (int)floorf(y0)};
        if (r.w <= 0 || r.h <= 0) continue;
        bool inside = false;
        for (int k = 0; k < count && !inside; k++) {
            inside = r.x >= rects[k].x && r.y >= rects[k].y && r.x + r.w <= rects[k].x + rects[k].w && r.y + r.h <= rects[k].y + rects[k].h;
        }
        if (inside) continue;
        if (count < MAX_INPUT_RECTS) {
            rects[count++] = r;
        } else {
            SDL_Rect *last = &rects[count - 1];
            SDL_GetRectUnion(last, &r, last);
        }
    }
    const uint32_t hash = hash_bytes(2166136261u, rects, sizeof rects[0] * (size_t)count) | 1; /* never 0, which is none yet */
    if (hash == s->input_hash) return;
    s->input_hash = hash;
    struct wl_region *region = wl_compositor_create_region(G.compositor);
    for (int k = 0; k < count; k++) wl_region_add(region, rects[k].x, rects[k].y, rects[k].w, rects[k].h);
    wl_surface_set_input_region(s->surface, region);
    wl_region_destroy(region);
}

static void wayland_surface_free(Surface *s) {
    if (s->layer) zwlr_layer_surface_v1_destroy(s->layer);
    for (int i = 0; i < s->scrim_count; i++) {
        Scrim *scrim = &s->scrims[i];
        zwlr_layer_surface_v1_destroy(scrim->layer);
        if (scrim->own_viewport) wp_viewport_destroy(scrim->viewport);
        SDL_DestroyWindow(scrim->window);
    }
    buffers_free(s);
}

static void frame_done(void *data, struct wl_callback *callback, uint32_t time) {
    Surface *s = data;
    (void)time;
    wl_callback_destroy(callback);
    s->frame_callback = NULL;
    G.told_at = SDL_GetTicksNS();
    const Uint32 event = atomic_load(&G.wake_event);
    if (event) SDL_PushEvent(&(SDL_Event){.type = event + 1}); /* only to end the wait: it's no reason for a frame by itself */
}

static const struct wl_callback_listener frame_listener = {.done = frame_done};

/* Sent with a picture, so the compositor says when it's time for the next: after showing this one, at the display's refresh, and not while nobody can see it. One at a time is enough for that. */
static void frame_ask(Surface *s) {
    if (!s->surface || s->frame_callback) return;
    s->frame_callback = wl_surface_frame(s->surface);
    wl_callback_add_listener(s->frame_callback, &frame_listener, s);
    s->frame_asked = SDL_GetTicksNS();
}

static void frame_forget(Surface *s) {
    if (s->frame_callback) wl_callback_destroy(s->frame_callback);
    s->frame_callback = NULL;
}

static void wayland_commit(Surface *s, ShmBuffer *target) {
    frame_ask(s);
    wl_surface_attach(s->surface, target->buffer, 0, 0);
    wl_surface_damage_buffer(s->surface, 0, 0, s->width, s->height);
    wl_surface_commit(s->surface);
    target->busy = true;
    old_buffers_free(s);
    wl_display_flush(G.display);
}

static void stale_add(ShmBuffer *b, const SDL_Rect *changed, int count) {
    if (b->stale_all) return;
    if (b->stale_count + count > MAX_CHANGED) {
        b->stale_all = true;
        return;
    }
    memcpy(b->stale + b->stale_count, changed, (size_t)count * sizeof *changed);
    b->stale_count += count;
}

/*
 * SDL has no window framebuffer on Wayland: its window surface is a GPU renderer, which loads the driver (well over 100 MB on NVIDIA) to upload a texture.
 * So a window's canvas goes to the compositor in shared memory, as a layer surface's does, on SDL's own wl_surface. SDL still sizes and scales it: it sets
 * the viewport and acks a resize when its frame callback, which rides on these commits, comes back. The canvas is kept, so only what changed since a buffer
 * was last sent is copied into it, and the buffer the compositor released since the last frame is the one that's behind by the least.
 */
static void window_present_shm(Surface *s, const SDL_Rect *changed, int count) {
    const int width = s->canvas->w, height = s->canvas->h;
    if (!s->buffers[0].canvas || s->buffers[0].canvas->w != width || s->buffers[0].canvas->h != height) {
        buffers_alloc(s, width, height);
        s->drawn = s->canvas;
    }
    for (int i = 0; i < 2; i++) stale_add(&s->buffers[i], changed, count);
    ShmBuffer *target = s->shown && !s->shown->busy ? s->shown : !s->buffers[0].busy ? &s->buffers[0] : !s->buffers[1].busy ? &s->buffers[1] : NULL;
    if (!target) {
        s->pending_draw = true; /* sent when one comes back */
        return;
    }
    const SDL_Rect whole = {0, 0, width, height};
    const SDL_Rect *copy = target->stale_all ? &whole : target->stale;
    const int copies = target->stale_all ? 1 : target->stale_count;
    for (int i = 0; i < copies; i++) {
        const SDL_Rect *r = &copy[i];
        const size_t row = (size_t)r->w * 4;
        for (int y = r->y; y < r->y + r->h; y++) {
            memcpy((char *)target->pixels + (size_t)y * (size_t)target->canvas->pitch + (size_t)r->x * 4, (const char *)s->canvas->pixels + (size_t)y * (size_t)s->canvas->pitch + (size_t)r->x * 4, row);
        }
        wl_surface_damage_buffer(s->surface, r->x, r->y, r->w, r->h);
    }
    target->stale_count = 0;
    target->stale_all = false;
    frame_ask(s);
    wl_surface_attach(s->surface, target->buffer, 0, 0);
    wl_surface_commit(s->surface);
    target->busy = true;
    s->shown = target;
    s->pending_draw = false;
    old_buffers_free(s);
    wl_display_flush(G.display);
}

#else

static void wayland_surface_make(Surface *s) {
    fprintf(stderr, "gooey: `Surface(\"%s\")` is a Wayland layer-shell surface, so it only works on Linux. A `Window` works anywhere\n", s->name);
    exit(1);
}

static void wayland_surface_free(Surface *s) { (void)s; }

static void wayland_surface_adjust(Surface *s, const SurfaceOptions *was, int width, int height) {
    (void)s;
    (void)was;
    (void)width;
    (void)height;
}

static void input_region_drawn(Surface *s, Clay_RenderCommandArray commands) {
    (void)s;
    (void)commands;
}

static void wayland_commit(Surface *s, ShmBuffer *target) {
    (void)s;
    (void)target;
}

static void frame_ask(Surface *s) { (void)s; }
static void frame_forget(Surface *s) { (void)s; }

static void window_present_shm(Surface *s, const SDL_Rect *changed, int count) {
    (void)s;
    (void)changed;
    (void)count;
}

#endif

static void clay_error(Clay_ErrorData error) {
    static uint32_t told;
    if (told & (1u << error.errorType)) return;
    told |= 1u << error.errorType;
    fprintf(stderr, "gooey: clay: %.*s\n", error.errorText.length, error.errorText.chars);
}

static Clay_Dimensions measure_text(Clay_StringSlice text, Clay_TextElementConfig *config, void *user_data);

/* All Clay remembers between frames is caches, so a surface can start it over whenever they fill up. */
static void clay_start(Surface *s) {
    Clay_SetCurrentContext(NULL);
    Clay_SetMaxElementCount(s->max_boxes);
    Clay_SetMaxMeasureTextCacheWordCount(s->max_boxes * 2);
    const uint32_t size = Clay_MinMemorySize();
    if (size > s->clay_size) {
        free(s->clay_memory);
        s->clay_memory = must_alloc(malloc(size));
        s->clay_size = size;
    }
    s->clay = Clay_Initialize(Clay_CreateArenaWithCapacityAndMemory(s->clay_size, s->clay_memory), (Clay_Dimensions){(float)s->width, (float)s->height}, (Clay_ErrorHandler){clay_error, 0});
    Clay_SetMeasureTextFunction(measure_text, NULL);
}

/* A new size, or a display with a new number of pixels per point. Everything measured so far was measured at the old one. */
static void surface_set_size(Surface *s, int width, int height, float scale) {
    if (s->canvas && width == s->width && height == s->height && scale == s->scale) return;
    const bool rescaled = scale != s->scale;
    s->width = width;
    s->height = height;
    s->scale = scale;
    if (s->canvas) SDL_DestroySurface(s->canvas);
    s->canvas = SDL_CreateSurface((int)lroundf((float)width * scale), (int)lroundf((float)height * scale), SDL_PIXELFORMAT_ARGB8888);
    if (!s->canvas) die("canvas");
    SDL_SetSurfaceBlendMode(s->canvas, SDL_BLENDMODE_NONE);
    s->drawn = NULL;
    s->force_draw = true;
    if (rescaled) clay_start(s);
    G.dirty = true;
}

static void window_sync(Surface *s) {
    int width = 0, height = 0, pixels_wide = 0, pixels_tall = 0;
    SDL_GetWindowSize(s->window, &width, &height);
    SDL_GetWindowSizeInPixels(s->window, &pixels_wide, &pixels_tall);
    if (width > 0 && height > 0 && pixels_wide > 0) surface_set_size(s, width, height, (float)pixels_wide / (float)width);
}

static void window_make(Surface *s) {
    s->window = SDL_CreateWindow(s->title, s->width, s->height, SDL_WINDOW_HIGH_PIXEL_DENSITY | (s->options.resizable ? SDL_WINDOW_RESIZABLE : 0));
    if (!s->window) die("window");
    window_sync(s);
    SDL_StartTextInput(s->window);
#ifdef GOOEY_WAYLAND
    s->surface = SDL_GetPointerProperty(SDL_GetWindowProperties(s->window), SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, NULL); /* for the compositor's frame signal, which SDL doesn't pass on */
    s->shm_window = G.wayland && G.shm && s->surface && !SDL_getenv("GOOEY_SDL_SURFACE");
#endif
}

/* The canvas's pixels go to the window as they are: it's opaque, so what `Window` didn't paint would be black anyway. Only what changed is sent, since the copy to the GPU is a window's biggest cost. */
static void window_present(Surface *s, const SDL_Rect *changed, int count) {
    if (s->shm_window) {
        window_present_shm(s, changed, count);
        return;
    }
    SDL_Surface *screen = SDL_GetWindowSurface(s->window);
    if (!screen) die("window surface");
    for (int i = 0; i < count; i++) SDL_BlitSurface(s->canvas, &changed[i], screen, &changed[i]);
    frame_ask(s);
    SDL_UpdateWindowSurfaceRects(s->window, changed, count);
}

/* What last reached a window, or NULL. */
static SDL_Surface *window_reached(const Surface *s) {
    if (s->shm_window) return s->shown ? s->shown->canvas : NULL;
    return SDL_GetWindowSurface(s->window);
}

/* A size of 0 on a side not anchored at both ends, so it can't stretch across, is a mistake the compositor would end the program for. */
static void options_check(const char *name, const SurfaceOptions *options) {
    const bool wide = (options->anchor & 12) == 12, tall = (options->anchor & 3) == 3;
    if (options->window && (options->width <= 0 || options->height <= 0)) {
        fprintf(stderr, "gooey: window `%s` needs a width and a height to start at\n", name);
        exit(1);
    }
    if ((options->width == 0 && !wide) || (options->height == 0 && !tall)) {
        fprintf(stderr, "gooey: surface `%s` has no %s, so it needs one or anchors on both sides\n", name, options->width == 0 && !wide ? "width" : "height");
        exit(1);
    }
}

static Surface *surface_make(const char *name, const SurfaceOptions *options, const char *title) {
    Surface *s = must_alloc(calloc(1, sizeof *s));
    s->name = must_alloc(strdup(name));
    s->title = must_alloc(strdup(title));
    s->options = *options;
    s->scale = G.headless ? G.headless_scale : 1.0f;
    s->max_boxes = FIRST_BOXES;
    s->mouse_x = s->mouse_y = -1;
    s->force_draw = true;
    options_check(name, options);
    s->width = options->width ? options->width : 1440 - options->margin_left - options->margin_right;
    s->height = options->height ? options->height : 900 - options->margin_top - options->margin_bottom;

    clay_start(s);

    if (G.headless) {
        surface_set_size(s, s->width, s->height, s->scale);
        s->configured = true;
    } else if (options->window) {
        window_make(s);
        s->configured = true;
    } else {
        wayland_surface_make(s);
    }

    Surface **end = &G.surfaces;
    while (*end) end = &(*end)->next;
    *end = s;
    return s;
}

static void test_texts_free(Surface *s);
static void test_nodes_clear(Surface *s);
static bool recording(void);

static void kept_free_all(Surface *s);
static void paint_buffers_free(void);
static void kept_sweep(Surface *s);
static void runs_free(void);
static void images_sweep(void);
static void pixels_sweep(void);
static void gpu_release_all(void);

static void surface_free(Surface *s) {
    Surface **link = &G.surfaces;
    while (*link != s) link = &(*link)->next;
    *link = s->next;
    frame_forget(s);
    kept_free_all(s);
    wayland_surface_free(s);
    if (s->canvas) SDL_DestroySurface(s->canvas);
    if (s->window) SDL_DestroyWindow(s->window);
    free(s->bands);
    free(s->clay_memory);
    free(s->items);
    free(s->hits);
    test_texts_free(s);
    free(s->name);
    free(s->title);
    free(s);
#ifdef GOOEY_WAYLAND
    if (G.display) wl_display_flush(G.display);
#endif
}

static Surface *surface_of_window(SDL_WindowID id) {
    for (Surface *s = G.surfaces; s; s = s->next) {
        if (s->window && SDL_GetWindowID(s->window) == id) return s;
    }
    return NULL;
}

static Surface *surface_of_scrim(SDL_WindowID id) {
    for (Surface *s = G.surfaces; s; s = s->next) {
        for (int i = 0; i < s->scrim_count; i++) {
            if (SDL_GetWindowID(s->scrims[i].window) == id) return s;
        }
    }
    return NULL;
}

/* A font id holds everything measuring and drawing need: the face, the size, and the tracking in whole pixels, added after every character as in CSS. */
int64_t gooey_font(int64_t face, int64_t size, int64_t tracking) {
    if (face < 0 || face >= FACE_COUNT || size < 1 || size >= MAX_FONT_SIZE || tracking < -8 || tracking > 7) {
        fprintf(stderr, "gooey: no such font: face %lld, size %lld, tracking %lld\n", (long long)face, (long long)size, (long long)tracking);
        exit(1);
    }
    return face | (size << 2) | ((tracking + 8) << 8);
}

static int font_face(int64_t id) { return (int)(id & 3); }
static int font_size(int64_t id) { return (int)((id >> 2) & 63); }
static int font_tracking(int64_t id) { return (int)((id >> 8) & 15) - 8; }

/* Measuring and drawing happen in the pixels of the surface they're for, so text is as sharp as the display it's on. */
static float scale_now(void) { return G.current ? G.current->scale : 1.0f; }
static int to_pixels(int points) { return (int)lroundf((float)points * scale_now()); }
static int font_pixels(int64_t id) {
    const int size = to_pixels(font_size(id));
    return size < MAX_PIXEL_SIZE ? size : MAX_PIXEL_SIZE - 1;
}

/* Opened the first time something needs it, so a program pays only for the sizes it uses. */
static TTF_Font *font_open(int64_t id) {
    const int pixels = font_pixels(id);
    TTF_Font **slot = &G.fonts[font_face(id)][pixels];
    if (!*slot) {
        static const struct { const unsigned char *data; size_t size; } FACES[FACE_COUNT] = {
            {FONT_SANS, sizeof FONT_SANS},
            {FONT_SANS_MEDIUM, sizeof FONT_SANS_MEDIUM},
            {FONT_MONO, sizeof FONT_MONO},
            {FONT_MONO_MEDIUM, sizeof FONT_MONO_MEDIUM},
        };
        if (!TTF_WasInit() && !TTF_Init()) die("TTF_Init"); /* a program can measure text before it opens anything */
        *slot = TTF_OpenFontIO(SDL_IOFromConstMem(FACES[font_face(id)].data, FACES[font_face(id)].size), true, (float)pixels);
        if (!*slot) die("font");
        TTF_SetFontHinting(*slot, TTF_HINTING_LIGHT);
        int cap = 0;
        TTF_GetGlyphMetrics(*slot, 'H', NULL, NULL, NULL, &cap, NULL);
        G.caps[font_face(id)][pixels] = (uint8_t)cap;
        int advance = 0;
        TTF_GetGlyphMetrics(*slot, 'M', NULL, NULL, NULL, NULL, &advance);
        G.cells[font_face(id)][pixels] = (uint8_t)advance;
    }
    return *slot;
}

static size_t rune_length(const char *text, size_t left) {
    size_t n = 1;
    while (n < left && ((unsigned char)text[n] & 0xC0) == 0x80) n++;
    return n;
}

static TTF_Font *fallback_at_size(int which, int size) {
    TTF_Font **slot = &G.fallbacks[which].at_size[size];
    if (!*slot) {
        const SDL_PropertiesID props = SDL_CreateProperties();
        SDL_SetStringProperty(props, TTF_PROP_FONT_CREATE_FILENAME_STRING, G.fallbacks[which].file);
        SDL_SetFloatProperty(props, TTF_PROP_FONT_CREATE_SIZE_FLOAT, (float)size);
        SDL_SetNumberProperty(props, TTF_PROP_FONT_CREATE_FACE_NUMBER, G.fallbacks[which].index);
        *slot = TTF_OpenFontWithProperties(props);
        SDL_DestroyProperties(props);
        if (*slot) TTF_SetFontHinting(*slot, TTF_HINTING_LIGHT);
    }
    return *slot;
}

/* Asks fontconfig which installed font has this character. Returns the new fallback's number, or -1 if there's no room or no answer. */
static int fallback_find(Uint32 rune, const char *family) {
    if (G.fallback_count == MAX_FALLBACKS) return -1;
    char command[128], file[512] = "";
    int index = 0;
    SDL_snprintf(command, sizeof command, "fc-match -f '%%{index} %%{file}' '%s:charset=%x' 2>/dev/null", family, rune);
    FILE *pipe = popen(command, "r");
    if (!pipe) return -1;
    const int got = fscanf(pipe, "%d %511[^\n]", &index, file);
    pclose(pipe);
    if (got != 2) return -1;
    for (int i = 0; i < G.fallback_count; i++) {
        if (strcmp(G.fallbacks[i].file, file) == 0) return i;
    }
    SDL_strlcpy(G.fallbacks[G.fallback_count].file, file, sizeof G.fallbacks[0].file);
    G.fallbacks[G.fallback_count].index = index & 0xFFFF; /* the high bits name an instance of a variable font */
    return G.fallback_count++;
}

/*
 * Geist covers Latin and Cyrillic, and a window title can be anything, so text is checked as it comes in. A character no open font has
 * runs fc-match once (about 7 ms), and only fonts really needed get opened, at the sizes they're needed in.
 */
static void fallbacks_cover(int64_t id, const char *text) {
    const char *at = text;
    for (; *at; at++) {
        if ((unsigned char)*at >= 0x80) break;
    }
    if (!*at) return;
    TTF_Font *font = font_open(id);
    const int face = font_face(id), size = font_pixels(id);
    size_t left = strlen(at);
    for (Uint32 rune; (rune = SDL_StepUTF8(&at, &left)) != 0;) {
        if (rune < 0x80 || TTF_FontHasGlyph(font, rune) || (G.pictures && TTF_FontHasGlyph(G.pictures, rune))) continue;
        if (G.no_font_has[rune / 8] & (1u << (rune % 8))) continue;
        if ((rune >= 0x200B && rune <= 0x200F) || (rune >= 0xFE00 && rune <= 0xFE0F) || rune >= 0xE0000) continue; /* joiners and selectors, which show nothing */
        bool covered = false;
        for (int i = 0; i < G.fallback_count && !covered; i++) {
            TTF_Font *fallback = fallback_at_size(i, size);
            covered = fallback && fallback != G.pictures && TTF_FontHasGlyph(fallback, rune);
            if (covered && !(G.fallbacks_attached[face][size] & (1u << i))) {
                TTF_AddFallbackFont(font, fallback);
                G.fallbacks_attached[face][size] |= (uint8_t)(1u << i);
            }
        }
        if (covered) continue;
        const bool emoji = rune >= 0x1F000 || (rune >= 0x2600 && rune <= 0x27BF);
        for (int attempt = emoji ? 0 : 1; attempt < 2 && !covered; attempt++) {
            const int found = fallback_find(rune, attempt == 0 ? "emoji" : "sans");
            TTF_Font *fallback = found >= 0 ? fallback_at_size(found, size) : NULL;
            if (!fallback || !TTF_FontHasGlyph(fallback, rune)) continue;
            covered = true;
            if (TTF_FontIsScalable(fallback)) {
                TTF_AddFallbackFont(font, fallback);
                G.fallbacks_attached[face][size] |= (uint8_t)(1u << found);
            } else {
                G.pictures = fallback;
            }
        }
        if (!covered) G.no_font_has[rune / 8] |= (uint8_t)(1u << (rune % 8));
    }
}

/*
 * Colour emoji fonts hold pictures of one size (136x128 in Noto's), which SDL_ttf would draw at that size whatever was asked for. So such
 * text is split into stretches: a run of ordinary characters, or one picture and the joiners and modifiers after it, which SDL_ttf can't combine.
 * Returns the stretch's length in bytes, and the picture, or 0.
 */
static size_t next_stretch(TTF_Font *font, const char *text, size_t length, Uint32 *picture) {
    const char *at = text;
    size_t left = length;
    const Uint32 first = SDL_StepUTF8(&at, &left);
    *picture = first >= 0x80 && !TTF_FontHasGlyph(font, first) && TTF_FontHasGlyph(G.pictures, first) ? first : 0;
    for (;;) {
        const char *before = at;
        const Uint32 rune = left ? SDL_StepUTF8(&at, &left) : 0;
        const bool is_picture = rune >= 0x80 && !TTF_FontHasGlyph(font, rune) && TTF_FontHasGlyph(G.pictures, rune);
        const bool joins = rune == 0x200D || (rune >= 0xFE00 && rune <= 0xFE0F) || (rune >= 0x1F3FB && rune <= 0x1F3FF);
        if (rune == 0 || (*picture ? !joins : is_picture)) {
            return (size_t)(before - text);
        }
    }
}

static int picture_width(TTF_Font *font) {
    return TTF_GetFontHeight(font) * 136 / 128;
}

/*
 * Δ, as in "Δ since opened": Geist has none, so it would come from whatever font the machine offers, at that font's size, weight and height,
 * different on each. It's drawn here instead, in mono too: a triangle as tall as the font's capitals, as heavy as its stems and as wide as an A.
 */
static bool is_delta(const char *text, size_t length) { return length >= 2 && (unsigned char)text[0] == 0xCE && (unsigned char)text[1] == 0x94; }

static int delta_width(TTF_Font *f) {
    int advance = 0;
    TTF_GetGlyphMetrics(f, 'A', NULL, NULL, NULL, NULL, &advance);
    return advance;
}

static int run_width(int64_t font, const char *text, size_t length);

/* SDL_ttf has no tracking, so tracked text is measured and drawn a character at a time, on whole pixels, as dbui does. */
static int run_width_now(int64_t font, const char *text, size_t length) {
    if (length == 0) return 0; /* SDL_ttf reads 0 as "up to the end" */
    TTF_Font *f = font_open(font);
    int w = 0;
    const int tracking = to_pixels(font_tracking(font));
    const char *delta = tracking == 0 ? memmem(text, length, "\xCE\x94", 2) : NULL;
    if (delta) return run_width(font, text, (size_t)(delta - text)) + delta_width(f) + run_width(font, delta + 2, length - (size_t)(delta + 2 - text));
    if (tracking == 0 && G.pictures) {
        for (size_t i = 0; i < length;) {
            Uint32 picture;
            const size_t n = next_stretch(f, text + i, length - i, &picture);
            int one = 0;
            if (picture) one = picture_width(f);
            else TTF_GetStringSize(f, text + i, n, &one, NULL);
            w += one;
            i += n;
        }
        return w;
    }
    if (tracking == 0) {
        TTF_GetStringSize(f, text, length, &w, NULL);
        return w;
    }
    for (size_t i = 0; i < length;) {
        const size_t n = rune_length(text + i, length - i);
        int one = 0;
        if (is_delta(text + i, n)) one = delta_width(f);
        else TTF_GetStringSize(f, text + i, n, &one, NULL);
        w += one + tracking;
        i += n;
    }
    /* Characters that take next to no room, drawn tight, can come to less than nothing, and beside that Clay shrinks nothing. */
    return w > 0 ? w : 0;
}

/*
 * Cached run widths: measuring a run shapes it, and most of a frame's text was measured the frame before, by Clay (which forgets what a frame
 * didn't show) and by a program asking how wide something is. A slot is found by a hash of the font, its size in pixels and the text; only the
 * hash is compared, as in Clay's own cache.
 */
enum { WIDTH_SLOTS = 8192 };
static struct { uint64_t hash; int width; } widths[WIDTH_SLOTS];

static int run_width(int64_t font, const char *text, size_t length) {
    if (length == 0) return 0;
    /* Includes how many fallback fonts there are, since a newly found one changes how wide a character missing from the font measures. */
    const int64_t which[2] = {font, font_pixels(font) + 4096 * (G.fallback_count + (G.pictures ? 64 : 0))};
    uint64_t hash = 14695981039346656037ull;
    for (size_t i = 0; i < sizeof which; i++) hash = (hash ^ ((const unsigned char *)which)[i]) * 1099511628211ull;
    for (size_t i = 0; i < length; i++) hash = (hash ^ (unsigned char)text[i]) * 1099511628211ull;
    hash |= 1; /* never the 0 of an empty slot */
    __typeof__(widths[0]) *slot = &widths[(hash >> 1) % WIDTH_SLOTS];
    if (slot->hash != hash) {
        slot->width = run_width_now(font, text, length);
        slot->hash = hash;
    }
    return slot->width;
}

static Clay_Dimensions measure_text(Clay_StringSlice text, Clay_TextElementConfig *config, void *user_data) {
    (void)user_data;
    /* A font's own height, whatever the text. `text_top` uses it to work out where Clay put the line. */
    const float scale = scale_now();
    return (Clay_Dimensions){(float)run_width(config->fontId, text.chars, (size_t)text.length) / scale, (float)TTF_GetFontHeight(font_open(config->fontId)) / scale};
}

/*
 * GOOEY_FRAME_LOG=path: a line for each frame that had input or changed the picture, and a summary at the end. It's for what a person sees on a real display,
 * which a replay can't show. Everything here is behind `if (G.log)`, so without it nothing is paid.
 */
enum { LOG_BUCKETS = 4096 }; /* a tenth of a millisecond each */
typedef enum { SPREAD_PRESS, SPREAD_MOVE, SPREAD_WHEEL, SPREAD_COST, SPREAD_PRESENT, SPREAD_COUNT } LogSpread;
typedef struct FrameLog {
    FILE *file;
    Uint64 input_ns;  /* the oldest input that isn't on screen yet, or 0 */
    LogSpread input;  /* what that was */
    const char *what;
    Uint64 moved_ns;  /* the first move or wheel since the last frame. Those are paced, so what a frame didn't show came after it, and counts towards the next */
    LogSpread moved;
    const char *moved_what;
    Uint64 press_ns;  /* the last press, release or key: what the picture may go on answering for a while */
    int since_press;  /* frames since then */
    Uint64 draw_ns, present_ns, picture_ns;
    bool fresh;       /* input arrived for this frame */
    bool pictured;    /* this frame changed the picture */
    int rows;         /* of pixels drawn again */
    long pixels;      /* and how many pixels that was, as what's drawn again is only as wide as what changed */
    bool was_down;
    int width, height;
    float scale;
    uint64_t missed;
    uint32_t spread[SPREAD_COUNT][LOG_BUCKETS];
} FrameLog;

static void log_open(const char *path) {
    G.log = must_alloc(calloc(1, sizeof *G.log));
    G.log->file = fopen(path, "w");
    if (!G.log->file) {
        fprintf(stderr, "gooey: GOOEY_FRAME_LOG: can't write %s: %s\n", path, strerror(errno));
        exit(1);
    }
    setvbuf(G.log->file, NULL, _IOLBF, 0); /* so what's there is still there if the program's killed */
    fprintf(G.log->file, "# frame\tat\twhat\tlatency\tafter\tframes\tcost\tdraw\tpresent\tmissed\trows\tpixels\n");
}

/* What a person did, at the time it happened. A press, a release or a key is what `after` and `frames` count from. */
static void log_input(const char *what, LogSpread spread, Uint64 at) {
    FrameLog *log = G.log;
    log->fresh = true;
    if (spread != SPREAD_PRESS) {
        if (!log->moved_ns) {
            log->moved_ns = at;
            log->moved = spread;
            log->moved_what = what;
        }
    } else if (!log->input_ns) {
        log->input_ns = at;
        log->input = spread;
        log->what = what;
    }
    if (spread == SPREAD_PRESS) {
        log->press_ns = at;
        log->since_press = 0;
    }
}

static void log_event(const SDL_Event *e) {
    const Uint64 at = e->common.timestamp;
    switch (e->type) {
    case SDL_EVENT_MOUSE_MOTION: log_input("move", SPREAD_MOVE, at); break;
    case SDL_EVENT_MOUSE_BUTTON_DOWN: log_input("press", SPREAD_PRESS, at); break;
    case SDL_EVENT_MOUSE_BUTTON_UP: log_input("release", SPREAD_PRESS, at); break;
    case SDL_EVENT_MOUSE_WHEEL: log_input("wheel", SPREAD_WHEEL, at); break;
    case SDL_EVENT_KEY_DOWN: log_input("key", SPREAD_PRESS, at); break;
    default: break;
    }
}

/* A replay's input, for testing this: it happens when its frame starts. */
static void log_replay_line(const Input *in) {
    FrameLog *log = G.log;
    const Uint64 now = SDL_GetTicksNS();
    if (in->mouse_down != log->was_down) log_input(in->mouse_down ? "press" : "release", SPREAD_PRESS, now);
    else if (in->key_count > 0 || in->text[0]) log_input("key", SPREAD_PRESS, now);
    else if (in->wheel != 0 || in->wheel_x != 0) log_input("wheel", SPREAD_WHEEL, now);
    log->was_down = in->mouse_down;
}

static void log_add(LogSpread spread, Uint64 ns) {
    const Uint64 bucket = ns / 100000;
    G.log->spread[spread][bucket < LOG_BUCKETS ? bucket : LOG_BUCKETS - 1]++;
}

/* Seconds between refreshes of the display a window's on. Anything else is taken as 60 Hz. */
static float display_period(const Surface *s) {
    const SDL_DisplayMode *mode = s && s->window ? SDL_GetCurrentDisplayMode(SDL_GetDisplayForWindow(s->window)) : NULL;
    return mode && mode->refresh_rate > 0 ? 1.0f / mode->refresh_rate : 1.0f / 60.0f;
}

static void log_frame(Uint64 frame_ns) {
    FrameLog *log = G.log;
    const Uint64 now = SDL_GetTicksNS();
    const Surface *s = G.first;
    if (s && (s->width != log->width || s->height != log->height || s->scale != log->scale)) {
        log->width = s->width;
        log->height = s->height;
        log->scale = s->scale;
        fprintf(log->file, "# %dx%d points at %.2fx, %.0f Hz\n", s->width, s->height, (double)s->scale, 1.0 / (double)display_period(s));
    }
    log->since_press++;
    if (!log->input_ns && log->moved_ns) {
        log->input_ns = log->moved_ns;
        log->input = log->moved;
        log->what = log->moved_what;
    }
    const bool had_input = log->input_ns != 0;
    if (log->pictured || had_input || frame_ns > SDL_NS_PER_SECOND / 240) { /* a slow frame is worth saying, whatever it's for */
        char latency[32] = "-", after[32] = "-", frames[32] = "-";
        int missed = 0;
        if (log->pictured) {
            if (had_input) {
                const Uint64 took = now > log->input_ns ? now - log->input_ns : 0;
                SDL_snprintf(latency, sizeof latency, "%.2f", (double)took / 1e6);
                log_add(log->input, took);
            }
            if (log->press_ns && now - log->press_ns < SDL_NS_PER_SECOND * 2) {
                SDL_snprintf(after, sizeof after, "%.2f", (double)(now - log->press_ns) / 1e6);
                SDL_snprintf(frames, sizeof frames, "%d", log->since_press);
            }
            if (G.was_moving && log->picture_ns) {
                missed = (int)lround((double)(now - log->picture_ns) / 1e9 / (double)display_period(s)) - 1;
                if (missed > 0) log->missed += (uint64_t)missed;
                else missed = 0;
            }
            log->picture_ns = now;
            log_add(SPREAD_COST, frame_ns - log->present_ns);
            log_add(SPREAD_PRESENT, log->present_ns);
        }
        fprintf(log->file, "%llu\t%.2f\t%s\t%s\t%s\t%s\t%.2f\t%.2f\t%.2f\t%d\t%d\t%ld\n", (unsigned long long)G.frame_no, (double)(now - G.started) / 1e6, log->what ? log->what : "-", latency, after, frames, (double)(frame_ns - log->present_ns) / 1e6, (double)log->draw_ns / 1e6, (double)log->present_ns / 1e6, missed, log->rows, log->pixels);
    }
    /* Input that hasn't changed anything by the frame after the one it arrived for never will. For motion it's its own frame, since what moved after it is the next frame's. */
    if (log->pictured || !log->fresh || log->input != SPREAD_PRESS) {
        log->input_ns = 0;
        log->what = NULL;
    }
    log->moved_ns = 0;
    log->fresh = log->pictured = false;
    log->draw_ns = log->present_ns = 0;
    log->rows = 0;
    log->pixels = 0;
}

static void log_close(void) {
    static const char *const NAMES[SPREAD_COUNT] = {"press, release or key to picture", "pointer moving to picture", "wheel to picture", "making a picture", "showing a picture"};
    FrameLog *log = G.log;
    for (int spread = 0; spread < SPREAD_COUNT; spread++) {
        uint64_t count = 0, seen = 0;
        for (int i = 0; i < LOG_BUCKETS; i++) count += log->spread[spread][i];
        if (count == 0) continue;
        double half = -1, most = -1, worst = 0;
        for (int i = 0; i < LOG_BUCKETS; i++) {
            seen += log->spread[spread][i];
            if (log->spread[spread][i]) worst = (double)(i + 1) / 10.0;
            if (half < 0 && seen * 2 >= count) half = (double)(i + 1) / 10.0;
            if (most < 0 && seen * 100 >= count * 95) most = (double)(i + 1) / 10.0;
        }
        fprintf(log->file, "# %s: %llu of them, half within %.1f ms, 95%% within %.1f ms, worst %.1f ms\n", NAMES[spread], (unsigned long long)count, half, most, worst);
    }
    fprintf(log->file, "# refreshes missed while something was moving: %llu\n", (unsigned long long)log->missed);
    fclose(log->file);
    free(log);
    G.log = NULL;
}

/*
 * GOOEY_MOTION=hz,seconds: a pointer sweeping over the first surface at that rate, pushed from SDL's timer thread, to measure what motion costs without the real pointer.
 * It stops where it is, and a quarter of a second later the program reports the cost and quits. Only on the real loop: a replay has its own input.
 */
static struct {
    SDL_WindowID window;
    int width, height;
    Uint64 interval, started, until, frames, pictures;
    long events;
    float last_x, last_y, seen_x, seen_y; /* what was pushed last, and what the surface's last frame saw */
    atomic_int stage;                     /* 1 while it moves, 2 while it's still, 3 when it's time to report */
    struct rusage usage;
} Motion;

static void motion_sweep(Uint64 at, float *x, float *y) {
    const double t = (double)(at - Motion.started) / 1e9;
    const double across = fabs(fmod(t * 1.3, 2.0) - 1.0), down = fabs(fmod(t * 0.37, 2.0) - 1.0);
    *x = (float)lround(4 + across * (Motion.width - 8));
    *y = (float)lround(4 + down * (Motion.height - 8));
}

static Uint64 motion_push(void *data, SDL_TimerID timer, Uint64 interval) {
    (void)data;
    (void)timer;
    const Uint64 now = SDL_GetTicksNS();
    if (atomic_load(&Motion.stage) == 2) {
        atomic_store(&Motion.stage, 3);
        frame_loop_wake();
        return 0;
    }
    SDL_Event e;
    SDL_zero(e);
    e.type = SDL_EVENT_MOUSE_MOTION;
    e.motion.windowID = Motion.window;
    motion_sweep(now, &e.motion.x, &e.motion.y);
    Motion.last_x = e.motion.x;
    Motion.last_y = e.motion.y;
    Motion.events++;
    SDL_PushEvent(&e);
    if (now < Motion.until) return interval;
    atomic_store(&Motion.stage, 2);
    return SDL_NS_PER_SECOND / 4;
}

static void motion_start(const Surface *s) {
    const char *asked = SDL_getenv("GOOEY_MOTION");
    double hz = 0, seconds = 0;
    if (!asked || sscanf(asked, "%lf,%lf", &hz, &seconds) != 2 || hz <= 0 || seconds <= 0) {
        fprintf(stderr, "gooey: GOOEY_MOTION is a rate and how long, like 1000,2\n");
        exit(1);
    }
    Motion.window = SDL_GetWindowID(s->window);
    Motion.width = s->width;
    Motion.height = s->height;
    Motion.interval = (Uint64)(1e9 / hz);
    Motion.started = SDL_GetTicksNS();
    Motion.until = Motion.started + (Uint64)(seconds * 1e9);
    Motion.frames = G.frames;
    Motion.pictures = G.commits;
    getrusage(RUSAGE_SELF, &Motion.usage);
    atomic_store(&Motion.stage, 1);
    if (!SDL_AddTimerNS(Motion.interval, motion_push, NULL)) die("GOOEY_MOTION's timer");
}

static void motion_report(void) {
    struct rusage now;
    getrusage(RUSAGE_SELF, &now);
    const double cpu = (double)(now.ru_utime.tv_sec - Motion.usage.ru_utime.tv_sec + now.ru_stime.tv_sec - Motion.usage.ru_stime.tv_sec) + (double)(now.ru_utime.tv_usec - Motion.usage.ru_utime.tv_usec + now.ru_stime.tv_usec - Motion.usage.ru_stime.tv_usec) / 1e6;
    const double seconds = (double)(Motion.until - Motion.started) / 1e9;
    printf("GOOEY motion: %.0f Hz for %.2f s, %ld events, %llu frames (%.1f a second), %llu pictures, %.0f ms of CPU (%.1f%% of a core), last seen at %.0f,%.0f, last sent %.0f,%.0f\n", 1e9 / (double)Motion.interval, seconds, Motion.events, (unsigned long long)(G.frames - Motion.frames), (double)(G.frames - Motion.frames) / seconds, (unsigned long long)(G.commits - Motion.pictures), cpu * 1e3, cpu / seconds * 100, (double)Motion.seen_x, (double)Motion.seen_y, (double)Motion.last_x, (double)Motion.last_y);
    fflush(stdout);
}

/* A script with the old flags in it shouldn't quietly stop being untouchable. */
static void refuse_old_flags(void) {
    if (SDL_getenv("GOOEY_CLICK_THROUGH") || SDL_getenv("GOOEY_NO_KEYBOARD")) {
        fprintf(stderr, "gooey: GOOEY_CLICK_THROUGH and GOOEY_NO_KEYBOARD are gone: GOOEY_INERT does what they did, and leaves windows where they are\n");
        exit(1);
    }
}

extern _Thread_local bool sl_worker_thread;

void gooey_open(void) {
    if (sl_worker_thread) {
        fprintf(stderr, "gooey: a window can't be opened from a task on another core\n");
        exit(101);
    }
    G.started = SDL_GetTicksNS();
    refuse_old_flags();
    /* Replays run on a canvas with no display at all, so tests need nothing but this process. */
    const char *replay = G.test ? NULL : SDL_getenv("GOOEY_REPLAY");
    G.headless = G.test || SDL_getenv("GOOEY_HEADLESS") != NULL;
    G.inert = SDL_getenv("GOOEY_INERT") != NULL;
    G.no_exclusive = SDL_getenv("GOOEY_NO_EXCLUSIVE") != NULL;
    G.report = SDL_getenv("GOOEY_REPORT") != NULL;
    G.check_fit = SDL_getenv("GOOEY_CHECK_FIT") != NULL;
    G.snapshot_dir = SDL_getenv("GOOEY_SNAPSHOT_DIR");
    G.headless_outputs = SDL_getenv("GOOEY_HEADLESS_OUTPUTS");
    const char *scale = SDL_getenv("GOOEY_HEADLESS_SCALE");
    G.headless_scale = scale && SDL_atof(scale) > 0 ? (float)SDL_atof(scale) : 1.0f;
    G.settled = G.test || replay || SDL_getenv("GOOEY_NO_MOTION");
    if (replay) replay_load(replay);
    const char *frame_log = SDL_getenv("GOOEY_FRAME_LOG");
    if (frame_log) log_open(frame_log);
    G.motion = SDL_getenv("GOOEY_MOTION") && !replay && !G.headless;

    if (G.headless) {
        if (!SDL_Init(0)) die("SDL_Init");
    } else {
        SDL_SetHint(SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0"); /* a window's close button is for `Window`'s `onClose` to answer */
#ifdef GOOEY_WAYLAND
        /* SDL_VIDEODRIVER can name another driver for ordinary windows, as tests do with `dummy` for no display at all. It's a list, and desktops
         * set it to things like `wayland,x11`, so what counts is whether Wayland is on it. */
        const char *driver = SDL_getenv("SDL_VIDEODRIVER");
        G.wayland = !driver;
        if (driver) {
            for (const char *at = driver; (at = strstr(at, "wayland")) != NULL; at += 7) {
                if ((at == driver || at[-1] == ',') && (at[7] == '\0' || at[7] == ',')) G.wayland = true;
            }
        }
        if (G.wayland) {
            SDL_SetHint(SDL_HINT_VIDEO_DRIVER, "wayland");
            SDL_SetHint(SDL_HINT_VIDEO_WAYLAND_ALLOW_LIBDECOR, "0"); /* it would be loaded on a compositor with no xdg-decoration, where a window then has no title bar */
        }
#endif
        if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS)) die("SDL_Init");
        atomic_store(&G.wake_event, SDL_RegisterEvents(2)); /* a reason for a frame, and the compositor saying it's ready for one */
#ifdef GOOEY_WAYLAND
        if (G.wayland) {
            if (strcmp(SDL_GetCurrentVideoDriver(), "wayland") != 0) die("needs Wayland");
            wayland_connect();
        }
#endif
    }
    if (!TTF_WasInit() && !TTF_Init()) die("TTF_Init");
    G.engine = TTF_CreateSurfaceTextEngine();
    if (!G.engine) die("text engine");
    G.dirty = true;
}

static void streams_close_all(void);
static void icon_masks_free(void);
static void shadow_masks_free(void);
static void images_free(void);
static atomic_int images_pending; /* asked for and not read yet, which a replay waits for */

static SDL_Cursor *system_cursors[5];

static SDL_Cursor *system_cursor(int shape) {
    if (shape < 0 || shape > 4) return NULL;
    if (!system_cursors[shape]) {
        static const SDL_SystemCursor which[5] = {SDL_SYSTEM_CURSOR_DEFAULT, SDL_SYSTEM_CURSOR_TEXT, SDL_SYSTEM_CURSOR_EW_RESIZE, SDL_SYSTEM_CURSOR_NS_RESIZE, SDL_SYSTEM_CURSOR_NOT_ALLOWED};
        system_cursors[shape] = SDL_CreateSystemCursor(which[shape]);
    }
    return system_cursors[shape];
}

void gooey_close(void) {
    for (int i = 0; i < 5; i++) {
        if (system_cursors[i]) SDL_DestroyCursor(system_cursors[i]);
        system_cursors[i] = NULL;
    }
    streams_close_all();
    reactor_watch_stop();
    if (G.log) log_close();
    if (G.report) {
        printf("GOOEY frames=%llu avg_ms=%.3f worst_ms=%.3f commits=%llu\n", (unsigned long long)G.frames, G.frames ? (double)G.frame_ns / (double)G.frames / 1e6 : 0.0, (double)G.worst_ns / 1e6, (unsigned long long)G.commits);
        fflush(stdout);
    }
    while (G.surfaces) surface_free(G.surfaces);
    if (G.idle_window) SDL_DestroyWindow(G.idle_window);
    atomic_store(&G.wake_event, 0);
#ifdef GOOEY_WAYLAND
    if (G.scrim_buffer) wl_buffer_destroy(G.scrim_buffer);
#endif
    runs_free();
    TTF_DestroySurfaceTextEngine(G.engine);
    icon_masks_free();
    shadow_masks_free();
    images_free();
    paint_buffers_free();
    for (int face = 0; face < FACE_COUNT; face++) {
        for (int size = 0; size < MAX_PIXEL_SIZE; size++) {
            if (G.fonts[face][size]) TTF_CloseFont(G.fonts[face][size]);
        }
    }
    for (int i = 0; i < G.fallback_count; i++) {
        for (int size = 0; size < MAX_PIXEL_SIZE; size++) {
            if (G.fallbacks[i].at_size[size]) TTF_CloseFont(G.fallbacks[i].at_size[size]);
        }
    }
    TTF_Quit();
    gpu_release_all();
    SDL_Quit();
    while (G.text) {
        TextBlock *next = G.text->next;
        free(G.text);
        G.text = next;
    }
    replay_free();
    free(G.eases);
    free(G.kept_values);
    SDL_free(G.clipboard);
    free(G.memory_clipboard);
    files_clear(&G.files);
    files_clear(&files_pending);
}

void gooey_quit(void) { G.quit = true; }

/* The buttons other than the left, as bits: the middle, the right, and a mouse's side buttons, back and forward. The left one is `mouse_down`, which a frame paces. */
static uint8_t button_bit(uint8_t button) {
    switch (button) {
    case SDL_BUTTON_MIDDLE: return 2;
    case SDL_BUTTON_RIGHT: return 4;
    case SDL_BUTTON_X1: return 8;
    case SDL_BUTTON_X2: return 16;
    default: return 0;
    }
}

/*
 * Whether the event should cause a frame. It's added to the input of the surface it happened on, ready for that surface's next frame. Events that only move the pointer or the wheel
 * are paced: however many come, one frame per refresh shows the latest, so a 1,000 Hz mouse costs no more than the display shows. A press or a key is answered at once.
 */
enum { NO_FRAME, FRAME_NOW, FRAME_PACED };

static void surface_add_drop(Surface *s, const char *path) {
    s->drops = must_alloc(SDL_realloc(s->drops, sizeof(char *) * (size_t)(s->drop_count + 1)));
    s->drops[s->drop_count++] = must_alloc(SDL_strdup(path));
}

static int handle_event(const SDL_Event *e) {
    if (e->type == atomic_load(&G.wake_event)) return FRAME_NOW;
    Surface *s;
    switch (e->type) {
    case SDL_EVENT_QUIT:
        /* A request to quit (the system's menu, the end of a session or SIGTERM) is the same as the close button for a program with a window: it may have something to ask first. */
        for (s = G.surfaces; s; s = s->next) {
            if (s->options.window) {
                s->dismissed = true;
                return true;
            }
        }
        G.quit = true;
        return true;
    case SDL_EVENT_DISPLAY_ADDED:
    case SDL_EVENT_DISPLAY_REMOVED:
        /* An output index may mean a different monitor now, and what the compositor closed may be welcome again. */
        for (s = G.surfaces; s; s = s->next) {
            s->lost = s->lost || s->options.output >= 0;
            s->remake_at = 0;
        }
        return true;
    case SDL_EVENT_WINDOW_RESIZED:
    case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
    case SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED:
    case SDL_EVENT_WINDOW_EXPOSED:
        s = surface_of_window(e->window.windowID);
        if (!s || !s->options.window) return false;
        window_sync(s);
        s->force_draw = true;
        return true;
    case SDL_EVENT_WINDOW_HIDDEN:
    case SDL_EVENT_WINDOW_MINIMIZED:
    case SDL_EVENT_WINDOW_OCCLUDED:
    case SDL_EVENT_WINDOW_SHOWN:
    case SDL_EVENT_WINDOW_RESTORED:
    case SDL_EVENT_WINDOW_MAXIMIZED:
        s = surface_of_window(e->window.windowID);
        if (!s || !s->options.window) return false;
        s->hidden = (SDL_GetWindowFlags(s->window) & (SDL_WINDOW_HIDDEN | SDL_WINDOW_MINIMIZED | SDL_WINDOW_OCCLUDED)) != 0;
        if (e->type == SDL_EVENT_WINDOW_SHOWN && s->shm_window) s->force_draw = true; /* SDL takes the buffer away to hide a window */
        return true;
    case SDL_EVENT_WINDOW_CLOSE_REQUESTED:
        s = surface_of_window(e->window.windowID);
        if (!s || !s->options.window) return false;
        s->dismissed = true;
        return true;
    case SDL_EVENT_RENDER_TARGETS_RESET:
    case SDL_EVENT_RENDER_DEVICE_RESET:
        /* SDL's GPU copy of a window's pixels is gone, and only what changes is ever sent to it. */
        for (s = G.surfaces; s; s = s->next) s->force_draw = true;
        return true;
    case SDL_EVENT_WINDOW_MOUSE_LEAVE:
        s = surface_of_window(e->window.windowID);
        if (!s) return false;
        s->beyond = s->options.dismissible;
        /* A press keeps its place until it's let go: the frame that sees the release has to know where it was. */
        if (s->mouse_down) s->leave_next = true;
        else s->mouse_x = s->mouse_y = -1;
        return FRAME_PACED;
    case SDL_EVENT_MOUSE_MOTION:
        s = surface_of_window(e->motion.windowID);
        if (!s) return false;
        if (s->beyond && e->motion.x == s->moved_x && e->motion.y == s->moved_y) return false;
        s->beyond = false;
        s->moved_x = e->motion.x;
        s->moved_y = e->motion.y;
        s->leave_next = false;
        s->mouse_x = e->motion.x;
        s->mouse_y = e->motion.y;
        return FRAME_PACED;
    case SDL_EVENT_MOUSE_BUTTON_DOWN:
    case SDL_EVENT_MOUSE_BUTTON_UP: {
        const bool left = e->button.button == SDL_BUTTON_LEFT;
        const uint8_t bit = button_bit(e->button.button);
        if (!left && !bit) return false;
        s = surface_of_window(e->button.windowID);
        if (!s) {
            /* A press on a scrim is a press outside. */
            s = e->button.down ? surface_of_scrim(e->button.windowID) : NULL;
            if (!s) return false;
            s->dismissed = true;
            return true;
        }
        if (s->beyond && e->button.down) {
            s->dismissed = true;
            return true;
        }
        s->mouse_x = e->button.x;
        s->mouse_y = e->button.y;
        if (!left) {
            if (e->button.down) {
                s->buttons_down |= bit;
                s->buttons_pressed |= bit;
            } else {
                s->buttons_down &= (uint8_t)~bit;
                s->buttons_released |= bit;
            }
            return true;
        }
        if (!e->button.down) {
            s->press_next = false;
            s->release_next = s->mouse_down;
        } else if (s->release_next) {
            s->press_next = true;
        } else {
            s->mouse_down = true;
        }
        return true;
    }
    case SDL_EVENT_MOUSE_WHEEL:
        s = surface_of_window(e->wheel.windowID);
        if (!s) return false;
        if (s->beyond) return true; /* as for a press, it's only here because of the keyboard, and it's not for what's on the edge */
        s->in.wheel += e->wheel.y;
        s->in.wheel_x += e->wheel.x;
        return FRAME_PACED;
    case SDL_EVENT_KEY_DOWN: {
        s = surface_of_window(e->key.windowID);
        if (!s) return false;
        if (s->in.key_count < (int)SDL_arraysize(s->in.keys)) {
#ifdef __APPLE__
            const SDL_Keymod primary = SDL_KMOD_CTRL | SDL_KMOD_GUI; /* Command is what's Ctrl elsewhere, so Command-C copies */
#else
            const SDL_Keymod primary = SDL_KMOD_CTRL;
#endif
            /* The key as if nothing were held, so Ctrl+Shift+Z is Z and Shift+2 is 2, whatever the layout puts there. */
            const SDL_Keycode key = SDL_GetKeyFromScancode(e->key.scancode, SDL_KMOD_NONE, true);
            s->in.keys[s->in.key_count++] = (KeyEvent){key == SDLK_KP_ENTER ? SDLK_RETURN : key, (e->key.mod & primary) != 0, (e->key.mod & SDL_KMOD_SHIFT) != 0, (e->key.mod & SDL_KMOD_ALT) != 0, (e->key.mod & SDL_KMOD_GUI) != 0};
        }
        return true;
    }
    case SDL_EVENT_DROP_FILE:
        s = surface_of_window(e->drop.windowID);
        if (!s || !e->drop.data) return false;
        surface_add_drop(s, e->drop.data);
        return true;
    case SDL_EVENT_TEXT_INPUT:
        s = surface_of_window(e->text.windowID);
        if (!s) return false;
        if (strlen(s->in.text) + strlen(e->text.text) < sizeof s->in.text) SDL_strlcat(s->in.text, e->text.text, sizeof s->in.text);
        s->composition[0] = 0;
        return true;
    case SDL_EVENT_TEXT_EDITING:
        s = surface_of_window(e->edit.windowID);
        if (!s) return false;
        SDL_utf8strlcpy(s->composition, e->edit.text, sizeof s->composition);
        return true;
    default:
        return false;
    }
}

static Surface *current(void) {
    if (!G.current) {
        fprintf(stderr, "gooey: a component ran outside a surface; call it from a `Surface` block or the closure passed to `run`\n");
        exit(1);
    }
    return G.current;
}

int64_t gooey_width(void) { return current()->width; }
bool gooey_window_shown(void) { return !current()->hidden; }
int64_t gooey_height(void) { return current()->height; }
double gooey_time(void) { return G.time; }
double gooey_wake_requested(void) { return G.wake_next; }
double gooey_frame_ms(void) { return G.replay_count > 0 ? 0 : G.frame_average_ms; }
bool gooey_replaying(void) { return G.replay_count > 0; }
void gooey_wake_at(double time) {
    if (G.wake_next == 0 || time < G.wake_next) G.wake_next = time;
}
void gooey_set_caret(double x, double y) {
    Surface *s = current();
    if (s->window) SDL_SetTextInputArea(s->window, &(SDL_Rect){(int)x, (int)y, 2, 20}, 0);
}
double gooey_mouse_x(void) { return current()->in.mouse_x; }
double gooey_mouse_y(void) { return current()->in.mouse_y; }
static uint8_t input_button(int64_t button) {
    return button >= 0 && button <= 4 ? (uint8_t)(1u << button) : 0;
}

bool gooey_mouse_down(int64_t button) { return (current()->in.buttons_down & input_button(button)) != 0; }
bool gooey_mouse_pressed(int64_t button) { return (current()->in.buttons_pressed & input_button(button)) != 0; }
bool gooey_mouse_released(int64_t button) { return (current()->in.buttons_released & input_button(button)) != 0; }

void gooey_cursor(int64_t shape) {
    Surface *s = current();
    if (shape >= 0 && shape <= 4) s->cursor = (int)shape;
}
bool gooey_shift_held(void) { return current()->in.shift_held; }
bool gooey_ctrl_held(void) { return current()->in.ctrl_held; }
double gooey_wheel(void) { return current()->in.wheel; }
double gooey_wheel_x(void) { return current()->in.wheel_x; }
int64_t gooey_key_count(void) { return current()->in.key_count; }
int64_t gooey_key(int64_t i) { Surface *s = current(); return i >= 0 && i < s->in.key_count ? s->in.keys[i].key : 0; }
bool gooey_key_ctrl(int64_t i) { Surface *s = current(); return i >= 0 && i < s->in.key_count && s->in.keys[i].ctrl; }
bool gooey_key_shift(int64_t i) { Surface *s = current(); return i >= 0 && i < s->in.key_count && s->in.keys[i].shift; }
bool gooey_key_alt(int64_t i) { Surface *s = current(); return i >= 0 && i < s->in.key_count && s->in.keys[i].alt; }
bool gooey_key_super(int64_t i) { Surface *s = current(); return i >= 0 && i < s->in.key_count && s->in.keys[i].super; }
const char *gooey_text_input(void) { return current()->in.text; }
const char *gooey_composition(void) { return current()->in.composition; }

/* Copies text as valid UTF-8, as Sloppy's strings are. A byte that isn't part of a character becomes `?`, so the copy is never longer. */
static size_t copy_valid(char *to, const char *from, size_t length) {
    size_t out = 0;
    while (length > 0) {
        const char *before = from;
        const Uint32 rune = SDL_StepUTF8(&from, &length);
        if (rune == 0) { /* it doesn't step over a zero */
            from++;
            length--;
        }
        if (rune == 0 || (rune == SDL_INVALID_UNICODE_CODEPOINT && from - before == 1)) {
            to[out++] = '?';
        } else {
            memmove(to + out, before, (size_t)(from - before));
            out += (size_t)(from - before);
        }
    }
    return out;
}

/* What another program put there can be anything. */
const char *gooey_clipboard(void) {
    char *text = G.headless ? must_alloc(SDL_strdup(G.memory_clipboard ? G.memory_clipboard : "")) : SDL_GetClipboardText();
    SDL_free(G.clipboard);
    G.clipboard = text;
    if (!text) return "";
    text[copy_valid(text, text, strlen(text))] = 0;
    return text;
}

void gooey_clipboard_set(const SlString *text) {
    files_clear(&G.files);
    if (G.headless) {
        free(G.memory_clipboard);
        G.memory_clipboard = must_alloc(strdup(text->bytes));
        if (!G.test) { /* a `UiTest` reads it with `clipboardText()` */
            printf("GOOEY clipboard: %s\n", text->bytes);
            fflush(stdout);
        }
    } else {
        SDL_SetClipboardText(text->bytes);
    }
}

/* Files on the clipboard, as file managers, browsers and chat programs take them: they all read `text/uri-list`, GNOME's own kind
   and KDE's flag say whether pasting moves them, and the paths are there as text for a terminal. */
typedef struct {
    char *uris, *gnome, *text;
    bool cut;
} FilesOffer;

void gooey_clipboard_files_add(const SlString *path) { files_add(&files_pending, path->bytes, strlen(path->bytes)); }

/* A path as a `file://` URI: everything but letters, digits, `-._~` and `/` as `%XX`. It's at most three times as long. */
static size_t uri_of_path(char *to, const char *path) {
    static const char hex[] = "0123456789ABCDEF";
    size_t out = 0;
    memcpy(to, "file://", 7);
    out += 7;
    for (const unsigned char *c = (const unsigned char *)path; *c; c++) {
        if ((*c >= 'A' && *c <= 'Z') || (*c >= 'a' && *c <= 'z') || (*c >= '0' && *c <= '9') || strchr("-._~/", *c)) {
            to[out++] = (char)*c;
        } else {
            to[out++] = '%';
            to[out++] = hex[*c >> 4];
            to[out++] = hex[*c & 15];
        }
    }
    return out;
}

static const void *files_offer_data(void *userdata, const char *mime_type, size_t *size) {
    const FilesOffer *offer = userdata;
    const char *data = offer->text;
    if (strcmp(mime_type, "text/uri-list") == 0) data = offer->uris;
    else if (strcmp(mime_type, "x-special/gnome-copied-files") == 0) data = offer->gnome;
    else if (strcmp(mime_type, "application/x-kde-cutselection") == 0) data = offer->cut ? "1" : "0";
    *size = strlen(data);
    return data;
}

static void files_offer_free(void *userdata) {
    FilesOffer *offer = userdata;
    free(offer->uris);
    free(offer->gnome);
    free(offer->text);
    free(offer);
}

static int uri_hex(char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1; }

/* The paths in lines of `file://` URIs, which both kinds are. Anything else, such as a comment or a web address, is skipped. */
static void files_from_uris(Files *files, const char *data, size_t size) {
    const char *end = data + size;
    while (data < end) {
        const char *line = data, *stop = memchr(data, '\n', (size_t)(end - data));
        if (!stop) stop = end;
        data = stop < end ? stop + 1 : end;
        while (stop > line && (stop[-1] == '\r' || stop[-1] == 0)) stop--;
        if (stop - line < 8 || strncmp(line, "file://", 7) != 0) continue;
        line = memchr(line + 7, '/', (size_t)(stop - line - 7)); /* past the host, which is empty or this machine */
        if (!line) continue;
        char *path = must_alloc(malloc((size_t)(stop - line) + 1));
        size_t length = 0;
        bool whole = true;
        for (; line < stop; line++) {
            int high, low;
            if (*line == '%' && stop - line >= 3 && (high = uri_hex(line[1])) >= 0 && (low = uri_hex(line[2])) >= 0) {
                path[length++] = (char)(high * 16 + low);
                line += 2;
            } else {
                path[length++] = *line;
            }
            if (path[length - 1] == 0) whole = false; /* no path has a zero in it */
        }
        if (whole) files_add(files, path, copy_valid(path, path, length));
        free(path);
    }
}

/* GNOME's kind: `copy` or `cut`, then a URI a line. */
static void files_from_gnome(const char *data, size_t size) {
    const char *first = memchr(data, '\n', size);
    const size_t word = first ? (size_t)(first - data) : size;
    files_clear(&G.files);
    G.files_cut = word == 3 && strncmp(data, "cut", 3) == 0;
    files_from_uris(&G.files, data + word, size - word);
}

void gooey_clipboard_files_set(bool cut) {
    Files files = files_pending;
    files_pending = (Files){0};
    if (files.count == 0) return;
    size_t length = 0;
    for (int i = 0; i < files.count; i++) length += strlen(files.items[i]);
    FilesOffer *offer = must_alloc(calloc(1, sizeof *offer));
    offer->cut = cut;
    offer->uris = must_alloc(malloc(length * 3 + (size_t)files.count * 9 + 1));
    offer->gnome = must_alloc(malloc(length * 3 + (size_t)files.count * 8 + 5));
    offer->text = must_alloc(malloc(length + (size_t)files.count + 1));
    size_t uris = 0, gnome = 0, text = 0;
    gnome += (size_t)sprintf(offer->gnome, "%s", cut ? "cut" : "copy");
    for (int i = 0; i < files.count; i++) {
        uris += uri_of_path(offer->uris + uris, files.items[i]);
        offer->uris[uris++] = '\r';
        offer->uris[uris++] = '\n';
        offer->gnome[gnome++] = '\n';
        gnome += uri_of_path(offer->gnome + gnome, files.items[i]);
        if (i > 0) offer->text[text++] = '\n';
        text += (size_t)sprintf(offer->text + text, "%s", files.items[i]);
    }
    offer->uris[uris] = offer->gnome[gnome] = offer->text[text] = 0;
    files_clear(&files);
    if (G.headless) {
        free(G.memory_clipboard);
        G.memory_clipboard = must_alloc(strdup(offer->text));
        if (!G.test) {
            printf("GOOEY clipboard (files, %s): %s\n", cut ? "cut" : "copied", offer->text);
            fflush(stdout);
        }
        files_from_gnome(offer->gnome, gnome); /* read back as another program would, so a test is of what they'd get */
        files_offer_free(offer);
        return;
    }
    if (!SDL_WasInit(SDL_INIT_VIDEO)) { /* before there's a window there's no clipboard, and SDL wouldn't take the offer to free it */
        files_offer_free(offer);
        return;
    }
    static const char *const kinds[] = {"text/uri-list", "x-special/gnome-copied-files", "application/x-kde-cutselection", "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "TEXT", "STRING"};
    /* SDL frees the offer when something else takes the clipboard's place. */
    SDL_SetClipboardData(files_offer_data, files_offer_free, offer, kinds, SDL_arraysize(kinds));
}

/* How many files the clipboard holds, for `gooey_clipboard_file` to give. With no display it's what was last put there. */
int64_t gooey_clipboard_files(void) {
    if (G.headless) return G.files.count;
    files_clear(&G.files);
    G.files_cut = false;
    size_t size = 0;
    char *data = SDL_GetClipboardData("x-special/gnome-copied-files", &size);
    if (data) {
        files_from_gnome(data, size);
        SDL_free(data);
    }
    if (G.files.count == 0 && (data = SDL_GetClipboardData("text/uri-list", &size))) {
        files_from_uris(&G.files, data, size);
        SDL_free(data);
        data = SDL_GetClipboardData("application/x-kde-cutselection", &size);
        G.files_cut = data && size >= 1 && data[0] == '1';
        SDL_free(data);
    }
    return G.files.count;
}

const char *gooey_clipboard_file(int64_t index) { return index >= 0 && index < G.files.count ? G.files.items[index] : ""; }
bool gooey_clipboard_files_cut(void) { return G.files_cut; }

static uint32_t hash_bytes(uint32_t hash, const void *data, size_t size) {
    const unsigned char *bytes = data;
    for (size_t i = 0; i < size; i++) hash = (hash ^ bytes[i]) * 16777619u;
    return hash;
}

static uint32_t child_id(uint32_t parent, uint32_t index) {
    return hash_bytes(parent, &index, sizeof index) | 1; /* never 0, which means nothing, in Clay as well */
}

static const uint32_t ACTIVE_NOTHING = 2; /* ids are odd, and a press on nothing still has to keep others from lighting up */

static Item *hit_of(const Surface *s, uint32_t id) {
    for (int i = 0; i < s->hit_count; i++) {
        if (s->hits[i].id == id && s->hits[i].hit) return &s->hits[i];
    }
    return NULL;
}

/* Where the pointer is against last frame's layout, and what a press or release on it means. */
static void interaction_update(Surface *s) {
    const float x = s->in.mouse_x, y = s->in.mouse_y;
    s->hot = 0;
    /* As it's drawn: what's in an `Absolute` over what isn't, and otherwise children after their parents, so the last one under the
     * pointer is on top. */
    if (x >= 0 && y >= 0) {
        for (int i = s->hit_count - 1; i >= 0; i--) {
            const Item *item = &s->hits[i];
            if (item->hit && x >= item->x && y >= item->y && x < item->x + item->w && y < item->y + item->h) {
                if (!s->hot) s->hot = item->id;
                if (item->over) {
                    s->hot = item->id;
                    break;
                }
            }
        }
    }
    const bool down = s->in.mouse_down;
    s->pressed_id = s->clicked_id = 0;
    if (down && !s->was_down) {
        s->active = s->hot ? s->hot : ACTIVE_NOTHING;
        s->pressed_id = s->hot;
        if (s->focus != s->hot) s->focus = 0;
        s->focus_visible = false;
        /* What's drawn transparent isn't there: a press on it counts as outside. */
        if (s->options.dismissible && !s->hot && s->drawn) {
            const int px = (int)x, py = (int)y;
            const bool inside = px >= 0 && py >= 0 && px < s->drawn->w && py < s->drawn->h;
            const uint32_t pixel = inside ? ((uint32_t *)((char *)s->drawn->pixels + (size_t)py * (size_t)s->drawn->pitch))[px] : 0;
            if ((pixel >> 24) == 0) s->dismissed = true;
        }
    } else if (!down && s->was_down) {
        if (s->active == s->hot) s->clicked_id = s->hot;
        s->active = 0;
    }
    /* A press, click or key can change what was declared before it, such as the surface's own size, so one more frame shows that.
       A window's dry frame already does. */
    if (!s->options.window && (s->pressed_id || s->clicked_id || s->in.key_count > 0 || s->in.text[0])) G.want_one_more = true;
    s->was_down = down;
    if (s->options.dismissible) {
        for (int i = 0; i < s->in.key_count; i++) {
            if (s->in.keys[i].key == SDLK_ESCAPE) s->dismissed = true;
        }
    }
}

int64_t gooey_interact(void) {
    Surface *s = current();
    s->next_item = true;
    s->next_id = 0;
    return child_id(s->stack[s->depth].hash, s->stack[s->depth].children);
}

/* The next box's id is its parent's and the key's, not its place. Siblings with the same key are told apart by which came first, as places are. */
int64_t gooey_interact_key(const SlString *key) {
    Surface *s = current();
    const uint32_t base = hash_bytes(hash_bytes(s->stack[s->depth].hash, "key", 3), key->bytes, strlen(key->bytes));
    uint32_t id = base | 1;
    for (uint32_t n = 1;; n++) {
        bool taken = false;
        for (int i = 0; i < s->item_count && !taken; i++) taken = s->items[i].id == id;
        if (!taken) break;
        id = child_id(base, n);
    }
    s->next_item = true;
    s->next_id = id;
    return id;
}

/* Whether what's declared next goes into a column, which stacks it, rather than a row, which lines it up. In a column `.Grow` is the column's
 * spare height, not the row's height. */
bool gooey_in_column(void) { const Surface *s = current(); return s->stack[s->depth].column; }

bool gooey_hovered(int64_t id) { Surface *s = current(); return s->hot == (uint32_t)id && (s->active == 0 || s->active == (uint32_t)id); }
bool gooey_held(int64_t id) { return current()->active == (uint32_t)id; }
bool gooey_pressed(int64_t id) { return id != 0 && current()->pressed_id == (uint32_t)id; }
bool gooey_clicked(int64_t id) { return id != 0 && current()->clicked_id == (uint32_t)id; }

static double item_field(int64_t id, size_t offset) {
    Surface *s = current();
    const Item *item = hit_of(s, (uint32_t)id);
    if (!item) {
        s->unknown_item = true; /* it can only know once it's been laid out, which takes one more frame */
        return -1;
    }
    return *(const float *)((const char *)item + offset);
}

double gooey_item_x(int64_t id) { return item_field(id, offsetof(Item, x)); }
double gooey_item_y(int64_t id) { return item_field(id, offsetof(Item, y)); }
double gooey_item_w(int64_t id) { return item_field(id, offsetof(Item, w)); }
double gooey_item_h(int64_t id) { return item_field(id, offsetof(Item, h)); }
double gooey_item_whole_x(int64_t id) { return item_field(id, offsetof(Item, whole_x)); }
double gooey_item_whole_y(int64_t id) { return item_field(id, offsetof(Item, whole_y)); }
double gooey_item_whole_w(int64_t id) { return item_field(id, offsetof(Item, whole_w)); }
double gooey_item_whole_h(int64_t id) { return item_field(id, offsetof(Item, whole_h)); }
int64_t gooey_focus(void) { return current()->focus; }
void gooey_set_focus(int64_t id) { current()->focus = (uint32_t)id; }

/* The next box, which `gooey_interact` has just named, can have the keyboard's focus. */
void gooey_focusable(void) { current()->next_focusable = true; }

bool gooey_focus_visible(void) { return current()->focus_visible; }

/* Gives `id` the focus as the keyboard does, so it's shown: for putting it back where it was, as a popup does on closing. */
void gooey_focus_on(int64_t id) {
    Surface *s = current();
    s->focus = (uint32_t)id;
    s->focus_visible = id != 0;
}

/*
 * Moves the focus `step` places through last frame's focusable boxes, in the order they were declared, which is the order they read in, and
 * round from the last to the first. With nothing focused, forward is the first and back the last. What does the moving, as Tab and
 * Shift+Tab, is the program's: Gooey doesn't take a key for it.
 */
static int modal_top(const Surface *s);

void gooey_focus_move(int64_t step) {
    Surface *s = current();
    const int top = modal_top(s);
    int count = 0, at = -1;
    for (int i = 0; i < s->hit_count; i++) {
        if (!s->hits[i].focusable || s->hits[i].modal != top) continue;
        if (s->hits[i].id == s->focus) at = count;
        count++;
    }
    if (count == 0) return;
    const int next = at < 0 ? (step > 0 ? 0 : count - 1) : (int)(((at + step) % count + count) % count);
    for (int i = 0, n = 0; i < s->hit_count; i++) {
        if (s->hits[i].focusable && s->hits[i].modal == top && n++ == next) {
            s->focus = s->hits[i].id;
            break;
        }
    }
    s->focus_visible = true;
}

static uint64_t hash_mix(uint64_t hash, const void *data, size_t size) {
    const unsigned char *bytes = data;
    for (size_t i = 0; i < size; i++) hash = (hash ^ bytes[i]) * 1099511628211ull;
    return hash;
}

static const uint64_t HASH_START = 14695981039346656037ull;

static uint64_t text_hash(const char *text) { return hash_mix(HASH_START, text, strlen(text)); }

void gooey_field_sync(int64_t id, const SlString *text, double time) {
    Surface *s = current();
    const uint64_t hash = text_hash(text->bytes);
    /* A different field, or the program changed the text itself: the caret can only sensibly go to the end. */
    if (s->field.id != (uint32_t)id || s->field.hash != hash) {
        s->field.id = (uint32_t)id;
        s->field.hash = hash;
        s->field.caret = s->field.anchor = (int64_t)strlen(text->bytes);
        s->field.since = time;
    }
}

int64_t gooey_field_caret(void) { return current()->field.caret; }
int64_t gooey_field_anchor(void) { return current()->field.anchor; }
double gooey_field_since(void) { return current()->field.since; }

void gooey_field_store(const SlString *text, int64_t caret, int64_t anchor, double since) {
    Surface *s = current();
    s->field.hash = text_hash(text->bytes);
    s->field.caret = caret;
    s->field.anchor = anchor;
    s->field.since = since;
}

/* The character boundary closest to `x` pixels along the text. */
int64_t gooey_text_index_at(const SlString *text, int64_t font, double x) {
    const size_t length = strlen(text->bytes);
    size_t best = 0;
    double best_distance = fabs(x);
    for (size_t i = 0; i < length;) {
        i += rune_length(text->bytes + i, length - i);
        const double distance = fabs((double)run_width(font, text->bytes, i) / (double)scale_now() - x);
        if (distance < best_distance) {
            best = i;
            best_distance = distance;
        }
    }
    return (int64_t)best;
}

static void frame_text_reset(void) {
    while (G.text && G.text->next) {
        TextBlock *next = G.text->next;
        free(G.text);
        G.text = next;
    }
    if (G.text) G.text->used = 0;
}

static void streams_reap(void);

static bool buffer_free(const Surface *s) {
    return !s->buffers[0].busy || !s->buffers[1].busy;
}

/* `settle` is for things that take however long they take and start more things: once they've been quiet for QUIET_MS, they're taken as finished. A `wait 300ms` is for
 * what has to happen in real time outside the program, such as a file changing on disk, and lasts that long. Either way frames go on with the clock standing still, so pictures don't change. */
static void aim_at(const Aim *aim);

static bool replay_still_settling(const ReplayLine *line) {
    enum { QUIET_MS = 250 };
    if (!line->settle && !line->wait_ms) return false;
    const Uint64 now = SDL_GetTicks();
    const long events = atomic_load(&G.stream_events);
    if (G.settling != line || (line->settle && events != G.settle_seen)) {
        G.settle_since = now;
        G.settle_seen = events;
    }
    G.settling = line;
    if (now - G.settle_since >= (line->settle ? (Uint64)QUIET_MS : (Uint64)line->wait_ms)) {
        G.settling = NULL;
        return false;
    }
    (void)sl_idle(NULL); /* a replay's way of waiting */
    SDL_Delay(1);
    return true;
}

/* The time between refreshes of the fastest display a surface is on, in nanoseconds, so that one is never shown less than it could be. */
static Uint64 refresh_ns(void) {
    float period = 0;
    for (const Surface *s = G.surfaces; s; s = s->next) {
        const float p = s->window ? display_period(s) : 0;
        if (p > 0 && (period == 0 || p < period)) period = p;
    }
    return (Uint64)((period > 0 ? period : 1.0f / 60.0f) * 1e9f);
}

/*
 * Whether what's paced can have its frame yet, and if not, when to look again. Where the compositor says when it's ready for the next picture, that's when, but not much sooner than
 * a refresh after the last frame, since Hyprland can say so twice in one refresh. A compositor silent for a tenth of a second, as for a window nobody can see, isn't waited for.
 * Otherwise it's the next refresh, by the clock.
 */
static bool pace_due(Uint64 now, Uint64 *at) {
    const Uint64 period = refresh_ns(), longest = SDL_NS_PER_SECOND / 10;
    bool told = false, waiting = false;
    Uint64 asked = now;
    for (const Surface *s = G.surfaces; s; s = s->next) {
        if (!s->paced_by_compositor) continue;
        if (!s->frame_callback) told = true;
        else if (now - s->frame_asked < longest) waiting = true;
        if (s->frame_callback && s->frame_asked < asked) asked = s->frame_asked;
    }
    if (waiting && !told) {
        *at = asked + longest;
        return false;
    }
    /* With no signal for the last frame, which drew nothing: on a grid of refreshes from its last signal, or from the start, so a wait that ends a little late doesn't
       make every later frame late too. */
    const Uint64 from = G.told_at && G.told_at + SDL_NS_PER_SECOND > G.frame_start ? G.told_at : G.started;
    const Uint64 last = G.frame_start > from ? G.frame_start - from : 0;
    *at = told ? G.frame_start + period - period / 8 : from + ((last + period / 2) / period + 1) * period;
    return now >= *at;
}

bool gooey_frame_begin(void) {
    /* What the last frame asked to be woken for is what this wait uses, and the next frame asks again. */
    G.wake_at = G.wake_next;
    G.wake_next = 0;
    /* Input builds up across this loop, in the surface it happened on. */
    for (Surface *s = G.surfaces; s; s = s->next) memset(&s->in, 0, sizeof s->in);
    streams_reap();
    bool active = false, moved = false, paced = G.paced_more;
    G.paced_more = false;
    for (;;) {
        if (atomic_load(&Motion.stage) == 3) {
            motion_report();
            G.quit = true;
        }
        if (G.quit) return false;
        if (!G.headless) {
            SDL_Event e;
            while (SDL_PollEvent(&e)) {
                const int wants = handle_event(&e);
                active = active || wants == FRAME_NOW;
                moved = moved || wants == FRAME_PACED;
                if (G.log) log_event(&e);
            }
            if (G.quit) return false;
        }
        active = atomic_exchange(&G.stream_pending, false) || active;

        const bool replaying = G.replay_position < G.replay_count;
        int64_t tasks_due;
        const int tasks_ran = frame_tasks(replaying, &tasks_due);
        if (tasks_ran < 0) return false; /* what called this unwinds as soon as it's back */
        active = tasks_ran > 0 || active;
        /* A replay that's over ends a program with no display to show it on. */
        if (!replaying && G.headless) return false;

        const Uint64 now_ns = SDL_GetTicksNS();
        const double now = (double)(now_ns - G.started) / 1e9;
        const bool wake_due = !replaying && G.wake_at > 0 && now >= G.wake_at;
        Uint64 paced_at = 0;
        const bool paced_due = (moved || paced) && (replaying || pace_due(now_ns, &paced_at));
        bool retry = false, waiting_for_buffer = false;
        for (Surface *s = G.surfaces; s; s = s->next) {
            /* Until the compositor has configured it there's nothing to retry, and it says when it has. */
            if (s->pending_draw && s->configured) {
                if (buffer_free(s)) retry = true;
                else waiting_for_buffer = true;
            }
        }
        if (replaying || active || paced_due || G.dirty || G.want_one_more || wake_due || retry) {
            G.line = NULL;
            G.time = now;
            if (replaying) {
                G.line = &G.replay[G.replay_position];
                if (!replay_still_settling(G.line)) G.replay_position++;
                G.line_taken = false;
                if (G.line->aim) aim_at(G.line->aim);
                if (isnan(G.line->in.mouse_x)) {
                    G.line->in.mouse_x = G.aim_x;
                    G.line->in.mouse_y = G.aim_y;
                }
                if (G.line->outputs) G.headless_outputs = G.line->outputs;
                G.time = G.line->in.time;
                if (G.log) log_replay_line(&G.line->in);
                if (G.line->motion) G.settled = false;
                if (G.line->clipboard) {
                    free(G.memory_clipboard);
                    G.memory_clipboard = must_alloc(strdup(G.line->clipboard));
                    files_clear(&G.files);
                }
                /* Reading a directory or an image takes almost no time, and nothing could say how far along it is, so it's simply waited for. That keeps pictures of one exact. */
                while (atomic_load(&G.listings) > 0 || atomic_load(&images_pending) > 0) SDL_Delay(1);
                /* Other streams run in real time, so a replay has to say how far they must have got. */
                const char *patience = SDL_getenv("GOOEY_AWAIT_SECONDS");
                const Uint64 limit = (patience ? (Uint64)atoi(patience) : 10) * 1000;
                for (Uint64 start = SDL_GetTicks(); atomic_load(&G.stream_events) < G.line->await; SDL_Delay(1)) {
                    if (SDL_GetTicks() - start > limit) {
                        replay_fail("only %ld stream events so far, waiting for %d", atomic_load(&G.stream_events), G.line->await);
                        break;
                    }
                }
            }
            const double since = G.time - G.ease_time;
            G.ease_dt = since <= 0 ? 0 : since < EASE_LONGEST_STEP ? (float)since : EASE_LONGEST_STEP;
            G.want_one_more = active || replaying;
            G.paced_more = moved; /* what moved can change what's under the pointer, which the frame after it sees */
            G.dirty = false;
            frame_text_reset();
            G.path_length = 0;
            G.test_hash = 1469598103934665603ull;
            G.frame_start = SDL_GetTicksNS();
            G.frame_no++;
            G.first = NULL;
            G.in_frame = true;
            return true;
        }

        if (waiting_for_buffer) {
            SDL_WaitEventTimeout(NULL, 4); /* waiting for the compositor to hand back a buffer */
        } else {
            /* Nothing to do: sleep until something happens, or the next requested wake. A ready task counts as something, so the runtime is told it's idle only when
             * none is (on this thread, never the watcher's), and it can ask to be back sooner. */
            const int64_t idle_ms = tasks_due == 0 ? -1 : sl_idle(NULL);
            const double until = G.wake_at > 0 ? G.wake_at - now : 1.0;
            Sint32 ms = until <= 0 ? 0 : until > 1.0 ? 1000 : (Sint32)(until * 1000) + 1;
            if (tasks_due >= 0 && tasks_due < ms) ms = (Sint32)tasks_due;
            if (idle_ms >= 0 && idle_ms < ms) ms = (Sint32)idle_ms;
            /* SDL waits in whole milliseconds, and a refresh can be under three, so the remainder is slept through. Input arriving meanwhile waits for it anyway. */
            if (paced_at > now_ns && ms > 0) {
                const Uint64 left = paced_at - now_ns;
                if (left < 1000000) {
                    SDL_DelayPrecise(left);
                    continue;
                }
                if ((Sint64)(left / 1000000) < ms) ms = (Sint32)(left / 1000000);
            }
            SDL_WaitEventTimeout(NULL, ms);
        }
    }
}

/*
 * Motion, as in dbui's docs/decisions.md under "Motion and idle". An eased value keeps e^(-dt/τ) of what's left each frame, so it starts at once, slows down, and stays smooth when
 * the target flips midway or more wheel notches arrive. A step is never longer than a frame at 60 Hz, so the first after an idle spell goes half the way in one picture, not all of it.
 * Frames only come while something moves, each paced like the pointer's, not a loop. In a replay, or with GOOEY_NO_MOTION, everything is already at its target, so every picture is exact
 * and the same however many frames came first. A replay's `motion` line turns motion on for that replay, on the replay's clock of 1/60 s a line, which is exact too.
 */
static float ease_step(float value, float target, float dt, float close_enough, float seconds) {
    const float next = target + (value - target) * expf(-dt / seconds);
    return fabsf(next - target) < close_enough ? target : next;
}

/* 0 to 1, heading to 1 while `on` and to 0 while not. A key not asked for in a frame is forgotten, and a new one starts at its target, so nothing eases just by appearing,
 * unless `from` is 0 or more: then it starts there instead, as an overlay fading in. `seconds` is how long each e-fold of what's left takes; EASE_SECONDS unless it's more than 0. */
double gooey_ease(const SlString *key, bool on, double from, double seconds) {
    const float target = on ? 1.0f : 0.0f;
    if (G.settled || G.reduce_motion) return target;
    const uint64_t hash = text_hash(key->bytes);
    Ease *e = NULL;
    for (int i = 0; i < G.ease_count && !e; i++) {
        if (G.eases[i].key == hash) e = &G.eases[i];
    }
    if (!e) {
        if (G.ease_count == G.eases_room) {
            G.eases_room = G.eases_room ? G.eases_room * 2 : 16;
            G.eases = must_alloc(realloc(G.eases, sizeof *G.eases * (size_t)G.eases_room));
        }
        e = &G.eases[G.ease_count++];
        *e = (Ease){.key = hash, .value = from >= 0 ? (float)from : target};
    }
    if (e->frame != G.frame_no) {
        e->frame = G.frame_no;
        if (!G.current || !G.current->dry) e->value = ease_step(e->value, target, G.ease_dt, 0.01f, seconds > 0 ? (float)seconds : EASE_SECONDS);
    }
    if (e->value != target) G.moving = true;
    return e->value;
}

/*
 * Values kept for an element from frame to frame, as whether its popup is open or which of its items has the focus: a number by the
 * element's id and a name. One not asked for in a frame is forgotten, as when its element is no longer declared, and starts again at its
 * initial value.
 */
static KeptValue *kept_value(int64_t id, const char *name, double initial) {
    const uint64_t key = hash_mix(hash_mix(HASH_START, &id, sizeof id), name, strlen(name));
    KeptValue *v = NULL;
    for (int i = 0; i < G.kept_value_count && !v; i++) {
        if (G.kept_values[i].key == key) v = &G.kept_values[i];
    }
    if (!v) {
        if (G.kept_value_count == G.kept_values_room) {
            G.kept_values_room = G.kept_values_room ? G.kept_values_room * 2 : 16;
            G.kept_values = must_alloc(realloc(G.kept_values, sizeof *G.kept_values * (size_t)G.kept_values_room));
        }
        v = &G.kept_values[G.kept_value_count++];
        *v = (KeptValue){.key = key, .value = initial};
    }
    v->frame = G.frame_no;
    return v;
}

double gooey_kept_get(int64_t id, const SlString *name, double initial) { return kept_value(id, name->bytes, initial)->value; }
void gooey_kept_set(int64_t id, const SlString *name, double value) { kept_value(id, name->bytes, value)->value = value; }

/* The id of what's declared next here, by its place, or with a key by the key, without declaring anything: what kept values are kept by. */
int64_t gooey_here(const SlString *key) {
    Surface *s = current();
    if (key->bytes[0]) return hash_bytes(hash_bytes(s->stack[s->depth].hash, "kept", 4), key->bytes, strlen(key->bytes)) | 1;
    return child_id(s->stack[s->depth].hash, s->stack[s->depth].children);
}

/* Whole notches ease. Anything else is a touchpad or a fine wheel, which is already smooth. */
static float wheel_share(const Surface *s, float *left, float wheel) {
    if (G.settled || G.reduce_motion) return wheel;
    const bool notches = wheel == truncf(wheel);
    const float pending = *left + (notches ? wheel : 0.0f);
    *left = s->dry ? pending : ease_step(pending, 0.0f, G.ease_dt, 0.005f, EASE_SECONDS);
    if (*left != 0.0f) G.moving = true;
    return pending - *left + (notches ? 0.0f : wheel);
}

static void wheel_step(Surface *s) {
    s->smooth_wheel = wheel_share(s, &s->wheel_left, s->in.wheel);
    s->smooth_wheel_x = wheel_share(s, &s->wheel_left_x, s->in.wheel_x);
}

/* For scrolling: it adds up to the same as `gooey_wheel` over the frames it takes. Nothing eases on a surface until something's asked, so what counts notches isn't kept awake. */
static float wheel_smoothed(float *value) {
    Surface *s = current();
    if (!s->smooth_asked) {
        s->smooth_asked = true;
        wheel_step(s);
    }
    return *value;
}

double gooey_wheel_smooth(void) { return wheel_smoothed(&current()->smooth_wheel); }
double gooey_wheel_smooth_x(void) { return wheel_smoothed(&current()->smooth_wheel_x); }

/* A theme's colours. A colour 0xSS_RRGGBBAA with a slot SS from 1 to 255 is the palette's colour in that slot when the program has set one, and
 * its own RRGGBBAA when it hasn't; bit 40 keeps its own alpha over the slot's, as `withAlpha` makes it. A colour with no slot is itself. */
static int64_t palette[256];
static bool palette_set[256];

static int64_t resolve_color(int64_t c) {
    const int slot = (int)((c >> 32) & 255);
    if (!slot) return c & 0xFFFFFFFF;
    int64_t rgba = palette_set[slot] ? palette[slot] : (c & 0xFFFFFFFF);
    if ((c >> 40) & 1) rgba = (rgba & ~(int64_t)255) | (c & 255);
    return rgba;
}

int64_t gooey_resolve_color(int64_t c) { return resolve_color(c); }

void gooey_palette_clear(void) {
    memset(palette_set, 0, sizeof palette_set);
    G.dirty = true;
}

void gooey_palette_set(int64_t slot, int64_t rgba) {
    if (slot < 1 || slot > 255) return;
    palette[slot] = rgba & 0xFFFFFFFF;
    palette_set[slot] = true;
    G.dirty = true;
}

void gooey_reduce_motion(bool on) { G.reduce_motion = on; }

/* 0xRRGGBBAA, each part on its own, and exactly `from` and `to` at the ends, as the palette has them now. */
int64_t gooey_mix_color(int64_t from, int64_t to, double t) {
    from = resolve_color(from);
    to = resolve_color(to);
    if (t <= 0) return from;
    if (t >= 1) return to;
    int64_t mixed = 0;
    for (int shift = 0; shift < 32; shift += 8) {
        const double a = (double)((from >> shift) & 255), b = (double)((to >> shift) & 255);
        mixed |= lround(a + (b - a) * t) << shift;
    }
    return mixed;
}

/* Only what layer shell can change on an existing surface: its size, margins, exclusive zone, keyboard and where it takes the pointer. */
static bool options_adjustable(const SurfaceOptions *a, const SurfaceOptions *b) {
    return !a->window && !b->window && a->layer == b->layer && a->anchor == b->anchor && a->output == b->output && a->dismissible == b->dismissible;
}

/* A side's new length: what was asked for; with none, what it stretched to, adjusted by the change in margins; or -1 when the compositor decides. */
static int size_after(int option, int was_option, int current, int was_margins, int margins) {
    if (option) return option;
    if (was_option) return -1;
    return current + was_margins - margins;
}

static void surface_adjust(Surface *s, const SurfaceOptions *options) {
    options_check(s->name, options);
    const SurfaceOptions was = s->options;
    s->options = *options;
    if (G.headless) {
        surface_set_size(s, options->width ? options->width : 1440 - options->margin_left - options->margin_right, options->height ? options->height : 900 - options->margin_top - options->margin_bottom, s->scale);
        return;
    }
    const int width = size_after(options->width, was.width, s->width, was.margin_left + was.margin_right, options->margin_left + options->margin_right);
    const int height = size_after(options->height, was.height, s->height, was.margin_top + was.margin_bottom, options->margin_top + options->margin_bottom);
    wayland_surface_adjust(s, &was, width, height);
}

static void surface_enter(const char *name, SurfaceOptions options, const char *title) {
    if (!G.in_frame) {
        fprintf(stderr, "gooey: a surface was declared outside a frame; declare it in the view passed to `runSurfaces`\n");
        exit(1);
    }
    Surface *s = G.surfaces;
    while (s && strcmp(s->name, name) != 0) s = s->next;
    if (s && s->frame == G.frame_no) {
        fprintf(stderr, "gooey: two surfaces are called `%s`\n", name);
        exit(1);
    }
    /* A window's size is where it starts, and belongs to whoever's dragging its corner after that. */
    if (s && s->options.window && options.window) {
        options.width = s->options.width;
        options.height = s->options.height;
    }
    /* What layer shell can change on an existing surface is changed in place. Anything else makes a new surface. */
    const bool remake_due = s && s->lost && G.time >= s->remake_at;
    if (s && s->lost && !remake_due) gooey_wake_at(s->remake_at);
    bool dismissed = false;
    if (s && (remake_due || memcmp(&s->options, &options, sizeof options) != 0)) {
        if (!s->lost && options_adjustable(&s->options, &options)) {
            surface_adjust(s, &options);
        } else {
            dismissed = s->dismissed;
            surface_free(s);
            s = NULL;
        }
    }
    if (!s) {
        s = surface_make(name, &options, title);
        s->dismissed = dismissed;
    }
    if (strcmp(s->title, title) != 0) {
        free(s->title);
        s->title = must_alloc(strdup(title));
        if (s->window) SDL_SetWindowTitle(s->window, title);
    }

    s->parent = G.current;
    G.current = s;
    s->frame = G.frame_no;
    if (!G.first) G.first = s;

    if (G.line) {
        const bool mine = G.line->target ? strcmp(G.line->target, name) == 0 : s == G.first;
        memset(&s->in, 0, sizeof s->in);
        s->in.mouse_x = s->in.mouse_y = -1;
        if (mine) {
            G.line_taken = true;
            if (G.line->scrim) {
                if (G.line->in.mouse_down) s->dismissed = true;
            } else {
                s->in = G.line->in;
            }
            if (G.line->close) s->dismissed = true;
            if (G.line->hidden) s->hidden = G.line->hidden == 1;
            if (G.line->resize_w || G.line->scale > 0) {
                const int width = G.line->resize_w ? G.line->resize_w : s->width, height = G.line->resize_w ? G.line->resize_h : s->height;
                if (s->window) {
                    SDL_SetWindowSize(s->window, width, height);
                    SDL_SyncWindow(s->window);
                    window_sync(s);
                } else {
                    surface_set_size(s, width, height, G.line->scale > 0 ? G.line->scale : s->scale);
                }
            }
        }
    } else {
        s->in.mouse_x = s->mouse_x;
        s->in.mouse_y = s->mouse_y;
        s->in.mouse_down = s->mouse_down;
        const uint8_t left = 1;
        s->in.buttons_down = s->buttons_down | (s->mouse_down ? left : 0);
        s->in.buttons_pressed = s->buttons_pressed | (s->mouse_down && !s->was_down ? left : 0);
        s->in.buttons_released = s->buttons_released | (!s->mouse_down && s->was_down ? left : 0);
        s->buttons_pressed = s->buttons_released = 0;
        s->cursor = 0;
        s->in.shift_held = (SDL_GetModState() & SDL_KMOD_SHIFT) != 0;
#ifdef __APPLE__
        s->in.ctrl_held = (SDL_GetModState() & (SDL_KMOD_CTRL | SDL_KMOD_GUI)) != 0;
#else
        s->in.ctrl_held = (SDL_GetModState() & SDL_KMOD_CTRL) != 0;
#endif
        SDL_strlcpy(s->in.composition, s->composition, sizeof s->in.composition);
    }
    /*
     * A press, release or key is seen partway through declaring a frame, so what was declared before it shows the old state, and two tabs look active. Drawing that would make a
     * whole picture of something never true, so only the next frame, which comes at once, is drawn. Never two dry frames in a row, so input can't hold pictures off.
     */
    s->dry = s->options.window && !s->force_draw && !G.was_dry && (s->in.mouse_down != s->was_down || s->in.key_count > 0 || s->in.text[0]);
    interaction_update(s);
    if (s->smooth_asked) wheel_step(s);

    s->depth = 0;
    s->stack[0].hash = hash_bytes(2166136261u, name, strlen(name));
    s->stack[0].children = 0;
    s->stack[0].clip = -1;
    s->stack[0].floating = false;
    s->stack[0].layer = 0;
    s->stack[0].modal = 0;
    s->item_count = 0;
    test_nodes_clear(s);
    s->next_item = s->next_kept = s->next_focusable = false;
    s->next_id = 0;
    s->paint = NULL;
    Clay_SetCurrentContext(s->clay);
    if (Clay_CachesNearlyFull()) clay_start(s);
    Clay_SetLayoutDimensions((Clay_Dimensions){(float)s->width, (float)s->height});
    Clay_BeginLayout();
}

void gooey_surface_begin(const SlString *name, int64_t layer, int64_t anchor, int64_t width, int64_t height, int64_t margin_top, int64_t margin_right, int64_t margin_bottom, int64_t margin_left, int64_t exclusive, int64_t keyboard, int64_t output, bool dismissible, int64_t input) {
    surface_enter(name->bytes, (SurfaceOptions){0, 0, (int)layer, (int)anchor, (int)width, (int)height, (int)margin_top, (int)margin_right, (int)margin_bottom, (int)margin_left, (int)exclusive, (int)keyboard, (int)output, dismissible, (int)input}, name->bytes);
}

void gooey_window_begin(const SlString *name, const SlString *title, int64_t width, int64_t height, bool resizable) {
    surface_enter(name->bytes, (SurfaceOptions){.window = 1, .resizable = resizable, .width = (int)width, .height = (int)height, .output = -1}, title->bytes);
}

/* The smallest the user can make the window, in points; below it nothing's designed. A headless one has no window to ask. */
void gooey_window_min_size(int64_t width, int64_t height) {
    Surface *s = current();
    if (s->window && (s->min_width != (int)width || s->min_height != (int)height)) {
        SDL_SetWindowMinimumSize(s->window, (int)width, (int)height);
        s->min_width = (int)width;
        s->min_height = (int)height;
    }
}

bool gooey_surface_dismissed(void) {
    Surface *s = current();
    const bool dismissed = s->dismissed;
    s->dismissed = false;
    if (dismissed) G.want_one_more = true;
    return dismissed;
}

/* Handed over from the surface, and good until the next time this is asked. */
static char **drops_taken;
static int drops_taken_count;

int64_t gooey_window_drops(void) {
    for (int i = 0; i < drops_taken_count; i++) SDL_free(drops_taken[i]);
    SDL_free(drops_taken);
    Surface *s = current();
    drops_taken = s->drops;
    drops_taken_count = s->drop_count;
    s->drops = NULL;
    s->drop_count = 0;
    return drops_taken_count;
}

const char *gooey_window_drop(int64_t index) { return drops_taken[index]; }

/* A system file dialog answers on its own thread once someone has chosen, so its answer is put aside here for a frame to pick up. */
enum { DIALOG_OPEN, DIALOG_SAVE, DIALOG_FOLDER, MAX_DIALOGS = 32 };

typedef struct Dialog {
    _Atomic int answered;
    char **paths;
    int count;
    char *failure;
    SDL_DialogFileFilter *filters; /* which SDL reads until it's answered */
    int filter_count;
} Dialog;

static Dialog *dialogs[MAX_DIALOGS];
static SDL_DialogFileFilter *dialog_filters;
static int dialog_filter_count;
static int dialog_latest = -1;

void gooey_dialog_filter(const SlString *name, const SlString *pattern) {
    dialog_filters = must_alloc(SDL_realloc(dialog_filters, sizeof *dialog_filters * (size_t)(dialog_filter_count + 1)));
    dialog_filters[dialog_filter_count].name = must_alloc(SDL_strdup(name->bytes));
    dialog_filters[dialog_filter_count].pattern = must_alloc(SDL_strdup(pattern->bytes));
    dialog_filter_count++;
}

static void dialog_add_path(Dialog *d, const char *path) {
    d->paths = must_alloc(SDL_realloc(d->paths, sizeof(char *) * (size_t)(d->count + 1)));
    d->paths[d->count++] = must_alloc(SDL_strdup(path));
}

static void SDLCALL dialog_said(void *user, const char *const *files, int filter) {
    (void)filter;
    Dialog *d = user;
    if (!files) d->failure = must_alloc(SDL_strdup(SDL_GetError()));
    else {
        for (const char *const *f = files; *f; f++) dialog_add_path(d, *f);
    }
    atomic_store(&d->answered, 1);
    frame_loop_wake();
}

/* Which one it is, or -1 if there are too many open. */
int64_t gooey_dialog_start(int64_t kind, bool many, const SlString *from) {
    int id = 0;
    while (id < MAX_DIALOGS && dialogs[id]) id++;
    if (id == MAX_DIALOGS) return -1;
    Dialog *d = must_alloc(SDL_calloc(1, sizeof *d));
    d->filters = dialog_filters;
    d->filter_count = dialog_filter_count;
    dialog_filters = NULL;
    dialog_filter_count = 0;
    dialogs[id] = d;
    dialog_latest = id;
    if (G.headless) return id; /* a `UiTest` answers, and there's no one to ask */
    const char *location = from->bytes[0] ? from->bytes : NULL;
    if (kind == DIALOG_SAVE) SDL_ShowSaveFileDialog(dialog_said, d, NULL, d->filters, d->filter_count, location);
    else if (kind == DIALOG_FOLDER) SDL_ShowOpenFolderDialog(dialog_said, d, NULL, location, many);
    else SDL_ShowOpenFileDialog(dialog_said, d, NULL, d->filters, d->filter_count, location, many);
    return id;
}

bool gooey_dialog_answered(int64_t id) { return atomic_load(&dialogs[id]->answered) != 0; }
int64_t gooey_dialog_count(int64_t id) { return dialogs[id]->count; }
const char *gooey_dialog_path(int64_t id, int64_t index) { return dialogs[id]->paths[index]; }
const char *gooey_dialog_failure(int64_t id) { return dialogs[id]->failure ? dialogs[id]->failure : ""; }

/* Only once it's answered, since SDL holds it until then. */
void gooey_dialog_free(int64_t id) {
    Dialog *d = dialogs[id];
    for (int i = 0; i < d->count; i++) SDL_free(d->paths[i]);
    for (int i = 0; i < d->filter_count; i++) {
        SDL_free((char *)d->filters[i].name);
        SDL_free((char *)d->filters[i].pattern);
    }
    SDL_free(d->paths);
    SDL_free(d->filters);
    SDL_free(d->failure);
    SDL_free(d);
    dialogs[id] = NULL;
    if (dialog_latest == id) dialog_latest = -1;
}

static void draw_commands(SDL_Surface *canvas, Clay_RenderCommandArray commands, const SDL_Rect *limit);
static uint64_t hash_commands(Clay_RenderCommandArray commands);
static void test_record(Surface *s, Clay_RenderCommandArray commands);
static char *test_tree(void);
static int bands_changed(Surface *s, Clay_RenderCommandArray commands, SDL_Rect *changed);

/* GOOEY_CHECK_FIT: reports on stderr when something drawn, as far as its clips show it, goes past the surface's edge: a layout that
 * doesn't fit the window, for a test that resizes one. Clay leaves out what's wholly outside, so this catches what crosses an edge. */
static void check_fit(const Surface *s, Clay_RenderCommandArray commands) {
    static int said;
    if (said >= 5) return;
    Clay_BoundingBox clips[MAX_DEPTH], clip = {-1e9f, -1e9f, 2e9f, 2e9f};
    int depth = 0;
    for (int32_t i = 0; i < commands.length; i++) {
        const Clay_RenderCommand *c = Clay_RenderCommandArray_Get(&commands, i);
        Clay_BoundingBox b = c->boundingBox;
        const float x = fmaxf(clip.x, b.x), y = fmaxf(clip.y, b.y);
        const Clay_BoundingBox seen = {x, y, fminf(clip.x + clip.width, b.x + b.width) - x, fminf(clip.y + clip.height, b.y + b.height) - y};
        if (c->commandType == CLAY_RENDER_COMMAND_TYPE_SCISSOR_START) {
            if (depth < MAX_DEPTH) clips[depth++] = clip;
            clip = seen;
            continue;
        }
        if (c->commandType == CLAY_RENDER_COMMAND_TYPE_SCISSOR_END) {
            if (depth > 0) clip = clips[--depth];
            continue;
        }
        if (seen.width <= 0.5f || seen.height <= 0.5f) continue;
        if (seen.x < -0.5f || seen.y < -0.5f || seen.x + seen.width > (float)s->width + 0.5f || seen.y + seen.height > (float)s->height + 0.5f) {
            fprintf(stderr, "GOOEY doesn't fit: something at %.0f,%.0f, %.0f by %.0f, past the %dx%d surface\n", seen.x, seen.y, seen.width, seen.height, s->width, s->height);
            said++;
            return;
        }
    }
}

static char *frame_alloc(size_t size);
static const char ELLIPSIS[] = "\xE2\x80\xA6"; /* … */

/* `keep` of `text`'s characters, at its start, or half at each end with `where` 2, with "…" between, into `out`; its length. */
static size_t shortened(Clay_StringSlice text, const size_t *at, size_t runes, size_t keep, int where, char *out) {
    const size_t length = (size_t)text.length;
    const size_t head = where == 2 ? (keep + 1) / 2 : keep, tail = where == 2 ? keep / 2 : 0;
    size_t from = at[head], back = length - at[runes - tail];
    const char *rest = text.chars + length - back;
    while (from > 0 && text.chars[from - 1] == ' ') from--;
    while (back > 0 && rest[0] == ' ') rest++, back--;
    memcpy(out, text.chars, from);
    memcpy(out + from, ELLIPSIS, sizeof ELLIPSIS - 1);
    memcpy(out + from + sizeof ELLIPSIS - 1, rest, back);
    return from + sizeof ELLIPSIS - 1 + back;
}

/*
 * `text`, cut with "…" to at most `room` pixels: at its end, keeping its start, or with `where` 2 in its middle, keeping both ends, as a
 * file's name keeps its extension. Characters are kept whole, spaces beside the "…" go, and the most that fits is found by halving. With no
 * room at all it's the "…" alone. Written into this frame's memory, as Clay holds on to it until the frame's drawn.
 */
static Clay_StringSlice shorten_to(int64_t font, Clay_StringSlice text, int room, int where) {
    const size_t length = (size_t)text.length;
    size_t runes = 0;
    for (size_t i = 0; i < length; i += rune_length(text.chars + i, length - i)) runes++;
    size_t *at = must_alloc(malloc(sizeof(size_t) * (runes + 1)));
    for (size_t i = 0, r = 0; i < length; i += rune_length(text.chars + i, length - i)) at[r++] = i;
    at[runes] = length;
    char *out = frame_alloc(length + sizeof ELLIPSIS);
    /* The most characters that fit, which is never all of them: the whole text didn't. */
    size_t lo = 0, hi = runes - 1;
    while (lo < hi) {
        const size_t keep = (lo + hi + 1) / 2;
        if (run_width(font, out, shortened(text, at, runes, keep, where, out)) <= room) lo = keep;
        else hi = keep - 1;
    }
    const size_t n = shortened(text, at, runes, lo, where, out);
    free(at);
    return (Clay_StringSlice){.length = (int32_t)n, .chars = out, .baseChars = out};
}

/* Text that shortens is drawn no wider than the room it was given; here it's cut to that, before it's hashed, drawn or put in a test's tree. */
static void shorten_texts(Clay_RenderCommandArray commands) {
    const float scale = scale_now();
    for (int32_t i = 0; i < commands.length; i++) {
        Clay_RenderCommand *c = Clay_RenderCommandArray_Get(&commands, i);
        if (c->commandType != CLAY_RENDER_COMMAND_TYPE_TEXT || !c->renderData.text.shorten) continue;
        Clay_StringSlice *text = &c->renderData.text.stringContents;
        const int room = (int)lroundf(c->boundingBox.width * scale);
        if (run_width(c->renderData.text.fontId, text->chars, (size_t)text->length) <= room) continue;
        *text = shorten_to(c->renderData.text.fontId, *text, room, c->renderData.text.shorten);
    }
}

void gooey_surface_end(void) {
    Surface *s = current();
    const bool ran_out = Clay_ElementsExceeded() && s->max_boxes < MAX_BOXES;
    Clay_RenderCommandArray commands = Clay_EndLayout();
    shorten_texts(commands);
    if (G.check_fit && !ran_out) check_fit(s, commands);

    /* This frame's layout is no use, so what's on screen stays for one frame more, and last frame's items do too. Next frame has more room. */
    if (ran_out) {
        s->max_boxes *= 2;
        clay_start(s);
        G.want_one_more = true;
        G.current = s->parent;
        s->parent = NULL;
        Clay_SetCurrentContext(G.current ? G.current->clay : NULL);
        return;
    }

    /* Next frame's hit testing, with what clipped each item taken off. A clip comes before what it clips. */
    bool focus_declared = false;
    for (int i = 0; i < s->item_count; i++) {
        Item *item = &s->items[i];
        Clay_ElementData data = Clay_GetElementData((Clay_ElementId){.id = item->id});
        float x0 = data.boundingBox.x, y0 = data.boundingBox.y, x1 = x0 + data.boundingBox.width, y1 = y0 + data.boundingBox.height;
        item->whole_x = x0;
        item->whole_y = y0;
        item->whole_w = data.boundingBox.width;
        item->whole_h = data.boundingBox.height;
        for (int c = item->clip; c >= 0; c = s->items[c].clip) {
            const Item *clip = &s->items[c];
            if (x0 < clip->x) x0 = clip->x;
            if (y0 < clip->y) y0 = clip->y;
            if (x1 > clip->x + clip->w) x1 = clip->x + clip->w;
            if (y1 > clip->y + clip->h) y1 = clip->y + clip->h;
        }
        item->x = x0;
        item->y = y0;
        item->w = x1 > x0 ? x1 - x0 : 0;
        item->h = y1 > y0 ? y1 - y0 : 0;
        focus_declared = focus_declared || item->id == s->focus;
    }
    if (!focus_declared) s->focus = 0;
    Item *swap = s->hits;
    s->hits = s->items;
    s->items = swap;
    const int room = s->hits_room;
    s->hits_room = s->items_room;
    s->items_room = room;
    s->hit_count = s->item_count;
    if (s->unknown_item) {
        s->unknown_item = false;
        G.want_one_more = true;
    }
    if (recording()) test_record(s, commands);

    const Uint64 draw_from = G.log ? SDL_GetTicksNS() : 0;
    Uint64 present_ns = 0;
    bool pictured = false;
    if (s->dry) {
        G.want_one_more = true;
    } else if (s->canvas) {
        /* It keeps its last picture, so only what's different has to be drawn again. */
        SDL_Rect changed[MAX_CHANGED];
        const int count = bands_changed(s, commands, changed);
        for (int i = 0; i < count; i++) {
            draw_commands(s->canvas, commands, &changed[i]);
            if (G.log) {
                G.log->rows += changed[i].h;
                G.log->pixels += (long)changed[i].w * changed[i].h;
            }
        }
        if (count > 0) {
            pictured = true;
            s->drawn = s->canvas;
            s->force_draw = false;
            G.commits++;
        }
        /* Or the picture held back last time because the compositor still had both buffers, which is sent now. */
        if ((count > 0 || s->pending_draw) && s->window && s->options.window) {
            const Uint64 present_from = SDL_GetTicksNS();
            window_present(s, changed, count);
            present_ns = SDL_GetTicksNS() - present_from;
            pictured = pictured || !s->pending_draw;
        }
    } else {
        const uint64_t hash = hash_commands(commands);
        if (s->force_draw || s->pending_draw || hash != s->drawn_hash) {
            ShmBuffer *target = NULL;
            if (s->configured) {
                for (int i = 0; i < 2 && !target; i++) {
                    if (!s->buffers[i].busy) target = &s->buffers[i];
                }
            }
            if (target) {
                if (s->options.input == INPUT_DRAWN && !G.inert) input_region_drawn(s, commands);
                draw_commands(target->canvas, commands, &(SDL_Rect){0, 0, target->canvas->w, target->canvas->h});
                if (G.log) {
                    G.log->rows += target->canvas->h;
                    G.log->pixels += (long)target->canvas->w * target->canvas->h;
                }
                s->drawn = target->canvas;
                s->drawn_hash = hash;
                s->force_draw = s->pending_draw = false;
                G.commits++;
                pictured = true;
                const Uint64 present_from = SDL_GetTicksNS();
                wayland_commit(s, target);
                present_ns = SDL_GetTicksNS() - present_from;
            } else {
                s->pending_draw = true;
            }
        }
    }
    G.frame_present_ns += present_ns;
    s->paced_by_compositor = pictured && s->frame_callback;
    if (Motion.window && s->window && SDL_GetWindowID(s->window) == Motion.window) {
        Motion.seen_x = s->in.mouse_x;
        Motion.seen_y = s->in.mouse_y;
    }
    if (G.log && pictured) {
        G.log->present_ns += present_ns;
        G.log->draw_ns += SDL_GetTicksNS() - draw_from - present_ns;
        G.log->pictured = true;
    }
    /* What came in together is seen a frame at a time. */
    if (s->release_next) {
        s->release_next = false;
        s->mouse_down = false;
        G.want_one_more = true;
    } else if (s->press_next) {
        s->press_next = false;
        s->mouse_down = true;
        G.want_one_more = true;
    } else if (s->leave_next && !s->mouse_down) {
        s->leave_next = false;
        s->mouse_x = s->mouse_y = -1;
        G.want_one_more = true;
    }
    if (!G.headless && s->cursor != s->shown_cursor) {
        SDL_Cursor *cursor = system_cursor(s->cursor);
        if (cursor) SDL_SetCursor(cursor);
        s->shown_cursor = s->cursor;
    }
    G.current = s->parent;
    s->parent = NULL;
    Clay_SetCurrentContext(G.current ? G.current->clay : NULL);
}

static Surface *line_target(void) {
    if (!G.line || !G.line->target) return G.first;
    for (Surface *s = G.surfaces; s; s = s->next) {
        if (s->frame == G.frame_no && strcmp(s->name, G.line->target) == 0) return s;
    }
    return NULL;
}

static void replay_frame_end(void) {
    if (G.line->target && G.line->required && !G.line_taken) {
        replay_fail("no surface called `%s` in frame %d", G.line->target, G.replay_position);
        return;
    }
    if (G.line->expect) {
        char declared[512] = "";
        for (Surface *s = G.surfaces; s; s = s->next) {
            if (declared[0]) SDL_strlcat(declared, ",", sizeof declared);
            SDL_strlcat(declared, s->name, sizeof declared);
        }
        if (strcmp(declared, G.line->expect) != 0) {
            replay_fail("expected surfaces `%s`, but frame %d has `%s`", G.line->expect, G.replay_position, declared);
            return;
        }
    }
    if (G.line->tree && G.snapshot_dir) {
        char path[1024];
        SDL_snprintf(path, sizeof path, "%s/%s.txt", G.snapshot_dir, G.line->tree);
        char *tree = test_tree();
        FILE *out = fopen(path, "w");
        const bool wrote = out && fputs(tree, out) >= 0;
        if (out && fclose(out) != 0) out = NULL;
        free(tree);
        if (!wrote || !out) {
            replay_fail("can't write %s", path);
            return;
        }
    }
    if (G.line->snapshot) {
        Surface *t = line_target();
        if (!t || !t->drawn) {
            replay_fail("nothing to snapshot as `%s`", G.line->snapshot);
            return;
        }
        if (G.snapshot_dir) {
            char path[1024];
            SDL_snprintf(path, sizeof path, "%s/%s.png", G.snapshot_dir, G.line->snapshot);
            /* A window's picture is whatever reached the window. */
            SDL_Surface *reached = t->window && t->options.window && window_reached(t) ? SDL_ConvertSurface(window_reached(t), SDL_PIXELFORMAT_ARGB8888) : NULL;
            if (!SDL_SavePNG(reached ? reached : t->drawn, path)) die("snapshot");
            if (reached) SDL_DestroySurface(reached);
        }
    }
}

void gooey_frame_end(void) {
    G.in_frame = false;
    fflush(stdout); /* what a view prints shows when it happens, even in a file, and a program like this can run for weeks */

    /* A surface exists while it's declared, and so does what it keeps. */
    for (Surface *s = G.surfaces, *next; s; s = next) {
        next = s->next;
        if (s->frame != G.frame_no) surface_free(s);
        else kept_sweep(s);
    }
    images_sweep();
    pixels_sweep();
    if (G.line) replay_frame_end();
    if (G.test) {
        G.test_changed = G.test_hash != G.test_last_hash;
        G.test_last_hash = G.test_hash;
    }
    if (G.motion && G.first && G.first->window && G.first->configured) {
        G.motion = false;
        motion_start(G.first);
    }

    /* While something's moving, the next frame is paced, as the pointer's are. With nothing moving, there's nothing to wake for. */
    if (G.moving && !G.line) G.paced_more = true;
    int kept = 0;
    for (int i = 0; i < G.ease_count; i++) {
        if (G.eases[i].frame == G.frame_no) G.eases[kept++] = G.eases[i];
    }
    G.ease_count = kept;
    kept = 0;
    for (int i = 0; i < G.kept_value_count; i++) {
        if (G.kept_values[i].frame == G.frame_no) G.kept_values[kept++] = G.kept_values[i];
    }
    G.kept_value_count = kept;
    bool dry = false;
    for (Surface *s = G.surfaces; s; s = s->next) dry = dry || s->dry;
    if (!dry) G.ease_time = G.time;
    G.was_dry = dry;

    Uint64 ns = SDL_GetTicksNS() - G.frame_start;
    if (G.log) log_frame(ns);
    /* Working out and drawing the frame, without the copy to the GPU and the wait for the display, which is the display's time. dbui's
       figure is its frame without `present`; one including it reads several times higher for the same work. The frame log has both. */
    const double ms = (double)(ns - (G.frame_present_ns < ns ? G.frame_present_ns : ns)) / 1e6;
    G.frame_present_ns = 0;
    G.frame_average_ms = G.frame_average_ms == 0 ? ms : G.frame_average_ms * 0.95 + ms * 0.05;
    G.was_moving = G.moving;
    G.moving = false;
    if (G.ready) {
        G.frames++;
        G.frame_ns += ns;
        if (ns > G.worst_ns) G.worst_ns = ns;
    } else {
        G.ready = true;
        if (G.report) {
            printf("GOOEY first_frame_ms=%.1f\n", (double)(SDL_GetTicksNS() - G.started) / 1e6);
            fflush(stdout);
        }
    }
}

static inline uint32_t blend(uint32_t dst, uint32_t a, uint32_t r, uint32_t g, uint32_t b, uint32_t coverage) {
    uint32_t sa = a * coverage / 255, sr = r * coverage / 255, sg = g * coverage / 255, sb = b * coverage / 255;
    uint32_t keep = 255 - sa;
    uint32_t da = (dst >> 24) & 255, dr = (dst >> 16) & 255, dg = (dst >> 8) & 255, db = dst & 255;
    return ((sa + da * keep / 255) << 24) | ((sr + dr * keep / 255) << 16) | ((sg + dg * keep / 255) << 8) | (sb + db * keep / 255);
}

static void fill_corner(uint32_t *line, int from, int to, int y, float cx, float cy, float radius, uint32_t a, uint32_t r, uint32_t g, uint32_t b) {
    for (int x = from; x < to; x++) {
        const float dx = fabsf((float)x + 0.5f - cx), dy = fabsf((float)y + 0.5f - cy);
        const float d = sqrtf(dx * dx + dy * dy) - radius;
        if (d >= 0.5f) continue;
        line[x] = blend(line[x], a, r, g, b, d > -0.5f ? (uint32_t)((0.5f - d) * 255.0f) : 255);
    }
}

static void fill_rect(SDL_Surface *canvas, Clay_BoundingBox box, Clay_Color color, Clay_CornerRadius radius) {
    if (color.a <= 0) return;
    const int x0 = (int)lround(box.x), y0 = (int)lround(box.y);
    const int x1 = (int)lround(box.x + box.width), y1 = (int)lround(box.y + box.height);
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    const uint32_t a = (uint32_t)color.a;
    const uint32_t r = (uint32_t)color.r * a / 255, g = (uint32_t)color.g * a / 255, b = (uint32_t)color.b * a / 255;
    const int cx0 = clip.x > x0 ? clip.x : x0, cx1 = clip.x + clip.w < x1 ? clip.x + clip.w : x1;
    const int cy0 = clip.y > y0 ? clip.y : y0, cy1 = clip.y + clip.h < y1 ? clip.y + clip.h : y1;
    const int tl = (int)ceil(radius.topLeft), tr = (int)ceil(radius.topRight), br = (int)ceil(radius.bottomRight), bl = (int)ceil(radius.bottomLeft);
    const uint32_t solid = (a << 24) | (r << 16) | (g << 8) | b;
    for (int y = cy0; y < cy1; y++) {
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch);
        const bool near_top = y - y0 < (tl > tr ? tl : tr), near_bottom = y1 - 1 - y < (bl > br ? bl : br);
        const int lb = near_top ? tl : (near_bottom ? bl : 0);
        const int rb = near_top ? tr : (near_bottom ? br : 0);
        const int left_edge = x0 + lb, right_edge = x1 - rb;
        int span0 = cx0, span1 = cx1;
        if (span0 < left_edge) span0 = left_edge;
        if (span1 > right_edge) span1 = right_edge;
        if (span0 < span1) {
            if (a == 255) {
                for (int x = span0; x < span1; x++) line[x] = solid;
            } else {
                /* `blend` at full coverage, with what doesn't change from pixel to pixel worked out once, and each division by 255 as the
                   shift that gives the same whole number, so the compiler can do several pixels at a time. */
                const uint32_t keep = 255 - a;
                int x = span0;
#ifdef __SSE2__
                /* Four at a time, a channel in each 16 bits, as text's are. */
                const __m128i zero = _mm_setzero_si128(), one = _mm_set1_epi16(1), keeps = _mm_set1_epi16((short)keep);
                const __m128i src = _mm_set_epi16((short)a, (short)r, (short)g, (short)b, (short)a, (short)r, (short)g, (short)b);
                for (; x + 4 <= span1; x += 4) {
                    const __m128i d = _mm_loadu_si128((const __m128i *)(line + x));
                    __m128i halves[2];
                    for (int half = 0; half < 2; half++) {
                        const __m128i kept = _mm_mullo_epi16(half == 0 ? _mm_unpacklo_epi8(d, zero) : _mm_unpackhi_epi8(d, zero), keeps);
                        halves[half] = _mm_add_epi16(src, _mm_srli_epi16(_mm_add_epi16(_mm_add_epi16(kept, one), _mm_srli_epi16(kept, 8)), 8));
                    }
                    _mm_storeu_si128((__m128i *)(line + x), _mm_packus_epi16(halves[0], halves[1]));
                }
#endif
                for (; x < span1; x++) {
                    const uint32_t d = line[x];
                    const uint32_t da = (d >> 24) * keep, dr = ((d >> 16) & 255) * keep, dg = ((d >> 8) & 255) * keep, db = (d & 255) * keep;
                    line[x] = ((a + ((da + 1 + (da >> 8)) >> 8)) << 24) | ((r + ((dr + 1 + (dr >> 8)) >> 8)) << 16) | ((g + ((dg + 1 + (dg >> 8)) >> 8)) << 8) | (b + ((db + 1 + (db >> 8)) >> 8));
                }
            }
        }
        if (lb > 0 && (near_top || near_bottom) && cx0 < left_edge) {
            const float cy = near_top ? (float)y0 + (float)tl : (float)y1 - (float)bl;
            fill_corner(line, cx0, cx1 < left_edge ? cx1 : left_edge, y, (float)x0 + (float)lb, cy, (float)lb, a, r, g, b);
        }
        if (rb > 0 && (near_top || near_bottom) && cx1 > right_edge) {
            const float cy = near_top ? (float)y0 + (float)tr : (float)y1 - (float)br;
            fill_corner(line, cx0 > right_edge ? cx0 : right_edge, cx1, y, (float)x1 - (float)rb, cy, (float)rb, a, r, g, b);
        }
    }
}

/* A rounded outline `thickness` pixels thick, drawn inside the box, in one pass so a see-through colour is the same all the way round. Only the corners need antialiasing, so straight runs are plain lines. */
static void stroke_rect(SDL_Surface *canvas, Clay_BoundingBox box, Clay_Color color, Clay_CornerRadius radius, int thickness) {
    if (color.a <= 0) return;
    const int x0 = (int)lround(box.x), y0 = (int)lround(box.y);
    const int x1 = (int)lround(box.x + box.width), y1 = (int)lround(box.y + box.height);
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    const uint32_t a = (uint32_t)color.a;
    const uint32_t r = (uint32_t)color.r * a / 255, g = (uint32_t)color.g * a / 255, b = (uint32_t)color.b * a / 255;
    const int cx0 = clip.x > x0 ? clip.x : x0, cx1 = clip.x + clip.w < x1 ? clip.x + clip.w : x1;
    const int cy0 = clip.y > y0 ? clip.y : y0, cy1 = clip.y + clip.h < y1 ? clip.y + clip.h : y1;
    const int tl = (int)ceil(radius.topLeft), tr = (int)ceil(radius.topRight), br = (int)ceil(radius.bottomRight), bl = (int)ceil(radius.bottomLeft);
    for (int y = cy0; y < cy1; y++) {
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch);
        const bool near_top = y - y0 < (tl > tr ? tl : tr), near_bottom = y1 - 1 - y < (bl > br ? bl : br);
        const int lb = near_top ? tl : (near_bottom ? bl : 0);
        const int rb = near_top ? tr : (near_bottom ? br : 0);
        const bool edge_row = y - y0 < thickness || y1 - 1 - y < thickness;
        /* Where the far side starts: its corner, in a row that has one, or else its edge. */
        const int far_side = x1 - (rb > thickness ? rb : thickness);
        for (int x = cx0; x < cx1; x++) {
            const bool in_left_corner = lb > 0 && x - x0 < lb && (near_top ? y - y0 < tl : y1 - 1 - y < bl);
            const bool in_right_corner = rb > 0 && x1 - 1 - x < rb && (near_top ? y - y0 < tr : y1 - 1 - y < br);
            if (in_left_corner || in_right_corner) {
                const float rad = (float)(in_left_corner ? (near_top ? tl : bl) : (near_top ? tr : br));
                const float cx = in_left_corner ? (float)x0 + rad : (float)x1 - rad;
                const float cy = near_top ? (float)y0 + rad : (float)y1 - rad;
                const float dx = fabsf((float)x + 0.5f - cx), dy = fabsf((float)y + 0.5f - cy);
                const float d = sqrtf(dx * dx + dy * dy) - rad;
                float outer = 0.5f - d, inner = 0.5f - (d + (float)thickness);
                outer = outer < 0 ? 0 : outer > 1 ? 1 : outer;
                inner = inner < 0 ? 0 : inner > 1 ? 1 : inner;
                const float coverage = outer - inner;
                if (coverage > 0) line[x] = blend(line[x], a, r, g, b, (uint32_t)(coverage * 255.0f));
            } else if (edge_row || x - x0 < thickness || x1 - 1 - x < thickness) {
                line[x] = blend(line[x], a, r, g, b, 255);
            } else if (far_side - 1 > x) {
                x = far_side - 1; /* nothing until the far side */
            }
        }
    }
}

/* A box's shadow and gradient. A box with either is a `Paint` with this instead of ops: Clay gives a custom element one command, in place of its background and before its children. */
typedef struct Look {
    Clay_Color shadow, from, to;
    float blur, y;
    bool across;
} Look;

/* Eight levels by eight, 0 to 252, added below the last bit kept: slow ramps don't band on dark colours, and a pattern fixed to the screen doesn't crawl from frame to frame. */
static const uint8_t DITHER[8][8] = {
    {0, 128, 32, 160, 8, 136, 40, 168},
    {192, 64, 224, 96, 200, 72, 232, 104},
    {48, 176, 16, 144, 56, 184, 24, 152},
    {240, 112, 208, 80, 248, 120, 216, 88},
    {12, 140, 44, 172, 4, 132, 36, 164},
    {204, 76, 236, 108, 196, 68, 228, 100},
    {60, 188, 28, 156, 52, 180, 20, 148},
    {252, 124, 220, 92, 244, 116, 212, 84},
};

/* Over `dst`, with 8 bits below the point: premultiplied a, r, g and b are 0 to 65280, and `keep` is how much of `dst` stays, 0 to 65536. Alpha rounds rather than dithers, so what's opaque stays opaque, and colour stays within it. */
static inline uint32_t blend_fine(uint32_t dst, uint32_t keep, uint32_t a, uint32_t r, uint32_t g, uint32_t b, uint32_t noise) {
    const uint32_t alpha = (a + (((dst >> 24) & 255) << 8) * keep / 65536 + 128) >> 8;
    const uint32_t out_a = alpha > 255 ? 255 : alpha;
    uint32_t out_r = (r + (((dst >> 16) & 255) << 8) * keep / 65536 + noise) >> 8;
    uint32_t out_g = (g + (((dst >> 8) & 255) << 8) * keep / 65536 + noise) >> 8;
    uint32_t out_b = (b + ((dst & 255) << 8) * keep / 65536 + noise) >> 8;
    out_r = out_r > out_a ? out_a : out_r;
    out_g = out_g > out_a ? out_a : out_g;
    out_b = out_b > out_a ? out_a : out_b;
    return (out_a << 24) | (out_r << 16) | (out_g << 8) | out_b;
}

/* The dither's row turned to start at `x`, so a loop of 8 from there has it at a fixed place in the pattern, and the compiler can do the 8 at once. */
static inline void dither_from(uint8_t turned[8], const uint8_t *noise, int x) {
    for (int j = 0; j < 8; j++) turned[j] = noise[(x + j) & 7];
}

#ifdef __SSE2__
/* `blend_fine` on two pixels, a channel in each 16 bits, with `dst` already 8 bits up. `src` is the colour with each pixel's dither added, and 128 for alpha.
   `keep` is in 16 bits but for 65536, when all of `dst` stays. A sum that would pass 16 bits stops at 65535, which comes out the same: that's more than its alpha,
   and is cut to it. Baseline x86-64 can't multiply 32-bit lanes, and this needs no more than SSE2's 16-bit ones. */
static inline __m128i blend_fine_two(__m128i dst, __m128i src, __m128i keep16, bool whole) {
    const __m128i sum = _mm_srli_epi16(_mm_adds_epu16(src, whole ? dst : _mm_mulhi_epu16(dst, keep16)), 8);
    return _mm_min_epi16(sum, _mm_shufflehi_epi16(_mm_shufflelo_epi16(sum, 0xFF), 0xFF));
}
#endif

/* `blend_fine` in one colour from `from` to `to`. */
static void fine_run(uint32_t *restrict line, int from, int to, uint32_t keep, uint32_t a, uint32_t r, uint32_t g, uint32_t b, const uint8_t *restrict noise) {
    uint8_t turned[8];
    dither_from(turned, noise, from);
    int x = from;
#ifdef __SSE2__
    const __m128i zero = _mm_setzero_si128(), keep16 = _mm_set1_epi16((short)(keep & 65535));
    const bool whole = keep == 65536;
    __m128i src[4]; /* two pixels each, with their dither: none of these sums pass 16 bits */
    for (int i = 0; i < 4; i++) {
        const short n0 = turned[2 * i], n1 = turned[2 * i + 1];
        src[i] = _mm_set_epi16((short)(a + 128), (short)(r + n1), (short)(g + n1), (short)(b + n1), (short)(a + 128), (short)(r + n0), (short)(g + n0), (short)(b + n0));
    }
    for (; x + 8 <= to; x += 8) {
        for (int i = 0; i < 2; i++) {
            const __m128i d = _mm_loadu_si128((const __m128i *)(line + x + 4 * i));
            const __m128i lo = blend_fine_two(_mm_unpacklo_epi8(zero, d), src[2 * i], keep16, whole);
            const __m128i hi = blend_fine_two(_mm_unpackhi_epi8(zero, d), src[2 * i + 1], keep16, whole);
            _mm_storeu_si128((__m128i *)(line + x + 4 * i), _mm_packus_epi16(lo, hi));
        }
    }
#else
    for (; x + 8 <= to; x += 8) {
        for (int j = 0; j < 8; j++) line[x + j] = blend_fine(line[x + j], keep, a, r, g, b, turned[j]);
    }
#endif
    for (; x < to; x++) line[x] = blend_fine(line[x], keep, a, r, g, b, noise[x & 7]);
}

/* `blend_fine` from `from` to `to` in a colour for each pixel: its b, g, r and a, four to a pixel in `colours`, and its `keep`, with 0 for 65536, in `keeps`. */
static void fine_columns(uint32_t *restrict line, int from, int to, const uint16_t *restrict colours, const uint16_t *restrict keeps, const uint8_t *restrict noise) {
    uint8_t turned[8];
    dither_from(turned, noise, from);
    int x = from;
#ifdef __SSE2__
    const __m128i zero = _mm_setzero_si128();
    __m128i dither[4];
    for (int i = 0; i < 4; i++) {
        const short n0 = turned[2 * i], n1 = turned[2 * i + 1];
        dither[i] = _mm_set_epi16(128, n1, n1, n1, 128, n0, n0, n0);
    }
    for (; x + 8 <= to; x += 8) {
        const int at = x - from;
        for (int i = 0; i < 2; i++) {
            const __m128i d4 = _mm_loadu_si128((const __m128i *)(line + x + 4 * i)), four = _mm_loadl_epi64((const __m128i *)(keeps + at + 4 * i));
            const __m128i pair = _mm_unpacklo_epi16(four, four);
            __m128i halves[2];
            for (int half = 0; half < 2; half++) {
                const __m128i keep = half == 0 ? _mm_unpacklo_epi32(pair, pair) : _mm_unpackhi_epi32(pair, pair);
                const __m128i src = _mm_add_epi16(_mm_loadu_si128((const __m128i *)(colours + 4 * (at + 4 * i + 2 * half))), dither[2 * i + half]);
                const __m128i d = half == 0 ? _mm_unpacklo_epi8(zero, d4) : _mm_unpackhi_epi8(zero, d4);
                const __m128i kept = _mm_add_epi16(_mm_mulhi_epu16(d, keep), _mm_and_si128(d, _mm_cmpeq_epi16(keep, zero)));
                const __m128i sum = _mm_srli_epi16(_mm_adds_epu16(src, kept), 8);
                halves[half] = _mm_min_epi16(sum, _mm_shufflehi_epi16(_mm_shufflelo_epi16(sum, 0xFF), 0xFF));
            }
            _mm_storeu_si128((__m128i *)(line + x + 4 * i), _mm_packus_epi16(halves[0], halves[1]));
        }
    }
#else
    for (; x + 8 <= to; x += 8) {
        for (int j = 0; j < 8; j++) {
            const int at = x + j - from;
            line[x + j] = blend_fine(line[x + j], keeps[at] ? keeps[at] : 65536, colours[4 * at + 3], colours[4 * at + 2], colours[4 * at + 1], colours[4 * at], turned[j]);
        }
    }
#endif
    for (; x < to; x++) {
        const int at = x - from;
        line[x] = blend_fine(line[x], keeps[at] ? keeps[at] : 65536, colours[4 * at + 3], colours[4 * at + 2], colours[4 * at + 1], colours[4 * at], noise[x & 7]);
    }
}

enum { CORNER_TL, CORNER_TR, CORNER_BR, CORNER_BL };

/* How much of the pixel at x, y a box covers, 0 to 255, for a pixel in the box, with corners as `fill_corner` draws them. */
static uint32_t box_covers(int x, int y, int x0, int y0, int x1, int y1, const int radii[4]) {
    int corner;
    if (x - x0 < radii[CORNER_TL] && y - y0 < radii[CORNER_TL]) corner = CORNER_TL;
    else if (x1 - 1 - x < radii[CORNER_TR] && y - y0 < radii[CORNER_TR]) corner = CORNER_TR;
    else if (x1 - 1 - x < radii[CORNER_BR] && y1 - 1 - y < radii[CORNER_BR]) corner = CORNER_BR;
    else if (x - x0 < radii[CORNER_BL] && y1 - 1 - y < radii[CORNER_BL]) corner = CORNER_BL;
    else return 255;
    const float r = (float)radii[corner];
    const float dx = (float)x + 0.5f - (corner == CORNER_TL || corner == CORNER_BL ? (float)x0 + r : (float)x1 - r);
    const float dy = (float)y + 0.5f - (corner == CORNER_TL || corner == CORNER_TR ? (float)y0 + r : (float)y1 - r);
    const float d = sqrtf(dx * dx + dy * dy) - r;
    return d <= -0.5f ? 255 : d >= 0.5f ? 0 : (uint32_t)((0.5f - d) * 255.0f);
}

/* Whole-pixel corners that fit the box. */
static void box_radii(Clay_CornerRadius radius, int w, int h, int radii[4]) {
    const int most = (w < h ? w : h) / 2;
    const float given[4] = {radius.topLeft, radius.topRight, radius.bottomRight, radius.bottomLeft};
    for (int i = 0; i < 4; i++) {
        const float r = ceilf(given[i]);
        radii[i] = r >= (float)most ? most : (int)r;
    }
}

/* Three box blurs of this radius are a Gaussian to within a few percent, as browsers do it. `blur` is in pixels, twice the standard deviation, as in CSS. A shadow reaches exactly three times this radius. */
static int blur_radius(float blur) { return ((int)floorf(blur / 2.0f * 1.87997f + 0.5f) | 1) / 2; }

/* A shape, blurred, kept while it's being used. A long side's middle is all the same, so what's kept is short, and its middle row and column are repeated to fit. */
typedef struct ShadowMask {
    int w, h, blur, radii[4];
    uint64_t used;
    uint16_t *cover; /* 0 to 65535, row by row */
} ShadowMask;

enum { SHADOW_MASKS = 16 };
static ShadowMask shadow_masks[SHADOW_MASKS];
static uint64_t shadow_clock;

static void shadow_masks_free(void) {
    for (int i = 0; i < SHADOW_MASKS; i++) free(shadow_masks[i].cover);
    memset(shadow_masks, 0, sizeof shadow_masks);
}

/* `n` values `stride` apart, each the average of itself and `radius` either side, with nothing past the ends. */
static void box_blur(uint16_t *values, uint16_t *scratch, int n, int stride, int radius) {
    for (int i = 0; i < n; i++) scratch[i] = values[i * stride];
    const uint32_t width = (uint32_t)radius * 2 + 1;
    uint32_t sum = 0;
    for (int i = 0; i <= radius && i < n; i++) sum += scratch[i];
    for (int i = 0; i < n; i++) {
        values[i * stride] = (uint16_t)((sum + width / 2) / width);
        if (i + radius + 1 < n) sum += scratch[i + radius + 1];
        if (i - radius >= 0) sum -= scratch[i - radius];
    }
}

/* How far from a side the mask keeps changing: the blur's reach outside, the corner, and its reach inside. */
static int shadow_edge(const int radii[4], int blur) {
    int most = 0;
    for (int i = 0; i < 4; i++) most = radii[i] > most ? radii[i] : most;
    return 6 * blur + most;
}

static const ShadowMask *shadow_mask(int w, int h, const int radii[4], int blur) {
    const int reach = 3 * blur, most = 2 * shadow_edge(radii, blur) + 1;
    const int mask_w = w + 2 * reach > most ? most : w + 2 * reach, mask_h = h + 2 * reach > most ? most : h + 2 * reach;
    ShadowMask *slot = &shadow_masks[0];
    for (int i = 0; i < SHADOW_MASKS; i++) {
        ShadowMask *m = &shadow_masks[i];
        if (m->cover && m->w == mask_w && m->h == mask_h && m->blur == blur && memcmp(m->radii, radii, sizeof m->radii) == 0) {
            m->used = ++shadow_clock;
            return m;
        }
        if (m->used < slot->used) slot = m;
    }
    free(slot->cover);
    *slot = (ShadowMask){.w = mask_w, .h = mask_h, .blur = blur, .used = ++shadow_clock, .cover = must_alloc(calloc((size_t)mask_w * (size_t)mask_h, sizeof(uint16_t)))};
    memcpy(slot->radii, radii, sizeof slot->radii);
    for (int y = reach; y < mask_h - reach; y++) {
        for (int x = reach; x < mask_w - reach; x++) slot->cover[y * mask_w + x] = (uint16_t)(box_covers(x, y, reach, reach, mask_w - reach, mask_h - reach, radii) * 257);
    }
    if (blur > 0) {
        uint16_t *scratch = must_alloc(malloc(sizeof(uint16_t) * (size_t)(mask_w > mask_h ? mask_w : mask_h)));
        for (int pass = 0; pass < 3; pass++) {
            for (int y = 0; y < mask_h; y++) box_blur(slot->cover + y * mask_w, scratch, mask_w, 1, blur);
            for (int x = 0; x < mask_w; x++) box_blur(slot->cover + x, scratch, mask_h, mask_w, blur);
        }
        free(scratch);
    }
    return slot;
}

/* Which of what's kept stands for place `i` of `whole`. */
static inline int shadow_slice(int i, int whole, int kept, int edge) {
    if (i < edge) return i;
    return i >= whole - edge ? kept - (whole - i) : edge;
}

/* One pixel of shadow whose mask says `cover`, 0 to 65535. None leaves the pixel as it was. */
static inline uint32_t shadow_pixel(uint32_t dst, uint32_t cover, uint32_t alpha, uint32_t red, uint32_t green, uint32_t blue, uint32_t noise) {
    const uint32_t a = cover * alpha / 255;
    const uint32_t blended = blend_fine(dst, 65536 - a, 255 * (a + 1) >> 8, red * (a + 1) >> 8, green * (a + 1) >> 8, blue * (a + 1) >> 8, noise);
    return cover ? blended : dst;
}

/* The shadow from `from` to `to`, where the mask's row is `row[x + shift]`. */
static void shadow_run(uint32_t *restrict line, const uint16_t *restrict row, int from, int to, int shift, uint32_t alpha, uint32_t red, uint32_t green, uint32_t blue, const uint8_t *restrict noise) {
    uint8_t turned[8];
    dither_from(turned, noise, from);
    const uint16_t *at = row + shift;
    int x = from;
#ifdef __SSE2__
    /* As `shadow_pixel`, a channel in each 16 bits. `a` comes from a multiplier for alpha / 255 that's a little over, less one where what's left over says it
       went past. X * (a + 1) >> 8 is the high half of X * a, and one more where the low half and X carry. Eight with no cover are left alone, and eight with
       some, a pixel at a time. */
    const __m128i zero = _mm_setzero_si128(), low = _mm_set1_epi16(255), alpha16 = _mm_set1_epi16((short)alpha), times = _mm_set1_epi16((short)((alpha * 65536 + 254) / 255));
    const __m128i colour = _mm_set_epi16(255, (short)red, (short)green, (short)blue, 255, (short)red, (short)green, (short)blue), colour_up = _mm_slli_epi16(colour, 8);
    __m128i dither[4];
    for (int i = 0; i < 4; i++) {
        const short n0 = turned[2 * i], n1 = turned[2 * i + 1];
        dither[i] = _mm_set_epi16(128, n1, n1, n1, 128, n0, n0, n0);
    }
    for (; x + 8 <= to; x += 8) {
        const __m128i c = _mm_loadu_si128((const __m128i *)(at + x));
        const int none = _mm_movemask_epi8(_mm_cmpeq_epi16(c, zero));
        if (none == 0xFFFF) continue;
        if (none) {
            for (int j = 0; j < 8; j++) line[x + j] = shadow_pixel(line[x + j], at[x + j], alpha, red, green, blue, turned[j]);
            continue;
        }
        __m128i a = alpha == 255 ? c : _mm_mulhi_epu16(c, times);
        a = _mm_add_epi16(a, _mm_srai_epi16(_mm_sub_epi16(_mm_mullo_epi16(c, alpha16), _mm_mullo_epi16(a, low)), 15));
        for (int i = 0; i < 2; i++) {
            const __m128i pair = i == 0 ? _mm_unpacklo_epi16(a, a) : _mm_unpackhi_epi16(a, a), d4 = _mm_loadu_si128((const __m128i *)(line + x + 4 * i));
            __m128i halves[2];
            for (int half = 0; half < 2; half++) {
                const __m128i each = half == 0 ? _mm_unpacklo_epi32(pair, pair) : _mm_unpackhi_epi32(pair, pair); /* a pixel's a in its four channels */
                const __m128i carry = _mm_srli_epi16(_mm_add_epi16(_mm_and_si128(_mm_mullo_epi16(each, colour), low), colour), 8);
                const __m128i src = _mm_add_epi16(_mm_add_epi16(_mm_mulhi_epu16(each, colour_up), carry), dither[2 * i + half]);
                const __m128i d = half == 0 ? _mm_unpacklo_epi8(zero, d4) : _mm_unpackhi_epi8(zero, d4);
                const __m128i kept = _mm_add_epi16(_mm_mulhi_epu16(d, _mm_sub_epi16(zero, each)), _mm_and_si128(d, _mm_cmpeq_epi16(each, zero)));
                const __m128i sum = _mm_srli_epi16(_mm_adds_epu16(src, kept), 8);
                halves[half] = _mm_min_epi16(sum, _mm_shufflehi_epi16(_mm_shufflelo_epi16(sum, 0xFF), 0xFF));
            }
            _mm_storeu_si128((__m128i *)(line + x + 4 * i), _mm_packus_epi16(halves[0], halves[1]));
        }
    }
#else
    for (; x + 8 <= to; x += 8) {
        for (int j = 0; j < 8; j++) line[x + j] = shadow_pixel(line[x + j], at[x + j], alpha, red, green, blue, turned[j]);
    }
#endif
    for (; x < to; x++) line[x] = shadow_pixel(line[x], at[x], alpha, red, green, blue, noise[x & 7]);
}

/* A row's shadow from `from` to `to`, in the three parts `shadow_slice` has: the left edge, a middle of one value, and the right edge. Where the box is narrower
   than both edges, the right one starts where the left ends. */
static void shadow_row(uint32_t *line, const uint16_t *row, int from, int to, int left, int w, int kept, int edge, uint32_t alpha, uint32_t red, uint32_t green, uint32_t blue, const uint8_t *noise) {
    const int mid0 = left + edge, mid1 = left + w - edge, right = mid0 > mid1 ? mid0 : mid1;
    if (from < (to < mid0 ? to : mid0)) shadow_run(line, row, from, to < mid0 ? to : mid0, -left, alpha, red, green, blue, noise);
    const int m0 = from > mid0 ? from : mid0, m1 = to < mid1 ? to : mid1;
    const uint32_t cover = row[edge];
    if (m0 < m1 && cover) {
        const uint32_t a = cover * alpha / 255;
        fine_run(line, m0, m1, 65536 - a, 255 * (a + 1) >> 8, red * (a + 1) >> 8, green * (a + 1) >> 8, blue * (a + 1) >> 8, noise);
    }
    if ((from > right ? from : right) < to) shadow_run(line, row, from > right ? from : right, to, kept - w - left, alpha, red, green, blue, noise);
}

/* Around the box and not inside it, so a see-through background doesn't show it. */
static void draw_shadow(SDL_Surface *canvas, int x0, int y0, int x1, int y1, const int radii[4], Clay_Color color, int blur, int down) {
    const int reach = 3 * blur, edge = shadow_edge(radii, blur), w = x1 - x0 + 2 * reach, h = y1 - y0 + 2 * reach;
    const int left = x0 - reach, top = y0 + down - reach;
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    const int cx0 = clip.x > left ? clip.x : left, cx1 = clip.x + clip.w < left + w ? clip.x + clip.w : left + w;
    const int cy0 = clip.y > top ? clip.y : top, cy1 = clip.y + clip.h < top + h ? clip.y + clip.h : top + h;
    if (cx0 >= cx1 || cy0 >= cy1) return;
    const ShadowMask *mask = shadow_mask(x1 - x0, y1 - y0, radii, blur);
    const uint32_t alpha = (uint32_t)color.a, red = (uint32_t)color.r, green = (uint32_t)color.g, blue = (uint32_t)color.b;
    const int top_corner = radii[CORNER_TL] > radii[CORNER_TR] ? radii[CORNER_TL] : radii[CORNER_TR], bottom_corner = radii[CORNER_BL] > radii[CORNER_BR] ? radii[CORNER_BL] : radii[CORNER_BR];
    const int widest = top_corner > bottom_corner ? top_corner : bottom_corner;
    for (int y = cy0; y < cy1; y++) {
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch);
        const uint16_t *row = mask->cover + (size_t)shadow_slice(y - top, h, mask->h, edge) * (size_t)mask->w;
        const uint8_t *noise = DITHER[y & 7];
        const bool beside = y >= y0 && y < y1; /* a row the box is in */
        const bool corners = y - y0 < top_corner || y1 - 1 - y < bottom_corner;
        if (!beside) {
            shadow_row(line, row, cx0, cx1, left, w, mask->w, edge, alpha, red, green, blue, noise);
            continue;
        }
        /* Either side of the box, and then in it only near a corner, a pixel at a time. */
        shadow_row(line, row, cx0, cx1 < x0 ? cx1 : x0, left, w, mask->w, edge, alpha, red, green, blue, noise);
        shadow_row(line, row, cx0 > x1 ? cx0 : x1, cx1, left, w, mask->w, edge, alpha, red, green, blue, noise);
        if (!corners) continue;
        const int hole0 = x0 + widest, hole1 = x1 - widest; /* what the box is sure to cover */
        for (int x = cx0 > x0 ? cx0 : x0; x < (cx1 < x1 ? cx1 : x1); x++) {
            if (x >= hole0 && x < hole1) {
                x = hole1 - 1;
                continue;
            }
            if (box_covers(x, y, x0, y0, x1, y1, radii) == 255) continue;
            line[x] = shadow_pixel(line[x], row[shadow_slice(x - left, w, mask->w, edge)], alpha, red, green, blue, noise[x & 7]);
        }
    }
}

/* Interpolated premultiplied, so a colour fading to transparent doesn't go grey on the way. */
static void fill_gradient(SDL_Surface *canvas, int x0, int y0, int x1, int y1, const int radii[4], Clay_Color from, Clay_Color to, bool across) {
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    const int cx0 = clip.x > x0 ? clip.x : x0, cx1 = clip.x + clip.w < x1 ? clip.x + clip.w : x1;
    const int cy0 = clip.y > y0 ? clip.y : y0, cy1 = clip.y + clip.h < y1 ? clip.y + clip.h : y1;
    if (cx0 >= cx1 || cy0 >= cy1) return; /* a box beside the clip would copy a negative length a pattern down */
    const float start[4] = {from.a, from.r * from.a / 255.0f, from.g * from.a / 255.0f, from.b * from.a / 255.0f};
    const float end[4] = {to.a, to.r * to.a / 255.0f, to.g * to.a / 255.0f, to.b * to.a / 255.0f};
    const float length = (float)(across ? x1 - x0 : y1 - y0);
    const int top_corner = radii[CORNER_TL] > radii[CORNER_TR] ? radii[CORNER_TL] : radii[CORNER_TR], bottom_corner = radii[CORNER_BL] > radii[CORNER_BR] ? radii[CORNER_BL] : radii[CORNER_BR];
    /* See-through across a box, each column is one colour, worked out once for the rows with no corner: b, g, r and a, and then each one's `keep`. */
    uint16_t *columns = NULL;
    if (across && !(from.a == 255 && to.a == 255)) {
        columns = must_alloc(malloc(sizeof *columns * 5 * (size_t)(cx1 - cx0)));
        for (int x = cx0; x < cx1; x++) {
            const float t = ((float)(x - x0) + 0.5f) / length;
            uint32_t v[4];
            for (int i = 0; i < 4; i++) v[i] = (uint32_t)((start[i] + (end[i] - start[i]) * t) * 256.0f);
            for (int i = 0; i < 4; i++) columns[4 * (x - cx0) + i] = (uint16_t)v[3 - i];
            columns[4 * (cx1 - cx0) + x - cx0] = (uint16_t)(65536 - v[0] * 65535 / 65280);
        }
    }
    for (int y = cy0; y < cy1; y++) {
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch);
        const uint8_t *noise = DITHER[y & 7];
        const bool corners = y - y0 < top_corner || y1 - 1 - y < bottom_corner;
        if (columns && !corners) {
            fine_columns(line, cx0, cx1, columns, columns + 4 * (cx1 - cx0), noise);
            continue;
        }
        /* Down a window, which is the one that gets big, a row is one colour: worked out once, and opaque, as many different pixels as the pattern is wide. */
        if (!across && !corners) {
            const float t = ((float)(y - y0) + 0.5f) / length;
            uint32_t v[4];
            for (int i = 0; i < 4; i++) v[i] = (uint32_t)((start[i] + (end[i] - start[i]) * t) * 256.0f);
            if (from.a == 255 && to.a == 255) {
                uint32_t eight[8];
                for (int i = 0; i < 8; i++) eight[i] = blend_fine(0, 1, v[0], v[1], v[2], v[3], noise[(cx0 + i) & 7]);
                int x = cx0;
                for (; x + 8 <= cx1; x += 8) memcpy(line + x, eight, sizeof eight);
                for (; x < cx1; x++) line[x] = eight[(x - cx0) & 7];
            } else {
                fine_run(line, cx0, cx1, 65536 - v[0] * 65535 / 65280, v[0], v[1], v[2], v[3], noise);
            }
            continue;
        }
        /* Across one, a row is the row a whole pattern up. */
        if (across && !corners && from.a == 255 && to.a == 255 && y - 8 >= cy0 && y - 8 - y0 >= top_corner) {
            memcpy(line + cx0, (uint32_t *)((char *)canvas->pixels + (size_t)(y - 8) * (size_t)canvas->pitch) + cx0, (size_t)(cx1 - cx0) * sizeof(uint32_t));
            continue;
        }
        for (int x = cx0; x < cx1; x++) {
            const uint32_t cover = corners ? box_covers(x, y, x0, y0, x1, y1, radii) : 255;
            if (cover == 0) continue;
            const float t = ((float)(across ? x - x0 : y - y0) + 0.5f) / length;
            uint32_t v[4];
            for (int i = 0; i < 4; i++) v[i] = (uint32_t)((start[i] + (end[i] - start[i]) * t) * 256.0f) * cover / 255;
            line[x] = blend_fine(line[x], 65536 - v[0] * 65535 / 65280, v[0], v[1], v[2], v[3], noise[x & 7]);
        }
    }
    free(columns);
}

static void draw_look(SDL_Surface *canvas, Clay_BoundingBox box, const Look *look, Clay_Color background, Clay_CornerRadius radius) {
    const float scale = scale_now();
    const int x0 = (int)lround(box.x), y0 = (int)lround(box.y), x1 = (int)lround(box.x + box.width), y1 = (int)lround(box.y + box.height);
    if (x1 <= x0 || y1 <= y0) return;
    int radii[4];
    box_radii(radius, x1 - x0, y1 - y0, radii);
    if (look->shadow.a > 0) draw_shadow(canvas, x0, y0, x1, y1, radii, look->shadow, blur_radius(look->blur * scale), (int)lroundf(look->y * scale));
    fill_rect(canvas, box, background, radius);
    if (look->from.a > 0 || look->to.a > 0) fill_gradient(canvas, x0, y0, x1, y1, radii, look->from, look->to, look->across);
}

static float segment_distance(float px, float py, float ax, float ay, float bx, float by) {
    const float dx = bx - ax, dy = by - ay;
    float t = ((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy);
    t = t < 0 ? 0 : t > 1 ? 1 : t;
    const float qx = px - (ax + t * dx), qy = py - (ay + t * dy);
    return sqrtf(qx * qx + qy * qy);
}

/* A line from a to b or, with a radius, an arc around a from angle b.x to angle b.y: degrees clockwise from the right, as y goes down. With `ry`
 * too, the arc is of an ellipse `radius` across and `ry` down. `kind` says what else it can be. */
typedef struct Stroke {
    float ax, ay, bx, by, radius, ry;
    enum { STROKE, LARGE, ERASE, TRIANGLE } kind; /* LARGE: a stroke drawn only at 16 points or more, as a detail that would clutter a small one.
                                                     ERASE: a disc at a, `radius` across, which hides the strokes before it, as a knob on a rail.
                                                     TRIANGLE: a, b and (radius, ry), filled. */
} Stroke;

/* An ellipse's arc, as the 32 lines that are close enough to it at any size an icon is drawn. */
static float ellipse_distance(const Stroke *s, float px, float py) {
    enum { STEPS = 32 };
    const float from = s->bx * SDL_PI_F / 180.0f, to = s->by * SDL_PI_F / 180.0f;
    float nearest = 1e9f, x0 = s->ax + s->radius * cosf(from), y0 = s->ay + s->ry * sinf(from);
    for (int i = 1; i <= STEPS; i++) {
        const float t = from + (to - from) * (float)i / STEPS, x1 = s->ax + s->radius * cosf(t), y1 = s->ay + s->ry * sinf(t);
        nearest = fminf(nearest, segment_distance(px, py, x0, y0, x1, y1));
        x0 = x1;
        y0 = y1;
    }
    return nearest;
}

/* How far inside a triangle a point is; negative outside it. */
static float triangle_depth(const Stroke *s, float px, float py) {
    const float x[3] = {s->ax, s->bx, s->radius}, y[3] = {s->ay, s->by, s->ry};
    const float area = (x[1] - x[0]) * (y[2] - y[0]) - (y[1] - y[0]) * (x[2] - x[0]);
    float depth = 1e9f;
    for (int i = 0; i < 3; i++) {
        const int j = (i + 1) % 3;
        const float ex = x[j] - x[i], ey = y[j] - y[i];
        const float side = ((px - x[i]) * ey - (py - y[i]) * ex) / sqrtf(ex * ex + ey * ey);
        depth = fminf(depth, area > 0 ? -side : side);
    }
    return depth;
}

static float stroke_distance(const Stroke *s, float px, float py) {
    if (s->radius == 0) return segment_distance(px, py, s->ax, s->ay, s->bx, s->by);
    if (s->ry > 0) return ellipse_distance(s, px, py);
    const float dx = px - s->ax, dy = py - s->ay;
    float angle = atan2f(dy, dx) * 180.0f / SDL_PI_F;
    if (angle < s->bx) angle += 360.0f;
    if (angle <= s->by) return fabsf(hypotf(dx, dy) - s->radius);
    /* Past its ends, the nearer end, so an arc has round caps like a line. */
    const float start = s->bx * SDL_PI_F / 180.0f, end = s->by * SDL_PI_F / 180.0f;
    return fminf(hypotf(dx - s->radius * cosf(start), dy - s->radius * sinf(start)), hypotf(dx - s->radius * cosf(end), dy - s->radius * sinf(end)));
}

/* On Lucide's 24x24 grid. The order is `gooey_icon`'s numbers, which `iconCode` in gooey.slop has too. */
#define SPEAKER {11, 5, 6, 9, 0}, {6, 9, 2, 9, 0}, {2, 9, 2, 15, 0}, {2, 15, 6, 15, 0}, {6, 15, 11, 19, 0}, {11, 19, 11, 5, 0}
static const Stroke ICON_SEARCH[] = {{10.667f, 10.667f, -180, 180, 7.333f}, {16.267f, 16.267f, 21.333f, 21.333f, 0}};
static const Stroke ICON_CHEVRON_LEFT[] = {{15, 6, 9, 12, 0}, {9, 12, 15, 18, 0}};
static const Stroke ICON_CHEVRON_RIGHT[] = {{9, 6, 15, 12, 0}, {15, 12, 9, 18, 0}};
static const Stroke ICON_SPEAKER[] = {SPEAKER, {12, 12, -45, 45, 5}, {12, 12, -45, 45, 10}};
static const Stroke ICON_SPEAKER_MUTED[] = {SPEAKER, {22, 9, 16, 15, 0}, {16, 9, 22, 15, 0}};
static const Stroke ICON_MIC[] = {{12, 5, 180, 360, 3}, {9, 5, 9, 12, 0}, {15, 5, 15, 12, 0}, {12, 12, 0, 180, 3}, {19, 10, 19, 12, 0}, {5, 10, 5, 12, 0}, {12, 12, 0, 180, 7}, {12, 19, 12, 22, 0}};
/* The mic with a slash, and what's too close to the slash to tell apart from it left out. */
static const Stroke ICON_MIC_MUTED[] = {{2, 2, 22, 22, 0}, {19, 10, 19, 12, 0}, {12, 12, 0, 10, 7}, {5, 10, 5, 12, 0}, {12, 12, 45, 180, 7}, {15, 5, 15, 9.34f, 0}, {12, 5, 206, 360, 3}, {12, 19, 12, 22, 0}};
static const Stroke ICON_CHEVRON_DOWN[] = {{6, 9, 12, 15, 0}, {12, 15, 18, 9, 0}};
/* The board's own paths, on its 14x14 and 16x16. */
#define ON_14(ax, ay, bx, by) {(ax) * 24.0f / 14.0f, (ay) * 24.0f / 14.0f, (bx) * 24.0f / 14.0f, (by) * 24.0f / 14.0f, 0}
#define PAGE ON_14(3, 1.5f, 8.5f, 1.5f), ON_14(8.5f, 1.5f, 11, 4), ON_14(11, 4, 11, 12.5f), ON_14(11, 12.5f, 3, 12.5f), ON_14(3, 12.5f, 3, 1.5f)
static const Stroke ICON_FILE[] = {PAGE};
static const Stroke ICON_FILE_TEXT[] = {PAGE, ON_14(5, 7.5f, 9, 7.5f), ON_14(5, 9.5f, 7.5f, 9.5f)};
static const Stroke ICON_FOLDER[] = {ON_14(1.5f, 3.5f, 5.5f, 3.5f), ON_14(5.5f, 3.5f, 7, 5), ON_14(7, 5, 12.5f, 5), ON_14(12.5f, 5, 12.5f, 11.5f), ON_14(12.5f, 11.5f, 1.5f, 11.5f), ON_14(1.5f, 11.5f, 1.5f, 3.5f)};
static const Stroke ICON_SETTINGS[] = {{12, 12, -180, 180, 2 * 24.0f / 14.0f}, ON_14(7, 1.5f, 7, 3.5f), ON_14(7, 10.5f, 7, 12.5f), ON_14(1.5f, 7, 3.5f, 7), ON_14(10.5f, 7, 12.5f, 7), ON_14(3.1f, 3.1f, 4.5f, 4.5f), ON_14(9.5f, 9.5f, 10.9f, 10.9f), ON_14(3.1f, 10.9f, 4.5f, 9.5f), ON_14(9.5f, 4.5f, 10.9f, 3.1f)};
static const Stroke ICON_PANEL_LEFT[] = {{5.25f, 3.75f, 18.75f, 3.75f, 0}, {18.75f, 6.75f, -90, 0, 3}, {21.75f, 6.75f, 21.75f, 17.25f, 0}, {18.75f, 17.25f, 0, 90, 3}, {18.75f, 20.25f, 5.25f, 20.25f, 0}, {5.25f, 17.25f, 90, 180, 3}, {2.25f, 17.25f, 2.25f, 6.75f, 0}, {5.25f, 6.75f, 180, 270, 3}, {9, 3.75f, 9, 20.25f, 0}};
/* dbui's own, from its boards' SVGs (src/gfx/render.odin), on their 18x18, 12x12 and 10x10. */
#define U18 (24.0f / 18.0f)
#define L18(ax, ay, bx, by) {(ax) * U18, (ay) * U18, (bx) * U18, (by) * U18, 0, 0, STROKE}
#define L12(ax, ay, bx, by) {(ax) * 2, (ay) * 2, (bx) * 2, (by) * 2, 0, 0, STROKE}
/* A box with rounded corners, its lines and quarter arcs, on a grid `u` points to a unit. */
#define ROUNDED(x0, y0, x1, y1, r, u) \
    {((x0) + (r)) * (u), (y0) * (u), ((x1) - (r)) * (u), (y0) * (u), 0, 0, STROKE}, {(x1) * (u), ((y0) + (r)) * (u), (x1) * (u), ((y1) - (r)) * (u), 0, 0, STROKE}, \
    {((x1) - (r)) * (u), (y1) * (u), ((x0) + (r)) * (u), (y1) * (u), 0, 0, STROKE}, {(x0) * (u), ((y1) - (r)) * (u), (x0) * (u), ((y0) + (r)) * (u), 0, 0, STROKE}, \
    {((x0) + (r)) * (u), ((y0) + (r)) * (u), 180, 270, (r) * (u), 0, STROKE}, {((x1) - (r)) * (u), ((y0) + (r)) * (u), 270, 360, (r) * (u), 0, STROKE}, \
    {((x1) - (r)) * (u), ((y1) - (r)) * (u), 0, 90, (r) * (u), 0, STROKE}, {((x0) + (r)) * (u), ((y1) - (r)) * (u), 90, 180, (r) * (u), 0, STROKE}
/* A cylinder: its top whole, its sides and the front of its foot, and at 16 points or more a band round its middle. */
static const Stroke ICON_DATABASE[] = {{9 * U18, 4.5f * U18, 0, 360, 5.5f * U18, 2 * U18, STROKE}, L18(3.5f, 4.5f, 3.5f, 13.5f), L18(14.5f, 4.5f, 14.5f, 13.5f), {9 * U18, 13.5f * U18, 0, 180, 5.5f * U18, 2 * U18, STROKE}, {9 * U18, 9 * U18, 0, 180, 5.5f * U18, 2 * U18, LARGE}};
/* A relation's glyph: the box with its header and first column. */
static const Stroke ICON_TABLE[] = {ROUNDED(1.6f, 2.1f, 10.4f, 9.9f, 1.4f, 2), L12(1.6f, 5.1f, 10.4f, 5.1f), L12(5.1f, 5.1f, 5.1f, 9.9f)};
/* A view's: the box dashed, its corners and a dash in each side, with the header. */
static const Stroke ICON_VIEW[] = {{3 * 2, 3.5f * 2, 180, 270, 1.4f * 2, 0, STROKE}, {9 * 2, 3.5f * 2, 270, 360, 1.4f * 2, 0, STROKE}, {9 * 2, 8.5f * 2, 0, 90, 1.4f * 2, 0, STROKE}, {3 * 2, 8.5f * 2, 90, 180, 1.4f * 2, 0, STROKE}, L12(4.5f, 2.1f, 7.5f, 2.1f), L12(4.5f, 9.9f, 7.5f, 9.9f), L12(1.6f, 4.7f, 1.6f, 7.3f), L12(10.4f, 4.7f, 10.4f, 7.3f), L12(1.6f, 5.1f, 10.4f, 5.1f)};
/* Three rails with a knob on each, which hides the rail under it. */
#define KNOB(x, y) {(x) * U18, (y) * U18, 0, 0, 2.45f * U18, 0, ERASE}, {(x) * U18, (y) * U18, -180, 180, 1.8f * U18, 0, STROKE}
static const Stroke ICON_KNOBS[] = {L18(3, 5, 15, 5), L18(3, 9, 15, 9), L18(3, 13, 15, 13), KNOB(6.5f, 5), KNOB(11.5f, 9), KNOB(7.5f, 13)};
static const Stroke ICON_PLAY[] = {{6, 4, 6, 20, 20, 12, TRIANGLE}};
static const Stroke ICON_CROSS[] = {{3.6f, 3.6f, 20.4f, 20.4f, 0}, {20.4f, 3.6f, 3.6f, 20.4f, 0}};
#define PAGE_18 L18(4.5f, 2.5f, 10.5f, 2.5f), L18(10.5f, 2.5f, 13.5f, 5.5f), L18(13.5f, 5.5f, 13.5f, 15.5f), L18(13.5f, 15.5f, 4.5f, 15.5f), L18(4.5f, 15.5f, 4.5f, 2.5f), L18(10.5f, 2.5f, 10.5f, 5.5f), L18(10.5f, 5.5f, 13.5f, 5.5f)
static const Stroke ICON_PAGE[] = {PAGE_18};
static const Stroke ICON_PAGE_LINES[] = {PAGE_18, L18(7, 9.5f, 11, 9.5f), L18(7, 12, 11, 12)};
/* A scratch tab's, with no file: the page's outline in dashes of 3 and gaps of 2. */
static const Stroke ICON_PAGE_DASHED[] = {L18(4.5f, 4.5f, 4.5f, 2.5f), L18(4.5f, 2.5f, 7.5f, 2.5f), L18(9.5f, 2.5f, 10.5f, 2.5f), L18(10.5f, 2.5f, 11.6f, 3.6f), L18(12.4f, 4.4f, 13.5f, 5.5f), L18(13.5f, 5.5f, 13.5f, 7.5f), L18(13.5f, 9.5f, 13.5f, 12.5f), L18(13.5f, 14.5f, 13.5f, 15.5f), L18(13.5f, 15.5f, 11.5f, 15.5f), L18(9.5f, 15.5f, 6.5f, 15.5f), L18(4.5f, 13.5f, 4.5f, 10.5f), L18(4.5f, 8.5f, 4.5f, 6.5f)};
static const Stroke ICON_PULSE[] = {{2, 12, 7, 12, 0}, {7, 12, 10, 5, 0}, {10, 5, 14, 19, 0}, {14, 19, 17, 12, 0}, {17, 12, 22, 12, 0}};
static const Stroke ICON_PLUS[] = {{12, 5, 12, 19, 0}, {5, 12, 19, 12, 0}};
static const Stroke ICON_ARROW_UP[] = {{12, 19, 12, 5, 0}, {5, 12, 12, 5, 0}, {12, 5, 19, 12, 0}};
static const Stroke ICON_WARNING[] = {{12, 3, 2.5f, 20, 0}, {2.5f, 20, 21.5f, 20, 0}, {21.5f, 20, 12, 3, 0}, {12, 9, 12, 13.5f, 0}, {12, 16.8f, 12, 17, 0}};
static const Stroke ICON_CLOCK[] = {{12, 12, -180, 180, 10}, {12, 6, 12, 12, 0}, {12, 12, 16, 14, 0}};
static const Stroke ICON_CHECK[] = {{5, 12.5f, 10, 17.5f, 0}, {10, 17.5f, 19, 7, 0}};
/* dbui's padlock, for a rail that's locked on: a filled body and its shackle. */
static const Stroke ICON_LOCK[] = {{4, 11, 20, 11, 20, 22, TRIANGLE}, {4, 11, 20, 22, 4, 22, TRIANGLE}, {12, 8, 180, 360, 5, 5, STROKE}, {7, 8, 7, 11, 0}, {17, 8, 17, 11, 0}};
/* dbui's server: two units of a rack, one over the other. */
#define UNIT(y) ON_14(1.5f, y, 12.5f, y), ON_14(12.5f, y, 12.5f, (y) + 4), ON_14(12.5f, (y) + 4, 1.5f, (y) + 4), ON_14(1.5f, (y) + 4, 1.5f, y)
static const Stroke ICON_SERVER[] = {UNIT(2), UNIT(8)};
/* dbui's other relations (`relation_glyph` in its src/gfx/render.odin), on the table's box. A partitioned table's has two bands, splitting it in thirds. */
static const Stroke ICON_PARTITIONED[] = {ROUNDED(1.6f, 2.1f, 10.4f, 9.9f, 1.4f, 2), L12(1.6f, 4.7f, 10.4f, 4.7f), L12(1.6f, 7.3f, 10.4f, 7.3f)};
/* A materialized view's: the view's dashed box with a table's header and column. */
static const Stroke ICON_MATVIEW[] = {{3 * 2, 3.5f * 2, 180, 270, 1.4f * 2, 0, STROKE}, {9 * 2, 3.5f * 2, 270, 360, 1.4f * 2, 0, STROKE}, {9 * 2, 8.5f * 2, 0, 90, 1.4f * 2, 0, STROKE}, {3 * 2, 8.5f * 2, 90, 180, 1.4f * 2, 0, STROKE}, L12(4.5f, 2.1f, 7.5f, 2.1f), L12(4.5f, 9.9f, 7.5f, 9.9f), L12(1.6f, 4.7f, 1.6f, 7.3f), L12(10.4f, 4.7f, 10.4f, 7.3f), L12(1.6f, 5.1f, 10.4f, 5.1f), L12(5.1f, 5.1f, 5.1f, 9.9f)};
/* A foreign table's: the box open at its top right, with an arrow leaving through it, and the header as far as the column. */
static const Stroke ICON_FOREIGN[] = {{3 * 2, 3.5f * 2, 180, 270, 1.4f * 2, 0, STROKE}, {9 * 2, 8.5f * 2, 0, 90, 1.4f * 2, 0, STROKE}, {3 * 2, 8.5f * 2, 90, 180, 1.4f * 2, 0, STROKE}, L12(3, 2.1f, 6.4f, 2.1f), L12(1.6f, 3.5f, 1.6f, 8.5f), L12(3, 9.9f, 9, 9.9f), L12(10.4f, 6.6f, 10.4f, 8.5f), L12(1.6f, 5.1f, 5.1f, 5.1f), L12(5.1f, 5.1f, 5.1f, 9.9f), L12(9.1f, 1.6f, 10.9f, 1.6f), L12(10.9f, 1.6f, 10.9f, 3.4f), L12(10.9f, 1.6f, 6.9f, 5.6f)};
/* The desktop kit's, from the `sloppy-gooey` file's Desktop kit page, which draws Lucide's on its 24x24 with corners of 2 and 1. The
 * curves its paths give as two points and a radius are arcs about centres worked out from them. */
static const Stroke ICON_CPU[] = {ROUNDED(4, 4, 20, 20, 2, 1), ROUNDED(9, 9, 15, 15, 1, 1), {15, 2, 15, 4, 0}, {15, 20, 15, 22, 0}, {2, 15, 4, 15, 0}, {2, 9, 4, 9, 0}, {20, 15, 22, 15, 0}, {20, 9, 22, 9, 0}, {9, 2, 9, 4, 0}, {9, 20, 9, 22, 0}};
/* A memory stick: its body notched at each side, its contacts below a line, and its chips above. */
static const Stroke ICON_MEMORY[] = {{6, 19, 6, 16, 0}, {10, 19, 10, 16, 0}, {14, 19, 14, 16, 0}, {18, 19, 18, 16, 0}, {8, 11, 8, 9, 0}, {16, 11, 16, 9, 0}, {12, 11, 12, 9, 0}, {2, 15, 22, 15, 0},
                                     {4, 7, 180, 270, 2}, {4, 5, 20, 5, 0}, {20, 7, 270, 360, 2}, {22, 7, 22, 8.1f, 0}, {22.565f, 10.019f, 106.41f, 253.59f, 2}, {22, 11.937f, 22, 17, 0}, {20, 17, 0, 90, 2},
                                     {20, 19, 4, 19, 0}, {4, 17, 90, 180, 2}, {2, 17, 2, 11.9f, 0}, {1.435f, 9.982f, -73.59f, 73.59f, 2}, {2, 8.063f, 2, 7, 0}};
static const Stroke ICON_SUN[] = {{12, 12, -180, 180, 4}, {12, 2, 12, 4, 0}, {12, 20, 12, 22, 0}, {4.93f, 4.93f, 6.34f, 6.34f, 0}, {17.66f, 17.66f, 19.07f, 19.07f, 0}, {2, 12, 4, 12, 0}, {20, 12, 22, 12, 0}, {6.34f, 17.66f, 4.93f, 19.07f, 0}, {19.07f, 4.93f, 17.66f, 6.34f, 0}};
/* A panel's close, smaller than a tab's `Cross`. */
static const Stroke ICON_CLOSE[] = {{18, 6, 6, 18, 0}, {6, 6, 18, 18, 0}};
static const Stroke ICON_HOME[] = {{15, 21, 15, 13, 0}, {14, 13, 270, 360, 1}, {14, 12, 10, 12, 0}, {10, 13, 180, 270, 1}, {9, 13, 9, 21, 0}, {3, 10, 3, 19, 0}, {5, 19, 90, 180, 2}, {5, 21, 19, 21, 0}, {19, 19, 0, 90, 2}, {21, 19, 21, 10, 0},
                                   {19, 10, 310.2f, 360, 2}, {20.291f, 8.472f, 13.291f, 2.473f, 0}, {12, 4, 229.8f, 310.2f, 2}, {10.709f, 2.473f, 3.709f, 8.472f, 0}, {5, 10, 180, 229.8f, 2}};
static const Stroke ICON_MONITOR[] = {ROUNDED(2, 3, 22, 17, 2, 1), {8, 21, 16, 21, 0}, {12, 17, 12, 21, 0}};
static const Stroke ICON_DOWNLOAD[] = {{21, 15, 21, 19, 0}, {19, 19, 0, 90, 2}, {19, 21, 5, 21, 0}, {5, 19, 90, 180, 2}, {3, 19, 3, 15, 0}, {7, 10, 12, 15, 0}, {12, 15, 17, 10, 0}, {12, 15, 12, 3, 0}};
static const Stroke ICON_IMAGE[] = {ROUNDED(3, 3, 21, 21, 2, 1), {9, 9, -180, 180, 2}, {21, 15, 17.914f, 11.914f, 0}, {16.5f, 13.328f, 225, 315, 2}, {15.086f, 11.914f, 6, 21, 0}};
static const Stroke ICON_TRASH[] = {{3, 6, 21, 6, 0}, {19, 6, 19, 20, 0}, {17, 20, 0, 90, 2}, {17, 22, 7, 22, 0}, {7, 20, 90, 180, 2}, {5, 20, 5, 6, 0}, {8, 6, 8, 4, 0}, {10, 4, 180, 270, 2}, {10, 2, 14, 2, 0}, {14, 4, 270, 360, 2}};
static const Stroke ICON_EJECT[] = {{12, 5, 5, 14, 0}, {5, 14, 19, 14, 0}, {19, 14, 12, 5, 0}, {5, 19, 19, 19, 0}};
/* A hard drive, with its two lights. */
static const Stroke ICON_DISK[] = {{22, 12, 2, 12, 0}, {5.45f, 5.11f, 2, 12, 0}, {2, 12, 2, 18, 0}, {4, 18, 90, 180, 2}, {4, 20, 20, 20, 0}, {20, 18, 0, 90, 2}, {22, 18, 22, 12, 0}, {22, 12, 18.55f, 5.11f, 0},
                                   {16.76f, 6, 270, 333.6f, 2}, {16.76f, 4, 7.24f, 4, 0}, {7.24f, 6, 206.4f, 270, 2}, {6, 16, 6.01f, 16, 0}, {10, 16, 10.01f, 16, 0}};
/* The file explorer's, from the Files boards of the same page, Lucide's as the others are. A sort's chevron, the list and grid views, and the
 * menu's copy, rename, open-with and link. */
static const Stroke ICON_CHEVRON_UP[] = {{6, 15, 12, 9, 0}, {12, 9, 18, 15, 0}};
static const Stroke ICON_LIST_VIEW[] = {{8, 6, 21, 6, 0}, {8, 12, 21, 12, 0}, {8, 18, 21, 18, 0}, {3, 6, 3.01f, 6, 0}, {3, 12, 3.01f, 12, 0}, {3, 18, 3.01f, 18, 0}};
static const Stroke ICON_GRID[] = {ROUNDED(3, 3, 10, 10, 1, 1), ROUNDED(14, 3, 21, 10, 1, 1), ROUNDED(14, 14, 21, 21, 1, 1), ROUNDED(3, 14, 10, 21, 1, 1)};
static const Stroke ICON_COPY[] = {ROUNDED(8, 8, 22, 22, 2, 1), {4, 14, 90, 180, 2}, {2, 14, 2, 4, 0}, {4, 4, 180, 270, 2}, {4, 2, 14, 2, 0}, {14, 4, 270, 360, 2}};
static const Stroke ICON_PENCIL[] = {{19.181f, 4.8185f, 225, 405, 2.819f}, {17.188f, 2.825f, 3.842f, 16.174f, 0}, {3.842f, 16.174f, 3.342f, 17.004f, 0}, {3.342f, 17.004f, 2.021f, 21.356f, 0}, {2.021f, 21.356f, 2.644f, 21.978f, 0},
                                     {2.644f, 21.978f, 6.997f, 20.658f, 0}, {6.997f, 20.658f, 7.827f, 20.161f, 0}, {7.827f, 20.161f, 21.174f, 6.812f, 0}, {15, 5, 19, 9, 0}};
static const Stroke ICON_EXTERNAL_LINK[] = {{15, 3, 21, 3, 0}, {21, 3, 21, 9, 0}, {10, 14, 21, 3, 0}, {18, 13, 18, 19, 0}, {16, 19, 0, 90, 2}, {16, 21, 5, 21, 0}, {5, 19, 90, 180, 2}, {3, 19, 3, 8, 0}, {5, 8, 180, 270, 2}, {5, 6, 11, 6, 0}};
static const Stroke ICON_LINK[] = {{7, 12, 90, 270, 5}, {7, 7, 9, 7, 0}, {7, 17, 9, 17, 0}, {17, 12, 270, 450, 5}, {15, 7, 17, 7, 0}, {15, 17, 17, 17, 0}, {8, 12, 16, 12, 0}};
/* A folder and a page with rounded corners, as the kit draws them, where `Folder`, `File` and `FileText` are the editor's. */
static const Stroke ICON_DIRECTORY[] = {{20, 18, 0, 90, 2}, {22, 18, 22, 8, 0}, {20, 8, 270, 360, 2}, {20, 6, 12.1f, 6, 0}, {12.1f, 4, 90, 147, 2}, {10.41f, 5.1f, 9.6f, 3.9f, 0}, {7.93f, 5, 270, 326.6f, 2}, {7.93f, 3, 4, 3, 0},
                                        {4, 5, 180, 270, 2}, {2, 5, 2, 18, 0}, {4, 18, 90, 180, 2}, {4, 20, 20, 20, 0}};
#define DOCUMENT {15, 2, 6, 2, 0}, {6, 4, 180, 270, 2}, {4, 4, 4, 20, 0}, {6, 20, 90, 180, 2}, {6, 22, 18, 22, 0}, {18, 20, 0, 90, 2}, {20, 20, 20, 7, 0}, {20, 7, 15, 2, 0}, {14, 2, 14, 6, 0}, {16, 6, 90, 180, 2}, {16, 8, 20, 8, 0}
static const Stroke ICON_DOCUMENT[] = {DOCUMENT};
static const Stroke ICON_DOCUMENT_TEXT[] = {DOCUMENT, {10, 9, 8, 9, 0}, {16, 13, 8, 13, 0}, {16, 17, 8, 17, 0}};
static const Stroke ICON_DOCUMENT_CODE[] = {DOCUMENT, {8, 16, 10, 14, 0}, {10, 14, 8, 12, 0}, {12, 18, 16, 18, 0}};
/* The explorer's sizes: three bars, longest first. */
/* More, for what didn't fit, and cut and paste: Lucide's ellipsis, scissors and clipboard. */
static const Stroke ICON_MORE[] = {{5, 12, 5.01f, 12, 0}, {12, 12, 12.01f, 12, 0}, {19, 12, 19.01f, 12, 0}};
static const Stroke ICON_SCISSORS[] = {{6, 6, 0, 360, 3}, {6, 18, 0, 360, 3}, {20, 4, 8.12f, 15.88f, 0}, {14.47f, 14.48f, 20, 20, 0}, {8.12f, 8.12f, 12, 12, 0}};
static const Stroke ICON_CLIPBOARD[] = {ROUNDED(8, 2, 16, 6, 1, 1), {16, 4, 18, 4, 0}, {18, 6, 270, 360, 2}, {20, 6, 20, 20, 0}, {18, 20, 0, 90, 2}, {18, 22, 6, 22, 0}, {6, 20, 90, 180, 2}, {4, 20, 4, 6, 0}, {6, 6, 180, 270, 2}, {6, 4, 8, 4, 0}};
static const Stroke ICON_BARS[] = {{4, 6, 20, 6, 0}, {4, 12, 15, 12, 0}, {4, 18, 10, 18, 0}};
/* Goobar's, from its board for the network, Bluetooth and tray. Wi-Fi is in parts, all round the dot at (12, 20), so a strength can light some
 * arcs and leave the rest as a track, and while it connects one can be lit at a time. */
static const Stroke ICON_WIFI_DOT[] = {{12, 20, 12.01f, 20, 0}};
static const Stroke ICON_WIFI_ARC1[] = {{12, 20, 225.6f, 314.4f, 5}};
static const Stroke ICON_WIFI_ARC2[] = {{12, 20, 225.6f, 314.4f, 10}};
static const Stroke ICON_WIFI_ARC3[] = {{12, 20, 228.2f, 311.8f, 15}};
static const Stroke ICON_WIFI_OFF[] = {{12, 20, 12.01f, 20, 0}, {12, 20, 225.6f, 314.4f, 5}, {12, 20, 225.6f, 259.5f, 10}, {12, 20, 300, 314.4f, 10}, {12, 20, 228.2f, 247.2f, 15}, {12, 20, 265.1f, 311.8f, 15}, {2, 2, 22, 22, 0}};
static const Stroke ICON_ETHERNET[] = {{15, 20, 18, 17, 0}, {18, 17, 20, 17, 0}, {20, 15, 0, 90, 2}, {22, 15, 22, 6, 0}, {20, 6, 270, 360, 2}, {20, 4, 4, 4, 0}, {4, 6, 180, 270, 2}, {2, 6, 2, 15, 0},
                                       {4, 15, 90, 180, 2}, {4, 17, 6, 17, 0}, {6, 17, 9, 20, 0}, {9, 20, 15, 20, 0}, {6, 8, 6, 9, 0}, {10, 8, 10, 9, 0}, {14, 8, 14, 9, 0}, {18, 8, 18, 9, 0}};
static const Stroke ICON_BLUETOOTH[] = {{7, 7, 17, 17, 0}, {17, 17, 12, 22, 0}, {12, 22, 12, 2, 0}, {12, 2, 17, 7, 0}, {17, 7, 7, 17, 0}};
static const Stroke ICON_BLUETOOTH_OFF[] = {{17, 17, 12, 22, 0}, {12, 22, 12, 12, 0}, {12, 12, 7, 17, 0}, {2, 2, 22, 22, 0}, {14.5f, 9.5f, 17, 7, 0}, {17, 7, 12, 2, 0}, {12, 2, 12, 6.5f, 0}};
static const Stroke ICON_HEADPHONES[] = {{3, 14, 6, 14, 0}, {6, 16, 270, 360, 2}, {8, 16, 8, 19, 0}, {6, 19, 0, 90, 2}, {6, 21, 5, 21, 0}, {5, 19, 90, 180, 2}, {3, 19, 3, 12, 0}, {12, 12, 180, 360, 9},
                                         {21, 12, 21, 19, 0}, {19, 19, 0, 90, 2}, {19, 21, 18, 21, 0}, {18, 19, 90, 180, 2}, {16, 19, 16, 16, 0}, {18, 16, 180, 270, 2}, {18, 14, 21, 14, 0}};
/* Lucide's gamepad-2, with the curves of its sides as two lines each. */
static const Stroke ICON_GAMEPAD[] = {{6.68f, 5, 17.32f, 5, 0}, {6.68f, 9, 185.9f, 270, 4}, {2.7f, 8.59f, 2.2f, 12.5f, 0}, {2.2f, 12.5f, 2, 16, 0}, {5, 16, 90, 180, 3}, {5, 19, 6.2f, 18.8f, 0}, {6.2f, 18.8f, 7, 18, 0},
                                      {7, 18, 8.414f, 16.586f, 0}, {9.828f, 18, 225, 270, 2}, {9.828f, 16, 14.172f, 16, 0}, {14.172f, 18, 270, 315, 2}, {15.586f, 16.586f, 17, 18, 0}, {17, 18, 17.8f, 18.8f, 0},
                                      {17.8f, 18.8f, 19, 19, 0}, {19, 16, 0, 90, 3}, {22, 16, 21.8f, 12.5f, 0}, {21.8f, 12.5f, 21.3f, 8.59f, 0}, {17.32f, 9, 270, 354.1f, 4},
                                      {6, 11, 10, 11, 0}, {8, 9, 8, 13, 0}, {15, 12, 15.01f, 12, 0}, {18, 10, 18.01f, 10, 0}};
static const Stroke ICON_KEYBOARD[] = {ROUNDED(2, 5, 22, 19, 2, 1), {6, 9, 6.01f, 9, 0}, {10, 9, 10.01f, 9, 0}, {14, 9, 14.01f, 9, 0}, {18, 9, 18.01f, 9, 0},
                                       {8, 12, 8.01f, 12, 0}, {12, 12, 12.01f, 12, 0}, {16, 12, 16.01f, 12, 0}, {7, 15, 17, 15, 0}};
static const Stroke ICON_MOUSE[] = {{6, 9, 6, 15, 0}, {18, 9, 18, 15, 0}, {12, 9, 180, 360, 6}, {12, 15, 0, 180, 6}, {12, 7, 12, 10, 0}};
static const Stroke ICON_PADLOCK[] = {ROUNDED(4, 11, 20, 21, 2, 1), {8, 11, 8, 7, 0}, {12, 7, 180, 360, 4}, {16, 7, 16, 11, 0}};
/* The explorer's tabs and navigation, and its storage view, from the Files — Tabs and navigation and Files — Storage boards: back and
 * forward as arrows with a shaft, the filter's funnel, the storage view's smaller items and count again, and a tab to open something in. */
static const Stroke ICON_ARROW_LEFT[] = {{19, 12, 5, 12, 0}, {12, 19, 5, 12, 0}, {5, 12, 12, 5, 0}};
static const Stroke ICON_ARROW_RIGHT[] = {{5, 12, 19, 12, 0}, {12, 5, 19, 12, 0}, {19, 12, 12, 19, 0}};
static const Stroke ICON_FUNNEL[] = {{3, 3, 21, 3, 0}, {21, 4, -90, 42, 1}, {21.74f, 4.67f, 14.517f, 12.659f, 0}, {16, 14, 180, 222.1f, 2}, {14, 14, 14, 21, 0}, {13, 21, 0, 116.5f, 1},
                                     {12.553f, 21.895f, 10.553f, 20.895f, 0}, {11, 20, 116.5f, 180, 1}, {10, 20, 10, 14, 0}, {8, 14, -42.1f, 0, 2}, {9.483f, 12.659f, 2.258f, 4.67f, 0}, {3, 4, 138, 270, 1}};
#define LAYER(y) {22, (y), 12.83f, (y) + 4.16f, 0}, {12.83f, (y) + 4.16f, 12, (y) + 4.35f, 0}, {12, (y) + 4.35f, 11.17f, (y) + 4.16f, 0}, {11.17f, (y) + 4.16f, 2, (y), 0}
static const Stroke ICON_LAYERS[] = {{12.83f, 2.18f, 12, 2, 0}, {12, 2, 11.17f, 2.18f, 0}, {11.17f, 2.18f, 2.6f, 6.08f, 0}, {2.6f, 6.08f, 2.1f, 7, 0}, {2.1f, 7, 2.6f, 7.91f, 0}, {2.6f, 7.91f, 11.18f, 11.82f, 0},
                                     {11.18f, 11.82f, 12, 12, 0}, {12, 12, 12.84f, 11.82f, 0}, {12.84f, 11.82f, 21.42f, 7.92f, 0}, {21.42f, 7.92f, 21.9f, 7, 0}, {21.9f, 7, 21.42f, 6.09f, 0}, {21.42f, 6.09f, 12.83f, 2.18f, 0},
                                     LAYER(12.65f), LAYER(17.65f)};
static const Stroke ICON_REFRESH[] = {{12, 12, 0, 315, 9}, {18.36f, 5.64f, 21, 8, 0}, {21, 3, 21, 8, 0}, {21, 8, 16, 8, 0}};
static const Stroke ICON_NEW_TAB[] = {ROUNDED(3, 5, 21, 20, 2, 1), {3, 9, 10, 9, 0}, {10, 9, 10, 5, 0}};
#define ICON(strokes) {strokes, SDL_arraysize(strokes)}
typedef struct IconShape {
    const Stroke *strokes;
    int count;
} IconShape;
/* Only `gooey_icon` names this, and drawing finds it through `G.icons`, so a program that never draws an icon links none of them. */
static const IconShape ICONS[] = {ICON(ICON_SEARCH), ICON(ICON_CHEVRON_LEFT), ICON(ICON_CHEVRON_RIGHT), ICON(ICON_SPEAKER), ICON(ICON_SPEAKER_MUTED), ICON(ICON_MIC), ICON(ICON_MIC_MUTED), ICON(ICON_CHEVRON_DOWN), ICON(ICON_FILE), ICON(ICON_FILE_TEXT), ICON(ICON_FOLDER), ICON(ICON_SETTINGS), ICON(ICON_PANEL_LEFT), ICON(ICON_DATABASE), ICON(ICON_TABLE), ICON(ICON_PULSE), ICON(ICON_PLUS), ICON(ICON_ARROW_UP), ICON(ICON_WARNING), ICON(ICON_CLOCK), ICON(ICON_KNOBS), ICON(ICON_PLAY), ICON(ICON_CROSS), ICON(ICON_PAGE), ICON(ICON_PAGE_LINES), ICON(ICON_PAGE_DASHED), ICON(ICON_VIEW), ICON(ICON_CHECK), ICON(ICON_LOCK), ICON(ICON_SERVER), ICON(ICON_PARTITIONED), ICON(ICON_MATVIEW), ICON(ICON_FOREIGN),
                                                                     ICON(ICON_CPU), ICON(ICON_MEMORY), ICON(ICON_SUN), ICON(ICON_CLOSE), ICON(ICON_HOME), ICON(ICON_MONITOR), ICON(ICON_DOWNLOAD), ICON(ICON_IMAGE), ICON(ICON_TRASH), ICON(ICON_EJECT), ICON(ICON_DISK),
                                                                     ICON(ICON_CHEVRON_UP), ICON(ICON_LIST_VIEW), ICON(ICON_GRID), ICON(ICON_COPY), ICON(ICON_PENCIL), ICON(ICON_EXTERNAL_LINK), ICON(ICON_LINK), ICON(ICON_DIRECTORY), ICON(ICON_DOCUMENT), ICON(ICON_DOCUMENT_TEXT), ICON(ICON_DOCUMENT_CODE), ICON(ICON_BARS),
                                                                     ICON(ICON_WIFI_DOT), ICON(ICON_WIFI_ARC1), ICON(ICON_WIFI_ARC2), ICON(ICON_WIFI_ARC3), ICON(ICON_WIFI_OFF), ICON(ICON_ETHERNET), ICON(ICON_BLUETOOTH), ICON(ICON_BLUETOOTH_OFF), ICON(ICON_HEADPHONES), ICON(ICON_GAMEPAD), ICON(ICON_KEYBOARD), ICON(ICON_MOUSE), ICON(ICON_PADLOCK),
                                                                     ICON(ICON_ARROW_LEFT), ICON(ICON_ARROW_RIGHT), ICON(ICON_FUNNEL), ICON(ICON_LAYERS), ICON(ICON_REFRESH), ICON(ICON_NEW_TAB), ICON(ICON_MORE), ICON(ICON_SCISSORS), ICON(ICON_CLIPBOARD)};

/* A custom box's data is an icon's number and how thick it's drawn, in sixteenths of a point, or else a pointer to a `Paint`, which can't be this small. Icon numbers start from 1 so the data is never 0, which would mean it isn't custom. */
static bool is_icon(const void *custom) { return (uintptr_t)custom < (1u << 16); }

/* How much of each pixel an icon covers at one size, kept once it's worked out, as a tree redraws dozens of them for every key. */
typedef struct IconMask {
    struct IconMask *next;
    const void *data;
    float width, half;
    uint8_t coverage[];
} IconMask;

/* Never thinner than a twelfth of its size, however small it's drawn. The nearest stroke decides each pixel, so strokes join cleanly and aren't painted twice. */
static const IconMask *icon_mask(const void *data, float width, int size) {
    const int icon = (int)((intptr_t)data & 255) - 1;
    const float stroke = (float)((intptr_t)data >> 8) / 16.0f;
    const float scale = width / 24.0f;
    const float half = fmaxf(width / 12.0f, stroke * scale_now()) / 2.0f;
    for (const IconMask *m = G.icon_masks; m; m = m->next) {
        if (m->data == data && m->width == width && m->half == half) return m;
    }
    IconMask *mask = must_alloc(malloc(sizeof *mask + (size_t)size * (size_t)size));
    *mask = (IconMask){.next = G.icon_masks, .data = data, .width = width, .half = half};
    const bool large = width / scale_now() >= 16;
    for (int y = 0; y < size; y++) {
        for (int x = 0; x < size; x++) {
            const float px = ((float)x + 0.5f) / scale, py = ((float)y + 0.5f) / scale;
            /* Each stroke in order, as a pen would draw them: what's nearest a line decides how much of the pixel it covers, and an eraser
             * takes away what's under it so far. */
            float coverage = 0;
            for (int i = 0; i < G.icons[icon].count; i++) {
                const Stroke *s = &G.icons[icon].strokes[i];
                float here;
                if (s->kind == ERASE) here = 0.5f + (s->radius - hypotf(px - s->ax, py - s->ay)) * scale;
                else if (s->kind == TRIANGLE) here = 0.5f + triangle_depth(s, px, py) * scale;
                else if (s->kind == LARGE && !large) continue;
                else here = 0.5f - (stroke_distance(s, px, py) * scale - half);
                here = here < 0 ? 0 : here > 1 ? 1 : here;
                coverage = s->kind == ERASE ? coverage * (1 - here) : fmaxf(coverage, here);
            }
            mask->coverage[y * size + x] = (uint8_t)(coverage * 255.0f);
        }
    }
    G.icon_masks = mask;
    return mask;
}

static void icon_masks_free(void) {
    for (IconMask *next; G.icon_masks; G.icon_masks = next) {
        next = G.icon_masks->next;
        free(G.icon_masks);
    }
}

static void draw_icon(SDL_Surface *canvas, Clay_BoundingBox box, Clay_Color color, const void *data) {
    const uint32_t a = (uint32_t)color.a;
    const uint32_t r = (uint32_t)color.r * a / 255, g = (uint32_t)color.g * a / 255, bl = (uint32_t)color.b * a / 255;
    const int x0 = (int)lround(box.x), y0 = (int)lround(box.y), size = (int)lround(box.width);
    const IconMask *mask = icon_mask(data, box.width, size);
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    for (int y = y0; y < y0 + size; y++) {
        if (y < clip.y || y >= clip.y + clip.h) continue;
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch);
        for (int x = x0; x < x0 + size; x++) {
            if (x < clip.x || x >= clip.x + clip.w) continue;
            const uint32_t coverage = mask->coverage[(y - y0) * size + (x - x0)];
            if (coverage > 0) line[x] = blend(line[x], a, r, g, bl, coverage);
        }
    }
}

/*
 * A run of text, kept from frame to frame as how much of each pixel it covers. Making one shapes the text, and SDL_ttf then draws it a glyph
 * at a time, each a blit with the colour worked in; on a big display that was half of what a frame of a table cost. Nearly all of a frame's
 * text was in the frame before (a table scrolled a row still shows the rest), so a run is drawn once, in white on nothing, and its coverage
 * is kept, cut down to where there's ink. Drawing it again is one pass over that in whatever colour is asked for. A slot is found by a hash
 * of the font and the text and holds one run, which the next run landing there replaces, so it's bounded without counting anything.
 * The font and the text are compared, so a slot never draws another's. A run with colours of its own, as an emoji from a fallback font has,
 * can't be kept that way and is drawn by SDL_ttf each time.
 */
enum { RUN_SLOTS = 2048, RUN_LONGEST = 256 };
typedef struct Run {
    uint64_t hash;
    TTF_Font *font;
    size_t length;
    char *text;      /* its own copy, and after it the cover */
    uint8_t *cover;  /* w * h, a row after a row */
    int x, y, w, h;  /* where the cover starts from where the run is drawn, and its size */
    bool coloured;   /* not one colour's worth of ink, so not drawn from the cover */
    bool made;
} Run;
static Run runs[RUN_SLOTS];
static SDL_Surface *run_scratch;

/*
 * A font's ASCII characters at one size, each made like a run the first time it's drawn. Their coverage is kept back to back in `cover`, with
 * only where each starts and its size stored apart, so drawing a screenful of code reads from one place and never allocates.
 */
enum { GLYPH_NOT_MADE, GLYPH_COVER, GLYPH_COLOURED };
typedef struct Glyph {
    int16_t x, y;  /* where the cover starts from where the character is drawn */
    uint16_t w, h;
    uint32_t at;   /* in `cover` */
} Glyph;
typedef struct GlyphAtlas {
    Glyph glyph[128];
    uint8_t made[128];
    uint8_t *cover;
    size_t used, room;
} GlyphAtlas;

static void runs_free(void) {
    for (int i = 0; i < RUN_SLOTS; i++) {
        free(runs[i].text);
        runs[i] = (Run){0};
    }
    for (int face = 0; face < FACE_COUNT; face++) {
        for (int size = 0; size < MAX_PIXEL_SIZE; size++) {
            if (!G.glyphs[face][size]) continue;
            free(G.glyphs[face][size]->cover);
            free(G.glyphs[face][size]);
            G.glyphs[face][size] = NULL;
        }
    }
    if (run_scratch) SDL_DestroySurface(run_scratch);
    run_scratch = NULL;
}

static void run_plainly(SDL_Surface *canvas, TTF_Font *font, const char *text, size_t length, int x, int y, Clay_Color color) {
    TTF_Text *t = TTF_CreateText(G.engine, font, text, length);
    if (!t) return;
    TTF_SetTextColor(t, (Uint8)color.r, (Uint8)color.g, (Uint8)color.b, (Uint8)color.a);
    TTF_DrawSurfaceText(t, x, y, canvas);
    TTF_DestroyText(t);
}

/* Draws the run in white on a clear surface with room around it, as a glyph can stand out of its line, and keeps what's covered. */
static void run_make(Run *run, TTF_Font *font, const char *text, size_t length) {
    free(run->text);
    *run = (Run){.font = font, .length = length, .made = true};
    TTF_Text *t = TTF_CreateText(G.engine, font, text, length);
    int tw = 0, th = 0;
    if (!t || !TTF_GetTextSize(t, &tw, &th)) {
        if (t) TTF_DestroyText(t);
        run->coloured = true; /* drawn plainly, which says what's wrong if anything is */
        run->text = must_alloc(malloc(length + 1));
        memcpy(run->text, text, length);
        return;
    }
    const int margin = TTF_GetFontHeight(font) / 2 + 2, w = tw + 2 * margin, h = th + 2 * margin;
    if (!run_scratch || run_scratch->w < w || run_scratch->h < h) {
        if (run_scratch) SDL_DestroySurface(run_scratch);
        run_scratch = SDL_CreateSurface(w > 512 ? w : 512, h > 64 ? h : 64, SDL_PIXELFORMAT_ARGB8888);
        if (!run_scratch) die("a surface for text");
    }
    for (int row = 0; row < h; row++) memset((char *)run_scratch->pixels + (size_t)row * (size_t)run_scratch->pitch, 0, (size_t)w * 4);
    const SDL_Rect all = {0, 0, w, h};
    SDL_SetSurfaceClipRect(run_scratch, &all);
    TTF_SetTextColor(t, 255, 255, 255, 255);
    TTF_DrawSurfaceText(t, margin, margin, run_scratch);
    TTF_DestroyText(t);
    int x0 = w, y0 = h, x1 = -1, y1 = -1;
    for (int row = 0; row < h; row++) {
        const uint32_t *line = (const uint32_t *)((const char *)run_scratch->pixels + (size_t)row * (size_t)run_scratch->pitch);
        for (int col = 0; col < w; col++) {
            const uint32_t pixel = line[col];
            if (!(pixel >> 24)) continue;
            /* White ink is as red as it's green and blue. */
            if (((pixel >> 16) & 255) != (pixel & 255) || ((pixel >> 8) & 255) != (pixel & 255)) run->coloured = true;
            if (col < x0) x0 = col;
            if (col > x1) x1 = col;
            if (row < y0) y0 = row;
            if (row > y1) y1 = row;
        }
    }
    const int cw = x1 >= x0 ? x1 - x0 + 1 : 0, ch = y1 >= y0 ? y1 - y0 + 1 : 0;
    const size_t cover = run->coloured ? 0 : (size_t)cw * (size_t)ch;
    run->text = must_alloc(malloc(length + 1 + cover));
    memcpy(run->text, text, length);
    run->text[length] = 0;
    if (run->coloured) return;
    run->cover = (uint8_t *)run->text + length + 1;
    run->x = x0 - margin;
    run->y = y0 - margin;
    run->w = cw;
    run->h = ch;
    for (int row = 0; row < ch; row++) {
        const uint32_t *line = (const uint32_t *)((const char *)run_scratch->pixels + (size_t)(row + y0) * (size_t)run_scratch->pitch) + x0;
        uint8_t *to = run->cover + (size_t)row * (size_t)cw;
        for (int col = 0; col < cw; col++) to[col] = (uint8_t)(line[col] >> 24);
    }
}

/* `blend`, with each division by 255 as the shift that gives the same whole number. */
static inline uint32_t blend_cover(uint32_t dst, uint32_t a, uint32_t r, uint32_t g, uint32_t b, uint32_t cover) {
#define OVER_255(v) (((v) + 1 + ((v) >> 8)) >> 8)
    const uint32_t sa = OVER_255(a * cover), sr = OVER_255(r * cover), sg = OVER_255(g * cover), sb = OVER_255(b * cover), keep = 255 - sa;
    const uint32_t da = (dst >> 24) * keep, dr = ((dst >> 16) & 255) * keep, dg = ((dst >> 8) & 255) * keep, db = (dst & 255) * keep;
    return ((sa + OVER_255(da)) << 24) | ((sr + OVER_255(dr)) << 16) | ((sg + OVER_255(dg)) << 8) | (sb + OVER_255(db));
#undef OVER_255
}

/* A premultiplied pixel over `dst`, as `blend` at full cover, and nothing where it's clear. With no branch, the compiler can do several at once. */
static inline uint32_t pixel_over(uint32_t dst, uint32_t p) {
    const uint32_t a = p >> 24, blended = blend_cover(dst, a, (p >> 16) & 255, (p >> 8) & 255, p & 255, 255);
    return a ? blended : dst;
}

/* How the alphas of 8 pixels go: all clear, all opaque, or some of each or between. Images are mostly the first two, which need no arithmetic. */
enum { ALPHAS_MIXED, ALPHAS_CLEAR, ALPHAS_OPAQUE };
static inline int alphas_of(const uint32_t *p) {
    uint32_t all = 0xFFFFFFFFu, any = 0;
    for (int j = 0; j < 8; j++) {
        all &= p[j];
        any |= p[j];
    }
    return all >= 0xFF000000u ? ALPHAS_OPAQUE : any < 0x01000000u ? ALPHAS_CLEAR : ALPHAS_MIXED;
}

#ifdef __SSE2__
/* Eight pixels of `from` over `to`, a channel in each 16 bits. `rounded` is `over_channel`'s rounding, and otherwise it's `blend_cover`'s at full cover. As in
   those, a channel past 255 carries its ninth bit into the one above, which only a pixel that isn't premultiplied has, and one that's clear leaves `to` as it was. */
static inline void over_eight(uint32_t *to, const uint32_t *from, bool rounded) {
    const __m128i zero = _mm_setzero_si128(), low = _mm_set1_epi16(255), add = _mm_set1_epi16(rounded ? 128 : 1);
    for (int i = 0; i < 8; i += 4) {
        const __m128i s4 = _mm_loadu_si128((const __m128i *)(from + i)), d4 = _mm_loadu_si128((const __m128i *)(to + i));
        __m128i halves[2];
        for (int half = 0; half < 2; half++) {
            const __m128i s = half == 0 ? _mm_unpacklo_epi8(s4, zero) : _mm_unpackhi_epi8(s4, zero), d = half == 0 ? _mm_unpacklo_epi8(d4, zero) : _mm_unpackhi_epi8(d4, zero);
            const __m128i alpha = _mm_shufflehi_epi16(_mm_shufflelo_epi16(s, 0xFF), 0xFF);
            const __m128i kept = _mm_mullo_epi16(d, _mm_sub_epi16(low, alpha));
            const __m128i part = rounded ? _mm_add_epi16(kept, add) : kept; /* `over_channel` divides what it rounded by 255, and `blend_cover` the product */
            __m128i v = _mm_add_epi16(s, _mm_srli_epi16(_mm_add_epi16(_mm_add_epi16(kept, add), _mm_srli_epi16(part, 8)), 8));
            v = _mm_or_si128(_mm_and_si128(v, low), _mm_slli_epi64(_mm_srli_epi16(v, 8), 16));
            const __m128i clear = _mm_cmpeq_epi16(alpha, zero);
            halves[half] = _mm_or_si128(_mm_and_si128(clear, d), _mm_andnot_si128(clear, v));
        }
        _mm_storeu_si128((__m128i *)(to + i), _mm_packus_epi16(halves[0], halves[1]));
    }
}
#endif

/* `from[x]` over `line[x]`, for x from `x0` to `x1`. */
static void image_row(uint32_t *restrict line, const uint32_t *restrict from, int x0, int x1) {
    int x = x0;
    for (; x + 8 <= x1; x += 8) {
        const int alphas = alphas_of(from + x);
        if (alphas == ALPHAS_OPAQUE) memcpy(line + x, from + x, 8 * sizeof *line);
        else if (alphas == ALPHAS_MIXED) {
#ifdef __SSE2__
            over_eight(line + x, from + x, false);
#else
            for (int j = 0; j < 8; j++) line[x + j] = pixel_over(line[x + j], from[x + j]);
#endif
        }
    }
    for (; x < x1; x++) line[x] = pixel_over(line[x], from[x]);
}

static void run_draw(SDL_Surface *canvas, const Run *run, int x, int y, Clay_Color color);

static void draw_run(SDL_Surface *canvas, TTF_Font *font, const char *text, size_t length, int x, int y, Clay_Color color) {
    if (length > RUN_LONGEST) { /* a long line is seldom the same twice, and would hold its memory */
        run_plainly(canvas, font, text, length, x, y, color);
        return;
    }
    const uint64_t hash = hash_mix(hash_mix(HASH_START, &font, sizeof font), text, length);
    Run *run = &runs[hash % RUN_SLOTS];
    if (!run->made || run->hash != hash || run->font != font || run->length != length || memcmp(run->text, text, length) != 0) {
        run_make(run, font, text, length);
        run->hash = hash;
    }
    run_draw(canvas, run, x, y, color);
}

/* A colour with its alpha worked in, as `cover_draw` wants it; text in one colour works it out once. */
typedef struct Ink {
    uint32_t a, r, g, b, solid;
} Ink;

static Ink ink_of(Clay_Color color) {
    const uint32_t a = (uint32_t)color.a;
    const uint32_t r = (uint32_t)color.r * a / 255, g = (uint32_t)color.g * a / 255, b = (uint32_t)color.b * a / 255;
    return (Ink){a, r, g, b, (a << 24) | (r << 16) | (g << 8) | b};
}

#ifndef __SSE2__
typedef uint16_t U16x8 __attribute__((vector_size(16)));
typedef uint8_t U8x8 __attribute__((vector_size(8)));
typedef uint8_t U8x16 __attribute__((vector_size(16)));

/* `blend_cover` on two pixels, each channel in 16 bits: their ink, their covers and what's under them. */
static inline U16x8 blend_cover_two(U16x8 ink, U16x8 cover, U16x8 dst) {
    U16x8 src = ink * cover;
    src = (src + 1 + (src >> 8)) >> 8;
    const U16x8 alpha = __builtin_shufflevector(src, src, 3, 3, 3, 3, 7, 7, 7, 7);
    dst *= 255 - alpha;
    return src + ((dst + 1 + (dst >> 8)) >> 8);
}
#endif

/* Pixels `col` to `x1` of a row, in ink, as much as `cover` says. */
static inline void cover_row(uint32_t *restrict line, const uint8_t *restrict cover, int col, int x1, Ink ink) {
    const uint32_t a = ink.a, r = ink.r, g = ink.g, b = ink.b, solid = ink.solid;
#ifdef __SSE2__
    /* `blend_cover` on four pixels at once, each channel in 16 bits, which is enough for its sums. The numbers are the same, so the
       picture is the same whichever path a pixel takes. A stretch with no ink, most of a run's box, is skipped. */
    for (; col + 4 <= x1; col += 4) {
        uint32_t four;
        memcpy(&four, cover + col, 4);
        if (four == 0) continue;
        const __m128i zero = _mm_setzero_si128(), one = _mm_set1_epi16(1), full = _mm_set1_epi16(255);
        const __m128i ink = _mm_unpacklo_epi8(_mm_cvtsi32_si128((int)solid), zero); /* b, g, r, a */
        const __m128i ink2 = _mm_unpacklo_epi64(ink, ink);
        const __m128i covers = _mm_unpacklo_epi8(_mm_cvtsi32_si128((int)four), zero); /* c0, c1, c2, c3 */
        __m128i dst = _mm_loadu_si128((const __m128i *)(line + col));
        __m128i halves[2];
        for (int half = 0; half < 2; half++) {
            /* Two pixels: each one's cover in its four channels. */
            const __m128i pair = _mm_unpacklo_epi16(covers, covers);
            const __m128i c = half == 0 ? _mm_unpacklo_epi32(pair, pair) : _mm_unpackhi_epi32(pair, pair);
            __m128i src = _mm_mullo_epi16(ink2, c);
            src = _mm_srli_epi16(_mm_add_epi16(_mm_add_epi16(src, one), _mm_srli_epi16(src, 8)), 8);
            const __m128i alpha = _mm_shufflehi_epi16(_mm_shufflelo_epi16(src, 0xFF), 0xFF);
            const __m128i keep = _mm_sub_epi16(full, alpha);
            __m128i d = half == 0 ? _mm_unpacklo_epi8(dst, zero) : _mm_unpackhi_epi8(dst, zero);
            d = _mm_mullo_epi16(d, keep);
            d = _mm_srli_epi16(_mm_add_epi16(_mm_add_epi16(d, one), _mm_srli_epi16(d, 8)), 8);
            halves[half] = _mm_add_epi16(src, d);
        }
        _mm_storeu_si128((__m128i *)(line + col), _mm_packus_epi16(halves[0], halves[1]));
    }
#else
    /* The same four at a time in the compiler's vectors, which are NEON on ARM64. */
    U8x8 ink8;
    const uint32_t two[2] = {solid, solid};
    memcpy(&ink8, two, sizeof ink8);
    const U16x8 ink2 = __builtin_convertvector(ink8, U16x8);
    for (; col + 4 <= x1; col += 4) {
        uint32_t four;
        memcpy(&four, cover + col, 4);
        if (four == 0) continue;
        U8x16 dst;
        memcpy(&dst, line + col, sizeof dst);
        const uint8_t *c = cover + col;
        const U8x8 c01 = {c[0], c[0], c[0], c[0], c[1], c[1], c[1], c[1]}, c23 = {c[2], c[2], c[2], c[2], c[3], c[3], c[3], c[3]};
        const U16x8 lo = blend_cover_two(ink2, __builtin_convertvector(c01, U16x8), __builtin_convertvector(__builtin_shufflevector(dst, dst, 0, 1, 2, 3, 4, 5, 6, 7), U16x8));
        const U16x8 hi = blend_cover_two(ink2, __builtin_convertvector(c23, U16x8), __builtin_convertvector(__builtin_shufflevector(dst, dst, 8, 9, 10, 11, 12, 13, 14, 15), U16x8));
        const U8x8 lo8 = __builtin_convertvector(lo, U8x8), hi8 = __builtin_convertvector(hi, U8x8);
        const U8x16 out = __builtin_shufflevector(lo8, hi8, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15);
        memcpy(line + col, &out, sizeof out);
    }
#endif
    for (; col < x1; col++) {
        const uint32_t c = cover[col];
        if (c) line[col] = c == 255 && a == 255 ? solid : blend_cover(line[col], a, r, g, b, c);
    }
}

/* What covers a box w by h whose top left is at left, top, a row after a row, drawn in ink inside clip. */
static inline void cover_draw(SDL_Surface *canvas, const SDL_Rect *clip, const uint8_t *covers, int left, int top, int w, int h, Ink ink) {
    const int x0 = left > clip->x ? left : clip->x, x1 = left + w < clip->x + clip->w ? left + w : clip->x + clip->w;
    const int y0 = top > clip->y ? top : clip->y, y1 = top + h < clip->y + clip->h ? top + h : clip->y + clip->h;
    for (int row = y0; row < y1; row++) {
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)row * (size_t)canvas->pitch);
        cover_row(line, covers + (size_t)(row - top) * (size_t)w - left, x0, x1, ink);
    }
}

static void run_draw(SDL_Surface *canvas, const Run *run, int x, int y, Clay_Color color) {
    if (run->coloured) {
        run_plainly(canvas, run->font, run->text, run->length, x, y, color);
        return;
    }
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    cover_draw(canvas, &clip, run->cover, x + run->x, y + run->y, run->w, run->h, ink_of(color));
}

/*
 * Where text sits, the same for every font and size. Clay centres a font's own box in the line, but the eye goes by its capitals, whose middle
 * is up to a pixel lower than that box's, depending on the font. So the capitals are centred instead. The line's middle is rounded first, then
 * half the cap height rounded down, so cap heights of 8 and 9 end on the same row wherever they fall on the pixels.
 * `above` is from `alignY: .Baseline`: that many pixels from the top of the line to a baseline shared with the rest of the row.
 */
static int text_top(TTF_Font *font, const Clay_TextRenderData *t, Clay_BoundingBox b, int above) {
    const float height = (float)TTF_GetFontHeight(font), line = t->lineHeight ? (float)t->lineHeight * scale_now() : height;
    if (above) return (int)lround(b.y + (height - line) / 2.0f) + above - TTF_GetFontAscent(font);
    return (int)lround(b.y + height / 2.0f) + G.caps[font_face(t->fontId)][font_pixels(t->fontId)] / 2 - TTF_GetFontAscent(font);
}

static bool mask_start(int x0, int y0, int x1, int y1, const SDL_Rect *clip);
static void mask_segment(float ax, float ay, float bx, float by, float w);
static void mask_draw(SDL_Surface *canvas, Clay_Color color);

/* Δ at x, in the line whose top is y: its foot on the baseline, its top at the capitals', its lines a stem thick. */
static void draw_delta(SDL_Surface *canvas, int64_t id, TTF_Font *font, int x, int y, Clay_Color color) {
    const float pixels = (float)font_pixels(id), w = (float)delta_width(font);
    const float base = (float)(y + TTF_GetFontAscent(font)), cap = (float)G.caps[font_face(id)][font_pixels(id)];
    const float stroke = fmaxf(1.0f, pixels * (font_face(id) % 2 ? 0.1f : 0.085f)), half = stroke / 2;
    const float left = (float)x + w * 0.07f + half, right = (float)x + w * 0.93f - half, top = base - cap + half, foot = base - half;
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    if (!mask_start(x - 1, (int)floorf(base - cap) - 1, x + (int)ceilf(w) + 1, (int)ceilf(base) + 1, &clip)) return;
    mask_segment(left, foot, (left + right) / 2, top, stroke);
    mask_segment((left + right) / 2, top, right, foot, stroke);
    mask_segment(left, foot, right, foot, stroke);
    mask_draw(canvas, color);
}

/* A stretch of one line's text from x, in the line whose top is y. */
static void draw_stretch(SDL_Surface *canvas, int64_t id, TTF_Font *font, const char *text, size_t length, int x, int y, Clay_Color color) {
    if (length == 0) return;
    const int tracking = to_pixels(font_tracking(id));
    const char *delta = tracking == 0 ? memmem(text, length, "\xCE\x94", 2) : NULL;
    if (delta) {
        const size_t before = (size_t)(delta - text);
        const int at = x + run_width(id, text, before);
        draw_stretch(canvas, id, font, text, before, x, y, color);
        draw_delta(canvas, id, font, at, y, color);
        draw_stretch(canvas, id, font, delta + 2, length - before - 2, at + delta_width(font), y, color);
        return;
    }
    if (tracking != 0) {
        int at = x;
        for (size_t i = 0; i < length;) {
            const size_t n = rune_length(text + i, length - i);
            int one = 0;
            if (is_delta(text + i, n)) {
                one = delta_width(font);
                draw_delta(canvas, id, font, at, y, color);
            } else {
                TTF_GetStringSize(font, text + i, n, &one, NULL);
                draw_run(canvas, font, text + i, n, at, y, color);
            }
            at += one + tracking;
            i += n;
        }
    } else if (G.pictures) {
        int at = x;
        for (size_t i = 0; i < length;) {
            Uint32 picture;
            const size_t n = next_stretch(font, text + i, length - i, &picture);
            int one = 0;
            if (picture) {
                one = picture_width(font);
                SDL_Surface *image = TTF_GetGlyphImage(G.pictures, picture, NULL);
                SDL_Rect to = {at, y, one, TTF_GetFontHeight(font)};
                if (image) {
                    SDL_BlitSurfaceScaled(image, NULL, canvas, &to, SDL_SCALEMODE_LINEAR);
                    SDL_DestroySurface(image);
                }
            } else {
                TTF_GetStringSize(font, text + i, n, &one, NULL);
                draw_run(canvas, font, text + i, n, at, y, color);
            }
            at += one;
            i += n;
        }
    } else {
        draw_run(canvas, font, text, length, x, y, color);
    }
}

static void draw_text(SDL_Surface *canvas, const Clay_TextRenderData *t, Clay_BoundingBox b, int above) {
    const char *text = t->stringContents.chars;
    const size_t length = (size_t)t->stringContents.length;
    if (length == 0) return;
    /* Gooey's fonts are never 0: this is Clay saying there are too many boxes, in a text command of its own, which replaces the whole layout. */
    if (t->fontId == 0) {
        static bool told;
        if (!told) fprintf(stderr, "gooey: a surface has more than %d boxes and pieces of text, so it's blank\n", MAX_BOXES);
        told = true;
        return;
    }
    TTF_Font *font = font_open(t->fontId);
    draw_stretch(canvas, t->fontId, font, text, length, (int)lround(b.x), text_top(font, t, b, above), t->textColor);
}

/*
 * A box a program draws in itself, at positions it works out, for what would be thousands of boxes: a screenful of code. However much goes in it, it's one
 * box to Clay, and `Paint` only has to be told what's visible. Text goes on a grid of whole pixels, so a program can say where any column is.
 */
enum { PAINT_PLAIN, PAINT_LINES, PAINT_TRIANGLES, PAINT_KEPT, PAINT_PIXELS };

/* A picture a program works out itself. `gen` is what the frame's hash sees, so a picture that hasn't changed isn't drawn again and a big one isn't hashed. It's read when the frame is drawn, so one let go of in the frame it was painted lasts until then. */
struct GooeyPixels {
    int w, h;
    bool changed;
    uint64_t gen, painted;
    uint32_t *cells;
    struct GooeyPixels *next_dropped;
};

static GooeyPixels *pixels_dropped;

static void pixels_sweep(void) {
    while (pixels_dropped) {
        GooeyPixels *p = pixels_dropped;
        pixels_dropped = p->next_dropped;
        free(p->cells);
        free(p);
    }
}

typedef struct PaintOp {
    struct PaintOp *next;
    float x, y, w, h, radius; /* for lines and triangles, where their points are, worked out when they end */
    Clay_Color color;
    const struct Image *image; /* fitted into the box, if it isn't NULL */
    const char *text; /* NULL for a rectangle or an image */
    int64_t font;
    int line_height;
    int kind;
    float u0, v0, u1, v1; /* the part of an image that fills the box, when `part` is set */
    bool part, inked;     /* inked: drawn in `color`, each pixel as much of it as the image is dark there */
    bool grey;            /* an image in shades of grey, fainter */
    size_t first, count;  /* lines' and triangles' points, in `G.path_points` */
    uint64_t hash;        /* of those points */
    struct PaintOp *kept_first, *kept_last; /* a kept picture's ops, which are only there when it has to be drawn */
    int64_t key;          /* and its key */
    uint64_t gen;         /* and which picture of that key it was when declared */
    bool waiting;         /* and an image in it is still being read, so it isn't kept */
    const GooeyPixels *pixels; /* a picture, whose size in pixels is `w` and `h` */
} PaintOp;

typedef struct Paint {
    PaintOp *first, *last;
    const Look *look;
} Paint;

int64_t gooey_rune_columns(int64_t rune) {
    if ((rune >= 0x300 && rune <= 0x36F) || (rune >= 0x200B && rune <= 0x200F) || (rune >= 0xFE00 && rune <= 0xFE0F)) return 0;
    if ((rune >= 0x1100 && rune <= 0x115F) || (rune >= 0x2E80 && rune <= 0xA4CF) || (rune >= 0xAC00 && rune <= 0xD7A3) || (rune >= 0xF900 && rune <= 0xFAFF) || (rune >= 0xFE30 && rune <= 0xFE6F) || (rune >= 0xFF00 && rune <= 0xFF60) || (rune >= 0xFFE0 && rune <= 0xFFE6) || (rune >= 0x1F300 && rune <= 0x1FAFF) || (rune >= 0x20000 && rune <= 0x3FFFD)) return 2;
    return 1;
}

/* Adds a character to the atlas for its font and size. It's found by position, not by a hash that a table's thousands of runs share. */
static void glyph_make(GlyphAtlas *atlas, TTF_Font *font, char c) {
    Run run = {0};
    run_make(&run, font, &c, 1);
    const int i = (unsigned char)c;
    if (run.coloured) {
        atlas->made[i] = GLYPH_COLOURED;
        free(run.text);
        return;
    }
    const size_t size = (size_t)run.w * (size_t)run.h;
    if (!atlas->cover || atlas->used + size > atlas->room) {
        do atlas->room = atlas->room ? atlas->room * 2 : 4096; /* never none, as a first glyph that covers nothing would ask for */
        while (atlas->used + size > atlas->room);
        atlas->cover = must_alloc(realloc(atlas->cover, atlas->room));
    }
    memcpy(atlas->cover + atlas->used, run.cover, size);
    atlas->glyph[i] = (Glyph){(int16_t)run.x, (int16_t)run.y, (uint16_t)run.w, (uint16_t)run.h, (uint32_t)atlas->used};
    atlas->used += size;
    atlas->made[i] = GLYPH_COVER;
    free(run.text);
}

static void draw_mono(SDL_Surface *canvas, const PaintOp *op, Clay_BoundingBox box) {
    const float scale = scale_now();
    TTF_Font *font = font_open(op->font);
    const int face = font_face(op->font), pixels = font_pixels(op->font);
    const int cell = G.cells[face][pixels];
    const int y = (int)lroundf(box.y + op->y * scale + (float)to_pixels(op->line_height) / 2.0f) + G.caps[face][pixels] / 2 - TTF_GetFontAscent(font);
    int x = (int)lroundf(box.x + op->x * scale);
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    GlyphAtlas *atlas = G.glyphs[face][pixels];
    if (!atlas) atlas = G.glyphs[face][pixels] = must_alloc(calloc(1, sizeof *atlas));
    const Ink ink = ink_of(op->color);
    for (const char *at = op->text; *at;) {
        const unsigned char first = (unsigned char)*at;
        if (first < 0x80) {
            if (first > ' ' && first != 0x7F && x + cell > clip.x && x < clip.x + clip.w) {
                if (atlas->made[first] == GLYPH_NOT_MADE) glyph_make(atlas, font, *at);
                if (atlas->made[first] == GLYPH_COVER) {
                    const Glyph *g = &atlas->glyph[first];
                    cover_draw(canvas, &clip, atlas->cover + g->at, x + g->x, y + g->y, g->w, g->h, ink);
                } else {
                    run_plainly(canvas, font, at, 1, x, y, op->color);
                }
            }
            x += cell;
            at++;
            continue;
        }
        /* A character and whatever goes on top of it, which is rare enough in code not to keep. */
        size_t left = strlen(at);
        const char *end = at;
        const int64_t columns = gooey_rune_columns(SDL_StepUTF8(&end, &left));
        for (const char *next = end; left > 0; end = next) {
            size_t rest = left;
            if (gooey_rune_columns(SDL_StepUTF8(&next, &rest)) != 0) break;
            left = rest;
        }
        const size_t bytes = (size_t)(end - at);
        Uint32 picture = 0;
        if (G.pictures) next_stretch(font, at, bytes, &picture);
        if (picture) {
            SDL_Surface *image = TTF_GetGlyphImage(G.pictures, picture, NULL);
            SDL_Rect to = {x, y, cell * 2, TTF_GetFontHeight(font)};
            if (image) {
                SDL_BlitSurfaceScaled(image, NULL, canvas, &to, SDL_SCALEMODE_LINEAR);
                SDL_DestroySurface(image);
            }
        } else {
            draw_run(canvas, font, at, bytes, x, y, op->color);
        }
        x += cell * (int)columns;
        at = end;
    }
}

/* Which rows of pixels this can touch: a kept picture's are all its paint's, which is `box_h` tall. */
static void op_rows(const PaintOp *op, float box_y, float box_h, float scale, int *top, int *bottom) {
    const float y = box_y + op->y * scale;
    if (op->kind == PAINT_KEPT) {
        *top = (int)floorf(box_y);
        *bottom = (int)ceilf(box_y + box_h);
    } else if (op->kind == PAINT_PIXELS) {
        *top = (int)floorf(y);
        *bottom = *top + (int)op->h + 1;
    } else if (op->kind == PAINT_LINES || op->kind == PAINT_TRIANGLES) {
        const float pad = op->radius * scale + 2;
        *top = (int)floorf(y - pad);
        *bottom = (int)ceilf(y + op->h * scale + pad);
    } else if (op->text) {
        const float reach = (float)font_pixels(op->font);
        *top = (int)floorf(y - reach);
        *bottom = (int)ceilf(y + (float)to_pixels(op->line_height) + reach);
    } else {
        *top = (int)floorf(y);
        *bottom = (int)ceilf(y + op->h * scale);
    }
}

/*
 * A PNG or an SVG, read the first time its path is asked for and kept until the program ends or `gooey_image_forget` lets it go. One thread reads them in the order asked, so a big one can't hold up
 * a frame, and a frame comes when each is ready. Each is kept premultiplied, with halvings down to 32 pixels, so drawing one at any size only ever shrinks by at most
 * two, and each size it's drawn at is kept too. A file that can't be read is remembered as such, so it isn't tried again. Only regular files are opened, so a FIFO
 * can't hang anything, and one that's too big or claims too many pixels isn't decoded at all.
 */
#define IMAGE_MAX_BYTES (16 << 20)
#define IMAGE_MAX_SIDE 4096
/* An SVG is drawn this many pixels across its longer side, and shrunk from there like a PNG, so it's sharp up to 128 points at 2x. Parsing one is slower
 * than decoding a PNG of the same size, so it can't be as big. */
#define IMAGE_SVG_PIXELS 256
#define IMAGE_SVG_MAX_BYTES (1 << 20)
#define IMAGE_LEVELS 8

enum { IMAGE_LOADING, IMAGE_READY, IMAGE_UNREADABLE };

typedef struct Sized {
    struct Sized *next;
    int w, h;
    bool grey; /* in shades of grey, at three quarters of its opacity, as a tray shows an app that isn't asking for anything */
    uint32_t pixels[];
} Sized;

typedef struct Level {
    int w, h;
    uint32_t *pixels;
} Level;

typedef struct Image {
    struct Image *next;   /* every one asked for, which only the frame loop touches */
    struct Image *queued; /* the reader's queue, under its lock */
    uint64_t hash;
    char *path;
    _Atomic int state;    /* set once by the reader, after `level` */
    bool forgotten;       /* let go at the end of the frame once it's been read; asked for again, it's read again */
    int levels;
    Level level[IMAGE_LEVELS]; /* the image, then each half of the one before */
    uint8_t *ink[IMAGE_LEVELS]; /* each of those as ink, once it's drawn that way */
    Sized *sized;              /* only the frame loop's */
} Image;

static struct {
    pthread_mutex_t lock;
    pthread_cond_t more;
    Image *first, *last;
    pthread_t thread;
    bool started, stopping;
} images_reader = {.lock = PTHREAD_MUTEX_INITIALIZER, .more = PTHREAD_COND_INITIALIZER};

static uint32_t big_endian(const unsigned char *b) { return (uint32_t)b[0] << 24 | (uint32_t)b[1] << 16 | (uint32_t)b[2] << 8 | (uint32_t)b[3]; }

/* RGBA as nanosvg gives it, or as SDL converted a PNG to, premultiplied and in the canvas's order. */
static uint32_t premultiplied(uint32_t a, uint32_t r, uint32_t g, uint32_t b) { return a << 24 | (r * a / 255) << 16 | (g * a / 255) << 8 | (b * a / 255); }

static uint32_t *png_decode(const unsigned char *bytes, size_t size, int *width, int *height) {
    const uint32_t w = big_endian(bytes + 16), h = big_endian(bytes + 20);
    if (w == 0 || h == 0 || w > IMAGE_MAX_SIDE || h > IMAGE_MAX_SIDE) return NULL;
    SDL_IOStream *io = SDL_IOFromConstMem(bytes, size);
    SDL_Surface *loaded = io ? SDL_LoadPNG_IO(io, true) : NULL;
    SDL_Surface *argb = loaded ? SDL_ConvertSurface(loaded, SDL_PIXELFORMAT_ARGB8888) : NULL;
    if (loaded) SDL_DestroySurface(loaded);
    if (!argb) return NULL;
    uint32_t *pixels = must_alloc(malloc((size_t)argb->w * (size_t)argb->h * sizeof *pixels));
    for (int y = 0; y < argb->h; y++) {
        const uint32_t *row = (const uint32_t *)((const char *)argb->pixels + (size_t)y * (size_t)argb->pitch);
        for (int x = 0; x < argb->w; x++) {
            const uint32_t p = row[x];
            pixels[(size_t)y * (size_t)argb->w + (size_t)x] = premultiplied(p >> 24, (p >> 16) & 255, (p >> 8) & 255, p & 255);
        }
    }
    *width = argb->w;
    *height = argb->h;
    SDL_DestroySurface(argb);
    return pixels;
}

/* `<svg` somewhere near the start, after whatever XML declaration, comments or doctype come first. */
static bool looks_like_svg(const unsigned char *bytes, size_t size) {
    const size_t near = size < 4096 ? size : 4096;
    for (size_t i = 0; i + 4 <= near; i++) {
        if (memcmp(bytes + i, "<svg", 4) == 0) return true;
    }
    return false;
}

/* What nanosvg makes of it, `IMAGE_SVG_PIXELS` across its longer side. One with nothing to draw can't be shown either. */
static uint32_t *svg_draw(const unsigned char *bytes, size_t size, int *width, int *height) {
    char *text = must_alloc(malloc(size + 1)); /* nanosvg wants it ending in a NUL, and writes in it */
    memcpy(text, bytes, size);
    text[size] = 0;
    NSVGimage *svg = nsvgParse(text, "px", 96.0f);
    free(text);
    if (!svg) return NULL;
    if (!svg->shapes || !(svg->width > 0) || !(svg->height > 0)) {
        nsvgDelete(svg);
        return NULL;
    }
    const float scale = (float)IMAGE_SVG_PIXELS / fmaxf(svg->width, svg->height);
    const long w = lroundf(svg->width * scale), h = lroundf(svg->height * scale);
    const int pw = w < 1 ? 1 : (int)w, ph = h < 1 ? 1 : (int)h;
    unsigned char *rgba = must_alloc(malloc((size_t)pw * (size_t)ph * 4));
    NSVGrasterizer *rasterizer = nsvgCreateRasterizer();
    uint32_t *pixels = NULL;
    if (rasterizer) {
        nsvgRasterize(rasterizer, svg, 0, 0, scale, rgba, pw, ph, pw * 4);
        pixels = must_alloc(malloc((size_t)pw * (size_t)ph * sizeof *pixels));
        for (size_t i = 0; i < (size_t)pw * (size_t)ph; i++) pixels[i] = premultiplied(rgba[i * 4 + 3], rgba[i * 4], rgba[i * 4 + 1], rgba[i * 4 + 2]);
        nsvgDeleteRasterizer(rasterizer);
        *width = pw;
        *height = ph;
    }
    free(rgba);
    nsvgDelete(svg);
    return pixels;
}

static uint32_t *image_read(const char *path, int *width, int *height) {
    const int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 24 || st.st_size > IMAGE_MAX_BYTES) {
        close(fd);
        return NULL;
    }
    const size_t size = (size_t)st.st_size;
    unsigned char *bytes = malloc(size);
    size_t got = 0;
    while (bytes && got < size) {
        const ssize_t n = read(fd, bytes + got, size - got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        got += (size_t)n;
    }
    close(fd);
    static const unsigned char SIGNATURE[] = {137, 'P', 'N', 'G', 13, 10, 26, 10};
    uint32_t *pixels = NULL;
    if (!bytes || got != size) {
        /* it changed while it was read, or there wasn't the memory */
    } else if (memcmp(bytes, SIGNATURE, 8) == 0 && memcmp(bytes + 12, "IHDR", 4) == 0) {
        pixels = png_decode(bytes, size, width, height);
    } else if (size <= IMAGE_SVG_MAX_BYTES && looks_like_svg(bytes, size)) {
        pixels = svg_draw(bytes, size, width, height);
    }
    free(bytes);
    return pixels;
}

/* Half of `from` each way, each pixel the average of the four it covers, or of two along a side that's odd at the end. */
static Level image_halved(Level from) {
    Level to = {from.w > 1 ? from.w / 2 : 1, from.h > 1 ? from.h / 2 : 1, NULL};
    to.pixels = must_alloc(malloc((size_t)to.w * (size_t)to.h * sizeof *to.pixels));
    for (int y = 0; y < to.h; y++) {
        for (int x = 0; x < to.w; x++) {
            const int x0 = x * 2 < from.w ? x * 2 : from.w - 1, y0 = y * 2 < from.h ? y * 2 : from.h - 1;
            const int x1 = x0 + 1 < from.w ? x0 + 1 : x0, y1 = y0 + 1 < from.h ? y0 + 1 : y0;
            const uint32_t a = from.pixels[(size_t)y0 * (size_t)from.w + (size_t)x0], b = from.pixels[(size_t)y0 * (size_t)from.w + (size_t)x1];
            const uint32_t c = from.pixels[(size_t)y1 * (size_t)from.w + (size_t)x0], d = from.pixels[(size_t)y1 * (size_t)from.w + (size_t)x1];
            uint32_t pixel = 0;
            for (int k = 0; k < 32; k += 8) pixel |= ((((a >> k) & 255) + ((b >> k) & 255) + ((c >> k) & 255) + ((d >> k) & 255) + 2) / 4) << k;
            to.pixels[(size_t)y * (size_t)to.w + (size_t)x] = pixel;
        }
    }
    return to;
}

static void image_load(Image *image) {
    Level full = {0};
    full.pixels = image_read(image->path, &full.w, &full.h);
    if (full.pixels) {
        image->level[0] = full;
        image->levels = 1;
        while (image->levels < IMAGE_LEVELS && image->level[image->levels - 1].w >= 64 && image->level[image->levels - 1].h >= 64) {
            image->level[image->levels] = image_halved(image->level[image->levels - 1]);
            image->levels++;
        }
    }
    atomic_store_explicit(&image->state, full.pixels ? IMAGE_READY : IMAGE_UNREADABLE, memory_order_release);
}

static void *images_thread(void *arg) {
    (void)arg;
    pthread_mutex_lock(&images_reader.lock);
    for (;;) {
        while (!images_reader.first && !images_reader.stopping) pthread_cond_wait(&images_reader.more, &images_reader.lock);
        if (images_reader.stopping) break;
        Image *image = images_reader.first;
        images_reader.first = image->queued;
        if (!images_reader.first) images_reader.last = NULL;
        pthread_mutex_unlock(&images_reader.lock);
        image_load(image);
        atomic_fetch_sub(&images_pending, 1);
        frame_loop_wake();
        pthread_mutex_lock(&images_reader.lock);
    }
    pthread_mutex_unlock(&images_reader.lock);
    /* SDL keeps its error message per thread, and a thread SDL didn't start must free that itself. */
    SDL_CleanupTLS();
    return NULL;
}

static Image *image_of(const char *path) {
    const uint64_t hash = text_hash(path);
    for (Image *p = G.images; p; p = p->next) {
        if (!p->forgotten && p->hash == hash && strcmp(p->path, path) == 0) return p;
    }
    Image *p = must_alloc(calloc(1, sizeof *p));
    p->hash = hash;
    p->path = must_alloc(strdup(path));
    atomic_init(&p->state, IMAGE_LOADING);
    p->next = G.images;
    G.images = p;
    pthread_mutex_lock(&images_reader.lock);
    if (!images_reader.started) images_reader.started = pthread_create(&images_reader.thread, NULL, images_thread, NULL) == 0;
    const bool queued = images_reader.started;
    if (queued) {
        atomic_fetch_add(&images_pending, 1);
        if (images_reader.last) images_reader.last->queued = p;
        else images_reader.first = p;
        images_reader.last = p;
        pthread_cond_signal(&images_reader.more);
    }
    pthread_mutex_unlock(&images_reader.lock);
    /* With no thread to read it, it's read here and now. */
    if (!queued) image_load(p);
    return p;
}

static void images_free(void) {
    pthread_mutex_lock(&images_reader.lock);
    images_reader.stopping = true;
    pthread_cond_signal(&images_reader.more);
    const bool started = images_reader.started;
    pthread_mutex_unlock(&images_reader.lock);
    if (started) pthread_join(images_reader.thread, NULL);
    images_reader.started = images_reader.stopping = false;
    images_reader.first = images_reader.last = NULL;
    atomic_store(&images_pending, 0);
    for (Image *next; G.images; G.images = next) {
        next = G.images->next;
        for (Sized *s_next; G.images->sized; G.images->sized = s_next) {
            s_next = G.images->sized->next;
            free(G.images->sized);
        }
        for (int i = 0; i < G.images->levels; i++) {
            free(G.images->level[i].pixels);
            free(G.images->ink[i]);
        }
        free(G.images->path);
        free(G.images);
    }
}

/*
 * Which source pixels make up each of `dst` along one side of `src`, and how much of each: what a box as wide as one output pixel covers, or as one
 * source pixel when growing, which comes to straight-line blending between neighbours. Past the edges, the edge pixel carries on.
 */
typedef struct Taps {
    int *first, *count;
    float *weights; /* `stride` for each output pixel */
    int stride;
} Taps;

static Taps taps_of(int src, int dst) {
    const float f = (float)src / (float)dst, width = f > 1 ? f : 1;
    Taps t = {.stride = (int)ceilf(width) + 2};
    t.first = must_alloc(malloc((size_t)dst * sizeof *t.first));
    t.count = must_alloc(malloc((size_t)dst * sizeof *t.count));
    t.weights = must_alloc(calloc((size_t)dst * (size_t)t.stride, sizeof *t.weights));
    for (int d = 0; d < dst; d++) {
        const float centre = ((float)d + 0.5f) * f, lo = centre - width / 2, hi = centre + width / 2;
        const int i0 = (int)floorf(lo), i1 = (int)ceilf(hi);
        float total = 0;
        int n = 0;
        for (int i = i0; i < i1 && n < t.stride; i++, n++) {
            const float overlap = fminf(hi, (float)i + 1) - fmaxf(lo, (float)i);
            t.weights[(size_t)d * (size_t)t.stride + (size_t)n] = overlap > 0 ? overlap : 0;
            total += overlap > 0 ? overlap : 0;
        }
        for (int k = 0; k < n; k++) t.weights[(size_t)d * (size_t)t.stride + (size_t)k] /= total;
        t.first[d] = i0;
        t.count[d] = n;
    }
    return t;
}

static void taps_free(Taps t) {
    free(t.first);
    free(t.count);
    free(t.weights);
}

static int clamped(int i, int n) { return i < 0 ? 0 : i >= n ? n - 1 : i; }

/* At `w` by `h` pixels, from the smallest half that's at least that big, across and then down, so it costs about a read for each pixel of that. */
static const Sized *image_sized(Image *p, int w, int h, bool grey) {
    for (const Sized *s = p->sized; s; s = s->next) {
        if (s->w == w && s->h == h && s->grey == grey) return s;
    }
    Sized *s = must_alloc(malloc(sizeof *s + (size_t)w * (size_t)h * sizeof(uint32_t)));
    s->w = w;
    s->h = h;
    s->grey = grey;
    Level level = p->level[0];
    for (int i = 1; i < p->levels && p->level[i].w >= w && p->level[i].h >= h; i++) level = p->level[i];
    const Taps across = taps_of(level.w, w), down = taps_of(level.h, h);
    float *rows = must_alloc(malloc((size_t)level.h * (size_t)w * 4 * sizeof *rows));
    for (int y = 0; y < level.h; y++) {
        const uint32_t *from = level.pixels + (size_t)y * (size_t)level.w;
        for (int x = 0; x < w; x++) {
            float sum[4] = {0};
            for (int k = 0; k < across.count[x]; k++) {
                const uint32_t pixel = from[clamped(across.first[x] + k, level.w)];
                const float weight = across.weights[(size_t)x * (size_t)across.stride + (size_t)k];
                for (int c = 0; c < 4; c++) sum[c] += (float)((pixel >> (c * 8)) & 255) * weight;
            }
            memcpy(rows + ((size_t)y * (size_t)w + (size_t)x) * 4, sum, sizeof sum);
        }
    }
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            float sum[4] = {0};
            for (int k = 0; k < down.count[y]; k++) {
                const float *from = rows + ((size_t)clamped(down.first[y] + k, level.h) * (size_t)w + (size_t)x) * 4;
                const float weight = down.weights[(size_t)y * (size_t)down.stride + (size_t)k];
                for (int c = 0; c < 4; c++) sum[c] += from[c] * weight;
            }
            uint32_t pixel = 0;
            for (int c = 0; c < 4; c++) {
                const long v = lroundf(sum[c]);
                pixel |= (uint32_t)(v < 0 ? 0 : v > 255 ? 255 : v) << (c * 8);
            }
            s->pixels[(size_t)y * (size_t)w + (size_t)x] = pixel;
        }
    }
    free(rows);
    taps_free(across);
    taps_free(down);
    /* Grey is each pixel's Rec. 709 luma, as for ink, which premultiplied is at most its alpha; then the whole is taken at three quarters.
       Worked out once per size, like the rest. */
    for (size_t i = 0; grey && i < (size_t)w * (size_t)h; i++) {
        const uint32_t pixel = s->pixels[i];
        const uint32_t luma = (54 * ((pixel >> 16) & 255) + 183 * ((pixel >> 8) & 255) + 19 * (pixel & 255)) / 256 * 3 / 4, a = (pixel >> 24) * 3 / 4;
        s->pixels[i] = a << 24 | luma << 16 | luma << 8 | luma;
    }
    s->next = p->sized;
    p->sized = s;
    return s;
}

/* As big as fits in the box, keeping its shape, and in the middle of it. */
static void draw_image(SDL_Surface *canvas, const Image *image, Clay_BoundingBox box, bool grey) {
    const Level full = image->level[0];
    const float fit = fminf(box.width / (float)full.w, box.height / (float)full.h);
    const int w = (int)lroundf((float)full.w * fit), h = (int)lroundf((float)full.h * fit);
    if (w <= 0 || h <= 0) return;
    const Sized *sized = image_sized((Image *)image, w, h, grey);
    const int x0 = (int)lroundf(box.x + (box.width - (float)w) / 2.0f), y0 = (int)lroundf(box.y + (box.height - (float)h) / 2.0f);
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    for (int y = y0 < clip.y ? clip.y : y0; y < y0 + h && y < clip.y + clip.h; y++) {
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch);
        const int to = x0 + w < clip.x + clip.w ? x0 + w : clip.x + clip.w;
        image_row(line, sized->pixels + (size_t)(y - y0) * (size_t)w - x0, x0 < clip.x ? clip.x : x0, to);
    }
}

/*
 * Lines and triangles are drawn into a mask of how much of each pixel they cover (the most of any of their pieces), and the mask is then
 * laid over the canvas once in their colour. So where two segments of a line meet, or two triangles share an edge, nothing is covered
 * twice, which a see-through colour would show. `Masked` is the box of pixels drawn in, with each row's first and last pixel.
 */
static struct {
    uint8_t *cover;
    int *row_lo, *row_hi;
    size_t room;
    int rows_room;
    int x0, y0, w, h; /* the pixels this one covers, clipped */
} Masked;

static bool mask_start(int x0, int y0, int x1, int y1, const SDL_Rect *clip) {
    if (x0 < clip->x) x0 = clip->x;
    if (y0 < clip->y) y0 = clip->y;
    if (x1 > clip->x + clip->w) x1 = clip->x + clip->w;
    if (y1 > clip->y + clip->h) y1 = clip->y + clip->h;
    if (x1 <= x0 || y1 <= y0) return false;
    Masked.x0 = x0;
    Masked.y0 = y0;
    Masked.w = x1 - x0;
    Masked.h = y1 - y0;
    const size_t size = (size_t)Masked.w * (size_t)Masked.h;
    if (size > Masked.room) {
        free(Masked.cover);
        Masked.cover = must_alloc(malloc(size));
        Masked.room = size;
    }
    if (Masked.h > Masked.rows_room) {
        free(Masked.row_lo);
        free(Masked.row_hi);
        Masked.row_lo = must_alloc(malloc((size_t)Masked.h * sizeof(int)));
        Masked.row_hi = must_alloc(malloc((size_t)Masked.h * sizeof(int)));
        Masked.rows_room = Masked.h;
    }
    for (int y = 0; y < Masked.h; y++) {
        Masked.row_lo[y] = Masked.w;
        Masked.row_hi[y] = -1;
    }
    return true;
}

static void paint_buffers_free(void) {
    free(Masked.cover);
    free(Masked.row_lo);
    free(Masked.row_hi);
    Masked.cover = NULL;
    Masked.row_lo = Masked.row_hi = NULL;
    Masked.room = 0;
    Masked.rows_room = 0;
    free(G.path_points);
    G.path_points = NULL;
    G.path_length = G.path_room = 0;
}

static inline void mask_put(int x, int y, uint32_t cover) {
    x -= Masked.x0;
    y -= Masked.y0;
    if (x < 0 || y < 0 || x >= Masked.w || y >= Masked.h || cover == 0) return;
    uint8_t *at = &Masked.cover[(size_t)y * (size_t)Masked.w + (size_t)x];
    if (Masked.row_lo[y] > Masked.row_hi[y]) {
        Masked.row_lo[y] = Masked.row_hi[y] = x;
        memset(at, 0, 1);
    }
    /* A row's pixels between its first and last are cleared as they're taken in, so the mask never needs clearing whole. */
    while (x < Masked.row_lo[y]) {
        Masked.row_lo[y]--;
        Masked.cover[(size_t)y * (size_t)Masked.w + (size_t)Masked.row_lo[y]] = 0;
    }
    while (x > Masked.row_hi[y]) {
        Masked.row_hi[y]++;
        Masked.cover[(size_t)y * (size_t)Masked.w + (size_t)Masked.row_hi[y]] = 0;
    }
    if (cover > *at) *at = (uint8_t)cover;
}

/* The mask laid over the canvas in `color`. */
static void mask_draw(SDL_Surface *canvas, Clay_Color color) {
    const Ink ink = ink_of(color); /* text's, whose numbers are `blend`'s */
    for (int y = 0; y < Masked.h; y++) {
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)(y + Masked.y0) * (size_t)canvas->pitch) + Masked.x0;
        cover_row(line, Masked.cover + (size_t)y * (size_t)Masked.w, Masked.row_lo[y], Masked.row_hi[y] + 1, ink);
    }
}

/* A segment `w` pixels wide with round ends, its coverage of each pixel from how far the pixel's middle is from it. */
static void mask_segment(float ax, float ay, float bx, float by, float w) {
    const float half = w / 2, reach = half + 0.5f;
    const float dx = bx - ax, dy = by - ay, length2 = dx * dx + dy * dy;
    /* Thinner than a pixel, it's a pixel wide and as faint as it's thin. */
    const float thin = half < 0.5f ? w : 1.0f, edge = half < 0.5f ? 0.5f : half;
    const bool steep = fabsf(dy) > fabsf(dx);
    const float lo = steep ? fminf(ay, by) : fminf(ax, bx), hi = steep ? fmaxf(ay, by) : fmaxf(ax, bx);
    const float slope = steep ? (dy != 0 ? dx / dy : 0) : (dx != 0 ? dy / dx : 0);
    const float across = reach * sqrtf(1 + slope * slope) + 1; /* how far from the line's middle a pixel can be covered, across the run */
    /* Only what's in the mask: a map zoomed in has lines that run a million pixels past it. */
    const float first = fmaxf(lo - reach, (float)(steep ? Masked.y0 : Masked.x0) - 1), last = fminf(hi + reach, (float)(steep ? Masked.y0 + Masked.h : Masked.x0 + Masked.w) + 1);
    const int minor_lo = (steep ? Masked.x0 : Masked.y0) - 1, minor_hi = (steep ? Masked.x0 + Masked.w : Masked.y0 + Masked.h) + 1;
    if (!(first <= last)) return;
    for (int major = (int)floorf(first); major <= (int)ceilf(last); major++) {
        const float m = (float)major + 0.5f;
        const float start = steep ? ay : ax, start_minor = steep ? ax : ay;
        float t = m - start;
        const float run_lo = lo - start, run_hi = hi - start;
        if (t < run_lo) t = run_lo;
        if (t > run_hi) t = run_hi;
        const float centre = start_minor + t * slope;
        const float from = fmaxf(centre - across, (float)minor_lo), to = fminf(centre + across, (float)minor_hi);
        if (!(from <= to)) continue;
        for (int minor = (int)floorf(from); minor <= (int)ceilf(to); minor++) {
            const float px = steep ? (float)minor + 0.5f : m, py = steep ? m : (float)minor + 0.5f;
            float u = length2 > 0 ? ((px - ax) * dx + (py - ay) * dy) / length2 : 0;
            u = u < 0 ? 0 : u > 1 ? 1 : u;
            const float ex = px - (ax + u * dx), ey = py - (ay + u * dy);
            const float d = sqrtf(ex * ex + ey * ey);
            float cover = edge + 0.5f - d;
            if (cover <= 0) continue;
            if (cover > 1) cover = 1;
            mask_put(steep ? minor : major, steep ? major : minor, (uint32_t)(cover * thin * 255.0f + 0.5f));
        }
    }
}

/* Lines through the op's points, from the paint's corner at (ox, oy) in pixels, each breaking where a point is NaN, and back to its start
   if the break's y says so. */
static void draw_lines(SDL_Surface *canvas, const PaintOp *op, float ox, float oy, float scale, const SDL_Rect *clip) {
    const float pad = op->radius * scale + 2;
    if (!mask_start((int)floorf(ox + op->x * scale - pad), (int)floorf(oy + op->y * scale - pad), (int)ceilf(ox + (op->x + op->w) * scale + pad), (int)ceilf(oy + (op->y + op->h) * scale + pad), clip)) return;
    const float *p = G.path_points + op->first * 2;
    const float w = op->radius * scale;
    size_t start = 0;
    for (size_t i = 0; i < op->count; i++) {
        if (isnan(p[i * 2])) {
            if (p[i * 2 + 1] != 0 && i - start > 2) mask_segment(ox + p[(i - 1) * 2] * scale, oy + p[(i - 1) * 2 + 1] * scale, ox + p[start * 2] * scale, oy + p[start * 2 + 1] * scale, w);
            start = i + 1;
            continue;
        }
        if (i > start) mask_segment(ox + p[(i - 1) * 2] * scale, oy + p[(i - 1) * 2 + 1] * scale, ox + p[i * 2] * scale, oy + p[i * 2 + 1] * scale, w);
        else if (i + 1 >= op->count || isnan(p[(i + 1) * 2])) mask_segment(ox + p[i * 2] * scale, oy + p[i * 2 + 1] * scale, ox + p[i * 2] * scale, oy + p[i * 2 + 1] * scale, w);
    }
    mask_draw(canvas, op->color);
}

static inline float edge_of(float ax, float ay, float bx, float by, float px, float py) { return (bx - ax) * (py - ay) - (by - ay) * (px - ax); }

/* Triangles, three points each. Every pixel whose middle is in one is covered whole: flat, with no fringe, for a fill under an outline. */
static void draw_triangles(SDL_Surface *canvas, const PaintOp *op, float ox, float oy, float scale, const SDL_Rect *clip) {
    if (!mask_start((int)floorf(ox + op->x * scale), (int)floorf(oy + op->y * scale), (int)ceilf(ox + (op->x + op->w) * scale) + 1, (int)ceilf(oy + (op->y + op->h) * scale) + 1, clip)) return;
    const float *p = G.path_points + op->first * 2;
    for (size_t i = 0; i + 2 < op->count; i += 3) {
        const float ax = ox + p[i * 2] * scale, ay = oy + p[i * 2 + 1] * scale;
        const float bx = ox + p[i * 2 + 2] * scale, by = oy + p[i * 2 + 3] * scale;
        const float cx = ox + p[i * 2 + 4] * scale, cy = oy + p[i * 2 + 5] * scale;
        const float turn = edge_of(ax, ay, bx, by, cx, cy);
        if (turn == 0 || isnan(turn)) continue;
        const int x0 = (int)floorf(fminf(ax, fminf(bx, cx))), x1 = (int)ceilf(fmaxf(ax, fmaxf(bx, cx)));
        const int y0 = (int)floorf(fminf(ay, fminf(by, cy))), y1 = (int)ceilf(fmaxf(ay, fmaxf(by, cy)));
        for (int y = y0 < Masked.y0 ? Masked.y0 : y0; y <= y1 && y < Masked.y0 + Masked.h; y++) {
            for (int x = x0 < Masked.x0 ? Masked.x0 : x0; x <= x1 && x < Masked.x0 + Masked.w; x++) {
                const float px = (float)x + 0.5f, py = (float)y + 0.5f;
                const float e0 = edge_of(ax, ay, bx, by, px, py), e1 = edge_of(bx, by, cx, cy, px, py), e2 = edge_of(cx, cy, ax, ay, px, py);
                if (turn > 0 ? (e0 >= 0 && e1 >= 0 && e2 >= 0) : (e0 <= 0 && e1 <= 0 && e2 <= 0)) mask_put(x, y, 255);
            }
        }
    }
    mask_draw(canvas, op->color);
}

/* An image's level `k` as ink: each pixel how dark it is, by Rec. 709's luma, times how opaque, made the first time it's asked for. */
static const uint8_t *image_ink(Image *image, int k) {
    if (!image->ink[k]) {
        const Level level = image->level[k];
        uint8_t *ink = must_alloc(malloc((size_t)level.w * (size_t)level.h));
        for (size_t i = 0; i < (size_t)level.w * (size_t)level.h; i++) {
            const uint32_t p = level.pixels[i], a = p >> 24;
            const uint32_t luma = (54 * ((p >> 16) & 255) + 183 * ((p >> 8) & 255) + 19 * (p & 255)) / 256; /* premultiplied, so it's at most `a` */
            ink[i] = (uint8_t)(a > luma ? a - luma : 0);
        }
        image->ink[k] = ink;
    }
    return image->ink[k];
}

/* The part u0–u1, v0–v1 of an image stretched over a box of pixels, blended between its four nearest pixels, from the smallest of its halves
   that's at least as big as it's drawn. Inked, it's `color` wherever the image is dark, by how dark. */
static void draw_image_part(SDL_Surface *canvas, const PaintOp *op, Clay_BoundingBox box) {
    Image *image = (Image *)op->image;
    if (box.width <= 0 || box.height <= 0) return;
    int k = 0;
    while (k + 1 < image->levels && (op->u1 - op->u0) * (float)image->level[k + 1].w >= box.width && (op->v1 - op->v0) * (float)image->level[k + 1].h >= box.height) k++;
    const Level level = image->level[k];
    const uint8_t *ink = op->inked ? image_ink(image, k) : NULL;
    const uint32_t a = (uint32_t)op->color.a;
    const uint32_t r = (uint32_t)op->color.r * a / 255, g = (uint32_t)op->color.g * a / 255, b = (uint32_t)op->color.b * a / 255;
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(canvas, &clip);
    const int x0 = (int)lroundf(box.x), y0 = (int)lroundf(box.y), x1 = (int)lroundf(box.x + box.width), y1 = (int)lroundf(box.y + box.height);
    const float sx = (op->u1 - op->u0) * (float)level.w / (float)(x1 - x0), sy = (op->v1 - op->v0) * (float)level.h / (float)(y1 - y0);
    for (int y = y0 < clip.y ? clip.y : y0; y < y1 && y < clip.y + clip.h; y++) {
        uint32_t *line = (uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch);
        const float fy = op->v0 * (float)level.h + ((float)(y - y0) + 0.5f) * sy - 0.5f;
        const int ty = (int)floorf(fy);
        const uint32_t wy = (uint32_t)((fy - (float)ty) * 256.0f);
        const int ra = clamped(ty, level.h), rb = clamped(ty + 1, level.h);
        for (int x = x0 < clip.x ? clip.x : x0; x < x1 && x < clip.x + clip.w; x++) {
            const float fx = op->u0 * (float)level.w + ((float)(x - x0) + 0.5f) * sx - 0.5f;
            const int tx = (int)floorf(fx);
            const uint32_t wx = (uint32_t)((fx - (float)tx) * 256.0f);
            const int ca = clamped(tx, level.w), cb = clamped(tx + 1, level.w);
            const size_t i00 = (size_t)ra * (size_t)level.w + (size_t)ca, i01 = (size_t)ra * (size_t)level.w + (size_t)cb;
            const size_t i10 = (size_t)rb * (size_t)level.w + (size_t)ca, i11 = (size_t)rb * (size_t)level.w + (size_t)cb;
            if (ink) {
                const uint32_t top = ink[i00] * (256 - wx) + ink[i01] * wx, bottom = ink[i10] * (256 - wx) + ink[i11] * wx;
                const uint32_t cover = (top * (256 - wy) + bottom * wy) >> 16;
                if (cover) line[x] = blend(line[x], a, r, g, b, cover);
                continue;
            }
            uint32_t pixel = 0;
            for (int c = 0; c < 32; c += 8) {
                const uint32_t top = ((level.pixels[i00] >> c) & 255) * (256 - wx) + ((level.pixels[i01] >> c) & 255) * wx;
                const uint32_t bottom = ((level.pixels[i10] >> c) & 255) * (256 - wx) + ((level.pixels[i11] >> c) & 255) * wx;
                pixel |= ((top * (256 - wy) + bottom * wy) >> 16) << c;
            }
            const uint32_t pa = pixel >> 24;
            if (pa == 255) line[x] = pixel;
            else if (pa > 0) line[x] = blend(line[x], pa, (pixel >> 16) & 255, (pixel >> 8) & 255, pixel & 255, 255);
        }
    }
}

/*
 * A picture a paint keeps of the ops between `gooey_paint_kept_begin` and its end, over its ground. It's drawn once and copied while its key,
 * its size and the scale stay the same, so a still map costs a copy. One the program didn't declare in a frame is let go at that frame's end.
 */
typedef struct Kept {
    struct Kept *next;
    int64_t key;
    uint64_t gen, frame;
    SDL_Surface *picture; /* NULL until it's drawn */
    float scale;
} Kept;

static Kept *kept_find(Surface *s, int64_t key) {
    for (Kept *k = s->kept; k; k = k->next) {
        if (k->key == key) return k;
    }
    return NULL;
}

static void kept_free(Kept *k) {
    if (k->picture) SDL_DestroySurface(k->picture);
    free(k);
}

static void draw_ops(SDL_Surface *canvas, Clay_BoundingBox box, const PaintOp *first, const SDL_Rect *inside);

/* A kept picture over the whole paint: copied; or drawn first if it has its ops; or, if it hasn't them and what was kept won't do, its
   ground alone, with another frame asked for. */
static void draw_kept(SDL_Surface *canvas, Clay_BoundingBox box, const PaintOp *op, const SDL_Rect *inside) {
    Surface *s = G.current;
    Kept *k = s ? kept_find(s, op->key) : NULL;
    const int x0 = (int)lroundf(box.x), y0 = (int)lroundf(box.y), w = (int)lroundf(box.x + box.width) - x0, h = (int)lroundf(box.y + box.height) - y0;
    if (!k || w <= 0 || h <= 0) return;
    if (k->picture && (k->picture->w != w || k->picture->h != h || k->scale != scale_now())) {
        SDL_DestroySurface(k->picture);
        k->picture = NULL;
    }
    if (!k->picture && op->kept_first) {
        k->picture = SDL_CreateSurface(w, h, SDL_PIXELFORMAT_ARGB8888);
        if (!k->picture) return;
        k->scale = scale_now();
        const SDL_Rect all = {0, 0, w, h};
        SDL_SetSurfaceClipRect(k->picture, &all);
        fill_rect(k->picture, (Clay_BoundingBox){0, 0, (float)w, (float)h}, op->color, (Clay_CornerRadius){0});
        draw_ops(k->picture, (Clay_BoundingBox){box.x - (float)x0, box.y - (float)y0, box.width, box.height}, op->kept_first, &all);
        SDL_SetSurfaceClipRect(canvas, inside);
    }
    if (!k->picture) {
        fill_rect(canvas, box, op->color, (Clay_CornerRadius){0});
        k->gen = ++G.kept_gen;
        G.want_one_more = true;
        return;
    }
    for (int y = inside->y; y < inside->y + inside->h; y++) {
        if (y < y0 || y >= y0 + h) continue;
        const int from = inside->x > x0 ? inside->x : x0, to = inside->x + inside->w < x0 + w ? inside->x + inside->w : x0 + w;
        if (to <= from) continue;
        memcpy((uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch) + from, (const uint32_t *)((const char *)k->picture->pixels + (size_t)(y - y0) * (size_t)k->picture->pitch) + (from - x0), (size_t)(to - from) * 4);
    }
    if (op->waiting) { /* not kept: the frame the image is read in draws it again */
        SDL_DestroySurface(k->picture);
        k->picture = NULL;
        k->gen = ++G.kept_gen;
    }
}

/* One channel of premultiplied over: `src` plus as much of `dst` as `keep` says, out of 255. */
static inline uint32_t over_channel(uint32_t src, uint32_t dst, uint32_t keep) {
    const uint32_t kept = dst * keep + 128;
    return src + ((kept + (kept >> 8)) >> 8);
}

/* A program's pixel over `d`. Opaque, `keep` is 0 and it's `s`; clear, it's left out, as it may not be premultiplied. */
static inline uint32_t cell_over(uint32_t d, uint32_t s) {
    const uint32_t sa = s >> 24, keep = 255 - sa;
    const uint32_t blended = over_channel(sa, d >> 24, keep) << 24 | over_channel((s >> 16) & 255, (d >> 16) & 255, keep) << 16 | over_channel((s >> 8) & 255, (d >> 8) & 255, keep) << 8 | over_channel(s & 255, d & 255, keep);
    return sa ? blended : d;
}

static void cells_row(uint32_t *restrict to, const uint32_t *restrict from, int x0, int x1) {
    int x = x0;
    for (; x + 8 <= x1; x += 8) {
        const int alphas = alphas_of(from + x);
        if (alphas == ALPHAS_OPAQUE) memcpy(to + x, from + x, 8 * sizeof *to);
        else if (alphas == ALPHAS_MIXED) {
#ifdef __SSE2__
            over_eight(to + x, from + x, true);
#else
            for (int j = 0; j < 8; j++) to[x + j] = cell_over(to[x + j], from[x + j]);
#endif
        }
    }
    for (; x < x1; x++) to[x] = cell_over(to[x], from[x]);
}

static void draw_pixels(SDL_Surface *canvas, const PaintOp *op, Clay_BoundingBox box, float scale, const SDL_Rect *inside) {
    const int x0 = (int)lroundf(box.x + op->x * scale), y0 = (int)lroundf(box.y + op->y * scale), w = (int)op->w, h = (int)op->h;
    const int from_y = inside->y > y0 ? inside->y : y0, to_y = inside->y + inside->h < y0 + h ? inside->y + inside->h : y0 + h;
    const int from_x = inside->x > x0 ? inside->x : x0, to_x = inside->x + inside->w < x0 + w ? inside->x + inside->w : x0 + w;
    for (int y = from_y; y < to_y; y++) {
        uint32_t *to = (uint32_t *)((char *)canvas->pixels + (size_t)y * (size_t)canvas->pitch);
        cells_row(to, op->pixels->cells + (size_t)(y - y0) * (size_t)w - x0, from_x, to_x);
    }
}

static void draw_ops(SDL_Surface *canvas, Clay_BoundingBox box, const PaintOp *first, const SDL_Rect *inside) {
    const float scale = scale_now();
    for (const PaintOp *op = first; op; op = op->next) {
        int top, bottom;
        op_rows(op, box.y, box.height, scale, &top, &bottom);
        if (bottom <= inside->y || top >= inside->y + inside->h) continue;
        switch (op->kind) {
        case PAINT_KEPT: draw_kept(canvas, box, op, inside); break;
        case PAINT_PIXELS: draw_pixels(canvas, op, box, scale, inside); break;
        case PAINT_LINES: draw_lines(canvas, op, box.x, box.y, scale, inside); break;
        case PAINT_TRIANGLES: draw_triangles(canvas, op, box.x, box.y, scale, inside); break;
        default:
            if (op->text) draw_mono(canvas, op, box);
            else if (op->image && op->part) draw_image_part(canvas, op, (Clay_BoundingBox){box.x + op->x * scale, box.y + op->y * scale, op->w * scale, op->h * scale});
            else if (op->image) draw_image(canvas, op->image, (Clay_BoundingBox){box.x + op->x * scale, box.y + op->y * scale, op->w * scale, op->h * scale}, op->grey);
            else fill_rect(canvas, (Clay_BoundingBox){box.x + op->x * scale, box.y + op->y * scale, op->w * scale, op->h * scale}, op->color, (Clay_CornerRadius){op->radius * scale, op->radius * scale, op->radius * scale, op->radius * scale});
        }
    }
}

static void draw_paint(SDL_Surface *canvas, Clay_BoundingBox box, const Paint *paint) {
    SDL_Rect outer;
    SDL_GetSurfaceClipRect(canvas, &outer);
    const SDL_Rect mine = {(int)lroundf(box.x), (int)lroundf(box.y), (int)lroundf(box.width), (int)lroundf(box.height)};
    SDL_Rect inside;
    if (!SDL_GetRectIntersection(&outer, &mine, &inside)) return;
    SDL_SetSurfaceClipRect(canvas, &inside);
    draw_ops(canvas, box, paint->first, &inside);
    SDL_SetSurfaceClipRect(canvas, &outer);
}

/* Which rows of pixels a command can touch, as far as a band's concerned. A glyph can stand well out of the box its text has, so text counts for more than its box. */
static void command_rows(const Clay_RenderCommand *c, float scale, int *top, int *bottom) {
    float y0 = c->boundingBox.y * scale, y1 = (c->boundingBox.y + c->boundingBox.height) * scale;
    if (c->commandType == CLAY_RENDER_COMMAND_TYPE_TEXT) {
        const float reach = (float)font_pixels(c->renderData.text.fontId) * 2.0f + (float)(intptr_t)c->userData;
        y0 -= reach;
        y1 += reach;
    }
    if (c->commandType == CLAY_RENDER_COMMAND_TYPE_CUSTOM && !is_icon(c->renderData.custom.customData)) {
        const Look *look = ((const Paint *)c->renderData.custom.customData)->look;
        if (look && look->shadow.a > 0) {
            const float reach = (float)(3 * blur_radius(look->blur * scale)) + 1.0f, down = look->y * scale; /* one more, for how the box and `y` round */
            y0 = fminf(y0, y0 + down - reach);
            y1 = fmaxf(y1, y1 + down + reach);
        }
    }
    *top = (int)floorf(y0);
    *bottom = (int)ceilf(y1);
}

/* Which columns of pixels a command can touch, as `command_rows` says which rows: text and a shadow reach past their boxes sideways too. */
static void command_columns(const Clay_RenderCommand *c, float scale, int *left, int *right) {
    float x0 = c->boundingBox.x * scale, x1 = (c->boundingBox.x + c->boundingBox.width) * scale;
    if (c->commandType == CLAY_RENDER_COMMAND_TYPE_TEXT) {
        const float reach = (float)font_pixels(c->renderData.text.fontId);
        x0 -= reach;
        x1 += reach;
    }
    if (c->commandType == CLAY_RENDER_COMMAND_TYPE_CUSTOM && !is_icon(c->renderData.custom.customData)) {
        const Look *look = ((const Paint *)c->renderData.custom.customData)->look;
        if (look && look->shadow.a > 0) {
            const float reach = (float)(3 * blur_radius(look->blur * scale)) + 1.0f;
            x0 -= reach;
            x1 += reach;
        }
    }
    *left = (int)floorf(x0);
    *right = (int)ceilf(x1);
}

/* Draws all of `limit`, whatever was there. Nothing outside it changes, and what's inside comes out as it would if the whole canvas were drawn. */
static void draw_commands(SDL_Surface *canvas, Clay_RenderCommandArray commands, const SDL_Rect *limit) {
    SDL_SetSurfaceClipRect(canvas, limit);
    const float scale = scale_now();
    /* Cleared first, since what a window doesn't paint is black, unless the first thing drawn is a ground covering all of it, as a window's is. */
    bool covered = false;
    if (commands.length > 0) {
        const Clay_RenderCommand *first = Clay_RenderCommandArray_Get(&commands, 0);
        const Clay_BoundingBox b = first->boundingBox;
        const Clay_CornerRadius r = first->renderData.rectangle.cornerRadius;
        covered = first->commandType == CLAY_RENDER_COMMAND_TYPE_RECTANGLE && first->renderData.rectangle.backgroundColor.a >= 255 && r.topLeft == 0 && r.topRight == 0 && r.bottomRight == 0 && r.bottomLeft == 0 && !first->userData
            && lround(b.x * scale) <= limit->x && lround(b.y * scale) <= limit->y && lround((b.x + b.width) * scale) >= limit->x + limit->w && lround((b.y + b.height) * scale) >= limit->y + limit->h;
    }
    if (!covered) SDL_FillSurfaceRect(canvas, limit, 0);
    /* A clip inside another is cut by it, and when it ends, the one around it holds again. */
    SDL_Rect clips[MAX_DEPTH];
    int clip_depth = 0;
    for (int32_t i = 0; i < commands.length; i++) {
        Clay_RenderCommand *c = Clay_RenderCommandArray_Get(&commands, i);
        if (c->commandType != CLAY_RENDER_COMMAND_TYPE_SCISSOR_START && c->commandType != CLAY_RENDER_COMMAND_TYPE_SCISSOR_END) {
            int top, bottom, left, right;
            command_rows(c, scale, &top, &bottom);
            if (bottom <= limit->y || top >= limit->y + limit->h) continue;
            command_columns(c, scale, &left, &right);
            if (right <= limit->x || left >= limit->x + limit->w) continue;
        }
        Clay_BoundingBox b = {c->boundingBox.x * scale, c->boundingBox.y * scale, c->boundingBox.width * scale, c->boundingBox.height * scale};
        switch (c->commandType) {
        case CLAY_RENDER_COMMAND_TYPE_RECTANGLE: {
            Clay_CornerRadius r = c->renderData.rectangle.cornerRadius;
            /* The colour of the ground it's on, and inside it: those pixels are that colour already. */
            const uint32_t ground = (uint32_t)(uintptr_t)c->userData;
            if (ground) {
                const Clay_ElementData on = Clay_GetElementData((Clay_ElementId){.id = ground});
                const Clay_BoundingBox in = c->boundingBox, of = on.boundingBox;
                if (on.found && in.x >= of.x && in.y >= of.y && in.x + in.width <= of.x + of.width && in.y + in.height <= of.y + of.height) break;
            }
            fill_rect(canvas, b, c->renderData.rectangle.backgroundColor, (Clay_CornerRadius){r.topLeft * scale, r.topRight * scale, r.bottomRight * scale, r.bottomLeft * scale});
        } break;
        case CLAY_RENDER_COMMAND_TYPE_BORDER: {
            Clay_CornerRadius r = c->renderData.border.cornerRadius;
            stroke_rect(canvas, b, c->renderData.border.color, (Clay_CornerRadius){r.topLeft * scale, r.topRight * scale, r.bottomRight * scale, r.bottomLeft * scale}, to_pixels(1)); /* a point wide */
        } break;
        case CLAY_RENDER_COMMAND_TYPE_TEXT:
            draw_text(canvas, &c->renderData.text, b, (int)(intptr_t)c->userData);
            break;
        case CLAY_RENDER_COMMAND_TYPE_CUSTOM:
            if (is_icon(c->renderData.custom.customData)) {
                draw_icon(canvas, b, c->renderData.custom.backgroundColor, c->renderData.custom.customData);
            } else if (((const Paint *)c->renderData.custom.customData)->look) {
                Clay_CornerRadius r = c->renderData.custom.cornerRadius;
                draw_look(canvas, b, ((const Paint *)c->renderData.custom.customData)->look, c->renderData.custom.backgroundColor, (Clay_CornerRadius){r.topLeft * scale, r.topRight * scale, r.bottomRight * scale, r.bottomLeft * scale});
            } else {
                draw_paint(canvas, b, c->renderData.custom.customData);
            }
            break;
        case CLAY_RENDER_COMMAND_TYPE_SCISSOR_START: {
            const SDL_Rect rect = {(int)lround(b.x), (int)lround(b.y), (int)lround(b.width), (int)lround(b.height)};
            SDL_Rect inside = {0};
            SDL_GetRectIntersection(&rect, clip_depth > 0 ? &clips[clip_depth - 1] : limit, &inside);
            if (clip_depth < MAX_DEPTH) clips[clip_depth++] = inside;
            SDL_SetSurfaceClipRect(canvas, &inside);
        } break;
        case CLAY_RENDER_COMMAND_TYPE_SCISSOR_END:
            if (clip_depth > 0) clip_depth--;
            SDL_SetSurfaceClipRect(canvas, clip_depth > 0 ? &clips[clip_depth - 1] : limit);
            break;
        default:
            break;
        }
    }
}

static uint64_t hash_op(uint64_t hash, const PaintOp *op) {
    const float where[5] = {op->x, op->y, op->w, op->h, op->radius};
    hash = hash_mix(hash, where, sizeof where);
    hash = hash_mix(hash, &op->color, sizeof op->color);
    hash = hash_mix(hash, &op->font, sizeof op->font);
    hash = hash_mix(hash, &op->line_height, sizeof op->line_height);
    hash = hash_mix(hash, &op->image, sizeof op->image);
    hash = hash_mix(hash, &op->grey, sizeof op->grey);
    if (op->text) hash = hash_mix(hash, op->text, strlen(op->text));
    if (op->kind != PAINT_PLAIN || op->part) {
        const float part[4] = {op->u0, op->v0, op->u1, op->v1};
        hash = hash_mix(hash, part, sizeof part);
        hash = hash_mix(hash, &op->inked, sizeof op->inked);
        hash = hash_mix(hash, &op->kind, sizeof op->kind);
        hash = hash_mix(hash, &op->hash, sizeof op->hash);
        hash = hash_mix(hash, &op->key, sizeof op->key);
        hash = hash_mix(hash, &op->gen, sizeof op->gen);
    }
    return hash;
}

/* Everything about one command that decides the picture, field by field, because structs have padding and unions hold leftovers. */
static uint64_t hash_command(uint64_t hash, const Clay_RenderCommand *c) {
    hash = hash_mix(hash, &c->commandType, sizeof c->commandType);
    hash = hash_mix(hash, &c->boundingBox, sizeof c->boundingBox);
    switch (c->commandType) {
    case CLAY_RENDER_COMMAND_TYPE_RECTANGLE:
        hash = hash_mix(hash, &c->renderData.rectangle.backgroundColor, sizeof(Clay_Color));
        hash = hash_mix(hash, &c->renderData.rectangle.cornerRadius, sizeof(Clay_CornerRadius));
        break;
    case CLAY_RENDER_COMMAND_TYPE_BORDER:
        hash = hash_mix(hash, &c->renderData.border.color, sizeof(Clay_Color));
        hash = hash_mix(hash, &c->renderData.border.cornerRadius, sizeof(Clay_CornerRadius));
        break;
    case CLAY_RENDER_COMMAND_TYPE_TEXT:
        hash = hash_mix(hash, c->renderData.text.stringContents.chars, (size_t)c->renderData.text.stringContents.length);
        hash = hash_mix(hash, &c->renderData.text.textColor, sizeof(Clay_Color));
        hash = hash_mix(hash, &c->renderData.text.fontId, sizeof(uint16_t));
        break;
    case CLAY_RENDER_COMMAND_TYPE_CUSTOM:
        hash = hash_mix(hash, &c->renderData.custom.backgroundColor, sizeof(Clay_Color));
        if (is_icon(c->renderData.custom.customData)) {
            hash = hash_mix(hash, &c->renderData.custom.customData, sizeof c->renderData.custom.customData);
        } else {
            const Paint *paint = c->renderData.custom.customData;
            if (paint->look) {
                hash = hash_mix(hash, &c->renderData.custom.cornerRadius, sizeof(Clay_CornerRadius));
                hash = hash_mix(hash, paint->look, offsetof(Look, across)); /* it's all floats up to there */
                hash = hash_mix(hash, &paint->look->across, sizeof(bool));
            }
            for (const PaintOp *op = paint->first; op; op = op->next) hash = hash_op(hash, op);
        }
        break;
    default:
        break;
    }
    return hash;
}

static uint64_t hash_commands(Clay_RenderCommandArray commands) {
    uint64_t hash = HASH_START;
    for (int32_t i = 0; i < commands.length; i++) hash = hash_command(hash, Clay_RenderCommandArray_Get(&commands, i));
    return hash;
}

/* Mixes `hash` into every tile the rows from `top` to `bottom` and the columns from `left` to `right` touch. */
static void tiles_mix(uint64_t *tiles, int bands, int across, int top, int bottom, int left, int right, uint64_t hash) {
    const int first = top < 0 ? 0 : top / BAND_ROWS, last = bottom <= 0 ? -1 : (bottom - 1) / BAND_ROWS;
    const int from = left < 0 ? 0 : left / TILE_COLUMNS, to = right <= 0 ? -1 : (right - 1) / TILE_COLUMNS;
    for (int band = first; band <= last && band < bands; band++) {
        uint64_t *row = tiles + (size_t)band * (size_t)across;
        for (int tile = from; tile <= to && tile < across; tile++) row[tile] = (row[tile] ^ hash) * 1099511628211ull;
    }
}

/*
 * What differs from the picture a canvas already holds, as rectangles of whole tiles: runs of bands of rows, each as wide as the tiles
 * that changed in it. A tile's hash covers everything that can touch it, in drawing order, with the clip it's drawn in, so equal hashes
 * mean equal pixels. Scrolling a table beside a sidebar and a panel then redraws only the table: redrawing and sending to the display
 * both cost by the pixel, and on a big window sending costs more. A clip narrows what a command can touch sideways, since the command
 * is cut by it when drawn.
 */
static int bands_changed(Surface *s, Clay_RenderCommandArray commands, SDL_Rect *changed) {
    const int count = s->canvas->h / BAND_ROWS + 1, across = s->canvas->w / TILE_COLUMNS + 1;
    const size_t tiles = (size_t)count * (size_t)across;
    if (s->band_count != count || s->band_tiles != across) {
        free(s->bands);
        s->bands = must_alloc(calloc(tiles * 2, sizeof *s->bands));
        s->band_count = count; /* only with a new canvas, which is drawn whole */
        s->band_tiles = across;
    }
    uint64_t *now = s->bands + tiles;
    for (size_t i = 0; i < tiles; i++) now[i] = HASH_START;
    const float scale = scale_now();
    /* A command's hash includes its clip: where every clip around it overlaps, as draw_commands works it out. */
    Clay_BoundingBox clips[MAX_DEPTH], clip = {0};
    int clip_depth = 0;
    for (int32_t i = 0; i < commands.length; i++) {
        const Clay_RenderCommand *c = Clay_RenderCommandArray_Get(&commands, i);
        if (c->commandType == CLAY_RENDER_COMMAND_TYPE_SCISSOR_START) {
            if (clip_depth < MAX_DEPTH) clips[clip_depth++] = clip;
            const Clay_BoundingBox b = c->boundingBox;
            if (clip.width <= 0 && clip.height <= 0) {
                clip = b;
            } else {
                const float x = fmaxf(clip.x, b.x), y = fmaxf(clip.y, b.y);
                clip = (Clay_BoundingBox){x, y, fmaxf(fminf(clip.x + clip.width, b.x + b.width) - x, 0), fmaxf(fminf(clip.y + clip.height, b.y + b.height) - y, 0)};
            }
            continue;
        }
        if (c->commandType == CLAY_RENDER_COMMAND_TYPE_SCISSOR_END) {
            clip = clip_depth > 0 ? clips[--clip_depth] : (Clay_BoundingBox){0};
            continue;
        }
        int top, bottom, left, right;
        command_rows(c, scale, &top, &bottom);
        command_columns(c, scale, &left, &right);
        if (clip.width > 0 || clip.height > 0) {
            const int clip_left = (int)floorf(clip.x * scale), clip_right = (int)ceilf((clip.x + clip.width) * scale);
            if (left < clip_left) left = clip_left;
            if (right > clip_right) right = clip_right;
        }
        /* A `Paint` can be a whole screenful, of which a caret is one rectangle, so each thing in it counts for its own rows. */
        if (c->commandType == CLAY_RENDER_COMMAND_TYPE_CUSTOM && !is_icon(c->renderData.custom.customData) && !((const Paint *)c->renderData.custom.customData)->look) {
            tiles_mix(now, count, across, top, bottom, left, right, hash_mix(hash_mix(HASH_START, &c->boundingBox, sizeof c->boundingBox), &clip, sizeof clip));
            for (const PaintOp *op = ((const Paint *)c->renderData.custom.customData)->first; op; op = op->next) {
                op_rows(op, c->boundingBox.y * scale, c->boundingBox.height * scale, scale, &top, &bottom);
                tiles_mix(now, count, across, top, bottom, left, right, hash_op(HASH_START, op));
            }
        } else {
            tiles_mix(now, count, across, top, bottom, left, right, hash_mix(hash_command(HASH_START, c), &clip, sizeof clip));
        }
    }
    int runs = 0;
    /* The tiles of a band that changed, from its first to its last, or nothing. */
    #define BAND_SPAN(band, lo, hi) \
        do { \
            lo = across; \
            hi = -1; \
            for (int t = 0; t < across; t++) { \
                if (s->force_draw || now[(size_t)(band) * (size_t)across + (size_t)t] != s->bands[(size_t)(band) * (size_t)across + (size_t)t]) { \
                    if (t < lo) lo = t; \
                    hi = t; \
                } \
            } \
        } while (0)
    for (int band = 0; band < count;) {
        int lo, hi;
        BAND_SPAN(band, lo, hi);
        if (hi < 0) {
            band++;
            continue;
        }
        int end = band + 1;
        /* The bands after it that changed too are one rectangle with it, as wide as the widest of them. */
        for (; end < count; end++) {
            int next_lo, next_hi;
            BAND_SPAN(end, next_lo, next_hi);
            if (next_hi < 0) break;
            if (next_lo < lo) lo = next_lo;
            if (next_hi > hi) hi = next_hi;
        }
        /* Past as many rectangles as fit, the rest are all taken as changed. */
        if (runs == MAX_CHANGED - 1) {
            end = count;
            lo = 0;
            hi = across - 1;
        }
        const int bottom = end * BAND_ROWS < s->canvas->h ? end * BAND_ROWS : s->canvas->h;
        const int x0 = lo * TILE_COLUMNS, x1 = (hi + 1) * TILE_COLUMNS < s->canvas->w ? (hi + 1) * TILE_COLUMNS : s->canvas->w;
        if (band * BAND_ROWS < bottom && x0 < x1) changed[runs++] = (SDL_Rect){x0, band * BAND_ROWS, x1 - x0, bottom - band * BAND_ROWS};
        band = end;
    }
    #undef BAND_SPAN
    memcpy(s->bands, now, tiles * sizeof *now);
    return runs;
}

/* Everything declared inside an `Opacity` is that much fainter, as dbui fades an overlay's layer in. */
static float opacity = 1;

static Clay_Color color_of(int64_t c) {
    c = resolve_color(c);
    return (Clay_Color){(float)((c >> 24) & 255), (float)((c >> 16) & 255), (float)((c >> 8) & 255), (float)(c & 255) * opacity};
}

double gooey_opacity_push(double alpha) {
    const double was = opacity;
    opacity *= (float)(alpha < 0 ? 0 : alpha > 1 ? 1 : alpha);
    return was;
}

void gooey_opacity_pop(double was) { opacity = (float)was; }

static char *frame_alloc(size_t size);

static Look *next_look(Surface *s) {
    if (!s->next_look) {
        s->next_look = (Look *)frame_alloc(sizeof(Look));
        *s->next_look = (Look){0};
    }
    return s->next_look;
}

void gooey_next_shadow(int64_t color, double blur, double y) {
    Look *look = next_look(current());
    look->shadow = color_of(color);
    look->blur = blur > 0 ? (float)(blur < 64 ? blur : 64) : 0; /* what it costs goes by its square */
    look->y = isfinite(y) ? (float)(y < -256 ? -256 : y > 256 ? 256 : y) : 0;
}

void gooey_next_gradient(int64_t from, int64_t to, bool across) {
    Look *look = next_look(current());
    look->from = color_of(from);
    look->to = color_of(to);
    look->across = across;
}

static Clay_SizingAxis sizing_of(int64_t mode, double value) {
    switch (mode) {
    case 1: return CLAY_SIZING_GROW(0);
    case 2: return CLAY_SIZING_FIXED(value > 0 ? (float)value : 0.0f); /* a size easing shut can overshoot to less than nothing */
    case 3: return CLAY_SIZING_PERCENT((float)value);
    case 4: return (Clay_SizingAxis){.type = CLAY__SIZING_TYPE_GROW, .shown = true};
    default: return CLAY_SIZING_FIT(0);
    }
}

/* Every box gets its position under its parent as a number, for the ones something wants to find again. */
static uint32_t element_open(Surface *s, bool clips, Clay_ElementDeclaration *d) {
    if (s->depth + 1 >= MAX_DEPTH) {
        fprintf(stderr, "gooey: boxes are nested more than %d deep\n", MAX_DEPTH);
        exit(1);
    }
    /* A keyed box still takes a place, so the places of what comes after it don't depend on whether it's keyed. */
    const uint32_t place = child_id(s->stack[s->depth].hash, s->stack[s->depth].children++);
    const uint32_t id = s->next_id ? s->next_id : place;
    const int clip = s->stack[s->depth].clip;
    int child_clip = clip;
    if (s->next_item || s->next_kept || clips) {
        d->id.id = id;
        if (s->item_count == s->items_room) {
            s->items_room = s->items_room ? s->items_room * 2 : 64;
            s->items = must_alloc(realloc(s->items, sizeof(Item) * (size_t)s->items_room));
        }
        s->items[s->item_count] = (Item){.id = id, .clip = clip, .hit = s->next_item, .over = s->stack[s->depth].floating, .focusable = s->next_focusable, .modal = s->stack[s->depth].modal};
        if (clips) child_clip = s->item_count;
        s->item_count++;
    }
    s->next_item = s->next_kept = s->next_focusable = false;
    s->next_id = 0;
    s->depth++;
    s->stack[s->depth].hash = id;
    s->stack[s->depth].children = 0;
    s->stack[s->depth].clip = child_clip;
    s->stack[s->depth].floating = s->stack[s->depth - 1].floating;
    s->stack[s->depth].layer = s->stack[s->depth - 1].layer;
    s->stack[s->depth].modal = s->stack[s->depth - 1].modal;
    s->stack[s->depth].ground = s->stack[s->depth - 1].ground;
    s->stack[s->depth].ground_color = s->stack[s->depth - 1].ground_color;
    s->stack[s->depth].baseline = false;
    s->stack[s->depth].above = 0;
    s->stack[s->depth].line = NULL;
    s->stack[s->depth].column = false;
    return id;
}

void gooey_box_open(int64_t width_mode, double width, int64_t height_mode, double height, int64_t pad_left, int64_t pad_right, int64_t pad_top, int64_t pad_bottom, int64_t gap, int64_t direction, int64_t align_x, int64_t align_y, int64_t color, int64_t border, double radius_tl, double radius_tr, double radius_br, double radius_bl, bool clip_x, bool clip_y, double offset_x, double offset_y) {
    Surface *s = current();
    Clay__OpenElement();
    Clay_ElementDeclaration d = {0};
    const uint32_t id = element_open(s, clip_x || clip_y, &d);
    s->stack[s->depth].baseline = align_y == 3;
    s->stack[s->depth].column = direction == 1;
    d.layout.sizing.width = sizing_of(width_mode, width);
    d.layout.sizing.height = sizing_of(height_mode, height);
    d.layout.padding = (Clay_Padding){(uint16_t)pad_left, (uint16_t)pad_right, (uint16_t)pad_top, (uint16_t)pad_bottom};
    d.layout.childGap = (uint16_t)gap;
    d.layout.layoutDirection = direction == 1 ? CLAY_TOP_TO_BOTTOM : CLAY_LEFT_TO_RIGHT;
    d.layout.childAlignment.x = align_x == 2 ? CLAY_ALIGN_X_RIGHT : align_x == 1 ? CLAY_ALIGN_X_CENTER : CLAY_ALIGN_X_LEFT;
    d.layout.childAlignment.y = align_y == 2 ? CLAY_ALIGN_Y_BOTTOM : align_y == 1 ? CLAY_ALIGN_Y_CENTER : CLAY_ALIGN_Y_TOP;
    d.backgroundColor = color_of(color);
    /*
     * What's under this box's own background. A pane on a pane on a window, each given the ground's colour, used to paint that colour
     * three times over the same pixels, which is most of a frame's cost on a big display. A box whose opaque background matches the
     * flat one it's on records which box that is, and drawing leaves its background out if it's inside that one. A box that's rounded,
     * see-through, shadowed or shaded is never a ground.
     */
    const Clay_Color under = s->stack[s->depth].ground_color;
    const bool square = radius_tl == 0 && radius_tr == 0 && radius_br == 0 && radius_bl == 0;
    if (s->next_look) {
        s->stack[s->depth].ground = 0;
    } else if (d.backgroundColor.a >= 255) {
        if (s->stack[s->depth].ground && d.backgroundColor.r == under.r && d.backgroundColor.g == under.g && d.backgroundColor.b == under.b) {
            d.userData = (void *)(uintptr_t)s->stack[s->depth].ground;
        } else if (square) {
            d.id.id = id;
            s->stack[s->depth].ground = id;
            s->stack[s->depth].ground_color = d.backgroundColor;
        } else {
            s->stack[s->depth].ground = 0;
        }
    } else if (d.backgroundColor.a > 0) {
        s->stack[s->depth].ground = 0;
    }
    if (s->next_look) {
        Paint *paint = (Paint *)frame_alloc(sizeof(Paint));
        *paint = (Paint){.look = s->next_look};
        d.custom.customData = paint;
        s->next_look = NULL;
    }
    d.cornerRadius = (Clay_CornerRadius){(float)radius_tl, (float)radius_tr, (float)radius_br, (float)radius_bl};
    d.clip.horizontal = clip_x;
    d.clip.vertical = clip_y;
    d.clip.childOffset = (Clay_Vector2){(float)offset_x, (float)offset_y};
    if (border & 255) {
        d.border.color = color_of(border);
        d.border.width = (Clay_BorderWidth)CLAY_BORDER_OUTSIDE(1);
    }
    Clay__ConfigureOpenElement(d);
}

void gooey_box_close(void) {
    Surface *s = current();
    /* Only now is it known how far down the row's baseline is. */
    for (Clay_TextElementConfig *text = s->stack[s->depth].line, *next; text; text = next) {
        next = text->userData;
        text->userData = (void *)(intptr_t)s->stack[s->depth].above;
    }
    s->depth--;
    Clay__CloseElement();
}

/* A box over everything, with the layers it's in under it: attached to the window, or with `to` to that box. */
static void layer_open(Clay_FloatingElementConfig floating) {
    Surface *s = current();
    Clay__OpenElement();
    Clay_ElementDeclaration d = {0};
    const int first = s->item_count;
    element_open(s, false, &d);
    if (s->item_count > first) s->items[first].over = true;
    s->stack[s->depth].floating = true;
    s->stack[s->depth].ground = 0;
    s->stack[s->depth].layer++;
    d.floating = floating;
    d.floating.zIndex = (int16_t)(1 + s->stack[s->depth].layer);
    d.floating.pointerCaptureMode = CLAY_POINTER_CAPTURE_MODE_PASSTHROUGH;
    Clay__ConfigureOpenElement(d);
}

/* Over everything, attached to the window's top left, as a dialog and its scrim are. */
void gooey_layer_open(void) {
    layer_open((Clay_FloatingElementConfig){.attachTo = CLAY_ATTACH_TO_ROOT});
}

/* As `gooey_layer_open`, and modal: while it's there, Tab and Shift+Tab move only through what's in it. */
void gooey_modal_open(void) {
    Surface *s = current();
    s->stack[s->depth].modal++;
    gooey_layer_open();
    s->stack[s->depth - 1].modal--;
}

/* How many modal layers last frame's topmost focusable boxes were in, and so whether a modal one is open. */
static int modal_top(const Surface *s) {
    int top = 0;
    for (int i = 0; i < s->hit_count; i++) {
        if (s->hits[i].modal > top) top = s->hits[i].modal;
    }
    return top;
}

bool gooey_modal_shown(void) { return modal_top(current()) > 0; }

/*
 * Over everything, beside the box `to`: `side` 0 below it, 1 above, 2 to its right and 3 to its left, lined up with its start, centre or end
 * as `align` is 0, 1 or 2, `gap` from it. With `flip` it goes on the other side where this one would cross the window's edge and that one
 * wouldn't, and with `in_window` it's then moved back inside, as a menu, a list that drops down or a tooltip is.
 */
void gooey_anchored_open(int64_t to, int64_t side, int64_t align, double gap, bool flip, bool in_window) {
    static const Clay_FloatingAttachPointType along[4][3][2] = {
        /* below */ {{CLAY_ATTACH_POINT_LEFT_TOP, CLAY_ATTACH_POINT_LEFT_BOTTOM}, {CLAY_ATTACH_POINT_CENTER_TOP, CLAY_ATTACH_POINT_CENTER_BOTTOM}, {CLAY_ATTACH_POINT_RIGHT_TOP, CLAY_ATTACH_POINT_RIGHT_BOTTOM}},
        /* above */ {{CLAY_ATTACH_POINT_LEFT_BOTTOM, CLAY_ATTACH_POINT_LEFT_TOP}, {CLAY_ATTACH_POINT_CENTER_BOTTOM, CLAY_ATTACH_POINT_CENTER_TOP}, {CLAY_ATTACH_POINT_RIGHT_BOTTOM, CLAY_ATTACH_POINT_RIGHT_TOP}},
        /* right */ {{CLAY_ATTACH_POINT_LEFT_TOP, CLAY_ATTACH_POINT_RIGHT_TOP}, {CLAY_ATTACH_POINT_LEFT_CENTER, CLAY_ATTACH_POINT_RIGHT_CENTER}, {CLAY_ATTACH_POINT_LEFT_BOTTOM, CLAY_ATTACH_POINT_RIGHT_BOTTOM}},
        /* left */  {{CLAY_ATTACH_POINT_RIGHT_TOP, CLAY_ATTACH_POINT_LEFT_TOP}, {CLAY_ATTACH_POINT_RIGHT_CENTER, CLAY_ATTACH_POINT_LEFT_CENTER}, {CLAY_ATTACH_POINT_RIGHT_BOTTOM, CLAY_ATTACH_POINT_LEFT_BOTTOM}},
    };
    const int sd = side < 0 || side > 3 ? 0 : (int)side, al = align < 0 || align > 2 ? 0 : (int)align;
    const float g = (float)gap;
    const Clay_Vector2 offset = sd == 0 ? (Clay_Vector2){0, g} : sd == 1 ? (Clay_Vector2){0, -g} : sd == 2 ? (Clay_Vector2){g, 0} : (Clay_Vector2){-g, 0};
    layer_open((Clay_FloatingElementConfig){
        .attachTo = CLAY_ATTACH_TO_ELEMENT_WITH_ID,
        .parentId = (uint32_t)to,
        .attachPoints = {.element = along[sd][al][0], .parent = along[sd][al][1]},
        .offset = offset,
        .flip = flip,
        .inWindow = in_window,
    });
}

void gooey_float_open(double x, double y, bool clip, bool in_window) {
    Surface *s = current();
    Clay__OpenElement();
    Clay_ElementDeclaration d = {0};
    const int first = s->item_count;
    element_open(s, false, &d);
    if (s->item_count > first) s->items[first].over = true;
    s->stack[s->depth].floating = true;
    s->stack[s->depth].ground = 0; /* it's over whatever is there */
    d.floating.attachTo = CLAY_ATTACH_TO_PARENT;
    d.floating.offset = (Clay_Vector2){(float)x, (float)y};
    d.floating.zIndex = 1;
    d.floating.pointerCaptureMode = CLAY_POINTER_CAPTURE_MODE_PASSTHROUGH;
    if (clip) d.floating.clipTo = CLAY_CLIP_TO_ATTACHED_PARENT;
    d.floating.inWindow = in_window;
    Clay__ConfigureOpenElement(d);
}

/* A box drawn by what `gooey_paint_*` adds until the next one. It can be `gooey_interact`'s target like any other. */
void gooey_paint(int64_t width_mode, double width, int64_t height_mode, double height) {
    Surface *s = current();
    Clay__OpenElement();
    Clay_ElementDeclaration d = {0};
    element_open(s, false, &d);
    d.layout.sizing.width = sizing_of(width_mode, width);
    d.layout.sizing.height = sizing_of(height_mode, height);
    s->paint = (Paint *)frame_alloc(sizeof(Paint));
    *s->paint = (Paint){0};
    d.custom.customData = s->paint;
    Clay__ConfigureOpenElement(d);
    gooey_box_close();
}

static PaintOp *paint_add(void) {
    Surface *s = current();
    if (!s->paint) {
        fprintf(stderr, "gooey: something was painted with no `Paint` to go in\n");
        exit(1);
    }
    PaintOp *op = (PaintOp *)frame_alloc(sizeof(PaintOp));
    *op = (PaintOp){0};
    PaintOp **first = s->kept_open ? &s->kept_open->kept_first : &s->paint->first, **last = s->kept_open ? &s->kept_open->kept_last : &s->paint->last;
    if (*last) (*last)->next = op;
    else *first = op;
    *last = op;
    return op;
}

void gooey_paint_rect(double x, double y, double w, double h, int64_t color, double radius) {
    PaintOp *op = paint_add();
    op->x = (float)x;
    op->y = (float)y;
    op->w = (float)w;
    op->h = (float)h;
    op->radius = (float)radius;
    op->color = color_of(color);
}

GooeyPixels *gooey_pixels_new(int64_t w, int64_t h) {
    GooeyPixels *p = must_alloc(calloc(1, sizeof *p));
    p->painted = UINT64_MAX;
    p->w = w > 0 ? (int)w : 0;
    p->h = h > 0 ? (int)h : 0;
    p->changed = true;
    p->cells = must_alloc(calloc((size_t)p->w * (size_t)p->h + 1, sizeof *p->cells));
    return p;
}

void gooey_pixels_free(GooeyPixels *p) {
    if (p->painted == G.frame_no) {
        p->next_dropped = pixels_dropped;
        pixels_dropped = p;
        return;
    }
    free(p->cells);
    free(p);
}

void gooey_pixels_clear(GooeyPixels *p) {
    memset(p->cells, 0, (size_t)p->w * (size_t)p->h * sizeof *p->cells);
    p->changed = true;
}

static inline uint32_t unit_to_byte(double v, double noise) { return v <= 0 ? 0 : v >= 1 ? 255 : (uint32_t)(v * 255 + noise); }

void gooey_pixels_set(GooeyPixels *p, int64_t x, int64_t y, double r, double g, double b, double a) {
    if (x < 0 || y < 0 || x >= p->w || y >= p->h) return;
    const double noise = (double)DITHER[y & 7][x & 7] / 256.0;
    const uint32_t alpha = unit_to_byte(a, 0.5), red = unit_to_byte(r, noise), green = unit_to_byte(g, noise), blue = unit_to_byte(b, noise);
    p->cells[y * p->w + x] = alpha << 24 | (red > alpha ? alpha : red) << 16 | (green > alpha ? alpha : green) << 8 | (blue > alpha ? alpha : blue);
    p->changed = true;
}

void gooey_paint_pixels(GooeyPixels *p, double x, double y) {
    if (p->w == 0 || p->h == 0) return;
    if (p->changed) {
        p->gen = ++G.kept_gen;
        p->changed = false;
    }
    PaintOp *op = paint_add();
    p->painted = G.frame_no;
    op->kind = PAINT_PIXELS;
    op->pixels = p;
    op->x = (float)x;
    op->y = (float)y;
    op->w = (float)p->w;
    op->h = (float)p->h;
    op->hash = p->gen;
}

double gooey_scale(void) { return scale_now(); }

/*
 * Fragment shaders run in sequence on the GPU, each reading the previous one's result, and the last one's output is read back into a picture.
 * Creating the device takes hundreds of milliseconds, so it's done on a thread and nothing waits for it: until it's ready, a program draws some other way.
 */
enum { GPU_STARTING, GPU_READY, GPU_NONE, GPU_ABANDONED };
enum { GPU_PASSES = 8, GPU_UNIFORMS = 16 };

/* glslc of a vertex shader making one triangle over the target, as hex, as a program's own shaders are given. */
static const char GPU_COVER_TARGET[] = "03022307000001000b000d002c0000000000000011000200010000000b00060001000000474c534c2e7374642e343530000000000e00030000000000010000000f00070000000000040000006d61696e000000000c0000001d000000470004000c0000000b0000002a000000470003001b00000002000000480005001b000000000000000b00000000000000480005001b000000010000000b00000001000000480005001b000000020000000b00000003000000480005001b000000030000000b00000004000000130002000200000021000300030000000200000016000300060000002000000017000400070000000600000002000000150004000a0000002000000001000000200004000b000000010000000a0000003b0004000b0000000c000000010000002b0004000a0000000e000000010000002b0004000a000000100000000200000017000400170000000600000004000000150004001800000020000000000000002b0004001800000019000000010000001c0004001a00000006000000190000001e0006001b00000017000000060000001a0000001a000000200004001c000000030000001b0000003b0004001c0000001d000000030000002b0004000a0000001e000000000000002b0004000600000020000000000000402b00040006000000220000000000803f2b000400060000002500000000000000200004002900000003000000170000002c000500070000002b00000022000000220000003600050002000000040000000000000003000000f8000200050000003d0004000a0000000d0000000c000000c40005000a0000000f0000000d0000000e000000c70005000a000000110000000f000000100000006f000400060000001200000011000000c70005000a000000140000000d000000100000006f00040006000000150000001400000050000500070000001600000012000000150000008e00050007000000210000001600000020000000830005000700000024000000210000002b000000510005000600000026000000240000000000000051000500060000002700000024000000010000005000070017000000280000002600000027000000250000002200000041000500290000002a0000001d0000001e0000003e0003002a00000028000000fd00010038000100";

typedef struct {
    Uint8 *code;
    size_t size;
    bool floats;
    SDL_GPUGraphicsPipeline *pipeline;
    SDL_GPUTexture *target;
} GpuPass;

struct GooeyGpu {
    struct GooeyGpu *next;
    _Atomic int state;
    bool started;
    int pass_count;
    GpuPass passes[GPU_PASSES];
    SDL_GPUDevice *device;
    SDL_GPUSampler *nearest;
    float uniforms[GPU_UNIFORMS][4];
    float *items;
    size_t item_count, item_room;
    SDL_GPUBuffer *buffer;
    SDL_GPUTransferBuffer *upload, *download;
    Uint32 buffer_bytes;
    int w, h;
};

static GooeyGpu *gpus; /* all there are, to be let go of before SDL is */

static int hex_digit(char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : 0; }

static Uint8 *from_hex(const char *hex, size_t *size) {
    const size_t bytes = strlen(hex) / 2;
    Uint8 *out = must_alloc(malloc(bytes + 1));
    for (size_t i = 0; i < bytes; i++) out[i] = (Uint8)(hex_digit(hex[i * 2]) << 4 | hex_digit(hex[i * 2 + 1]));
    *size = bytes;
    return out;
}

GooeyGpu *gooey_gpu_new(void) {
    GooeyGpu *g = must_alloc(calloc(1, sizeof *g));
    atomic_store(&g->state, GPU_STARTING);
    g->next = gpus;
    gpus = g;
    return g;
}

void gooey_gpu_pass(GooeyGpu *g, const SlString *spirv, bool floats) {
    if (g->started || g->pass_count == GPU_PASSES) return;
    GpuPass *pass = &g->passes[g->pass_count++];
    pass->code = from_hex(spirv->bytes, &pass->size);
    pass->floats = floats;
}

static SDL_GPUTextureFormat gpu_target_format(const GooeyGpu *g, int pass) {
    if (pass == g->pass_count - 1) return SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM; /* as the canvas has it, so it's only a copy */
    return g->passes[pass].floats ? SDL_GPU_TEXTUREFORMAT_R32G32B32A32_FLOAT : SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
}

static SDL_GPUShader *gpu_shader(SDL_GPUDevice *device, const Uint8 *code, size_t size, SDL_GPUShaderStage stage, Uint32 samplers, Uint32 storage, Uint32 uniforms) {
    return SDL_CreateGPUShader(device, &(SDL_GPUShaderCreateInfo){.code = code, .code_size = size, .entrypoint = "main", .format = SDL_GPU_SHADERFORMAT_SPIRV, .stage = stage, .num_samplers = samplers, .num_storage_buffers = storage, .num_uniform_buffers = uniforms});
}

static bool gpu_make_pipelines(GooeyGpu *g) {
    g->device = SDL_CreateGPUDevice(SDL_GPU_SHADERFORMAT_SPIRV, false, NULL);
    if (!g->device) return false;
    g->nearest = SDL_CreateGPUSampler(g->device, &(SDL_GPUSamplerCreateInfo){.min_filter = SDL_GPU_FILTER_NEAREST, .mag_filter = SDL_GPU_FILTER_NEAREST, .address_mode_u = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE, .address_mode_v = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE});
    size_t size = 0;
    Uint8 *cover = from_hex(GPU_COVER_TARGET, &size);
    SDL_GPUShader *vertex = gpu_shader(g->device, cover, size, SDL_GPU_SHADERSTAGE_VERTEX, 0, 0, 0);
    free(cover);
    bool made = vertex != NULL && g->nearest != NULL;
    for (int i = 0; made && i < g->pass_count; i++) {
        SDL_GPUShader *fragment = gpu_shader(g->device, g->passes[i].code, g->passes[i].size, SDL_GPU_SHADERSTAGE_FRAGMENT, i > 0 ? 1 : 0, 1, 1);
        if (!fragment) {
            made = false;
            break;
        }
        const SDL_GPUColorTargetDescription target = {.format = gpu_target_format(g, i)};
        g->passes[i].pipeline = SDL_CreateGPUGraphicsPipeline(g->device, &(SDL_GPUGraphicsPipelineCreateInfo){.vertex_shader = vertex, .fragment_shader = fragment, .primitive_type = SDL_GPU_PRIMITIVETYPE_TRIANGLELIST, .target_info = {.color_target_descriptions = &target, .num_color_targets = 1}});
        SDL_ReleaseGPUShader(g->device, fragment);
        made = g->passes[i].pipeline != NULL;
    }
    if (vertex) SDL_ReleaseGPUShader(g->device, vertex);
    return made;
}

/* Frees everything it holds on the GPU; safe to call twice. */
static void gpu_release(GooeyGpu *g) {
    if (!g->device) return;
    SDL_WaitForGPUIdle(g->device);
    for (int i = 0; i < g->pass_count; i++) {
        if (g->passes[i].target) SDL_ReleaseGPUTexture(g->device, g->passes[i].target);
        if (g->passes[i].pipeline) SDL_ReleaseGPUGraphicsPipeline(g->device, g->passes[i].pipeline);
        g->passes[i].target = NULL;
        g->passes[i].pipeline = NULL;
    }
    if (g->nearest) SDL_ReleaseGPUSampler(g->device, g->nearest);
    if (g->buffer) SDL_ReleaseGPUBuffer(g->device, g->buffer);
    if (g->upload) SDL_ReleaseGPUTransferBuffer(g->device, g->upload);
    if (g->download) SDL_ReleaseGPUTransferBuffer(g->device, g->download);
    SDL_DestroyGPUDevice(g->device);
    g->device = NULL;
}

static void gpu_forget(GooeyGpu *g) {
    for (GooeyGpu **link = &gpus; *link; link = &(*link)->next) {
        if (*link == g) {
            *link = g->next;
            break;
        }
    }
    gpu_release(g);
    for (int i = 0; i < g->pass_count; i++) free(g->passes[i].code);
    free(g->items);
    free(g);
}

/* Falling back is the point, so it's quiet, unless GOOEY_GPU asks why. */
static void gpu_say_why(const char *what) {
    if (SDL_getenv("GOOEY_GPU")) fprintf(stderr, "gooey: no GPU: %s: %s\n", what, SDL_GetError());
}

static void *gpu_thread(void *arg) {
    GooeyGpu *g = arg;
    const bool made = gpu_make_pipelines(g);
    if (!made) gpu_say_why("no device or shaders");
    int expected = GPU_STARTING;
    if (!atomic_compare_exchange_strong(&g->state, &expected, made ? GPU_READY : GPU_NONE)) {
        gpu_release(g); /* it was let go of in the meantime, and it's been waiting for this */
        for (int i = 0; i < g->pass_count; i++) free(g->passes[i].code);
        free(g->items);
        free(g);
        return NULL;
    }
    frame_loop_wake();
    return NULL;
}

static void gpu_start(GooeyGpu *g) {
    g->started = true;
    /* With no display nothing's drawn with this, so a test's pictures don't depend on a GPU, unless it asks. */
    if (G.headless && (!SDL_getenv("GOOEY_GPU") || !SDL_InitSubSystem(SDL_INIT_VIDEO))) {
        gpu_say_why("no display");
        atomic_store(&g->state, GPU_NONE);
        return;
    }
    pthread_t thread;
    if (pthread_create(&thread, NULL, gpu_thread, g) != 0) {
        atomic_store(&g->state, GPU_NONE);
        return;
    }
    pthread_detach(thread);
}

bool gooey_gpu_ready(GooeyGpu *g) {
    if (!g->started) gpu_start(g);
    return atomic_load(&g->state) == GPU_READY;
}

void gooey_gpu_free(GooeyGpu *g) {
    int expected = GPU_STARTING;
    if (g->started && atomic_compare_exchange_strong(&g->state, &expected, GPU_ABANDONED)) {
        for (GooeyGpu **link = &gpus; *link; link = &(*link)->next) {
            if (*link == g) {
                *link = g->next;
                break;
            }
        }
        return; /* its thread finishes, and lets go of it */
    }
    gpu_forget(g);
}

/* SDL can't shut down while a device is being made, and no device can outlive it. */
static void gpu_release_all(void) {
    for (GooeyGpu *g = gpus; g; g = g->next) {
        for (int waited = 0; g->started && atomic_load(&g->state) == GPU_STARTING && waited < 3000; waited++) SDL_Delay(1);
        if (atomic_load(&g->state) == GPU_READY) atomic_store(&g->state, GPU_NONE);
        gpu_release(g);
    }
}

void gooey_gpu_set(GooeyGpu *g, int64_t slot, double a, double b, double c, double d) {
    if (slot < 0 || slot >= GPU_UNIFORMS) return;
    g->uniforms[slot][0] = (float)a;
    g->uniforms[slot][1] = (float)b;
    g->uniforms[slot][2] = (float)c;
    g->uniforms[slot][3] = (float)d;
}

void gooey_gpu_add(GooeyGpu *g, double a, double b, double c, double d) {
    if (g->item_count == g->item_room) {
        g->item_room = g->item_room ? g->item_room * 2 : 256;
        g->items = must_alloc(realloc(g->items, g->item_room * 4 * sizeof *g->items));
    }
    float *to = g->items + g->item_count++ * 4;
    to[0] = (float)a;
    to[1] = (float)b;
    to[2] = (float)c;
    to[3] = (float)d;
}

static bool gpu_room_for_items(GooeyGpu *g, Uint32 bytes) {
    if (bytes <= g->buffer_bytes) return true;
    if (g->buffer) SDL_ReleaseGPUBuffer(g->device, g->buffer);
    if (g->upload) SDL_ReleaseGPUTransferBuffer(g->device, g->upload);
    const Uint32 size = bytes * 2;
    g->buffer = SDL_CreateGPUBuffer(g->device, &(SDL_GPUBufferCreateInfo){.usage = SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ, .size = size});
    g->upload = SDL_CreateGPUTransferBuffer(g->device, &(SDL_GPUTransferBufferCreateInfo){.usage = SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, .size = size});
    g->buffer_bytes = g->buffer && g->upload ? size : 0;
    return g->buffer_bytes != 0;
}

static bool gpu_size_targets(GooeyGpu *g, int w, int h) {
    if (g->w == w && g->h == h) return true;
    for (int i = 0; i < g->pass_count; i++) {
        if (g->passes[i].target) SDL_ReleaseGPUTexture(g->device, g->passes[i].target);
        g->passes[i].target = SDL_CreateGPUTexture(g->device, &(SDL_GPUTextureCreateInfo){.type = SDL_GPU_TEXTURETYPE_2D, .format = gpu_target_format(g, i), .usage = SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | SDL_GPU_TEXTUREUSAGE_SAMPLER, .width = (Uint32)w, .height = (Uint32)h, .layer_count_or_depth = 1, .num_levels = 1});
        if (!g->passes[i].target) return false;
    }
    if (g->download) SDL_ReleaseGPUTransferBuffer(g->device, g->download);
    g->download = SDL_CreateGPUTransferBuffer(g->device, &(SDL_GPUTransferBufferCreateInfo){.usage = SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, .size = (Uint32)w * (Uint32)h * 4});
    if (!g->download) return false;
    g->w = w;
    g->h = h;
    return true;
}

/* Waits for the GPU, well under a millisecond for what this is for. If it can't, it says so and doesn't try again. */
bool gooey_gpu_render(GooeyGpu *g, GooeyPixels *into) {
    const size_t count = g->item_count;
    g->item_count = 0;
    if (atomic_load(&g->state) != GPU_READY || into->w == 0 || into->h == 0) return false;
    const Uint32 bytes = (Uint32)((count ? count : 1) * 4 * sizeof *g->items);
    if (!gpu_room_for_items(g, bytes) || !gpu_size_targets(g, into->w, into->h)) {
        atomic_store(&g->state, GPU_NONE);
        return false;
    }
    void *mapped = SDL_MapGPUTransferBuffer(g->device, g->upload, false);
    if (!mapped) {
        atomic_store(&g->state, GPU_NONE);
        return false;
    }
    if (count) memcpy(mapped, g->items, count * 4 * sizeof *g->items);
    SDL_UnmapGPUTransferBuffer(g->device, g->upload);
    SDL_GPUCommandBuffer *commands = SDL_AcquireGPUCommandBuffer(g->device);
    if (!commands) {
        atomic_store(&g->state, GPU_NONE);
        return false;
    }
    SDL_GPUCopyPass *copy = SDL_BeginGPUCopyPass(commands);
    SDL_UploadToGPUBuffer(copy, &(SDL_GPUTransferBufferLocation){.transfer_buffer = g->upload}, &(SDL_GPUBufferRegion){.buffer = g->buffer, .size = bytes}, false);
    SDL_EndGPUCopyPass(copy);
    SDL_PushGPUFragmentUniformData(commands, 0, g->uniforms, sizeof g->uniforms);
    for (int i = 0; i < g->pass_count; i++) {
        SDL_GPURenderPass *pass = SDL_BeginGPURenderPass(commands, &(SDL_GPUColorTargetInfo){.texture = g->passes[i].target, .load_op = SDL_GPU_LOADOP_CLEAR, .store_op = SDL_GPU_STOREOP_STORE}, 1, NULL);
        SDL_BindGPUGraphicsPipeline(pass, g->passes[i].pipeline);
        if (i > 0) SDL_BindGPUFragmentSamplers(pass, 0, &(SDL_GPUTextureSamplerBinding){.texture = g->passes[i - 1].target, .sampler = g->nearest}, 1);
        SDL_BindGPUFragmentStorageBuffers(pass, 0, &g->buffer, 1);
        SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
        SDL_EndGPURenderPass(pass);
    }
    copy = SDL_BeginGPUCopyPass(commands);
    SDL_DownloadFromGPUTexture(copy, &(SDL_GPUTextureRegion){.texture = g->passes[g->pass_count - 1].target, .w = (Uint32)into->w, .h = (Uint32)into->h, .d = 1}, &(SDL_GPUTextureTransferInfo){.transfer_buffer = g->download});
    SDL_EndGPUCopyPass(copy);
    SDL_GPUFence *fence = SDL_SubmitGPUCommandBufferAndAcquireFence(commands);
    if (!fence) {
        atomic_store(&g->state, GPU_NONE);
        return false;
    }
    SDL_WaitForGPUFences(g->device, true, &fence, 1);
    SDL_ReleaseGPUFence(g->device, fence);
    const void *pixels = SDL_MapGPUTransferBuffer(g->device, g->download, false);
    if (!pixels) {
        atomic_store(&g->state, GPU_NONE);
        return false;
    }
    memcpy(into->cells, pixels, (size_t)into->w * (size_t)into->h * sizeof *into->cells);
    SDL_UnmapGPUTransferBuffer(g->device, g->download);
    into->changed = true;
    return true;
}

void gooey_paint_mono(const SlString *text, double x, double y, int64_t font, int64_t color, int64_t line_height) {
    PaintOp *op = paint_add();
    fallbacks_cover(font, text->bytes);
    const size_t length = strlen(text->bytes);
    char *copy = frame_alloc(length + 1);
    memcpy(copy, text->bytes, length + 1);
    op->text = copy;
    op->x = (float)x;
    op->y = (float)y;
    op->font = font;
    op->color = color_of(color);
    op->line_height = (int)line_height;
}

int64_t gooey_image_state(const SlString *path) { return atomic_load_explicit(&image_of(path->bytes)->state, memory_order_acquire); }

/* An image that isn't ready is left out, and a kept picture it would have been in is drawn again once it is. */
static bool image_waits(const Image *image) {
    const int state = atomic_load_explicit(&image->state, memory_order_acquire);
    if (state == IMAGE_LOADING && current()->kept_open) current()->kept_open->waiting = true;
    return state != IMAGE_READY;
}

void gooey_paint_image(const SlString *path, double x, double y, double w, double h) {
    const Image *image = image_of(path->bytes);
    if (image_waits(image)) return;
    PaintOp *op = paint_add();
    op->x = (float)x;
    op->y = (float)y;
    op->w = (float)w;
    op->h = (float)h;
    op->image = image;
}

void gooey_paint_image_grey(const SlString *path, double x, double y, double w, double h) {
    const Image *image = image_of(path->bytes);
    if (image_waits(image)) return;
    PaintOp *op = paint_add();
    op->x = (float)x;
    op->y = (float)y;
    op->w = (float)w;
    op->h = (float)h;
    op->image = image;
    op->grey = true;
}

void gooey_paint_image_part(const SlString *path, double x, double y, double w, double h, double u0, double v0, double u1, double v1, int64_t ink, bool inked) {
    const Image *image = image_of(path->bytes);
    if (image_waits(image)) return;
    PaintOp *op = paint_add();
    op->x = (float)x;
    op->y = (float)y;
    op->w = (float)w;
    op->h = (float)h;
    op->image = image;
    op->part = true;
    op->u0 = (float)u0;
    op->v0 = (float)v0;
    op->u1 = (float)u1;
    op->v1 = (float)v1;
    op->inked = inked;
    op->color = color_of(ink);
}

void gooey_image_forget(const SlString *path) {
    const uint64_t hash = text_hash(path->bytes);
    for (Image *p = G.images; p; p = p->next) {
        if (!p->forgotten && p->hash == hash && strcmp(p->path, path->bytes) == 0) p->forgotten = true;
    }
}

/* Lets go of images that were forgotten and have been read, now that nothing drawn this frame can still point at them. */
static void images_sweep(void) {
    for (Image **link = &G.images; *link;) {
        Image *p = *link;
        if (!p->forgotten || atomic_load_explicit(&p->state, memory_order_acquire) == IMAGE_LOADING) {
            link = &p->next;
            continue;
        }
        *link = p->next;
        for (Sized *next; p->sized; p->sized = next) {
            next = p->sized->next;
            free(p->sized);
        }
        for (int i = 0; i < p->levels; i++) {
            free(p->level[i].pixels);
            free(p->ink[i]);
        }
        free(p->path);
        free(p);
    }
}

typedef struct {
    PaintOp *op; /* the lines or triangles whose points are coming */
    float lo_x, lo_y, hi_x, hi_y;
} Building_State;

static Building_State Building;

static void points_room(size_t more) {
    if (G.path_length + more <= G.path_room) return;
    size_t room = G.path_room ? G.path_room * 2 : 4096;
    while (room < G.path_length + more) room *= 2;
    G.path_points = must_alloc(realloc(G.path_points, room * 2 * sizeof *G.path_points));
    G.path_room = room;
}

/* Lines or triangles, whose points come from `gooey_paint_point` until `gooey_paint_points_end`. */
static void points_begin(int kind, int64_t color, double width) {
    PaintOp *op = paint_add();
    op->kind = kind;
    op->color = color_of(color);
    op->radius = (float)width;
    op->first = G.path_length;
    Building.op = op;
    Building.lo_x = Building.lo_y = INFINITY;
    Building.hi_x = Building.hi_y = -INFINITY;
}

void gooey_paint_lines(int64_t color, double width) { points_begin(PAINT_LINES, color, width); }

void gooey_paint_triangles(int64_t color) { points_begin(PAINT_TRIANGLES, color, 0); }

void gooey_paint_point(double x, double y) {
    if (!Building.op) return;
    points_room(1);
    G.path_points[G.path_length * 2] = (float)x;
    G.path_points[G.path_length * 2 + 1] = (float)y;
    G.path_length++;
    if (x < Building.lo_x) Building.lo_x = (float)x;
    if (x > Building.hi_x) Building.hi_x = (float)x;
    if (y < Building.lo_y) Building.lo_y = (float)y;
    if (y > Building.hi_y) Building.hi_y = (float)y;
}

void gooey_paint_break(bool closed) {
    if (!Building.op || Building.op->kind != PAINT_LINES) return;
    points_room(1);
    G.path_points[G.path_length * 2] = NAN;
    G.path_points[G.path_length * 2 + 1] = closed ? 1.0f : 0.0f;
    G.path_length++;
}

void gooey_paint_points_end(void) {
    PaintOp *op = Building.op;
    if (!op) return;
    Building.op = NULL;
    op->count = G.path_length - op->first;
    if (Building.lo_x > Building.hi_x) {
        op->count = 0;
        return;
    }
    op->x = Building.lo_x;
    op->y = Building.lo_y;
    op->w = Building.hi_x - Building.lo_x;
    op->h = Building.hi_y - Building.lo_y;
    op->hash = hash_mix(HASH_START, G.path_points + op->first * 2, op->count * 2 * sizeof *G.path_points);
}

bool gooey_paint_kept_begin(int64_t key, int64_t ground) {
    Surface *s = current();
    Kept *k = kept_find(s, key);
    if (!k) {
        k = must_alloc(calloc(1, sizeof *k));
        k->key = key;
        k->gen = ++G.kept_gen;
        k->next = s->kept;
        s->kept = k;
    }
    k->frame = G.frame_no;
    PaintOp *op = paint_add();
    op->kind = PAINT_KEPT;
    op->key = key;
    op->gen = k->gen;
    op->color = color_of(ground);
    const bool have = k->picture != NULL;
    if (!have) s->kept_open = op;
    return have;
}

void gooey_paint_kept_end(void) { current()->kept_open = NULL; }

static void kept_free_all(Surface *s) {
    for (Kept *next; s->kept; s->kept = next) {
        next = s->kept->next;
        kept_free(s->kept);
    }
}

/* The pictures a surface kept that this frame didn't declare. */
static void kept_sweep(Surface *s) {
    for (Kept **link = &s->kept; *link;) {
        Kept *k = *link;
        if (k->frame == G.frame_no) {
            link = &k->next;
            continue;
        }
        *link = k->next;
        kept_free(k);
    }
}

double gooey_mono_cell(int64_t font) {
    font_open(font);
    return (double)G.cells[font_face(font)][font_pixels(font)] / (double)scale_now();
}

void gooey_icon(int64_t icon, double size, int64_t color, double stroke) {
    Surface *s = current();
    Clay__OpenElement();
    Clay_ElementDeclaration d = {0};
    element_open(s, false, &d);
    G.icons = ICONS;
    d.layout.sizing.width = d.layout.sizing.height = CLAY_SIZING_FIXED((float)size);
    d.backgroundColor = color_of(color);
    d.custom.customData = (void *)(intptr_t)((icon + 1) | (lround(stroke * 16.0) << 8));
    Clay__ConfigureOpenElement(d);
    gooey_box_close();
}

/* Clay holds on to text until the frame is drawn, and Sloppy only lends it for the call, so frames keep their own copy. */
static char *frame_alloc(size_t size) {
    TextBlock *block = G.text;
    const size_t start = block ? (block->used + 7) & ~(size_t)7 : 0; /* so a `Paint` can go here too */
    if (!block || start + size > block->cap) {
        const size_t cap = size > (1 << 16) ? size : (1 << 16);
        block = must_alloc(malloc(sizeof *block + cap));
        *block = (TextBlock){.next = G.text, .cap = cap};
        G.text = block;
        block->used = size;
        return block->bytes;
    }
    block->used = start + size;
    return block->bytes + start;
}

static void add_text(Clay_String text, int64_t font, int64_t color, int64_t line_height, Clay_TextElementConfigWrapMode wrap, uint8_t shorten) {
    Clay_TextElementConfig config = {.fontId = (uint16_t)font, .fontSize = (uint16_t)font_size(font), .lineHeight = (uint16_t)line_height, .textColor = color_of(color), .wrapMode = wrap, .shorten = shorten};
    Clay_TextElementConfig *stored = Clay__StoreTextElementConfig(config);
    Surface *s = current();
    /* Past the limit on boxes every text gets one shared config, which mustn't link to itself. It's all blank then anyway. */
    if (s->stack[s->depth].baseline && stored != s->stack[s->depth].line) {
        TTF_Font *opened = font_open(font); /* its cap height isn't known before this */
        const int height = line_height ? to_pixels((int)line_height) : TTF_GetFontHeight(opened);
        const int above = height / 2 + height % 2 + G.caps[font_face(font)][font_pixels(font)] / 2;
        if (above > s->stack[s->depth].above) s->stack[s->depth].above = above;
        stored->userData = s->stack[s->depth].line;
        s->stack[s->depth].line = stored;
    }
    Clay__OpenTextElement(text, stored);
}

static void text_with(const char *text, int64_t font, int64_t color, int64_t line_height, Clay_TextElementConfigWrapMode wrap, uint8_t shorten) {
    current();
    fallbacks_cover(font, text);
    if (shorten) fallbacks_cover(font, ELLIPSIS);
    const size_t len = strlen(text);
    char *copy = frame_alloc(len + 1);
    memcpy(copy, text, len + 1);
    add_text((Clay_String){.length = (int32_t)len, .chars = copy}, font, color, line_height, wrap, shorten);
}

void gooey_text(const SlString *text, int64_t font, int64_t color, int64_t line_height) {
    text_with(text->bytes, font, color, line_height, CLAY_TEXT_WRAP_NONE, 0);
}

/*
 * Text that's as wide as the room the layout gives it: `where` is 1 to cut it at its end and 2 in its middle. It's laid out as wide as it
 * is when there's room, and gives way first when there isn't, to nothing if need be; `shorten_texts` then cuts it to what it was given.
 */
void gooey_text_shorten(const SlString *text, int64_t font, int64_t color, int64_t line_height, int64_t where) {
    text_with(text->bytes, font, color, line_height, CLAY_TEXT_WRAP_NONE, where == 2 ? 2 : 1);
}

/* Clay breaks it at spaces to fit the given width, and at line breaks; each line is its own piece of text. */
void gooey_paragraph(const SlString *text, int64_t font, int64_t color, int64_t line_height) {
    text_with(text->bytes, font, color, line_height, CLAY_TEXT_WRAP_WORDS, 0);
}

void gooey_text_fit(const SlString *text, int64_t font, int64_t color, int64_t max_width, int64_t line_height) {
    current();
    fallbacks_cover(font, text->bytes);
    const size_t total = strlen(text->bytes);
    const int room = to_pixels((int)max_width);
    int width = run_width(font, text->bytes, total);
    if (width <= room) {
        gooey_text(text, font, color, line_height);
        return;
    }
    TTF_Font *f = font_open(font);
    const int ellipsis = run_width(font, "...", 3);
    size_t keep = 0;
    int measured = 0;
    if (G.pictures) {
        for (size_t next; keep < total && run_width(font, text->bytes, next = keep + rune_length(text->bytes + keep, total - keep)) <= room - ellipsis;) keep = next;
    } else if (room > ellipsis) { /* SDL_ttf reads 0 as no limit */
        TTF_MeasureString(f, text->bytes, total, room - ellipsis, &measured, &keep);
    }
    while (keep > 0 && ((unsigned char)text->bytes[keep] & 0xC0) == 0x80) keep--;
    char *copy = frame_alloc(keep + 4);
    memcpy(copy, text->bytes, keep);
    memcpy(copy + keep, "...", 4);
    add_text((Clay_String){.length = (int32_t)keep + 3, .chars = copy}, font, color, line_height, CLAY_TEXT_WRAP_NONE, 0);
}

static int64_t text_width(const char *text, int64_t font) {
    fallbacks_cover(font, text);
    return (int64_t)lroundf((float)run_width(font, text, strlen(text)) / scale_now());
}

int64_t gooey_text_width(const SlString *text, int64_t font) { return text_width(text->bytes, font); }

/*
 * A `UiTest` drives the frame loop itself, with the replay's lines given one at a time, and sees what's on screen two ways: each piece of text a frame
 * showed, and each interactive box that said what it is, as a role, a name and a value, with where it was in points. Nothing a clip hid counts. Only a
 * test or a replay keeps either, so nothing else pays for them. `tree` writes them out, as accessibility tools would read the screen.
 */
typedef struct TestText {
    char *text;
    int64_t font;
    bool mono;
    float x, y, w, h;     /* all of it, which is where its characters are */
    float sx, sy, sw, sh; /* the part a clip didn't hide */
} TestText;

enum { NODE_FOCUSED = 1, NODE_DISABLED = 2, NODE_SELECTED = 4 };

typedef struct TestNode {
    uint32_t id;
    char *role, *name, *value;
    int states;
    float x, y, w, h;
} TestNode;

struct GooeyTest {
    int unused;
};

static bool recording(void) { return G.test || G.replay_count > 0; }

bool gooey_recording(void) { return recording(); }

static void test_texts_free(Surface *s) {
    for (int i = 0; i < s->text_count; i++) free(s->texts[i].text);
    free(s->texts);
    s->texts = NULL;
    s->text_count = s->texts_room = 0;
    test_nodes_clear(s);
    free(s->nodes);
    s->nodes = NULL;
    s->nodes_room = 0;
}

static void test_nodes_clear(Surface *s) {
    for (int i = 0; i < s->node_count; i++) {
        free(s->nodes[i].role);
        free(s->nodes[i].name);
        free(s->nodes[i].value);
    }
    s->node_count = 0;
}

void gooey_describe(int64_t id, const SlString *role, const SlString *name, const SlString *value, int64_t states) {
    if (!recording()) return;
    Surface *s = current();
    if (s->node_count == s->nodes_room) {
        s->nodes_room = s->nodes_room ? s->nodes_room * 2 : 32;
        s->nodes = must_alloc(realloc(s->nodes, sizeof *s->nodes * (size_t)s->nodes_room));
    }
    s->nodes[s->node_count++] = (TestNode){(uint32_t)id, must_alloc(strdup(role->bytes)), must_alloc(strdup(name->bytes)), must_alloc(strdup(value->bytes)), (int)states, 0, 0, 0, 0};
}

/* The same for the next box, which isn't one that's interacted with, such as a row or a cell: its place is kept, though nothing can press it. */
void gooey_describe_next(const SlString *role, const SlString *name, const SlString *value, int64_t states) {
    if (!recording()) return;
    Surface *s = current();
    s->next_kept = true;
    gooey_describe(child_id(s->stack[s->depth].hash, s->stack[s->depth].children), role, name, value, states);
}

static Clay_BoundingBox box_within(Clay_BoundingBox a, Clay_BoundingBox b) {
    const float x0 = a.x > b.x ? a.x : b.x, y0 = a.y > b.y ? a.y : b.y;
    const float x1 = a.x + a.width < b.x + b.width ? a.x + a.width : b.x + b.width, y1 = a.y + a.height < b.y + b.height ? a.y + a.height : b.y + b.height;
    return (Clay_BoundingBox){x0, y0, x1 > x0 ? x1 - x0 : 0, y1 > y0 ? y1 - y0 : 0};
}

static void test_add(Surface *s, const char *text, size_t length, int64_t font, bool mono, Clay_BoundingBox box, Clay_BoundingBox clip) {
    const Clay_BoundingBox seen = box_within(box, clip);
    if (seen.width <= 0 || seen.height <= 0 || length == 0) return;
    if (s->text_count == s->texts_room) {
        s->texts_room = s->texts_room ? s->texts_room * 2 : 64;
        s->texts = must_alloc(realloc(s->texts, sizeof *s->texts * (size_t)s->texts_room));
    }
    char *copy = must_alloc(malloc(length + 1));
    memcpy(copy, text, length);
    copy[length] = 0;
    s->texts[s->text_count++] = (TestText){copy, font, mono, box.x, box.y, box.width, box.height, seen.x, seen.y, seen.width, seen.height};
}

static int columns_of(const char *text, size_t length) {
    int columns = 0;
    while (length > 0) columns += (int)gooey_rune_columns(SDL_StepUTF8(&text, &length));
    return columns;
}

/* After layout, with this frame's boxes where `hit_of` finds them, already cut down to what clips them. */
static void test_record(Surface *s, Clay_RenderCommandArray commands) {
    for (int i = 0; i < s->text_count; i++) free(s->texts[i].text);
    s->text_count = 0;
    Clay_BoundingBox clips[MAX_DEPTH];
    int depth = 0;
    clips[0] = (Clay_BoundingBox){0, 0, (float)s->width, (float)s->height};
    for (int32_t i = 0; i < commands.length; i++) {
        const Clay_RenderCommand *c = Clay_RenderCommandArray_Get(&commands, i);
        const Clay_BoundingBox clip = clips[depth];
        switch (c->commandType) {
        case CLAY_RENDER_COMMAND_TYPE_SCISSOR_START:
            if (depth + 1 < MAX_DEPTH) clips[++depth] = box_within(c->boundingBox, clip);
            break;
        case CLAY_RENDER_COMMAND_TYPE_SCISSOR_END:
            if (depth > 0) depth--;
            break;
        case CLAY_RENDER_COMMAND_TYPE_TEXT: {
            const Clay_StringSlice t = c->renderData.text.stringContents;
            test_add(s, t.chars, (size_t)t.length, c->renderData.text.fontId, false, c->boundingBox, clip);
        } break;
        case CLAY_RENDER_COMMAND_TYPE_CUSTOM:
            if (!is_icon(c->renderData.custom.customData)) {
                const Paint *paint = c->renderData.custom.customData;
                const Clay_BoundingBox inside = box_within(c->boundingBox, clip);
                for (const PaintOp *op = paint->first; op; op = op->next) {
                    if (!op->text) continue;
                    const size_t length = strlen(op->text);
                    const float w = (float)columns_of(op->text, length) * (float)gooey_mono_cell(op->font);
                    test_add(s, op->text, length, op->font, true, (Clay_BoundingBox){c->boundingBox.x + op->x, c->boundingBox.y + op->y, w, (float)op->line_height}, inside);
                }
            }
            break;
        default:
            break;
        }
    }
    for (int i = 0; i < s->node_count; i++) {
        TestNode *n = &s->nodes[i];
        const Item *item = NULL;
        for (int j = 0; j < s->hit_count && !item; j++) {
            if (s->hits[j].id == n->id) item = &s->hits[j];
        }
        if (item) {
            n->x = item->x;
            n->y = item->y;
            n->w = item->w;
            n->h = item->h;
        }
        if (n->id == s->focus) n->states |= NODE_FOCUSED;
    }
    G.test_hash = hash_mix(G.test_hash, s->name, strlen(s->name));
    const uint64_t drawn = hash_commands(commands);
    G.test_hash = hash_mix(G.test_hash, &drawn, sizeof drawn);
}

static bool node_seen(const TestNode *n) { return n->w > 0 && n->h > 0; }

/* What the next search looks inside, from `gooey_test_within`: a box with this role and name, or everywhere if there's no role. */
static struct {
    char role[32];
    char name[256];
} W;

/* Where a search can find things: everywhere, when `s` is NULL and `none` isn't set, or inside a box on `s`. */
typedef struct {
    const Surface *s;
    bool none;
    float x, y, w, h;
} Region;

static bool in_region(const Region *r, const Surface *s, float x, float y, float w, float h) {
    if (r->none) return false;
    if (!r->s) return true;
    const float cx = x + w / 2, cy = y + h / 2;
    return s == r->s && cx >= r->x && cx < r->x + r->w && cy >= r->y && cy < r->y + r->h;
}

static const TestNode *test_find_node(const char *role, const char *needle, int64_t nth, Surface **on, const Region *r, bool exact_only);

static Region test_region(void) {
    if (!W.role[0]) return (Region){0};
    Surface *s;
    const TestNode *n = test_find_node(W.role, W.name, 0, &s, &(Region){0}, true);
    if (!n) return (Region){.none = true};
    return (Region){s, false, n->x, n->y, n->w, n->h};
}

void gooey_test_within(GooeyTest *t, const SlString *role, const SlString *name) {
    (void)t;
    SDL_strlcpy(W.role, role->bytes, sizeof W.role);
    SDL_strlcpy(W.name, name->bytes, sizeof W.name);
}

/* The `nth` piece of text last frame showed with `needle` in it, counting every surface in the order they were declared, and the surface it's on. */
static const TestText *test_find(const char *needle, int64_t nth, Surface **on, const Region *r) {
    for (Surface *s = G.surfaces; s; s = s->next) {
        if (s->frame != G.frame_no) continue;
        for (int i = 0; i < s->text_count; i++) {
            const TestText *x = &s->texts[i];
            if (strstr(x->text, needle) && in_region(r, s, x->sx, x->sy, x->sw, x->sh) && nth-- == 0) {
                *on = s;
                return &s->texts[i];
            }
        }
    }
    return NULL;
}

/* The same for a box that said it's a `role` with `needle` in its name. An exact name comes before one that only contains it, unless only that will do. */
static const TestNode *test_find_node(const char *role, const char *needle, int64_t nth, Surface **on, const Region *r, bool exact_only) {
    for (int exact = 1; exact >= (exact_only ? 1 : 0); exact--) {
        int64_t left = nth;
        for (Surface *s = G.surfaces; s; s = s->next) {
            if (s->frame != G.frame_no) continue;
            for (int i = 0; i < s->node_count; i++) {
                const TestNode *n = &s->nodes[i];
                if (!node_seen(n) || strcmp(n->role, role) != 0 || !in_region(r, s, n->x, n->y, n->w, n->h)) continue;
                if (exact ? strcmp(n->name, needle) != 0 : !strstr(n->name, needle)) continue;
                if (left-- == 0) {
                    *on = s;
                    return n;
                }
            }
        }
    }
    return NULL;
}

/* How far into a piece of text its first `length` bytes reach, in points. */
static float test_reach(Surface *s, const TestText *t, size_t length) {
    if (t->mono) return (float)columns_of(t->text, length) * (float)gooey_mono_cell(t->font);
    char *prefix = must_alloc(strndup(t->text, length));
    Surface *was = G.current;
    G.current = s;
    const float reach = (float)text_width(prefix, t->font);
    G.current = was;
    free(prefix);
    return reach;
}

/* What's been taken can go, between frames, so a long test doesn't keep every frame it ran. */
static void test_compact(void) {
    if (G.in_frame || G.replay_position < G.replay_count) return;
    replay_free();
    G.replay = NULL;
    G.replay_count = G.replay_position = 0;
    G.line = NULL;
}

GooeyTest *gooey_test_open(void) {
    if (G.test) {
        fprintf(stderr, "gooey: only one UiTest can be open at a time\n");
        exit(1);
    }
    G.test = true;
    gooey_open();
    return must_alloc(calloc(1, sizeof(GooeyTest)));
}

void gooey_test_close(GooeyTest *t) {
    gooey_close();
    free(G.test_screen);
    free(G.test_error);
    /* Everything's been let go, so what's left starts as a program does, for the next test. */
    memset(&G, 0, sizeof G);
    memset(&R, 0, sizeof R);
    R.x = R.y = -1;
    free(t);
}

static bool test_input(const char *line) {
    test_compact();
    char *copy = must_alloc(strdup(line));
    const bool read = replay_parse(copy);
    free(copy);
    return read;
}

bool gooey_test_input(GooeyTest *t, const SlString *line) {
    (void)t;
    return test_input(line->bytes);
}

void gooey_test_drop(GooeyTest *t, const SlString *path) {
    (void)t;
    for (Surface *s = G.surfaces; s; s = s->next) {
        if (s->options.window) {
            surface_add_drop(s, path->bytes);
            return;
        }
    }
}

bool gooey_test_dialog_open(GooeyTest *t) {
    (void)t;
    return dialog_latest >= 0 && !atomic_load(&dialogs[dialog_latest]->answered);
}

void gooey_test_dialog_path(GooeyTest *t, const SlString *path) {
    (void)t;
    dialog_add_path(dialogs[dialog_latest], path->bytes);
}

void gooey_test_dialog_answer(GooeyTest *t) {
    (void)t;
    atomic_store(&dialogs[dialog_latest]->answered, 1);
}

bool gooey_test_pending(GooeyTest *t) {
    (void)t;
    return G.replay_position < G.replay_count;
}

void gooey_test_wait_begin(GooeyTest *t) {
    (void)t;
    const char *patience = SDL_getenv("GOOEY_AWAIT_SECONDS");
    G.test_deadline = SDL_GetTicks() + (Uint64)(patience ? atoi(patience) : 10) * 1000;
}

bool gooey_test_waited_out(GooeyTest *t) {
    (void)t;
    return SDL_GetTicks() > G.test_deadline;
}

/* A frame on the clock as it stands, after a moment for what runs in real time. */
void gooey_test_still(GooeyTest *t) {
    (void)t;
    test_compact();
    SDL_Delay(1);
    R.still = true;
    replay_add(R.has_target ? R.target : NULL, R.scrim, R.x, R.y, R.down, false);
    R.still = false;
}

const char *gooey_test_error(GooeyTest *t) {
    (void)t;
    free(G.test_screen);
    G.test_screen = G.test_error;
    G.test_error = NULL;
    return G.test_screen ? G.test_screen : "";
}

bool gooey_test_open_now(void) { return G.test; }

/* Whether the last frame drew something new, or the program asked to go on working at once (`moreWork`), which a picture may not show yet:
   a map simplifying for another zoom draws the old one until it's done. */
bool gooey_test_changed(GooeyTest *t) {
    (void)t;
    return G.test_changed || (G.wake_next != 0 && G.wake_next <= G.time);
}

/* Where a piece of text or a box is, found by its text, or with a `role`, by its name: a point inside it, as `at` says, and its surface. False if nothing shows it. */
static bool test_point(const char *role, const char *needle, int64_t nth, int64_t at, Surface **s, float *x, float *y) {
    const Region r = test_region();
    if (role[0]) {
        const TestNode *n = test_find_node(role, needle, nth, s, &r, false);
        if (!n) return false;
        *x = n->x + n->w / 2;
        *y = n->y + n->h / 2;
        return true;
    }
    const TestText *found = test_find(needle, nth, s, &r);
    if (!found) return false;
    const size_t start = (size_t)(strstr(found->text, needle) - found->text), length = strlen(needle);
    const float left = test_reach(*s, found, start), right = test_reach(*s, found, start + length);
    *x = at >= 0 && (size_t)at <= length ? found->x + test_reach(*s, found, start + (size_t)at) + 1 : found->x + (left + right) / 2;
    /* Only where it can be seen, or the click lands on what's around a clip. */
    if (*x < found->sx) *x = found->sx;
    if (*x > found->sx + found->sw - 1) *x = found->sx + found->sw - 1;
    *y = found->sy + found->sh / 2;
    return true;
}

bool gooey_test_shows(GooeyTest *t, const SlString *role, const SlString *needle) {
    (void)t;
    Surface *s;
    float x, y;
    return test_point(role->bytes, needle->bytes, 0, -1, &s, &x, &y);
}

/*
 * Puts the pointer on the `nth` thing with `needle` in it: by its text, or, with a `role`, by its name. Text is pointed at in the middle of the needle, or, with `at` 0 or more,
 * just inside the left of that byte of it; a box in its middle. `how` is a replay verb that takes a place (`click`, `rightclick`, `middleclick`, `backclick`, `forwardclick`
 * or `move`), and `hold` is what's held for it.
 */
bool gooey_test_point(GooeyTest *t, const SlString *role, const SlString *needle, int64_t nth, int64_t at, const SlString *how, const SlString *hold) {
    (void)t;
    Surface *s;
    float x, y;
    if (!test_point(role->bytes, needle->bytes, nth, at, &s, &x, &y)) return false;
    if (strlen(s->name) >= sizeof R.target) {
        replay_fail("`%s` is too long a name for a replay to aim at", s->name);
        return false;
    }
    /* As `@name` would, with the pointer starting afresh on another surface. */
    if (!R.has_target || R.scrim || strcmp(R.target, s->name) != 0) {
        SDL_strlcpy(R.target, s->name, sizeof R.target);
        R.x = R.y = -1;
        R.down = false;
    }
    R.has_target = true;
    R.scrim = false;
    char line[256];
    if (hold->bytes[0]) {
        SDL_snprintf(line, sizeof line, "hold %s", hold->bytes);
        if (!test_input(line)) return false;
    }
    if (strcmp(how->bytes, "rightclick") == 0 || strcmp(how->bytes, "middleclick") == 0) {
        const char *button = how->bytes[0] == 'r' ? "right" : "middle";
        SDL_snprintf(line, sizeof line, "%sdown %.1f %.1f", button, x, y);
        if (!test_input(line)) return false;
        SDL_snprintf(line, sizeof line, "%sup %.1f %.1f", button, x, y);
    } else {
        SDL_snprintf(line, sizeof line, "%s %.1f %.1f", how->bytes, x, y);
    }
    if (!test_input(line)) return false;
    return !hold->bytes[0] || test_input("hold none");
}

/* What a box with this role and name says about itself, from last frame: its value, and its states as bits, or -1 if nothing shows it. */
const char *gooey_test_value(GooeyTest *t, const SlString *role, const SlString *needle, int64_t nth) {
    (void)t;
    Surface *s;
    const Region r = test_region();
    const TestNode *n = test_find_node(role->bytes, needle->bytes, nth, &s, &r, false);
    return n ? n->value : "";
}

int64_t gooey_test_states(GooeyTest *t, const SlString *role, const SlString *needle, int64_t nth) {
    (void)t;
    Surface *s;
    const Region r = test_region();
    const TestNode *n = test_find_node(role->bytes, needle->bytes, nth, &s, &r, false);
    return n ? n->states : -1;
}

typedef struct {
    char *bytes;
    size_t used, cap;
} TreeText;

static void tree_add(TreeText *out, const char *format, ...) {
    va_list args, again;
    va_start(args, format);
    va_copy(again, args);
    const int n = vsnprintf(NULL, 0, format, args);
    va_end(args);
    while (out->used + (size_t)n + 1 > out->cap) out->bytes = must_alloc(realloc(out->bytes, out->cap = out->cap ? out->cap * 2 : 256));
    vsnprintf(out->bytes + out->used, out->cap - out->used, format, again);
    va_end(again);
    out->used += (size_t)n;
}

/* Quoted, with line breaks, tabs, quotes and backslashes escaped as in a string literal, so each thing stays on its line. */
static void tree_quoted(TreeText *out, const char *text) {
    tree_add(out, "\"");
    for (const char *at = text; *at; at++) {
        if (*at == '\n') tree_add(out, "\\n");
        else if (*at == '\t') tree_add(out, "\\t");
        else if (*at == '"' || *at == '\\') tree_add(out, "\\%c", *at);
        else tree_add(out, "%c", *at);
    }
    tree_add(out, "\"");
}

static bool inside_node(const Surface *s, const TestText *x) {
    const float cx = x->sx + x->sw / 2, cy = x->sy + x->sh / 2;
    for (int i = 0; i < s->node_count; i++) {
        const TestNode *n = &s->nodes[i];
        if (node_seen(n) && cx >= n->x && cx < n->x + n->w && cy >= n->y && cy < n->y + n->h) return true;
    }
    return false;
}

/*
 * Where a replay line that names its target points: the middle of the one box that said it's that role (with no role, any role) with exactly that name, or the
 * one piece of text outside those that's exactly it; failing those, the one whose name or text contains it. None, or more than one, fails the replay, since a
 * click that could land on either says nothing.
 */
static void aim_at(const Aim *aim) {
    int found = 0;
    for (int exact = 1; exact >= 0 && found == 0; exact--) {
        for (Surface *s = G.surfaces; s; s = s->next) {
            if (s->frame != G.frame_no) continue;
            for (int i = 0; i < s->node_count; i++) {
                const TestNode *n = &s->nodes[i];
                if (!node_seen(n) || (aim->role[0] && strcmp(n->role, aim->role) != 0)) continue;
                if (exact ? strcmp(n->name, aim->name) != 0 : !strstr(n->name, aim->name)) continue;
                if (found++ == 0) {
                    G.aim_x = n->x + n->w / 2;
                    G.aim_y = n->y + n->h / 2;
                }
            }
            for (int i = 0; i < s->text_count && !aim->role[0]; i++) {
                const TestText *x = &s->texts[i];
                if (inside_node(s, x) || (exact ? strcmp(x->text, aim->name) != 0 : !strstr(x->text, aim->name))) continue;
                if (found++ == 0) {
                    G.aim_x = x->sx + x->sw / 2;
                    G.aim_y = x->sy + x->sh / 2;
                }
            }
        }
    }
    if (found == 1) return;
    if (found > 1) replay_fail("%d things are called `%s`%s%s, so a line can't point at one: say %sa longer name", found, aim->name, aim->role[0] ? " as a " : "", aim->role, aim->role[0] ? "" : "its role, or ");
    else replay_fail("nothing showing is called `%s`%s%s", aim->name, aim->role[0] ? " as a " : "", aim->role);
    /* In a test, which goes on, the rest of what was sent with it is dropped, and the pointer is nowhere, so nothing is clicked by mistake. */
    G.aim_x = G.aim_y = -1;
    G.replay_position = G.replay_count;
}

/*
 * What last frame showed, a line per thing: on each surface, the boxes that said what they are (role, name, value and states), then the text not
 * inside one of those, as `text`. Each line then gives where it is, in points from its surface's corner, and its size.
 */
static char *test_tree(void) {
    TreeText out = {0};
    tree_add(&out, "%s", "");
    for (Surface *s = G.surfaces; s; s = s->next) {
        if (s->frame != G.frame_no) continue;
        for (int i = 0; i < s->node_count; i++) {
            const TestNode *n = &s->nodes[i];
            if (!node_seen(n)) continue;
            tree_add(&out, "%s %s ", s->name, n->role);
            tree_quoted(&out, n->name);
            if (n->value[0]) {
                tree_add(&out, " = ");
                tree_quoted(&out, n->value);
            }
            if (n->states & NODE_FOCUSED) tree_add(&out, " focused");
            if (n->states & NODE_DISABLED) tree_add(&out, " disabled");
            if (n->states & NODE_SELECTED) tree_add(&out, " selected");
            tree_add(&out, "  %.0f,%.0f %.0fx%.0f\n", n->x, n->y, n->w, n->h);
        }
        for (int i = 0; i < s->text_count; i++) {
            const TestText *x = &s->texts[i];
            if (inside_node(s, x)) continue;
            tree_add(&out, "%s text ", s->name);
            tree_quoted(&out, x->text);
            tree_add(&out, "  %.0f,%.0f %.0fx%.0f\n", x->sx, x->sy, x->sw, x->sh);
        }
    }
    return out.bytes;
}

const char *gooey_test_tree(GooeyTest *t) {
    (void)t;
    free(G.test_screen);
    G.test_screen = test_tree();
    return G.test_screen;
}

/* What a surface last showed, as ARGB, which the caller frees: what reached a window, or the canvas. */
static SDL_Surface *test_picture(const Surface *s) {
    SDL_Surface *from = s->window && s->options.window ? window_reached(s) : s->drawn;
    return from ? SDL_ConvertSurface(from, SDL_PIXELFORMAT_ARGB8888) : NULL;
}

static char *test_path(const char *path, const char *ending) {
    const char *dir = SDL_getenv("SLOPPY_TEST_DIR");
    const size_t keep = strlen(path) - (ending && strlen(path) >= 4 && strcmp(path + strlen(path) - 4, ".png") == 0 ? 4 : 0);
    char *whole = NULL;
    if (SDL_asprintf(&whole, "%s%s%.*s%s", path[0] != '/' && dir ? dir : "", path[0] != '/' && dir ? "/" : "", (int)keep, path, ending ? ending : "") < 0) die("path");
    return whole;
}

/*
 * Whether the surface called `name`, or the first one, looks like the PNG at `golden`: a pixel differs if a channel is off by more than `within`, out of 255, and
 * no more than `share` of them can. A relative path is from the package `sloppy test` is testing. With GOOEY_BLESS set, the picture becomes the golden. Returns
 * "" if it matches; otherwise what's wrong, after writing what it drew beside the golden as `.actual.png`, and where it differs, in red, as `.diff.png`.
 */
const char *gooey_test_compare(GooeyTest *t, const SlString *name, const SlString *golden, int64_t within, double share) {
    (void)t;
    free(G.test_screen);
    G.test_screen = NULL;
    const Surface *s = NULL;
    for (const Surface *at = G.surfaces; at; at = at->next) {
        if (at->frame == G.frame_no && (name->bytes[0] ? strcmp(at->name, name->bytes) == 0 : at == G.first)) s = at;
    }
    if (!s) {
        SDL_asprintf(&G.test_screen, "there's no surface called `%s` to compare", name->bytes);
        return G.test_screen;
    }
    SDL_Surface *now = test_picture(s);
    if (!now) {
        SDL_asprintf(&G.test_screen, "`%s` hasn't drawn anything yet", s->name);
        return G.test_screen;
    }
    char *path = test_path(golden->bytes, NULL);
    if (SDL_getenv("GOOEY_BLESS")) {
        if (!SDL_SavePNG(now, path)) SDL_asprintf(&G.test_screen, "can't write %s: %s", path, SDL_GetError());
        SDL_DestroySurface(now);
        free(path);
        return G.test_screen ? G.test_screen : "";
    }
    SDL_Surface *loaded = SDL_LoadPNG(path);
    SDL_Surface *was = loaded ? SDL_ConvertSurface(loaded, SDL_PIXELFORMAT_ARGB8888) : NULL;
    if (loaded) SDL_DestroySurface(loaded);
    if (!was) {
        SDL_asprintf(&G.test_screen, "there's no picture at %s to compare with: run the test with GOOEY_BLESS=1 to make it, and look at it before keeping it", path);
    } else if (was->w != now->w || was->h != now->h) {
        SDL_asprintf(&G.test_screen, "%s is %dx%d, and `%s` is %dx%d", path, was->w, was->h, s->name, now->w, now->h);
    } else {
        SDL_Surface *diff = SDL_CreateSurface(now->w, now->h, SDL_PIXELFORMAT_ARGB8888);
        if (!diff) die("diff");
        long off = 0;
        int most = 0;
        for (int y = 0; y < now->h; y++) {
            const uint32_t *a = (const uint32_t *)((const uint8_t *)was->pixels + (size_t)y * (size_t)was->pitch);
            const uint32_t *b = (const uint32_t *)((const uint8_t *)now->pixels + (size_t)y * (size_t)now->pitch);
            uint32_t *d = (uint32_t *)((uint8_t *)diff->pixels + (size_t)y * (size_t)diff->pitch);
            for (int x = 0; x < now->w; x++) {
                int far = 0;
                for (int shift = 0; shift < 32; shift += 8) {
                    const int gap = abs((int)((a[x] >> shift) & 0xFF) - (int)((b[x] >> shift) & 0xFF));
                    if (gap > far) far = gap;
                }
                if (far > most) most = far;
                if (far > within) off++;
                const uint32_t dim = (((a[x] >> 16) & 0xFF) / 4 << 16) | (((a[x] >> 8) & 0xFF) / 4 << 8) | ((a[x] & 0xFF) / 4);
                d[x] = 0xFF000000u | (far > within ? 0xFF0000u : far > 0 ? 0xFFFF00u : dim);
            }
        }
        const long pixels = (long)now->w * now->h;
        if ((double)off > share * (double)pixels) {
            char *actual = test_path(golden->bytes, ".actual.png"), *where = test_path(golden->bytes, ".diff.png");
            const bool wrote = SDL_SavePNG(now, actual) && SDL_SavePNG(diff, where);
            SDL_asprintf(&G.test_screen, "%ld of %ld pixels (%.3f%%) are off by more than %d from %s, the most by %d. %s %s, and where it differs, in red, %s %s", off, pixels, 100.0 * (double)off / (double)pixels, (int)within, path, most,
                         wrote ? "What it drew is in" : "What it drew couldn't be written to", actual, wrote ? "is in" : "to", where);
            free(actual);
            free(where);
        }
        SDL_DestroySurface(diff);
    }
    if (was) SDL_DestroySurface(was);
    SDL_DestroySurface(now);
    free(path);
    return G.test_screen ? G.test_screen : "";
}

/* A pipe holds 64 KiB, but a command can make its own bigger, as GNU cat does, up to Linux's limit for anyone but root. */
enum { STREAM_QUEUE_LIMIT = 1 << 20, STREAM_LINE_LIMIT = 1 << 16, STREAM_PIPE_SIZE = 1 << 20, STREAM_FRAME_LINES = 1000, STREAM_GRACE_MS = 200, STREAM_KILL_WAIT_MS = 1000 };

/* A program can be started with SIGCHLD ignored, which it inherits through exec. Then no child can be waited for, so no exit code can be known. This is done
   before the first child, when nothing tells that from a program that ignored it itself, so that's undone too. What's set after that stays. */
static void children_can_be_waited_for(void) {
    struct sigaction now;
    if (sigaction(SIGCHLD, NULL, &now) == 0 && now.sa_handler == SIG_IGN) signal(SIGCHLD, SIG_DFL);
}

static void stream_wake(void) {
    atomic_store(&G.stream_pending, true);
    frame_loop_wake();
}

/* A line becomes a valid string whatever the other side sent, because Sloppy's strings are UTF-8 and a zero would end one. */
static void stream_push(Stream *s, const char *line, size_t length) {
    pthread_mutex_lock(&s->lock);
    const bool was_empty = s->head == s->used;
    if (s->used + length + 1 > s->cap && s->head > 0) {
        /* What's been read makes room first, or a stream that's read as fast as it writes would grow for ever. */
        memmove(s->queue, s->queue + s->head, s->used - s->head);
        s->used -= s->head;
        s->head = 0;
    }
    if (s->used + length + 1 > s->cap) {
        s->cap = (s->used + length + 1) * 2;
        s->queue = must_alloc(realloc(s->queue, s->cap));
    }
    s->used += copy_valid(s->queue + s->used, line, length);
    s->queue[s->used++] = 0;
    pthread_mutex_unlock(&s->lock);
    if (!s->directory) atomic_fetch_add(&G.stream_events, 1);
    if (was_empty) stream_wake();
}

static bool stream_full(Stream *s) {
    pthread_mutex_lock(&s->lock);
    const bool full = s->used - s->head >= STREAM_QUEUE_LIMIT;
    pthread_mutex_unlock(&s->lock);
    return full;
}

/* In a child, the descriptors above stderr, closed now or when it execs. Only async-signal-safe calls, since it runs after a fork. */
static void leave_open_only_the_first_three(bool now) {
#ifdef __linux__
    syscall(SYS_close_range, 3, ~0U, now ? 0 : CLOSE_RANGE_CLOEXEC); /* musl has no wrapper for it */
#else
    const int limit = getdtablesize();
    for (int fd = 3; fd < limit && fd < (1 << 16); fd++) {
        if (now) close(fd);
        else fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
#endif
}

/* macOS has no pipe2. Another thread's fork in between would leak these to its child, which is why a child closes everything it wasn't given. */
static int pipe_closed_on_exec(int fds[2]) {
    if (pipe(fds) < 0) return -1;
    fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    fcntl(fds[1], F_SETFD, FD_CLOEXEC);
    return 0;
}

/* In a child before it execs: any handler this program installed back to the default, as a signal before the exec would run it here, and then every signal let
   in. As `become` in sl_process.c has it. Only async-signal-safe calls. */
static void child_signals_reset(void) {
    for (int sig = 1; sig < NSIG; sig++) {
        struct sigaction now;
        if (sigaction(sig, NULL, &now) == 0 && now.sa_handler != SIG_DFL && now.sa_handler != SIG_IGN) signal(sig, SIG_DFL);
    }
    signal(SIGPIPE, SIG_DFL);
    signal(SIGCHLD, SIG_DFL); /* a shell waiting for what it started can't get an exit code otherwise */
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
}

/* Runs in the child, where only async-signal-safe calls are allowed. */
static void stream_exec(Stream *s, int output, int input, pid_t parent) {
#ifdef __linux__
    prctl(PR_SET_PDEATHSIG, SIGTERM); /* however the program dies, this doesn't outlive it. macOS has nothing like it, so there it lives on until it next writes */
#endif
    if (getppid() != parent) _exit(127); /* it already had */
    setpgid(0, 0);
    child_signals_reset();
    /* A program started with stdin closed gets a pipe as descriptor 0, so nothing below is safe until they're all clear of the first three. */
    int given[3] = {input >= 0 ? input : open("/dev/null", O_RDONLY), output, output};
    for (int i = 0; i < 3; i++) {
        if (given[i] >= 0 && given[i] < 3) given[i] = fcntl(given[i], F_DUPFD_CLOEXEC, 3);
    }
    for (int i = 0; i < 3; i++) {
        if (given[i] >= 0) dup2(given[i], i);
    }
    leave_open_only_the_first_three(true);
    execvp(s->argv[0], s->argv);
    static const char message[] = "gooey: can't run ";
    write(1, message, sizeof message - 1);
    write(1, s->argv[0], strlen(s->argv[0]));
    write(1, "\n", 1);
    _exit(127);
}

/* Nothing is written to it, so all it ever does is end, which shows this program has gone, however it went: nothing else has the write end. */
static int program_alive[2] = {-1, -1};

static void before_the_first_child(void) {
    children_can_be_waited_for();
    pipe_closed_on_exec(program_alive);
}

/*
 * The parent-death signal only reaches the command, so this waits in its group to stop everything else there too, the same way a stream is stopped. Being in
 * the group means the group's number can't go to another process while anyone is left to signal. It only stops for SIGKILL, the last step in stopping a stream,
 * so nothing has to tell it. It keeps nothing open but that pipe, or it would hold up whatever's reading this program's output.
 */
static pid_t stream_guard(pid_t group) {
    if (program_alive[0] < 0) return -1;
    const pid_t guard = fork();
    if (guard != 0) return guard;
    sigset_t all;
    sigfillset(&all);
    sigprocmask(SIG_SETMASK, &all, NULL);
    setpgid(0, group);
    if (getpgrp() != group) _exit(0); /* it can't be sure of the number from outside */
    dup2(program_alive[0], 0);
    close(1);
    close(2);
    leave_open_only_the_first_three(true);
#ifdef __linux__
    /* Goes around ASan's `prctl`, which takes a lock to note the thread's name: another thread can hold it at the fork, and then it's never released here. */
    syscall(SYS_prctl, PR_SET_NAME, "gooey guard");
#endif
    char nothing;
    while (read(0, &nothing, 1) < 0 && errno == EINTR) {}
    kill(-group, SIGTERM);
    struct timespec grace = {.tv_nsec = STREAM_GRACE_MS * 1000000L};
    nanosleep(&grace, NULL);
    kill(-group, SIGKILL);
    _exit(0);
}

static int stream_spawn(Stream *s, pid_t *pid, int *input) {
    static pthread_once_t first = PTHREAD_ONCE_INIT;
    pthread_once(&first, before_the_first_child); /* each stream has a thread */
    int fds[2], stdin_fds[2] = {-1, -1};
    if (pipe_closed_on_exec(fds) < 0) return -1;
    if (s->input && pipe_closed_on_exec(stdin_fds) < 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    const pid_t parent = getpid();
    *pid = fork();
    if (*pid == 0) stream_exec(s, fds[1], stdin_fds[0], parent);
    close(fds[1]);
    if (stdin_fds[0] >= 0) close(stdin_fds[0]);
    if (*pid < 0) {
        close(fds[0]);
        if (stdin_fds[1] >= 0) close(stdin_fds[1]);
        return -1;
    }
    setpgid(*pid, *pid); /* both sides, so a signal right after this can't miss the group */
    /* What a command that daemonizes leaves behind is meant to stay, for as long as it likes, so it has nothing waiting to stop it. */
    if (!s->daemonizes) {
        s->guard = stream_guard(*pid);
        if (s->guard > 0) setpgid(s->guard, *pid);
    }
    *input = stdin_fds[1];
    return fds[0];
}

static int stream_connect(Stream *s) {
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    int fd = -1;
    errno = ENAMETOOLONG;
    if (strlen(s->path) < sizeof address.sun_path) {
        strcpy(address.sun_path, s->path);
        fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd >= 0) {
            fcntl(fd, F_SETFD, FD_CLOEXEC);
            fcntl(fd, F_SETFL, O_NONBLOCK);
        }
        if (fd >= 0 && connect(fd, (struct sockaddr *)&address, sizeof address) < 0) {
            close(fd);
            fd = -1;
        }
    }
    return fd;
}

/* Splits what was read into lines. A last line with no end stays in `line` for the next read, up to a limit. */
static void stream_feed(Stream *s, const char *bytes, size_t count, char *line, size_t *line_length) {
    for (size_t i = 0; i < count; i++) {
        if (bytes[i] == '\n') {
            size_t n = *line_length;
            if (n > 0 && line[n - 1] == '\r') n--;
            stream_push(s, line, n);
            *line_length = 0;
        } else {
            if (*line_length == STREAM_LINE_LIMIT) {
                /* Too long, so it's split, but not in the middle of a character: its start goes with what's next. */
                size_t cut = *line_length;
                if (((unsigned char)bytes[i] & 0xC0) == 0x80) {
                    while (cut > STREAM_LINE_LIMIT - 3 && ((unsigned char)line[cut - 1] & 0xC0) == 0x80) cut--;
                    cut--;
                }
                stream_push(s, line, cut);
                *line_length -= cut;
                memmove(line, line + cut, *line_length);
            }
            line[(*line_length)++] = bytes[i];
        }
    }
}

static void stream_finish(Stream *s, int code) {
    pthread_mutex_lock(&s->lock);
    s->exit_code = code;
    s->finished = true;
    pthread_mutex_unlock(&s->lock);
    stream_wake();
}

/* A descriptor `poll` reports readable once this child has exited, or -1; then the end of its output has to stand in for that. */
static int child_watch(pid_t pid) {
#ifdef __linux__
    return (int)syscall(SYS_pidfd_open, pid, 0);
#else
    const int queue = kqueue();
    if (queue < 0) return -1;
    struct kevent exit_of;
    EV_SET(&exit_of, pid, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
    if (kevent(queue, &exit_of, 1, NULL, 0, NULL) != 0) {
        close(queue);
        return -1;
    }
    return queue;
#endif
}

/* To its group, and to it if it left: `kill(-pid)` doesn't reach one that moved to another group. */
static void signal_all(pid_t pid, int signal) {
    kill(-pid, signal);
    if (getpgid(pid) != pid) kill(pid, signal);
}

/* A child that's gone still holds its group's number until it's waited for, so this can't reach anyone else. */
static void stream_stop(pid_t pid, int output, int pidfd) {
    signal_all(pid, SIGTERM);
    /* It has this long to finish, and so does anything else still holding its output, which is how we'd know it's still going. */
    struct pollfd left[2] = {{.fd = output, .events = 0}, {.fd = pidfd, .events = POLLIN}};
    const Uint64 deadline = SDL_GetTicks() + STREAM_GRACE_MS;
    for (Uint64 now = SDL_GetTicks(); now < deadline && (left[0].fd >= 0 || left[1].fd >= 0); now = SDL_GetTicks()) {
        poll(left, 2, (int)(deadline - now));
        for (int i = 0; i < 2; i++) {
            if (left[i].revents) left[i].fd = -1;
        }
    }
    signal_all(pid, SIGKILL);
}

/* Its exit code, unless it can't be killed (it belongs to another user or is stuck in the kernel), which isn't worth hanging for. */
static int stream_wait(pid_t pid, int pidfd) {
    struct pollfd gone = {.fd = pidfd, .events = POLLIN};
    if (pidfd >= 0 && poll(&gone, 1, STREAM_KILL_WAIT_MS) == 0) return -1;
    int status = 0;
    pid_t got;
    while ((got = waitpid(pid, &status, 0)) < 0 && errno == EINTR) {}
    if (got < 0) return -1; /* the program set SIGCHLD to ignored after starting */
    return WIFEXITED(status) ? WEXITSTATUS(status) : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : -1;
}

/* Most file systems give each entry's type as they list it, and only a link has to be followed to find out. A name with a line break can't be one line, so it's left out. */
static void stream_list(Stream *s) {
    DIR *dir = opendir(s->directory);
    if (dir) {
        for (struct dirent *e; !atomic_load(&s->closing) && (e = readdir(dir));) {
            if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0 || strchr(e->d_name, '\n')) continue;
            bool is_directory = e->d_type == DT_DIR;
            if (e->d_type == DT_LNK || e->d_type == DT_UNKNOWN) {
                struct stat about;
                is_directory = fstatat(dirfd(dir), e->d_name, &about, 0) == 0 && S_ISDIR(about.st_mode);
            }
            char line[sizeof e->d_name + 1];
            const size_t length = strlen(e->d_name);
            memcpy(line, e->d_name, length);
            if (is_directory) line[length] = '/';
            stream_push(s, line, length + (is_directory ? 1 : 0));
        }
        closedir(dir);
    }
    stream_finish(s, dir ? 0 : 1);
    atomic_fetch_sub(&G.listings, 1);
    atomic_store(&s->thread_done, true);
}

static void *stream_thread(void *arg) {
    Stream *s = arg;
    if (s->directory) {
        stream_list(s);
        return NULL;
    }
    pid_t pid = -1;
    int input = -1;
    /* Writing to a command that's stopped reading shouldn't end the program. The signal this leaves waiting goes when the thread does. */
    sigset_t pipe_signal;
    sigemptyset(&pipe_signal);
    sigaddset(&pipe_signal, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &pipe_signal, NULL);
    const int fd = s->argv ? stream_spawn(s, &pid, &input) : s->path ? stream_connect(s) : -1;
    if (fd < 0) {
        char message[256];
        if (s->argv || s->path) snprintf(message, sizeof message, "gooey: can't %s %s: %s", s->argv ? "run" : "connect to", s->argv ? s->argv[0] : s->path, strerror(errno));
        else snprintf(message, sizeof message, "gooey: can't start this: it has a zero byte in an argument or path, which C would stop at");
        stream_push(s, message, strlen(message));
        stream_finish(s, -1);
        if (!s->argv && !s->path) atomic_fetch_sub(&G.listings, 1);
        atomic_store(&s->thread_done, true);
        atomic_fetch_add(&G.stream_events, 1);
        return NULL;
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    if (input >= 0) fcntl(input, F_SETFL, fcntl(input, F_GETFL) | O_NONBLOCK);
    size_t input_at = 0;
    const int pidfd = pid > 0 ? child_watch(pid) : -1;
    char *line = must_alloc(malloc(STREAM_LINE_LIMIT));
    size_t line_length = 0;
    char bytes[4096];
    bool at_end = false, child_gone = false;
    size_t after_gone = 0;

    while (!atomic_load(&s->closing)) {
        struct pollfd polled[4] = {
            {.fd = s->ctl, .events = POLLIN},
            {.fd = at_end || stream_full(s) ? -1 : fd, .events = POLLIN},
            {.fd = child_gone ? -1 : pidfd, .events = POLLIN},
            {.fd = input, .events = POLLOUT},
        };
        if (poll(polled, 4, -1) < 0 && errno != EINTR) break;
        if (polled[0].revents) {
            uint64_t ignored;
            read(s->ctl, &ignored, sizeof ignored);
        }
        if (polled[2].revents) child_gone = true;
        /* It may be writing as much as it's reading, so neither side can wait for the other. Once the input has all gone, its end is what the command's waiting for. */
        if (polled[3].revents) {
            const ssize_t n = write(input, s->input + input_at, s->input_left - input_at);
            if (n > 0) input_at += (size_t)n;
            if (input_at == s->input_left || (n < 0 && errno != EAGAIN && errno != EINTR)) {
                close(input);
                input = -1;
            }
        }
        bool empty = false;
        if (polled[1].revents || (child_gone && !at_end)) {
            /* Once the child has gone, what's in the pipe is all there'll be from it: something it left running may keep writing for ever. */
            while (!stream_full(s) && !empty && !at_end && after_gone < STREAM_PIPE_SIZE) {
                const ssize_t n = read(fd, bytes, sizeof bytes);
                if (n > 0) {
                    stream_feed(s, bytes, (size_t)n, line, &line_length);
                    if (child_gone) after_gone += (size_t)n;
                } else if (n == 0 || (errno != EAGAIN && errno != EINTR)) {
                    at_end = true;
                } else if (errno == EAGAIN) {
                    empty = true;
                }
            }
        }
        if (child_gone && (at_end || empty || after_gone >= STREAM_PIPE_SIZE)) break;
        if (at_end && (pid < 0 || pidfd < 0)) break;
    }

    const bool closing = atomic_load(&s->closing);
    if (!closing && line_length > 0) stream_push(s, line, line_length);
    free(line);
    int code = 0;
    if (pid > 0) {
        if (closing || !s->daemonizes) stream_stop(pid, fd, pidfd);
        code = stream_wait(pid, pidfd);
        while (s->guard > 0 && waitpid(s->guard, NULL, 0) < 0 && errno == EINTR) {}
    }
    if (pidfd >= 0) close(pidfd);
    if (input >= 0) close(input);
    close(fd);
    stream_finish(s, code);
    atomic_store(&s->thread_done, true);
    atomic_fetch_add(&G.stream_events, 1);
    return NULL;
}

static void stream_free(Stream *s) {
    pthread_join(s->thread, NULL);
    close(s->ctl);
    close(s->ctl_write);
    pthread_mutex_destroy(&s->lock);
    if (s->argv) {
        for (char **a = s->argv; *a; a++) free(*a);
        free(s->argv);
    }
    free(s->path);
    free(s->directory);
    free(s->input);
    free(s->queue);
    free(s->current);
    free(s);
}

static int64_t stream_start(char **argv, char *path, char *directory, bool daemonizes) {
    Stream *s = must_alloc(calloc(1, sizeof *s));
    s->id = ++G.next_stream_id;
    s->argv = argv;
    s->path = path;
    s->directory = directory;
    /* A refused one doesn't depend on anything outside either, and only needs its thread to get a turn, so a replay waits for it as for a directory; otherwise a busy machine could reach the frame that reads it first. */
    if (directory || (!argv && !path)) atomic_fetch_add(&G.listings, 1);
    s->daemonizes = daemonizes;
    s->input = G.stream_input;
    s->input_left = s->input ? strlen(s->input) : 0;
    G.stream_input = NULL;
    /* Neither end may block: there's only ever a need for one wake to be waiting, and reading takes up to a word's worth of them. */
    int ctl_ends[2] = {-1, -1};
    if (pipe_closed_on_exec(ctl_ends) == 0) {
        fcntl(ctl_ends[0], F_SETFL, O_NONBLOCK);
        fcntl(ctl_ends[1], F_SETFL, O_NONBLOCK);
    }
    s->ctl = ctl_ends[0];
    s->ctl_write = ctl_ends[1];
    pthread_mutex_init(&s->lock, NULL);
    if (s->ctl < 0 || pthread_create(&s->thread, NULL, stream_thread, s) != 0) {
        fprintf(stderr, "gooey: can't start a stream: %s\n", strerror(errno));
        exit(1);
    }
    s->next = G.streams;
    G.streams = s;
    return s->id;
}

void gooey_stream_input(const SlString *text) {
    free(G.stream_input);
    G.stream_input = must_alloc(strdup(text->bytes));
}

static void stream_arg(const char *arg) {
    G.args = must_alloc(realloc(G.args, sizeof(char *) * (size_t)(G.arg_count + 2)));
    G.args[G.arg_count++] = must_alloc(strdup(arg));
    G.args[G.arg_count] = NULL;
}

void gooey_stream_arg(const SlString *arg) { stream_arg(arg->bytes); }

int64_t gooey_stream_command(bool daemonizes) {
    if (G.arg_count == 0) stream_arg("");
    char **argv = G.args;
    G.args = NULL;
    G.arg_count = 0;
    return stream_start(argv, NULL, NULL, daemonizes);
}

/* Something C would have read only part of, and so run something else. It reads as a stream that couldn't start. */
int64_t gooey_stream_refused(void) { return stream_start(NULL, NULL, NULL, false); }

/*
 * Starts something that outlives this program and is forgotten at once: a session of its own, no parent-death signal, and /dev/null for
 * stdin, stdout and stderr, because a pipe back to here would kill it with SIGPIPE the first time it wrote after this program had gone.
 * False if it couldn't be run. It blocks only until the exec; a pipe that the exec closes carries the answer back.
 */
bool gooey_start_detached(void) {
    char **argv = G.args;
    G.args = NULL;
    G.arg_count = 0;
    bool started = false;
    int fds[2];
    if (argv && pipe_closed_on_exec(fds) == 0) {
        const pid_t child = fork();
        if (child == 0) {
            setsid();
            const pid_t second = fork();
            if (second > 0) _exit(0);
            if (second < 0) {
                write(fds[1], "!", 1);
                _exit(127);
            }
            child_signals_reset();
            const int nothing = open("/dev/null", O_RDWR);
            for (int fd = 0; fd < 3; fd++) dup2(nothing, fd);
            leave_open_only_the_first_three(false);
            execvp(argv[0], argv);
            write(fds[1], "!", 1);
            _exit(127);
        }
        close(fds[1]);
        if (child > 0) {
            while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
            char failed;
            ssize_t n;
            while ((n = read(fds[0], &failed, 1)) < 0 && errno == EINTR) {}
            started = n == 0;
        }
        close(fds[0]);
    }
    for (char **a = argv; a && *a; a++) free(*a);
    free(argv);
    return started;
}

int64_t gooey_stream_socket(const SlString *path) { return stream_start(NULL, must_alloc(strdup(path->bytes)), NULL, false); }

int64_t gooey_stream_directory(const SlString *path) { return stream_start(NULL, NULL, must_alloc(strdup(path->bytes)), false); }

static Stream *stream_find(int64_t id) {
    for (Stream *s = G.streams; s; s = s->next) {
        if (s->id == id) return s;
    }
    return NULL;
}

const char *gooey_stream_next(int64_t id) {
    Stream *s = stream_find(id);
    if (!s) return NULL;
    /* However fast it writes, a frame only takes so many. The rest wait for the next frame, which this asks for. */
    if (s->drain_frame != G.frame_no) {
        s->drain_frame = G.frame_no;
        s->drained = 0;
    }
    pthread_mutex_lock(&s->lock);
    const char *line = NULL;
    if (s->head < s->used) {
        if (s->drained++ >= STREAM_FRAME_LINES) {
            atomic_store(&G.stream_pending, true);
        } else {
            const bool was_full = s->used - s->head >= STREAM_QUEUE_LIMIT;
            const size_t length = strlen(s->queue + s->head);
            free(s->current);
            s->current = must_alloc(malloc(length + 1));
            memcpy(s->current, s->queue + s->head, length + 1);
            s->head += length + 1;
            line = s->current;
            if (was_full && s->used - s->head < STREAM_QUEUE_LIMIT) {
                const uint64_t one = 1;
                write(s->ctl_write, &one, sizeof one);
            }
        }
    }
    pthread_mutex_unlock(&s->lock);
    return line;
}

int64_t gooey_stream_exit(int64_t id) {
    Stream *s = stream_find(id);
    if (!s) return -1;
    pthread_mutex_lock(&s->lock);
    const int64_t code = s->finished && s->head == s->used ? s->exit_code : -2;
    pthread_mutex_unlock(&s->lock);
    return code;
}

void gooey_stream_close(int64_t id) {
    for (Stream **link = &G.streams; *link; link = &(*link)->next) {
        Stream *s = *link;
        if (s->id != id) continue;
        *link = s->next;
        s->next = G.closing_streams;
        G.closing_streams = s;
        atomic_store(&s->closing, true);
        const uint64_t one = 1;
        write(s->ctl_write, &one, sizeof one);
        return;
    }
}

/* A closed stream's thread may take a moment to stop what it ran, which the frame loop doesn't wait for. */
static void streams_reap(void) {
    for (Stream **link = &G.closing_streams; *link;) {
        Stream *s = *link;
        if (atomic_load(&s->thread_done)) {
            *link = s->next;
            stream_free(s);
        } else {
            link = &s->next;
        }
    }
}

static void streams_close_all(void) {
    while (G.streams) gooey_stream_close(G.streams->id);
    while (G.closing_streams) {
        Stream *s = G.closing_streams;
        G.closing_streams = s->next;
        stream_free(s);
    }
}

int64_t gooey_str_prev(const SlString *text, int64_t at) {
    if (at <= 0) return 0;
    at--;
    while (at > 0 && ((unsigned char)text->bytes[at] & 0xC0) == 0x80) at--;
    return at;
}

int64_t gooey_str_next(const SlString *text, int64_t at) {
    const size_t len = strlen(text->bytes);
    return (size_t)at >= len ? (int64_t)len : at + (int64_t)rune_length(text->bytes + at, len - (size_t)at);
}

/* A word is letters, digits, `_` and anything past ASCII, so `public.orders` is two words and a mark, as an editor moves; every byte of
 * a character past ASCII is a word's, so a word's edge is never inside one. */
enum { CHAR_WORD, CHAR_SPACE, CHAR_MARK };

static int char_class(unsigned char c) {
    if (c >= 0x80 || c == '_' || (c >= '0' && c <= '9') || ((c | 0x20) >= 'a' && (c | 0x20) <= 'z')) return CHAR_WORD;
    return c == ' ' || c == '\t' ? CHAR_SPACE : CHAR_MARK;
}

/* Back past any space, then over a run of word characters, or of marks. */
int64_t gooey_str_word_start(const SlString *text, int64_t at) {
    while (at > 0 && char_class((unsigned char)text->bytes[at - 1]) == CHAR_SPACE) at--;
    if (at == 0) return 0;
    const int kind = char_class((unsigned char)text->bytes[at - 1]);
    while (at > 0 && char_class((unsigned char)text->bytes[at - 1]) == kind) at--;
    return at;
}

int64_t gooey_str_word_end(const SlString *text, int64_t at) {
    const int64_t len = (int64_t)strlen(text->bytes);
    while (at < len && char_class((unsigned char)text->bytes[at]) == CHAR_SPACE) at++;
    if (at == len) return len;
    const int kind = char_class((unsigned char)text->bytes[at]);
    while (at < len && char_class((unsigned char)text->bytes[at]) == kind) at++;
    return at;
}
