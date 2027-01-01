#include <stdlib.h>
#include <string.h>

#include "h2.h"

const char *sl_h2_error_name(uint32_t code) {
    static const char *const NAMES[] = {
        "NO_ERROR", "PROTOCOL_ERROR", "INTERNAL_ERROR", "FLOW_CONTROL_ERROR", "SETTINGS_TIMEOUT", "STREAM_CLOSED", "FRAME_SIZE_ERROR",
        "REFUSED_STREAM", "CANCEL", "COMPRESSION_ERROR", "CONNECT_ERROR", "ENHANCE_YOUR_CALM", "INADEQUATE_SECURITY", "HTTP_1_1_REQUIRED",
    };
    return code < sizeof NAMES / sizeof *NAMES ? NAMES[code] : "a code RFC 9113 doesn't have";
}

static uint32_t read_u32(const uint8_t *at) { return (uint32_t)at[0] << 24 | (uint32_t)at[1] << 16 | (uint32_t)at[2] << 8 | at[3]; }

void sl_h2_write_head(uint8_t *out, uint32_t length, uint8_t type, uint8_t flags, uint32_t stream) {
    out[0] = (uint8_t)(length >> 16);
    out[1] = (uint8_t)(length >> 8);
    out[2] = (uint8_t)length;
    out[3] = type;
    out[4] = flags;
    out[5] = (uint8_t)(stream >> 24) & 0x7f;
    out[6] = (uint8_t)(stream >> 16);
    out[7] = (uint8_t)(stream >> 8);
    out[8] = (uint8_t)stream;
}

int64_t sl_h2_next_frame(const uint8_t *data, size_t len, uint32_t max_frame, H2Frame *f, uint32_t *code, const char **why) {
    if (len < H2_FRAME_HEAD) return 0;
    f->length = (uint32_t)data[0] << 16 | (uint32_t)data[1] << 8 | data[2];
    f->type = data[3];
    f->flags = data[4];
    f->stream = read_u32(data + 5) & 0x7fffffff; /* the top bit is reserved, and ignored */
    *code = H2_FRAME_SIZE_ERROR;
    if (f->length > max_frame) {
        *why = "it sent a frame bigger than it was told it could";
        return -1;
    }
    const bool on_stream = f->stream != 0;
    const char *size = NULL, *place = NULL;
    switch (f->type) {
    case H2_DATA:
    case H2_HEADERS:
    case H2_PUSH_PROMISE:
    case H2_CONTINUATION:
        if (!on_stream) place = "it sent a frame that belongs to a stream on the connection itself";
        break;
    case H2_PRIORITY:
        if (!on_stream) place = "it sent a PRIORITY frame on the connection itself";
        if (f->length != 5) size = "it sent a PRIORITY frame that isn't five bytes";
        break;
    case H2_RST_STREAM:
        if (!on_stream) place = "it sent a RST_STREAM frame on the connection itself";
        if (f->length != 4) size = "it sent a RST_STREAM frame that isn't four bytes";
        break;
    case H2_SETTINGS:
        if (on_stream) place = "it sent a SETTINGS frame on a stream";
        if (f->flags & H2_ACK ? f->length != 0 : f->length % 6 != 0) size = "it sent a SETTINGS frame of a size that can't be one";
        break;
    case H2_PING:
        if (on_stream) place = "it sent a PING frame on a stream";
        if (f->length != 8) size = "it sent a PING frame that isn't eight bytes";
        break;
    case H2_GOAWAY:
        if (on_stream) place = "it sent a GOAWAY frame on a stream";
        if (f->length < 8) size = "it sent a GOAWAY frame that's too short to be one";
        break;
    case H2_WINDOW_UPDATE:
        if (f->length != 4) size = "it sent a WINDOW_UPDATE frame that isn't four bytes";
        break;
    default: break; /* a kind nobody here knows is skipped, as RFC 9113 4.1 says */
    }
    if (size) {
        *why = size;
        return -1;
    }
    if (place) {
        *code = H2_PROTOCOL_ERROR;
        *why = place;
        return -1;
    }
    return len < H2_FRAME_HEAD + (size_t)f->length ? 0 : H2_FRAME_HEAD + (int64_t)f->length;
}

bool sl_h2_frame_content(const H2Frame *f, const uint8_t *payload, const uint8_t **content, size_t *content_len, const char **why) {
    size_t at = 0, end = f->length;
    if (f->flags & H2_PADDED) {
        if (end < 1) {
            *why = "it sent a padded frame with no room for how much padding";
            return false;
        }
        const size_t padding = payload[0];
        at = 1;
        if (padding > end - at) {
            *why = "it sent a frame with more padding than frame";
            return false;
        }
        end -= padding;
    }
    if (f->type == H2_HEADERS && (f->flags & H2_HAS_PRIORITY)) {
        if (end - at < 5) {
            *why = "it sent a HEADERS frame too short for the priority it says it has";
            return false;
        }
        at += 5;
    }
    *content = payload + at;
    *content_len = end - at;
    return true;
}

void sl_h2_settings_default(H2Settings *s) { *s = (H2Settings){4096, 1, H2_UNLIMITED, H2_DEFAULT_WINDOW, H2_DEFAULT_FRAME, H2_UNLIMITED}; }

