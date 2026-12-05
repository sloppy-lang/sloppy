/*
 * The smallest compositor SDL's Wayland backend will talk to, with layer shell, xdg-shell's windows and viewporter, so real wl_pointer and
 * wl_keyboard events on its own socket can drive Gooey. It shows nothing, and it proves what SDL and Gooey do with these events, not what
 * Hyprland sends. A frame callback is answered at the refresh after its commit, as a compositor showing the surface would.
 *
 * It reads lines from stdin, each one or more commands separated by `;`. Everything on a line reaches the client in one flush, so SDL sees
 * it as a batch, and every line gets one line back on stdout. A commit that changes a layer surface's size, anchor or margins gets a
 * configure, as from a real compositor, and an input region takes effect at the commit after it's set.
 *
 *   q NAME                what's known about the newest layer surface with this namespace, or window with this title: its buffer's size,
 *                         how many commits had a buffer of another size than the last configure said, and its input region
 *   enter NAME X Y        the pointer moves onto it, leaving wherever it was
 *   move X Y, down, up, leave, wheel N
 *   focus NAME            the keyboard moves to it
 *   key CODE              a press and release of an evdev key code
 *   configure NAME W H, close NAME
 *   hold, release         keep configures back, and send them
 *   autoclose NAME        closes every surface with this namespace as soon as it commits
 *   zeroscrims            configure scrims as 0x0
 *   output NAME, unplug NAME
 *   refresh HZ            how often frame callbacks are answered: 60 a second until this is given, whatever the output's mode says
 *   exit
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include <wayland-server.h>
#include <xkbcommon/xkbcommon.h>

#include "viewporter-server.h"
#include "wlr-layer-shell-server.h"
#include "xdg-shell-server.h"

typedef struct Output {
    struct wl_global *global;
    const char *name;
    bool gone;
} Output;

typedef struct Layer Layer;

/* What's been added to a region, as rectangles; it keeps the first few. */
typedef struct Region {
    int count;
    int rects[8][4];
} Region;

typedef struct Surface {
    struct wl_resource *resource, *buffer, *pending;
    struct wl_listener buffer_gone;
    bool attached, input_empty;
    bool input_asked;        /* set_input_region came since the last commit, with `input_next` */
    Region input, input_next; /* count -1 for all of it, the default until one is set */
    int commits;
    int mismatched;          /* commits of a buffer that isn't the size the last configure said */
    Layer *layer;
    struct wl_list frames; /* callbacks asked for, waiting for a commit */
} Surface;

/* A layer surface, or a window, which is an xdg_toplevel named by its title. */
struct Layer {
    Layer *next;
    struct wl_resource *resource, *xdg, *toplevel;
    Surface *surface;
    Output *output;
    char name[128];
    uint32_t width, height, anchor;
    int32_t exclusive, margin[4];
    int keyboard;
    uint32_t told_w, told_h; /* what the last configure said */
    bool sent, acked, closed;
    bool changed; /* its size, anchor or margins changed since it was last configured, so a commit sends a configure */
};

typedef struct Count {
    char name[128];
    int made;
} Count;

static struct wl_display *display;
static struct wl_resource *pointer, *keyboard, *pointer_on, *keyboard_on;
static Output outputs[8];
static int output_count;
static Layer *layers;
static Count counts[64];
static const char *keymap;
static bool holding, zero_scrims;
static char autoclose[128];
static const int OUTPUT_W = 1440, OUTPUT_H = 900;
static struct wl_list frames_due; /* callbacks whose commit has come, for the next refresh */
static struct wl_event_source *refresh_timer;
static int refresh_hz = 60;
static long long next_refresh_ns;

static void nothing(struct wl_client *c, struct wl_resource *r) { (void)c; (void)r; }
static void destroy(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }

static Count *count_of(const char *name) {
    const int room = sizeof counts / sizeof counts[0];
    int i = 0;
    while (i < room && counts[i].name[0] && strcmp(counts[i].name, name) != 0) i++;
    if (i == room) {
        fprintf(stderr, "fake_wayland: %s would be surface name number %d, and this only keeps count of %d.\n", name, room + 1, room);
        exit(1);
    }
    snprintf(counts[i].name, sizeof counts[i].name, "%s", name);
    return &counts[i];
}

