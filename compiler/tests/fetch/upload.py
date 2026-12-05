#!/usr/bin/env python3
"""An HTTP/1.1 server for request bodies that are sent as they're read or made, for tests/fetch/test.sh.

    upload.py CERT KEY

It prints `port N` and `tls N`, the same server with and without TLS, and neither offers HTTP/2. It reads a request strictly: a head of CRLF lines, and a body
that's either exactly its `Content-Length` or chunks of a hex size, CRLF, that many bytes and CRLF, ending with `0`, CRLF and CRLF. Anything else is a 400 that
says what it was, so a body that's framed wrongly can't pass for one that isn't. A body is never kept: it's counted and hashed as it comes.

What it does is what the path says:

    /count                  the body's length, its SHA-256 and how it was framed, as `N HEX length` or `N HEX chunked CHUNKS`
    /raw                    the body's bytes exactly as they were on the wire, chunk lines and all, for a small one
    /continue               `100 Continue` first, and then as /count
    /slow/MS                as /count, reading 64 KiB and then waiting MS milliseconds
    /early/STATUS           answers STATUS as soon as the head is in, without saying it will close, then reads on until the client has gone
    /early-deaf/STATUS      answers STATUS and reads no more, with the connection left open
    /late-deaf/STATUS       reads a megabyte of the body, then answers STATUS and reads no more, with the connection left open
    /early-close/STATUS     answers STATUS, says it's done writing, and closes a moment later
    /early-ok               answers 200 as soon as the head is in, and then reads all of the body
    /early-redirect/STATUS  answers STATUS with `Location: /count` as soon as the head is in, then reads on
    /redirect/STATUS        reads the body, and answers STATUS with `Location: /count`
    /stall                  reads the head and nothing more, and never answers
    /close-mid/N            closes after N bytes of body, with no answer
    /reset-mid/N            the same with a reset
    /second-closes          answers the first request on a connection as /count, and closes on any later one once its head is in
    /last/PATH              what became of the last request to /PATH: `BYTES whole`, `BYTES cut` if the client went before the body's end or it wasn't
                            all read, `reading` while that isn't known yet, or `nothing` if there's been none. A query names one request, as in
                            `/count?7` and `/last/count?7`, and goes no further: a client that's given up on a request can ask before this has
                            read its head, which it may not have on a busy machine, and would hear of the one before it
    /counts                 how many requests there have been to each path since this was last asked, as `METHOD PATH=N` lines

Every answer but an early one says which connection it came over, as `X-Conn`, so a test can tell a kept connection from a new one.
"""
import hashlib
import socket
import ssl
import struct
import sys
import threading
import time

lock = threading.Lock()
last = {}
counts = {}
conn_ids = iter(range(1, 1 << 30))


class Bad(Exception):
    pass


class Gone(Exception):
    pass


class Conn:
    def __init__(self, sock):
        self.sock = sock
        self.buf = b""
        with lock:
            self.id = next(conn_ids)
        self.served = 0
        self.reading = None  # the path and body of a request that's being read

    def fill(self):
        got = self.sock.recv(65536)
        if not got:
            raise Gone()
        self.buf += got

    def line(self, limit=8192):
        while b"\r\n" not in self.buf:
            if len(self.buf) > limit:
                raise Bad("a line is too long")
            self.fill()
        text, self.buf = self.buf.split(b"\r\n", 1)
        if b"\n" in text or b"\r" in text:
            raise Bad("a line has a bare CR or LF in it")
        return text

    def take(self, n):
        """Up to n bytes of what's arrived, waiting for some."""
        if not self.buf:
            self.fill()
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def exactly(self, n):
        while len(self.buf) < n:
            self.fill()
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def send(self, status, body=b"", extra=()):
        if isinstance(body, str):
            body = body.encode()
        head = ["HTTP/1.1 %s" % status, "Content-Length: %d" % len(body), "X-Conn: %d" % self.id]
        head.extend(extra)
        self.sock.sendall(("\r\n".join(head) + "\r\n\r\n").encode() + body)


