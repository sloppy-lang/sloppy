"""The runtime of the kit that `--backend native` and `--backend llvm` build with, prepared for this machine (Linux, x86-64 or ARM64, with glibc or musl).

    prepare.py COMPILER_DIR OUT [--llvm WRITER] [--sanitizers asan,tsan] [--lld LD_LLD]

kit/build.sh runs it, once for each change to the runtime's or the libraries' C. It compiles them with this machine's clang,
and records what a build checks before it uses them: a stamp of the sources each part was
compiled from, the header facts of what each exports, the link command, and a manifest with every file's SHA-256. With --llvm, the
release runtime is also bitcode for that writer to inline from. With --lld, the link command names that linker and nothing else of this
machine's, for a kit carried to others (kit/build.sh with KIT_LLVM). With --sanitizers, the runtime again for each, in OUT/asan and OUT/tsan.
The runtime is also prepared again for a test program with a `sim test`, in OUT/sim, with the simulation (-DSL_SIM) and runtime/any.c;
and with each sanitizer, in OUT/asan-sim and OUT/tsan-sim.
A program's own C (`link "x.c"`) isn't prepared here: the compiler prepares it on the first build that links it.

With --target TRIPLE and --zig ZIG, the runtime for another target, one of TARGETS, into OUT (kit/build.sh --target puts it in
build/kit/TRIPLE/runtime): compiled with this machine's clang for that target against the C library's headers that zig carries, which are
copied beside OUT, in OUT/../include, for a package's own C, and linked against the C library, its startup files and compiler builtins that
zig builds for it, which are copied into OUT. zig runs here and nowhere else: a build for the target starts neither zig nor clang, but to
prepare a package's own C. Only what compiles with nothing but the C library is there: a library that needs one of this machine's (OpenSSL,
SQLite, libpq, SDL) isn't, and a program that imports it isn't built for the target.
No sanitizer or simulation is prepared for a target.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor


# This machine: its architecture, whether its C library is musl, as Alpine's is, and the triple the writer built here writes for, which
# must equal HOST_TRIPLE in kit/llvm.cpp.
ARCH = platform.machine()


def host_musl():
    try:
        return not os.confstr("CS_GNU_LIBC_VERSION")
    except (OSError, ValueError):
        return True


HOST_TRIPLE = {("x86_64", False): "x86_64-pc-linux-gnu", ("x86_64", True): "x86_64-unknown-linux-musl",
               ("aarch64", False): "aarch64-unknown-linux-gnu", ("aarch64", True): "aarch64-unknown-linux-musl"}.get((ARCH, host_musl()))
# What the runtime's stamp starts with: lab_runtime_prefix in the compiler.
HOST_STAMP = f"linux-{'arm64' if ARCH == 'aarch64' else 'amd64'}{'-musl' if host_musl() else ''}-v4"

# The kit's own ld.lld, with --lld: the link recipe is then one for other machines too (portable_recipe).
KIT_LLD = None
# With --lld or --portable, the link recipe is for other machines too: with --portable, they have a linker of their own.
PORTABLE = False
# With --pg-query, the libpg_query a program that imports `pgparse` links: the one the compiler holds, which a compiler built for another
# machine (release.sh) has built for that machine, and a kit checks against.
PG_QUERY = None

# With --target, what the runtime is prepared for: one of TARGETS, with `flags`, what clang compiles for it with, and `libc`, the C library's
# files zig built, by name. None for this machine.
TARGET = None

# The targets a kit can hold besides this machine's: zig's name, which is `--target`'s, the linker's emulation, zig's directories of the C
# library's headers in the order zig's driver searches them, and what else it defines. glibc's version is pinned, as zig's default would move.
TARGETS = {
    "x86_64-linux-musl": {"arch": "x86_64", "zig": "x86_64-linux-musl", "emulation": "elf_x86_64",
                          "include": ["x86_64-linux-musl", "generic-musl", "x86-linux-any", "any-linux-any"], "defines": []},
    "aarch64-linux-musl": {"arch": "aarch64", "zig": "aarch64-linux-musl", "emulation": "aarch64linux",
                           "include": ["aarch64-linux-musl", "generic-musl", "aarch64-linux-any", "any-linux-any"], "defines": []},
    "x86_64-linux-gnu": {"arch": "x86_64", "zig": "x86_64-linux-gnu.2.31", "emulation": "elf_x86_64",
                         "include": ["x86-linux-gnu", "generic-glibc", "x86-linux-any", "any-linux-any"],
                         "defines": ["-D__GLIBC_MINOR__=31"], "interpreter": "/lib64/ld-linux-x86-64.so.2"},
    "aarch64-linux-gnu": {"arch": "aarch64", "zig": "aarch64-linux-gnu.2.31", "emulation": "aarch64linux",
                          "include": ["aarch64-linux-gnu", "generic-glibc", "aarch64-linux-any", "any-linux-any"],
                          "defines": ["-D__GLIBC_MINOR__=31"], "interpreter": "/lib/ld-linux-aarch64.so.1"},
}


# What --target-libs has in DIR/lib. libpq.a leaves its own parts, and OpenSSL, to who links it: KIT_PQ_NEEDS in the compiler.
TARGET_LIBS = ("libssl.a", "libcrypto.a", "libsqlite3.a", "libpq.a", "libpgcommon_shlib.a", "libpgport_shlib.a")
# And what `pgparse` links, which the kit has under the name this machine's is known by.
TARGET_PG_QUERY = "libpg_query.a"
# What --gooey-libs has in DIR/lib for std/gooey, in the order a program links them. libwayland-client.so has only the names of what's in the
# desktop's, which a program loads as it starts, while SDL, in the program, loads the rest of what it finds there.
GOOEY_LIBS = ("libSDL3_ttf.a", "libSDL3.a", "libfreetype.a", "libharfbuzz.a", "libpng16.a", "libz.a", "libwayland-client.so")


def lacks_libs():
    """Whether this is for a target with none of the libraries the compiler links besides the C library."""
    return bool(TARGET) and not TARGET["libs"]


def target_setup(triple, zig, out, libs=None):
    """Copies zig's headers of the C library for `triple` to OUT/../include, has zig build the C library, its startup files and builtins, and
    gives what TARGET holds. The files are found as zig's linker is given them (--verbose-link), and copied by name."""
    if triple not in TARGETS:
        raise SystemExit(f"no target {triple}; there's {', '.join(TARGETS)}")
    spec = TARGETS[triple]
    # `zig env` is ZON from 0.14 and JSON before.
    found = re.search(r'[."]lib_dir"?\s*[:=]\s*"([^"]+)"', subprocess.check_output([zig, "env"], text=True))
    if not found:
        raise SystemExit(f"{zig} env says no lib_dir")
    lib = Path(found.group(1))
    include = out.parent / "include"
    shutil.rmtree(include, ignore_errors=True)
    for name in spec["include"]:
        shutil.copytree(lib / "libc" / "include" / name, include / name)
    flags = [f"--target={triple}", "-nostdlibinc", *(f"-isystem{include / name}" for name in spec["include"]), *spec["defines"]]
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        (work / "c.c").write_text("int main(void) { return 0; }\n")
        said = subprocess.run([zig, "build-exe", "-lc", "-target", spec["zig"], "-OReleaseSmall", "--verbose-link",
                               f"-femit-bin={work / 'c'}", str(work / "c.c")], cwd=work, capture_output=True, text=True)
        if said.returncode:
            raise SystemExit(f"zig couldn't build for {triple}:\n{said.stderr}")
        line = next((l for l in said.stderr.splitlines() if f"{work / 'c'} " in l + " " and "ld.lld" in l), None)
        if not line:
            raise SystemExit(f"zig's link for {triple} wasn't seen:\n{said.stderr}")
        files = [w for w in shlex.split(line) if os.path.isabs(w) and Path(w).is_file() and not Path(w).is_relative_to(work)
                 and (w.endswith((".o", ".a")) or ".so" in Path(w).name)]
        files = [w for w in files if Path(w).name != "c.o"]
    names = [Path(f).name for f in files]
    if len(set(names)) != len(names) or not {"crt1.o", "libcompiler_rt.a"} <= set(names):
        raise SystemExit(f"unexpected files in zig's link for {triple}: {files}")
    found = {"triple": triple, "flags": flags, "libc": dict(zip(names, files)), "include_dir": include, "libs": None, "gooey": None, **spec}
    licenses = out.parent / "licenses"
    shutil.rmtree(licenses, ignore_errors=True)
    if triple.endswith("musl"):
        licenses.mkdir()
        shutil.copyfile(Path(subprocess.check_output([zig, "env"], text=True).split('.lib_dir = "')[1].split('"')[0]) / "libc" / "musl" / "COPYRIGHT",
                        licenses / "musl.txt")
    if libs:
        # Static libraries built for the target, OpenSSL's, SQLite's and libpq's, which what needs them is compiled against and a program links.
        missing = [name for name in (*TARGET_LIBS, TARGET_PG_QUERY) if not (libs / "lib" / name).is_file()]
        if missing:
            raise SystemExit(f"{libs}/lib has no {', '.join(missing)}")
        found["libs"] = libs
        shutil.copytree(libs / "licenses", licenses, dirs_exist_ok=True)
        # Their headers go in the kit too, after the C library's, for a package's own C that includes them.
        shutil.copytree(libs / "include", include / "libs")
        flags.append(f"-isystem{include / 'libs'}")
    return found


