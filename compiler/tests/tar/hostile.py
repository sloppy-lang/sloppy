# Tars made to do harm, for tests/tar/test.sh: `python3 -I hostile.py OUT ABSOLUTE` writes each into OUT with a line in OUT/manifest.tsv:
#
#   file, links (refuse, skip or create), setup (none, link or file), limits (maxBytes maxEntries maxRatio, or -), what unpacking has to say first, what it is
#
# and for some, a line in OUT/listed.tsv: file, what listing it has to say first, what it is.
#
# ABSOLUTE is a path the absolute names point into, which has to stay empty. `setup` is what's in the directory before: `link` is a link named `pre` to a
# directory outside, which has a file named `canary` in it, and `file` is a file named `kept.txt`.
import gzip
import io
import random
import sys
import tarfile

out, absolute = sys.argv[1], sys.argv[2]
manifest = []


def member(name, data=b"", kind=tarfile.REGTYPE, link="", mode=0o644, pax=None):
    info = tarfile.TarInfo(name)
    info.type, info.linkname, info.mode, info.size, info.mtime = kind, link, mode, len(data), 1700000000
    if pax:
        info.pax_headers = pax
    return info, data


def build(members, form=tarfile.GNU_FORMAT):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=form) as t:
        for info, data in members:
            t.addfile(info, io.BytesIO(data))
    return raw.getvalue()


def resummed(block):
    """A header with its checksum worked out again, after something in it was changed."""
    total = sum(block[:148]) + 8 * 32 + sum(block[156:])
    return block[:148] + b"%06o\0 " % total + block[156:]


def case(file, content, says, what, links="refuse", setup="none", limits="-", lists=None):
    if isinstance(content, list):
        content = build(content)
    with open(f"{out}/{file}", "wb") as f:
        f.write(content)
    manifest.append(f"{file}\t{links}\t{setup}\t{limits}\t{says}\t{what}\n")
    if lists:
        listed.append(f"{file}\t{lists}\t{what}\n")


listed = []


def header(name, size=0, flag=b"0", mtime=b"00000000000\0"):
    """A ustar header written byte by byte, for numbers `tarfile` won't write."""
    block = bytearray(512)
    block[0 : len(name)] = name
    block[100:108] = b"0000644\0"
    block[124:136] = b"%011o\0" % size
    block[136:148] = mtime
    block[156:157] = flag
    block[257:265] = b"ustar\x0000"
    return resummed(bytes(block))


SYM, HARD, DIR = tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.DIRTYPE
long_part = "x" * 300
plain = [member("fine/a.txt", b"a"), member("fine/b.txt", b"b")]

