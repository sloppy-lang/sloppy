"""Starts tests/shutdown/server.slop, holds one of every kind of connection open, sends SIGTERM, and says what each one got, one `name: value` line each, for test.sh to
compare: `python3 -I stop.py SERVER DIR WORKERS STOP_DELAY_MS [start]`, where `start` has the server started on a scope instead of listening. Times are milliseconds after the signal. It's a collector for the server's telemetry too."""
import base64
import http.server
import os
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import threading
import time

server_path, work, workers, delay_ms = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
results = {}
lock = threading.Lock()
t0 = None


def ms():
    return int((time.monotonic() - t0) * 1000) if t0 else -1


def note(name, value):
    with lock:
        results[name] = value


class Collector(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path == "/v1/logs" and b"stopped" in body:
            note("otel: the last log line reached the collector", "yes")
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def log_message(self, *args):
        pass


collector = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Collector)
threading.Thread(target=collector.serve_forever, daemon=True).start()

environment = dict(os.environ, OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:%d" % collector.server_address[1])
proc = subprocess.Popen([server_path, work, workers, str(delay_ms)] + sys.argv[5:], stdout=subprocess.PIPE, stderr=open(os.path.join(work, "err"), "w"), env=environment)
lines = []  # (ms, line)
seen = threading.Condition()


def read_out():
    for raw in proc.stdout:
        with seen:
            lines.append((ms(), raw.decode(errors="replace").rstrip("\n")))
            seen.notify_all()
    with seen:
        seen.notify_all()


threading.Thread(target=read_out, daemon=True).start()


def wait_for(text, seconds=15):
    with seen:
        end = time.monotonic() + seconds
        while not any(text in line for _, line in lines):
            left = end - time.monotonic()
            if left <= 0 or proc.poll() is not None:
                return None
            seen.wait(left)
        return next(line for _, line in lines if text in line)


port_line = wait_for("port ")
if not port_line:
    print("the server didn't start")
    sys.exit(1)
port = int(port_line.split()[1])
for name in ("short", "long"):
    if not wait_for("job started " + name):
        print("job %s didn't start" % name)
        sys.exit(1)


def connect():
    s = socket.create_connection(("127.0.0.1", port), timeout=15)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    return s


def ask(s, path):
    s.sendall(("GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n" % path).encode())


def read_response(s):
    """The status, the head's lines and the body, or the reason there isn't one."""
    data = b""
    try:
        while b"\r\n\r\n" not in data:
            got = s.recv(4096)
            if not got:
                return ("closed with nothing", [], b"") if not data else ("closed mid-head", [], b"")
            data += got
    except ConnectionResetError:
        return ("reset", [], b"")
    except socket.timeout:
        return ("timed out", [], b"")
    head, rest = data.split(b"\r\n\r\n", 1)
    head_lines = head.decode().split("\r\n")
    length = 0
    for line in head_lines[1:]:
        key, _, value = line.partition(":")
        if key.lower() == "content-length":
            length = int(value.strip())
    while len(rest) < length:
        got = s.recv(4096)
        if not got:
            break
        rest += got
    return (head_lines[0].split(" ", 2)[1], head_lines, rest)


def connection_header(head_lines):
    for line in head_lines[1:]:
        key, _, value = line.partition(":")
        if key.lower() == "connection":
            return value.strip()
    return "none"


def until_eof(s):
    """What's read until the other side ends, and how it ended."""
    data = b""
    try:
        while True:
            got = s.recv(4096)
            if not got:
                return data, "EOF"
            data += got
    except ConnectionResetError:
        return data, "reset"
    except socket.timeout:
        return data, "timed out"


# Two kept-alive connections, each having had one answer, then idle.
idle = []
for i in range(2):
    s = connect()
    ask(s, "/")
    status, head, _ = read_response(s)
    if status != "200":
        print("the kept-alive connection got %s" % status)
        sys.exit(1)
    idle.append(s)

# Requests in progress: one that ends within the drain, one that doesn't.
slow = connect()
ask(slow, "/slow?ms=1500")
stuck = connect()
ask(stuck, "/slow?ms=60000")

# An event stream that has had its first event.
events = connect()
ask(events, "/events")
first = b""
while b"event 1" not in first:
    first += events.recv(4096)

# A WebSocket that has had an echo.
ws = connect()
key = base64.b64encode(os.urandom(16))
ws.sendall(b"GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: " + key + b"\r\n\r\n")
handshake = b""
while b"\r\n\r\n" not in handshake:
    handshake += ws.recv(1)
mask = os.urandom(4)
ws.sendall(bytes([0x81, 0x80 | 2]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(b"hi")))
echo = ws.recv(4)

time.sleep(0.3)  # for the slow requests to reach their handlers
t0 = time.monotonic()
signalled_at_ms = int(time.time() * 1000)
proc.send_signal(signal.SIGTERM)

threads = []


def watch(name, work_fn):
    t = threading.Thread(target=lambda: work_fn(name))
    t.start()
    threads.append(t)


def watch_idle(name, s):
    def go(_):
        data, how = until_eof(s)
        note(name, "%s at %d ms%s" % (how, ms(), ", with bytes" if data else ""))
    watch(name, go)


watch_idle("idle keep-alive 1", idle[0])


def idle_asks_again(name):
    # A request on a kept-alive connection, a moment after the signal.
    time.sleep(0.1)
    try:
        ask(idle[1], "/")
    except OSError as e:
        note(name, "send failed: %s" % e.__class__.__name__)
        return
    status, head, _ = read_response(idle[1])
    note(name, "%s%s at %d ms" % (status, ", Connection: " + connection_header(head) if head else "", ms()))


watch("idle keep-alive 2, asked again at 100 ms", idle_asks_again)


def in_flight(sock):
    def go(name):
        status, head, body = read_response(sock)
        note(name, "%s%s at %d ms" % (status, ", Connection: " + connection_header(head) if head else "", ms()))
    return go


watch("in-flight 1.5 s request", in_flight(slow))
watch("in-flight 60 s request", in_flight(stuck))


def event_stream(name):
    # It has no length and isn't chunked, so its end is the connection's.
    _, how = until_eof(events)
    note(name, "%s at %d ms" % (how, ms()))


watch("event stream", event_stream)


def web_socket(name):
    data, how = until_eof(ws)
    # Frames from the server aren't masked. Only the close matters.
    at, code = 0, None
    while at + 2 <= len(data):
        opcode, n = data[at] & 0x0F, data[at + 1] & 0x7F
        at += 2
        if n == 126:
            n = struct.unpack("!H", data[at:at + 2])[0]
            at += 2
        if opcode == 8 and n >= 2:
            code = struct.unpack("!H", data[at:at + 2])[0]
        at += n
    note(name, "close %s, then %s at %d ms" % (code, how, ms()))


watch("websocket", web_socket)


def fresh(path, after):
    def go(name):
        time.sleep(after)
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=5)
        except OSError as e:
            note(name, "refused (%s)" % e.__class__.__name__)
            return
        try:
            ask(s, path)
        except OSError as e:
            note(name, "send failed: %s" % e.__class__.__name__)
            return
        status, head, body = read_response(s)
        detail = ""
        if b"stopping" in body:
            detail = " stopping"
        note(name, "%s%s%s" % (status, detail, ", Connection: " + connection_header(head) if head else ""))
    return go