def link_recipe(clang, work, sanitize=None, static=False):
    # Ask once for the local CRT, interpreter and library search paths. Use
    # the runtime object as the marker for all the inputs at application time.
    obj, output = str(work / "runtime.o"), str(work / "program")
    flags = ["-fuse-ld=lld", f"--ld-path={KIT_LLD}"] if KIT_LLD else ["-fuse-ld=lld"] if shutil.which("ld.lld") else []
    if sanitize:
        flags += SANITIZERS[sanitize]["link"]
    if static:
        # `--static`: -static-pie, with this machine's libc.a.
        flags += ["-static-pie"]
    trace = subprocess.run([clang, *flags, "-###", "-o", output, obj, "-lm"],
                           check=True, capture_output=True, text=True)
    commands = [shlex.split(line) for line in trace.stderr.splitlines()
                if line.lstrip().startswith('"')]
    if len(commands) != 1 or "error:" in trace.stderr:
        raise SystemExit(f"expected one linker invocation:\n{trace.stderr}")
    args = commands[0]
    linker = shutil.which(args[0])
    if not linker or not os.path.isabs(linker) or Path(linker).name not in ("ld", "ld.lld"):
        raise SystemExit(f"expected ld.lld or ld, got {args[0]}")
    args[0] = linker
    names = {Path(arg).name for arg in args}
    if (not {"aarch64linux" if ARCH == "aarch64" else "elf_x86_64", "-lc", "-lm", "--no-dynamic-linker" if static else "-dynamic-linker", "crti.o", "crtn.o"} <= names
            or not names.intersection(("rcrt1.o",) if static else ("crt1.o", "Scrt1.o"))
            or args.count(obj) != 1 or args.count(output) != 1
            or args.count("-o") != 1 or args[args.index(output) - 1] != "-o"):
        raise SystemExit(f"unexpected Linux link command: {args}")
    for arg in args:
        if not arg or arg.startswith(("@", "-Wl,")) or "\n" in arg or "\r" in arg:
            raise SystemExit(f"unsupported linker argument: {arg!r}")
        if os.path.isabs(arg) and arg != output and not Path(arg).exists():
            raise SystemExit(f"missing linker input: {arg}")
    args[args.index(obj)] = "@OBJECTS@"
    args[args.index(output)] = "@OUTPUT@"
    if sanitize:
        args = sanitizer_runtime(clang, work, args)
    if PORTABLE:
        args = portable_recipe(args)
    return "\n".join(args) + "\n"


def target_recipe():
    """The link for a target, from what zig linked its program with: a musl program is static, and a glibc one has its interpreter. The
    C library's files are the kit's, as @RUNTIME@/NAME; libraries a program names (-lm) are found in the kit too, as musl's libc.a has
    them all, and glibc's are there by the names zig gave them."""
    linker = "@LLD@" if KIT_LLD else shutil.which("ld.lld")
    if not linker:
        raise SystemExit("a kit for another target is linked with ld.lld, and there's none here")
    libc = TARGET["libc"]
    args = [linker, "-m", TARGET["emulation"], "--build-id", "--eh-frame-hdr", "-z", "now"]
    if "interpreter" in TARGET:
        args += ["-dynamic-linker", TARGET["interpreter"]]
    else:
        args += ["-static"]
    args += ["-o", "@OUTPUT@", "@RUNTIME@/crt1.o", "@OBJECTS@", "-L@RUNTIME@"]
    shared = [name for name in libc if ".so" in name]
    if shared:
        args += ["--as-needed", *(f"@RUNTIME@/{name}" for name in shared), "--no-as-needed"]
    archives = [name for name in libc if name.endswith(".a")]
    args += ["--start-group", *(f"@RUNTIME@/{name}" for name in archives), "--end-group"]
    return "\n".join(args) + "\n"


def target_libc(work):
    """The target's C library files, copied in, with what a program finds by -lNAME, and libc.functions: every function they define, which
    a system header's prepared facts say a program can call."""
    names = []
    for name, path in TARGET["libc"].items():
        if name == "crt1.o" or name.endswith(".a") or ".so" in name:
            shutil.copyfile(path, work / name)
            names.append(name)
    # -lm, -lpthread, -ldl and -lrt are in musl's libc.a; with glibc, they're its stubs by their plain names.
    for lib in ("m", "pthread", "dl", "rt"):
        stub = next((n for n in names if n.startswith(f"lib{lib}.so.")), None)
        target = work / f"lib{lib}.so" if stub else work / f"lib{lib}.a"
        if stub:
            target.write_text(f"INPUT({stub})\n")
        else:
            subprocess.run(["ar", "rcsD", target.name], cwd=work, check=True)
        names.append(target.name)
    defined = set()
    for name in names:
        if name.endswith(".a") and name not in ("libm.a", "libpthread.a", "libdl.a", "librt.a") or ".so." in name:
            text = subprocess.check_output(["nm", "-D" if ".so" in name else "-g", "--defined-only", "-P", work / name], text=True,
                                           stderr=subprocess.DEVNULL)
            # A glibc stub's names have their version after an `@`, as c_libraries in the compiler drops it.
            defined |= {w[0].split("@")[0] for w in map(str.split, text.splitlines()) if len(w) > 1 and w[1] in ("T", "W", "i")}
    (work / "libc.functions").write_text("".join(f"{name}\n" for name in sorted(defined)))
    # What a package's own C is prepared with for the target, with @INCLUDE@ for the kit's headers, wherever it is (lab_ir_target_flags).
    include = str(TARGET["include_dir"])
    (work / "cflags.txt").write_text("".join(flag.replace(include, "@INCLUDE@") + "\n" for flag in TARGET["flags"]))
    return [*names, "libc.functions", "cflags.txt"]


# What a portable recipe names by where it is on the machine that links (src/backend_kit_link.odin): the C library's startup files, and GCC's.
LIBC_FILES = {"Scrt1.o", "crt1.o", "rcrt1.o", "crti.o", "crtn.o"}
GCC_FILES = {"crtbeginS.o", "crtendS.o", "crtbegin.o", "crtend.o"}


def portable_recipe(args):
    """The recipe with nothing of this machine's in it, for a kit carried to others: the kit's own linker as @LLD@, or the machine's as @LD@, the C library's and
    GCC's startup files as @LIBC@/NAME and @GCC@/NAME, and the -L directories as one @LIBDIRS@, which a build finds where it links, as
    a C compiler's driver does. The program interpreter is the ABI's, and stays."""
    out = ["@LLD@" if KIT_LLD else "@LD@"]
    for i, arg in enumerate(args[1:], 1):
        if arg.startswith("-L"):
            if "@LIBDIRS@" not in out:
                out.append("@LIBDIRS@")
        elif not os.path.isabs(arg) or args[i - 1] == "-dynamic-linker":
            out.append(arg)
        elif Path(arg).name in LIBC_FILES:
            out.append("@LIBC@/" + Path(arg).name)
        elif Path(arg).name in GCC_FILES:
            out.append("@GCC@/" + Path(arg).name)
        else:
            raise SystemExit(f"the link names {arg}, which a kit for other machines can't name")
    return out


# What a sanitized runtime is compiled and linked with, for `--sanitize` and `--tsan`,
# with line tables, so a report says where in the runtime's C it was.
SANITIZERS = {
    "asan": {"compile": ["-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-fno-sanitize-recover=undefined", "-g1"],
             "link": ["-fsanitize=address,undefined"]},
    "tsan": {"compile": ["-fsanitize=thread", "-fno-omit-frame-pointer", "-g1"],
             "link": ["-fsanitize=thread"]},
}