case("plain.tar", plain, "unpacked 2", "nothing wrong with it, to show the rest are refused for what's in them")
case("dotdot.tar", [member("../evil.txt", b"x")], "Escapes: `../evil.txt` isn't unpacked: its name has a `..` in it", "a name that starts with ..")
case("dotdot-inside.tar", [member("fine.txt", b"x"), member("a/b/../../../evil.txt", b"x")], "Escapes: `a/b/../../../evil.txt` isn't unpacked: its name has a `..` in it", "a name that climbs out after going in")
case("absolute.tar", [member(f"{absolute}/evil.txt", b"x")], f"Escapes: `{absolute}/evil.txt` isn't unpacked: its name is an absolute path", "an absolute name")
case("backslash.tar", [member("..\\..\\evil.txt", b"x")], "Escapes: `..\\..\\evil.txt` isn't unpacked: its name has a backslash in it", "backslashes, which climb out on Windows")
case("drive.tar", [member("C:evil.txt", b"x")], "Escapes: `C:evil.txt` isn't unpacked: its name starts with a drive letter", "a drive letter")
case("pax-dotdot.tar", build([member("fine.txt", b"x", pax={"path": "../evil.txt"})], tarfile.PAX_FORMAT), "Escapes: `../evil.txt` isn't unpacked: its name has a `..` in it", "a harmless name in the header, and another in the pax record that goes over it")
case("gnu-long-dotdot.tar", [member("d/" * 60 + "../" * 70 + "evil.txt", b"x")], "Escapes: `d/d/d/", "a GNU long name that climbs out")
case("link-refused.tar", [member("link", kind=SYM, link="fine")], "NotAllowed: `link` isn't unpacked: it's a symbolic link", "a symbolic link, where none were asked for")
case("link-skipped.tar", [member("link", kind=SYM, link="/etc"), member("after.txt", b"x")], "unpacked 2", "a symbolic link left out, and the file after it unpacked", links="skip")
case("link-then-through.tar", [member("fine/x", b"x"), member("link", kind=SYM, link="fine"), member("link/evil.txt", b"x")], "Escapes: `link/evil.txt` isn't unpacked: a link is in the way to it", "a link to a directory inside, then a file through it", links="create")
case("link-out-then-through.tar", [member("link", kind=SYM, link="../../outside"), member("link/evil.txt", b"x")], "Escapes: `link` isn't unpacked: it's a link to outside the directory", "a link to outside, then a file through it", links="create")
case("link-absolute.tar", [member("link", kind=SYM, link=absolute), member("link/evil.txt", b"x")], "Escapes: `link` isn't unpacked: it's a link to an absolute path", "a link to an absolute path, then a file through it", links="create")
case("link-chain.tar", [member("a/up", kind=SYM, link=".."), member("out", kind=SYM, link="a/up/../..")], "Escapes: `out` isn't unpacked: it's a link that goes back up after going down", "a link to the directory itself, then one that goes through it and up, which is outside though its text isn't", links="create")
case("link-skipped-then-through.tar", [member("link", kind=SYM, link="../../outside"), member("link/evil.txt", b"x")], "unpacked 2", "a link to outside left out, so the file after it goes into a real directory", links="skip")
case("link-replaces-file.tar", [member("name", b"x"), member("name", kind=SYM, link="../../outside")], "Clash: `name` isn't unpacked: it's there already", "a file, then a link by the same name", links="create")
case("link-replaces-dir.tar", [member("d", kind=DIR, mode=0o755), member("d", kind=SYM, link="../../outside"), member("d/evil.txt", b"x")], "Clash: `d` isn't unpacked: it's there already", "a directory, then a link by the same name, then a file in it", links="create")
case("link-then-dir.tar", [member("fine/x", b"x"), member("d", kind=SYM, link="fine"), member("d/", kind=DIR, mode=0o755)], "Escapes: `d/` isn't unpacked: a link is in the way to it", "a link, then a directory by the same name", links="create")
case("link-was-there.tar", [member("pre/evil.txt", b"x")], "Escapes: `pre/evil.txt` isn't unpacked: a link is in the way to it", "a file through a link that was in the directory before", setup="link")
case("file-was-there.tar", [member("kept.txt", b"replaced")], "Clash: `kept.txt` isn't unpacked: it's there already", "a file by the name of one that was in the directory before", setup="file")
case("hard-refused.tar", [member("a", b"x"), member("b", kind=HARD, link="a")], "NotAllowed: `b` isn't unpacked: it's a hard link", "a hard link, where none were asked for")
case("hard-outside.tar", [member("hard", kind=HARD, link="../../outside/canary")], "Escapes: `hard` isn't unpacked: it's a hard link, and of what it links to, its name has a `..` in it", "a hard link to a file outside", links="create")
case("hard-absolute.tar", [member("hard", kind=HARD, link="/etc/passwd")], "Escapes: `hard` isn't unpacked: it's a hard link, and of what it links to, its name is an absolute path", "a hard link to an absolute path", links="create")
case("hard-through-link.tar", [member("hard", kind=HARD, link="pre/canary")], "Escapes: `hard` isn't unpacked: a link is in the way to it", "a hard link to a file reached through a link that was there before", links="create", setup="link")
case("hard-to-link.tar", [member("fine/x", b"x"), member("sym", kind=SYM, link="fine/x"), member("hard", kind=HARD, link="sym")], "Escapes: `hard` isn't unpacked: it's a hard link to `sym`, which isn't a file unpacked before it", "a hard link to a symbolic link", links="create")
case("hard-then-write.tar", [member("a", b"first"), member("b", kind=HARD, link="a"), member("b", b"second")], "Clash: `b` isn't unpacked: it's there already", "a hard link, then a file by its name, which would write through it", links="create")
case("twice.tar", [member("a.txt", b"first"), member("a.txt", b"second")], "Clash: `a.txt` isn't unpacked: it's there already", "the same name twice")
case("case.tar", [member("Readme.txt", b"first"), member("README.TXT", b"second")], "Clash: `README.TXT` isn't unpacked: it would be the same file as `Readme.txt`", "two names that differ only in case")
case("case-dir.tar", [member("Docs/a.txt", b"first"), member("docs/b.txt", b"second")], "Clash: `docs/b.txt` isn't unpacked: it would be the same file as `Docs`", "two directories that differ only in case")
case("file-then-under.tar", [member("a", b"file"), member("a/b.txt", b"x")], "Clash: `a/b.txt` isn't unpacked: it's there already", "a file, then something under it as if it were a directory")
case("device.tar", [member("null", kind=tarfile.CHRTYPE)], "NotAllowed: `null` isn't unpacked: it's a device, a FIFO or a socket", "a character device")
case("block-device.tar", [member("disk", kind=tarfile.BLKTYPE)], "NotAllowed: `disk` isn't unpacked: it's a device, a FIFO or a socket", "a block device")
case("fifo.tar", [member("pipe", kind=tarfile.FIFOTYPE)], "NotAllowed: `pipe` isn't unpacked: it's a device, a FIFO or a socket", "a FIFO")
case("device-skipped.tar", [member("null", kind=tarfile.CHRTYPE)], "NotAllowed: `null` isn't unpacked: it's a device, a FIFO or a socket", "a device, which leaving links out doesn't leave out", links="skip")
case("setuid.tar", [member("run", b"#!/bin/sh\n", mode=0o6777)], "unpacked 1", "a setuid, setgid file anyone can write, which is unpacked without those bits")
case("long-part.tar", [member(f"a/{long_part}/b", b"x")], f"Escapes: `a/{long_part}/b` isn't unpacked: a part of its name is over 255 bytes", "a name with a part no file system takes")
case("long-name.tar", [member("/".join(["abcdefghi"] * 500), b"x")], "OverLimit: `abcdefghi/abcdefghi/", "a name over the limit")
case("bomb.tar.gz", gzip.compress(build([member("zeros", bytes(50 << 20))])), "OverLimit: it expands to more than 200 times its size", "50 MiB of zeros in 50 KiB of gzip")
case("many-bytes.tar", [member(f"{n}.txt", b"0123456789" * 100) for n in range(100)], "OverLimit: `10.txt`: it comes to more than 10000 bytes", "more bytes than allowed, all told", limits="10000 100000 200")
case("many-entries.tar", [member(f"{n}.txt", b"x") for n in range(100)], "OverLimit: `50.txt`: it has more than 50 entries", "more entries than allowed", limits="1000000 50 200")

