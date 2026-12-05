#!/usr/bin/env python3
"""A mail server that does what tests/mail/mail.slop asks of it, to see how `import std/mail` takes what real servers do, and what they shouldn't.

    fake_smtp.py DIR CERT KEY

It listens on three ports and prints `ports PLAIN TLS REFUSING`: one that offers STARTTLS, one that's TLS from the start, and one that refuses everyone in its
greeting. The name a client gives in EHLO picks how the server behaves on that connection, as SCENARIOS below says. Each message it takes is added to
DIR/<that name>.json, with what came with it, and so is each command, in DIR/<that name>.log. It runs until it's killed.
"""
import base64
import json
import os
import socket
import ssl
import sys
import threading
import time
from email import policy
from email.parser import BytesParser

DIR, CERT, KEY = sys.argv[1:4]

TLS = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
TLS.load_cert_chain(CERT, KEY)

# What each EHLO name changes. Anything else is an ordinary server.
SCENARIOS = {
    "nostarttls": "offers no STARTTLS",
    "starttls-refused": "offers STARTTLS, then refuses it",
    "injected": "sends a reply of its own after agreeing to STARTTLS, as someone in the middle would",
    "ehlo-refused": "doesn't know EHLO, only HELO",
    "rcpt-refused": "refuses nobody@example.com",
    "temp": "says to try MAIL FROM later",
    "data-refused": "refuses the message once it has it",
    "small": "takes at most 100 bytes",
    "no8bit": "offers neither 8BITMIME nor SMTPUTF8",
    "bad-reply": "answers MAIL FROM with something that isn't SMTP",
    "unicode-reply": "answers MAIL FROM with a code whose third byte starts a character that isn't ASCII",
    "hangup": "hangs up after MAIL FROM",
    "slow": "never answers MAIL FROM",
    "login-only": "offers only AUTH LOGIN",
    "no-auth": "offers no AUTH",
    "close-421": "takes one message on each connection, then refuses the next with 421 and hangs up",
    "multiline-error": "refuses RCPT TO with a reply of several lines",
}


def save(scenario, what, record):
    path = os.path.join(DIR, f"{scenario}.{what}")
    with LOCK:
        if what == "json":
            seen = json.load(open(path)) if os.path.exists(path) else []
            seen.append(record)
            with open(path + ".tmp", "w") as f:
                json.dump(seen, f)
            os.replace(path + ".tmp", path)
        else:
            with open(path, "a") as f:
                f.write(record + "\n")


LOCK = threading.Lock()


def read(record):
    """What a mail reader makes of the message, by Python's own parser, so what's checked is what a reader sees and not only the bytes."""
    message = BytesParser(policy=policy.default).parsebytes(record["data"].encode())
    record["headers"] = list(message.keys())
    record["subject"] = str(message["subject"] or "")
    plain = message.get_body(("plain",))
    page = message.get_body(("html",))
    record["text"] = plain.get_content().replace("\r\n", "\n") if plain else None
    record["html"] = page.get_content().replace("\r\n", "\n") if page else None
    record["attachments"] = [
        {"name": part.get_filename(), "contentType": part.get_content_type(), "size": len(part.get_content()), "inline": part.get("Content-ID")}
        for part in message.walk() if part.get_filename()
    ]
    record["defects"] = [type(d).__name__ for part in message.walk() for d in part.defects]
    return record


