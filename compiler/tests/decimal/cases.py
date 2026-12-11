#!/usr/bin/env python3
# Writes tests/decimal/cases.txt: answers from Python's `decimal` module, with its context set out here, for decimal.slop's `cross-check` test to
# compare with. Run it again only to change the cases: `python3 -I tests/decimal/cases.py > tests/decimal/cases.txt`. The seed is fixed, so it
# gives the same file each time.
import decimal
import random
import struct
import sys
from decimal import Decimal

# Far more digits than any case has, so nothing here rounds but what's asked: a quotient of two numbers of up to 34 digits can't have a run
# of 400 zeros, so its rounding at 400 digits can't make or hide a tie.
CONTEXT = decimal.Context(prec=400, Emax=999999, Emin=-999999, traps=[decimal.InvalidOperation, decimal.DivisionByZero])

MODES = ["HalfExpand", "Floor", "Ceil", "Trunc", "Expand", "HalfCeil", "HalfFloor", "HalfTrunc", "HalfEven"]


def python_mode(mode, negative):
    # Temporal's names in Python's. HalfCeil and HalfFloor have none, and go by the sign: towards +infinity is away from zero for a positive number.
    return {
        "HalfExpand": decimal.ROUND_HALF_UP,
        "Floor": decimal.ROUND_FLOOR,
        "Ceil": decimal.ROUND_CEILING,
        "Trunc": decimal.ROUND_DOWN,
        "Expand": decimal.ROUND_UP,
        "HalfCeil": decimal.ROUND_HALF_DOWN if negative else decimal.ROUND_HALF_UP,
        "HalfFloor": decimal.ROUND_HALF_UP if negative else decimal.ROUND_HALF_DOWN,
        "HalfTrunc": decimal.ROUND_HALF_DOWN,
        "HalfEven": decimal.ROUND_HALF_EVEN,
    }[mode]


def held(written, value):
    # What `Decimal.parse` makes of `written`: refused if, written out without its exponent, it has more than 34 digits and more than `written` has
    # characters, counting places as digits.
    sign, digits, exponent = value.as_tuple()
    significant = len("".join(map(str, digits)).lstrip("0"))
    longest = max(significant, -exponent)
    return "ERR" if longest > 34 and longest > len(written) else text(value)


def text(d):
    # As `toString` writes it: the scale kept, no exponent, and no negative zero.
    s = format(d, "f")
    if d == 0 and s.startswith("-"):
        s = s[1:]
    return s


def fits(d):
    t = d.as_tuple()
    coefficient = int("".join(map(str, t.digits))) if t.digits else 0
    return coefficient < 10**34 and -t.exponent <= 16382 and t.exponent <= 0


def number(rng, most=34, scale_most=20):
    # A random number of up to `most` digits, more often short, sometimes ending in zeros, with up to `scale_most` places.
    n = rng.choice([1, 2, 3, 5, 8, 12, 18, 25, most, rng.randint(1, most)])
    n = min(n, most)
    coefficient = rng.randint(0, 10**n - 1)
    if rng.random() < 0.2:
        coefficient = coefficient // 1000 * 1000
    scale = rng.randint(0, scale_most)
    sign = "-" if rng.random() < 0.5 else ""
    return Decimal(f"{sign}{coefficient}").scaleb(-scale, CONTEXT)


def tie(rng):
    # One that's exactly half way, or one off it in the last place, at a scale a `round` will cut to.
    keep = rng.randint(0, 6)
    whole = rng.randint(0, 10**rng.randint(1, 10))
    extra = rng.randint(1, 5)
    base = Decimal(whole).scaleb(-keep, CONTEXT)
    half = Decimal(5).scaleb(-(keep + 1), CONTEXT)
    nudge = Decimal(rng.choice([-1, 0, 0, 1])).scaleb(-(keep + extra), CONTEXT)
    d = CONTEXT.add(CONTEXT.add(base, half), nudge)
    if rng.random() < 0.5:
        d = -d
    return d.quantize(Decimal(1).scaleb(-(keep + extra), CONTEXT), context=CONTEXT), keep


def quantized(d, scale, mode):
    return d.quantize(Decimal(1).scaleb(-scale, CONTEXT), rounding=python_mode(mode, d < 0), context=CONTEXT)


