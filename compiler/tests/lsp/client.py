#!/usr/bin/env python3
"""`sloppy lsp` as an editor sees it: real JSON-RPC over pipes, on files written here.

    client.py SLOPPY WORK [CASE...]

Every wait is on something that can be seen, with a limit that's only there for when it never happens, so a busy machine makes this slower and not wrong. A
server is only ever stopped by its own number, as are the forks it starts, which are found from its entry in /proc.
"""
import json
import os
import queue
import shutil
import signal
import subprocess
import sys
import threading
import time
import traceback

SLOPPY = os.path.abspath(sys.argv[1])
WORK = os.path.abspath(sys.argv[2])
LIMIT = 30.0

PARSE_ERROR, INVALID_REQUEST, METHOD_NOT_FOUND = -32700, -32600, -32601
INTERNAL_ERROR, NOT_INITIALIZED = -32603, -32002
CANCELLED, CONTENT_MODIFIED, REQUEST_FAILED = -32800, -32801, -32803


class Failed(Exception):
    pass


def expect(condition, what):
    if not condition:
        raise Failed(what)


def equal(got, wanted, what):
    if got != wanted:
        raise Failed(f"{what}: got {got!r}, wanted {wanted!r}")


def uri(path):
    # What VS Code's `Uri.file` makes of a path.
    safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-._~"
    return "file://" + "".join(chr(b) if chr(b) in safe else f"%{b:02X}" for b in path.encode())


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="") as f:
        f.write(text)
    return path


def fresh(name):
    path = os.path.join(WORK, name)
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(path)
    return path


def units(text):
    return len(text.encode("utf-16-le")) // 2


def position(text, needle, into=0):
    """Where `needle` first is in `text`, as an editor says it, `into` characters along."""
    return position_at(text, text.index(needle) + into)


def position_at(text, at):
    before = text[:at]
    line = before.count("\n")
    start = before.rfind("\n") + 1
    return {"line": line, "character": units(before[start:])}


def text_in(text, lsp_range):
    """What a range covers, as the editor would work it out."""
    lines = text.split("\n")

    def offset(pos):
        line = pos["line"]
        total = sum(len(l) + 1 for l in lines[:line])
        consumed, i = 0, 0
        while i < len(lines[line]) and consumed < pos["character"]:
            consumed += units(lines[line][i])
            i += 1
        expect(consumed == pos["character"], f"{pos} isn't on a character boundary, or it's past the end of its line")
        return total + i

    return text[offset(lsp_range["start"]) : offset(lsp_range["end"])]


class Client:
    """A server, and what it's said so far. Whatever isn't framed properly on its stdout fails the test."""

    def __init__(self, initialize=True, read=True):
        self.process = subprocess.Popen([SLOPPY, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=WORK)
        self.next_id = 0
        self.replies = {}
        self.notifications = []
        self.changed = threading.Condition()
        self.bad_framing = None
        self.ended = False
        self.reader = threading.Thread(target=self.read_all, daemon=True)
        if read:
            self.reader.start()
        if initialize:
            self.call("initialize", {"processId": os.getpid(), "rootUri": None, "capabilities": {}})
            self.notify("initialized", {})

    def read_all(self):
        stream = self.process.stdout
        while True:
            line = stream.readline()
            if line == b"":
                break
            length = None
            while line not in (b"\r\n", b""):
                if line.lower().startswith(b"content-length:"):
                    length = int(line.split(b":")[1])
                line = stream.readline()
            if length is None:
                self.bad_framing = "a message with no length"
                break
            body = stream.read(length)
            try:
                message = json.loads(body.decode())
            except ValueError as e:
                self.bad_framing = f"not JSON: {e}: {body[:200]!r}"
                break
            with self.changed:
                if "id" in message:
                    self.replies[message["id"]] = message
                else:
                    self.notifications.append(message)
                self.changed.notify_all()
        with self.changed:
            self.ended = True
            self.changed.notify_all()

    def send_raw(self, data):
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def send(self, message):
        body = json.dumps(message).encode()
        self.send_raw(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))

    def notify(self, method, params=None):
        self.send({"jsonrpc": "2.0", "method": method, "params": params})

    def request(self, method, params=None):
        self.next_id += 1
        self.send({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params})
        return self.next_id

    def wait(self, ready, what, limit=LIMIT):
        until = time.monotonic() + limit
        with self.changed:
            while True:
                expect(self.bad_framing is None, f"bad framing: {self.bad_framing}")
                got = ready()
                if got:
                    return got
                left = until - time.monotonic()
                if left <= 0:
                    raise Failed(f"timed out waiting for {what}")
                self.changed.wait(min(left, 0.25))

    def reply_to(self, id, limit=LIMIT):
        return self.wait(lambda: self.replies.get(id), f"a reply to {id}", limit)

    def call(self, method, params=None, limit=LIMIT):
        return self.reply_to(self.request(method, params), limit)

    def result(self, method, params=None, limit=LIMIT):
        reply = self.call(method, params, limit)
        expect("error" not in reply, f"{method} failed: {reply.get('error')}")
        return reply["result"]

    def error(self, method, params=None):
        reply = self.call(method, params)
        expect("error" in reply, f"{method} should have failed, and it says {reply.get('result')}")
        return reply["error"]

    def open(self, path, text=None, version=1):
        if text is None:
            with open(path, newline="") as f:
                text = f.read()
        self.notify("textDocument/didOpen", {"textDocument": {"uri": uri(path), "languageId": "sloppy", "version": version, "text": text}})
        return text

    def change(self, path, version, text):
        self.notify("textDocument/didChange", {"textDocument": {"uri": uri(path), "version": version}, "contentChanges": [{"text": text}]})

    def edit(self, path, version, *changes):
        self.notify("textDocument/didChange", {"textDocument": {"uri": uri(path), "version": version}, "contentChanges": list(changes)})

    def published(self, path):
        with self.changed:
            return [n["params"] for n in self.notifications if n["method"] == "textDocument/publishDiagnostics" and n["params"]["uri"] == uri(path)]

    def diagnostics(self, path, version=None, seen=0, limit=LIMIT):
        """The next diagnostics for a file after the first `seen`, at that version if it says."""

        def ready():
            for params in self.published(path)[seen:]:
                if version is None or params.get("version") == version:
                    return params
            return None

        return self.wait(ready, f"diagnostics for {path} at {version}", limit)["diagnostics"]

    def forks(self):
        return children_of(self.process.pid)

    def at(self, path, position):
        return {"textDocument": {"uri": uri(path)}, "position": position}

    def stop(self):
        """Ends it properly, and it has to go, leaving nothing."""
        everything = descendants(self.process.pid)
        if self.process.poll() is None:
            try:
                self.result("shutdown")
                self.notify("exit")
                self.process.stdin.close()
            except (BrokenPipeError, ValueError):
                pass
        code = self.process.wait(LIMIT)
        self.reader.join(LIMIT)
        all_gone(everything)
        return code

    def kill(self):
        everything = descendants(self.process.pid)
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait(LIMIT)
        for pid in everything:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass


def children_of(pid):
    try:
        with open(f"/proc/{pid}/task/{pid}/children") as f:
            return [int(word) for word in f.read().split()]
    except OSError:
        return []


def descendants(pid):
    found = []
    for child in children_of(pid):
        found.append(child)
        found.extend(descendants(child))
    return found


def alive(pid):
    try:
        with open(f"/proc/{pid}/stat") as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        return False


def all_gone(pids):
    until = time.monotonic() + LIMIT
    while any(alive(pid) for pid in pids):
        expect(time.monotonic() < until, f"still running: {[p for p in pids if alive(p)]}")
        time.sleep(0.01)


def wait_until(condition, what, limit=LIMIT):
    until = time.monotonic() + limit
    while True:
        got = condition()
        if got:
            return got
        expect(time.monotonic() < until, f"timed out waiting for {what}")
        time.sleep(0.005)


# The cases.