def sanitizer_runtime(clang, work, args):
    """compiler-rt's archives and their symbol lists, copied from clang's resource directory into the kit, and the link's
    arguments made to name the copies as @RUNTIME@/NAME, which a build reads as the kit's runtime directory. With ASan and
    UBSan, clang links only ASan's runtime, which carries UBSan's handlers too."""
    resource = Path(subprocess.check_output([clang, "-print-resource-dir"], text=True).strip()).resolve()
    copied, out = [], []
    for arg in args:
        option, eq, value = arg.partition("=") if arg.startswith("--") else ("", "", arg)
        path = Path(value)
        if path.is_absolute() and path.resolve().is_relative_to(resource):
            if not path.name.startswith("libclang_rt."):
                raise SystemExit(f"unexpected sanitizer runtime file: {arg}")
            shutil.copyfile(path, work / path.name)
            copied.append(path.name)
            value = "@RUNTIME@/" + path.name
        out.append(option + eq + value)
    if not copied:
        raise SystemExit(f"the sanitizer's link names no compiler-rt archive: {args}")
    (work / "sanitizer-runtime.txt").write_text("".join(f"{name}\n" for name in copied))
    return out


def prepare_sanitized(compiler, out, kinds, llvm=None):
    """The runtime again for each of `kinds`, as OUT/KIND. With a sanitizer (asan, tsan), every object is compiled with it,
    tests.o too, with the link recipe of `clang -fsanitize=...` and compiler-rt copied in; a build with `--sanitize` or
    `--tsan` reads OUT/asan or OUT/tsan. `sim`, `asan-sim` and `tsan-sim` are the same with the simulation, -DSL_SIM, for a test
    program with a `sim test`, and with runtime/any.c as any.o. Each is a runtime of its
    own, with its own manifest and stamps. The plain `sim` has the release runtime as bitcode too, for `--release`."""
    for kind in kinds:
        if variant_parts(kind) is None:
            raise SystemExit(f"unknown variant {kind}; expected asan, tsan, sim, asan-sim or tsan-sim")
    with ThreadPoolExecutor(max_workers=len(kinds)) as pool:
        for done in [pool.submit(prepare, compiler, out / kind, llvm if kind == "sim" else None, kind) for kind in kinds]:
            done.result()
    return [f"{kind}/artifacts.sha256" for kind in kinds]


def variant_parts(kind):
    """A variant's sanitizer, or None, and whether it has the simulation; None for a kind there's no such variant of."""
    if kind is None:
        return None, False
    sanitizer, _, sim = kind.partition("-") if kind != "sim" else ("", "", "sim")
    if sim not in ("", "sim") or sanitizer not in ("", *SANITIZERS):
        return None
    return sanitizer or None, sim == "sim"


def functions(obj):
    text = subprocess.check_output(["nm", "-g", "--defined-only", "-P", obj], text=True)
    # An archive's members each have a line of their own first, `zstd.a[sl_zstd.o]:`.
    return {words[0] for words in map(str.split, text.splitlines()) if len(words) > 1 and words[1] in ("T", "W")}


def header_abi(clang, flags, header, prefix, exported):
    """Record the header's prototypes independently of the Sloppy declarations."""
    text = subprocess.check_output([clang, *flags, "-fsyntax-only", "-Xclang", "-ast-dump=json",
                                    "-Xclang", f"-ast-dump-filter={prefix}", header], text=True)
    decoder = json.JSONDecoder()
    entries = {}
    # A filtered dump is a sequence of JSON objects, one per declaration.
    while text := text.lstrip():
        node, end = decoder.raw_decode(text)
        text = text[end:]
        if node["kind"] != "FunctionDecl" or not node["name"].startswith(prefix):
            continue
        name = node["name"]
        if name not in exported:
            continue
        result, params = node["type"]["qualType"].replace("_Bool", "bool").split("(", 1)
        signature = result.strip() + "(" + params
        if entries.setdefault(name, signature) != signature:
            raise SystemExit(f"conflicting prototypes for {name}")
    if not entries:
        raise SystemExit(f"no {prefix} prototypes in {header}")
    return "".join(f"{name} {sig}\n" for name, sig in sorted(entries.items()))


def prepare_sqlite(compiler, work, clang, flags):
    # The engine and its shared helpers are header-only. Give file-scope
    # functions external linkage once. Keep
    # local statics intact. No program, schema or query enters this unit.
    runtime = compiler / "runtime"
    headers = [runtime / name for name in ("sloppy_sqlite.h", "sloppy_db.h")]
    unit = work / "sqlite.c"
    unit.write_text('#include <math.h>\n#include "sloppy.h"\n' + "".join(
        f'\n#line 1 "{path.name}"\n' + path.read_text().replace("\nstatic ", "\n").replace("\ninline ", "\n")
        for path in headers))
    extension = runtime / "sl_sqlite_decimal.c"
    subprocess.run([clang, *flags, "-c", extension, "-o", "sqlite-extension.o"], cwd=work, check=True)
    outputs = ["sqlite-extension.o", "sqlite.id", "sqlite-notify.id"]
    variants = {}
    for driver, extra in (("sqlite", []), ("sqlite-tasks", ["-DSLOPPY_USES_TASKS", "-fstack-clash-protection"])):
        for suffix, defines in (("", []), ("-decimal", ["-DSL_SQLITE_DECIMAL"]),
                                ("-notify", ["-DSLOPPY_USES_NOTIFY"]),
                                ("-notify-decimal", ["-DSLOPPY_USES_NOTIFY", "-DSL_SQLITE_DECIMAL"])):
            options = [*flags, "-I", runtime, *extra, *defines]
            name = driver + suffix + ".o"
            subprocess.run([clang, *options, "-c", unit, "-o", name], cwd=work, check=True)
            outputs.append(name)
            exported = functions(work / name)
            # Only the task driver exports the hub API. Intersect the
            # decimal variants within each compatible group.
            abi = driver + "-notify.abi" if suffix.startswith("-notify") else "sqlite.abi"
            variants.setdefault(abi, []).append({line for prefix in ("sl_sqlite_", "sl_db_")
                                                 for line in header_abi(clang, options, unit, prefix, exported).splitlines()})
    # PostgreSQL alone, and both engines in one program. With both, the
    # shared header asks each connection which engine it is for.
    pq = [] if TARGET else subprocess.check_output(["pkg-config", "--cflags", "libpq"], text=True).split()
    for engines, names in (("pg", ("sloppy_pg.h", "sloppy_db.h")),
                           ("pg-sqlite", ("sloppy_pg.h", "sloppy_sqlite.h", "sloppy_db.h"))):
        unit = work / f"{engines}.c"
        unit.write_text('#include <math.h>\n#include "sloppy.h"\n' + "".join(
            f'\n#line 1 "{name}"\n' + (runtime / name).read_text().replace("\nstatic ", "\n").replace("\ninline ", "\n")
            for name in names))
        prefixes = ("sl_pg_", "sl_sqlite_", "sl_db_") if engines == "pg-sqlite" else ("sl_pg_", "sl_db_")
        decimals = (("", []), ("-decimal", ["-DSL_SQLITE_DECIMAL"])) if engines == "pg-sqlite" else (("", []),)
        drivers = [(engines, []), (engines + "-tasks", ["-DSLOPPY_USES_TASKS", "-fstack-clash-protection"])]
        if engines == "pg":
            # `import std/notify` on PostgreSQL alone: a listening connection needs tasks.
            drivers.append(("pg-tasks-notify", ["-DSLOPPY_USES_TASKS", "-fstack-clash-protection", "-DSLOPPY_USES_NOTIFY"]))
        for driver, extra in drivers:
            for suffix, defines in decimals:
                options = [*flags, *pq, "-I", runtime, *extra, *defines]
                name = driver + suffix + ".o"
                subprocess.run([clang, *options, "-c", unit, "-o", name], cwd=work, check=True)
                outputs.append(name)
                exported = functions(work / name)
                variants.setdefault(("pg-tasks-notify" if driver == "pg-tasks-notify" else engines) + ".abi", []).append(
                    {line for prefix in prefixes for line in header_abi(clang, options, unit, prefix, exported).splitlines()})
    for abi, group in variants.items():
        (work / abi).write_text("".join(line + "\n" for line in sorted(set.intersection(*group))))
        outputs.append(abi)
    def digests(paths):
        return [hashlib.sha256(path.read_bytes()).hexdigest() for path in paths]
    prelude = [compiler / "src" / f"prelude_{name}.slop" for name in ("sql", "engine")]
    sqlite_parts = digests([*headers, *prelude, compiler / "src/prelude_sqlite.slop", extension])
    pg_parts = digests([runtime / "sloppy_pg.h", compiler / "src/prelude_pg.slop", compiler / "src/prelude_pg_constraints.slop"])
    (work / "pg.id").write_text(":".join([(work / "tasks.id").read_text(), *digests([runtime / "sloppy_db.h", *prelude]), *pg_parts]))
    (work / "pg-sqlite.id").write_text(":".join([(work / "tasks.id").read_text(), *sqlite_parts, *pg_parts]))
    (work / "pg-notify.id").write_text(":".join([(work / "pg.id").read_text(), *digests(
        [compiler / "lib/notify.slop", compiler / "lib/notify_postgres.slop"])]))
    outputs.extend(("pg.id", "pg-sqlite.id", "pg-notify.id"))
    stamp = [(work / "tasks.id").read_text(), *sqlite_parts]
    (work / "sqlite.id").write_text(":".join(stamp))
    stamp.extend(hashlib.sha256(path.read_bytes()).hexdigest() for path in
                 (compiler / "src/prelude_sqlite_notify.slop", compiler / "lib/notify.slop",
                  compiler / "lib/notify_sqlite.slop"))
    (work / "sqlite-notify.id").write_text(":".join(stamp))
    return outputs


