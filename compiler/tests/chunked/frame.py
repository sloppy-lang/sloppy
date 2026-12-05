#!/usr/bin/env python3
"""Writes what's on standard input as a chunked body, for tests/chunked/test.sh: chunks of SIZE bytes, the last one shorter, each size line with EXTENSION after
it if one is given, then the last chunk and TRAILER, which is written as it is, before the empty line that ends the body.

    frame.py SIZE [EXTENSION [TRAILER]] < body > chunked
"""
import sys

size = int(sys.argv[1])
extension = sys.argv[2].encode("latin-1") if len(sys.argv) > 2 else b""
trailer = sys.argv[3].encode("latin-1").decode("unicode_escape").encode("latin-1") if len(sys.argv) > 3 else b""
data = sys.stdin.buffer.read()
out = sys.stdout.buffer
for at in range(0, len(data), size):
    piece = data[at:at + size]
    out.write(b"%x" % len(piece) + extension + b"\r\n" + piece + b"\r\n")
out.write(b"0" + extension + b"\r\n" + trailer + b"\r\n")
