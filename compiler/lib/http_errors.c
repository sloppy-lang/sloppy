/* What `std/http` and `std/grpc` say of an error on standard error. It's apart from http.c so that a program with a gRPC client alone has nothing of the server. */
#include <stdio.h>
#include <string.h>

#include "http.h"
#include "sloppy.h"

void sl_http_failed(SlString *what) {
    static const char said[] = "a request failed, and it got a 500 because this isn't an `HttpError`: ";
    flockfile(stderr);
    fwrite(said, 1, sizeof said - 1, stderr);
    fwrite(what->bytes, 1, (size_t)what->len, stderr);
    fputc('\n', stderr);
    funlockfile(stderr);
}

/* What standard error gets of an error, from its type's or variant's name as `shape.nameOf` and `nameOfValue` write it, as `xml.Position` or
 * `Odd.Up`, and what `debug` wrote of it: the name, then the text after the name it starts with as `debug` writes one, unqualified and without
 * type arguments, followed by ` {`, `(` or nothing, as `xml.Position { line: 3 }`, and otherwise `name: text`, as for a type with a `toString`
 * of its own. So an error is said the same whether it's held as an interface or not. `http` and `grpc`'s `whatFailed` call it, once in a
 * program however many types of error it logs, and only a program that logs one has it. */
SlString *sl_http_named(SlString *name, SlString *text) {
    const char *end = memchr(name->bytes, '<', (size_t)name->len), *bare;
    if (!end) end = name->bytes + name->len;
    for (bare = end; bare > name->bytes && bare[-1] != '.';) bare--;
    const size_t n = (size_t)(end - bare), had = (size_t)name->len;
    const int starts = (size_t)text->len >= n && memcmp(text->bytes, bare, n) == 0 && ((size_t)text->len == n || text->bytes[n] == ' ' || text->bytes[n] == '(');
    if (starts && n == had) {
        sl_retain(text);
        return text;
    }
    const size_t skip = starts ? n : 0, gap = starts ? 0 : 2, len = had + gap + (size_t)text->len - skip;
    char *joined = sl_buf_alloc(len + 1);
    if (!joined) __builtin_abort();
    memcpy(joined, name->bytes, had);
    memcpy(joined + had, ": ", gap);
    memcpy(joined + had + gap, text->bytes + skip, (size_t)text->len - skip);
    joined[len] = 0;
    return sl_string_take(joined, (int64_t)len);
}
