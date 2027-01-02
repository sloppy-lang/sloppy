#+build !wasi
package sloppy

import base_runtime "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// What a build reads of its kit, and what it takes on trust.
//
// The kit is its runtime's directory, which kit/prepare.py makes: the runtime's objects, its bitcode for release builds, a stamp (`runtime.id`) that
// says which of this compiler's sources it was made from, its header's facts (`prelude.abi`), and artifacts.sha256, the SHA-256 of every other file
// of these. What the compiler prepares of std's C is there too, in `std/`, with a stamp of its own. A package's own C isn't: a build prepares that,
// with a manifest.txt of what it was made from (backend_kit_prepare.odin). The writer is beside it.
//
// Each build checks what it uses: every stamp against this compiler, every file it links against its manifest. For a program with Gooey or pgparse
// that's tens of megabytes to hash. So what a build has checked is kept in the cache, in `kit/` under a hash of this compiler and the kit's path:
// for a file, its device, inode, size, modification and change times, and its SHA-256; for a stamp, the SHA-256 of a text this compiler found
// right. A later build takes a file's SHA-256 from there while those five still match, and a stamp's verdict while it reads the same. Anything
// else is hashed. A file changed less than two seconds before it was checked isn't kept, as on a filesystem whose times are that coarse,
// another change could come within the same tick.
//
// That trusts that a file whose five facts are the same has the same bytes. The change time can't be set by any call, only by setting the
// system's clock, so what's left is a file changed by root that way, one on a filesystem that doesn't keep change times faithfully, or changed
// while it wasn't mounted here, and a disk that silently corrupts what it holds. SLOPPY_LAB_KIT_HASH=1 takes nothing on trust and hashes all
// of it every time.
//
// What a build keeps for the next knows the kit by its contents, not its path: see `lab_kit_identity`.
Lab_Kit :: struct {
	runtime:   string,
	manifest:  map[string]string, // artifacts.sha256: each file by its name in the kit, and its SHA-256
	digest:    string, // the SHA-256 of artifacts.sha256, which is the kit's runtime wherever it is
	problem:   string, // what's wrong with artifacts.sha256, said once the runtime's own stamp has been
	hash_all:  bool,
	trust:     string, // where what's been checked is kept, or nothing
	files:     map[string]Lab_Kit_File, // what's been checked of files, as the build found it kept
	stamps:    map[string]bool, // "NAME SHA-256" of a stamp's text this compiler found right
	lock:      sync.Mutex, // the checks run on threads, and say what they found here
	found:     [dynamic]string, // lines for the trust file, found in this build, on the heap, as a thread can't use the build's allocator
}

Lab_Kit_File :: struct {
	facts:  [5]i64, // device, inode, size, and modification and change times in nanoseconds
	digest: string,
}

@(private = "file")
LAB_KIT_TRUST_FORMAT :: "sloppy-kit-trust 1"

// Reads the kit's manifest and what's been checked of it before. A manifest that's missing or wrong is `problem`, for the build to say after the
// runtime's stamp, which says the same more plainly when the whole kit is missing.
lab_kit_open :: proc(runtime: string) -> ^Lab_Kit {
	kit := new(Lab_Kit)
	kit.runtime = runtime
	kit.found = make([dynamic]string, base_runtime.heap_allocator())
	kit.hash_all = os.get_env("SLOPPY_LAB_KIT_HASH", context.temp_allocator) == "1"
	manifest, err := os.read_entire_file(fmt.tprintf("%s/artifacts.sha256", runtime), context.allocator)
	if err != nil {
		kit.problem = "missing artifacts.sha256" + KIT_AGAIN
	} else {
		kit.digest = strings.clone(sha256_hex(manifest))
		for line in strings.split_lines(string(manifest), context.temp_allocator) {
			if line == "" do continue
			name, _, digest := strings.partition(line, " ")
			if name == "" || name in kit.manifest || len(digest) != 64 {
				kit.problem = "invalid artifacts.sha256" + KIT_AGAIN
				break
			}
			kit.manifest[name] = digest
		}
	}
	base, compiler := cache_dir(context.temp_allocator), compiler_identity()
	if base == "" || compiler == "" do return kit
	kit.trust = fmt.aprintf("%s/kit/%016x", base, hash.fnv64a(transmute([]u8)fmt.tprintf("%s\x00%s", compiler, runtime)))
	if !kit.hash_all do lab_kit_read_trust(kit, kit.trust, compiler)
	posix.utimes(strings.clone_to_cstring(kit.trust, context.temp_allocator), nil) // used now, which pruning goes by
	return kit
}

