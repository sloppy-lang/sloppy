# Python's side of tests/zip/test.sh, run with `python3 -I`:
#
#   theirs.py TREE OUT          zips of TREE made by `zipfile`, into OUT: deflated, stored, and with every entry as Zip64. Also two that aren't to be unpacked whole:
#                               `python-bzip2.not`, and `python-cp437.not`, whose names are each byte from 0x80 up, with what they mean in `cp437.names`
#                               and `python-many.not`, which is 70,000 small entries
#   theirs.py --count ZIP       how many entries `zipfile` finds in ZIP, and the first with a wrong checksum
#   theirs.py --check ZIP TREE  whether `zipfile` reads ZIP as TREE: `same`, or what differs
#   theirs.py --big OUT         a 5 GiB entry and a small one after it
import os
import stat
import struct
import sys
import zipfile
import zlib


def files(tree):
    for folder, _, names in sorted(os.walk(tree)):
        for name in sorted(names):
            path = os.path.join(folder, name)
            yield path, os.path.relpath(path, tree)


def make(tree, out):
    for name, method, force in (("python-deflated", zipfile.ZIP_DEFLATED, False), ("python-stored", zipfile.ZIP_STORED, False), ("python-zip64", zipfile.ZIP_DEFLATED, True)):
        with zipfile.ZipFile(f"{out}/{name}.zip", "w", method) as z:
            for path, inside in files(tree):
                info = zipfile.ZipInfo.from_file(path, inside)
                info.compress_type = method
                with open(path, "rb") as source, z.open(info, "w", force_zip64=force) as entry:
                    while piece := source.read(100000):
                        entry.write(piece)
    with zipfile.ZipFile(f"{out}/python-bzip2.not", "w", zipfile.ZIP_BZIP2) as z:
        z.writestr("lines.txt", "a line\n" * 1000)
    with zipfile.ZipFile(f"{out}/python-many.not", "w") as z:
        for n in range(70000):
            z.writestr(f"many/{n}.txt", str(n))
    # `zipfile` marks every name that isn't ASCII as UTF-8, so one with names in code page 437 is put together here.
    body, central, names = b"", b"", []
    for high in range(0x80, 0x100):
        name = bytes([0x41, high, 0x5A])
        names.append(name.decode("cp437") + "\n")
        central += struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, 20, 20, 0, 0, 0, 0x21, 0, 0, 0, len(name), 0, 0, 0, 0, 0, len(body)) + name
        body += struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, 0, 0, 0, 0x21, 0, 0, 0, len(name), 0) + name
    with open(f"{out}/python-cp437.not", "wb") as f:
        f.write(body + central + struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, 128, 128, len(central), len(body), 0))
    with open(f"{out}/cp437.names", "w", encoding="utf-8") as f:
        f.writelines(names)


def check(archive, tree):
    with zipfile.ZipFile(archive) as z:
        bad = z.testzip()
        if bad:
            return f"{bad} has a wrong checksum"
        inside = {info.filename: info for info in z.infolist()}
        for path, name in files(tree):
            info = inside.pop(name, None)
            if info is None:
                return f"{name} isn't in it"
            mode = info.external_attr >> 16
            if os.path.islink(path):
                if not stat.S_ISLNK(mode) or z.read(info).decode() != os.readlink(path):
                    return f"{name} isn't the link it was"
                continue
            with open(path, "rb") as f:
                if f.read() != z.read(info):
                    return f"{name} holds something else"
            if stat.S_IMODE(mode) != stat.S_IMODE(os.stat(path).st_mode):
                return f"{name} has mode {oct(mode)}"
            if info.file_size > 100000 and name.endswith(".txt") and info.compress_size * 2 > info.file_size:
                return f"{name} is hardly compressed"
        left = [name for name in inside if not name.endswith("/")]
        return f"{left} are in it and weren't put there" if left else "same"


def big(out):
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=1) as z:
        with z.open("big.bin", "w", force_zip64=True) as entry:
            piece = bytes(1 << 24)
            for _ in range(5 << 30 >> 24):
                entry.write(piece)
        z.writestr("after.txt", "after")


if sys.argv[1] == "--check":
    print(check(sys.argv[2], sys.argv[3]))
elif sys.argv[1] == "--count":
    with zipfile.ZipFile(sys.argv[2]) as z:
        print(len(z.infolist()), z.testzip())
elif sys.argv[1] == "--big":
    big(sys.argv[2])
else:
    make(sys.argv[1], sys.argv[2])