def case_framing():
    client = Client(initialize=False)
    # One byte at a time, so a read gets part of a header.
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"capabilities": {}}}).encode()
    for byte in b"Content-Length: %d\r\n\r\n" % len(body) + body:
        client.send_raw(bytes([byte]))
    client.reply_to(1)
    # Several in one read, with a header that isn't its usual self and one that doesn't matter.
    many = b""
    for i in range(2, 12):
        body = json.dumps({"jsonrpc": "2.0", "id": i, "method": "nothing/atAll", "params": {}}).encode()
        many += b"content-length:%d\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n%s" % (len(body), body)
    client.send_raw(many)
    for i in range(2, 12):
        equal(client.reply_to(i)["error"]["code"], METHOD_NOT_FOUND, "an unknown method")
    # A message split in the middle, and a second that starts in the same read as the end of the first.
    a = json.dumps({"jsonrpc": "2.0", "id": 20, "method": "nothing/atAll"}).encode()
    b = json.dumps({"jsonrpc": "2.0", "id": "text id", "method": "nothing/atAll"}).encode()
    whole = b"Content-Length: %d\r\n\r\n%s" % (len(a), a) + b"Content-Length: %d\r\n\r\n%s" % (len(b), b)
    cut = len(whole) // 3
    client.send_raw(whole[:cut])
    time.sleep(0.02)
    client.send_raw(whole[cut:])
    client.reply_to(20)
    client.reply_to("text id")
    # A body with a line break in it, and a multi-byte character cut across reads.
    path = fresh("framing") + "/a.slop"
    text = 'fn main() {\n  print("🎉")\n}\n'
    message = json.dumps({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": uri(path), "languageId": "sloppy", "version": 1, "text": text}}}, ensure_ascii=False, indent=1).encode()
    data = b"Content-Length: %d\r\n\r\n%s" % (len(message), message)
    emoji = data.index("🎉".encode())
    client.send_raw(data[: emoji + 2])
    time.sleep(0.02)
    client.send_raw(data[emoji + 2 :])
    equal(client.diagnostics(path, 1), [], "what came in pieces")
    equal(client.stop(), 0, "the exit code")


def case_mistakes_in_messages():
    client = Client()
    client.send_raw(b"Content-Length: 8\r\n\r\nnot json")
    client.wait(lambda: any(r.get("error", {}).get("code") == PARSE_ERROR for r in [client.replies.get(None, {})]), "a parse error")
    del client.replies[None]
    body = b"[1, 2, 3]"
    client.send_raw(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))
    client.wait(lambda: client.replies.get(None, {}).get("error", {}).get("code") == INVALID_REQUEST, "not an object")
    del client.replies[None]
    client.send_raw(b"X-Nothing: 1\r\n\r\n")
    client.wait(lambda: client.replies.get(None, {}).get("error", {}).get("code") == PARSE_ERROR, "a header with no length")
    del client.replies[None]
    # Deep enough to run a recursive parser out of stack, and that's this process, so it has to be turned away. In a string it's only text.
    body = b"[" * 1000000
    client.send_raw(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))
    client.wait(lambda: client.replies.get(None, {}).get("error", {}).get("code") == PARSE_ERROR, "nesting too deep")
    del client.replies[None]
    body = json.dumps({"jsonrpc": "2.0", "id": "deep", "method": "nothing/atAll", "params": {"text": "[{" * 100000}}).encode()
    client.send_raw(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))
    equal(client.reply_to("deep")["error"]["code"], METHOD_NOT_FOUND, "brackets in a string")
    equal(client.result("textDocument/hover"), None, "hover with no params")
    equal(client.result("textDocument/hover", {"textDocument": 3, "position": "nowhere"}), None, "hover with params of the wrong types")
    # What isn't text, and half a character, are text with something odd in them.
    path = fresh("mistakes") + "/a.slop"
    body = b'{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"%s","version":1,"text":"fn main() {\\n  \\ud83d \\u0000\\u0001 nope\\n}\\n"}}}' % uri(path).encode()
    client.send_raw(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))
    expect(client.diagnostics(path, 1), "it has mistakes")
    # It's all still going, and a reply to something it didn't ask is passed over.
    client.send({"jsonrpc": "2.0", "id": 999, "result": None})
    equal(client.error("nothing/atAll")["code"], METHOD_NOT_FOUND, "still answering")
    equal(client.stop(), 0, "the exit code")
    # Past any size a message could be, there's nothing to do but go, rather than wait for it.
    client = Client()
    client.send_raw(b"Content-Length: 99999999999\r\n\r\n")
    equal(client.process.wait(LIMIT), 1, "the exit code after a message too big")
    client.kill()
    client = Client()
    # It may stop reading, and go, before all of this is written.
    try:
        client.send_raw(b"x" * 100000)
    except BrokenPipeError:
        try:
            client.process.stdin.close()
        except BrokenPipeError:
            pass
    equal(client.process.wait(LIMIT), 1, "the exit code after a header that doesn't end")
    client.kill()


def case_before_initialize():
    client = Client(initialize=False)
    path = fresh("before") + "/a.slop"
    equal(client.error("textDocument/hover", client.at(path, {"line": 0, "character": 0}))["code"], NOT_INITIALIZED, "a request first")
    client.open(path, "nope\n")  # a notification is dropped
    reply = client.call("initialize", {"capabilities": {}})
    expect("capabilities" in reply["result"], "initialize answers")
    equal(client.call("initialize", {"capabilities": {}})["error"]["code"], INVALID_REQUEST, "initializing twice")
    time.sleep(0.3)
    equal(client.published(path), [], "what was opened too soon")
    client.open(path, "fn main() {\n  nope\n}\n", 2)
    expect(client.diagnostics(path, 2), "after that, it counts")
    equal(client.stop(), 0, "the exit code")


def case_shutdown_and_exit():
    client = Client()
    path = fresh("shutdown") + "/a.slop"
    client.open(path, "fn main() {\n}\n")
    client.diagnostics(path, 1)
    equal(client.result("shutdown"), None, "shutdown")
    equal(client.error("textDocument/hover", client.at(path, {"line": 0, "character": 0}))["code"], INVALID_REQUEST, "a request after shutdown")
    client.notify("exit")
    equal(client.process.wait(LIMIT), 0, "exit after shutdown")
    client.kill()
    # With no shutdown first, the protocol says that's a 1.
    client = Client()
    client.notify("exit")
    equal(client.process.wait(LIMIT), 1, "exit with no shutdown")
    client.kill()


def case_stdin_closing():
    path = fresh("stdin") + "/a.slop"
    client = Client()
    client.open(path, "fn main() {\n}\n")
    client.diagnostics(path, 1)
    client.process.stdin.close()
    equal(client.process.wait(LIMIT), 1, "stdin closing, with no shutdown")
    client.kill()
    # And with something running, which has to go too.
    fifo_dir = fresh("stdin_fifo")
    hung = fifo_package(fifo_dir)
    client = Client()
    client.open(hung, "fn main() {\n}\n")
    forks = wait_until(client.forks, "a check that hangs")
    client.process.stdin.close()
    client.process.wait(LIMIT)
    all_gone(forks)
    client.kill()


def fifo_package(directory):
    """A package whose check never ends, because one of its files is a pipe nobody writes to. Opening that waits for ever."""
    write(directory + "/sloppy.scoop", 'source: "."\n')
    write(directory + "/a.slop", "fn main() {\n}\n")
    os.mkfifo(directory + "/b.slop")
    return directory + "/a.slop"


def case_diagnostics():
    path = fresh("diagnostics") + "/a.slop"
    text = 'fn main() {\n  let total = 1\n  print("${totl}")\n}\n'
    client = Client()
    client.open(path, text)
    found = client.diagnostics(path, 1)
    equal(len(found), 1, "one error")
    d = found[0]
    equal(text_in(text, d["range"]), "totl", "where it is")
    equal(d["severity"], 1, "that it's an error")
    equal(d["source"], "sloppy", "where it's from")
    equal(d["code"], "unknown-name", "the code")
    expect("nothing called `totl`" in d["message"], f"what it says: {d['message']}")
    expect("\nhelp: " in d["message"] and "total" in d["message"], f"the help line: {d['message']}")
    # The same text says the same thing each time, or the squiggle's message would flicker. These two are equally close, and they come out of a map.
    tie_path = write(os.path.dirname(path) + "/tie.slop", "type Point = { x: int }\ntype Pong = { y: int }\n\nfn f(p: Pont) {\n}\n\nfn main() {\n}\n")
    client.open(tie_path)
    for _ in range(8):
        seen = len(client.published(tie_path))
        if seen:
            client.notify("textDocument/didSave", {"textDocument": {"uri": uri(tie_path)}})
        tied = client.diagnostics(tie_path, 1, seen)
        expect("`Point`" in tied[0]["message"], f"which of two equally close names: {tied}")
    # Fixing it takes the error away.
    seen = len(client.published(path))
    client.change(path, 2, text.replace("totl", "total"))
    equal(client.diagnostics(path, 2, seen), [], "once it's fixed")
    # A burst of edits gets a check of the last, and hardly any in between, however busy this machine is. It can only be later than the wait, and never sooner.
    seen = len(client.published(path))
    started = time.monotonic()
    for version in range(3, 40):
        client.change(path, version, text.replace("totl", f"totl{version}"))
    found = client.diagnostics(path, 39, seen)
    expect(time.monotonic() - started >= 0.15, "a check that didn't wait")
    expect("totl39" in found[0]["message"], "the last edit is what's checked")
    expect(len(client.published(path)) - seen <= 5, "how many checks a burst of edits gets")
    # Saving, or a file changing by itself, checks again without an edit. What's on disk has changed, and so might what's seen through an import.
    seen = len(client.published(path))
    client.notify("textDocument/didSave", {"textDocument": {"uri": uri(path)}})
    client.diagnostics(path, 39, seen)
    seen = len(client.published(path))
    client.notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": uri(path + "other"), "type": 1}]})
    client.diagnostics(path, 39, seen)
    # Closing takes them away.
    seen = len(client.published(path))
    client.notify("textDocument/didClose", {"textDocument": {"uri": uri(path)}})
    equal(client.diagnostics(path, None, seen), [], "once it's closed")
    equal(client.stop(), 0, "the exit code")


