"""A Unix socket for tests/net/unix.slop, as `net` connects to one and can't listen on one. It sends back what it's sent, one connection after another. With
`hold` after the path it takes each connection and never reads it, so that a write to it fills up and waits."""
import os
import socket
import sys

path = sys.argv[1]
hold = len(sys.argv) > 2 and sys.argv[2] == "hold"
if os.path.exists(path):
    os.unlink(path)
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
server.listen(8)
print("listening", flush=True)
kept = []
while True:
    conn, _ = server.accept()
    if hold:
        kept.append(conn)
        continue
    with conn:
        while True:
            try:
                data = conn.recv(65536)
            except OSError:
                break
            if not data:
                break
            try:
                conn.sendall(data)
            except OSError:
                break
