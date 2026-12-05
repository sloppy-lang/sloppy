#!/usr/bin/env python3
# What an editor does with a debugger, without the editor: the Debug Adapter Protocol, spoken to `gdb -i dap` as editors/vscode/extension.js starts it, with what
# that sends it. It sets a breakpoint on a line of a source file, runs to it, and prints the stack, the locals and one level of what's in them, then steps once.
#
#     dap.py PROGRAM SOURCE LINE [TARGET]
#
# With a TARGET, which is what `target remote` takes, it attaches to a program under gdbserver in place of starting one.
import json
import os
import subprocess
import sys

program, source, line = sys.argv[1], os.path.abspath(sys.argv[2]), int(sys.argv[3])
target = sys.argv[4] if len(sys.argv) > 4 else None
gdb = subprocess.Popen(
    ["gdb", "-q", "-nx", "-i", "dap", "-iex", "set debuginfod enabled off", "-iex", "add-auto-load-safe-path " + program],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
sent = 0
events = []


def send(command, **arguments):
    global sent
    sent += 1
    body = json.dumps({"seq": sent, "type": "request", "command": command, "arguments": arguments}).encode()
    gdb.stdin.write(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))
    gdb.stdin.flush()
    return sent


def read():
    length = 0
    while True:
        header = gdb.stdout.readline()
        if not header:
            sys.exit("gdb closed the connection")
        if header.strip() == b"":
            break
        if header.lower().startswith(b"content-length:"):
            length = int(header.split(b":")[1])
    return json.loads(gdb.stdout.read(length))


def answer(seq):
    while True:
        message = read()
        if message["type"] == "event":
            events.append(message)
        elif message.get("request_seq") == seq:
            if not message.get("success"):
                sys.exit("%s failed: %s" % (message.get("command"), message.get("message")))
            return message.get("body") or {}


def request(command, **arguments):
    return answer(send(command, **arguments))


def event(name):
    while True:
        for i, message in enumerate(events):
            if message["event"] == name:
                return events.pop(i).get("body") or {}
        message = read()
        if message["type"] == "event":
            events.append(message)


request("initialize", clientID="sloppy-test", adapterID="sloppy", linesStartAt1=True, columnsStartAt1=True, pathFormat="path")
# As VS Code sends a configuration: with what's its own in it too, which the debugger has to let by.
if target:
    launch = send("attach", type="sloppy", request="attach", name="Attach", program=program, target=target)
else:
    launch = send("launch", type="sloppy", request="launch", name="Debug this file", program=program, source=source, args=[], cwd=os.getcwd())
event("initialized")
set = request("setBreakpoints", source={"path": source}, breakpoints=[{"line": line}])
print("breakpoint verified: %s" % set["breakpoints"][0].get("verified"))
request("configurationDone")
answer(launch)
if target:  # which leaves the program where gdbserver had it, stopped before its first instruction, and says so
    event("stopped")
    request("continue", threadId=request("threads")["threads"][0]["id"])
stopped = event("stopped")
print("stopped: %s" % stopped.get("reason"))
thread = stopped.get("threadId") or request("threads")["threads"][0]["id"]
frames = request("stackTrace", threadId=thread)["stackFrames"]
for frame in frames[:4]:
    print("frame: %s at %s:%s" % (frame["name"], os.path.basename((frame.get("source") or {}).get("path") or "?"), frame.get("line")))
for scope in request("scopes", frameId=frames[0]["id"])["scopes"]:
    if scope["name"] in ("Globals", "Registers"):  # which an editor leaves folded: the C's own data, and the machine's
        continue
    for variable in request("variables", variablesReference=scope["variablesReference"])["variables"]:
        print("%s: %s = %s" % (scope["name"], variable["name"], variable["value"]))
        if variable.get("variablesReference"):
            for child in request("variables", variablesReference=variable["variablesReference"])["variables"]:
                print("  %s.%s = %s" % (variable["name"], child["name"], child["value"]))
request("next", threadId=thread)
event("stopped")
top = request("stackTrace", threadId=thread)["stackFrames"][0]
print("after next: %s:%s" % (os.path.basename(top["source"]["path"]), top["line"]))
send("disconnect", terminateDebuggee=True)
try:
    gdb.wait(timeout=10)
except subprocess.TimeoutExpired:
    gdb.kill()