SQL_TEXT = """import std/sql { Db }

schema sqlite {
  create table people (id integer primary key, name text not null);
}

fn find(db: Db, wanted: string) {
  return try db.sql {
    select 'æøå🎉' as label, name from people where name = ${wantedd}
  }
}

fn main() {
}
"""


# Mistakes after what's wider in bytes than in characters, and wider in UTF-16 than in characters, in code, in strings and in SQL.
NON_ASCII = {
    "in code": ('fn main() {\n  let é = 1; let 𐌰 = é; print("${𐌰}"); nope1\n}\n', "nope1"),
    "in a string": ('fn main() {\n  print("æøå 🎉🎉 ${nope2}")\n}\n', "nope2"),
    "in a multi-line string": ('fn main() {\n  print("""\n    æ🎉 ${nope3}\n    """)\n}\n', "nope3"),
    "in a string in a string": ('fn main() {\n  print("🎉 ${"🎉🎉 ${nope5}"}")\n}\n', "nope5"),
    "in SQL": (SQL_TEXT, "wantedd"),
    "in what SQL means": (SQL_TEXT.replace("${wantedd}", "name").replace("name from", "nosuch from"), "nosuch"),
    "in a string in SQL": (SQL_TEXT.replace("${wantedd}", '${"🎉 ${nope7}"}'), "nope7"),
    "after a tab": ('fn main() {\n\tprint("\t🎉"); nope6\n}\n', "nope6"),
}


def case_non_ascii_diagnostics():
    client = Client()
    directory = fresh("non_ascii")
    for i, (name, (text, wrong)) in enumerate(NON_ASCII.items()):
        path = f"{directory}/case{i}.slop"
        client.open(path, text)
        found = client.diagnostics(path, 1)
        ranges = [d["range"] for d in found if wrong in d["message"]]
        expect(ranges, f"{name}: nothing about {wrong}: {found}")
        equal(ranges[0]["start"], position(text, wrong), f"where it starts {name}")
        equal(text_in(text, ranges[0]), wrong, f"what it covers {name}")
    equal(client.stop(), 0, "the exit code")


def case_columns_from_check():
    # `check --machine` says characters, whatever the column of what's inside a string or SQL.
    directory = fresh("columns")
    for i, (name, (text, wrong)) in enumerate(NON_ASCII.items()):
        path = write(f"{directory}/case{i}.slop", text)
        done = subprocess.run([SLOPPY, "check", "--machine", path], capture_output=True, cwd=WORK, timeout=LIMIT)
        rows = [row for row in (line.split("\t") for line in done.stdout.decode().splitlines()) if wrong in row[5]]
        expect(rows, f"{name}: check says nothing about {wrong}")
        before = text[: text.index(wrong)]
        equal((int(rows[0][2]), int(rows[0][3])), (before.count("\n") + 1, len(before) - before.rfind("\n")), f"check's line and column {name}")
        equal(int(rows[0][4]), len(wrong), f"check's length {name}")


def case_non_ascii_questions():
    text = '// Says hello with æø🎉.\nfn hilsen(navn: string): string {\n  return "🎉${navn}"\n}\n\nfn main() {\n  let 𐌰 = "é"; let å = hilsen(𐌰); print(å)\n}\n'
    path = fresh("questions") + "/a.slop"
    client = Client()
    client.open(path, text)
    equal(client.diagnostics(path, 1), [], "it has no mistakes")
    # From a position that comes after wide characters on its line, to what's there.
    where = position(text, "å)")
    locations = client.result("textDocument/definition", client.at(path, where))
    equal(locations[0]["uri"], uri(path), "definition's file")
    equal(locations[0]["range"]["start"], position(text, "å ="), "definition across wide characters")
    equal(text_in(text, locations[0]["range"]), "å", "what's defined")
    # Inside a string, after an emoji.
    locations = client.result("textDocument/definition", client.at(path, position(text, "navn}")))
    equal(locations[0]["range"]["start"], position(text, "navn:"), "definition from inside a string")
    references = client.result("textDocument/references", {**client.at(path, position(text, "𐌰 =")), "context": {"includeDeclaration": True}})
    equal(sorted(text_in(text, r["range"]) for r in references), ["𐌰", "𐌰"], "references to a name outside the BMP")
    hover = client.result("textDocument/hover", client.at(path, where))
    expect("å: string" in hover["contents"]["value"], f"hover across wide characters: {hover}")
    edit = client.result("textDocument/rename", {**client.at(path, where), "newName": "þ"})
    equal(sorted(text_in(text, e["range"]) for e in edit["changes"][uri(path)]), ["å", "å"], "what a rename covers")
    prepared = client.result("textDocument/prepareRename", client.at(path, where))
    equal(prepared["placeholder"], "å", "what a rename offers")
    equal(text_in(text, prepared["range"]), "å", "prepareRename's range")
    # In the middle of a surrogate pair, which is the start of that character.
    inside = position(text, "𐌰 =")
    inside["character"] += 1
    hover = client.result("textDocument/hover", client.at(path, inside))
    expect("𐌰: string" in hover["contents"]["value"], f"hover in the middle of a surrogate pair: {hover}")
    equal(client.stop(), 0, "the exit code")


def case_only_utf16_is_offered():
    # Whatever a client would rather have, it's told nothing else, which means UTF-16.
    client = Client(initialize=False)
    reply = client.call("initialize", {"capabilities": {"general": {"positionEncodings": ["utf-8", "utf-32"]}}})
    expect("positionEncoding" not in reply["result"]["capabilities"], f"what it says: {reply}")
    equal(client.stop(), 0, "the exit code")


def case_incremental_sync():
    path = fresh("incremental") + "/a.slop"
    client = Client()
    text = 'fn main() {\n  print("🎉🎉 æ ${wrong}")\n}\n'
    client.open(path, text)
    client.diagnostics(path, 1)
    # A replacement after wide characters, and what that does to the rest.
    start = position(text, "wrong")
    end = position(text, "}\")")
    seen = len(client.published(path))
    client.edit(path, 2, {"range": {"start": start, "end": end}, "text": "stillwrong"})
    text = text.replace("wrong", "stillwrong")
    found = client.diagnostics(path, 2, seen)
    equal(text_in(text, found[0]["range"]), "stillwrong", "after one edit")
    # Several at once, each on what the one before left: the first goes over a line break and the second is an insertion.
    a_start = position(text, "fn main() {\n", into=len("fn main() {"))
    a_end = position(text, "  print")
    seen = len(client.published(path))
    client.edit(path, 3, {"range": {"start": a_start, "end": a_end}, "text": " "}, {"range": {"start": {"line": 1, "character": 0}, "end": {"line": 1, "character": 0}}, "text": "\n\n"})
    found = client.diagnostics(path, 3, seen)
    equal(found[0]["range"]["start"]["line"], 0, "lines joined")
    # A full replacement, in a client that mixes them.
    seen = len(client.published(path))
    client.change(path, 4, "fn main() {\n}\n")
    equal(client.diagnostics(path, 4, seen), [], "a replacement of all of it")
    # Past the end of the line and the end of the file are their ends, as the protocol says.
    seen = len(client.published(path))
    client.edit(path, 5, {"range": {"start": {"line": 0, "character": 1000}, "end": {"line": 0, "character": 1000}}, "text": " // comment"}, {"range": {"start": {"line": 1000, "character": 0}, "end": {"line": 1000, "character": 0}}, "text": "pub fn other() {\n}\n"})
    equal(client.diagnostics(path, 5, seen), [], "edits past the ends")
    symbols = client.result("textDocument/documentSymbol", {"textDocument": {"uri": uri(path)}})
    equal([s["name"] for s in symbols], ["main", "other"], "what the edits past the end made")
    equal(client.stop(), 0, "the exit code")


def case_line_endings():
    # Sloppy counts lines by `\n`, and an editor by that, `\r\n` and `\r`.
    path = fresh("line_endings") + "/a.slop"
    text = 'fn main() {\r\n  let é = 1\r\n  print("${é}")\r\n  nope\r\n}\r\n'
    client = Client()
    client.open(path, text)
    found = client.diagnostics(path, 1)
    equal(found[0]["range"], {"start": {"line": 3, "character": 2}, "end": {"line": 3, "character": 6}}, "with CRLF")
    locations = client.result("textDocument/definition", client.at(path, {"line": 2, "character": 11}))
    equal(locations[0]["range"], {"start": {"line": 1, "character": 6}, "end": {"line": 1, "character": 7}}, "definition with CRLF")
    seen = len(client.published(path))
    client.change(path, 2, 'fn main() {\r  nope\r}\r')
    found = client.diagnostics(path, 2, seen)
    equal(found[0]["range"], {"start": {"line": 1, "character": 2}, "end": {"line": 1, "character": 6}}, "with `\\r` alone, as the protocol counts it")
    equal(client.stop(), 0, "the exit code")


