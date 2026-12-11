"""Frames a browser would never send, over a plain socket: `python3 -I frames.py PORT SCENARIO`. Prints what came back, one line for each thing, for test.sh to compare."""
import base64
import os
import socket
import ssl
import struct
import sys
import time

port, scenario = int(sys.argv[1]), sys.argv[2]


def connect(path="/echo", extra=b""):
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    # With WSS_CA, it's TLS, trusting only that certificate.
    if os.environ.get("WSS_CA"):
        s = ssl.create_default_context(cafile=os.environ["WSS_CA"]).wrap_socket(s, server_hostname="localhost")
    key = base64.b64encode(os.urandom(16))
    s.sendall(b"GET " + path.encode() + b" HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: " + key + b"\r\n" + extra + b"\r\n")
    head = b""
    while b"\r\n\r\n" not in head:
        got = s.recv(1)
        if not got:
            break
        head += got
    status = head.split(b"\r\n", 1)[0].decode()
    if " 101 " not in status:
        print("refused", status)
        sys.exit(0)
    return s


def frame(opcode, payload=b"", fin=True, mask=True, rsv=0, length=None):
    n = len(payload) if length is None else length
    first = (0x80 if fin else 0) | rsv | opcode
    if n < 126:
        head = struct.pack("!BB", first, (0x80 if mask else 0) | n)
    elif n <= 0xFFFF:
        head = struct.pack("!BBH", first, (0x80 if mask else 0) | 126, n)
    else:
        head = struct.pack("!BBQ", first, (0x80 if mask else 0) | 127, n)
    if not mask:
        return head + payload
    key = os.urandom(4)
    whole = (key * (len(payload) // 4 + 1))[: len(payload)]
    return head + key + (int.from_bytes(payload, "big") ^ int.from_bytes(whole, "big")).to_bytes(len(payload), "big")


def read_frame(s):
    def exactly(n):
        out = b""
        while len(out) < n:
            got = s.recv(n - len(out))
            if not got:
                raise EOFError
            out += got
        return out

    first, second = exactly(2)
    n = second & 0x7F
    if n == 126:
        n = struct.unpack("!H", exactly(2))[0]
    elif n == 127:
        n = struct.unpack("!Q", exactly(8))[0]
    if second & 0x80:
        print("the server masked a frame")
    return first & 0x0F, exactly(n), bool(first & 0x80)


def hear(s, limit=20):
    """Prints each frame until the server closes the connection."""
    for _ in range(limit):
        try:
            opcode, payload, fin = read_frame(s)
        except (EOFError, ConnectionResetError, socket.timeout) as e:
            print("ended", type(e).__name__)
            return
        if opcode == 8:
            code = struct.unpack("!H", payload[:2])[0] if len(payload) >= 2 else None
            print("close", code, payload[2:].decode())
            # Answer it, as a client should, and see that the server then ends the connection.
            try:
                s.sendall(frame(8, payload[:2]))
            except OSError:
                pass
        elif opcode == 1:
            print("text", payload.decode())
        else:
            print("frame", opcode, payload.hex())


if scenario == "slow-reader":
    # Asks for a flood and never reads it, so the server's sends fill up and it gives up after `readTimeout`. It stays connected for that long and more.
    s = connect("/flood")
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    time.sleep(float(sys.argv[3]))
    print("waited")
    sys.exit(0)
if scenario == "ping-while-stalled":
    # The flood again, unread, and then a ping: its pong waits behind the send that can't go, and the server, given as PID, waits without looking again and
    # again, so it's hardly woken. Says how many times its threads gave way in 0.8 s.
    def switches(pid):
        total = 0
        for task in os.listdir(f"/proc/{pid}/task"):
            for line in open(f"/proc/{pid}/task/{task}/status"):
                if line.startswith(("voluntary_ctxt_switches", "nonvoluntary_ctxt_switches")):
                    total += int(line.split()[1])
        return total

    s = connect("/flood")
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    time.sleep(0.3)
    s.sendall(frame(9, b"hi"))
    time.sleep(0.1)
    before = switches(sys.argv[3])
    time.sleep(0.8)
    print("woken", switches(sys.argv[3]) - before)
    sys.exit(0)
if scenario == "guarded":
    s = connect("/guarded", b"X-Key: sesame\r\n")
    print(read_frame(s)[:2])
    sys.exit(0)
if scenario == "origin-listed":
    s = connect("/elsewhere", b"Origin: https://App.Example.com\r\n")
    print(read_frame(s)[:2])
    sys.exit(0)
if scenario == "origin-same":
    s = connect("/echo", b"Origin: http://127.0.0.1\r\n")
    print("opened")
    sys.exit(0)
if scenario == "origin-other":
    s = connect("/echo", b"Origin: https://evil.example\r\n")
    print("opened")
    sys.exit(0)
s = connect()
if scenario == "unmasked":
    s.sendall(frame(1, b"hello", mask=False))
    hear(s)
elif scenario == "rsv":
    s.sendall(frame(1, b"hello", rsv=0x40))
    hear(s)
elif scenario == "fragments":
    # A message in three pieces, with a ping between two of them, which is answered first.
    s.sendall(frame(1, b"one ", fin=False) + frame(9, b"are you there") + frame(0, b"two ", fin=False) + frame(0, b"three"))
    print(read_frame(s)[:2])
    print(read_frame(s)[:2])
    s.sendall(frame(8, struct.pack("!H", 1000)))
    hear(s)
elif scenario == "large-messages":
    # Messages of 64 KiB, the most the server takes, each of which goes with its own buffer, and what comes after each: a message already behind it in the
    # same read, a ping between fragments, a buffer that grew more than its message needed, and a small message. Each comes back whole.
    def heard():
        opcode, payload, _ = read_frame(s)
        if opcode == 10:
            print("pong", payload.decode())
        else:
            print("text", len(payload), "whole" if payload == expected.pop(0) else "changed")

    whole, half, rest = b"a" * 65536, b"b" * 30000, b"c" * 35526
    expected = [whole, b"after"]
    s.sendall(frame(1, whole) + frame(1, b"after"))
    heard()
    heard()
    expected = [b"0123456789" + half + rest]
    s.sendall(frame(1, b"0123456789", fin=False) + frame(0, half, fin=False) + frame(9, b"between") + frame(0, rest))
    heard()
    heard()
    expected = [whole, b"last"]
    s.sendall(frame(1, whole, fin=False) + frame(0, b"") + frame(1, b"last"))
    heard()
    heard()
    # Messages in fragments straight after one that took its buffer, which start as large as that was: a small one, and one just that size.
    expected = [whole, b"small", whole, half + rest + b"d" * 10]
    s.sendall(frame(1, whole) + frame(1, b"sm", fin=False) + frame(0, b"all") + frame(1, whole) + frame(1, half, fin=False) + frame(0, rest + b"d" * 10))
    for _ in expected[:]:
        heard()
    s.sendall(frame(8, struct.pack("!H", 1000)))
    hear(s)
elif scenario == "continuation-first":
    s.sendall(frame(0, b"nothing to continue"))
    hear(s)
elif scenario == "interrupted":
    s.sendall(frame(1, b"one", fin=False) + frame(1, b"two"))
    hear(s)
elif scenario == "bad-utf8":
    s.sendall(frame(1, b"\xff\xfe"))
    hear(s)
elif scenario == "split-utf8":
    # A character split across fragments is fine, as it's the whole message that has to be UTF-8.
    s.sendall(frame(1, "ø".encode()[:1], fin=False) + frame(0, "ø".encode()[1:]))
    print(read_frame(s)[:2])
    s.sendall(frame(8, struct.pack("!H", 1000)))
    hear(s)
elif scenario == "long-ping":
    s.sendall(frame(9, b"x" * 126))
    hear(s)
elif scenario == "bad-close-code":
    s.sendall(frame(8, struct.pack("!H", 1005)))
    hear(s)
elif scenario == "close-no-code":
    s.sendall(frame(8))
    hear(s)
elif scenario == "unknown-opcode":
    s.sendall(frame(3, b""))
    hear(s)
elif scenario == "huge-length":
    s.sendall(frame(2, b"", length=1 << 40)[:14])
    hear(s)
elif scenario == "drip":
    # One frame a byte at a time, which is fine as long as it all comes within `readTimeout`.
    whole = frame(1, b"dripped")
    for b in whole:
        s.sendall(bytes([b]))
        time.sleep(0.01)
    print(read_frame(s)[:2])
    s.sendall(frame(8, struct.pack("!H", 1000)))
    hear(s)
elif scenario == "stalled":
    # Half a frame, and then nothing: the server gives up on it after `readTimeout`.
    s.sendall(frame(1, b"never finished")[:4])
    hear(s)
elif scenario == "vanish":
    s.sendall(frame(1, b"and then gone"))
    print(read_frame(s)[:2])
    s.close()
    print("gone")
elif scenario == "early":
    # Frames sent along with the handshake, before the `101`, which a client shouldn't do, and which are still the first frames.
    s.close()
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.sendall(b"GET /echo HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n" + frame(1, b"eager"))
    head = b""
    while b"\r\n\r\n" not in head:
        head += s.recv(1)
    print("accept", [line for line in head.decode().split("\r\n") if line.lower().startswith("sec-websocket-accept")])
    print(read_frame(s)[:2])
    s.sendall(frame(8, struct.pack("!H", 1000)))
    hear(s)
else:
    print("no such scenario", scenario)
    sys.exit(2)
