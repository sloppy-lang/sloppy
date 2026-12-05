# Writes the two tables at the end of lib/xsd.slop, which `\p{...}` in a pattern reads: Unicode's general categories, from this Python's `unicodedata`, and
# its blocks, from the Blocks.txt that perl installs. Run it as `python3 -I tests/xsd/unicode_tables.py /usr/share/perl5/core_perl/unicore/Blocks.txt`
# and paste what it prints over the old tables.
#
# A category is its ranges in order, each as the gap from the end of the one before and, after a `.`, how much longer than one character it is, in base 36.
import sys
import unicodedata

DIGITS = "0123456789abcdefghijklmnopqrstuvwxyz"


def base36(n):
    out = ""
    while True:
        out = DIGITS[n % 36] + out
        n //= 36
        if n == 0:
            return out


def main():
    ranges = {}
    start, last = 0, unicodedata.category(chr(0))
    for code in range(1, 0x110001):
        category = unicodedata.category(chr(code)) if code < 0x110000 else ""
        if category != last:
            ranges.setdefault(last, []).append((start, code - 1))
            start, last = code, category
    parts = []
    for name in sorted(ranges):
        if name == "Cs":
            continue
        tokens = []
        before = -1
        for lo, hi in ranges[name]:
            tokens.append(base36(lo - before - 1) + ("." + base36(hi - lo) if hi > lo else ""))
            before = hi
        parts.append(name + "=" + " ".join(tokens))
    print("// Unicode %s, from tests/xsd/unicode_tables.py." % unicodedata.unidata_version)
    print('let CATEGORIES = "%s"' % ";".join(parts))
    blocks = []
    for line in open(sys.argv[1], encoding="utf-8"):
        line = line.split("#")[0].strip()
        if not line:
            continue
        span, name = line.split(";")
        lo, hi = span.split("..")
        blocks.append("%s=%s-%s" % (name.strip().replace(" ", ""), lo.lstrip("0") or "0", hi.lstrip("0")))
    print('let BLOCKS = "%s"' % ";".join(blocks))


main()
