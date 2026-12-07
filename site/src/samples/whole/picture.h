#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

// A library that keeps what's in its structs to itself, as many do: they're read and set through its functions.
typedef struct {
  struct { uint32_t width, height; } private_impl;
} picture_size;

typedef struct { const char *repr; } picture_status;

typedef struct {
  picture_size size;
  int32_t frames;
  struct { uint64_t first_frame_at; } private_impl;
} picture_info;

static inline picture_status picture_read(picture_info *into, int32_t frames) {
  if (frames < 1) return (picture_status){"#picture: no frames"};
  *into = (picture_info){{{640, 480}}, frames, {4096}};
  return (picture_status){NULL};
}
static inline const char *picture_status_message(const picture_status *s) { return s->repr; }
static inline uint32_t picture_size_width(const picture_size *s) { return s->private_impl.width; }
static inline uint32_t picture_size_height(const picture_size *s) { return s->private_impl.height; }
static inline void picture_size_halve(picture_size *s) { s->private_impl.width /= 2; s->private_impl.height /= 2; }
static inline uint64_t picture_first_frame(const picture_info *i) { return i->private_impl.first_frame_at; }
