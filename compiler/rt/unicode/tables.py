#!/usr/bin/env python3
"""Writes tables.odin, which has what Unicode says about each character, from the Unicode Character Database.

    python3 -I rt/unicode/tables.py [UCD_DIR]

Run by hand when moving to another Unicode version, never by a build. UCD_DIR (build/ucd by default) holds the files below. Any that are missing are
fetched once from unicode.org, and each is checked against its SHA-256 here, so the tables only change when this file does. It also copies the two
conformance files tests/unicode reads, and the licence they come under.

Most of it is a `Table` (see unicode.odin), whose sizes are the ones that make it smallest. What's only asked about rarely is a list of ranges.
"""

import hashlib
import os
import sys
import urllib.request

VERSION = "17.0.0"
BASE = f"https://www.unicode.org/Public/{VERSION}/ucd/"
FILES = {
    "UnicodeData.txt": "2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c",
    "SpecialCasing.txt": "efc25faf19de21b92c1194c111c932e03d2a5eaf18194e33f1156e96de4c9588",
    "CaseFolding.txt": "ff8d8fefbf123574205085d6714c36149eb946d717a0c585c27f0f4ef58c4183",
    "DerivedCoreProperties.txt": "24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08",
    "PropList.txt": "130dcddcaadaf071008bdfce1e7743e04fdfbc910886f017d9f9ac931d8c64dd",
    "DerivedNormalizationProps.txt": "71fd6a206a2c0cdd41feb6b7f656aa31091db45e9cedc926985d718397f9e488",
    "auxiliary/GraphemeBreakProperty.txt": "d6b51d1d2ae5c33b451b7ed994b48f1f4dc62b2272a5831e7fd418514a6bae89",
    "emoji/emoji-data.txt": "2cb2bb9455cda83e8481541ecf5b6dfda66a3bb89efa3fa7c5297eccf607b72b",
    "NormalizationTest.txt": "5019ffd530751a741900c849c0e010332f142a3612234639bd200b82138a87db",
    "auxiliary/GraphemeBreakTest.txt": "e2d134d2c52919bace503ebb6a551c1855fe1a1faec18478c78fff254a1793ec",
}
LICENSE = ("https://www.unicode.org/license.txt", "e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96")

HERE = os.path.dirname(os.path.abspath(__file__))
COMPILER = os.path.dirname(os.path.dirname(HERE))
MAX = 0x110000


def fetch(ucd):
    wanted = [(BASE + name, name, sha) for name, sha in FILES.items()] + [(LICENSE[0], "license.txt", LICENSE[1])]
    for url, name, want in wanted:
        path = os.path.join(ucd, name)
        if not os.path.exists(path):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            print(f"fetching {url}", file=sys.stderr)
            with urllib.request.urlopen(url) as r:
                data = r.read()
            with open(path, "wb") as f:
                f.write(data)
        with open(path, "rb") as f:
            got = hashlib.sha256(f.read()).hexdigest()
        if got != want:
            sys.exit(f"{name}: SHA-256 {got}, expected {want}")


def lines(ucd, name):
    with open(os.path.join(ucd, name), encoding="utf-8") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if line:
                yield [field.strip() for field in line.split(";")]


def span(text):
    if ".." in text:
        a, b = text.split("..")
        return range(int(a, 16), int(b, 16) + 1)
    return range(int(text, 16), int(text, 16) + 1)


def prop_set(ucd, name, prop, value=None):
    out = set()
    for f in lines(ucd, name):
        if f[1] == prop and (value is None or (len(f) > 2 and f[2] == value)):
            out.update(span(f[0]))
    return out


def unicode_data(ucd):
    gc, ccc, decomp, lower, upper = {}, {}, {}, {}, {}
    first = None
    for f in lines(ucd, "UnicodeData.txt"):
        cp = int(f[0], 16)
        if f[1].endswith(", First>"):
            first = cp
            continue
        cps = range(first, cp + 1) if f[1].endswith(", Last>") else [cp]
        first = None
        for c in cps:
            gc[c] = f[2]
            if int(f[3]):
                ccc[c] = int(f[3])
        if f[5]:
            parts = f[5].split()
            compat = parts[0].startswith("<")
            decomp[cp] = (compat, [int(p, 16) for p in (parts[1:] if compat else parts)])
        if f[13]:
            lower[cp] = int(f[13], 16)
        if f[12]:
            upper[cp] = int(f[12], 16)
    return gc, ccc, decomp, lower, upper


def width(largest):
    return 1 if largest < 256 else 2 if largest < 65536 else 4