def artifact_manifest(work, names):
    """A SHA-256 for each file. A build checks each one it links against it, and knows the whole runtime by the manifest's own SHA-256."""
    return "".join(f"{name} {hashlib.sha256((work / name).read_bytes()).hexdigest()}\n"
                   for name in sorted(names))



ZSTD_HEADERS = """
zstd.h zstd_errors.h common/allocations.h common/bits.h common/bitstream.h
common/compiler.h common/cpu.h common/debug.h common/error_private.h common/fse.h
common/huf.h common/mem.h common/portability_macros.h common/xxhash.h common/zstd_deps.h
common/zstd_internal.h common/zstd_trace.h compress/clevels.h compress/hist.h
compress/zstd_compress_internal.h compress/zstd_compress_literals.h
compress/zstd_compress_sequences.h compress/zstd_compress_superblock.h compress/zstd_cwksp.h
compress/zstd_double_fast.h compress/zstd_fast.h compress/zstd_lazy.h compress/zstd_ldm_geartab.h
compress/zstd_ldm.h compress/zstd_opt.h compress/zstd_preSplit.h decompress/zstd_ddict.h
decompress/zstd_decompress_block.h decompress/zstd_decompress_internal.h
""".split()
ZSTD_DECODER_C = """
common/entropy_common common/error_private common/fse_decompress common/xxhash
common/zstd_common decompress/huf_decompress decompress/zstd_ddict
decompress/zstd_decompress_block decompress/zstd_decompress
""".split()
ZSTD_ENCODER_C = """
compress/fse_compress compress/hist compress/huf_compress compress/zstd_compress
compress/zstd_compress_literals compress/zstd_compress_sequences compress/zstd_compress_superblock
compress/zstd_double_fast compress/zstd_fast compress/zstd_lazy compress/zstd_ldm
compress/zstd_opt compress/zstd_preSplit
""".split()
ZSTD_FLAGS = ["-fvisibility=hidden", "-fstack-clash-protection", "-DZSTDLIB_VISIBLE=",
              "-DZSTDERRORLIB_VISIBLE=", "-DZSTD_DISABLE_ASM", "-DDYNAMIC_BMI2=0",
              "-DHUF_FORCE_DECOMPRESS_X1", "-DZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT",
              "-DZSTD_STRIP_ERROR_STRINGS", "-DZSTD_LEGACY_SUPPORT=0", "-DZSTD_NO_TRACE"]
# What's built one way or the other by the levels a program asks for, and the defines
# for levels up to 4.
ZSTD_BY_LEVELS = ["compress/zstd_compress", "compress/zstd_lazy", "compress/zstd_opt", "compress/zstd_ldm"]
ZSTD_LOW_LEVELS = [f"-DZSTD_EXCLUDE_{name}_BLOCK_COMPRESSOR" for name in ("GREEDY", "LAZY", "LAZY2", "BTLAZY2", "BTOPT", "BTULTRA")]
BROTLI_HEADERS = """
include/brotli/decode.h include/brotli/port.h include/brotli/shared_dictionary.h
include/brotli/types.h common/constants.h common/context.h common/dictionary.h
common/platform.h common/shared_dictionary_internal.h common/static_init.h
common/transform.h common/version.h dec/bit_reader.h dec/huffman.h dec/prefix.h
dec/prefix_inc.h dec/state.h dec/static_init.h
""".split()
BROTLI_DECODER_C = """
common/constants common/context common/dictionary common/platform common/shared_dictionary
common/transform dec/bit_reader dec/decode dec/huffman dec/prefix dec/state dec/static_init
""".split()
BROTLI_FLAGS = ["-fvisibility=hidden", "-fstack-clash-protection",
                "-DBROTLI_EXTERNAL_DICTIONARY_DATA"]
ON_TASKS = ["-DSLOPPY_USES_TASKS", "-fstack-clash-protection"]