PROJECT_MAIN = """import shapes { area }
import std/time

// The answer.
pub fn answer(): int {
  return area(shapes.Square { side: 2 })
}

fn main() {
  let é = answer()
  print("${é}")
  print(time.PlainDate.of(2026, 1, 2).expect("a date").toString())
}
"""
PROJECT_SHAPES = """// A shape with sides.
pub type Square = { side: int }

// How much room it takes.
pub fn area(square: Square): int {
  return square.side * square.side
}
"""


def project(name):
    directory = fresh(name)
    write(directory + "/sloppy.scoop", 'source: "."\n')
    main = write(directory + "/main.slop", PROJECT_MAIN)
    shapes = write(directory + "/shapes/shapes.slop", PROJECT_SHAPES)
    return main, shapes


def case_definition():
    main, shapes = project("definition")
    client = Client()
    client.open(main)
    equal(client.diagnostics(main, 1), [], "it has no mistakes")
    # In the same file.
    location = client.result("textDocument/definition", client.at(main, position(PROJECT_MAIN, "answer()\n  print")))[0]
    equal(location["uri"], uri(main), "the file")
    equal(text_in(PROJECT_MAIN, location["range"]), "answer", "the name")
    equal(location["range"]["start"], position(PROJECT_MAIN, "answer(): int"), "where")
    # In another that isn't open.
    location = client.result("textDocument/definition", client.at(main, position(PROJECT_MAIN, "area(shapes")))[0]
    equal(location["uri"], uri(shapes), "another package's file")
    equal(text_in(PROJECT_SHAPES, location["range"]), "area", "the name in it")
    # Into a library, which is a read-only copy.
    location = client.result("textDocument/definition", client.at(main, position(PROJECT_MAIN, "PlainDate")))[0]
    expect(location["uri"].endswith("/time.slop") and "/sloppy/source-" in location["uri"], f"a library's copy: {location['uri']}")
    copy = location["uri"][len("file://") :]
    with open(copy) as f:
        library = f.read()
    equal(text_in(library, location["range"]), "PlainDate", "what's in the copy")
    expect(os.stat(copy).st_mode & 0o222 == 0, "the copy can't be written")
    # Further into it, as an editor does once it's opened that file, which says nothing of its own.
    client.open(copy)
    equal(client.diagnostics(copy, 1), [], "a library's copy")
    where = position(library, "fn PlainDate.", into=3)
    again = client.result("textDocument/definition", client.at(copy, where))
    expect(again and again[0]["uri"] == location["uri"], f"from inside the copy: {again}")
    equal(text_in(library, again[0]["range"]), "PlainDate", "what's found from inside the copy")
    # The prelude's, for a builtin.
    location = client.result("textDocument/definition", client.at(main, position(PROJECT_MAIN, "print(\"")))[0]
    expect(location["uri"].endswith("/prelude.slop"), f"print's definition: {location}")
    # Nothing there is no answer, and not an error.
    equal(client.result("textDocument/definition", client.at(main, {"line": 3, "character": 3})), None, "in a comment")
    equal(client.result("textDocument/definition", client.at(main, {"line": 5000, "character": 0})), None, "past the end")
    # Where C has it, as well as the declaration.
    directory = fresh("definition_c")
    source = write(directory + "/a.slop", 'link "a.c"\n\nextern {\n  fn plus(a: int, b: int): int\n}\n\nfn main() {\n  print("${plus(1, 2)}")\n}\n')
    c_file = write(directory + "/a.c", "long plus(long a, long b) { return a + b; }\n")
    client.open(source)
    text = open(source).read()
    locations = client.result("textDocument/definition", client.at(source, position(text, "plus(1")))
    equal([l["uri"] for l in locations], [uri(source), uri(c_file)], "an extern's two places")
    equal(text_in(open(c_file).read(), locations[1]["range"]), "plus", "the name in C")
    equal(client.stop(), 0, "the exit code")


def case_references():
    main, shapes = project("references")
    client = Client()
    client.open(main)
    client.diagnostics(main, 1)
    params = client.at(shapes, position(PROJECT_SHAPES, "area"))
    found = client.result("textDocument/references", {**params, "context": {"includeDeclaration": True}})
    equal(sorted(l["uri"] for l in found), sorted([uri(main), uri(main), uri(shapes)]), "across the project, with the import and the declaration")
    found = client.result("textDocument/references", {**params, "context": {"includeDeclaration": False}})
    equal(sorted(l["uri"] for l in found), [uri(main), uri(main)], "without the declaration")
    for l in found:
        equal(text_in(PROJECT_MAIN, l["range"]), "area", "the name")
    # What's unsaved counts.
    edited = PROJECT_MAIN.replace('print("${é}")', 'print("${é}", area(shapes.Square { side: 1 }))')
    client.change(main, 2, edited)
    found = client.result("textDocument/references", {**params, "context": {"includeDeclaration": False}})
    equal(len(found), 3, "with an unsaved use")
    equal(client.result("textDocument/references", {**client.at(main, {"line": 3, "character": 3}), "context": {"includeDeclaration": True}}), [], "nothing here")
    equal(client.stop(), 0, "the exit code")


def case_hover():
    main, shapes = project("hover")
    client = Client()
    client.open(main)
    client.diagnostics(main, 1)
    hover = client.result("textDocument/hover", client.at(main, position(PROJECT_MAIN, "answer()\n  print")))
    equal(hover["contents"]["kind"], "markdown", "the kind")
    value = hover["contents"]["value"]
    expect(value.startswith("```sloppy\nfn answer(): int\n```"), f"the signature: {value}")
    expect("The answer." in value, f"the comment: {value}")
    hover = client.result("textDocument/hover", client.at(main, position(PROJECT_MAIN, "é =")))
    expect("é: int" in hover["contents"]["value"], f"an inferred local: {hover}")
    equal(client.result("textDocument/hover", client.at(main, {"line": 3, "character": 3})), None, "a comment")
    equal(client.stop(), 0, "the exit code")


def case_completion():
    main, shapes = project("completion")
    client = Client()
    client.open(main)
    client.diagnostics(main, 1)

    def typed(needle, written, version):
        # What's typed is only in the editor, after `needle`, and that's where the question is asked.
        at = PROJECT_MAIN.index(needle) + len(needle)
        text = PROJECT_MAIN[:at] + written + PROJECT_MAIN[at:]
        client.change(main, version, text)
        return client.result("textDocument/completion", client.at(main, position_at(text, at + len(written))))

    items = typed('print("${é}")\n', "  let square = shapes.Square { side: 2 }\n  let n = square.", 2)
    equal([item["label"] for item in items], ["side"], "a value's fields, in a line that isn't finished")
    equal(items[0]["detail"], "int", "a field's type")
    equal(items[0]["kind"], 5, "a field's kind")
    items = typed('print("${é}")\n', "  let n = shapes.a", 3)
    equal([item["label"] for item in items], ["area"], "what a package shows, by how it starts")
    equal(items[0]["detail"], "fn area(square: Square): int", "a function's signature")
    equal(items[0]["documentation"], "How much room it takes.", "a function's comment")
    items = typed('print("${é}")\n', "  ans", 4)
    equal([item["label"] for item in items], ["answer"], "a name in scope")
    items = typed('print("${é}")\n', "  ", 5)
    labels = [item["label"] for item in items]
    expect("é" in labels and "answer" in labels and "shapes" in labels and "return" in labels, f"everything in scope, with nothing typed: {labels[:20]}")
    expect(labels.index("é") < labels.index("answer") < labels.index("print"), f"the nearest first: {labels[:20]}")
    equal([item["sortText"] for item in items], sorted(item["sortText"] for item in items), "the order is said, for an editor that sorts")
    equal(typed("// ", "shapes.", 6), [], "a comment")
    equal(client.stop(), 0, "the exit code")


def case_lint():
    path = fresh("lint") + "/a.slop"
    text = "import std/time\n\nfn main() {\n  var ok = true\n  if ok == false { print(\"🎉\") }\n}\n"
    client = Client()
    client.open(path, text)
    found = client.diagnostics(path, 1)
    equal([(d["code"], d["severity"]) for d in found], [("unused-import", 2), ("var-never-changed", 2), ("bool-compare", 2)], "what `sloppy lint` says, as warnings")
    expect(found[0]["message"].endswith("\nhelp: Take the import out."), f"with its help: {found[0]}")
    # Each that has one answer is a quick fix.
    where = position(text, "ok == false")
    actions = client.result("textDocument/codeAction", {"textDocument": {"uri": uri(path)}, "range": {"start": where, "end": where}, "context": {"diagnostics": found}})
    equal(len(actions), 1, "what's offered")
    edit = actions[0]["edit"]["changes"][uri(path)][0]
    equal((text_in(text, edit["range"]), edit["newText"]), ("ok == false", "!ok"), "what it changes")
    # With something wrong, that's all that's said, as nothing's unused in a line that isn't finished.
    seen = len(client.published(path))
    broken = text.replace("print(", "print(nope, ")
    client.change(path, 2, broken)
    found = client.diagnostics(path, 2, seen)
    equal([d["severity"] for d in found], [1] * len(found), f"only errors: {found}")
    expect(found, "and there is one")
    seen = len(client.published(path))
    client.change(path, 3, "fn main() {\n  print(\"fine\")\n}\n")
    equal(client.diagnostics(path, 3, seen), [], "and nothing once it's put right")
    equal(client.stop(), 0, "the exit code")


