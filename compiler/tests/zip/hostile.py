# Zips made to do harm, for tests/zip/test.sh: `python3 -I hostile.py OUT ABSOLUTE` writes each into OUT with a line in OUT/manifest.tsv:
#
#   file, links (refuse, skip or create), setup (none, link or file), limits (maxBytes maxRatio maxEntries, or -), what unpacking has to say first, what it is
#
# ABSOLUTE is a path the absolute names point into, which has to stay empty. `setup` is what's in the directory before: `link` is a link named `pre` to a
# directory outside, and `file` is a file named `kept.txt`.
import struct
import sys
import zlib

out, absolute = sys.argv[1], sys.argv[2]
manifest = []


def deflate(data):
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    return c.compress(data) + c.flush()


def entry(name, data=b"", mode=0o100644, method=8, flags=0, size=None, made_by=3 << 8 | 20, zip64=None):
    """`zip64` is what the directory says in a Zip64 field instead of the entry's own: any of `size`, `packed` and `place`."""
    if isinstance(name, str):
        name, flags = name.encode(), flags | 0x800
    packed = deflate(data) if method == 8 else data
    return dict(name=name, packed=packed, crc=zlib.crc32(data), size=len(data) if size is None else size, mode=mode, method=method, flags=flags, made_by=made_by, zip64=zip64 or {})


def build(entries, shared=False):
    """The bytes of a zip with those entries. `shared` gives every directory entry the first one's content, so they overlap."""
    body, central = b"", b""
    for i, e in enumerate(entries):
        at = 0 if shared else len(body)
        head = struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, e["flags"], e["method"], 0, 0x21, e["crc"], len(e["packed"]), e["size"], len(e["name"]), 0)
        if not shared or i == 0:
            body += head + e["name"] + e["packed"]
        wide = e["zip64"]
        extra = b"".join(struct.pack("<Q", wide[key]) for key in ("size", "packed", "place") if key in wide)
        extra = struct.pack("<HH", 1, len(extra)) + extra if extra else b""
        sizes = [0xFFFFFFFF if key in wide else value for key, value in (("size", e["size"]), ("packed", len(e["packed"])), ("place", at))]
        central += struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, e["made_by"], 45 if wide else 20, e["flags"], e["method"], 0, 0x21, e["crc"], sizes[1], sizes[0], len(e["name"]), len(extra), 0, 0, 0, e["mode"] << 16, sizes[2]) + e["name"] + extra
    return body + central + struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, len(entries), len(entries), len(central), len(body), 0)


def case(file, entries, says, what, links="refuse", setup="none", limits="-", shared=False):
    with open(f"{out}/{file}.zip", "wb") as f:
        f.write(build(entries, shared))
    manifest.append(f"{file}.zip\t{links}\t{setup}\t{limits}\t{says}\t{what}\n")


LINK = 0o120777
long_part = "x" * 300

