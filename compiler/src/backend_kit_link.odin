#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// A kit carried from the machine that built it to others (compiler/kit/build.sh with KIT_LLVM or KIT_PORTABLE) names nothing of that machine's in its link
// recipe, link.txt. It has these instead, which a build finds on the machine it runs on, as a C compiler's driver does, by reading
// directories and nothing else:
//
//   @LLD@          the kit's own ld.lld, beside its writers
//   @LD@           this machine's linker, for a kit made with KIT_PORTABLE, which has none: the first of KIT_LINKERS there is
//   @LIBC@/NAME    a startup file of the C library's, Scrt1.o, crti.o or crtn.o: the first of KIT_LIBC_DIRS that has it
//   @GCC@/NAME     one of GCC's, crtbeginS.o or crtendS.o, from the newest GCC that has crtbeginS.o in KIT_GCC_DIRS/TRIPLE/VERSION, where
//                  TRIPLE is x86_64-...-linux... (x86_64-linux-gnu, x86_64-pc-linux-gnu, x86_64-redhat-linux, x86_64-alpine-linux-musl, ...),
//                  or aarch64-...-linux... on ARM64
//   @LIBDIRS@      -L that GCC's directory, then -L each of KIT_LIBC_DIRS there is: where -lc, -lm, -lgcc and a package's libraries are found
//
// The C library and GCC's startup files and libgcc stay the machine's: a program links against the glibc it will run with, and none of it is
// carried. A recipe without these words, as a kit built for its own machine has, is used as it's written.
//
// A machine that keeps its C library elsewhere, as NixOS does, names its directories in SLOPPY_LIBC_DIRS, separated by colons: they're
// looked in first, for the startup files and libc.so, and passed with -L before the others.
@(rodata)
KIT_LIBC_DIRS := []string{"/lib/x86_64-linux-gnu", "/lib64", "/usr/lib/x86_64-linux-gnu", "/usr/lib64", "/lib", "/usr/lib"} when LAB_HOST_ARCH == .X86_64 else []string{"/lib/aarch64-linux-gnu", "/lib64", "/usr/lib/aarch64-linux-gnu", "/usr/lib64", "/lib", "/usr/lib"}
KIT_GCC_ARCH :: "x86_64-" when LAB_HOST_ARCH == .X86_64 else "aarch64-"
@(rodata)
KIT_GCC_DIRS := []string{"/usr/lib/gcc", "/usr/lib64/gcc"}
@(rodata)
KIT_LINKERS := []string{"/usr/bin/ld.lld", "/usr/bin/ld"}

// link.txt's lines with the words above replaced, or a problem saying what this machine lacks. `writer` is the kit's writer the build uses,
// which ld.lld is beside.
kit_link_lines :: proc(lines: []string, writer: string) -> (resolved: []string, problem: string) {
	portable := false
	for line in lines do if strings.has_prefix(line, "@LLD@") || line == "@LD@" || strings.has_prefix(line, "@LIBC@/") || strings.has_prefix(line, "@GCC@/") || line == "@LIBDIRS@" {
		portable = true
		break
	}
	if !portable do return lines, ""
	gcc, libc := "", make([dynamic]string, 0, len(KIT_LIBC_DIRS), context.temp_allocator)
	for dir in kit_libc_dirs() do if path_is_dir(dir) do append(&libc, dir)
	out := make([dynamic]string, 0, len(lines) + len(libc) + 1, context.temp_allocator)
	for line in lines {
		switch {
		case line == "@LLD@":
			dir := "."
			if slash := strings.last_index_byte(writer, '/'); slash >= 0 do dir = writer[:slash]
			lld := fmt.tprintf("%s/ld.lld", dir)
			if !path_exists(lld) do return nil, fmt.tprintf("the kit's linker, %s, is missing; run prepare29.py", lld)
			append(&out, lld)
		case line == "@LD@":
			linker := ""
			for path in KIT_LINKERS do if linker == "" && path_exists(path) do linker = path
			if linker == "" do return nil, fmt.tprintf("linking needs a linker, and there's neither %s nor %s. `ld` comes with `binutils`, and `gcc` brings it.", KIT_LINKERS[0], KIT_LINKERS[1])
			append(&out, linker)
		case strings.has_prefix(line, "@LIBC@/"):
			name := line[len("@LIBC@/"):]
			found := ""
			for dir in libc do if path_exists(fmt.tprintf("%s/%s", dir, name)) {
				found = fmt.tprintf("%s/%s", dir, name)
				break
			}
			if found == "" do return nil, kit_no_libc(name)
			append(&out, found)
		case strings.has_prefix(line, "@GCC@/"), line == "@LIBDIRS@":
			if gcc == "" {
				gcc = kit_find_gcc()
				if gcc == "" do return nil, fmt.tprintf("linking needs GCC's startup files and libgcc (crtbeginS.o, crtendS.o and libgcc.a), and there's no GCC for %s Linux in %s/*/VERSION or %s/*/VERSION. They come with gcc: `gcc` on Debian, Ubuntu, Fedora, Arch and Alpine.", LAB_HOST_ARCH == .X86_64 ? "x86-64" : "ARM64", KIT_GCC_DIRS[0], KIT_GCC_DIRS[1])
			}
			if line != "@LIBDIRS@" {
				name := line[len("@GCC@/"):]
				path := fmt.tprintf("%s/%s", gcc, name)
				if !path_exists(path) do return nil, fmt.tprintf("linking needs GCC's %s, and %s has none", name, gcc)
				append(&out, path)
				continue
			}
			// libc.so is what -lc finds: without it the startup files may be there and the link still fails, so it's named here.
			has_libc := false
			for dir in libc do if path_exists(fmt.tprintf("%s/libc.so", dir)) do has_libc = true
			if !has_libc do return nil, kit_no_libc("libc.so")
			append(&out, fmt.tprintf("-L%s", gcc))
			for dir in libc do append(&out, fmt.tprintf("-L%s", dir))
		case:
			append(&out, line)
		}
	}
	return out[:], ""
}