def case_not_built_yet():
    # What `build` can't make yet is a warning, as `check` says it, where the program asks for it: more words of arguments than strict
    # lowering takes, for now.
    path = fresh("not_built_yet") + "/a.slop"
    params = ", ".join(f"a{i}: int" for i in range(33))
    args = ", ".join(str(i) for i in range(33))
    text = f"fn sum({params}): int {{\n  return a0 + a32\n}}\n\nfn main() {{\n  print(\"${{sum({args})}}\")\n}}\n"
    client = Client()
    client.open(path, text)
    found = [d for d in client.diagnostics(path, 1) if d.get("code") == "not-built-yet"]
    equal([(d["severity"], d["range"]["start"]["line"]) for d in found], [(2, 0), (2, 5)], f"two warnings, at `sum` and at the call in `main`: {found}")
    expect(found[1]["message"].startswith("`build` can't make `main` yet: it stops at this call to `sum`\nhelp: "), f"what it says: {found[1]}")
    equal(client.stop(), 0, "the exit code")


def case_symbols():
    path = fresh("symbols") + "/a.slop"
    text = """// Things.
type Shape =
  | Circle { radius: float }
  | Dot

type Point = { x: int, 𐌰: int }

interface Named {
  fn name(self): string
}

fn Point.sum(self): int {
  return self.x + self.𐌰
}

let LIMIT = 3

fn main() {
}

test "something" {
}
"""
    client = Client()
    client.open(path, text)
    found = client.result("textDocument/documentSymbol", {"textDocument": {"uri": uri(path)}})
    names = [s["name"] for s in found]
    equal(names, ["Shape", "Point", "Named", "Point.sum", "LIMIT", "main", "something"], "what's at the top")
    shape, point = found[0], found[1]
    equal([c["name"] for c in shape["children"]], ["Circle", "Dot"], "variants")
    equal([c["name"] for c in shape["children"][0]["children"]], ["radius"], "a variant's field")
    equal(point["children"][1]["name"], "𐌰", "a field named outside the BMP")
    equal(text_in(text, point["children"][1]["selectionRange"]), "𐌰", "where that field is")

    def inside(inner, outer):
        as_tuple = lambda p: (p["line"], p["character"])
        return as_tuple(outer["start"]) <= as_tuple(inner["start"]) and as_tuple(inner["end"]) <= as_tuple(outer["end"])

    def walk(symbol):
        expect(inside(symbol["selectionRange"], symbol["range"]), f"{symbol['name']}'s name is within it")
        for child in symbol["children"]:
            expect(inside(child["range"], symbol["range"]), f"{child['name']} is within {symbol['name']}")
            walk(child)

    for symbol in found:
        walk(symbol)
    expect(found[1]["kind"] == 5 and found[2]["kind"] == 11 and found[3]["kind"] == 6 and found[5]["kind"] == 12, f"the kinds: {[s['kind'] for s in found]}")
    equal(client.stop(), 0, "the exit code")


def case_rename():
    main, shapes = project("rename")
    client = Client()
    client.open(main)
    client.diagnostics(main, 1)
    at_area = client.at(main, position(PROJECT_MAIN, "area(shapes"))
    prepared = client.result("textDocument/prepareRename", at_area)
    equal(prepared["placeholder"], "area", "what's offered")
    equal(text_in(PROJECT_MAIN, prepared["range"]), "area", "the range offered")
    edit = client.result("textDocument/rename", {**at_area, "newName": "surface"})["changes"]
    equal(sorted(edit), sorted([uri(main), uri(shapes)]), "the files it changes")
    equal(sorted(text_in(PROJECT_MAIN, e["range"]) for e in edit[uri(main)]), ["area", "area"], "the edits here")
    equal(edit[uri(shapes)][0]["newText"], "surface", "the new text")
    equal(text_in(PROJECT_SHAPES, edit[uri(shapes)][0]["range"]), "area", "the edit there")
    # Nothing's been written: that's for the editor.
    equal(open(main).read(), PROJECT_MAIN, "the file")

    # Every kind of refusal is passed on, with the reason.
    directory = fresh("refusals")
    write(directory + "/sloppy.scoop", 'source: "."\n')
    text = """import shapes
type Wire: Marshal = { value: int }

extern {
  fn abs(x: int): int
}

fn clash(): int {
  return 1
}

fn other(): int {
  return clash()
}

fn main() {
  let name = 1
  print("${name}")
  print("${other()}")
  print("${abs(1)}")
  let w = Wire { value: 1 }
  print("${w.value}")
  print("hello".upper())
}
"""
    source = write(directory + "/main.slop", text)
    write(directory + "/shapes/shapes.slop", "pub fn s(): int {\n  return 1\n}\n")
    client.open(source)
    client.diagnostics(source, 1)

    def refused(needle, into, message, method="textDocument/rename", extra={"newName": "fine"}):
        error = client.error(method, {**client.at(source, position(text, needle, into=into)), **extra})
        equal(error["code"], REQUEST_FAILED, f"how {needle} is refused")
        expect(message in error["message"], f"the reason for {needle}: {error['message']}")

    # From what could be known with no new name, so at the start of it.
    prepare = {"method": "textDocument/prepareRename", "extra": {}}
    for kwargs in (prepare, {}):
        refused("upper", 0, "belongs to the compiler's own libraries", **kwargs)
        refused("main()", 0, "a name the language looks for", **kwargs)
        refused("abs(1)", 0, "what C calls it", **kwargs)
        refused("value: int", 0, "`value` is part of what `Wire: Marshal`", **kwargs)
        refused("shapes\n", 0, "the name of a package", **kwargs)
    refused("import", 0, "no name here to rename", method="textDocument/prepareRename", extra={})
    # And from what it's being renamed to.
    refused("name = 1", 0, "is a keyword", extra={"newName": "while"})
    refused("name = 1", 0, "isn't a name", extra={"newName": "two words"})
    refused("name = 1", 0, "`_` is how to say", extra={"newName": "_"})
    refused("name = 1", 0, "with a capital", extra={"newName": "Name"})
    refused("clash()\n", 0, "part of the prelude", extra={"newName": "sl_json_new"})
    refused("name = 1", 0, "already called", extra={"newName": "name"})
    refused("clash()\n", 0, "this would cause an error", extra={"newName": "other"})
    # And what can't be known in code that doesn't check, which is the only thing about a mistake that stops one.
    broken = fresh("refusals_unsure") + "/a.slop"
    text = 'pub type Thing = { size: int }\n\nfn f(x: Nope): int {\n  return x.size\n}\n\nfn main() {\n  print("${f}")\n}\n'
    client.open(broken, text)
    client.diagnostics(broken, 1)
    error = client.error("textDocument/rename", {**client.at(broken, position(text, "size")), "newName": "extent"})
    expect("can't be sure" in error["message"] and "Fix what's wrong there" in error["message"], f"a word it couldn't work out: {error}")
    equal(client.stop(), 0, "the exit code")


def case_rename_in_a_list():
    # A name a view or a change lists is the record's field, so it's offered for renaming though the change is `Marshal`, and the view keeps its own.
    path = fresh("rename_in_a_list") + "/a.slop"
    text = "type User = { id: int, name: string }\n\ntype Card: Marshal = view User { id, name }\ntype Rename: Marshal = changes User { name }\n\nfn main() {\n  let patch = Rename { name: .Set(\"Bo\") }\n  print(Card.from(User { id: 1, name: \"Ada\" }).name)\n  print(\"${patch.name.isSet()}\")\n}\n"
    client = Client()
    client.open(path, text)
    equal(client.diagnostics(path, 1), [], "it has no mistakes")
    for needle in ("name }\ntype Rename", "name }\n\nfn", "patch.name"):
        into = len("patch.") if needle.startswith("patch") else 0
        prepared = client.result("textDocument/prepareRename", client.at(path, position(text, needle, into)))
        equal(prepared["placeholder"], "name", f"what's offered at {needle!r}")
        equal(text_in(text, prepared["range"]), "name", f"the range at {needle!r}")
    edit = client.result("textDocument/rename", {**client.at(path, position(text, "name }\n\nfn")), "newName": "fullName"})
    equal(sorted(e["newText"] for e in edit["changes"][uri(path)]), [" = fullName"] + ["fullName"] * 5, "what a rename from a change's list does")
    error = client.error("textDocument/prepareRename", client.at(path, position(text, "Card.from(User { id: 1, name: \"Ada\" }).name", len("Card.from(User { id: 1, name: \"Ada\" })."))))
    expect("`name` is part of what `Card: Marshal` reads and writes" in error["message"], f"a view's own field is the view's: {error}")
    equal(client.stop(), 0, "the exit code")