# Numbers near the top of an int, which would overflow as they're rounded to a block or made nanoseconds.
size_record = b"28 size=9223372036854775807\n"
case("pax-size.tar", header(b"PaxHeaders/a", len(size_record), b"x") + size_record + bytes(512 - len(size_record)) + header(b"a.txt") + bytes(1024), "Invalid: `a.txt`: its extended header has a size larger than any file", "a pax size of 2^63 - 1", lists="Invalid: `a.txt`: its extended header has a size larger than any file")
case("mtime-12.tar", header(b"a.txt", mtime=b"777777777777") + bytes(1024), "unpacked 1", "a time of twelve octal digits, which is 0 as nanoseconds don't reach it", lists="f 0 0 420 a.txt")
case("mtime-binary.tar", header(b"a.txt", mtime=b"\x80" + (1 << 56).to_bytes(11, "big")) + bytes(1024), "unpacked 1", "a time of 2^56 seconds as a binary number", lists="f 0 0 420 a.txt")
# Names of 2045 parts, eight of them: 16,360 directories, which count as entries, and are held a part at a time.
deep = [member(f"{n}/" + "a/" * 2044 + "f") for n in range(8)]
case("deep.tar", deep, "OverLimit: `0/a/a/a/", "names that go through 2044 directories each, where 1000 entries are allowed", limits=f"{1 << 30} 1000 200")
case("deep-allowed.tar", deep, "unpacked 8", "the same, with the limits it's given by default")
# A megabyte of a name, 32 times, after 256 KiB that doesn't compress, so it stays under the ratio.
noise = random.Random(20261210).randbytes(1 << 18)
longnames = [member("noise.bin", noise)] + [member("a" * ((1 << 20) - 4) + f"{n:03}", b"x") for n in range(32)]
case("longnames.tar.gz", gzip.compress(build(longnames)), "OverLimit: `aaaa", "names of a megabyte, in gzip", lists="OverLimit: `aaaa")
# The same, written byte by byte: a long name that isn't UTF-8, and a `linkpath` that isn't on what isn't a link, each a megabyte, 32 times. Text made from bytes
# that aren't UTF-8 is a string for each byte while it's made, so they're measured as bytes first.
def raw(name, content=b""):
    return header(name, len(content)) + content + bytes(-len(content) % 512)