def main():
    rng = random.Random(20261124)
    out = []

    for _ in range(900):
        if rng.random() < 0.5:
            d, keep = tie(rng)
            scale = keep
        else:
            d = number(rng)
            scale = rng.randint(0, 24)
        mode = rng.choice(MODES)
        r = quantized(d, scale, mode)
        if fits(r):
            out.append(f"round|{text(d)}|{scale}|{mode}|{text(r)}")

    for _ in range(1100):
        a, b = number(rng), number(rng)
        if b == 0:
            continue
        scale = rng.randint(0, 20)
        mode = rng.choice(MODES)
        q = CONTEXT.divide(a, b)
        r = quantized(q, scale, mode)
        if fits(r):
            out.append(f"divide|{text(a)}|{text(b)}|{scale}|{mode}|{text(r)}")

    for _ in range(300):
        # Ties in division too: b of 2s and 5s, so the quotient ends.
        a = number(rng, 16, 8)
        b = Decimal(rng.choice([2, 4, 8, 16, 5, 25, 125, 20, 40, 80])).scaleb(-rng.randint(0, 3), CONTEXT)
        if rng.random() < 0.5:
            b = -b
        q = CONTEXT.divide(a, b)
        scale = max(0, -q.as_tuple().exponent - rng.randint(1, 3))
        mode = rng.choice(MODES)
        r = quantized(q, scale, mode)
        if fits(r):
            out.append(f"divide|{text(a)}|{text(b)}|{scale}|{mode}|{text(r)}")

    for op in ["add", "sub", "mul", "rem"]:
        for _ in range(250):
            if op == "mul":
                a, b = number(rng, 17, 12), number(rng, 17, 12)
            else:
                a, b = number(rng, 30, 6), number(rng, 30, 6)
            if op == "rem" and b == 0:
                continue
            r = {"add": CONTEXT.add, "sub": CONTEXT.subtract, "mul": CONTEXT.multiply, "rem": CONTEXT.remainder}[op](a, b)
            if fits(r):
                out.append(f"{op}|{text(a)}|{text(b)}|{text(r)}")

    for _ in range(300):
        a = number(rng, 30, 25)
        b = a if rng.random() < 0.2 else number(rng, 30, 25)
        if rng.random() < 0.2:
            # The same value at another scale.
            b = a.quantize(Decimal(1).scaleb(min(a.as_tuple().exponent, 0) - rng.randint(1, 4), CONTEXT), context=CONTEXT)
        out.append(f"cmp|{text(a)}|{text(b)}|{(a > b) - (a < b)}")

    for _ in range(200):
        d = number(rng, 30, 10)
        written = text(d)
        form = rng.random()
        if form < 0.3:
            # The same number with an exponent, as `1.5E-3`.
            e = rng.randint(-5, 5)
            written = f"{text(d.scaleb(e, CONTEXT))}{rng.choice('eE')}{-e:+d}" if rng.random() < 0.5 else f"{text(d.scaleb(e, CONTEXT))}e{-e}"
        elif form < 0.4 and not written.startswith("-"):
            written = "+" + written
        expected = Decimal(written)
        # A scale is never negative: 1e3 is 1000.
        if expected.as_tuple().exponent > 0:
            expected = expected.quantize(Decimal(1), context=CONTEXT)
        if fits(expected):
            out.append(f"parse|{written}|{held(written, expected)}")
    for bad in ["", " 1", "1 ", "1_000", "1,5", "NaN", "Infinity", "-", ".", "e5", "1e", "1e+", "1.2.3", "--1", "0x10", "1e5x"]:
        out.append(f"parse|{bad}|ERR")

    for _ in range(200):
        x = rng.choice([rng.uniform(-1e6, 1e6), rng.uniform(-1, 1), rng.random() * 10 ** rng.randint(-12, 15), float(rng.randint(-10**6, 10**6)) / 100])
        expected = Decimal(repr(x)).normalize(CONTEXT)
        if expected.as_tuple().exponent > 0:
            expected = expected.quantize(Decimal(1), context=CONTEXT)
        if fits(expected):
            bits = struct.unpack("<q", struct.pack("<d", x))[0]
            out.append(f"fromFloat|{bits}|{text(expected)}")

    for _ in range(200):
        d = number(rng, 34, 30)
        bits = struct.unpack("<q", struct.pack("<d", float(Decimal(text(d)))))[0]
        out.append(f"float|{text(d)}|{bits}")
        whole = int(d)
        if -(2**63) <= whole < 2**63:
            out.append(f"int|{text(d)}|{whole}")

    out += heap_cases()
    print("\n".join(out))


# The heap form's cases: numbers of hundreds and thousands of digits, mixed with inline ones, and ones next to the 34-digit edge, so results
# cross it both ways. Its own seed, so the cases above stay as they were.
BIG = decimal.Context(prec=100000, Emax=999999, Emin=-999999, traps=[decimal.InvalidOperation, decimal.DivisionByZero])


def big_number(rng, most=300, scale_most=60):
    form = rng.random()
    if form < 0.3:
        # Next to 10^34, either side, at any scale.
        coefficient = 10**34 + rng.randint(-1000, 1000)
    elif form < 0.4:
        coefficient = rng.randint(1, 10**34 - 1)
    else:
        n = rng.choice([35, 36, 40, 50, 80, 120, 200, most, rng.randint(1, most)])
        coefficient = rng.randint(10 ** (n - 1), 10**n - 1)
    if rng.random() < 0.2:
        coefficient = coefficient // 10**9 * 10**9
    scale = rng.randint(0, scale_most)
    sign = "-" if rng.random() < 0.5 else ""
    return Decimal(f"{sign}{coefficient}").scaleb(-scale, BIG)


