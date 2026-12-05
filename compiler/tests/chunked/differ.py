#!/usr/bin/env python3
"""A second opinion on where a chunked body ends, for tests/chunked/test.sh. Good bodies are made, and then changed a byte at a time where it matters to framing.
Each is sent to the server on PORT as a request to `/sum`, with a request to `/next` after it on the same connection, and read by Python's own chunked reader,
http.client's, and by Node's, llhttp, if `node` is on the PATH. Python's http.server reads no chunked body itself, and h11 isn't installed here.

What each makes of a body is that it's whole, with what it holds and whether what's after it is the next request exactly, or that it's refused, or that it
isn't over yet. The server may refuse what another reader takes: it's stricter than both on purpose. What it mustn't do is take a body that another refuses,
or finds unfinished, or take one another takes but with a different end, which is where a server in front of it would see one thing and it another. It may
not find unfinished one another finishes either, since it would then read the request after it as part of the body.

    differ.py PORT
"""
import hashlib
import http.client
import io
import os
import random
import shutil
import socket
import subprocess
import sys
import time

HEAD = b"POST /sum HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n"
NEXT = b"GET /next HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"
SPECIAL = b"\r\n \t;=\"\\0x+-aFgG\x00\xff,:"


def made(rng):
    """A good body, with every kind of thing RFC 9112 allows in one."""
    out = b""
    for _ in range(rng.randrange(4)):
        size = rng.randrange(1, 20)
        data = bytes(rng.choice(b"ab\r\n0;") for _ in range(size))
        digits = b"%x" % size
        digits = b"0" * rng.randrange(3) + (digits.upper() if rng.random() < 0.5 else digits)
        out += digits + rng.choice([b"", b";a", b";a=b", b';a="x y"', b";a=b;c", b';a="\\""', b";a;b=c"]) + b"\r\n" + data + b"\r\n"
    return out + b"0" * rng.randrange(1, 3) + rng.choice([b"", b";e"]) + b"\r\n" + rng.choice([b"", b"X-A: 1\r\n", b"X-A: 1\r\nB:\r\n"]) + b"\r\n"


def changed(rng, body):
    """The body with one or two of its bytes changed, put in, taken out or doubled, or cut short."""
    for _ in range(rng.randrange(1, 3)):
        at = rng.randrange(len(body))
        kind = rng.randrange(5)
        if kind == 0:
            body = body[:at] + bytes([rng.choice(SPECIAL)]) + body[at + 1:]
        elif kind == 1:
            body = body[:at] + bytes([rng.choice(SPECIAL)]) + body[at:]
        elif kind == 2:
            body = body[:at] + body[at + 1:]
        elif kind == 3:
            body = body[:at] + body[at:at + 1] + body[at:]
        else:
            body = body[:at]
        if not body:
            body = b"0"
    return body


def responses(port, data):
    """Each response to `data` sent at once, as (status, body), until the connection closes."""
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.sendall(data)
    s.shutdown(socket.SHUT_WR)
    got = b""
    try:
        while True:
            more = s.recv(65536)
            if not more:
                break
            got += more
    except OSError:
        pass
    s.close()
    said = []
    while b"\r\n\r\n" in got:
        head, _, got = got.partition(b"\r\n\r\n")
        lines = head.decode("latin-1").split("\r\n")
        length = 0
        for line in lines[1:]:
            name, _, value = line.partition(":")
            if name.strip().lower() == "content-length":
                length = int(value)
        said.append((int(lines[0].split(" ")[1]), got[:length]))
        got = got[length:]
    return said


def served(port, body):
    """What a server made of it: ("whole", what it holds, what came of what's after it), ("refused",) or ("unfinished",). What's after it is the next request,
    as itself, or something the server refused, or something else."""
    said = responses(port, HEAD + body + NEXT)
    if not said:
        return ("unfinished",)
    status, text = said[0]
    if status != 200:
        return ("refused",)
    after = "next" if said[1:] == [(200, b"next")] else "refused" if said[1:2] and said[1][0] == 400 else "other"
    return ("whole", text.decode(), after)


class Kept(io.BytesIO):
    def close(self):
        pass  # so what's after the body can still be read once http.client has finished with it


def python(body):
    """What http.client makes of it, as a response's body."""
    fp = Kept(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" + body + NEXT)

    class Socket:
        def makefile(self, *args, **kwargs):
            return fp

    response = http.client.HTTPResponse(Socket())
    try:
        response.begin()
        data = response.read()
    except http.client.IncompleteRead:
        return ("unfinished",)
    except (ValueError, http.client.HTTPException):
        return ("refused",)
    return ("whole", "%d %s" % (len(data), hashlib.sha256(data).hexdigest()), "next" if fp.read() == NEXT else "other")


NODE_SERVER = r"""
const http = require("http");
const crypto = require("crypto");
const server = http.createServer((req, res) => {
  const pieces = [];
  req.on("data", piece => pieces.push(piece));
  req.on("end", () => {
    const body = Buffer.concat(pieces);
    res.end(req.url === "/next" ? "next" : body.length + " " + crypto.createHash("sha256").update(body).digest("hex"));
  });
});
// Not at once, as a request before the one that's refused would then go unanswered.
server.on("clientError", (err, socket) => setImmediate(() => {
  if (socket.writable) socket.end("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
}));
server.listen(0, "127.0.0.1", () => console.log("port " + server.address().port));
"""


def main():
    port = int(sys.argv[1])
    rng = random.Random(9112)
    bodies = []
    for _ in range(300):
        good = made(rng)
        bodies.append(good)
        for _ in range(8):
            bodies.append(changed(rng, good))
    readers = [("Python's reader", python)]
    node = None
    if shutil.which("node"):
        node = subprocess.Popen(["node", "-e", NODE_SERVER], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        node_port = int(node.stdout.readline().split()[1])
        readers.append(("Node's", lambda body: served(node_port, body)))
    else:
        print("no node on the PATH, so only Python's reader was asked")
    wrong = 0
    try:
        ours = [served(port, body) for body in bodies]
        for name, read in readers:
            stricter = []
            disagreed = 0
            for body, mine in zip(bodies, ours):
                theirs = read(body)
                if mine == theirs or (mine[0] == "refused" and theirs[0] != "whole") or (mine[0] == "unfinished" and theirs[0] == "refused"):
                    continue
                # The same body, and then bytes that one of them refuses as a request, as this server does a bare LF before one. Those are about request
                # lines, not chunks.
                same = mine[0] == theirs[0] == "whole" and mine[1] == theirs[1]
                if same and theirs[2] == "refused":
                    continue
                if mine[0] == "refused" or (same and mine[2] == "refused"):
                    stricter.append(body)
                    continue
                disagreed += 1
                print("%s and this server disagree on %r: this server says %s, and %s %s" % (name, body, mine, name, theirs))
            wrong += disagreed
            if disagreed:
                print("disagreed with %s on %d of %d bodies" % (name, disagreed, len(bodies)))
            else:
                print("agreed with %s on %d bodies, %d of which only this server refuses" % (name, len(bodies), len(stricter)))
            for body in stricter[:12]:
                print("only this server refuses %r" % body)
    finally:
        if node:
            node.kill()
            node.wait()
    sys.exit(1 if wrong else 0)


main()
