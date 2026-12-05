#!/usr/bin/env python3
"""A server that reads one form with Python's own parser, for tests/multipart/test.sh to check what `fetch` sends against something that isn't Sloppy's.

    receive.py PORT_FILE

It writes its port to PORT_FILE, answers one POST with a line for each part (its name, file name, type, length and MD5), and ends.
"""
import email
import email.policy
import hashlib
import http.server
import sys


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        head = b"MIME-Version: 1.0\r\nContent-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n"
        message = email.message_from_bytes(head + body, policy=email.policy.HTTP)
        lines = []
        for part in message.iter_parts():
            content = part.get_payload(decode=True)
            lines.append("%s|%s|%s|%d|%s" % (
                part.get_param("name", header="content-disposition"),
                part.get_filename(),
                part.get("Content-Type"),
                len(content),
                hashlib.md5(content).hexdigest(),
            ))
        answer = ("\n".join(lines) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(answer)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(answer)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as said:
    said.write(str(server.server_address[1]))
server.handle_request()