uint32_t sl_h2_read_settings(const uint8_t *payload, size_t len, H2Settings *s, const char **why) {
    for (size_t at = 0; at + 6 <= len; at += 6) {
        const uint32_t id = (uint32_t)payload[at] << 8 | payload[at + 1], value = read_u32(payload + at + 2);
        switch (id) {
        case H2_SET_TABLE_SIZE: s->table_size = value; break;
        case H2_SET_ENABLE_PUSH:
            if (value > 1) {
                *why = "its SETTINGS has an ENABLE_PUSH that's neither 0 nor 1";
                return H2_PROTOCOL_ERROR;
            }
            s->enable_push = value;
            break;
        case H2_SET_MAX_STREAMS: s->max_streams = value; break;
        case H2_SET_WINDOW:
            if (value > H2_MAX_WINDOW) {
                *why = "its SETTINGS has a window past the most there can be";
                return H2_FLOW_CONTROL_ERROR;
            }
            s->window = value;
            break;
        case H2_SET_FRAME_SIZE:
            if (value < H2_DEFAULT_FRAME || value > 0xffffff) {
                *why = "its SETTINGS has a frame size outside what there can be";
                return H2_PROTOCOL_ERROR;
            }
            s->frame_size = value;
            break;
        case H2_SET_HEADER_LIST: s->header_list = value; break;
        default: break;
        }
    }
    return 0;
}

size_t sl_h2_write_setting(uint8_t *out, uint16_t id, uint32_t value) {
    out[0] = (uint8_t)(id >> 8);
    out[1] = (uint8_t)id;
    out[2] = (uint8_t)(value >> 24);
    out[3] = (uint8_t)(value >> 16);
    out[4] = (uint8_t)(value >> 8);
    out[5] = (uint8_t)value;
    return 6;
}

bool sl_h2_block_allows(const H2Block *b, const H2Frame *f) {
    if (b->stream) return f->type == H2_CONTINUATION && f->stream == b->stream;
    return f->type != H2_CONTINUATION;
}

/* A sender with something to say fills its frames, so a few empty ones are all anyone needs. */
#define EMPTY_FRAMES 8

H2BlockStep sl_h2_block_add(H2Block *b, const H2Frame *f, const uint8_t *fragment, size_t len, size_t max_len) {
    if (f->type == H2_HEADERS) {
        b->stream = f->stream;
        b->len = 0;
        b->frames = 0;
        b->ends_stream = f->flags & H2_END_STREAM;
    }
    if (len == 0 && !(f->flags & H2_END_HEADERS) && ++b->frames > EMPTY_FRAMES) return H2_BLOCK_TOO_LONG;
    if (len > max_len || b->len > max_len - len) return H2_BLOCK_TOO_LONG;
    if (b->len + len > b->cap) {
        size_t cap = b->cap ? b->cap : 1024;
        while (cap < b->len + len) cap *= 2;
        uint8_t *grown = realloc(b->bytes, cap);
        if (!grown) abort();
        b->bytes = grown;
        b->cap = cap;
    }
    if (len) memcpy(b->bytes + b->len, fragment, len);
    b->len += len;
    return f->flags & H2_END_HEADERS ? H2_BLOCK_DONE : H2_BLOCK_MORE;
}

void sl_h2_block_reset(H2Block *b) {
    b->stream = 0;
    b->len = 0;
    b->frames = 0;
}

void sl_h2_block_free(H2Block *b) {
    free(b->bytes);
    memset(b, 0, sizeof *b);
}

/* RFC 9110's tchar without the capitals, which HTTP/2 doesn't let a name have. */
static const unsigned char NAME_CHAR[256] = {
    ['0' ... '9'] = 1, ['a' ... 'z'] = 1, ['!'] = 1, ['#'] = 1, ['$'] = 1, ['%'] = 1, ['&'] = 1, ['\''] = 1, ['*'] = 1,
    ['+'] = 1,         ['-'] = 1,         ['.'] = 1, ['^'] = 1, ['_'] = 1, ['`'] = 1, ['|'] = 1, ['~'] = 1,
};

static bool is(const char *name, size_t len, const char *want) { return strlen(want) == len && memcmp(name, want, len) == 0; }

const char *sl_h2_check_field(const char *name, size_t name_len, const char *value, size_t value_len) {
    const size_t from = name_len > 0 && name[0] == ':' ? 1 : 0;
    if (name_len == from) return "it has a header with no name";
    for (size_t i = from; i < name_len; i++) {
        if (!NAME_CHAR[(unsigned char)name[i]]) return "it has a header whose name isn't lower-case letters, digits and the few marks a name can have";
    }
    for (size_t i = 0; i < value_len; i++) {
        const unsigned char ch = (unsigned char)value[i];
        if ((ch < 0x20 && ch != '\t') || ch == 0x7f) return "a header has a control character in it";
    }
    if (value_len > 0 && (value[0] == ' ' || value[0] == '\t' || value[value_len - 1] == ' ' || value[value_len - 1] == '\t')) return "a header's value starts or ends with a space";
    if (is(name, name_len, "connection") || is(name, name_len, "proxy-connection") || is(name, name_len, "keep-alive") || is(name, name_len, "transfer-encoding") || is(name, name_len, "upgrade")) {
        return "it has a header that's about an HTTP/1.1 connection";
    }
    if (is(name, name_len, "te") && !is(value, value_len, "trailers")) return "it has a `te` that's something other than `trailers`";
    return NULL;
}