@(private = "file")
lab_kit_read_trust :: proc(kit: ^Lab_Kit, path, compiler: string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return
	rest := string(data)
	if (strings.split_lines_iterator(&rest) or_else "") != LAB_KIT_TRUST_FORMAT do return
	if (strings.split_lines_iterator(&rest) or_else "") != compiler do return
	for line in strings.split_lines_iterator(&rest) {
		switch {
		case strings.has_prefix(line, "s "):
			kit.stamps[line[2:]] = true
		case strings.has_prefix(line, "f "):
			// f DEV INO SIZE MTIME CTIME SHA256 PATH
			fields := strings.split_n(line[2:], " ", 7, context.temp_allocator)
			if len(fields) != 7 || len(fields[5]) != 64 do continue
			seen := Lab_Kit_File{digest = fields[5]}
			ok := true
			for i in 0 ..< 5 {
				n, parsed := strconv.parse_i64(fields[i])
				seen.facts[i], ok = n, ok && parsed
			}
			if ok do kit.files[fields[6]] = seen
		}
	}
}

@(private = "file")
lab_kit_facts :: proc(path: string) -> (facts: [5]i64, ok: bool) {
	info: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &info) != .OK do return
	return {i64(info.st_dev), i64(info.st_ino), i64(info.st_size),
	        i64(info.st_mtim.tv_sec) * 1_000_000_000 + i64(info.st_mtim.tv_nsec), i64(info.st_ctim.tv_sec) * 1_000_000_000 + i64(info.st_ctim.tv_nsec)}, true
}

@(private = "file")
lab_kit_note :: proc(kit: ^Lab_Kit, line: string) {
	sync.mutex_lock(&kit.lock)
	defer sync.mutex_unlock(&kit.lock)
	append(&kit.found, strings.clone(line, base_runtime.heap_allocator()))
}

