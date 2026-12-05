"""
What an idle connection holds, for tests/h2/test.sh: `idle.py PORT PID N WAY` opens N connections to tests/h2/server.slop's plain port, has each do one exchange that
needs a buffer bigger than it starts with, and leaves them all idle. It says how much more the server holds, as `N bytes each`. WAY is `h1`, a 40 KB POST to /echo
that's sent back, or `h2`, HTTP/2 by prior knowledge with a GET of /big that's 200 KB.
"""
import socket
import struct
import sys
import time

port, pid, n, way = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4]


def resident():
    for line in open(f"/proc/{pid}/status"):
        if line.startswith("VmRSS"):
            return int(line.split()[1]) * 1024


def frame(kind, flags, stream, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload


def field(name, value):  # a literal that isn't indexed, which needs no table
    return b"\x00" + bytes([len(name)]) + name + bytes([len(value)]) + value


def h1(s):
    body = b"x" * 40000
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
    got = b""
    while b"\r\n\r\n" not in got:
        got += s.recv(65536)
    head, rest = got.split(b"\r\n\r\n", 1)
    length = int([line for line in head.split(b"\r\n") if line.lower().startswith(b"content-length:")][0].split(b":")[1])
    while len(rest) < length:
        rest += s.recv(65536)


def h2(s):
    block = field(b":method", b"GET") + field(b":scheme", b"http") + field(b":authority", b"a") + field(b":path", b"/big?n=200000")
    window = frame(4, 0, 0, struct.pack(">HI", 4, 0x7FFFFFFF)) + frame(8, 0, 0, struct.pack(">I", 0x7FFFFFFF - 65535))
    s.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + window + frame(4, 1, 0) + frame(1, 5, 1, block))
    have, ended = b"", False
    while not ended:
        have += s.recv(1 << 20)
        while len(have) >= 9:
            length = int.from_bytes(have[:3], "big")
            if len(have) < 9 + length:
                break
            if have[3] == 0 and have[4] & 1:
                ended = True
            have = have[9 + length:]


before = resident()
held = []
for _ in range(n):
    s = socket.create_connection(("127.0.0.1", port))
    (h1 if way == "h1" else h2)(s)
    held.append(s)
# The heap gives back what's freed once the server's had nothing to do for a moment.
time.sleep(3)
print("%d bytes each" % ((resident() - before) // n))
