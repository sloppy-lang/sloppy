"""What tests/bodies/test.sh sends: client.py PORT CASE [tls]. Each case prints what it was answered, one line a response, or `closed` where the server
hung up without one, so test.sh compares it with what it should be."""
import socket
import ssl
import sys
import time

port, case = int(sys.argv[1]), sys.argv[2]
tls = len(sys.argv) > 3 and sys.argv[3] == "tls"


def connect():
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    if tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        s = ctx.wrap_socket(s)
    return s


def body(n, seed):
    return bytes((seed + i * 7) % 251 for i in range(n))


def expect(b):
    return f"{len(b)} {sum(b) % 4294967296}"


def post(n, path="/sum", extra=""):
    return f"POST {path} HTTP/1.1\r\nHost: x\r\nContent-Length: {n}\r\n{extra}\r\n".encode()


GET = b"GET / HTTP/1.1\r\nHost: x\r\n\r\n"


class Reader:
    def __init__(self, s):
        self.s, self.buf = s, b""

    def more(self):
        try:
            got = self.s.recv(65536)
        except (ConnectionResetError, ssl.SSLError):
            got = b""
        if not got:
            raise EOFError
        self.buf += got

    def response(self):
        """The next response, as `STATUS BODY`, or `closed`."""
        try:
            while b"\r\n\r\n" not in self.buf:
                self.more()
            head, self.buf = self.buf.split(b"\r\n\r\n", 1)
            lines = head.decode().split("\r\n")
            status = lines[0].split(" ")[1]
            length = 0
            for line in lines[1:]:
                name, _, value = line.partition(":")
                if name.lower() == "content-length":
                    length = int(value)
            while len(self.buf) < length:
                self.more()
            text, self.buf = self.buf[:length], self.buf[length:]
            if status == "100":
                return "100"
            return f"{status} {text.decode(errors='replace').strip()[:40]}"
        except EOFError:
            return "closed"


def show(*lines):
    for line in lines:
        print(line)


def summed(line, b):
    """`200 right` for an answer that's the length and sum of `b`."""
    return "200 right" if line == f"200 {expect(b)}" else line


a, b = body(100000, 1), body(300000, 2)

if case == "pipelined":
    # Two counted bodies and a GET in one write: each body is all of its own bytes and none of the next request's.
    s = connect()
    s.sendall(post(len(a)) + a + post(len(b)) + b + GET)
    r = Reader(s)
    show(summed(r.response(), a), summed(r.response(), b), r.response())
elif case == "dribbled":
    # A body that comes in pieces, the last with the next request after it.
    s = connect()
    c = body(200000, 3)
    s.sendall(post(len(c)) + c[:1000])
    for at in range(1000, 190000, 27000):
        time.sleep(0.01)
        s.sendall(c[at : min(at + 27000, 190000)])
    s.sendall(c[190000:] + GET)
    r = Reader(s)
    show(summed(r.response(), c), r.response())
elif case == "over":
    # More than the length says: what's past it is the next request, here not one, so it's a 400 and the connection ends.
    s = connect()
    s.sendall(post(len(a)) + a + b"NOT A REQUEST\r\n\r\n")
    r = Reader(s)
    show(summed(r.response(), a), r.response()[:4], r.response())
elif case == "under-eof":
    # Less than the length says, and the client goes: no answer, and nothing held.
    s = connect()
    s.sendall(post(len(a)) + a[:50000])
    time.sleep(0.1)
    s.shutdown(socket.SHUT_WR) if not tls else s.unwrap().shutdown(socket.SHUT_WR)
    show(Reader(s).response())
elif case == "under-wait":
    # Less than the length says, and the client waits: a 408 once the request's time is up.
    s = connect()
    s.sendall(post(len(a)) + a[:50000])
    show(Reader(s).response()[:4])
elif case == "continue":
    s = connect()
    s.sendall(post(len(a), extra="Expect: 100-continue\r\n"))
    r = Reader(s)
    first = r.response()
    s.sendall(a)
    show(first, summed(r.response(), a))
elif case == "budget":
    # Two at once against a budget of 150000: the first holds 80000 of its 100000, so the second, of 100000, is turned away, and then the first is answered.
    s1 = connect()
    s1.sendall(post(len(a)) + a[:80000])
    time.sleep(0.3)
    s2 = connect()
    s2.sendall(post(len(a)) + a)
    second = Reader(s2).response()[:4]
    s1.sendall(a[80000:])
    show(second, summed(Reader(s1).response(), a))
elif case == "one":
    s = connect()
    c = body(int(sys.argv[4]), 4)
    s.sendall(post(len(c)) + c)
    show(summed(Reader(s).response(), c)[:4] if len(sys.argv) > 5 else summed(Reader(s).response(), c))
elif case == "get":
    s = connect()
    s.sendall(GET if sys.argv[-1] != "held" else b"GET /held HTTP/1.1\r\nHost: x\r\n\r\n")
    show(Reader(s).response())
