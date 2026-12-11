"""A server that says it's switching to a WebSocket, but with the wrong `Sec-WebSocket-Accept`, or none of the rest: `python3 -I liar.py KIND [CERT KEY]`. Prints
its port, then answers one connection, over TLS if it's given a certificate.

Or one that switches as it should, and then:
  huge-frame    sends the head of a frame that says it's 4 EiB, and prints the code of the close it gets back
  big-message   waits for a message, sends one of 4 MiB, one of 140,000 bytes in two fragments with a PING between them, one of 300,000 in two, and a small
                one, and waits for the close
  slow-reader   reads a message 64 KiB every 20 ms, from a socket with a small buffer, and prints how much of it came
  big-frames    sends four binary messages of 256 MiB, each one frame, and reads what comes back until the client's close
  ping-flood    sends 200,000 empty PINGs as fast as the client takes them, then closes, and prints whether the client's other task had a turn at least
                every 5,000 PONGs, as it says by sending a message each time

It gives up after a minute, and on a client that leaves before it's asked, so a client that never came can't leave the test waiting on it for ever."""
import base64
import hashlib
import socket
import ssl
import sys
import threading
import time

kind = sys.argv[1]
listener = socket.socket()
if kind == "slow-reader":
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
listener.bind(("127.0.0.1", 0))
listener.listen(1)
listener.settimeout(60)
print(listener.getsockname()[1], flush=True)
conn, _ = listener.accept()
conn.settimeout(60)
if len(sys.argv) > 3:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[2], sys.argv[3])
    conn = context.wrap_socket(conn, server_side=True)
head = b""
while b"\r\n\r\n" not in head:
    more = conn.recv(1024)
    if not more:
        sys.exit(1)
    head += more


def exactly(n, pause=0.0):
    """`n` bytes, and with `pause`, that long a wait after each 64 KiB."""
    got = bytearray()
    since = 0
    while len(got) < n:
        more = conn.recv(min(65536, n - len(got)))
        if not more:
            raise EOFError
        got += more
        since += len(more)
        if pause and since >= 65536:
            time.sleep(pause)
            since = 0
    return bytes(got)


def frame(pause=0.0):
    """A client's frame: its opcode and its payload, unmasked."""
    first, second = exactly(2)
    length = second & 0x7F
    if length == 126:
        length = int.from_bytes(exactly(2), "big")
    elif length == 127:
        length = int.from_bytes(exactly(8), "big")
    mask = exactly(4)
    payload = exactly(length, pause=pause)
    return first & 0x0F, bytes(b ^ mask[i % 4] for i, b in enumerate(payload)) if length < 1000 else payload


if kind == "wrong-accept":
    conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
elif kind == "not-websocket":
    conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: h2c\r\nConnection: Upgrade\r\n\r\n")
else:
    key = [line.split(b":", 1)[1].strip() for line in head.split(b"\r\n") if line.lower().startswith(b"sec-websocket-key:")][0]
    accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
    conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
    try:
        if kind == "huge-frame":
            conn.sendall(b"\x82\x7f" + (1 << 62).to_bytes(8, "big"))
            opcode, payload = frame()
            print(f"close {int.from_bytes(payload[:2], 'big')}" if opcode == 8 else f"opcode {opcode}", flush=True)
        elif kind == "big-message":
            frame()
            conn.sendall(b"\x81\x7f" + (4 << 20).to_bytes(8, "big") + b"m" * (4 << 20))
            # Then a message of 140,000 bytes in two fragments with a PING between them, one of 300,000 in two, larger than the one before it, and a small one in
            # the same write behind them.
            piece = (70000).to_bytes(8, "big")
            larger = (150000).to_bytes(8, "big")
            conn.sendall(b"\x01\x7f" + piece + b"x" * 70000 + b"\x89\x02hi" + b"\x80\x7f" + piece + b"y" * 70000
                         + b"\x01\x7f" + larger + b"z" * 150000 + b"\x80\x7f" + larger + b"w" * 150000 + b"\x81\x05after")
            while frame()[0] != 8:
                pass
            conn.sendall(b"\x88\x02\x03\xe8")
        elif kind == "ping-flood":
            # What comes back is read as frames: the client's PONGs, and the messages its other task sends each time it has a turn. The most PONGs between
            # two of those is how long the reader went without giving way, counted in frames, which doesn't depend on how busy the machine is.
            seen = {"pongs": 0, "messages": 0, "most": 0}

            def drain():
                buf = bytearray()
                at = 0
                run = 0
                try:
                    while True:
                        more = conn.recv(1 << 16)
                        if not more:
                            return
                        buf += more
                        while len(buf) - at >= 6:
                            size = buf[at + 1] & 0x7F
                            if len(buf) - at < 6 + size:
                                break
                            opcode = buf[at] & 0x0F
                            if opcode == 10:
                                seen["pongs"] += 1
                                run += 1
                            elif opcode in (1, 2):
                                seen["messages"] += 1
                                seen["most"] = max(seen["most"], run)
                                run = 0
                            at += 6 + size
                        del buf[:at]
                        at = 0
                except OSError:
                    pass
                finally:
                    seen["most"] = max(seen["most"], run)

            reader = threading.Thread(target=drain, daemon=True)
            reader.start()
            # A count and not a time, so the client has the same work to do however busy the machine is.
            conn.sendall(b"\x89\x00" * 200000 + b"\x88\x02\x03\xe8")
            reader.join(20)
            if seen["most"] >= 5000:
                print(f"{seen['most']} PONGs in a row", flush=True)
            elif seen["pongs"] < 20000 or seen["messages"] < 10:
                print(f"too little: {seen['pongs']} PONGs and {seen['messages']} messages", flush=True)
            else:
                print("gave way", flush=True)
        elif kind == "big-frames":
            payload = b"b" * (256 << 20)
            for _ in range(4):
                conn.sendall(b"\x82\x7f" + len(payload).to_bytes(8, "big"))
                conn.sendall(payload)
            while frame()[0] != 8:
                pass
            conn.sendall(b"\x88\x02\x03\xe8")
            print("sent", flush=True)
        elif kind == "slow-reader":
            opcode, payload = frame(pause=0.02)
            print(f"got {len(payload)}", flush=True)
            conn.sendall(b"\x88\x02\x03\xe8")
            while frame()[0] != 8:
                pass
    except (EOFError, OSError, ValueError) as e:
        print(f"ended {type(e).__name__}", flush=True)
conn.close()
