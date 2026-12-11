#!/usr/bin/env python3
"""Sends a request exactly as it's written in a file, for tests/multipart/test.sh, which curl can't do: in pieces cut where the test says, a byte at a time, or
only part of it. A response is printed as its status, then its body on the next line, without the line break it ends with if it has one.

    send.py whole PORT FILE          the file, then the response
    send.py bytes PORT FILE          the same, with the body sent a byte at a time
    send.py cuts PORT FILE           once whole, then once for each place its body can be cut in two, with a pause there. Says how many, and the one
                                     response they all gave, or the first cut that gave another
    send.py stop PORT FILE N         the first N bytes of the body, then hangs up. Says nothing
    send.py hold PORT FILE N         the first N bytes of the body, then waits for the response
    send.py cut PORT FILE N          the head, the first N bytes of the body and the rest, with 0.3 s between, and the response
    send.py twice PORT FILE          the file, its response, and then the same again on that connection, or `closed` if the server ended it
    send.py pipelined PORT FILE      the file twice in one write, and both responses
    send.py flood PORT PATH BOUNDARY a file part that goes on for 2 GiB of zeros, sent as fast as it's taken until there's a response, which is printed
"""
import select
import socket
import sys
import time


def split(request):
    head, _, body = request.partition(b"\r\n\r\n")
    return head + b"\r\n\r\n", body


class Connection:
    def __init__(self, port):
        self.socket = socket.create_connection(("127.0.0.1", port), timeout=30)
        self.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.read = b""
        self.closing = False

    def send(self, data):
        try:
            self.socket.sendall(data)
            return True
        except OSError:
            return False  # it answered before it had all of it, and hung up

    def more(self):
        try:
            got = self.socket.recv(65536)
        except OSError:
            got = b""
        self.read += got
        return bool(got)

    def response(self):
        """The next response, by its Content-Length, skipping a `100 Continue`."""
        while True:
            while b"\r\n\r\n" not in self.read:
                if not self.more():
                    self.closing = True
                    return "closed" if not self.read else "cut short: %r" % self.read
            head, _, self.read = self.read.partition(b"\r\n\r\n")
            lines = head.decode("latin-1").split("\r\n")
            if not lines[0].startswith("HTTP/1.1 100"):
                break
        length = 0
        for line in lines[1:]:
            name, _, value = line.partition(":")
            if name.lower() == "content-length":
                length = int(value)
            if name.lower() == "connection" and value.strip().lower() == "close":
                self.closing = True
        while len(self.read) < length:
            if not self.more():
                self.closing = True
                return "cut short: %r" % self.read
        body, self.read = self.read[:length], self.read[length:]
        text = body.decode("utf-8", "replace")
        return lines[0].split(" ", 2)[1] + "\n" + (text[:-1] if text.endswith("\n") else text)

    def close(self):
        self.socket.close()


def ask(port, pieces, pause=0.0):
    c = Connection(port)
    for i, piece in enumerate(pieces):
        if i and pause:
            time.sleep(pause)
        if not c.send(piece):
            break
    got = c.response()
    c.close()
    return got


def flood(port, path, boundary):
    c = Connection(port)
    part = ('--%s\r\nContent-Disposition: form-data; name="f"; filename="f"\r\n\r\n' % boundary).encode()
    c.send(('POST %s HTTP/1.1\r\nHost: test\r\nContent-Type: multipart/form-data; boundary=%s\r\nContent-Length: %d\r\n\r\n' % (path, boundary, 1 << 31)).encode() + part)
    c.socket.setblocking(False)
    zeros = bytes(65536)
    sent = len(part)
    while sent < 1 << 31:
        readable, writable, _ = select.select([c.socket], [c.socket], [], 30)
        if readable or not writable:
            break
        try:
            sent += c.socket.send(zeros)
        except BlockingIOError:
            pass
        except OSError:
            break
    c.socket.setblocking(True)
    print(c.response())
    c.close()


def main():
    if sys.argv[1] == "flood":
        flood(int(sys.argv[2]), sys.argv[3], sys.argv[4])
        return
    mode, port, path = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    request = open(path, "rb").read()
    head, body = split(request)
    if mode == "whole":
        print(ask(port, [request]))
    elif mode == "bytes":
        print(ask(port, [head] + [body[i:i + 1] for i in range(len(body))], pause=0.0005))
    elif mode == "cuts":
        whole = ask(port, [request])
        for at in range(1, len(body)):
            got = ask(port, [head + body[:at], body[at:]], pause=0.003)
            if got != whole:
                print("cut at %d of %d gave another answer:\n%s\nand whole it gave:\n%s" % (at, len(body), got, whole))
                return
        print("%d cuts\n%s" % (len(body) - 1, whole))
    elif mode == "stop":
        c = Connection(port)
        c.send(head + body[:int(sys.argv[4])])
        time.sleep(0.05)
        c.close()
    elif mode == "hold":
        c = Connection(port)
        c.send(head + body[:int(sys.argv[4])])
        print(c.response())
        c.close()
    elif mode == "cut":
        at = int(sys.argv[4])
        print(ask(port, [head, body[:at], body[at:]], pause=0.3))
    elif mode == "twice":
        c = Connection(port)
        c.send(request)
        print(c.response())
        if c.closing or not c.send(request):
            print("closed")
        else:
            print(c.response())
        c.close()
    elif mode == "pipelined":
        c = Connection(port)
        c.send(request + request)
        print(c.response())
        print(c.response())
        c.close()


main()