static void layer_send_configure(Layer *l) {
    if (l->toplevel) {
        struct wl_array states;
        wl_array_init(&states);
        *(uint32_t *)wl_array_add(&states, sizeof(uint32_t)) = XDG_TOPLEVEL_STATE_ACTIVATED;
        xdg_toplevel_send_configure(l->toplevel, 0, 0, &states);
        wl_array_release(&states);
        l->sent = true;
        xdg_surface_send_configure(l->xdg, wl_display_next_serial(display));
        return;
    }
    bool wide = (l->anchor & 12) == 12, tall = (l->anchor & 3) == 3;
    uint32_t w = l->width ? l->width : wide ? (uint32_t)OUTPUT_W : 0, h = l->height ? l->height : tall ? (uint32_t)OUTPUT_H : 0;
    if (zero_scrims && strcmp(l->name, "gooey-scrim") == 0) w = h = 0;
    l->sent = true;
    l->changed = false;
    l->told_w = w;
    l->told_h = h;
    zwlr_layer_surface_v1_send_configure(l->resource, wl_display_next_serial(display), w, h);
}

static void layer_close(Layer *l) {
    if (l->closed) return;
    l->closed = true;
    if (l->toplevel) xdg_toplevel_send_close(l->toplevel);
    else zwlr_layer_surface_v1_send_closed(l->resource);
}

static void buffer_gone(struct wl_listener *listener, void *data) {
    Surface *s = wl_container_of(listener, s, buffer_gone);
    (void)data;
    if (s->buffer) wl_list_remove(&s->buffer_gone.link);
    s->buffer = NULL;
}

static void surface_attach(struct wl_client *c, struct wl_resource *r, struct wl_resource *buffer, int32_t x, int32_t y) {
    Surface *s = wl_resource_get_user_data(r);
    (void)c; (void)x; (void)y;
    s->pending = buffer;
    s->attached = true;
}

static void surface_damage(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) { (void)c; (void)r; (void)x; (void)y; (void)w; (void)h; }

static void callback_gone(struct wl_resource *r) { wl_list_remove(wl_resource_get_link(r)); }

static void surface_frame(struct wl_client *c, struct wl_resource *r, uint32_t id) {
    Surface *s = wl_resource_get_user_data(r);
    struct wl_resource *callback = wl_resource_create(c, &wl_callback_interface, 1, id);
    wl_resource_set_implementation(callback, NULL, NULL, callback_gone);
    wl_list_insert(s->frames.prev, wl_resource_get_link(callback));
}

static long long now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (long long)t.tv_sec * 1000000000LL + t.tv_nsec;
}

/* Every refresh, on its own schedule so it doesn't drift with the event loop's milliseconds. */
static int refresh(void *data) {
    (void)data;
    struct wl_resource *callback, *next;
    wl_resource_for_each_safe(callback, next, &frames_due) {
        wl_callback_send_done(callback, (uint32_t)(now_ns() / 1000000));
        wl_resource_destroy(callback);
    }
    wl_display_flush_clients(display);
    const long long now = now_ns(), period = 1000000000LL / refresh_hz;
    next_refresh_ns = next_refresh_ns + period > now ? next_refresh_ns + period : now + period;
    wl_event_source_timer_update(refresh_timer, (int)((next_refresh_ns - now + 999999) / 1000000));
    return 0;
}

static void surface_region(struct wl_client *c, struct wl_resource *r, struct wl_resource *region) { (void)c; (void)r; (void)region; }

/* Double-buffered, as in a real compositor: what's asked for here takes effect at the next commit. */
static void surface_input_region(struct wl_client *c, struct wl_resource *r, struct wl_resource *region) {
    Surface *s = wl_resource_get_user_data(r);
    (void)c;
    s->input_asked = true;
    s->input_next = region ? *(Region *)wl_resource_get_user_data(region) : (Region){.count = -1};
}

