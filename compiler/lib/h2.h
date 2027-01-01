/*
 * HTTP/2's frames (RFC 9113) for either end of a connection: reading and writing a frame's head, what each kind of frame must look like, SETTINGS, header blocks that come in
 * pieces, and what a header field can be. It includes nothing from the runtime, never parks and only looks at what it's given, so it can be fuzzed alone. Streams, flow control and
 * who's waiting for what belong to the caller, which for a client is fetch_h2.c.
 */
#ifndef SLOPPY_H2_H
#define SLOPPY_H2_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define H2_FRAME_HEAD 9
#define H2_PREFACE "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
#define H2_PREFACE_LEN 24
#define H2_DEFAULT_WINDOW 65535
#define H2_DEFAULT_FRAME 16384
#define H2_MAX_WINDOW 0x7fffffff

enum { H2_DATA, H2_HEADERS, H2_PRIORITY, H2_RST_STREAM, H2_SETTINGS, H2_PUSH_PROMISE, H2_PING, H2_GOAWAY, H2_WINDOW_UPDATE, H2_CONTINUATION };
enum { H2_END_STREAM = 0x1, H2_ACK = 0x1, H2_END_HEADERS = 0x4, H2_PADDED = 0x8, H2_HAS_PRIORITY = 0x20 };
enum {
    H2_NO_ERROR,
    H2_PROTOCOL_ERROR,
    H2_INTERNAL_ERROR,
    H2_FLOW_CONTROL_ERROR,
    H2_SETTINGS_TIMEOUT,
    H2_STREAM_CLOSED,
    H2_FRAME_SIZE_ERROR,
    H2_REFUSED_STREAM,
    H2_CANCEL,
    H2_COMPRESSION_ERROR,
    H2_CONNECT_ERROR,
    H2_ENHANCE_YOUR_CALM,
    H2_INADEQUATE_SECURITY,
    H2_HTTP_1_1_REQUIRED,
};
enum { H2_SET_TABLE_SIZE = 1, H2_SET_ENABLE_PUSH, H2_SET_MAX_STREAMS, H2_SET_WINDOW, H2_SET_FRAME_SIZE, H2_SET_HEADER_LIST };

/* A code's name from RFC 9113, for saying why something ended without repeating anything a peer sent. */
const char *sl_h2_error_name(uint32_t code);

typedef struct H2Frame {
    uint32_t length;
    uint8_t type, flags;
    uint32_t stream;
} H2Frame;

void sl_h2_write_head(uint8_t *out, uint32_t length, uint8_t type, uint8_t flags, uint32_t stream);

/*
 * The frame at the start of `data`. Returns its whole length, head included, once it's all there; 0 if more has to come first; and -1 with `*code` and `*why` if it can't be a
 * frame: longer than `max_frame` (what this end advertised), or the wrong size or kind of stream for its type. That's known from its head before the rest is waited for, so a frame
 * that says it's huge is never taken in.
 */
int64_t sl_h2_next_frame(const uint8_t *data, size_t len, uint32_t max_frame, H2Frame *frame, uint32_t *code, const char **why);

/* What a DATA or HEADERS frame carries, past its padding and any priority, which is skipped. False, with `*why`, if the padding is longer than the frame. */
bool sl_h2_frame_content(const H2Frame *frame, const uint8_t *payload, const uint8_t **content, size_t *content_len, const char **why);

/* The limits one side has announced. A field not announced has its RFC 9113 6.5.2 default, which `sl_h2_settings_default` gives. */
typedef struct H2Settings {
    uint32_t table_size, enable_push, max_streams, window, frame_size, header_list;
} H2Settings;
#define H2_UNLIMITED 0xffffffffu
void sl_h2_settings_default(H2Settings *s);
/* Applies a SETTINGS payload on top of `*s`. Returns 0, or the code for a bad value with `*why`. Unknown settings are skipped, as RFC 9113 requires. */
uint32_t sl_h2_read_settings(const uint8_t *payload, size_t len, H2Settings *s, const char **why);
size_t sl_h2_write_setting(uint8_t *out, uint16_t id, uint32_t value); /* six bytes */

/* A header block as it arrives: a HEADERS frame, then any number of CONTINUATION frames, with nothing else between them on any stream. */
typedef struct H2Block {
    uint8_t *bytes;
    size_t len, cap;
    uint32_t stream; /* 0 when none is open */
    uint32_t frames; /* with nothing in them */
    bool ends_stream;
} H2Block;
typedef enum H2BlockStep { H2_BLOCK_MORE, H2_BLOCK_DONE, H2_BLOCK_TOO_LONG } H2BlockStep;
/* Whether this frame can come now: while a block's open, only its CONTINUATION can, and a CONTINUATION can't come otherwise. */
bool sl_h2_block_allows(const H2Block *b, const H2Frame *frame);
/* Adds a HEADERS frame's content or a CONTINUATION's payload. TOO_LONG means past `max_len` in all, or more empty frames than anyone needs; then nothing more is kept. */
H2BlockStep sl_h2_block_add(H2Block *b, const H2Frame *frame, const uint8_t *fragment, size_t len, size_t max_len);
void sl_h2_block_reset(H2Block *b); /* ready for the next, keeping its buffer */
void sl_h2_block_free(H2Block *b);

/* What a field must be for either end to accept it (RFC 9113 8.2): a lower-case name, starting with `:` if it's a pseudo-header; a value with no NUL, CR or LF and no space at
 * either end; and none of the HTTP/1.1 connection headers. NULL, or what's wrong. */
const char *sl_h2_check_field(const char *name, size_t name_len, const char *value, size_t value_len);

#endif