def case_formatting():
    path = fresh("formatting") + "/a.slop"
    messy = 'fn   main( ) {\nprint( "🎉é" );   let x=1\n  print("${x}")\n}\n'
    client = Client()
    client.open(path, messy)
    options = {"textDocument": {"uri": uri(path)}, "options": {"tabSize": 8, "insertSpaces": False}}
    edits = client.result("textDocument/formatting", options)
    equal(len(edits), 1, "one edit")
    equal(edits[0]["range"]["start"], {"line": 0, "character": 0}, "from the start")
    equal(edits[0]["range"]["end"], {"line": 4, "character": 0}, "to the end")
    done = subprocess.run([SLOPPY, "fmt", "-"], input=messy.encode(), capture_output=True, cwd=WORK, timeout=LIMIT).stdout.decode()
    equal(edits[0]["newText"], done, "what `sloppy fmt` says")
    # What's already in that style has nothing to do.
    client.change(path, 2, done)
    equal(client.result("textDocument/formatting", options), [], "already formatted")
    # A syntax error leaves it alone, and that's no error.
    client.change(path, 3, "fn main( {\n")
    equal(client.result("textDocument/formatting", options), None, "a syntax error")
    equal(client.stop(), 0, "the exit code")


def case_code_actions():
    path = fresh("actions") + "/a.slop"
    text = "fn main() {\n  print(\"🎉\") # a comment\n}\n"
    client = Client()
    client.open(path, text)
    found = client.diagnostics(path, 1)
    expect(found, "it has a mistake")
    where = position(text, "# a")
    actions = client.result("textDocument/codeAction", {"textDocument": {"uri": uri(path)}, "range": {"start": where, "end": where}, "context": {"diagnostics": found}})
    equal(len(actions), 1, "what's offered")
    action = actions[0]
    equal(action["kind"], "quickfix", "the kind")
    edit = action["edit"]["changes"][uri(path)][0]
    equal(text_in(text, edit["range"]), "#", "what it replaces")
    equal(edit["newText"], "//", "what with")
    expect(action["diagnostics"][0]["message"].startswith("this character"), f"what it fixes: {action}")
    # Applied, the error goes, as `sloppy fix` says.
    seen = len(client.published(path))
    client.edit(path, 2, {"range": edit["range"], "text": edit["newText"]})
    equal(client.diagnostics(path, 2, seen), [], "once it's applied")
    # Somewhere else there's nothing to offer.
    far = {"line": 0, "character": 0}
    client.change(path, 3, text)
    equal(client.result("textDocument/codeAction", {"textDocument": {"uri": uri(path)}, "range": {"start": far, "end": far}, "context": {"diagnostics": []}}), [], "away from the mistake")
    equal(client.stop(), 0, "the exit code")


def case_name_clash_action():
    # A name declared in two files of a package is renamed in the second, with what uses it there, and nothing else changes.
    directory = fresh("clash")
    write(directory + "/sloppy.scoop", 'source: "."\n')
    write(directory + "/grid.slop", "type Slot = { a: int }\n\nfn main() {\n  print(\"${Slot { a: 1 }.a} ${toolbarSize()}\")\n}\n")
    path = directory + "/toolbar.slop"
    text = "type Slot = { a: int }\n\nfn toolbarSize(): int {\n  return Slot { a: 2 }.a\n}\n"
    write(path, text)
    client = Client()
    client.open(path)
    found = client.diagnostics(path, 1)
    equal(len(found), 1, "the clash")
    equal(found[0]["code"], "name-clash", "its code")
    # Where the other one is, which is the one every use means.
    related = found[0].get("relatedInformation", [])
    equal([r["location"]["uri"] for r in related], [uri(directory + "/grid.slop")], f"where else it's declared: {related}")
    equal(text_in(open(directory + "/grid.slop").read(), related[0]["location"]["range"]), "Slot", "what's pointed at there")
    expect("first declared here" in related[0]["message"], f"what's said of it: {related}")
    where = position(text, "Slot")
    actions = client.result("textDocument/codeAction", {"textDocument": {"uri": uri(path)}, "range": {"start": where, "end": where}, "context": {"diagnostics": found}})
    equal(len(actions), 1, f"what's offered: {actions}")
    action = actions[0]
    equal(action["kind"], "quickfix", "the kind")
    equal(action["title"], "Rename to `ToolbarSlot` in toolbar.slop", "the title")
    changes = action["edit"]["changes"]
    equal(list(changes), [uri(path)], "the one file it changes")
    equal(sorted(text_in(text, e["range"]) for e in changes[uri(path)]), ["Slot", "Slot"], "the declaration and its use")
    equal({e["newText"] for e in changes[uri(path)]}, {"ToolbarSlot"}, "what with")
    equal(client.stop(), 0, "the exit code")


def case_broken_code():
    # Partial answers, and never an error: every question, wherever the text was cut.
    path = fresh("broken") + "/a.slop"
    client = Client()
    whole = PROJECT_SHAPES + 'fn main() {\n  let é = area(Square { side: 2 })\n  print("🎉 ${é}")\n}\n'
    version = 1
    client.open(path, "")
    step = max(len(whole) // 12, 1)
    for cut in range(0, len(whole), step):
        version += 1
        text = whole[:cut]
        client.change(path, version, text)
        at = position_at(text, max(cut - 2, 0))
        for method, extra in (
            ("textDocument/definition", {}),
            ("textDocument/hover", {}),
            ("textDocument/references", {"context": {"includeDeclaration": True}}),
            ("textDocument/prepareRename", {}),
        ):
            reply = client.call(method, {**client.at(path, at), **extra})
            if "error" in reply:
                expect(method == "textDocument/prepareRename" and reply["error"]["code"] == REQUEST_FAILED, f"{method} at {cut}: {reply['error']}")
        client.result("textDocument/documentSymbol", {"textDocument": {"uri": uri(path)}})
        client.call("textDocument/formatting", {"textDocument": {"uri": uri(path)}, "options": {}})
        client.diagnostics(path, version)
    # Half a declaration still has an answer about what's before it.
    text = PROJECT_SHAPES + "fn broken(: {\n"
    version += 1
    client.change(path, version, text)
    hover = client.result("textDocument/hover", client.at(path, position(text, "area")))
    expect("area" in hover["contents"]["value"], f"hover above a mistake: {hover}")
    equal(client.stop(), 0, "the exit code")


def case_cancellation():
    directory = fresh("cancel")
    hung = fifo_package(directory)
    client = Client()
    client.open(hung, "fn main() {\n}\n")
    wait_until(client.forks, "a check that hangs")
    id = client.request("textDocument/hover", client.at(hung, {"line": 0, "character": 3}))
    wait_until(lambda: len(client.forks()) >= 2, "a question that hangs")
    forks = client.forks()
    client.notify("$/cancelRequest", {"id": id})
    equal(client.reply_to(id)["error"]["code"], CANCELLED, "what it says when cancelled")
    wait_until(lambda: len(client.forks()) == len(forks) - 1, "the fork for it to go")
    # Cancelling what's finished or never was does nothing.
    client.notify("$/cancelRequest", {"id": id})
    client.notify("$/cancelRequest", {"id": 123456})
    client.notify("$/cancelRequest", {"id": "not a number"})
    client.notify("$/cancelRequest", {})
    # While four are stuck, what's waiting behind them can be cancelled too, and that's one way of finding it's still listening.
    ids = [client.request("textDocument/definition", client.at(hung, {"line": 0, "character": 3})) for _ in range(8)]
    wait_until(lambda: len(client.forks()) == 4, "as many forks as it's allowed")
    time.sleep(0.05)
    equal(len(client.forks()), 4, "how many forks there are")
    last = ids[-1]
    client.notify("$/cancelRequest", {"id": last})
    equal(client.reply_to(last, 5)["error"]["code"], CANCELLED, "something still waiting to start")
    # An edit stops all of them, and says so, without waiting for any.
    forks = client.forks()
    client.change(hung, 2, "fn main() {\n  nope\n}\n")
    for i in ids[:-1]:
        equal(client.reply_to(i, 5)["error"]["code"], CONTENT_MODIFIED, "what's stopped by an edit")
    all_gone(forks)
    # And it does what it's told next, because the file that hung has gone from the package.
    os.unlink(directory + "/b.slop")
    found = client.diagnostics(hung, 2)
    expect("nope" in found[0]["message"], "the check after that")
    equal(client.stop(), 0, "the exit code")


def case_superseded_check():
    # A check that's still going when the next edit comes is killed for it, and nothing it found is said.
    directory = fresh("superseded")
    hung = fifo_package(directory)
    client = Client()
    client.open(hung, "fn main() {\n  one\n}\n")
    first = wait_until(client.forks, "the first check")
    client.change(hung, 2, "fn main() {\n  two\n}\n")
    all_gone(first)
    # Another process: the first can still be listed, as one that's ended and that the server hasn't waited for yet.
    wait_until(lambda: [pid for pid in client.forks() if pid not in first], "the second check")
    os.unlink(directory + "/b.slop")
    client.change(hung, 3, "fn main() {\n  three\n}\n")
    found = client.diagnostics(hung, 3)
    expect("three" in found[0]["message"], "the last edit")
    time.sleep(0.3)
    versions = [p["version"] for p in client.published(hung)]
    equal(versions, [3], "what was published")
    equal(client.stop(), 0, "the exit code")


def case_crash():
    # A fork dying costs one answer, and everything else goes on.
    directory = fresh("crash")
    hung = fifo_package(directory)
    client = Client()
    client.open(hung, "fn main() {\n}\n")
    check = wait_until(client.forks, "a check")[0]
    os.kill(check, signal.SIGSEGV)
    client.wait(lambda: [n for n in client.notifications if n["method"] == "window/logMessage" and "stopped before it finished" in n["params"]["message"]], "a word about a check that crashed")
    id = client.request("textDocument/hover", client.at(hung, {"line": 0, "character": 3}))
    # Not the first fork there is: the check's pipe closes before its process has gone, so on a busy machine it can still be listed, and killing it again
    # would leave the question hanging on the pipe for ever.
    question = wait_until(lambda: [pid for pid in client.forks() if pid != check], "a question")[0]
    os.kill(question, signal.SIGKILL)
    reply = client.reply_to(id)
    equal(reply["error"]["code"], INTERNAL_ERROR, "the question that crashed")
    expect("stopped before it finished" in reply["error"]["message"], f"what it says: {reply['error']}")
    # The next edit gets a check, and it works.
    os.unlink(directory + "/b.slop")
    client.change(hung, 2, "fn main() {\n  nope\n}\n")
    expect(client.diagnostics(hung, 2), "the session goes on")
    hover = client.result("textDocument/hover", client.at(hung, {"line": 0, "character": 3}))
    expect("main" in hover["contents"]["value"], f"so do questions: {hover}")
    equal(client.stop(), 0, "the exit code")


def case_killed_outright():
    # What it started goes with it, however it ends.
    for how in (signal.SIGKILL, signal.SIGTERM, signal.SIGHUP):
        directory = fresh("killed")
        hung = fifo_package(directory)
        client = Client()
        client.open(hung, "fn main() {\n}\n")
        forks = wait_until(client.forks, "a check")
        client.process.send_signal(how)
        client.process.wait(LIMIT)
        all_gone(forks)
        client.kill()


def case_client_not_reading():
    # A client that's busy writing, and doesn't read until it's done, can't be blocked by a server that's busy writing to it.
    path = fresh("not_reading") + "/a.slop"
    text = "\n// " + "x" * 300000 + "\nfn main() {\n}\n"
    client = Client(initialize=False, read=False)
    ids = []

    def writing():
        client.send({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"capabilities": {}}})
        client.open(path, text)
        # Each answer is the whole file again, so that's megabytes one way, and the padding is more than a pipe holds the other.
        # The first few get answered while nothing's reading, and that fills the pipe the other way before the rest come. It can only make this easier to pass if it's slow.
        for i in range(100):
            ids.append(client.request("textDocument/formatting", {"textDocument": {"uri": uri(path)}, "options": {}, "padding": "x" * 2000}))
            if i == 9:
                time.sleep(0.5)

    writer = threading.Thread(target=writing, daemon=True)
    writer.start()
    writer.join(LIMIT)
    expect(not writer.is_alive(), "the server stopped reading while it couldn't write")
    client.reader.start()
    for id in ids:
        equal(len(client.reply_to(id)["result"][0]["newText"]), len(text) - 1, "what comes back")
    equal(client.stop(), 0, "the exit code")


