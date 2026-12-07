/* Structs whose insides are the library's own, as Wuffs's are: read and set through functions, and kept whole by whoever holds one. */
#ifndef EXTERN_REST_H
#define EXTERN_REST_H
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

/* All private: a width and a height nobody outside is to touch. */
typedef struct {
    struct { uint32_t format, width, height; } private_impl;
} rest_config;

static inline void rest_config_set(rest_config *c, uint32_t format, uint32_t width, uint32_t height) {
    c->private_impl.format = format;
    c->private_impl.width = width;
    c->private_impl.height = height;
}
static inline uint32_t rest_config_width(const rest_config *c) { return c->private_impl.width; }
static inline uint32_t rest_config_height(const rest_config *c) { return c->private_impl.height; }
static inline rest_config rest_config_make(uint32_t width, uint32_t height) {
    rest_config c = {{7, width, height}};
    return c;
}
static inline uint32_t rest_config_area(rest_config c) { return c.private_impl.width * c.private_impl.height; }

/* A status: a pointer to text that's never freed, NULL for success. */
typedef struct { const char *repr; } rest_status;
static inline rest_status rest_check(int n) {
    rest_status s = {n < 0 ? "#rest: below zero" : n > 9 ? "$rest: more wanted" : NULL};
    return s;
}
static inline const char *rest_status_message(const rest_status *s) { return s->repr ? s->repr + 1 : NULL; }
static inline bool rest_status_is_suspension(const rest_status *s) { return s->repr && s->repr[0] == '$'; }

/* One named field, one struct that's all private, and more that's private beside them. A `const` member, which C won't assign a struct with. */
typedef struct {
    rest_config pixcfg;
    int32_t frames;
    const int32_t made_with;
    struct { uint64_t first_frame_at; bool opaque; } private_impl;
} rest_image;

static inline void rest_image_fill(rest_image *into, uint32_t width, uint32_t height) {
    rest_image made = {{{1, width, height}}, 3, 40, {1234567890123ull, true}};
    memcpy(into, &made, sizeof made);
}
static inline uint64_t rest_image_first(const rest_image *i) { return i->private_impl.first_frame_at + (uint64_t)i->made_with; }
static inline bool rest_image_opaque(rest_image i) { return i.private_impl.opaque; }
/* Changes what's named and what isn't, in place. */
static inline int rest_image_next(rest_image *i) {
    i->frames += 1;
    i->private_impl.first_frame_at += 1000;
    i->pixcfg.private_impl.width *= 2;
    return i->frames;
}
static inline rest_image rest_image_slowly(rest_image i, int ms) {
    struct timespec t = {0, (long)ms * 1000000};
    nanosleep(&t, NULL);
    i.private_impl.first_frame_at += 1;
    return i;
}
static inline rest_status rest_image_slow_next(rest_image *i, int ms, rest_config *left) {
    struct timespec t = {0, (long)ms * 1000000};
    nanosleep(&t, NULL);
    rest_image_next(i);
    *left = i->pixcfg;
    return rest_check(i->frames);
}

/* Only named, never completed, as a decoder is. */
typedef struct rest_decoder rest_decoder;
#endif
