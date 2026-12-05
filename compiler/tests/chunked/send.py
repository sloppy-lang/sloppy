#!/usr/bin/env python3
"""Sends a request exactly as it's written in a file, for tests/chunked/test.sh, which curl can't do. What the server says is printed a response to a line, as its
status and then its body, and then `closed` once the server has ended the connection, or `open` if it's still open after a second with nothing more to say, or
however many seconds CHUNKED_WAIT says.

    send.py whole PORT FILE         the file in one write
    send.py bytes PORT FILE         the same, a byte at a time
    send.py cuts PORT FILE          once whole, then once for each place the file can be cut in two, with a pause there. Says how many, and the one answer
                                    they all gave, or the first cut that gave another
    send.py ends PORT FILE          once for each place the file can be cut short, sending that much of it and then no more. Says how many, and each different
                                    thing they got, which should never be what the whole file gets: a body that isn't all there is never taken for one that is
    send.py expect PORT FILE        the head, then the body only once the server has said `100 Continue`, which is printed as `continue`
    send.py head PORT FILE          the head and the first line of the body, and what the server says to only that much, without the rest
    send.py drip PORT PATH          a chunked body that never ends, a one-byte chunk every 50 ms, and what's said to it
    send.py flood PORT PATH KIND    a chunked body that never ends, as fast as it's taken, of one-byte chunks (`bytes`), of long extensions (`extensions`), or as
                                    a trailer section (`trailers`), and what's said to it
"""
import os
import select
import socket
import sys
import time


class Connection:
    def __init__(self, port):
        self.socket = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.read = b""
        self.closed = False

    def send(self, data):
        try:
            self.socket.sendall(data)
            return True
        except OSError:
            return False  # it answered and hung up before it had all of it

    def more(self, wait):
        if self.closed:
            return False
        self.socket.settimeout(wait)
        try:
            got = self.socket.recv(65536)
        except socket.timeout:
            return None
        except OSError:
            got = b""
        if not got:
            self.closed = True
        self.read += got
        return bool(got)

    def response(self, wait=10.0):
        """The next response, by its Content-Length, or None if there isn't one. A `100 Continue` is `continue`."""
        while b"\r\n\r\n" not in self.read:
            if not self.more(wait):
                return None
        head, _, self.read = self.read.partition(b"\r\n\r\n")
        lines = head.decode("latin-1").split("\r\n")
        status = lines[0].split(" ", 2)[1]
        if status == "100":
            return "continue"
        length = 0
        for line in lines[1:]:
            name, _, value = line.partition(":")
            if name.lower() == "content-length":
                length = int(value)
        while len(self.read) < length:
            if not self.more(wait):
                return "cut short: %r" % self.read
        body, self.read = self.read[:length], self.read[length:]
        text = body.decode("utf-8", "replace")
        return status + " " + (text[:-1] if text.endswith("\n") else text)

    def everything(self, wait=float(os.environ.get("CHUNKED_WAIT", "1"))):
        """Every response, then whether the connection is open."""
        said = []
        while True:
            got = self.response(wait)
            if got is None:
                break
            said.append(got)
        if self.read:
            said.append("and then: %r" % self.read)
        said.append("closed" if self.closed else "open")
        return "\n".join(said)

    def close(self):
        self.socket.close()


def ask(port, pieces, pause=0.0, finish=False):
    c = Connection(port)
    for i, piece in enumerate(pieces):
        if i and pause:
            time.sleep(pause)
        if not c.send(piece):
            break
    if finish:
        try:
            c.socket.shutdown(socket.SHUT_WR)
        except OSError:
            pass
    got = c.everything()
    c.close()
    return got


def split(request):
    head, _, body = request.partition(b"\r\n\r\n")
    return head + b"\r\n\r\n", body


def endless(port, path, kind, pause):
    """A body that goes on until the server says something, which is printed."""
    head = ("POST %s HTTP/1.1\r\nHost: test\r\nTransfer-Encoding: chunked\r\n" % path).encode()
    if path.startswith("/count") or path.startswith("/small") or path.startswith("/slowly"):
        head += b"Content-Type: multipart/form-data; boundary=XyZ\r\n"
    head += b"\r\n"
    c = Connection(port)
    if path.startswith("/count") or path.startswith("/small") or path.startswith("/slowly"):
        head += b"%x\r\n" % 64 + b'--XyZ\r\nContent-Disposition: form-data; name="f"\r\n\r\n'.ljust(64, b"z") + b"\r\n"
    if kind == "trailers":
        head += b"0\r\n"
    c.send(head)
    piece = {
        "bytes": b"1\r\nz\r\n" * 4096,
        "drip": b"1\r\nz\r\n",
        "extensions": b"1;" + b"e" * 4000 + b"\r\nz\r\n",
        "trailers": b"X-More: " + b"t" * 100 + b"\r\n",
    }[kind]
    c.socket.setblocking(False)
    started = time.monotonic()
    while time.monotonic() - started < 30:
        readable, writable, _ = select.select([c.socket], [c.socket] if not pause else [], [], pause or 30)
        if readable:
            break
        try:
            c.socket.send(piece)
        except BlockingIOError:
            pass
        except OSError:
            break
    c.socket.setblocking(True)
    got = c.response(10)
    print("%s after %.1f s" % (got, time.monotonic() - started) if "--timed" in sys.argv else got)
    c.close()


def main():
    mode, port = sys.argv[1], int(sys.argv[2])
    if mode == "drip":
        endless(port, sys.argv[3], "drip", 0.05)
        return
    if mode == "flood":
        endless(port, sys.argv[3], sys.argv[4], 0)
        return
    request = open(sys.argv[3], "rb").read()
    if mode == "whole":
        print(ask(port, [request]))
    elif mode == "bytes":
        print(ask(port, [request[i:i + 1] for i in range(len(request))], pause=0.0003))
    elif mode == "cuts":
        whole = ask(port, [request])
        for at in range(1, len(request)):
            got = ask(port, [request[:at], request[at:]], pause=0.003)
            if got != whole:
                print("cut at %d of %d gave another answer:\n%s\nand whole it gave:\n%s" % (at, len(request), got, whole))
                return
        print("%d cuts\n%s" % (len(request) - 1, whole))
    elif mode == "ends":
        answers = set()
        for at in range(1, len(request)):
            answers.add(ask(port, [request[:at]], finish=True))
        print("%d ends\n%s" % (len(request) - 1, "\n".join(sorted(answers))))
    elif mode == "expect":
        head, body = split(request)
        c = Connection(port)
        c.send(head)
        said = [c.response(2) or "nothing"]
        if said[0] == "continue":
            c.send(body)
            said.append(c.everything())
        print("\n".join(said))
        c.close()
    elif mode == "head":
        head, body = split(request)
        c = Connection(port)
        c.send(head + body.split(b"\r\n", 1)[0] + b"\r\n")
        print(c.everything())
        c.close()


main()