// A file's SHA-256: kept from when this compiler last hashed it, while it's the same file as then, or hashed now. Without a kit, always hashed.
lab_kit_file_digest :: proc(kit: ^Lab_Kit, path: string) -> (digest: string, ok: bool) {
	facts, there := lab_kit_facts(path)
	if kit != nil && there && !kit.hash_all {
		if seen, known := kit.files[path]; known && seen.facts == facts do return seen.digest, true
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return "", false
	digest = sha256_hex(data)
	// Kept only if it didn't change while it was read, and its last change isn't so recent that another could share its time.
	if kit != nil && kit.trust != "" && there {
		after, still := lab_kit_facts(path)
		if still && after == facts && time.now()._nsec - facts[4] > 2_000_000_000 {
			lab_kit_note(kit, fmt.tprintf("f %d %d %d %d %d %s %s", facts[0], facts[1], facts[2], facts[3], facts[4], digest, path))
		}
	}
	return digest, true
}

// A stamp of the kit's, NAME.id, and whether this compiler found that text right before. Missing, it's empty and not known.
lab_kit_stamp :: proc(kit: ^Lab_Kit, name: string) -> (text: string, known: bool) {
	data, err := os.read_entire_file(fmt.tprintf("%s/%s", kit.runtime, name), context.temp_allocator)
	if err != nil do return "", false
	text = string(data)
	return text, !kit.hash_all && fmt.tprintf("%s %s", name, sha256_hex(data)) in kit.stamps
}

// Whether a stamp's text is what this compiler expects, which is kept for the next build if it is.
lab_kit_stamp_right :: proc(kit: ^Lab_Kit, name, text, expected: string) -> bool {
	if text != expected do return false
	if kit.trust != "" do lab_kit_note(kit, fmt.tprintf("s %s %s", name, sha256_hex(transmute([]u8)text)))
	return true
}

// Whether what the kit has of std's C was prepared from this compiler's.
lab_kit_std_right :: proc(kit: ^Lab_Kit) -> bool {
	name :: LAB_IR_STD + "/" + LAB_IR_STD_ID
	id, known := lab_kit_stamp(kit, name)
	return known || lab_kit_stamp_right(kit, name, id, lab_std_id())
}

// Keeps what this build checked with what's kept already, which another build may have added to since this one read it.
lab_kit_keep :: proc(kit: ^Lab_Kit) {
	if kit == nil || kit.trust == "" || len(kit.found) == 0 do return
	compiler := compiler_identity()
	if compiler == "" do return
	merged: Lab_Kit
	lab_kit_read_trust(&merged, kit.trust, compiler)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s\n%s\n", LAB_KIT_TRUST_FORMAT, compiler)
	lines := make(map[string]string, context.temp_allocator) // by path or stamp, the newest last
	order := make([dynamic]string, context.temp_allocator)
	add :: proc(lines: ^map[string]string, order: ^[dynamic]string, key, line: string) {
		if key not_in lines^ do append(order, key)
		lines[key] = line
	}
	for key in merged.stamps do add(&lines, &order, fmt.tprintf("s %s", key), fmt.tprintf("s %s", key))
	for path, seen in merged.files {
		f := seen.facts
		add(&lines, &order, path, fmt.tprintf("f %d %d %d %d %d %s %s", f[0], f[1], f[2], f[3], f[4], seen.digest, path))
	}
	for line in kit.found {
		if strings.has_prefix(line, "s ") {
			add(&lines, &order, line, line)
		} else {
			fields := strings.split_n(line[2:], " ", 7, context.temp_allocator)
			add(&lines, &order, fields[6], line)
		}
	}
	slice.sort(order[:])
	for key in order do fmt.sbprintf(&b, "%s\n", lines[key])
	if make_directories(fmt.tprintf("%s/kit", cache_dir(context.temp_allocator))) == nil do try_write_atomic(kit.trust, strings.to_string(b))
}

// What a build linked, by its contents: the kit's runtime, the writer, and the manifest of each package's own C it used. Neither the kit's
// path nor the writer's is in it, so a kit moved or copied elsewhere is the same kit. `--since` keeps its records by this.
lab_kit_identity :: proc(kit: ^Lab_Kit, plugin: string, prepared: []Lab_IR_Prepared) -> string {
	b := strings.builder_make(context.temp_allocator)
	writer, _ := lab_kit_file_digest(kit, plugin)
	fmt.sbprintf(&b, "kit %s\nwriter %s\n", kit.digest, writer)
	packages := make([dynamic]string, context.temp_allocator)
	for p in prepared do append(&packages, p.manifest)
	slice.sort(packages[:])
	for m in packages do fmt.sbprintf(&b, "package %s\n", m)
	return strings.clone(sha256_hex(transmute([]u8)strings.to_string(b)))
}

// The files a watcher runs every test again for when the kit is prepared again.
lab_kit_watched :: proc(kit: ^Lab_Kit, plugin: string, prepared: []Lab_IR_Prepared) -> []string {
	paths := make([dynamic]string, context.temp_allocator)
	append(&paths, fmt.tprintf("%s/artifacts.sha256", kit.runtime), plugin)
	// The program's macro entries have none, and are made from what's watched anyway.
	for p in prepared do if p.dir != "" do append(&paths, fmt.tprintf("%s/manifest.txt", p.dir))
	return paths[:]
}
