#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// The C file that holds what `build.files` took in, for a program being compiled: see embedded.odin.

// How a C compiler can be given a file's bytes, best first. `#embed` is C23's: clang 19 and gcc 15 have it. Before that, gcc's assembler has
// `.incbin`, which is as cheap, as the bytes never go through C. Writing them out as escaped text is for a compiler with neither, and costs
// a parse of four times as much.
Embed_Way :: enum {
	Embed,
	Incbin,
	Literal,
}

// Which way this C compiler takes, found by compiling a line of each and kept in its cache, by the compiler's own file and when that
// changed, so an upgrade asks again. `SLOPPY_EMBED_BY=incbin` or `literal` picks one, for the tests to try each with a compiler that has
// `#embed`.
embed_way :: proc(cc: C_Compiler) -> Embed_Way {
	switch os.get_env("SLOPPY_EMBED_BY", context.temp_allocator) {
	case "embed": return .Embed
	case "incbin": return .Incbin
	case "literal": return .Literal
	}
	which := cc.words[0]
	if !filepath.is_abs(which) {
		for dir in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) {
			if dir != "" && path_exists(fmt.tprintf("%s/%s", dir, which)) {
				which = fmt.tprintf("%s/%s", dir, which)
				break
			}
		}
	}
	stamp := ""
	if info, err := os.stat(which, context.temp_allocator); err == nil do stamp = fmt.tprintf("%s %d %v", which, info.size, info.modification_time)
	answer := fmt.tprintf("%s/embed-way-%x", cc.cache, hash.fnv64a(transmute([]u8)stamp))
	if known, err := os.read_entire_file(answer, context.temp_allocator); err == nil && len(known) == 1 && known[0] >= '0' && known[0] <= '2' do return Embed_Way(known[0] - '0')

	bytes := fmt.tprintf("%s/embed-probe.bin", cc.cache)
	write_atomic(bytes, "x")
	// By its whole path, as `#embed` looks beside the file that names it, and the assembler where it runs.
	if whole, err := absolute_path(bytes, context.temp_allocator); err == nil do bytes = whole
	tried := Embed_Way.Literal
	for way in ([]Embed_Way{.Embed, .Incbin}) {
		source := fmt.tprintf("%s/embed-probe-%d.c", cc.cache, os.get_pid())
		object := fmt.tprintf("%s/embed-probe-%d.o", cc.cache, os.get_pid())
		write_atomic(source, strings.concatenate({"#include \"sloppy.h\"\n", embed_c(way, "sl_probe", bytes, 1)}, context.temp_allocator))
		command := make([dynamic]string, context.temp_allocator)
		append(&command, ..cc.words)
		append(&command, "-std=gnu11", "-w", "-D_GNU_SOURCE", fmt.tprintf("-I%s", cc.cache), "-c", source, "-o", object)
		run := run_child(command[:], capture = true)
		os.remove(source)
		os.remove(object)
		exit_if_told_to_stop()
		if run.cant_start == "" && run.code == 0 {
			tried = way
			break
		}
	}
	write_atomic(answer, fmt.tprintf("%d", int(tried)))
	return tried
}

// The C that defines what `$embed`s a program has, by name, from their paths: empty if it has none.
embeds_c_text :: proc(embeds: map[string]string, way: Embed_Way) -> string {
	if len(embeds) == 0 do return ""
	names := make([dynamic]string, context.temp_allocator)
	for name in embeds do append(&names, name)
	slice.sort(names[:])
	b := strings.builder_make()
	strings.write_string(&b, "#include \"sloppy.h\"\n")
	for name in names {
		// Its size as it is now: `.incbin` takes no more than that, and fails if the file has since become smaller.
		size: i64 = -1
		if info, err := os.stat(embeds[name], context.temp_allocator); err == nil do size = info.size
		strings.write_string(&b, embed_c(way, name, embeds[name], size))
	}
	return strings.to_string(b)
}

// One file's bytes as `NAME_bytes`, and the immortal `Bytes` that's `NAME`.
@(private = "file")
embed_c :: proc(way: Embed_Way, name, path: string, size: i64) -> string {
	b := strings.builder_make(context.temp_allocator)
	length := fmt.tprintf("(int64_t)sizeof %s_bytes", name)
	switch way {
	case .Embed:
		fmt.sbprintf(&b, "static const unsigned char %s_bytes[] = {{\n#embed \"%s\"\n}};\n", name, path)
	case .Incbin:
		// In `.rodata` as an array would be, aligned as one of its size could be, and named only in this file.
		fmt.sbprintf(&b, "__asm__(\".section .rodata\\n.balign 16\\n%s_bytes:\\n.incbin \\\"%s\\\", 0, %d\\n.previous\\n\");\n", name, path, size)
		fmt.sbprintf(&b, "extern const unsigned char %s_bytes[] __attribute__((visibility(\"hidden\")));\n", name)
		length = fmt.tprintf("(int64_t)%d", size)
	case .Literal:
		data, _ := os.read_entire_file(path, context.temp_allocator)
		fmt.sbprintf(&b, "static const unsigned char %s_bytes[%d] = \"", name, len(data))
		for byte in data do fmt.sbprintf(&b, "\\%03o", byte)
		strings.write_string(&b, "\";\n")
		length = fmt.tprintf("(int64_t)%d", len(data))
	}
	fmt.sbprintf(&b, "__attribute__((visibility(\"hidden\"))) SlString %s = {{{{{{{{1, SL_IMMORTAL}}}}, NULL}}, %s, (const char *)%s_bytes}};\n", name, length, name)
	return strings.to_string(b)
}
