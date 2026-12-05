#!/usr/bin/env python3
"""An HTTP/2 server over TLS that counts what a client sends against the windows it was given, for tests/multipart/test.sh and tests/fetch/test.sh, which a
server that only answers can't show.

    h2check.py CERT KEY [streams]

It prints `port N`, and a line for each connection when it ends: how many streams, how much DATA, the lowest the connection's window got, and how many frames came
after it had run out. Each stream's window is wide, so the connection's own 65,535 is what holds a client back, and more is only given once the client has gone
quiet, so whatever comes before that was sent without it.

With `streams` it's the other way about: the connection's window is wide and each stream starts with 20,000, with more for a stream only once the client has
gone quiet. The line then also says how many frames came after their stream's window had run out.

Before that line, if any body of 100,000 bytes or more ended, it says how much of all the DATA had come when the first of those did. With several large bodies
sent at once, that's near 100% if they shared the room fairly, and near 100% divided by how many there are if they took it one after another.
"""
import select
import socket
import ssl
import struct
import sys
import threading

STREAM_WINDOW = 1 << 24
NARROW = 20000
LARGE = 100000


def read_exact(s, n):
    out = b""
    while len(out) < n:
        got = s.recv(n - len(out))
        if not got:
            raise EOFError
        out += got
    return out


def frame(kind, flags, stream, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload


def serve(s, narrow):
    window = 65535
    lowest = window
    over = 0
    data = 0
    streams = 0
    each = {}  # what's left of each open stream's window, when it's the streams that are narrow
    got = {}  # how much DATA each stream has sent
    ends = []  # how much DATA had come in all when each large body ended
    over_stream = 0
    try:
        read_exact(s, 24)
        s.sendall(frame(4, 0, 0, struct.pack(">HI", 4, NARROW if narrow else STREAM_WINDOW)))
        if narrow:
            s.sendall(frame(8, 0, 0, struct.pack(">I", (1 << 30) - window)))
            window = 1 << 30
        while True:
            short = [stream for stream, left in each.items() if left < 16384] if narrow else []
            if (short or (not narrow and window < 16384)) and not s.pending():
                quiet = not select.select([s], [], [], 0.03)[0]
                if quiet:
                    if narrow:
                        for stream in short:
                            give = 16384 if each[stream] >= 0 else 16384 - each[stream]
                            each[stream] += give
                            s.sendall(frame(8, 0, stream, struct.pack(">I", give)))
                    else:
                        give = 16384 if window >= 0 else 16384 - window
                        window += give
                        s.sendall(frame(8, 0, 0, struct.pack(">I", give)))
                    continue
            head = read_exact(s, 9)
            length = int.from_bytes(head[:3], "big")
            kind, flags = head[3], head[4]
            stream = int.from_bytes(head[5:], "big") & 0x7FFFFFFF
            payload = read_exact(s, length)
            if kind == 4 and not flags & 1:
                s.sendall(frame(4, 1, 0))
            elif kind == 1:
                streams += 1
                each[stream] = NARROW
            elif kind == 0:
                window -= length
                data += length
                got[stream] = got.get(stream, 0) + length
                if window < 0:
                    over += 1
                lowest = min(lowest, window)
                if narrow and stream in each:
                    each[stream] -= length
                    if each[stream] < 0:
                        over_stream += 1
                if flags & 1:
                    each.pop(stream, None)
                    if got.get(stream, 0) >= LARGE:
                        ends.append(data)
                    s.sendall(frame(1, 4, stream, b"\x88") + frame(0, 1, stream, b"ok"))
            elif kind == 6 and not flags & 1:
                s.sendall(frame(6, 1, 0, payload))
    except (EOFError, OSError):
        pass
    said = "%d streams, %d bytes of DATA, lowest window %s, %d frames past it" % (streams, data, "under 0" if lowest < 0 else "0 or more", over)
    if narrow:
        said += ", %d frames past a stream's" % over_stream
    # Before the line a test waits for, so that it's there too once that is.
    if ends:
        print("the first large body ended after %d%% of the DATA" % (100 * ends[0] // data), flush=True)
    print(said, flush=True)


def main():
    narrow = len(sys.argv) > 3 and sys.argv[3] == "streams"
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(sys.argv[1], sys.argv[2])
    ctx.set_alpn_protocols(["h2"])
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(16)
    print("port %d" % listener.getsockname()[1], flush=True)
    while True:
        raw, _ = listener.accept()
        try:
            s = ctx.wrap_socket(raw, server_side=True)
        except (ssl.SSLError, OSError):
            continue
        threading.Thread(target=serve, args=(s, narrow), daemon=True).start()


main()
