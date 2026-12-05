# Python's side of tests/tar/test.sh, run with `python3 -I`:
#
#   theirs.py TREE OUT          tars of TREE made by `tarfile`, into OUT: pax, GNU, ustar, and pax in gzip
#   theirs.py --check TAR TREE  whether `tarfile` reads TAR as TREE: `same`, or what differs
#   theirs.py --stream          each entry's name and size of the tar on stdin, read as a stream
import os
import stat
import sys
import tarfile


def make(tree, out):
    for name, form in (("python-pax.tar", tarfile.PAX_FORMAT), ("python-gnu.tar", tarfile.GNU_FORMAT), ("python-ustar.tar", tarfile.USTAR_FORMAT)):
        with tarfile.open(f"{out}/{name}", "w", format=form) as t:
            for entry in sorted(os.listdir(tree)):
                t.add(os.path.join(tree, entry), entry)
    with tarfile.open(f"{out}/python.tar.gz", "w:gz") as t:
        for entry in sorted(os.listdir(tree)):
            t.add(os.path.join(tree, entry), entry)


def check(archive, tree):
    with tarfile.open(archive) as t:
        inside = {m.name: m for m in t.getmembers()}
        for folder, folders, names in os.walk(tree):
            for name in sorted(names + folders):
                path = os.path.join(folder, name)
                rel = os.path.relpath(path, tree)
                m = inside.pop(rel, None)
                if m is None:
                    return f"{rel} isn't in it"
                if os.path.islink(path):
                    if not m.issym() or m.linkname != os.readlink(path):
                        return f"{rel} isn't the link it was"
                    continue
                if os.path.isdir(path):
                    if not m.isdir():
                        return f"{rel} isn't a directory"
                    continue
                if m.islnk():
                    if not os.path.samefile(path, os.path.join(tree, m.linkname)):
                        return f"{rel} is a hard link to {m.linkname}, which is another file"
                    continue
                with open(path, "rb") as f:
                    if not m.isreg() or f.read() != t.extractfile(m).read():
                        return f"{rel} holds something else"
                st = os.stat(path)
                if stat.S_IMODE(st.st_mode) != m.mode or int(st.st_mtime) != m.mtime:
                    return f"{rel} has mode {oct(m.mode)} and time {m.mtime}"
        return f"{sorted(inside)} are in it and weren't put there" if inside else "same"


if sys.argv[1] == "--check":
    print(check(sys.argv[2], sys.argv[3]))
elif sys.argv[1] == "--stream":
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as t:
        for m in t:
            print(m.name, m.size)
else:
    make(sys.argv[1], sys.argv[2])