def case_nobody_reading_the_answer():
    # Its stdout is closed by what's reading it, so what's written has nowhere to go. It goes, rather than going on.
    path = fresh("gone") + "/a.slop"
    process = subprocess.Popen([SLOPPY, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=WORK)
    process.stdout.close()
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "nothing/atAll"}).encode()
    process.stdin.write(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))
    process.stdin.flush()
    equal(process.wait(LIMIT), 1, "the exit code when nobody's listening")


def case_rule_wider_than_column():
    # A lint that needs the schema's catalog, which only a lint's check keeps: the editor's checks are lint's.
    path = fresh("rule_wider_than_column") + "/a.slop"
    text = (
        "import std/sql { Db, DbError }\n\nschema {\n  create table users (id bigint primary key, handle varchar(20) not null);\n}\n\n"
        "type Handle(string) where self.length <= 30\ncolumn users.handle: Handle\n\n"
        "fn add(db: Db, handle: Handle): Result<int, DbError> {\n  return db.sql { update users set handle = ${handle} }\n}\n\n"
        "fn main() {\n  let db = Db.connect(\"\").expect(\"connect\")\n  print(\"${add(db, Handle(\"ann\")).isOk()}\")\n}\n"
    )
    client = Client()
    client.open(path, text)
    found = client.diagnostics(path, 1)
    equal([(d["code"], d["severity"]) for d in found], [("rule-wider-than-column", 2)], "what `sloppy lint` says, as a warning")
    equal(found[0]["range"]["start"], position(text, "${handle}"), "where")
    equal([r["message"] for r in found[0].get("relatedInformation", [])], ["the rule", "bound to `Handle` here", "`users.handle` is made `varchar(20)` here"], "the places it's about")
    equal(client.stop(), 0, "the exit code")


def case_sql_hover_says_what_runs():
    # What a statement runs that the compiler can't read is in its type as every violation, and hover says why.
    path = fresh("sql_hover_says_what_runs") + "/a.slop"
    text = (
        "import std/sql { Db, DbError }\n\nschema {\n  create table logs (id int primary key);\n"
        "  create function logged() returns trigger language plpgsql as $$ begin execute 'select 1'; return new; end $$;\n"
        "  create trigger logged after insert on logs for each row execute function logged();\n}\n\n"
        "fn add(db: Db): Result<int, DbError> {\n  return db.sql { insert into logs (id) values (1) }.mapErr((e) => DbError { state: \"\", message: \"\" })\n}\n"
    )
    client = Client()
    client.open(path, text)
    hover = client.result("textDocument/hover", client.at(path, position(text, "insert into logs")))
    value = hover["contents"]["value"]
    expect("NotNullViolation" in value, f"its type: {hover}")
    expect("trigger `logged` on `logs` can break any constraint" in value, f"and why: {hover}")
    equal(client.stop(), 0, "the exit code")


def case_literal_tokens():
    directory = fresh("literal_tokens")
    write(directory + "/sloppy.scoop", 'source: "."\n')
    write(directory + "/a.slop", 'import std/html\nimport std/build\nfn other(): html.Html { return html.checked { <br> } }\n')
    path = directory + "/main.slop"
    client = Client(initialize=False)
    provider = client.result("initialize", {"capabilities": {}})["capabilities"]["semanticTokensProvider"]
    kinds = provider["legend"]["tokenTypes"]
    client.notify("initialized", {})

    def tokens(path, text):
        data = client.result("textDocument/semanticTokens/full", {"textDocument": {"uri": uri(path)}})["data"]
        line = col = 0
        found = []
        for i in range(0, len(data), 5):
            dl, dc, length, kind, modifiers = data[i:i + 5]
            line += dl
            col = dc if dl else col + dc
            value = text_in(text, {"start": {"line": line, "character": col}, "end": {"line": line, "character": col + length}})
            found.append((value, kinds[kind]))
        return found

    text = r'''import std/html
import std/build
fn main() {
  let who = "Sloppy"
  print(html.checked {
    🎉 <b title="${who}">${who}</b>
  }.html)
  print(html.checked("<\u{69}>${who}</i>").html)
}
'''
    client.open(path, text)
    expected = [("b", "type"), ("title", "property"), ("b", "type"), (r"\u{69}", "type"), ("i", "type")]
    equal(tokens(path, text), expected, "UTF-16, dedenting, holes, an escape and only this file")
    moved = "\n" + text.replace(r"\u{69}", "i")
    client.change(path, 2, moved)
    expected[3] = ("i", "type")
    equal(tokens(path, moved), expected, "the same answer maps to an unsaved spelling")
    client.change(path, 3, "fn main() {}\n")
    equal(tokens(path, "fn main() {}\n"), [], "clear old tokens")
    app = fresh("query_tokens")
    shutil.copytree(os.path.join(os.path.dirname(__file__), "../literals"), app, dirs_exist_ok=True)
    path = app + "/main.slop"
    text = client.open(path)
    equal(tokens(path, text), [("query", "keyword"), ("product", "property"), ("id", "parameter"),
                              ("title", "property"), ("name", "property"), ("price", "property"),
                              ("amount", "property"), ("currency", "property"), ("tags", "property")], "query selection")
    path = app + "/commands/main.slop"
    text = '''import sh
fn main() {
  let file = "notes"
  let _ = sh.run { git log -- 🎉${file}.txt }
}
'''
    client.open(path, text)
    equal(tokens(path, text), [("git", "keyword"), ("log", "string"), ("--", "parameter"),
                               ("🎉", "string"), (".txt", "string")], "command words stop at holes")
    bad = text.replace("🎉${file}.txt", "🎉${file} $HOME")
    client.change(path, 2, bad)
    equal([text_in(bad, d["range"]) for d in client.diagnostics(path, 2)], ["$HOME"], "command error after a hole")
    equal(client.stop(), 0, "the exit code")