static void surface_commit(struct wl_client *c, struct wl_resource *r) {
    Surface *s = wl_resource_get_user_data(r);
    (void)c;
    s->commits++;
    wl_list_insert_list(frames_due.prev, &s->frames);
    wl_list_init(&s->frames);
    if (s->input_asked) {
        s->input_asked = false;
        s->input = s->input_next;
        s->input_empty = s->input.count == 0;
    }
    if (s->attached) {
        s->attached = false;
        if (s->buffer && s->buffer != s->pending) wl_buffer_send_release(s->buffer);
        if (s->buffer) wl_list_remove(&s->buffer_gone.link);
        s->buffer = s->pending;
        s->pending = NULL;
        if (s->buffer) wl_resource_add_destroy_listener(s->buffer, &s->buffer_gone);
        struct wl_shm_buffer *shm = s->buffer ? wl_shm_buffer_get(s->buffer) : NULL;
        const Layer *l = s->layer;
        if (shm && l && !l->toplevel && l->told_w && l->told_h && ((uint32_t)wl_shm_buffer_get_width(shm) != l->told_w || (uint32_t)wl_shm_buffer_get_height(shm) != l->told_h)) s->mismatched++;
    }
    Layer *l = s->layer;
    if (!l) return;
    if (s->buffer && !l->acked && !l->closed) {
        if (l->toplevel) wl_resource_post_error(l->xdg, XDG_SURFACE_ERROR_UNCONFIGURED_BUFFER, "a buffer before the first ack_configure");
        else wl_resource_post_error(l->resource, ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SURFACE_STATE, "a buffer before the first ack_configure");
        return;
    }
    if (strcmp(l->name, autoclose) == 0) layer_close(l);
    else if ((!l->sent || (l->changed && !l->closed)) && !holding) layer_send_configure(l);
}

static void surface_int(struct wl_client *c, struct wl_resource *r, int32_t value) { (void)c; (void)r; (void)value; }
static void surface_offset(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y) { (void)c; (void)r; (void)x; (void)y; }

static const struct wl_surface_interface surface_impl = {destroy, surface_attach, surface_damage, surface_frame, surface_region, surface_input_region, surface_commit, surface_int, surface_int, surface_damage, surface_offset};

static void surface_free(struct wl_resource *r) {
    Surface *s = wl_resource_get_user_data(r);
    if (s->buffer) wl_list_remove(&s->buffer_gone.link);
    wl_list_insert_list(frames_due.prev, &s->frames);
    if (s->layer) s->layer->surface = NULL;
    if (pointer_on == r) pointer_on = NULL;
    if (keyboard_on == r) keyboard_on = NULL;
    free(s);
}

static void region_add(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) {
    Region *region = wl_resource_get_user_data(r);
    (void)c;
    if (region->count < 8) memcpy(region->rects[region->count], (int[4]){x, y, w, h}, sizeof region->rects[0]);
    region->count++;
}
static void region_subtract(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) { (void)c; (void)r; (void)x; (void)y; (void)w; (void)h; }
static const struct wl_region_interface region_impl = {destroy, region_add, region_subtract};
static void region_free(struct wl_resource *r) { free(wl_resource_get_user_data(r)); }