// Where the C library is looked for: SLOPPY_LIBC_DIRS's directories, then KIT_LIBC_DIRS.
@(private = "file")
kit_libc_dirs :: proc() -> []string {
	dirs := make([dynamic]string, context.temp_allocator)
	for dir in strings.split(os.get_env("SLOPPY_LIBC_DIRS", context.temp_allocator), ":", context.temp_allocator) do if dir != "" do append(&dirs, dir)
	append(&dirs, ..KIT_LIBC_DIRS)
	return dirs[:]
}

@(private = "file")
kit_no_libc :: proc(name: string) -> string {
	return fmt.tprintf("linking needs the C library's development files (Scrt1.o, crti.o, crtn.o and libc.so), and there's no %s in %s. They come with `libc6-dev` on Debian and Ubuntu, `glibc-devel` on Fedora, `glibc` on Arch and `musl-dev` on Alpine; elsewhere, SLOPPY_LIBC_DIRS can name the directories that have them.",
	                   name, strings.join(kit_libc_dirs(), ", ", context.temp_allocator))
}

// The directory of the newest GCC for this machine with startup files, as clang's driver chooses one, or "".
@(private = "file")
kit_find_gcc :: proc() -> string {
	best, best_version := "", [4]int{-1, -1, -1, -1}
	for base in KIT_GCC_DIRS {
		triples, err := os.read_all_directory_by_path(base, context.temp_allocator)
		if err != nil do continue
		for triple in triples {
			if !strings.has_prefix(triple.name, KIT_GCC_ARCH) || !strings.contains(triple.name, "-linux") do continue
			versions, verr := os.read_all_directory_by_path(triple.fullpath, context.temp_allocator)
			if verr != nil do continue
			for version in versions {
				// 16, 13.2.0 or 8: up to four numbers, compared in turn. Anything else isn't a GCC version.
				parts := strings.split(version.name, ".", context.temp_allocator)
				if len(parts) == 0 || len(parts) > 4 do continue
				have := [4]int{-1, -1, -1, -1}
				ok := true
				for part, i in parts {
					n, nok := strconv.parse_int(part, 10)
					if !nok || n < 0 do ok = false
					have[i] = n
				}
				if !ok || !path_exists(fmt.tprintf("%s/crtbeginS.o", version.fullpath)) do continue
				newer := false
				for i in 0 ..< 4 do if have[i] != best_version[i] {
					newer = have[i] > best_version[i]
					break
				}
				if newer do best, best_version = strings.clone(version.fullpath, context.temp_allocator), have
			}
		}
	}
	return best
}
