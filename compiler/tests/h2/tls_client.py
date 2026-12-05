"""
An HTTP/2 client over TLS, for what tests/h2/hostile.c does without it, to tests/h2/server.slop's TLS port. It says what the server did, as one line:

  tls_client.py PORT unread        asks for a lot and reads none of it: `closed` once the server has given up on it, or `still open`
  tls_client.py PORT slow-start N  asks for N big answers at once, reads nothing for a second, and then all of them: `N ended`, or how many did before what
"""
import socket
import ssl
import struct
import sys
import time

PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
DATA, HEADERS, SETTINGS, GOAWAY = 0, 1, 4, 7
END_STREAM, END_HEADERS = 1, 4


def frame(kind, flags, stream, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload


def field(name, value):  # a literal that isn't indexed, which needs no table
    return b"\x00" + bytes([len(name)]) + name + bytes([len(value)]) + value


def request(stream, path):
    block = field(b":method", b"GET") + field(b":scheme", b"https") + field(b":authority", b"localhost") + field(b":path", path)
    return frame(HEADERS, END_HEADERS | END_STREAM, stream, block)


port, what = int(sys.argv[1]), sys.argv[2]
context = ssl.create_default_context()
context.check_hostname = False
context.verify_mode = ssl.CERT_NONE
context.set_alpn_protocols(["h2"])
raw = socket.socket()
raw.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)  # so the server's socket fills soon
raw.connect(("127.0.0.1", port))
s = context.wrap_socket(raw, server_hostname="localhost")
if s.selected_alpn_protocol() != "h2":
    print("ALPN chose", s.selected_alpn_protocol())
    sys.exit(1)
# All the window there can be, for every stream and the connection, so only the socket holds the server back. Its SETTINGS are acknowledged before they're read.
s.sendall(PREFACE + frame(SETTINGS, 0, 0, struct.pack(">HI", 4, 0x7FFFFFFF)) + frame(8, 0, 0, struct.pack(">I", 0x7FFFFFFF - 65535)) + frame(SETTINGS, 1, 0))

if what == "unread":
    # One stream, so the buffer it's written from never has to grow under a write that's waiting.
    s.sendall(request(1, b"/big?n=20000000"))
    time.sleep(8)
    # By now the server's closed, and reading finds that once what was already on its way has been read.
    s.settimeout(10)
    try:
        while s.recv(1 << 20):
            pass
        print("closed")
    except socket.timeout:
        print("still open")
    except (ssl.SSLError, OSError):
        print("closed")
elif what == "slow-start":
    count = int(sys.argv[3])
    s.sendall(b"".join(request(2 * i + 1, b"/big?n=1000000") for i in range(count)))
    time.sleep(1)
    s.settimeout(30)
    have, ended, why = b"", 0, "it timed out"
    try:
        while ended < count:
            got = s.recv(1 << 20)
            if not got:
                why = "the connection closed"
                break
            have += got
            while len(have) >= 9:
                length = int.from_bytes(have[:3], "big")
                if len(have) < 9 + length:
                    break
                kind, flags = have[3], have[4]
                if kind == GOAWAY:
                    why = "a GOAWAY"
                if kind in (DATA, HEADERS) and flags & END_STREAM:
                    ended += 1
                have = have[9 + length:]
            if why == "a GOAWAY":
                break
    except socket.timeout:
        pass
    except (ssl.SSLError, OSError) as e:
        why = "TLS: %s" % e
    print("%d ended" % ended if ended == count else "%d ended, then %s" % (ended, why))
else:
    print("no such thing:", what)
    sys.exit(2)