def best_stages(values):
    """The three stages with the fewest bytes, as (bytes, middle bits, last bits, top, middle, last)."""
    top = MAX
    while top > 0 and values[top - 1] == 0:
        top -= 1
    best = None
    for low in range(3, 9):
        size3 = 1 << low
        empty = tuple([0] * size3)
        blocks3, index3, seen3 = [empty], [], {empty: 0}
        for at in range(0, (top + size3 - 1) // size3 * size3, size3):
            block = tuple(values[at:at + size3])
            if block not in seen3:
                seen3[block] = len(blocks3)
                blocks3.append(block)
            index3.append(seen3[block])
        stage3 = [v for b in blocks3 for v in b]
        for mid in range(2, 9):
            size2 = 1 << mid
            padded = index3 + [0] * (-len(index3) % size2)
            blocks2, index2, seen2 = [], [], {}
            for at in range(0, len(padded), size2):
                block = tuple(padded[at:at + size2])
                if block not in seen2:
                    seen2[block] = len(blocks2)
                    blocks2.append(block)
                index2.append(seen2[block])
            stage2 = [v for b in blocks2 for v in b]
            total = len(index2) * width(max(index2)) + len(stage2) * width(max(stage2)) + len(stage3) * width(max(stage3))
            if best is None or total < best[0]:
                best = (total, mid, low, index2, stage2, stage3)
    return best


def numbers(items):
    """Numbers between braces, as many to a line as fit."""
    lines, line = [], ""
    for item in items:
        if len(line) + len(f"{item}, ") > 150:
            lines.append(line)
            line = ""
        line += f"{item}, "
    return "\n".join(["{", *("\t" + line.rstrip() for line in [*lines, line] if line), "}"])


def emit_array(out, name, items, size):
    assert max(items) < 1 << 8 * size
    out.append(f"@(private, rodata)\n{name} := [{len(items)}]u{8 * size}{numbers(items)}")
    return len(items) * size


def emit_table(out, name, values):
    total, middle_bits, last_bits, *stages = best_stages(values)
    types = ", ".join(f"[{len(stage)}]u{8 * width(max(stage))}" for stage in stages)
    out.append(f"@(private, rodata)\n{name} := Table({types}, {middle_bits}, {last_bits}) {{")
    for field, stage in zip(("top", "middle", "last"), stages):
        out.append(f"\t{field} = {numbers(stage)},".replace("\n", "\n\t"))
    out.append("}")
    return total


def ranges(cps):
    out = []
    for c in sorted(cps):
        if out and out[-1][1] == c - 1:
            out[-1][1] = c
        else:
            out.append([c, c])
    return out


def emit_ranges(out, name, cps):
    assert all(b - a < 2048 for a, b in ranges(cps))
    return emit_array(out, name, [(a << 11) | (b - a) for a, b in ranges(cps)], 4)


def utf16(cps):
    out = []
    for c in cps:
        if c < 0x10000:
            out.append(c)
        else:
            c -= 0x10000
            out += [0xD800 + (c >> 10), 0xDC00 + (c & 0x3FF)]
    return out


def main():
    ucd = sys.argv[1] if len(sys.argv) > 1 else os.path.join(COMPILER, "build", "ucd")
    fetch(ucd)
    gc, ccc, decomp, lower, upper = unicode_data(ucd)
    white = prop_set(ucd, "PropList.txt", "White_Space")
    uppercase = prop_set(ucd, "DerivedCoreProperties.txt", "Uppercase")
    lowercase = prop_set(ucd, "DerivedCoreProperties.txt", "Lowercase")
    cased = prop_set(ucd, "DerivedCoreProperties.txt", "Cased")
    ignorable = prop_set(ucd, "DerivedCoreProperties.txt", "Case_Ignorable")
    excluded = prop_set(ucd, "DerivedNormalizationProps.txt", "Full_Composition_Exclusion")
    incb = {name: prop_set(ucd, "DerivedCoreProperties.txt", "InCB", name) for name in ("Linker", "Consonant", "Extend")}
    pictographic = prop_set(ucd, "emoji/emoji-data.txt", "Extended_Pictographic")
    out = [
        f"// Written by tables.py from the Unicode Character Database {VERSION}. Don't edit it: change that, and run it again.",
        "//",
        "// Copyright © 1991-2026 Unicode, Inc. The data is under the Unicode License v3, whose whole notice is in tests/unicode/LICENSE-Unicode.txt.",
        "package unicode_text",
        "",
    ]
    sizes = {}

    # Char's questions: a bit each.
    props = [0] * MAX
    for c in range(MAX):
        g = gc.get(c, "Cn")
        props[c] = (1 if g[0] == "L" else 0) | (2 if c in uppercase else 0) | (4 if c in lowercase else 0) | (8 if g == "Nd" else 0)
    out.append("// The `Properties` of each character: General_Category L, Uppercase, Lowercase and General_Category Nd.")
    sizes["Char's questions"] = emit_table(out, "properties", props)
    out.append("")

    # White_Space is few enough to need no table.
    spans = [f"0x{a:X}" if a == b else f"0x{a:X} ..= 0x{b:X}" for a, b in ranges(white)]
    out += ["// White_Space.", "@(private)", 'is_white :: #force_inline proc "contextless" (c: u32) -> bool {', "\tswitch c {"]
    out += [f"\tcase {', '.join(spans)}: return true", "\t}", "\treturn false", "}", ""]

    # Case: a `Case` for each way of changing, picked by a table. A simple mapping is a difference, so letters whose mappings are alike share one. A full
    # mapping that isn't the simple one is in the pool, as its length and then its characters.
    special_lower, special_upper = {}, {}
    for f in lines(ucd, "SpecialCasing.txt"):
        if len(f) > 4 and f[4]:
            continue  # conditional: Final_Sigma is done in code, and the rest are for one language each
        cp = int(f[0], 16)
        lo = [int(p, 16) for p in f[1].split()]
        up = [int(p, 16) for p in f[3].split()]
        if lo != [lower.get(cp, cp)]:
            special_lower[cp] = lo
        if up != [upper.get(cp, cp)]:
            special_upper[cp] = up
    fold_simple, fold_full = {}, {}
    for f in lines(ucd, "CaseFolding.txt"):
        cp = int(f[0], 16)
        if f[1] == "C":
            fold_simple[cp] = int(f[2], 16)
        elif f[1] == "F":
            fold_full[cp] = [int(p, 16) for p in f[2].split()]
    pool, pooled = [0], {}

    def pool_at(seq):
        if not seq:
            return 0
        assert len(seq) <= 3 and all(c < 0x10000 for c in seq)  # MOST in unicode.odin is room for this
        key = tuple(seq)
        if key not in pooled:
            pooled[key] = len(pool)
            pool.append(len(seq))
            pool.extend(seq)
        return pooled[key]

    def added(c, to):
        assert c >> 16 == to >> 16
        return to - c & 0xFFFF

    blank = (0, 0, 0, 0, 0, 0)
    records, record_of = [blank], {blank: 0}
    case_index = [0] * MAX
    for c in range(MAX):
        rec = (added(c, lower.get(c, c)), added(c, upper.get(c, c)), added(c, fold_simple.get(c, c)),
               pool_at(special_lower.get(c)), pool_at(special_upper.get(c)), pool_at(fold_full.get(c)))
        if rec not in record_of:
            record_of[rec] = len(records)
            records.append(rec)
        case_index[c] = record_of[rec]
    out.append("// Each way that characters change case, by the place that `case_of` gives.")
    items = ["{{%d, %d, %d}, {%d, %d, %d}}" % rec for rec in records]
    out.append(f"@(private, rodata)\ncases := [{len(records)}]Case{numbers(items)}")
    out.append("// What a character becomes where that's more than one, or another one than its simple mapping: how many, and then those. A `Case` says where.")
    case_bytes = len(records) * 12 + emit_array(out, "case_parts", pool, 2)
    case_bytes += emit_table(out, "case_of", case_index)
    sizes["case mapping and folding"] = case_bytes
    out.append("// Cased and Case_Ignorable, for the one place where the lower case of a letter depends on what's around it: a sigma at the end of a word.")
    sizes["the end of a word"] = emit_ranges(out, "cased", cased) + emit_ranges(out, "case_ignorable", ignorable)
    out.append("")

    # Normalization: each character's canonical combining class, and its full decomposition, canonical and compatibility, worked out to the end. A
    # decomposition is in the pool in UTF-16, after a `Decomposition`, which has both lengths: the canonical one, and the compatibility one unless it's the
    # same.
    def full(cp, compat):
        if cp in decomp and (compat or not decomp[cp][0]):
            return [x for d in decomp[cp][1] for x in full(d, compat)]
        return [cp]

    npool, npooled = [0], {}
    norm_index = [0] * MAX
    for c in sorted(decomp):
        canon = utf16(full(c, False)) if not decomp[c][0] else []
        compat = utf16(full(c, True))
        same = bool(canon) and compat == canon
        key = (tuple(canon), tuple(compat))
        if key not in npooled:
            npooled[key] = len(npool)
            assert len(canon) < 32 and len(compat) < 32
            npool.append(len(canon) | ((0 if same else len(compat)) << 5) | ((1 if same else 0) << 10))
            npool.extend(canon)
            if not same:
                npool.extend(compat)
        norm_index[c] = npooled[key]
    assert len(npool) < 65536
    out.append("// Where a character's `Decomposition` is in `decompositions`, or 0 if it has none. Hangul syllables aren't here, as theirs are worked out.")
    norm_bytes = emit_table(out, "decomposition_of", norm_index)
    out.append("// Each a `Decomposition` and then its characters in UTF-16: the canonical ones, and then those for compatibility unless they're the same.")
    norm_bytes += emit_array(out, "decompositions", npool, 2)
    pairs = []
    for c, (compat, parts) in decomp.items():
        if not compat and len(parts) == 2 and c not in excluded:
            pairs.append((parts[0], parts[1], c))
    seconds = sorted({p[1] for p in pairs})
    assert len(seconds) < 256
    # Most characters are 0 here, which has no class and is never second. 1 is the same, for the vowels and last consonants of Hangul, whose pairs aren't here.
    marks, mark_index = [(0, 0), (0, 0)], [0] * MAX
    for c in [*range(0x1161, 0x1176), *range(0x11A8, 0x11C3)]:
        mark_index[c] = 1
    for c in sorted({*ccc, *seconds}):
        mark = (ccc.get(c, 0), seconds.index(c) + 1 if c in seconds else 0)
        if mark not in marks:
            marks.append(mark)
        mark_index[c] = marks.index(mark)
    out.append("// What each character is to those before it, as its place in `marks`, which has Canonical_Combining_Class and which it is of the")
    out.append("// characters that can be the second of a pair. 1 is a vowel or a last consonant of Hangul, whose pairs are worked out.")
    norm_bytes += emit_table(out, "mark_of", mark_index)
    out.append(f"@(private, rodata)\nmarks := [{len(marks)}]Mark{numbers(['{%d, %d}' % mark for mark in marks])}")
    norm_bytes += len(marks) * 2
    keys = sorted(((a << 8) | (seconds.index(b) + 1), c) for a, b, c in pairs)
    out.append("// Each pair as its first character << 8 and which second it has, in order, and what the pair makes.")
    norm_bytes += emit_array(out, "pairs", [k[0] for k in keys], 4)
    norm_bytes += emit_array(out, "made_of_pairs", [k[1] for k in keys], 4)
    sizes["normalization"] = norm_bytes
    # What normalize takes for granted: NFC changes nothing before the first mark, and no pair starts with a mark.
    assert min(seconds) == 0x300 and min(excluded) >= 0x300 and not any(ccc.get(a) for a, b, c in pairs)
    out.append("")

    # Graphemes: one kind for each of the few ways that Grapheme_Cluster_Break, Extended_Pictographic and Indic_Conjunct_Break go together.
    kinds = ["Other", "CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator", "Prepend", "SpacingMark", "L", "V", "T", "LV", "LVT",
             "Pictographic", "Consonant", "Linker", "Unlinked"]
    named = ("Other", "Extend", "ZWJ", "Pictographic", "Consonant", "Linker", "Unlinked")
    other, extend, zwj, pictograph, consonant, linker, unlinked = (kinds.index(name) for name in named)
    kind = [other] * MAX
    for f in lines(ucd, "auxiliary/GraphemeBreakProperty.txt"):
        for c in span(f[0]):
            kind[c] = kinds.index(f[1])
    for cps, was, to in ((pictographic, other, pictograph), (incb["Consonant"], other, consonant), (incb["Linker"], extend, linker)):
        for c in cps:
            assert kind[c] == was
            kind[c] = to
    for c in range(MAX):
        if kind[c] == extend and c not in incb["Extend"]:
            kind[c] = unlinked
    assert all(kind[c] in (extend, zwj) for c in incb["Extend"]) and kind[0x200D] == zwj and 0x200D in incb["Extend"]
    out.append("// What each character is where a text is cut into clusters, as a `Kind`.")
    sizes["graphemes"] = emit_table(out, "kinds", kind)

    with open(os.path.join(HERE, "tables.odin"), "w") as f:
        f.write("\n".join(out) + "\n")
    tests = os.path.join(COMPILER, "tests", "unicode")
    os.makedirs(tests, exist_ok=True)
    for name, to in (("NormalizationTest.txt", None), ("auxiliary/GraphemeBreakTest.txt", "GraphemeBreakTest.txt"), ("license.txt", "LICENSE-Unicode.txt")):
        with open(os.path.join(ucd, name), "rb") as src, open(os.path.join(tests, to or name), "wb") as dst:
            dst.write(src.read())
    for name, size in sizes.items():
        print(f"{size:8d} bytes  {name}")


main()