def prepare_codecs(compiler, work, clang, flags, digests, tasks):
    lib, sources = compiler / "lib", compiler / "runtime"
    gen, parts = work / "gen", work / "parts"
    gen.mkdir()
    parts.mkdir()
    linker = shutil.which("ld.lld") or shutil.which("ld")
    if not linker:
        raise SystemExit("preparing zstd and brotli needs ld.lld or ld")
    prepared = []

    def copy_c(source, target):
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)

    def compile_obj(source, obj, options):
        obj.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([clang, *flags, *options, "-c", source, "-o", obj], cwd=work, check=True)

    # zstd: decoder and all-level encoder, with the same vendored sources and flags as the compiler.
    for rel in ZSTD_HEADERS:
        copy_c(lib / "zstd" / rel, gen / "zstd" / rel)
    zobjs = []
    for stem in (lib / "sl_zstd.c", lib / "sl_zstd_enc.c"):
        obj = parts / f"{stem.stem}.o"
        compile_obj(stem, obj, [*ON_TASKS, "-I", gen, "-I", sources])
        zobjs.append(obj)
    by_levels = {"all": [], "low": []}
    for rel in ZSTD_DECODER_C + ZSTD_ENCODER_C:
        src = gen / "zstd" / f"{rel}.c"
        copy_c(lib / "zstd" / f"{rel}.c", src)
        if rel in ZSTD_BY_LEVELS:
            # Built twice, and a program links one or the other: for every level, and without the match finders above level 4.
            for variant, extra in (("all", []), ("low", ZSTD_LOW_LEVELS)):
                obj = parts / variant / f"zstd_{rel.replace('/', '_')}.o"
                compile_obj(src, obj, [*ZSTD_FLAGS, *extra, "-I", gen])
                by_levels[variant].append(obj)
            continue
        obj = parts / f"zstd_{rel.replace('/', '_')}.o"
        compile_obj(src, obj, [*ZSTD_FLAGS, "-I", gen])
        zobjs.append(obj)
    # An archive, not one object, so the linker takes only what the program reaches: a program that only decodes links none of the
    # encoder.
    ar = shutil.which("llvm-ar") or shutil.which("ar")
    if not ar:
        raise SystemExit("preparing zstd needs ar or llvm-ar")
    subprocess.run([ar, "rcsD", "zstd.a", *map(str, zobjs)], cwd=work, check=True)
    for variant, objs in by_levels.items():
        subprocess.run([ar, "rcsD", f"zstd-{variant}.a", *map(str, objs)], cwd=work, check=True)
    zstd_digest = hashlib.sha256()
    for path in [lib / "sl_zstd_enc.c"] + [lib / "zstd" / h for h in ZSTD_HEADERS] + \
                [lib / "zstd" / f"{c}.c" for c in ZSTD_DECODER_C + ZSTD_ENCODER_C]:
        zstd_digest.update(path.read_bytes())
    zstd_stamp = [*digests[:3], *tasks,
                  *(hashlib.sha256(part.read_bytes()).hexdigest()
                    for part in (lib / "zstd.slop", lib / "sl_zstd.c", lib / "sl_zstd.h")),
                  zstd_digest.hexdigest()]
    (work / "zstd.id").write_text(":".join(zstd_stamp))
    exported = functions(work / "zstd.a")
    (work / "zstd.abi").write_text("".join(
        header_abi(clang, [*flags, "-I", sources], lib / "sl_zstd.h", prefix, exported)
        for prefix in ("sl_zstd_", "sl_unzstd_")))
    prepared.extend(("zstd.a", "zstd-all.a", "zstd-low.a", "zstd.abi", "zstd.id"))

    # brotli: the decoder and its gzip-compressed dictionary, in the compiler's cache layout.
    for rel in BROTLI_HEADERS:
        out_rel = rel[len("include/"):] if rel.startswith("include/") else rel
        copy_c(lib / "brotli" / rel, gen / "brotli" / out_rel)
    brobjs = []
    src = lib / "sl_brotli.c"
    obj = parts / "sl_brotli.o"
    # sl_brotli.c includes "brotli/decode.h", which is found among the copies, whatever brotli this machine has.
    compile_obj(src, obj, [*ON_TASKS, "-I", gen, "-I", sources, "-I", gen / "brotli"])
    brobjs.append(obj)
    for rel in BROTLI_DECODER_C:
        src = gen / "brotli" / f"{rel}.c"
        copy_c(lib / "brotli" / f"{rel}.c", src)
        obj = parts / f"brotli_{rel.replace('/', '_')}.o"
        compile_obj(src, obj, [*BROTLI_FLAGS, "-I", gen, "-I", gen / "brotli"])
        brobjs.append(obj)
    # Put the bytes and their x86-64 size_t directly in read-only data.
    shutil.copyfile(lib / "brotli" / "dictionary.gz", gen / "dictionary.gz")
    obj = parts / "dictionary_gz.o"
    subprocess.run([clang, *([f"--target={TARGET['triple']}"] if TARGET else []), "-x", "assembler", "-c", "-", "-o", obj], cwd=gen, check=True, text=True, input="""
.section .rodata
.globl sl_brotli_dictionary_gz, sl_brotli_dictionary_gz_size
sl_brotli_dictionary_gz:
.incbin "dictionary.gz"
.Lend:
.balign 8
sl_brotli_dictionary_gz_size:
.quad .Lend - sl_brotli_dictionary_gz
.section .note.GNU-stack,"",@progbits
""".replace("@progbits", "%progbits" if (TARGET["arch"] if TARGET else ARCH) == "aarch64" else "@progbits"))
    brobjs.append(obj)
    subprocess.run([linker, "-r", "-o", "brotli.o", *map(str, brobjs)], cwd=work, check=True)
    brotli_digest = hashlib.sha256()
    for path in [lib / "brotli" / h for h in BROTLI_HEADERS] + \
                [lib / "brotli" / f"{c}.c" for c in BROTLI_DECODER_C] + \
                [lib / "brotli" / "dictionary.gz"]:
        brotli_digest.update(path.read_bytes())
    brotli_stamp = [*digests[:3], *tasks,
                    *(hashlib.sha256(part.read_bytes()).hexdigest()
                      for part in (lib / "brotli.slop", lib / "sl_brotli.c", lib / "sl_brotli.h")),
                    brotli_digest.hexdigest()]
    (work / "brotli.id").write_text(":".join(brotli_stamp))
    exported = functions(work / "brotli.o")
    (work / "brotli.abi").write_text("".join(
        header_abi(clang, [*flags, "-I", sources], lib / "sl_brotli.h", prefix, exported)
        for prefix in ("sl_brotli_", "sl_unbrotli_")))
    prepared.extend(("brotli.o", "brotli.abi", "brotli.id"))
    # Keep intermediates out of the artifact manifest.
    shutil.rmtree(gen)
    shutil.rmtree(parts)
    return prepared

GOOEY_FONTS = ("Geist-Regular.ttf", "Geist-Medium.ttf", "JetBrainsMonoNL-Regular.ttf", "JetBrainsMonoNL-Medium.ttf")
GOOEY_PKGS = ("sdl3", "sdl3-ttf", "wayland-client")


def gooey_available():
    """Gooey needs SDL3, SDL3_ttf and Wayland's headers. Without them the kit has no gooey, and a build that imports it is refused, as
    the C backend's would fail to compile."""
    scanner, pkg_config = shutil.which("wayland-scanner"), shutil.which("pkg-config")
    if not scanner or not pkg_config or subprocess.run([pkg_config, "--exists", *GOOEY_PKGS, "wayland-protocols"]).returncode != 0:
        print("kit: no SDL3, SDL3_ttf or Wayland headers here, so the kit leaves out std/gooey", flush=True)
        return False
    return True


def prepare_gooey(compiler, work, clang, flags, digests, tasks):
    """Gooey and the parts the compiler builds beside it, as one object."""
    lib = compiler / "lib"
    gen, parts = work / "gooey-gen", work / "gooey-parts"
    gen.mkdir()
    parts.mkdir()
    linker = str(KIT_LLD) if KIT_LLD else shutil.which("ld.lld") or shutil.which("ld")
    scanner, pkg_config = shutil.which("wayland-scanner"), shutil.which("pkg-config")
    if not linker or not scanner or not pkg_config:
        raise SystemExit("preparing gooey needs ld, wayland-scanner and pkg-config")
    # The same files, in the same order, as the compiler's gooey stamp.
    extras = ["clay.h", "nanosvg.h", "nanosvgrast.h", "wlr-layer-shell-unstable-v1.xml", *GOOEY_FONTS]
    for name in extras:
        shutil.copyfile(lib / name, gen / name)
    shutil.copyfile(lib / "gooey.h", gen / "gooey.h")
    (gen / "clay_impl.c").write_text("#define CLAY_DISABLE_SIMD\n#define CLAY_IMPLEMENTATION\n#include \"clay.h\"\n")
    (gen / "nanosvg_impl.c").write_text("#define NANOSVG_IMPLEMENTATION\n#include \"nanosvg.h\"\n"
                                        "#define NANOSVGRAST_IMPLEMENTATION\n#include \"nanosvgrast.h\"\n")
    data = subprocess.check_output([pkg_config, "--variable=pkgdatadir", "wayland-protocols"], text=True).strip()
    layer = gen / "wlr-layer-shell-unstable-v1.xml"
    xdg = Path(data) / "stable/xdg-shell/xdg-shell.xml"
    viewporter = Path(data) / "stable/viewporter/viewporter.xml"
    for kind, xml, output in (("client-header", layer, "wlr-layer-shell-client.h"),
                              ("private-code", layer, "layer-shell.c"),
                              ("private-code", xdg, "xdg-shell.c"),
                              ("client-header", viewporter, "viewporter-client.h"),
                              ("private-code", viewporter, "viewporter.c")):
        subprocess.run([scanner, kind, xml, gen / output], check=True)
    if TARGET:
        held = TARGET["gooey"]
        answer = [f"-I{held / 'include'}", f"-I{held / 'wayland'}", *(f"-l{name[3:].rsplit('.', 1)[0]}" for name in GOOEY_LIBS), "-lpthread", "-ldl"]
        for name in GOOEY_LIBS:
            shutil.copyfile(held / "lib" / name, work / name)
    else:
        answer = subprocess.check_output([pkg_config, "--cflags", "--libs", *GOOEY_PKGS], text=True).split()
    cflags = [flag for flag in answer if flag.startswith(("-I", "-D"))]
    libs = []
    for flag in answer:
        if flag == "-pthread":
            flag = "-lpthread"
        if flag.startswith("-l") and flag != "-lm" and flag not in libs:
            libs.append(flag)
        elif flag.startswith("-L"):
            # The application link has only the system recipe's search path.
            raise SystemExit(f"gooey's libraries need a search path the linker recipe lacks: {flag}")
    if not any(flag == "-lSDL3" for flag in libs):
        raise SystemExit(f"unexpected pkg-config answer for gooey: {answer}")
    # As the compiler builds a library's C: gnu11, -O2, sections, its cache first on the include path.
    options = [*flags, "-w", "-I", gen, *cflags]
    objs = []
    for source in (lib / "gooey.c", gen / "clay_impl.c", gen / "nanosvg_impl.c",
                   gen / "layer-shell.c", gen / "xdg-shell.c", gen / "viewporter.c"):
        obj = parts / f"{source.stem}.o"
        subprocess.run([clang, *options, "-c", source, "-o", obj], cwd=gen, check=True)
        objs.append(obj)
    subprocess.run([linker, "-r", "-o", "gooey.o", *map(str, objs)], cwd=work, check=True)
    digest = hashlib.sha256()
    for name in extras:
        digest.update((lib / name).read_bytes())
    stamp = [*digests[:3], *tasks,
             *(hashlib.sha256((lib / name).read_bytes()).hexdigest() for name in ("gooey.slop", "gooey.c", "gooey.h")),
             digest.hexdigest()]
    (work / "gooey.id").write_text(":".join(stamp))
    (work / "gooey.link").write_text("".join(f"{flag}\n" for flag in libs))
    exported = functions(work / "gooey.o")
    (work / "gooey.abi").write_text(header_abi(clang, [*flags, *cflags], lib / "gooey.h", "gooey_", exported))
    shutil.rmtree(gen)
    shutil.rmtree(parts)
    return ["gooey.o", "gooey.abi", "gooey.id", "gooey.link", *(GOOEY_LIBS if TARGET else ())]


