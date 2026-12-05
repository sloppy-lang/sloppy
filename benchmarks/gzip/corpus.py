#!/usr/bin/env python3
"""Writes the files the gzip comparison reads, always the same bytes: corpus.py OUT_DIR SOURCES_DIR."""
import json, os, random, sys

out, sources = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
r = random.Random(20261109)

FIRST = "Ada Grace Linus Margaret Edsger Barbara Donald Radia Ken Dennis Tony Leslie Niklaus Alan John Frances Hedy Katherine Annie Joan".split()
LAST = "Lovelace Hopper Torvalds Hamilton Dijkstra Liskov Knuth Perlman Thompson Ritchie Hoare Lamport Wirth Turing Backus Allen Lamarr Johnson Easley Clarke".split()
STATUS = ["draft", "paid", "packed", "shipped", "delivered", "refunded", "cancelled"]
SKU = [f"{r.choice('ABCDEFGH')}{r.choice('KLMNPQRS')}-{r.randrange(1000, 9999)}" for _ in range(400)]
NOTES = [None, None, None, "leave at the door", "call first", "gift, no invoice", "fragile", "second attempt after a failed delivery on the previous route"]


def row(i):
    name = f"{r.choice(FIRST)} {r.choice(LAST)}"
    return {
        "id": 1000000 + i,
        "uuid": f"{r.getrandbits(32):08x}-{r.getrandbits(16):04x}-4{r.getrandbits(12):03x}-a{r.getrandbits(12):03x}-{r.getrandbits(48):012x}",
        "customer": {"name": name, "email": f"{name.replace(' ', '.').lower()}{r.randrange(100)}@example.com"},
        "status": r.choice(STATUS),
        "totalCents": r.randrange(100, 500000),
        "currency": r.choice(["NOK", "NOK", "NOK", "SEK", "EUR"]),
        "createdAt": f"2026-{r.randrange(1, 13):02d}-{r.randrange(1, 29):02d}T{r.randrange(24):02d}:{r.randrange(60):02d}:{r.randrange(60):02d}.{r.randrange(1000):03d}Z",
        "items": [{"sku": r.choice(SKU), "qty": r.randrange(1, 9), "priceCents": r.randrange(100, 50000)} for _ in range(r.randrange(1, 5))],
        "note": r.choice(NOTES),
    }


with open(f"{out}/rows.json", "w") as f:
    f.write("[")
    size, i = 0, 0
    while size < 28_000_000:
        text = json.dumps(row(i), separators=(",", ":"))
        f.write(("," if i else "") + text)
        size += len(text) + 1
        i += 1
    f.write("]")

with open(f"{out}/logs.txt", "w") as f:
    size = 0
    paths = ["/api/orders", "/api/orders/{}", "/api/customers/{}", "/healthz", "/static/app.{}.js", "/api/search?q={}"]
    while size < 20_000_000:
        line = f"2026-11-{r.randrange(1, 10):02d}T{r.randrange(24):02d}:{r.randrange(60):02d}:{r.randrange(60):02d}Z level={r.choice(['info', 'info', 'info', 'warn', 'error'])} req={r.getrandbits(64):016x} method={r.choice(['GET', 'GET', 'POST', 'PUT'])} path={r.choice(paths).format(r.randrange(100000))} status={r.choice([200, 200, 200, 201, 204, 404, 500])} ms={r.randrange(1, 900)}\n"
        f.write(line)
        size += len(line)

parts = []
for root, dirs, files in os.walk(sources):
    dirs.sort()
    for name in sorted(files):
        if name.endswith((".odin", ".slop", ".c", ".md")) and "clay" not in name and "nano" not in name:
            parts.append(open(os.path.join(root, name), "rb").read())
with open(f"{out}/code.txt", "wb") as f:
    f.write(b"".join(parts))

with open(f"{out}/noise.bin", "wb") as f:
    f.write(r.randbytes(8_000_000))