static void compositor_create_surface(struct wl_client *c, struct wl_resource *r, uint32_t id) {
    Surface *s = calloc(1, sizeof *s);
    s->buffer_gone.notify = buffer_gone;
    s->input.count = -1;
    wl_list_init(&s->frames);
    s->resource = wl_resource_create(c, &wl_surface_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(s->resource, &surface_impl, s, surface_free);
}

static void compositor_create_region(struct wl_client *c, struct wl_resource *r, uint32_t id) {
    struct wl_resource *region = wl_resource_create(c, &wl_region_interface, 1, id);
    (void)r;
    wl_resource_set_implementation(region, &region_impl, calloc(1, sizeof(Region)), region_free);
}

static const struct wl_compositor_interface compositor_impl = {compositor_create_surface, compositor_create_region};

/* Its size, anchor and margins, which a real compositor answers with a configure once committed, since a stretched side's size depends on all of them. */
static void layer_set_size(struct wl_client *c, struct wl_resource *r, uint32_t w, uint32_t h) {
    Layer *l = wl_resource_get_user_data(r);
    (void)c;
    l->changed = l->changed || w != l->width || h != l->height;
    l->width = w;
    l->height = h;
}
static void layer_set_anchor(struct wl_client *c, struct wl_resource *r, uint32_t a) {
    Layer *l = wl_resource_get_user_data(r);
    (void)c;
    l->changed = l->changed || a != l->anchor;
    l->anchor = a;
}
static void layer_set_exclusive(struct wl_client *c, struct wl_resource *r, int32_t z) { (void)c; ((Layer *)wl_resource_get_user_data(r))->exclusive = z; }
static void layer_set_margin(struct wl_client *c, struct wl_resource *r, int32_t t, int32_t ri, int32_t b, int32_t le) {
    Layer *l = wl_resource_get_user_data(r);
    const int32_t margin[4] = {t, ri, b, le};
    (void)c;
    l->changed = l->changed || memcmp(margin, l->margin, sizeof margin) != 0;
    memcpy(l->margin, margin, sizeof margin);
}
static void layer_set_keyboard(struct wl_client *c, struct wl_resource *r, uint32_t k) { (void)c; ((Layer *)wl_resource_get_user_data(r))->keyboard = (int)k; }
static void layer_get_popup(struct wl_client *c, struct wl_resource *r, struct wl_resource *popup) { (void)c; (void)r; (void)popup; }
static void layer_ack(struct wl_client *c, struct wl_resource *r, uint32_t serial) { (void)c; (void)serial; ((Layer *)wl_resource_get_user_data(r))->acked = true; }
static void layer_set_layer(struct wl_client *c, struct wl_resource *r, uint32_t layer) { (void)c; (void)r; (void)layer; }
static void layer_set_edge(struct wl_client *c, struct wl_resource *r, uint32_t edge) { (void)c; (void)r; (void)edge; }

static const struct zwlr_layer_surface_v1_interface layer_impl = {layer_set_size, layer_set_anchor, layer_set_exclusive, layer_set_margin, layer_set_keyboard, layer_get_popup, layer_ack, destroy, layer_set_layer, layer_set_edge};

static void layer_free(struct wl_resource *r) {
    Layer *l = wl_resource_get_user_data(r);
    for (Layer **link = &layers; *link; link = &(*link)->next) {
        if (*link == l) {
            *link = l->next;
            break;
        }
    }
    if (l->surface) l->surface->layer = NULL;
    if (l->xdg) wl_resource_set_user_data(l->xdg, NULL);
    free(l);
}

static void shell_get_layer_surface(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *surface, struct wl_resource *output, uint32_t layer, const char *name) {
    Layer *l = calloc(1, sizeof *l);
    (void)layer;
    l->surface = wl_resource_get_user_data(surface);
    l->surface->layer = l;
    l->output = output ? wl_resource_get_user_data(output) : outputs;
    snprintf(l->name, sizeof l->name, "%s", name);
    l->resource = wl_resource_create(c, &zwlr_layer_surface_v1_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(l->resource, &layer_impl, l, layer_free);
    l->next = layers;
    layers = l;
    count_of(l->name)->made++;
}

static const struct zwlr_layer_shell_v1_interface shell_impl = {shell_get_layer_surface, destroy};

static void toplevel_parent(struct wl_client *c, struct wl_resource *r, struct wl_resource *parent) { (void)c; (void)r; (void)parent; }
static void toplevel_title(struct wl_client *c, struct wl_resource *r, const char *title) {
    Layer *l = wl_resource_get_user_data(r);
    (void)c;
    if (!l->name[0]) count_of(title)->made++;
    snprintf(l->name, sizeof l->name, "%s", title);
}
static void toplevel_app_id(struct wl_client *c, struct wl_resource *r, const char *id) { (void)c; (void)r; (void)id; }
static void toplevel_menu(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t serial, int32_t x, int32_t y) { (void)c; (void)r; (void)seat; (void)serial; (void)x; (void)y; }
static void toplevel_move(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t serial) { (void)c; (void)r; (void)seat; (void)serial; }
static void toplevel_resize(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t serial, uint32_t edges) { (void)c; (void)r; (void)seat; (void)serial; (void)edges; }
static void toplevel_size(struct wl_client *c, struct wl_resource *r, int32_t w, int32_t h) { (void)c; (void)r; (void)w; (void)h; }
static void toplevel_fullscreen(struct wl_client *c, struct wl_resource *r, struct wl_resource *output) { (void)c; (void)r; (void)output; }

static const struct xdg_toplevel_interface toplevel_impl = {destroy, toplevel_parent, toplevel_title, toplevel_app_id, toplevel_menu, toplevel_move, toplevel_resize, toplevel_size, toplevel_size, nothing, nothing, toplevel_fullscreen, nothing, nothing};

static void layer_free(struct wl_resource *r);

static void xdg_get_toplevel(struct wl_client *c, struct wl_resource *r, uint32_t id) {
    Layer *l = wl_resource_get_user_data(r);
    l->toplevel = wl_resource_create(c, &xdg_toplevel_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(l->toplevel, &toplevel_impl, l, layer_free);
    l->next = layers;
    layers = l;
}
static void xdg_get_popup(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *parent, struct wl_resource *positioner) {
    (void)c; (void)id; (void)parent; (void)positioner;
    wl_resource_post_error(r, XDG_WM_BASE_ERROR_INVALID_POPUP_PARENT, "popups aren't faked");
}
static void xdg_geometry(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) { (void)c; (void)r; (void)x; (void)y; (void)w; (void)h; }
static void xdg_ack(struct wl_client *c, struct wl_resource *r, uint32_t serial) {
    Layer *l = wl_resource_get_user_data(r);
    (void)c; (void)serial;
    if (l) l->acked = true;
}

static const struct xdg_surface_interface xdg_surface_impl = {destroy, xdg_get_toplevel, xdg_get_popup, xdg_geometry, xdg_ack};

/* A window's Layer lives as long as its xdg_toplevel, and until there is one, as long as its xdg_surface. */
static void xdg_surface_free(struct wl_resource *r) {
    Layer *l = wl_resource_get_user_data(r);
    if (!l) return;
    if (l->toplevel) {
        l->xdg = NULL;
        return;
    }
    if (l->surface) l->surface->layer = NULL;
    free(l);
}

static void wm_positioner(struct wl_client *c, struct wl_resource *r, uint32_t id) {
    (void)c; (void)id;
    wl_resource_post_error(r, XDG_WM_BASE_ERROR_INVALID_POSITIONER, "positioners aren't faked");
}
static void wm_get_xdg_surface(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *surface) {
    Layer *l = calloc(1, sizeof *l);
    l->surface = wl_resource_get_user_data(surface);
    l->surface->layer = l;
    l->output = outputs;
    l->xdg = wl_resource_create(c, &xdg_surface_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(l->xdg, &xdg_surface_impl, l, xdg_surface_free);
}
static void wm_pong(struct wl_client *c, struct wl_resource *r, uint32_t serial) { (void)c; (void)r; (void)serial; }

static const struct xdg_wm_base_interface wm_impl = {destroy, wm_positioner, wm_get_xdg_surface, wm_pong};

static void viewport_set_source(struct wl_client *c, struct wl_resource *r, wl_fixed_t x, wl_fixed_t y, wl_fixed_t w, wl_fixed_t h) { (void)c; (void)r; (void)x; (void)y; (void)w; (void)h; }
static void viewport_set_destination(struct wl_client *c, struct wl_resource *r, int32_t w, int32_t h) {
    (void)c;
    if ((w <= 0 || h <= 0) && !(w == -1 && h == -1)) wl_resource_post_error(r, WP_VIEWPORT_ERROR_BAD_VALUE, "a destination of %dx%d", w, h);
}
static const struct wp_viewport_interface viewport_impl = {destroy, viewport_set_source, viewport_set_destination};
static void viewporter_get_viewport(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *surface) {
    struct wl_resource *viewport = wl_resource_create(c, &wp_viewport_interface, 1, id);
    (void)r; (void)surface;
    wl_resource_set_implementation(viewport, &viewport_impl, NULL, NULL);
}
static const struct wp_viewporter_interface viewporter_impl = {destroy, viewporter_get_viewport};

static void pointer_set_cursor(struct wl_client *c, struct wl_resource *r, uint32_t serial, struct wl_resource *surface, int32_t x, int32_t y) { (void)c; (void)r; (void)serial; (void)surface; (void)x; (void)y; }
static const struct wl_pointer_interface pointer_impl = {pointer_set_cursor, destroy};
static const struct wl_keyboard_interface keyboard_impl = {destroy};

static void forget_pointer(struct wl_resource *r) { if (pointer == r) pointer = NULL; }
static void forget_keyboard(struct wl_resource *r) { if (keyboard == r) keyboard = NULL; }

static void seat_get_pointer(struct wl_client *c, struct wl_resource *r, uint32_t id) {
    pointer = wl_resource_create(c, &wl_pointer_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(pointer, &pointer_impl, NULL, forget_pointer);
}

static void seat_get_keyboard(struct wl_client *c, struct wl_resource *r, uint32_t id) {
    keyboard = wl_resource_create(c, &wl_keyboard_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(keyboard, &keyboard_impl, NULL, forget_keyboard);
    const size_t size = strlen(keymap) + 1;
    int fd = memfd_create("keymap", MFD_CLOEXEC);
    write(fd, keymap, size);
    wl_keyboard_send_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, (uint32_t)size);
    close(fd);
    wl_keyboard_send_repeat_info(keyboard, 0, 0);
}

static void seat_get_touch(struct wl_client *c, struct wl_resource *r, uint32_t id) { (void)c; (void)r; (void)id; }
static const struct wl_seat_interface seat_impl = {seat_get_pointer, seat_get_keyboard, seat_get_touch, destroy};

static void bind_seat(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
    struct wl_resource *r = wl_resource_create(c, &wl_seat_interface, (int)version, id);
    (void)data;
    wl_resource_set_implementation(r, &seat_impl, NULL, NULL);
    wl_seat_send_capabilities(r, WL_SEAT_CAPABILITY_POINTER | WL_SEAT_CAPABILITY_KEYBOARD);
}

static const struct wl_output_interface output_impl = {destroy};

static void bind_output(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
    Output *o = data;
    struct wl_resource *r = wl_resource_create(c, &wl_output_interface, (int)version, id);
    wl_resource_set_implementation(r, &output_impl, o, NULL);
    wl_output_send_geometry(r, 0, 0, 600, 340, WL_OUTPUT_SUBPIXEL_UNKNOWN, "Fake", o->name, WL_OUTPUT_TRANSFORM_NORMAL);
    wl_output_send_mode(r, WL_OUTPUT_MODE_CURRENT, OUTPUT_W, OUTPUT_H, 60000);
    wl_output_send_scale(r, 1);
    wl_output_send_name(r, o->name);
    wl_output_send_description(r, o->name);
    wl_output_send_done(r);
}

static void bind_compositor(struct wl_client *c, void *data, uint32_t version, uint32_t id) { (void)data; wl_resource_set_implementation(wl_resource_create(c, &wl_compositor_interface, (int)version, id), &compositor_impl, NULL, NULL); }
static void bind_shell(struct wl_client *c, void *data, uint32_t version, uint32_t id) { (void)data; wl_resource_set_implementation(wl_resource_create(c, &zwlr_layer_shell_v1_interface, (int)version, id), &shell_impl, NULL, NULL); }
static void bind_wm(struct wl_client *c, void *data, uint32_t version, uint32_t id) { (void)data; wl_resource_set_implementation(wl_resource_create(c, &xdg_wm_base_interface, (int)version, id), &wm_impl, NULL, NULL); }
static void bind_viewporter(struct wl_client *c, void *data, uint32_t version, uint32_t id) { (void)data; wl_resource_set_implementation(wl_resource_create(c, &wp_viewporter_interface, (int)version, id), &viewporter_impl, NULL, NULL); }

static Layer *find(const char *name) {
    for (Layer *l = layers; l; l = l->next) {
        if (strcmp(l->name, name) == 0) return l;
    }
    return NULL;
}

static void pointer_frame(void) { wl_pointer_send_frame(pointer); }

static void pointer_leave(void) {
    if (pointer_on) wl_pointer_send_leave(pointer, wl_display_next_serial(display), pointer_on);
    pointer_on = NULL;
    pointer_frame();
}

static void command(char *line, char *reply, size_t room) {
    char word[32] = "", name[128] = "";
    int a = 0, b = 0;
    sscanf(line, "%31s", word);
    if (strcmp(word, "q") == 0) {
        sscanf(line, "%*s %127s", name);
        int alive = 0;
        for (Layer *l = layers; l; l = l->next) alive += strcmp(l->name, name) == 0;
        Layer *l = find(name);
        const Surface *s = l ? l->surface : NULL;
        struct wl_shm_buffer *shm = s && s->buffer ? wl_shm_buffer_get(s->buffer) : NULL;
        int at = snprintf(reply, room, "made=%d alive=%d mapped=%d commits=%d keyboard=%d exclusive=%d input_empty=%d size=%dx%d margin=%d,%d,%d,%d mismatched=%d input=",
                          count_of(name)->made, alive, s && s->buffer, s ? s->commits : 0, l ? l->keyboard : -1, l ? l->exclusive : -1, s && s->input_empty,
                          shm ? wl_shm_buffer_get_width(shm) : 0, shm ? wl_shm_buffer_get_height(shm) : 0, l ? l->margin[0] : 0, l ? l->margin[1] : 0, l ? l->margin[2] : 0, l ? l->margin[3] : 0, s ? s->mismatched : 0);
        /* `all`, `none`, or each rectangle as x,y,wxh, joined by + */
        if (!s || s->input.count < 0) snprintf(reply + at, room - (size_t)at, "all");
        else if (s->input.count == 0) snprintf(reply + at, room - (size_t)at, "none");
        for (int i = 0; s && i < s->input.count && i < 8 && at < (int)room; i++) {
            const int *r = s->input.rects[i];
            at += snprintf(reply + at, room - (size_t)at, "%s%d,%d,%dx%d", i ? "+" : "", r[0], r[1], r[2], r[3]);
        }
    } else if (strcmp(word, "enter") == 0) {
        sscanf(line, "%*s %127s %d %d", name, &a, &b);
        Layer *l = find(name);
        if (!l || !l->surface || !pointer) {
            snprintf(reply, room, "no surface for the pointer: %s", name);
            return;
        }
        if (pointer_on) pointer_leave();
        pointer_on = l->surface->resource;
        wl_pointer_send_enter(pointer, wl_display_next_serial(display), pointer_on, wl_fixed_from_int(a), wl_fixed_from_int(b));
        pointer_frame();
    } else if (strcmp(word, "move") == 0 && pointer) {
        sscanf(line, "%*s %d %d", &a, &b);
        wl_pointer_send_motion(pointer, 0, wl_fixed_from_int(a), wl_fixed_from_int(b));
        pointer_frame();
    } else if ((strcmp(word, "down") == 0 || strcmp(word, "up") == 0) && pointer) {
        wl_pointer_send_button(pointer, wl_display_next_serial(display), 0, 0x110, word[0] == 'd' ? WL_POINTER_BUTTON_STATE_PRESSED : WL_POINTER_BUTTON_STATE_RELEASED);
        pointer_frame();
    } else if (strcmp(word, "leave") == 0 && pointer) {
        pointer_leave();
    } else if (strcmp(word, "wheel") == 0 && pointer) {
        sscanf(line, "%*s %d", &a);
        wl_pointer_send_axis(pointer, 0, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_int(a * 10));
        pointer_frame();
    } else if (strcmp(word, "focus") == 0) {
        sscanf(line, "%*s %127s", name);
        Layer *l = find(name);
        if (!l || !l->surface || !keyboard) {
            snprintf(reply, room, "no surface for the keyboard: %s", name);
            return;
        }
        if (keyboard_on) wl_keyboard_send_leave(keyboard, wl_display_next_serial(display), keyboard_on);
        keyboard_on = l->surface->resource;
        struct wl_array keys;
        wl_array_init(&keys);
        wl_keyboard_send_enter(keyboard, wl_display_next_serial(display), keyboard_on, &keys);
        wl_array_release(&keys);
        wl_keyboard_send_modifiers(keyboard, wl_display_next_serial(display), 0, 0, 0, 0);
    } else if (strcmp(word, "key") == 0 && keyboard) {
        sscanf(line, "%*s %d", &a);
        wl_keyboard_send_key(keyboard, wl_display_next_serial(display), 0, (uint32_t)a, WL_KEYBOARD_KEY_STATE_PRESSED);
        wl_keyboard_send_key(keyboard, wl_display_next_serial(display), 0, (uint32_t)a, WL_KEYBOARD_KEY_STATE_RELEASED);
    } else if (strcmp(word, "configure") == 0) {
        sscanf(line, "%*s %127s %d %d", name, &a, &b);
        Layer *l = find(name);
        if (l) zwlr_layer_surface_v1_send_configure(l->resource, wl_display_next_serial(display), (uint32_t)a, (uint32_t)b);
    } else if (strcmp(word, "close") == 0) {
        sscanf(line, "%*s %127s", name);
        if (find(name)) layer_close(find(name));
    } else if (strcmp(word, "hold") == 0) {
        holding = true;
    } else if (strcmp(word, "release") == 0) {
        holding = false;
        for (Layer *l = layers; l; l = l->next) {
            if ((!l->sent || l->changed) && !l->closed) layer_send_configure(l);
        }
    } else if (strcmp(word, "autoclose") == 0) {
        sscanf(line, "%*s %127s", autoclose);
    } else if (strcmp(word, "zeroscrims") == 0) {
        zero_scrims = true;
    } else if (strcmp(word, "output") == 0) {
        sscanf(line, "%*s %127s", name);
        Output *o = &outputs[output_count];
        o->name = strdup(name);
        output_count++;
        o->global = wl_global_create(display, &wl_output_interface, 4, o, bind_output);
    } else if (strcmp(word, "unplug") == 0) {
        sscanf(line, "%*s %127s", name);
        for (int i = 0; i < output_count; i++) {
            if (!outputs[i].gone && strcmp(outputs[i].name, name) == 0) {
                outputs[i].gone = true;
                wl_global_remove(outputs[i].global);
                for (Layer *l = layers; l; l = l->next) {
                    if (l->output == &outputs[i]) layer_close(l);
                }
            }
        }
    } else if (strcmp(word, "refresh") == 0) {
        sscanf(line, "%*s %d", &refresh_hz);
        if (refresh_hz <= 0) refresh_hz = 60;
    } else if (strcmp(word, "exit") == 0) {
        wl_display_terminate(display);
    } else {
        snprintf(reply, room, "can't do that: %s", line);
    }
}

static int read_commands(int fd, uint32_t mask, void *data) {
    static char line[1024];
    static size_t used;
    (void)mask; (void)data;
    const ssize_t n = read(fd, line + used, sizeof line - used - 1);
    if (n <= 0) {
        wl_display_terminate(display);
        return 0;
    }
    used += (size_t)n;
    line[used] = 0;
    char *newline;
    while ((newline = strchr(line, '\n'))) {
        *newline = 0;
        char reply[512] = "ok";
        for (char *part = strtok(line, ";"); part; part = strtok(NULL, ";")) command(part, reply, sizeof reply);
        wl_display_flush_clients(display);
        puts(reply);
        const size_t rest = used - (size_t)(newline + 1 - line);
        memmove(line, newline + 1, rest + 1);
        used = rest;
    }
    return 0;
}

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    struct xkb_context *xkb = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    struct xkb_rule_names names = {.layout = "us"};
    struct xkb_keymap *map = xkb ? xkb_keymap_new_from_names(xkb, &names, XKB_KEYMAP_COMPILE_NO_FLAGS) : NULL;
    if (!map) {
        fprintf(stderr, "fake_wayland: no xkb keymap\n");
        return 1;
    }
    keymap = xkb_keymap_get_as_string(map, XKB_KEYMAP_FORMAT_TEXT_V1);

    display = wl_display_create();
    if (wl_display_add_socket(display, "fake-wayland") != 0) {
        perror("fake_wayland: its socket");
        return 1;
    }
    wl_display_init_shm(display);
    wl_global_create(display, &wl_compositor_interface, 4, NULL, bind_compositor);
    wl_global_create(display, &wl_seat_interface, 5, NULL, bind_seat);
    wl_global_create(display, &zwlr_layer_shell_v1_interface, 4, NULL, bind_shell);
    wl_global_create(display, &wp_viewporter_interface, 1, NULL, bind_viewporter);
    wl_global_create(display, &xdg_wm_base_interface, 6, NULL, bind_wm);
    wl_list_init(&frames_due);
    refresh_timer = wl_event_loop_add_timer(wl_display_get_event_loop(display), refresh, NULL);
    next_refresh_ns = now_ns();
    refresh(NULL);
    wl_event_loop_add_fd(wl_display_get_event_loop(display), 0, WL_EVENT_READABLE, read_commands, NULL);
    wl_display_run(display);
    wl_display_destroy_clients(display);
    wl_display_destroy(display);
    return 0;
}