class Body:
    """A request's body, read strictly and a piece at a time."""

    def __init__(self, conn, headers):
        self.conn = conn
        self.read = 0
        self.raw = hashlib.sha256()
        self.wire = None  # for /raw: what came, as it came
        self.chunks = 0
        length = headers.get("content-length")
        encoding = headers.get("transfer-encoding")
        if length is not None and encoding is not None:
            raise Bad("both Content-Length and Transfer-Encoding")
        if encoding is not None and encoding != "chunked":
            raise Bad("a Transfer-Encoding other than chunked")
        if length is not None and not (length.isascii() and length.isdigit()):
            raise Bad("a Content-Length that isn't digits")
        self.left = int(length) if length is not None else 0
        self.chunked = encoding is not None
        self.in_chunk = 0
        self.done = not self.chunked and self.left == 0

    def framing(self):
        return "chunked %d" % self.chunks if self.chunked else "length"

    def note(self, data):
        if self.wire is not None:
            self.wire += data

    def piece(self, most=65536):
        """The next run of content, or b"" at the end."""
        if self.done:
            return b""
        if not self.chunked:
            data = self.conn.take(min(most, self.left))
            self.left -= len(data)
            self.done = self.left == 0
            self.note(data)
        else:
            if self.in_chunk == 0:
                size = self.conn.line(32)
                if not size or any(c not in b"0123456789abcdefABCDEF" for c in size):
                    raise Bad("a chunk's size line isn't hex digits alone: %r" % size[:20])
                self.note(size + b"\r\n")
                self.in_chunk = int(size, 16)
                if self.in_chunk == 0:
                    if self.conn.exactly(2) != b"\r\n":
                        raise Bad("the last chunk isn't followed by CRLF alone")
                    self.note(b"\r\n")
                    self.done = True
                    return b""
                self.chunks += 1
            data = self.conn.take(min(most, self.in_chunk))
            self.in_chunk -= len(data)
            self.note(data)
            if self.in_chunk == 0:
                if self.conn.exactly(2) != b"\r\n":
                    raise Bad("a chunk isn't followed by CRLF")
                self.note(b"\r\n")
        self.read += len(data)
        self.raw.update(data)
        return data

    def all(self, wait=0.0):
        while self.piece():
            if wait:
                time.sleep(wait)

    def counted(self):
        return "%d %s %s" % (self.read, self.raw.hexdigest(), self.framing())


def remember(path, body, whole):
    with lock:
        last[path] = "%d %s" % (body.read, "whole" if whole else "cut")


def drain(conn, path, body):
    """Reads on until the client has gone or the body is over, and says which."""
    try:
        body.all()
        remember(path, body, True)
    except (Gone, OSError, Bad):
        remember(path, body, False)