class Connection:
    def __init__(self, sock, tls):
        self.sock = sock
        self.tls = tls
        self.buffer = b""
        self.scenario = "unknown"
        self.auth = None
        self.reset()

    def reset(self):
        self.mail_from = None
        self.params = []
        self.rcpt = []

    def send(self, text):
        self.sock.sendall(text.encode())

    def line(self):
        while b"\r\n" not in self.buffer:
            got = self.sock.recv(65536)
            if not got:
                return None
            self.buffer += got
        line, self.buffer = self.buffer.split(b"\r\n", 1)
        return line.decode("utf-8", "replace")

    def extensions(self):
        offered = ["fake.test greets you", "PIPELINING"]
        if self.scenario != "no8bit":
            offered += ["8BITMIME", "SMTPUTF8"]
        offered.append("SIZE 100" if self.scenario == "small" else "SIZE 1000000")
        if self.scenario == "login-only":
            offered.append("AUTH LOGIN")
        elif self.scenario != "no-auth":
            offered.append("AUTH PLAIN LOGIN XOAUTH2")
        if not self.tls and self.scenario != "nostarttls":
            offered.append("STARTTLS")
        return "".join(f"250-{o}\r\n" for o in offered[:-1]) + f"250 {offered[-1]}\r\n"

    def run(self):
        self.send("220-fake.test ESMTP\r\n220 ready when you are\r\n")
        taken = 0
        while True:
            line = self.line()
            if line is None:
                return
            word = line.split(" ", 1)[0].upper()
            shown = line if word != "AUTH" else "AUTH " + line.split(" ")[1]
            if word == "EHLO":
                self.scenario = line.split(" ", 1)[1] if " " in line else ""
            save(self.scenario, "log", shown)
            if word == "EHLO":
                if self.scenario == "ehlo-refused":
                    self.send("502 5.5.1 what's EHLO\r\n")
                else:
                    self.send(self.extensions())
            elif word == "HELO":
                self.send("250 fake.test\r\n")
            elif word == "STARTTLS":
                if self.scenario == "starttls-refused":
                    self.send("454 4.7.0 TLS not available\r\n")
                    continue
                if self.scenario == "injected":
                    self.send("220 go ahead\r\n250 something from someone else\r\n")
                else:
                    self.send("220 go ahead\r\n")
                try:
                    self.sock = TLS.wrap_socket(self.sock, server_side=True)
                except (ssl.SSLError, OSError):
                    return
                self.tls = True
                self.buffer = b""
            elif word == "AUTH":
                self.authenticate(line)
            elif word == "MAIL":
                if self.scenario == "temp":
                    self.send("451 4.3.0 try again later\r\n")
                elif self.scenario == "bad-reply":
                    self.send("hello there\r\n")
                elif self.scenario == "unicode-reply":
                    self.send("25é hello\r\n")
                elif self.scenario == "hangup":
                    return
                elif self.scenario == "slow":
                    time.sleep(5)
                    return
                elif self.scenario == "close-421" and taken > 0:
                    self.send("421 4.7.0 one at a time\r\n")
                    return
                else:
                    head, _, params = line[len("MAIL FROM:"):].partition(" ")
                    self.mail_from = head.strip("<>")
                    self.params = params.split() if params else []
                    self.send("250 2.1.0 ok\r\n")
            elif word == "RCPT":
                to = line[len("RCPT TO:"):].strip("<>")
                if to == "nobody@example.com" and self.scenario == "rcpt-refused":
                    self.send("550 5.1.1 no such user\r\n")
                elif to == "nobody@example.com" and self.scenario == "multiline-error":
                    self.send("550-5.1.1 no such user\r\n550-5.1.1 not here\r\n550 5.1.1 not anywhere\r\n")
                else:
                    self.rcpt.append(to)
                    self.send("250 2.1.5 ok\r\n")
            elif word == "DATA":
                self.send("354 go on\r\n")
                data = []
                while True:
                    part = self.line()
                    if part is None:
                        return
                    if part == ".":
                        break
                    data.append(part[1:] if part.startswith(".") else part)
                if self.scenario == "data-refused":
                    self.send("554 5.7.1 that looks like spam\r\n")
                    self.reset()
                    continue
                save(self.scenario, "json", read({
                    "from": self.mail_from, "params": self.params, "rcpt": self.rcpt, "data": "\r\n".join(data) + "\r\n",
                    "tls": self.tls, "auth": self.auth,
                }))
                taken += 1
                self.reset()
                self.send(f"250 2.0.0 queued as Q{taken}\r\n")
            elif word == "RSET":
                self.reset()
                self.send("250 2.0.0 reset\r\n")
            elif word == "QUIT":
                self.send("221 2.0.0 bye\r\n")
                return
            else:
                self.send("500 5.5.2 what\r\n")

    def authenticate(self, line):
        parts = line.split(" ")
        mechanism = parts[1].upper()
        if mechanism == "PLAIN":
            _, user, password = base64.b64decode(parts[2]).decode().split("\0")
            ok = user == "ada" and password == "secret"
        elif mechanism == "LOGIN":
            self.send("334 VXNlcm5hbWU6\r\n")
            user = base64.b64decode(self.line()).decode()
            self.send("334 UGFzc3dvcmQ6\r\n")
            password = base64.b64decode(self.line()).decode()
            ok = user == "ada" and password == "secret"
        elif mechanism == "XOAUTH2":
            fields = base64.b64decode(parts[2]).decode().split("\x01")
            user = fields[0].removeprefix("user=")
            ok = user == "ada" and fields[1] == "auth=Bearer good-token"
            if not ok:
                why = base64.b64encode(json.dumps({"status": "401", "schemes": "bearer"}).encode()).decode()
                self.send(f"334 {why}\r\n")
                self.line()
                self.send("535 5.7.8 token refused\r\n")
                return
        else:
            self.send("504 5.5.4 not that one\r\n")
            return
        if ok:
            self.auth = f"{mechanism} {user}"
            self.send("235 2.7.0 welcome\r\n")
        else:
            self.send("535 5.7.8 wrong password\r\n")


def serve(listener, tls, refusing):
    while True:
        sock, _ = listener.accept()

        def handle(sock=sock):
            try:
                if refusing:
                    sock.sendall(b"554 5.3.2 not today\r\n")
                    sock.close()
                    return
                if tls:
                    sock = TLS.wrap_socket(sock, server_side=True)
                Connection(sock, tls).run()
            except (OSError, ssl.SSLError, ValueError, IndexError):
                pass
            finally:
                try:
                    sock.close()
                except OSError:
                    pass

        threading.Thread(target=handle, daemon=True).start()


listeners = []
for _ in range(3):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0))
    s.listen(64)
    listeners.append(s)
for s, tls, refusing in zip(listeners, [False, True, False], [False, False, True]):
    threading.Thread(target=serve, args=(s, tls, refusing), daemon=True).start()
print("ports " + " ".join(str(s.getsockname()[1]) for s in listeners), flush=True)
threading.Event().wait()