case("plain", [entry("fine/a.txt", b"a"), entry("fine/b.txt", b"b")], "unpacked 2", "nothing wrong with it, to show the rest are refused for what's in them")
case("dotdot", [entry("../evil.txt", b"x")], "Escapes: `../evil.txt` isn't unpacked: its name has a `..` in it", "a name that starts with ..")
case("dotdot-inside", [entry("fine.txt", b"x"), entry("a/b/../../../evil.txt", b"x")], "Escapes: `a/b/../../../evil.txt` isn't unpacked: its name has a `..` in it", "a name that climbs out after going in")
case("dotdot-only", [entry("a/..", b"x")], "Escapes: `a/..` isn't unpacked: its name has a `..` in it", "a name that ends in ..")
case("absolute", [entry(f"{absolute}/evil.txt", b"x")], f"Escapes: `{absolute}/evil.txt` isn't unpacked: its name is an absolute path", "an absolute name")
case("backslash", [entry("..\\..\\evil.txt", b"x")], "Escapes: `..\\..\\evil.txt` isn't unpacked: its name has a backslash in it", "backslashes, which climb out on Windows")
case("drive", [entry("C:evil.txt", b"x")], "Escapes: `C:evil.txt` isn't unpacked: its name starts with a drive letter", "a drive letter")
case("nul", [entry(b"fine.txt\0../evil", b"x")], "Escapes: `fine.txt", "a NUL in a name, which C would cut it short at")
case("empty-name", [entry("", b"x")], "Escapes: `` isn't unpacked: it has no name", "an entry with no name")
case("link-refused", [entry("link", b"fine", LINK, 0)], "NotAllowed: `link` isn't unpacked: it's a symbolic link", "a symbolic link, where none were asked for")
case("link-skipped", [entry("link", b"/etc", LINK, 0), entry("after.txt", b"x")], "unpacked 2", "a symbolic link left out, and the file after it unpacked", links="skip")
case("link-then-through", [entry("link", b"fine", LINK, 0), entry("fine/x", b"x"), entry("link/evil.txt", b"x")], "Escapes: `link/evil.txt` isn't unpacked: a link is in the way to it", "a link to a directory inside, then a file through it", links="create")
case("link-out-then-through", [entry("link", b"../../outside", LINK, 0), entry("link/evil.txt", b"x")], "Escapes: `link` isn't unpacked: it's a link to outside the directory", "a link to outside, then a file through it", links="create")
case("link-absolute", [entry("link", absolute.encode(), LINK, 0), entry("link/evil.txt", b"x")], "Escapes: `link` isn't unpacked: it's a link to an absolute path", "a link to an absolute path, then a file through it", links="create")
case("link-chain", [entry("a/up", b"..", LINK, 0), entry("out", b"a/up/../..", LINK, 0)], "Escapes: `out` isn't unpacked: it's a link that goes back up after going down", "a link to the directory itself, then one that goes through it and up, which is outside though its text isn't", links="create")
case("link-skipped-then-through", [entry("link", b"../../outside", LINK, 0), entry("link/evil.txt", b"x")], "unpacked 2", "a link to outside left out, so the file after it goes into a real directory", links="skip")
case("link-replaces-file", [entry("name", b"x"), entry("name", b"../../outside", LINK, 0)], "Clash: `name` isn't unpacked: it's there already", "a file, then a link by the same name", links="create")
case("link-was-there", [entry("pre/evil.txt", b"x")], "Escapes: `pre/evil.txt` isn't unpacked: a link is in the way to it", "a file through a link that was in the directory before", setup="link")
case("file-was-there", [entry("kept.txt", b"replaced")], "Clash: `kept.txt` isn't unpacked: it's there already", "a file by the name of one that was in the directory before", setup="file")
case("twice", [entry("a.txt", b"first"), entry("a.txt", b"second")], "Clash: `a.txt` isn't unpacked: it's there already", "the same name twice")
case("case", [entry("Readme.txt", b"first"), entry("README.TXT", b"second")], "Clash: `README.TXT` isn't unpacked: it would be the same file as `Readme.txt`", "two names that differ only in case")
case("case-dir", [entry("Docs/a.txt", b"first"), entry("docs/b.txt", b"second")], "Clash: `docs/b.txt` isn't unpacked: it would be the same file as `Docs`", "two directories that differ only in case")
case("file-then-under", [entry("a", b"file"), entry("a/b.txt", b"x")], "Clash: `a/b.txt` isn't unpacked: it's there already", "a file, then something under it as if it were a directory")
case("device", [entry("null", b"", 0o020666, 0)], "NotAllowed: `null` isn't unpacked: it's a device, a FIFO or a socket", "a character device")
case("fifo", [entry("pipe", b"", 0o010644, 0)], "NotAllowed: `pipe` isn't unpacked: it's a device, a FIFO or a socket", "a FIFO")
case("setuid", [entry("run", b"#!/bin/sh\n", 0o106777)], "unpacked 1", "a setuid, setgid file anyone can write, which is unpacked without those bits")
case("long-part", [entry(f"a/{long_part}/b", b"x")], f"Escapes: `a/{long_part}/b` isn't unpacked: a part of its name is over 255 bytes", "a name with a part no file system takes")
case("long-name", [entry("/".join(["abcdefghi"] * 500), b"x")], "OverLimit: `abcdefghi/abcdefghi/", "a name over the limit")
case("bomb", [entry("zeros", bytes(50 << 20))], "OverLimit: `zeros`: it expands to more than 200 times its size", "50 MiB of zeros in 50 KiB")
case("many-bytes", [entry(f"{n}.txt", b"0123456789" * 100) for n in range(100)], "OverLimit: `10.txt`: it comes to more than 10000 bytes", "more bytes than allowed, all told", limits="10000 200 100000")
case("many-entries", [entry(f"{n}.txt", b"x") for n in range(100)], "OverLimit: it has more than 50 entries", "more entries than allowed", limits="1000000 200 50")
case("overlap", [entry(f"copy{n}", bytes(1 << 20)) for n in range(50)], "Invalid: `copy1`: it overlaps `copy0`, as the entries of a zip made to expand do", "fifty entries that are all the same megabyte", shared=True)
case("size-lies-small", [entry("big", bytes(8 << 20), size=1000, flags=8)], "Invalid: `big`: it holds more than its size says", "an entry that says 1000 bytes and holds 8 MiB")
case("size-lies-big", [entry("small", b"tiny", size=1 << 30, flags=8, method=8)], "OverLimit: `small`: it expands to more than 200 times its size", "an entry that says 1 GiB and holds four bytes")
case("encrypted", [entry("secret", b"x", flags=1)], "Unsupported: `secret` uses encryption, which isn't read", "an encrypted entry")
# Numbers near the top of an int, from a Zip64 field.
TOP = (1 << 63) - 1
case("place-max", [entry("a", b"x", method=0, zip64={"place": TOP})], "Invalid: `a`: its content would run into the directory", "an entry whose place is 2^63 - 1")
case("place-max-long-name", [entry("a", b"x", method=0), entry("b" * 100, b"x", method=0, zip64={"place": TOP})], "Invalid: `bbbb", "an entry whose place is 2^63 - 1, with a name longer than all before the directory", shared=True)
case("packed-max", [entry("a", b"x", method=0, zip64={"packed": TOP})], "Invalid: `a`: its content would run into the directory", "an entry whose compressed size is 2^63 - 1")
case("sizes-past", [entry("a", b"x" * 10), entry("b", b"x", method=0, zip64={"size": TOP})], f"OverLimit: `b`: it comes to more than {1 << 30} bytes", "two entries whose sizes add up past an int, with no limit on the ratio", limits=f"{1 << 30} {TOP} 100000")
# A name of 2045 parts: 2044 directories, which count as entries.
case("deep", [entry("a/" * 2044 + "f", b"x")], "OverLimit: `a/a/a/", "a name that goes through 2044 directories, where 1000 entries are allowed", limits=f"{1 << 30} 200 1000")
case("lzma", [entry("packed", b"x", method=14)], "Unsupported: `packed` uses compression method 14, LZMA, which isn't read", "an entry compressed with LZMA")

with open(f"{out}/manifest.tsv", "w") as f:
    f.writelines(manifest)
