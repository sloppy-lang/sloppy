"""Questions for tests/binary/cross.slop, and Python's answers to them.

    cross.py make COUNT SEED > questions    random questions, and the edges every time
    cross.py answer questions > answers     what Python says

`int(text, base)` reads numbers. It takes more than `toInt(radix:)` does: spaces around it, `_` between digits, a prefix that matches the base and digits that
aren't ASCII. Those are refused first, as `toInt` refuses them. `format` writes bases 2, 8 and 16, and a loop the rest. Floats go through `struct`.
"""
import math
import random
import re
import struct
import sys

MAX, MIN = 2**63 - 1, -(2**63)
DIGITS = "0123456789abcdefghijklmnopqrstuvwxyz"


def written(n, base):
    if base in (2, 8, 16):
        return format(n, {2: "b", 8: "o", 16: "x"}[base])
    sign = "-" if n < 0 else ""
    n = abs(n)
    out = ""
    while True:
        out = DIGITS[n % base] + out
        n //= base
        if n == 0:
            return sign + out


def read(text, base):
    if not re.fullmatch(r"[+-]?[0-9A-Za-z]+", text, flags=re.ASCII):
        return "none"
    if base in (2, 8, 16) and text.lstrip("+-")[:2].lower() == {2: "0b", 8: "0o", 16: "0x"}[base]:
        return "none"
    try:
        n = int(text, base)
    except ValueError:
        return "none"
    return str(n) if MIN <= n <= MAX else "none"


def signed(bits, width):
    return bits - (1 << width) if bits >= 1 << (width - 1) else bits


def make(count, seed):
    rng = random.Random(seed)
    out = []
    edges = [0, 1, -1, MAX, MIN, MAX - 1, MIN + 1, 2**32, -(2**32), 255, -255]
    for base in range(2, 37):
        for n in edges:
            out.append("show %d %d" % (base, n))
            out.append("parse %d %s" % (base, written(n, base)))
            out.append("parse %d %s" % (base, written(n, base).upper()))
        for n in (MAX + 1, MIN - 1, MAX * base, 2**64):
            out.append("parse %d %s" % (base, written(n, base)))
    for bits in (0, 1 << 31, 0x7F800000, 0xFF800000, 1, 0x7FFFFF, 0x800000, 0x7F7FFFFF, 0x80000001):
        out.append("f32 %d" % bits)
    for bits in (0, 1 << 63, 0x7FF0000000000000, 0xFFF0000000000000, 1, 0xFFFFFFFFFFFFF, 0x7FEFFFFFFFFFFFFF, 0x47EFFFFFF0000000, 0x47EFFFFFE8000000):
        out.append("narrow %d" % signed(bits, 64))
        out.append("f64 %d" % signed(bits, 64))
    for _ in range(count):
        kind = rng.randrange(5)
        base = rng.randrange(2, 37)
        if kind == 0:
            n = rng.choice([rng.randrange(MIN, MAX + 1), rng.randrange(-(10**6), 10**6)])
            out.append("show %d %d" % (base, n))
        elif kind == 1:
            # Mostly numbers that fit, some that don't, and some that aren't numbers in this base.
            n = rng.randrange(MIN * 2, MAX * 2)
            text = written(n, base)
            if rng.random() < 0.3:
                at = rng.randrange(len(text) + 1)
                text = text[:at] + rng.choice("0123456789abcdefghijklmnopqrstuvwxyzABCZ+-") + text[at:]
            out.append("parse %d %s" % (base, text))
        elif kind == 2:
            # A binary32 that isn't NaN, whose payload Python and C may carry over differently.
            while True:
                bits = rng.randrange(1 << 32)
                if (bits >> 23) & 0xFF != 0xFF or bits & 0x7FFFFF == 0:
                    break
            out.append("f32 %d" % bits)
        else:
            while True:
                bits = rng.randrange(1 << 64)
                if (bits >> 52) & 0x7FF != 0x7FF or bits & 0xFFFFFFFFFFFFF == 0:
                    break
            out.append("%s %d" % ("narrow" if kind == 3 else "f64", signed(bits, 64)))
    return out


def answer(line):
    kind, a, b = (line.split(" ") + [""])[:3]
    if kind == "parse":
        return read(b, int(a))
    if kind == "show":
        return written(int(b), int(a))
    if kind == "f32":
        raw = int(a).to_bytes(4, "big")
        (x,) = struct.unpack(">f", raw)
        return "%s %s %s" % (raw.hex(), raw[::-1].hex(), struct.pack(">d", x).hex())
    raw = (int(a) % (1 << 64)).to_bytes(8, "big")
    (x,) = struct.unpack(">d", raw)
    if kind == "f64":
        return "%s %s" % (raw.hex(), raw[::-1].hex())
    try:
        return struct.pack(">f", x).hex()
    except OverflowError:  # C rounds to an infinity, where Python refuses
        return struct.pack(">f", math.copysign(math.inf, x)).hex()


if __name__ == "__main__":
    if sys.argv[1] == "make":
        print("\n".join(make(int(sys.argv[2]), int(sys.argv[3]))))
    else:
        with open(sys.argv[2]) as f:
            print("\n".join(answer(l) for l in f.read().split("\n") if l))