def serve_one(conn):
    """One request. False if the connection is no use for another."""
    request = conn.line().decode("latin-1")
    parts = request.split(" ")
    if len(parts) != 3 or parts[2] != "HTTP/1.1":
        raise Bad("a request line that isn't a method, a target and HTTP/1.1")
    method, path = parts[0], parts[1]
    headers = {}
    while True:
        text = conn.line().decode("latin-1")
        if not text:
            break
        if ":" not in text or text[0] in " \t":
            raise Bad("a header line that isn't a name, a colon and a value")
        name, value = text.split(":", 1)
        name = name.lower()
        if name in headers and name in ("content-length", "transfer-encoding", "host"):
            raise Bad("two %s headers" % name)
        headers[name] = value.strip()
    if "host" not in headers:
        raise Bad("no Host")
    # A query is only a request's name, for /last: what a path does is from what's before it.
    words = path.split("?", 1)[0].strip("/").split("/")
    what = words[0]
    number = words[1] if len(words) > 1 else ""
    body = Body(conn, headers)
    if what == "last":
        with lock:
            said = last.get(path[len("/last") :], "nothing")
        conn.send("200 OK", said)
        return True
    if what != "counts":
        with lock:
            key = "%s %s" % (method, path)
            counts[key] = counts.get(key, 0) + 1
            last[path] = "reading"
        conn.reading = (path, body)
    if what == "counts":
        with lock:
            said = "\n".join("%s=%d" % pair for pair in sorted(counts.items()))
            counts.clear()
        conn.send("200 OK", said)
        return True
    if what == "second-closes" and conn.served > 0:
        return False
    if what in ("count", "second-closes"):
        body.all()
        remember(path, body, True)
        conn.send("200 OK", body.counted())
        return True
    if what == "raw":
        body.wire = b""
        body.all()
        remember(path, body, True)
        conn.send("200 OK", body.wire, ["X-Had-Length: %s" % headers.get("content-length", "-"), "X-Had-Encoding: %s" % headers.get("transfer-encoding", "-"), "X-Had-Type: %s" % headers.get("content-type", "-")])
        return True
    if what == "continue":
        conn.sock.sendall(b"HTTP/1.1 100 Continue\r\n\r\n")
        body.all()
        remember(path, body, True)
        conn.send("200 OK", body.counted())
        return True
    if what == "slow":
        body.all(int(number) / 1000.0)
        remember(path, body, True)
        conn.send("200 OK", body.counted())
        return True
    if what == "early":
        conn.send("%s Early" % number, "early %s" % number)
        drain(conn, path, body)
        return False
    if what == "early-deaf":
        conn.send("%s Early" % number, "early %s" % number, ["Connection: close"])
        remember(path, body, False)
        time.sleep(8)
        return False
    if what == "late-deaf":
        while body.read < 1048576 and body.piece():
            pass
        conn.send("%s Late" % number, "late %s" % number, ["Connection: close"])
        remember(path, body, False)
        time.sleep(8)
        return False
    if what == "early-close":
        conn.send("%s Early" % number, "early %s" % number, ["Connection: close"])
        remember(path, body, False)
        try:
            conn.sock.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        time.sleep(0.3)
        return False
    if what == "early-ok":
        conn.send("200 OK", "early ok")
        drain(conn, path, body)
        return body.done
    if what == "early-redirect":
        conn.send("%s Early" % number, "", ["Location: /count", "Connection: close"])
        drain(conn, path, body)
        return False
    if what == "redirect":
        body.all()
        remember(path, body, True)
        conn.send("%s Moved" % number, "", ["Location: /count"])
        return True
    if what == "stall":
        remember(path, body, False)
        time.sleep(30)
        return False
    if what in ("close-mid", "reset-mid"):
        wanted = int(number)
        while body.read < wanted and body.piece(wanted - body.read):
            pass
        remember(path, body, False)
        if what == "reset-mid":
            conn.sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        return False
    conn.send("404 Not Found", "no such path")
    return True


def serve(sock):
    conn = Conn(sock)
    try:
        while serve_one(conn):
            conn.served += 1
    except Bad as wrong:
        try:
            conn.send("400 Bad Request", str(wrong), ["Connection: close"])
        except OSError:
            pass
    except (Gone, OSError, ssl.SSLError):
        # The client went in the middle of a body, which is what a request that failed at its end looks like from here.
        if conn.reading:
            with lock:
                unsaid = last.get(conn.reading[0]) == "reading"
            if unsaid:
                remember(conn.reading[0], conn.reading[1], False)
    try:
        sock.close()
    except OSError:
        pass


def listen():
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(64)
    return listener


def accept(listener, ctx):
    while True:
        raw, _ = listener.accept()
        raw.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

        def start(raw=raw):
            sock = raw
            if ctx:
                try:
                    sock = ctx.wrap_socket(raw, server_side=True)
                except (ssl.SSLError, OSError):
                    raw.close()
                    return
            serve(sock)

        threading.Thread(target=start, daemon=True).start()


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(sys.argv[1], sys.argv[2])
    plain, secure = listen(), listen()
    print("port %d" % plain.getsockname()[1], flush=True)
    print("tls %d" % secure.getsockname()[1], flush=True)
    threading.Thread(target=accept, args=(secure, ctx), daemon=True).start()
    accept(plain, None)


main()