def promote_runtime(llvm, clang, flags, source, work):
    """The release runtime as bitcode a writer can inline from, and its object made from that."""
    import ctypes
    # For this machine, the triple the writer writes for, which a clang configured for another vendor (LLVM's own release says `unknown`,
    # and Alpine's `alpine`) doesn't default to: otherwise linking the two warns on every release build. A target's flags name its own.
    triple = [] if TARGET else [f"--target={HOST_TRIPLE}"]
    subprocess.run([clang, *flags, *triple, "-emit-llvm", "-c", source, "-o", "runtime-release.clang.bc"], cwd=work, check=True)
    writer = ctypes.CDLL(str(llvm))
    if TARGET:
        said = ctypes.create_string_buffer(256)
        if writer.lab_target(TARGET["triple"].encode(), said, len(said) - 1):
            raise SystemExit(f"the writer can't write for {TARGET['triple']}: {said.value.decode()}")
    writer.lab_prepare_runtime.argtypes = [ctypes.c_char_p] * 3 + [ctypes.c_char_p, ctypes.c_size_t]
    error = ctypes.create_string_buffer(1024)
    if writer.lab_prepare_runtime(str(work / "runtime-release.clang.bc").encode(), str(work / "runtime-release.bc").encode(),
                                  str(work / "runtime-release.o").encode(), error, len(error) - 1):
        raise SystemExit(f"preparing the runtime's bitcode: {error.value.decode()}")
    (work / "runtime-release.clang.bc").unlink()


def prepare_library(compiler, work, clang, flags, digests, tasks, sources, lib, on_tasks, name, prepared):
    """One of the libraries' C, its stamp and header facts, added to `prepared`."""
    stem = name if name in ("http", "fetch") else f"sl_{name}"
    source, header = lib / f"{stem}.c", lib / f"{stem}.h"
    inputs = [hashlib.sha256(path.read_bytes()).hexdigest()
              for path in (lib / f"{name}.slop", source, header)]
    if name in ("crypto", "http", "fetch"):
        inputs.append(hashlib.sha256((lib / "sl_sha1.h").read_bytes()).hexdigest())
    if name in ("http", "fetch"):
        inputs.append(hashlib.sha256((lib / "websocket.h").read_bytes()).hexdigest())
    if name in ("fetch", "net"):
        inputs.append(hashlib.sha256((lib / "sl_dial.h").read_bytes()).hexdigest())
    extras = []
    if name == "crypto":
        extras.append("sl_crypto_openssl")
        inputs.append(hashlib.sha256((lib / "sl_crypto_openssl.c").read_bytes()).hexdigest())
        inputs.append(hashlib.sha256((lib / "sl_crypto_argon2.c").read_bytes()).hexdigest())
    if name in ("http", "fetch"):
        extras.append(f"{stem}_h2")
        inputs.extend(hashlib.sha256((lib / path).read_bytes()).hexdigest()
                      for path in ("h2.c", "h2.h", "hpack.c", "hpack.h", f"{stem}_h2.c"))
    if name in ("http", "fetch", "net"):
        extras.append(f"{stem}_tls")
        inputs.extend(hashlib.sha256((lib / path).read_bytes()).hexdigest()
                      for path in (f"{stem}_tls.c", "ktls.h" if name == "http" else "tls_client.h"))
    if name in ("binary", "gzip"):
        inputs.append(hashlib.sha256((lib / "sl_crc32.h").read_bytes()).hexdigest())
    if name == "dynamicsql":
        # The PostgreSQL part has the same shared inputs and its own stamp.
        (work / "dynamicsql-postgres.id").write_text(":".join([*digests[:3], *tasks, *inputs, *(
            hashlib.sha256(path.read_bytes()).hexdigest() for path in
            (lib / "dynamicsql_postgres.slop", lib / "sl_dynamicsql_postgres.c", sources / "sloppy_pg.h"))]))
        prepared.append("dynamicsql-postgres.id")
        inputs.extend(hashlib.sha256(path.read_bytes()).hexdigest() for path in
                      (lib / "dynamicsql_sqlite.slop", lib / "sl_dynamicsql_sqlite.c", sources / "sloppy_sqlite.h"))
    if name == "pgparse":
        archive = work / "libpg_query_runtime.a"
        shutil.copyfile(TARGET["libs"] / "lib" / TARGET_PG_QUERY if TARGET else PG_QUERY or compiler / "sql" / "lib" / archive.name, archive)
        inputs.append(hashlib.sha256(archive.read_bytes()).hexdigest())
        prepared.append(archive.name)
    if name == "random":
        # Export the header inlines once alongside the thread-local
        # state. Still read ABI facts from the original header.
        unit = work / "random.c"
        unit.write_text(source.read_text().replace('#include "sl_random.h"',
                        header.read_text().replace("\nstatic inline ", "\n")))
        source = unit
    (work / f"{name}.id").write_text(":".join([*digests[:3], *tasks, *inputs]))
    extra = ["-DSLOPPY_USES_TASKS", "-fstack-clash-protection"] if name in on_tasks else []
    options = [*flags, *extra, "-I", sources]
    if name == "http":
        options.extend(("-DSLOPPY_HTTP_PREBUILT", "-include", "stdio.h", "-include", "string.h"))
    prefixes = ("sl_time_", "sl_tz_") if name == "time" else (f"sl_{name}_",)
    if name == "http":
        prefixes += ("sl_ws_",)
    if name == "gzip":
        prefixes += ("sl_inflate_",)
    if name == "crypto" and not lacks_libs():
        prefixes += ("sl_openssl_",)
    subprocess.run([clang, *options, "-c", source, "-o", f"{name}.o"], cwd=work, check=True)
    exported = functions(work / f"{name}.o")
    if name == "crypto" and not lacks_libs():
        # Argon2id is OpenSSL's from 3.2 only. With an older one the kit has none, and a program that hashes a password is
        # refused.
        made = subprocess.run([clang, *flags, *ON_TASKS, "-I", sources, "-c", lib / "sl_crypto_argon2.c", "-o", "sl_crypto_argon2.o"],
                              cwd=work, capture_output=True)
        if made.returncode == 0:
            prepared.append("sl_crypto_argon2.o")
            exported |= functions(work / "sl_crypto_argon2.o")
    for unit in extras:
        obj = f"{unit}.o"
        # OpenSSL is this machine's, and a target's kit has none of what needs it: TLS and OpenSSL's hashes, which a program that doesn't
        # reach them doesn't link (lab_ir_bundle_objects).
        if lacks_libs() and (unit == "sl_crypto_openssl" or unit.endswith("_tls")):
            continue
        # Only http.c provides the out-of-line header helpers.
        unit_flags = ON_TASKS if unit == "sl_crypto_openssl" else extra
        subprocess.run([clang, *flags, *unit_flags, "-I", sources, "-c", lib / f"{unit}.c", "-o", obj],
                       cwd=work, check=True)
        prepared.append(obj)
        exported |= functions(work / obj)
    if name == "dynamicsql":
        # The connection driver and the engine-independent batch
        # accessors share a header but are separate translation units.
        for engine, pkg in (("sqlite", []), ("postgres", ["libpq"])):
            obj = f"dynamicsql-{engine}.o"
            cflags = subprocess.check_output(["pkg-config", "--cflags", *pkg], text=True).split() if pkg and not TARGET else []
            subprocess.run([clang, *options, *cflags, "-c", lib / f"sl_dynamicsql_{engine}.c", "-o", obj], cwd=work, check=True)
            exported |= functions(work / obj)
            prepared.append(obj)
        prefixes = ("sl_dyn_",)
    (work / f"{name}.abi").write_text("".join(header_abi(clang, options, header, p, exported) for p in prefixes))
    prepared.extend((f"{name}.o", f"{name}.abi", f"{name}.id"))


