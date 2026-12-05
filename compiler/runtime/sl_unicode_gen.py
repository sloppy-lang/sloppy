#!/usr/bin/env python3
"""Writes runtime/sl_unicode.h, the tables behind Unicode text in the prelude, from the Unicode Character Database.

    python3 -I runtime/sl_unicode_gen.py [UCD_DIR]

Run by hand when moving to another Unicode version, never by a build. UCD_DIR (build/ucd by default) holds the files below. Any that are missing are
fetched once from unicode.org, and each is checked against its SHA-256 here, so the tables only change when this file does. It also copies the two
conformance files tests/unicode reads, and the licence they come under.

Most tables are a three-stage lookup: the code point's top bits pick a block of the middle stage, its middle bits a block of the last, and each stage
keeps one copy of a block that repeats. The block sizes are the ones that make each table smallest. What's only asked about rarely is a list of ranges.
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
COMPILER = os.path.dirname(HERE)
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


C_TYPE = {1: "uint8_t", 2: "uint16_t", 4: "uint32_t", 8: "uint64_t"}


def best_tables(values, default):
    """The three stages with the fewest bytes, as (bytes, middle bits, low bits, stage 1, stage 2, stage 3)."""
    top = MAX
    while top > 0 and values[top - 1] == default:
        top -= 1
    best = None
    for low in range(3, 9):
        size3 = 1 << low
        empty = tuple([default] * size3)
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


def emit_array(out, name, items, size=None):
    size = size or width(max(items) if items else 0)
    out.append(f"static const {C_TYPE[size]} {name}[{len(items)}] = {{")
    for at in range(0, len(items), 24):
        out.append("    " + ", ".join(str(v) for v in items[at:at + 24]) + ",")
    out.append("};")
    return len(items) * size


def emit_lookup(out, name, values, default):
    total, mid, low, s1, s2, s3 = best_tables(values, default)
    emit_array(out, f"{name}_1", s1)
    emit_array(out, f"{name}_2", s2)
    emit_array(out, f"{name}_3", s3)
    shift = mid + low
    out.append(f"static inline {C_TYPE[width(max(s3))]} {name}(uint32_t c) {{")
    out.append(f"    if (c >= {len(s1) << shift}u) return {default};")
    out.append(f"    return {name}_3[({name}_2[({name}_1[c >> {shift}] << {mid}) + ((c >> {low}) & {(1 << mid) - 1})] << {low}) + (c & {(1 << low) - 1})];")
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
    packed = []
    for a, b in ranges(cps):
        assert b - a < 2048
        packed.append((a << 11) | (b - a))
    size = emit_array(out, name, packed, 4)
    out.append(f"static bool {name}_has(uint32_t c) {{ return sl_uc_in_ranges({name}, {len(packed)}, c); }}")
    return size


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
        f"/* Generated by runtime/sl_unicode_gen.py from the Unicode Character Database {VERSION}. Don't edit it: change the generator and run it again.",
        " * Copyright © 1991-2026 Unicode, Inc. The data is under the Unicode License v3, whose whole notice is in tests/unicode/LICENSE-Unicode.txt.",
        " * Each part is reached only by the functions in sl_unicode.c that need it, so a release build keeps only what a program calls. */",
        "",
        "/* Ranges, sorted, each as its first character << 11 | how many more it has. */",
        "static bool sl_uc_in_ranges(const uint32_t *r, int n, uint32_t c) {",
        "    int lo = 0, hi = n;",
        "    while (lo < hi) {",
        "        int mid = (lo + hi) / 2;",
        "        if (c > (r[mid] >> 11) + (r[mid] & 2047)) lo = mid + 1;",
        "        else hi = mid;",
        "    }",
        "    return lo < n && c >= r[lo] >> 11;",
        "}",
        "",
    ]
    sizes = {}

    # Char's questions: a bit each.
    props = [0] * MAX
    for c in range(MAX):
        g = gc.get(c, "Cn")
        props[c] = (1 if g[0] == "L" else 0) | (2 if c in uppercase else 0) | (4 if c in lowercase else 0) | (8 if g == "Nd" else 0)
    out.append("/* Letter (General_Category L), Uppercase, Lowercase and decimal digit (General_Category Nd), a bit each. */")
    out.append("enum { SL_UC_LETTER = 1, SL_UC_UPPER = 2, SL_UC_LOWER = 4, SL_UC_DIGIT = 8 };")
    sizes["Char questions"] = emit_lookup(out, "sl_uc_props", props, 0)
    out.append("")

    # White_Space is few enough to be a switch, which needs no table.
    out.append("/* White_Space, from PropList.txt. */")
    out.append("static inline bool sl_uc_white(uint32_t c) {")
    out.append("    switch (c) {")
    for c in sorted(white):
        out.append(f"    case 0x{c:04X}:")
    out.append("        return true;")
    out.append("    }")
    out.append("    return false;")
    out.append("}")
    out.append("")

    # Case: a record for each kind of mapping, picked by a table. A simple mapping is a difference, so letters whose mappings are alike share a record. A
    # full mapping that isn't the simple one is in the pool, as its length and then its characters.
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
        assert all(c < 0x10000 for c in seq)
        key = tuple(seq)
        if key not in pooled:
            pooled[key] = len(pool)
            pool.append(len(seq))
            pool.extend(seq)
        return pooled[key]

    blank = (0, 0, 0, 0, 0, 0)
    records, record_of = [blank], {blank: 0}
    case_index = [0] * MAX
    for c in range(MAX):
        rec = (lower.get(c, c) - c, upper.get(c, c) - c, fold_simple.get(c, c) - c,
               pool_at(special_lower.get(c)), pool_at(special_upper.get(c)), pool_at(fold_full.get(c)))
        if rec not in record_of:
            record_of[rec] = len(records)
            records.append(rec)
        case_index[c] = record_of[rec]
    out.append("/* Case: what each record says, by the index sl_uc_case gives. `lower`, `upper` and `fold` are differences to the simple mapping, and a `full_` one")
    out.append(" * is where a full mapping that isn't the simple one starts in sl_uc_case_pool, as its length and then its characters, or 0. */")
    out.append("typedef struct { int32_t lower, upper, fold; uint16_t full_lower, full_upper, full_fold; } SlCaseRecord;")
    out.append(f"static const SlCaseRecord sl_uc_case_records[{len(records)}] = {{")
    for r in records:
        out.append("    {" + ", ".join(str(v) for v in r) + "},")
    out.append("};")
    case_bytes = len(records) * 20 + emit_array(out, "sl_uc_case_pool", pool, 2)
    case_bytes += emit_lookup(out, "sl_uc_case", case_index, 0)
    out.append("/* Cased and Case_Ignorable, for the one context lower case depends on: a capital sigma at the end of a word is a final sigma. */")
    sigma_bytes = emit_ranges(out, "sl_uc_cased", cased) + emit_ranges(out, "sl_uc_case_ignorable", ignorable)
    sizes["case mapping and folding"] = case_bytes
    sizes["final sigma's context"] = sigma_bytes
    out.append("")

    # Normalization: each character's canonical combining class, and its full decomposition, canonical and compatibility, worked out to the end. A
    # decomposition is in the pool in UTF-16, after a unit saying both lengths, then the canonical one, then the compatibility one unless it's the same.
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
    ccc_values = [ccc.get(c, 0) for c in range(MAX)]
    out.append("/* Canonical_Combining_Class. */")
    norm_bytes = emit_lookup(out, "sl_uc_ccc", ccc_values, 0)
    out.append("/* Where a decomposition starts in sl_uc_decomp_pool, or 0 for none: a unit with the canonical one's length in bits 0-4 (0 if there's only a")
    out.append(" * compatibility one), the compatibility one's in bits 5-9, and bit 10 if that's the same as the canonical one, which isn't written again.")
    out.append(" * Lengths are in UTF-16 units. Hangul syllables aren't here, as they're worked out. */")
    norm_bytes += emit_array(out, "sl_uc_decomp_pool", npool, 2)
    norm_bytes += emit_lookup(out, "sl_uc_decomp", norm_index, 0)
    pairs = []
    for c, (compat, parts) in decomp.items():
        if not compat and len(parts) == 2 and c not in excluded:
            pairs.append((parts[0], parts[1], c))
    seconds = sorted({p[1] for p in pairs})
    assert len(seconds) < 256
    keys = sorted(((a << 8) | seconds.index(b), c) for a, b, c in pairs)
    out.append("/* What composes: each character that can come second, sorted, and then each pair as first << 8 | the second's place in that list, sorted,")
    out.append(" * with what the pair makes. Hangul is worked out instead. */")
    norm_bytes += emit_array(out, "sl_uc_compose_seconds", seconds, 4)
    norm_bytes += emit_array(out, "sl_uc_compose_keys", [k[0] for k in keys], 4)
    norm_bytes += emit_array(out, "sl_uc_compose_values", [k[1] for k in keys], 4)
    sizes["normalization"] = norm_bytes
    out.append("")

    # Graphemes: Grapheme_Cluster_Break in the low four bits, Extended_Pictographic in bit 4 and Indic_Conjunct_Break in bits 5 and 6. A Hangul syllable
    # is LV or LVT by where it is in its block of 28, which code works out, so the table says LV for all of them and stays small.
    kinds = ["Other", "CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator", "Prepend", "SpacingMark", "L", "V", "T", "LV", "LVT"]
    gcb = [0] * MAX
    for f in lines(ucd, "auxiliary/GraphemeBreakProperty.txt"):
        for c in span(f[0]):
            gcb[c] = kinds.index(f[1])
    for c in range(0xAC00, 0xD7A4):
        assert gcb[c] == kinds.index("LV" if (c - 0xAC00) % 28 == 0 else "LVT")
        gcb[c] = kinds.index("LV")
    for c in pictographic:
        gcb[c] |= 16
    for value, name in ((1, "Linker"), (2, "Consonant"), (3, "Extend")):
        for c in incb[name]:
            gcb[c] |= value << 5
    out.append("enum { " + ", ".join(f"SL_GB_{k.upper()} = {i}" for i, k in enumerate(kinds)) + ",")
    out.append("       SL_GB_PICTOGRAPHIC = 16, SL_INCB_LINKER = 1, SL_INCB_CONSONANT = 2, SL_INCB_EXTEND = 3 };")
    sizes["graphemes"] = emit_lookup(out, "sl_uc_grapheme", gcb, 0)

    with open(os.path.join(HERE, "sl_unicode.h"), "w") as f:
        f.write("\n".join(out) + "\n")
    tests = os.path.join(COMPILER, "tests", "unicode")
    os.makedirs(tests, exist_ok=True)
    for name, to in (("NormalizationTest.txt", "NormalizationTest.txt"), ("auxiliary/GraphemeBreakTest.txt", "GraphemeBreakTest.txt"), ("license.txt", "LICENSE-Unicode.txt")):
        with open(os.path.join(ucd, name), "rb") as src, open(os.path.join(tests, to), "wb") as dst:
            dst.write(src.read())
    for name, size in sizes.items():
        print(f"{size:8d} bytes  {name}")


main()
