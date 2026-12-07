#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

// Room that's the caller's, and how much of it is written, as a library that works a piece at a time has.
typedef struct { uint8_t *data; size_t size; size_t written; } span;

static inline bool span_write(span *into, uint8_t byte, size_t count) {
  if (into->size - into->written < count) return false;
  memset(into->data + into->written, byte, count);
  into->written += count;
  return true;
}