def case_unsaved_files():
    main, shapes = project("unsaved")
    client = Client()
    # Never saved, so nothing's on disk, though it's part of where it says it is.
    new_file = os.path.join(os.path.dirname(main), "brand_new.slop")
    text = 'import shapes { area }\n\nfn main() {\n  print("${area(shapes.Square { side: 2 })}")\n  nope\n}\n'
    client.open(new_file, text)
    found = client.diagnostics(new_file, 1)
    equal([text_in(text, d["range"]) for d in found], ["nope"], "only what's wrong in it")
    location = client.result("textDocument/definition", client.at(new_file, position(text, "area(")))[0]
    equal(location["uri"], uri(shapes), "what's imported from it")
    # In a directory that isn't there either.
    nowhere = os.path.join(WORK, "unsaved", "no", "such", "dir", "a.slop")
    client.open(nowhere, "fn main() {\n  nope\n}\n")
    expect(client.diagnostics(nowhere, 1), "somewhere that doesn't exist")
    # What's open and unsaved is what another file sees: the type's taken away here, and the error is there.
    client.open(main)
    client.diagnostics(main, 1)
    client.open(shapes)
    client.diagnostics(shapes, 1)
    seen = len(client.published(main))
    client.change(shapes, 2, "pub type Square = { side: int }\n")
    client.notify("textDocument/didSave", {"textDocument": {"uri": uri(main)}})
    found = client.diagnostics(main, 1, seen)
    expect(found and "area" in found[0]["message"], f"what depends on an unsaved edit: {found}")
    # An untitled buffer has no path, so it has no answers, and that's not an error.
    untitled = "untitled:Untitled-1"
    client.notify("textDocument/didOpen", {"textDocument": {"uri": untitled, "languageId": "sloppy", "version": 1, "text": "nope"}})
    equal(client.result("textDocument/hover", {"textDocument": {"uri": untitled}, "position": {"line": 0, "character": 0}}), None, "a hover in an untitled buffer")
    client.notify("textDocument/didChange", {"textDocument": {"uri": untitled, "version": 2}, "contentChanges": [{"text": "x"}]})
    client.notify("textDocument/didClose", {"textDocument": {"uri": untitled}})
    # Nor can what's never been opened hold it up.
    client.notify("textDocument/didChange", {"textDocument": {"uri": uri("/never/opened.slop"), "version": 2}, "contentChanges": [{"text": "x"}]})
    client.notify("textDocument/didClose", {"textDocument": {"uri": uri("/never/opened.slop")}})
    client.call("textDocument/hover", client.at("/never/opened.slop", {"line": 0, "character": 0}))
    equal(client.stop(), 0, "the exit code")


def case_paths():
    # Spaces and what's not ASCII in a path, and `%` itself.
    directory = fresh("paths") + "/a b/æ🎉%20"
    path = write(directory + "/c d.slop", "fn main() {\n  nope\n}\n")
    client = Client()
    client.open(path)
    expect(client.diagnostics(path, 1), "a path with spaces and emoji")
    hover = client.result("textDocument/hover", client.at(path, {"line": 0, "character": 3}))
    expect("main" in hover["contents"]["value"], f"hover: {hover}")
    # Through a link, what's said comes back on the name the editor used.
    real = write(fresh("paths_real") + "/shape.slop", "fn main() {\n  nope\n}\n")
    link_dir = fresh("paths_link")
    link = link_dir + "/link.slop"
    os.symlink(real, link)
    client.open(link)
    expect(client.diagnostics(link, 1), "through a link")
    location = client.result("textDocument/definition", client.at(link, {"line": 0, "character": 3}))[0]
    equal(location["uri"], uri(link), "a definition through a link")
    equal(client.stop(), 0, "the exit code")


def case_directory_package():
    # Mistakes in the other files of a package are said for those files, and they go away when they're fixed.
    directory = fresh("package")
    write(directory + "/sloppy.scoop", 'source: "."\n')
    a = write(directory + "/a.slop", "fn main() {\n  print(helper())\n}\n")
    b = write(directory + "/b.slop", "// 🎉 here\nfn helper(): string {\n  return nope\n}\n")
    client = Client()
    text = client.open(a)
    found = client.diagnostics(b)
    equal(found[0]["range"], {"start": {"line": 2, "character": 9}, "end": {"line": 2, "character": 13}}, "in a file that isn't open")
    equal(client.diagnostics(a, 1), [], "in the one that is")
    # Fixed on disk, and noticed at the next check of what's open.
    seen = len(client.published(b))
    write(b, "fn helper(): string {\n  return \"fine\"\n}\n")
    client.notify("textDocument/didSave", {"textDocument": {"uri": uri(a)}})
    equal(client.diagnostics(b, None, seen), [], "once it's fixed")
    # Lines in the second file of a package count from its own start.
    write(b, "fn helper(): string {\n  return nope\n}\n")
    seen = len(client.published(b))
    client.notify("textDocument/didSave", {"textDocument": {"uri": uri(a)}})
    found = client.diagnostics(b, None, seen)
    equal(found[0]["range"]["start"]["line"], 1, "the line in the second file")
    # With it open as well, closing the first keeps what the second still knows.
    client.open(b)
    found = client.diagnostics(b, 1)
    expect(found, "open now")
    seen = len(client.published(b))
    client.notify("textDocument/didClose", {"textDocument": {"uri": uri(a)}})
    time.sleep(0.2)
    equal(client.published(b)[seen:], [], "closing another file")
    equal(client.stop(), 0, "the exit code")


def case_memory_stays_flat():
    # What each edit cost has to go back, since this runs for as long as the editor does.
    path = fresh("memory") + "/a.slop"
    text = "fn main() {\n}\n" + "// a line that's only there to take up room\n" * 2000
    client = Client()
    client.open(path, text)
    client.diagnostics(path, 1)

    def resident():
        with open(f"/proc/{client.process.pid}/status") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1])

    version = 1
    for _ in range(50):
        version += 1
        client.change(path, version, text + f"// {version}\n")
    client.diagnostics(path, version)
    before = resident()
    for _ in range(1500):
        version += 1
        client.change(path, version, text + f"// {version}\n")
    client.diagnostics(path, version)
    after = resident()
    expect(after - before < 20000, f"resident memory went from {before} KB to {after} KB")
    equal(client.stop(), 0, "the exit code")
    # Nor does anything wait around to be reaped.
    client = Client()
    client.open(path, text)
    client.diagnostics(path, 1)
    for _ in range(20):
        client.result("textDocument/documentSymbol", {"textDocument": {"uri": uri(path)}})
    # Waited on, as the last one can have only just ended: one that's never reaped is there for as long as this waits.
    wait_until(lambda: not [pid for pid in client.forks() if not alive(pid)], "the forks that have ended to be waited for")
    equal(client.stop(), 0, "the exit code")


def case_keystroke_time():
    # Only says how long, as a limit would only say how busy the machine is, except for one a person couldn't miss.
    path = fresh("keystroke") + "/big.slop"
    functions = []
    for i in range(4000):
        functions.append(f'fn work{i}(items: List<int>, name: string): string {{\n  let total = items.map((x) => x * {i}).filter((x) => x > 1).length\n  let label = "${{name}}: ${{total}}"\n  return label.upper()\n}}\n\n')
    text = "".join(functions) + 'fn main() {\n  print(work1([1, 2], "a"))\n}\n'
    client = Client()
    client.open(path, text)
    client.diagnostics(path, 1, limit=120)
    times = []
    for version in range(2, 12):
        seen = len(client.published(path))
        started = time.monotonic()
        client.edit(path, version, {"range": {"start": {"line": 1, "character": 0}, "end": {"line": 1, "character": 0}}, "text": " "})
        client.diagnostics(path, version, seen, limit=120)
        times.append(time.monotonic() - started)
    times.sort()
    median = times[len(times) // 2]
    print(f"note: from a keystroke to its diagnostics in a file of {text.count(chr(10))} lines: {median * 1000:.0f} ms, of which 150 is the debounce")
    expect(median < 15, f"a check on a keystroke took {median:.1f} s")
    equal(client.stop(), 0, "the exit code")


CASES = {name[len("case_") :]: value for name, value in list(globals().items()) if name.startswith("case_")}


def main():
    wanted = sys.argv[3:] or list(CASES)
    fail_fast = bool(os.environ.get("PROCESSES_FAIL_FAST"))
    failures = 0
    for name in wanted:
        before = set(children_of(os.getpid()))
        try:
            CASES[name]()
            print(f"ok lsp: {name}", flush=True)
        except Exception as e:
            failures += 1
            detail = str(e) if isinstance(e, Failed) else traceback.format_exc()
            print(f"FAILED lsp: {name}: {detail}", flush=True)
            for pid in set(children_of(os.getpid())) - before:
                for below in descendants(pid):
                    try:
                        os.kill(below, signal.SIGKILL)
                    except OSError:
                        pass
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
            if fail_fast:
                break
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