def pax(key, value):
    body = b" " + key + b"=" + value + b"\n"
    length = len(body) + 1
    while len(str(length)) + len(body) != length:
        length = len(str(length)) + len(body)
    return str(length).encode() + body


def extended(flag, content):
    return header(b"././@LongLink" if flag == b"L" else b"PaxHeaders/x", len(content), flag) + content + bytes(-len(content) % 512)


start = raw(b"noise.bin", noise)
latin = start + b"".join(extended(b"L", b"\xe9" * ((1 << 20) - 1) + b"\0") + raw(b"latin%02d" % n, b"x") for n in range(32)) + bytes(1024)
case("latinnames.tar.gz", gzip.compress(latin), "OverLimit: `latin00`: its name, or what it links to, is longer than 4096 bytes", "names of a megabyte that aren't UTF-8, in gzip", lists="OverLimit: `latin00`: its name, or what it links to, is longer than 4096 bytes")
links = start + b"".join(extended(b"x", pax(b"linkpath", b"\xe9" * ((1 << 20) - 64))) + raw(b"file%02d" % n, b"x") for n in range(32)) + bytes(1024)
case("latinlinks.tar.gz", gzip.compress(links), "OverLimit: `file00`: its name, or what it links to, is longer than 4096 bytes", "a link target of a megabyte that isn't UTF-8 on each of 32 files, in gzip", lists="OverLimit: `file00`: its name, or what it links to, is longer than 4096 bytes")
case("onelong.tar", extended(b"L", b"a" * ((1 << 20) - 1) + b"\0") + raw(b"onelong", b"x") + bytes(1024), "OverLimit: `onelong`: its name, or what it links to", "one name of a megabyte", lists="OverLimit: `onelong`: its name, or what it links to")
case("long-link.tar", [member("link", kind=SYM, link="a" * 5000)], "OverLimit: `link`: its name, or what it links to, is longer than 4096 bytes", "a link to a name of 5000 bytes", lists="OverLimit: `link`: its name, or what it links to, is longer than 4096 bytes")

good = build(plain)
case("checksum.tar", good[:1024] + b"g" + good[1025:], "Invalid: the checksum of header 2 is wrong", "a second header with a changed name and the old checksum")
case("no-end.tar", good[:2048], "Invalid: it ends without the two empty blocks a tar ends with", "one with its end cut off")
case("cut.tar", good[:600], "Invalid: `fine/a.txt`: it's cut short", "one cut in the middle of a file's last block")
case("size-lies.tar", resummed(good[:124] + b"00000777777\0" + good[136:512]) + good[512:], "Invalid: `fine/a.txt`: its content is cut short", "a file that says it's longer than the archive")
case("sparse.tar", resummed(good[:156] + b"S" + good[157:512]) + good[512:], "Unsupported: `fine/a.txt` uses a sparse file, which isn't read", "a GNU sparse file")
case("not-a-tar.tar", b"This is not a tar at all, only some text.\n" * 40, "Invalid: header 1 has a checksum that isn't a number", "text")
case("not-gzip.tar.gz", b"\x1f\x8b" + b"This is not gzip at all, only some text.\n" * 40, "Invalid: its gzip is wrong: it's compressed some way other than deflate", "text that starts as gzip does")
case("cut.tar.gz", gzip.compress(good)[:-5], "Invalid: its gzip is wrong: it ends too soon", "a gzip with its end cut off, by which time everything in it has been unpacked")

with open(f"{out}/manifest.tsv", "w") as f:
    f.writelines(manifest)
with open(f"{out}/listed.tsv", "w") as f:
    f.writelines(listed)