watch("new connection at 50 ms: /readyz", fresh("/readyz", 0.05))
watch("new connection at 50 ms: /livez", fresh("/livez", 0.05))
watch("new connection at 50 ms: /", fresh("/", 0.05))
watch("new connection at 600 ms: /", fresh("/", 0.6))
if delay_ms > 0:
    watch("new connection halfway through the delay: /", fresh("/", delay_ms / 2000))
    watch("new connection halfway through the delay: /readyz", fresh("/readyz", delay_ms / 2000))

try:
    code = proc.wait(timeout=30)
except subprocess.TimeoutExpired:
    proc.kill()
    code = "still running after 30 s"
note("exit code", str(code))
note("took", "%d ms" % ms())
for t in threads:
    t.join(timeout=10)

# The queue, as the process left it.
db = sqlite3.connect(os.path.join(work, "app.db"))
for name in ("short", "long"):
    row = db.execute("select state, attempt from queue_job where kind = 'nap' and payload like ?", ('%"' + name + '"%',)).fetchone()
    note("queue: %s job" % name, "%s, attempt %d" % row if row else "missing")
ticks = [at for at, line in lines if line == "tick ran" and at >= 0]
note("queue: ticks run after the signal", str(len(ticks)))
# A schedule's job is due at the time it's for, so one enqueued during the drain is due after the signal.
later = db.execute("select count(*) from queue_job where kind = 'tick' and run_at > ?", (signalled_at_ms,)).fetchone()[0]
note("queue: ticks scheduled after the signal", str(later))
order = [line for _, line in lines if line in ("listen returned", "worker returned", "defer pool closed", "defer main", "events handler ended") or line.startswith("ws handler saw close")]
note("order of what ran", ", ".join(order))
note("log: the last line on stdout", "yes" if any("stopped" in line for _, line in lines) else "no")
results.setdefault("otel: the last log line reached the collector", "no")
with open(os.path.join(work, "err")) as f:
    errors = f.read().strip()
note("stderr", errors.replace("\n", " | ") if errors else "nothing")

for name in sorted(results):
    print("%s: %s" % (name, results[name]))