def prepare(compiler, out, llvm=None, variant=None, sanitized=()):
    """With `llvm`, a writer with lab_prepare_runtime, the release runtime is also bitcode to inline from. With `variant`
    (asan, tsan, sim, asan-sim or tsan-sim), every object is compiled for it: see prepare_sanitized, which also makes `sanitized`,
    those variants in OUT/KIND, covered by this runtime's manifest."""
    sanitize, sim = variant_parts(variant)
    clang = shutil.which("clang")
    if not clang or platform.system() != "Linux" or not HOST_TRIPLE:
        raise SystemExit("preparation requires clang on Linux, x86-64 or ARM64")
    version = subprocess.check_output([clang, "--version"], text=True)
    if "Configuration file:" in version or not any(
            line.startswith(f"Target: {ARCH}-") and "linux" in line for line in version.splitlines()):
        raise SystemExit(f"expected an unconfigured clang for Linux on {ARCH}:\n{version}")
    if not out.is_absolute():
        raise SystemExit("supply an absolute output directory")
    out.mkdir(parents=True, exist_ok=True)
    # The sanitized variants are prepared on threads beside this one: each is a runtime of its own, in its own directory, and almost all
    # of the time is clang's.
    variants = ThreadPoolExecutor(max_workers=len(sanitized)).submit(prepare_sanitized, compiler, out, sanitized, llvm) if sanitized else None
    # Never leave sources in the distribution or overwrite a user's .c file.
    with tempfile.TemporaryDirectory(dir=out) as temp:
        work = Path(temp)
        sources = compiler / "runtime"
        names = ("sloppy.c", "sloppy.h", "sloppy_vector.h", "sl_unicode.c", "sl_unicode.h")
        digests = [hashlib.sha256((sources / name).read_bytes()).hexdigest() for name in names]
        (work / "runtime.id").write_text((f"{TARGET['triple']}-v4:" if TARGET else f"{HOST_STAMP}:") + ":".join(digests))
        tasks = [hashlib.sha256((sources / name).read_bytes()).hexdigest()
                 for name in ("tasks.c", "tasks.h")]
        (work / "tasks.id").write_text(":".join([*digests[:3], *tasks]))
        flags = ["-std=gnu11", "-O2", "-D_GNU_SOURCE", "-fwrapv",
                 "-ffunction-sections", "-fdata-sections"]
        if sanitize:
            flags += SANITIZERS[sanitize]["compile"]
        if sim:
            flags.append("-DSL_SIM")
        if TARGET:
            flags += TARGET["flags"]
        lib = compiler / "lib"
        # SQLite and PostgreSQL are this machine's libraries, which a target's kit has only where it was given some.
        prepared = ["prelude.abi", *([] if lacks_libs() else prepare_sqlite(compiler, work, clang, flags))]
        # The system linker recipe already includes libm. Only the checked
        # header declarations are needed here, not a generated wrapper.
        math = work / "math.c"
        math.write_text("#include <math.h>\n")
        symbols = "atan atan2 cbrt ceil cos exp floor fmod log log10 pow round sin sqrt tan".split()
        (work / "math.abi").write_text("".join(header_abi(clang, flags, math, s, {s}) for s in symbols))
        empty = hashlib.sha256(b"").hexdigest()
        (work / "math.id").write_text(":".join([
            *digests[:3], *tasks, hashlib.sha256((lib / "math.slop").read_bytes()).hexdigest(), empty, empty]))
        prepared.extend(("math.id", "math.abi"))
        prepared.extend(prepare_codecs(compiler, work, clang, flags, digests, tasks))
        if TARGET["gooey"] if TARGET else gooey_available():
            prepared.extend(prepare_gooey(compiler, work, clang, flags, digests, tasks))
        cut = [hashlib.sha256((sources / name).read_bytes()).hexdigest()
               for name in ("sloppy.h", "cut.c", "cut_out.c")]
        (work / "cut.id").write_text(":".join(cut))
        subprocess.run([clang, *flags, "-include", "string.h", "-include", sources / "sloppy.h",
                        "-include", sources / "cut.c", "-c", sources / "cut_out.c", "-o", "cut.o"],
                       cwd=work, check=True)
        prepared.extend(("cut.id", "cut.o"))
        # A test program's main, which reads the table of tests the compiler writes. See runtime/sl_tests.c.
        (work / "tests.id").write_text(":".join(hashlib.sha256((sources / name).read_bytes()).hexdigest()
                                                for name in ("sloppy.h", "tasks.h", "sl_tests.c", "snapshot.c")))
        subprocess.run([clang, *flags, "-DSLOPPY_USES_TASKS", "-I", sources, "-c", sources / "sl_tests.c", "-o", "tests.o"],
                       cwd=work, check=True)
        # The same for a program that measures, `--bench` or `--counters`, which has tasks only where what it measures needs them.
        subprocess.run([clang, *flags, "-DSL_TESTS_ALONE", "-I", sources, "-c", sources / "sl_tests.c", "-o", "tests-alone.o"],
                       cwd=work, check=True)
        prepared.extend(("tests.id", "tests.o", "tests-alone.o"))
        if sim:
            # What `any<T>()` draws from and how a failing seed's choices are shrunk, linked into a test program that calls it.
            (work / "any.id").write_text(":".join(hashlib.sha256((sources / name).read_bytes()).hexdigest()
                                                  for name in ("sloppy.h", "tasks.h", "any.c")))
            subprocess.run([clang, *flags, "-DSLOPPY_USES_TASKS", "-include", sources / "sloppy.h", "-include", sources / "tasks.h",
                            "-c", sources / "any.c", "-o", "any.o"], cwd=work, check=True)
            prepared.extend(("any.id", "any.o"))
        # What `sloppy test --bench` measures with, which only its program links. See runtime/counters.c.
        (work / "counters.id").write_text(":".join(hashlib.sha256((sources / name).read_bytes()).hexdigest()
                                                   for name in ("counters.c", "counters.h")))
        subprocess.run([clang, *flags, "-I", sources, "-c", sources / "counters.c", "-o", "counters.o"], cwd=work, check=True)
        prepared.extend(("counters.id", "counters.o"))
        for name, header in (("decimal", "sl_decimal.h"), ("rules", "sl_rules_limits.h")):
            source = f"sl_{name}_ir.c"
            stamp = [hashlib.sha256((sources / path).read_bytes()).hexdigest()
                     for path in ("sloppy.h", header, source)]
            if name == "rules":
                stamp.append(hashlib.sha256((sources / "sl_limited_reads.h").read_bytes()).hexdigest())
            (work / f"{name}.id").write_text(":".join(stamp))
            subprocess.run([clang, *flags, "-c", sources / source, "-o", f"{name}.o"], cwd=work, check=True)
            prepared.extend((f"{name}.o", f"{name}.id"))
        # HTTP/2's frame and header codecs are shared by both endpoints.
        for unit in ("h2", "hpack"):
            obj = f"{unit}.o"
            subprocess.run([clang, *flags, "-c", lib / f"{unit}.c", "-o", obj], cwd=work, check=True)
            prepared.append(obj)
        on_tasks = {"process", "watch", "http", "fetch", "net", "gzip", "dynamicsql", "dbus"}
        for name in ("process", "watch", "time", "crypto", "http", "fetch", "log",
                     "net", "gzip", "binary", "archive", "regex", "term", "mail", "pgparse", "random", "dynamicsql", "system", "dbus"):
            if TARGET:
                # What compiles for the target with nothing but its C library, and libpg_query only where it was given one.
                if name == "pgparse" and lacks_libs():
                    continue
                had = len(prepared)
                try:
                    prepare_library(compiler, work, clang, flags, digests, tasks, sources, lib, on_tasks, name, prepared)
                except subprocess.CalledProcessError:
                    print(f"kit: {name} doesn't compile for {TARGET['triple']} with only its C library, so its kit leaves it out", flush=True)
                    del prepared[had:]
                continue
            prepare_library(compiler, work, clang, flags, digests, tasks, sources, lib, on_tasks, name, prepared)
        for source, obj, extra in (("sloppy.c", "runtime.o", ["-DSL_TRACE"]),  # without lines, so a debugger steps over it
                                    ("sloppy.c", "runtime-release.o", ["-DSL_LAB_RELEASE", "-Dsl_alloc=sl_alloc_plain", "-Dsl_retain_slow=sl_retain_plain_slow",
                                                                           "-Dsl_b_bytes=sl_b_bytes_plain", "-Dsl_b_string=sl_b_string_plain", "-Dsl_alloc_more=sl_alloc_more_plain"]),  # sl_alloc, sl_alloc_more, sl_retain_slow and the builder's appends to inline: see the end of sloppy.c
                                    ("tasks.c", "tasks.o", ["-DSLOPPY_USES_TASKS", "-fstack-clash-protection"]),
                                    # For C a program links that asks `sl_cancelled`.
                                    ("tasks.c", "tasks-blocking.o", ["-DSLOPPY_USES_TASKS", "-DSL_BLOCKING_C", "-fstack-clash-protection"]),
                                   ("sl_unicode.c", "unicode.o", [])):
            if obj == "runtime-release.o" and llvm:
                promote_runtime(llvm, clang, [*flags, *extra], sources / source, work)
                continue
            subprocess.run([clang, *flags, *extra, "-c", sources / source, "-o", obj], cwd=work, check=True)
        # A release build with `-g` says the program's functions after a panic: SL_TRACE's part of sloppy.c alone,
        # whose sl_print_trace takes the place of the release runtime's weak, empty one.
        text = (sources / "sloppy.c").read_text()
        start = text.index("/* With SLOPPY_BACKTRACE set")
        end = text.index("#else", text.index("void sl_print_trace(void) {", start))
        (work / "trace.c").write_text("#include <stdbool.h>\n#include <stdint.h>\n#include <stdio.h>\n#include <stdlib.h>\n"
                                      "#include <string.h>\n#include <unistd.h>\n#define SL_TRACE\n" + text[start:end] + "#endif\n")
        subprocess.run([clang, *flags, "-c", "trace.c", "-o", "trace.o"], cwd=work, check=True)
        (work / "trace.c").unlink()
        prepared.append("trace.o")
        # And without tasks, where it's always false.
        (work / "cancelled.c").write_text("#include <stdbool.h>\n__attribute__((weak)) bool sl_cancelled(void) { return false; }\n")
        subprocess.run([clang, *flags, "-c", "cancelled.c", "-o", "cancelled.o"], cwd=work, check=True)
        core = functions(work / "runtime.o") & functions(work / "runtime-release.o")
        core |= functions(work / "tasks.o")
        # The byte encoders are header inlines. The writer calls the
        # out-of-line entry points, whose signatures are checked here.
        (work / "prelude.abi").write_text("".join(
            header_abi(clang, flags, sources / "sloppy.h", p, core)
            for p in ("sl_fs_job_", "sl_json_", "sl_out_base", "sl_out_hex", "sl_out_unbase",
                      "sl_uuid_", "sl_task_core", "sl_cpus", "sl_colors_for")))
        (work / "link.txt").write_text(target_recipe() if TARGET else link_recipe(clang, work, sanitize))
        # `--static`'s, where this machine's C library has libc.a: a plain build's only, not a sanitizer's or a test's.
        static = not TARGET and not sanitize and not sim and Path(subprocess.check_output([clang, "-print-file-name=libc.a"], text=True).strip()).is_absolute()
        if static:
            (work / "link-static.txt").write_text(link_recipe(clang, work, static=True))
            prepared.append("link-static.txt")
        if TARGET:
            prepared.extend(target_libc(work))
            for archive in TARGET_LIBS if TARGET["libs"] else ():
                shutil.copyfile(TARGET["libs"] / "lib" / archive, work / archive)
                prepared.append(archive)
        if sanitize:
            prepared.extend(["sanitizer-runtime.txt", *(work / "sanitizer-runtime.txt").read_text().split()])
        if llvm:
            prepared.append("runtime-release.bc")
        # Every file of the runtime, the stamps and header facts too, so the manifest's digest is the whole runtime's: a build that keeps
        # anything made with it knows it by that, wherever it is.
        shipped = ["runtime.o", "runtime-release.o", "unicode.o", "tasks.o", "tasks-blocking.o", "cancelled.o", "tasks.id",
                   *prepared, "link.txt", "runtime.id"]
        manifest = artifact_manifest(work, set(shipped))
        if sanitized:
            # Each variant's manifest, so this one's digest is the whole kit's, the variants' included.
            manifest += "".join(f"{name} {hashlib.sha256((out / name).read_bytes()).hexdigest()}\n"
                                for name in variants.result())
            manifest = "".join(sorted(manifest.splitlines(keepends=True)))
        (work / "artifacts.sha256").write_text(manifest)
        # runtime.id goes last: until it's there, a build refuses the runtime as missing, and never uses half of it.
        (out / "runtime.id").unlink(missing_ok=True)
        (out / "runtime-release.bc").unlink(missing_ok=True)
        for name in [*(n for n in dict.fromkeys(shipped) if n != "runtime.id"), "artifacts.sha256", "runtime.id"]:
            (work / name).replace(out / name)