def big_quantized(d, scale, mode):
    return d.quantize(Decimal(1).scaleb(-scale, BIG), rounding=python_mode(mode, d < 0), context=BIG)


def big_divided(a, b, scale, mode):
    # Enough digits that the quotient is exact or cut far past where it's rounded.
    whole = max(1, a.adjusted() - b.adjusted() + 2)
    context = decimal.Context(prec=whole + scale + 60, Emax=999999, Emin=-999999, traps=[decimal.InvalidOperation, decimal.DivisionByZero])
    return big_quantized(context.divide(a, b), scale, mode)


def no_negative_scale(d):
    return d.quantize(Decimal(1), context=BIG) if d.as_tuple().exponent > 0 else d


def heap_cases():
    sys.set_int_max_str_digits(0)
    rng = random.Random(20261125)
    out = []
    pick = lambda: big_number(rng) if rng.random() < 0.7 else number(rng)
    for op in ["add", "sub", "mul", "rem"]:
        for _ in range(80):
            a, b = pick(), pick()
            if op == "rem" and b == 0:
                continue
            r = {"add": BIG.add, "sub": BIG.subtract, "mul": BIG.multiply, "rem": BIG.remainder}[op](a, b)
            out.append(f"{op}|{text(a)}|{text(b)}|{text(r)}")
    for _ in range(4):
        # Thousands of digits.
        a, b = big_number(rng, 3000, 200), big_number(rng, 1500, 200)
        out.append(f"mul|{text(a)}|{text(b)}|{text(BIG.multiply(a, b))}")
        out.append(f"add|{text(a)}|{text(b)}|{text(BIG.add(a, b))}")
        q = big_divided(a, b, 20, "HalfEven")
        out.append(f"divide|{text(a)}|{text(b)}|20|HalfEven|{text(q)}")
    for _ in range(100):
        a = pick()
        b = a if rng.random() < 0.2 else pick()
        if rng.random() < 0.3:
            b = a.quantize(Decimal(1).scaleb(min(a.as_tuple().exponent, 0) - rng.randint(1, 40), BIG), context=BIG)
        out.append(f"cmp|{text(a)}|{text(b)}|{(a > b) - (a < b)}")
    for _ in range(140):
        d = pick()
        scale = rng.randint(0, 80)
        mode = rng.choice(MODES)
        out.append(f"round|{text(d)}|{scale}|{mode}|{text(big_quantized(d, scale, mode))}")
    for _ in range(140):
        a, b = pick(), pick()
        if b == 0:
            continue
        scale = rng.randint(0, 60)
        mode = rng.choice(MODES)
        out.append(f"divide|{text(a)}|{text(b)}|{scale}|{mode}|{text(big_divided(a, b, scale, mode))}")
    for _ in range(100):
        d = pick()
        written = text(d)
        if rng.random() < 0.4:
            e = rng.randint(-60, 60)
            written = f"{text(d.scaleb(e, BIG))}E{-e:+d}"
        out.append(f"parse|{written}|{held(written, no_negative_scale(Decimal(written)))}")
    for _ in range(100):
        d = pick()
        out.append(f"norm|{text(d)}|{text(no_negative_scale(d.normalize(BIG)))}")
        n = rng.randint(-70, 70)
        out.append(f"move|{text(d)}|{n}|{text(no_negative_scale(d.scaleb(n, BIG)))}")
    for _ in range(100):
        d = pick()
        bits = struct.unpack("<q", struct.pack("<d", float(d)))[0]
        out.append(f"float|{text(d)}|{bits}")
        whole = int(d)
        if -(2**63) <= whole < 2**63:
            out.append(f"int|{text(d)}|{whole}")
    for _ in range(60):
        # A small whole part and a long fraction, which `int` drops.
        d = Decimal(rng.randint(-10**18, 10**18)) + big_number(rng).copy_abs().scaleb(-400, BIG)
        out.append(f"int|{text(d)}|{int(d)}")
    for _ in range(40):
        # x = 0.1 to 1e300 and its shortest text, which past 34 digits is on the heap.
        x = rng.uniform(1, 10) * 10.0 ** rng.randint(30, 300)
        if rng.random() < 0.5:
            x = -x
        expected = no_negative_scale(Decimal(repr(x)).normalize(BIG))
        bits = struct.unpack("<q", struct.pack("<d", x))[0]
        out.append(f"fromFloat|{bits}|{text(expected)}")
    return out


main()
