# ops.slop's Decimal lines with Python's decimal (libmpdec under the interpreter), for run.sh to put beside them, over 200,000 items. The context has
# 200 digits, so nothing here is rounded but what's asked to be. divide is a division and then a quantize, which rounds twice where Sloppy rounds once,
# but costs about the same.
#
#     python3 -I benchmarks/decimal/decimal_bench.py [ROUNDS]
import decimal
import sys
import time
from decimal import Decimal

decimal.getcontext().prec = 200


def timed(name, rounds, count, work):
    best = None
    for _ in range(rounds):
        start = time.perf_counter_ns()
        work()
        took = (time.perf_counter_ns() - start) / count
        best = took if best is None or took < best else best
    print(f"{name}\t{best}")


def main():
    rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 5
    n = 200000
    ps = [Decimal(i % 100000 + 1).scaleb(-2) for i in range(n)]
    rs = [Decimal(i % 1000 + 1).scaleb(-3) for i in range(n)]
    fs4 = [Decimal((i % 100000 + 1) * 7 + 3).scaleb(-4) for i in range(n)]
    qs = [Decimal(i % 7 + 1) for i in range(n)]
    qi = [i % 7 + 1 for i in range(n)]
    ts = [str(p + 12000) for p in ps]
    nearly = Decimal("9999999999999999999999999999.000000")
    bs = [nearly + Decimal(i).scaleb(-6) for i in range(n)]
    wide = Decimal("1234567890123456789012345678901234567.89")
    ws = [wide + p for p in ps]
    half = Decimal("500.00")
    cent = Decimal("0.01")
    tenth = Decimal("0.0001")
    even = decimal.ROUND_HALF_EVEN

    def add():
        t = Decimal("0.00")
        for p in ps:
            t = t + p

    def add_scales():
        t = Decimal("0.000")
        for p in ps:
            t = t + p

    def multiply_add():
        t = Decimal(0)
        for i in range(n):
            t = t + ps[i] * qs[i]

    def multiply_add_int():
        t = Decimal(0)
        for i in range(n):
            t = t + ps[i] * qi[i]

    def compare():
        k = 0
        for p in ps:
            if p < half:
                k += 1

    def equal():
        k = 0
        for i in range(n):
            if ps[i] == ps[n - 1 - i]:
                k += 1

    some = {ps[i * 37] for i in range(1000)}

    def has():
        k = 0
        for p in ps:
            if p in some:
                k += 1

    def parse():
        for t in ts:
            Decimal(t)

    def to_string():
        k = 0
        for p in ps:
            k += len(str(p))

    def round2():
        t = Decimal(0)
        for f in fs4:
            t = t + f.quantize(cent, rounding=even)

    def divide_int():
        t = Decimal(0)
        for i in range(n):
            t = t + (ps[i] / qi[i]).quantize(cent, rounding=even)

    def divide():
        t = Decimal(0)
        for i in range(n):
            t = t + (ps[i] / rs[i]).quantize(tenth, rounding=even)

    def add35():
        for b in bs:
            (b + b).is_signed()

    def add39():
        for i in range(n):
            (ws[i] + ps[i]).is_signed()

    timed("add", rounds, n, add)
    timed("add, scales 3 and 2", rounds, n, add_scales)
    timed("multiply-add", rounds, n, multiply_add)
    timed("multiply-add by an int", rounds, n, multiply_add_int)
    timed("compare", rounds, n, compare)
    timed("==", rounds, n, equal)
    timed("Set.has", rounds, n, has)
    timed("parse", rounds, n, parse)
    timed("toString", rounds, n, to_string)
    timed("round to 2 places", rounds, n, round2)
    timed("divide by an int", rounds, n, divide_int)
    timed("divide", rounds, n, divide)
    timed("sum", rounds, n, lambda: sum(ps, Decimal(0)))
    timed("add to 35 digits", rounds, n, add35)
    timed("add, 39 digits and 5", rounds, n, add39)


main()