if __name__ == "__main__":
    # Alpine's clang has a configuration file, with -fstack-clash-protection for everything. The runtime is compiled with these flags alone.
    os.environ["CLANG_NO_DEFAULT_CONFIG"] = "1"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--llvm", type=Path, help="the LLVM writer, to prepare the release runtime as bitcode too")
    parser.add_argument("--sanitizers", default="", help="asan,tsan: prepare those sanitized runtimes too, as OUTPUT/asan and OUTPUT/tsan")
    parser.add_argument("--no-sim", action="store_true", help="leave out the runtimes for a `sim test`, OUTPUT/sim and OUTPUT/KIND-sim")
    parser.add_argument("--lld", type=Path, help="the kit's own ld.lld: the link recipe names it, and this machine's files by where a build finds them")
    parser.add_argument("--portable", action="store_true", help="as with --lld, for a kit carried to machines that have a linker")
    parser.add_argument("--target", choices=sorted(TARGETS), help="prepare the runtime for this target, with --zig's C library for it")
    parser.add_argument("--zig", type=Path, help="with --target, the zig whose C library and headers the target's kit is made with")
    parser.add_argument("--target-libs", type=Path, help="with --target, static libraries built for it, in DIR/lib, with DIR/include")
    parser.add_argument("--gooey-libs", type=Path, help="with a glibc --target, SDL and what it needs as static libraries, in DIR/lib, with DIR/include and DIR/wayland")
    parser.add_argument("--pg-query", type=Path, help="the libpg_query the compiler holds, when not sql/lib/libpg_query_runtime.a")
    args = parser.parse_args()
    KIT_LLD = args.lld and args.lld.resolve()
    PORTABLE = args.portable or bool(KIT_LLD)
    PG_QUERY = args.pg_query and args.pg_query.resolve()
    if args.target:
        if not args.zig or args.sanitizers:
            raise SystemExit("--target needs --zig, and no sanitizer is prepared for a target")
        if not args.output.is_absolute():
            raise SystemExit("supply an absolute output directory")
        TARGET = target_setup(args.target, str(args.zig), args.output, args.target_libs and args.target_libs.resolve())
        TARGET["gooey"] = args.gooey_libs and args.gooey_libs.resolve()
        if TARGET["gooey"]:
            shutil.copytree(TARGET["gooey"] / "licenses", args.output.parent / "licenses", dirs_exist_ok=True)
        # A `sim test` runs here, so only a target this machine runs has the simulation: see kit_own_target in the compiler.
        args.no_sim = TARGET["arch"] != ARCH or "interpreter" in TARGET
    prepare(args.compiler.resolve(), args.output, args.llvm and args.llvm.resolve(),
            sanitized=[*(k for k in args.sanitizers.split(",") if k), *([] if args.no_sim else
                       ["sim", *(f"{k}-sim" for k in args.sanitizers.split(",") if k)])])
    # What a variant has the same as the plain runtime, as the libraries are, is a link to it: a kit is carried, so it holds each once.
    for variant in (path for path in args.output.iterdir() if (path / "artifacts.sha256").is_file()):
        for path in variant.iterdir():
            plain = args.output / path.name
            if path.is_file() and plain.is_file() and path.read_bytes() == plain.read_bytes():
                path.unlink()
                path.symlink_to(Path("..") / path.name)
    # What a build knows this runtime by, wherever it's put.
    print("runtime", hashlib.sha256((args.output / "artifacts.sha256").read_bytes()).hexdigest())
