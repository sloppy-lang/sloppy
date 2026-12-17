package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// `import std/brotli` is sl_brotli.c with brotli 1.2.0's decoder under it. There's no encoder.
//
// brotli is from its GitHub tag archive, whose SHA-256 is 816c96e8e8f193b40151dad7e8ff37b1221d019dbcb9c35cd3fadbfe6477dfec. Only the decoder's files are here,
// unchanged, and its licence is lib/brotli/LICENSE. Its dictionary isn't dictionary_inc.h but lib/brotli/dictionary.gz, the same 122,784 bytes made with
// `gzip -9n`, whose SHA-256 is 20e42eb1b511c21806d4d227d07e5dd06877d8ce7b3a817f378f313653f35c70 as RFC 7932 gives it. The program holds those 58,916 bytes, and
// sl_brotli.c inflates them the first time it reads a stream, with `import std/gzip`'s inflater.

// Nothing in it is visible outside the program, so a shared library with a brotli of its own keeps its own, and its dictionary is given to it, from sl_brotli.c.
@(private = "file")
BROTLI_FLAGS := []string{"-fvisibility=hidden", "-fstack-clash-protection", "-DBROTLI_EXTERNAL_DICTIONARY_DATA"}

// Where each of brotli's headers goes in the cache: its own `<brotli/decode.h>` and the rest beside the files that include them as `../common/`.
@(private = "file")
brotli_cache_path :: proc(cc: C_Compiler, file: string) -> string {
	if strings.has_prefix(file, "include/") do return fmt.aprintf("%s/%s", cc.cache, file[len("include/"):])
	return fmt.aprintf("%s/brotli/%s", cc.cache, file)
}

build_brotli_decoder :: proc(cc: C_Compiler, flags: []string) -> []string {
	for header in BROTLI_HEADERS {
		path := brotli_cache_path(cc, header[0])
		if path_exists(path) do continue
		_ = make_directories(filepath.dir(path))
		write_atomic(path, header[1])
	}
	out := make([dynamic]string)
	for file in BROTLI_DECODER_C {
		source := fmt.aprintf("%s/brotli/%s.c", cc.cache, file[0])
		if !path_exists(source) {
			_ = make_directories(filepath.dir(source))
			write_atomic(source, file[1])
		}
		object := fmt.aprintf("%s/brotli/%s.o", cc.cache, file[0])
		compile_once(cc, source, object, BROTLI_FLAGS)
		append(&out, object)
	}
	// The dictionary's gzip as a C array, written out in octal, which for 59 KB costs clang next to nothing.
	source := fmt.aprintf("%s/brotli/dictionary_gz.c", cc.cache)
	if !path_exists(source) {
		b := strings.builder_make()
		fmt.sbprintf(&b, "#include <stddef.h>\nconst unsigned char sl_brotli_dictionary_gz[%d] = \"", len(BROTLI_DICTIONARY_GZ))
		for i in 0 ..< len(BROTLI_DICTIONARY_GZ) {
			byte := BROTLI_DICTIONARY_GZ[i]
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, '0' + (byte >> 6))
			strings.write_byte(&b, '0' + ((byte >> 3) & 7))
			strings.write_byte(&b, '0' + (byte & 7))
			if i % 64 == 63 do strings.write_string(&b, "\"\n\"")
		}
		fmt.sbprintf(&b, "\";\nconst size_t sl_brotli_dictionary_gz_size = %d;\n", len(BROTLI_DICTIONARY_GZ))
		write_atomic(source, strings.to_string(b))
	}
	object := fmt.aprintf("%s/brotli/dictionary_gz.o", cc.cache)
	compile_once(cc, source, object, BROTLI_FLAGS)
	append(&out, object)
	return out[:]
}

BROTLI_DICTIONARY_GZ := #load("../lib/brotli/dictionary.gz", string)

BROTLI_HEADERS := [][2]string {
	{"include/brotli/decode.h", #load("../lib/brotli/include/brotli/decode.h", string)},
	{"include/brotli/port.h", #load("../lib/brotli/include/brotli/port.h", string)},
	{"include/brotli/shared_dictionary.h", #load("../lib/brotli/include/brotli/shared_dictionary.h", string)},
	{"include/brotli/types.h", #load("../lib/brotli/include/brotli/types.h", string)},
	{"common/constants.h", #load("../lib/brotli/common/constants.h", string)},
	{"common/context.h", #load("../lib/brotli/common/context.h", string)},
	{"common/dictionary.h", #load("../lib/brotli/common/dictionary.h", string)},
	{"common/platform.h", #load("../lib/brotli/common/platform.h", string)},
	{"common/shared_dictionary_internal.h", #load("../lib/brotli/common/shared_dictionary_internal.h", string)},
	{"common/static_init.h", #load("../lib/brotli/common/static_init.h", string)},
	{"common/transform.h", #load("../lib/brotli/common/transform.h", string)},
	{"common/version.h", #load("../lib/brotli/common/version.h", string)},
	{"dec/bit_reader.h", #load("../lib/brotli/dec/bit_reader.h", string)},
	{"dec/huffman.h", #load("../lib/brotli/dec/huffman.h", string)},
	{"dec/prefix.h", #load("../lib/brotli/dec/prefix.h", string)},
	{"dec/prefix_inc.h", #load("../lib/brotli/dec/prefix_inc.h", string)},
	{"dec/state.h", #load("../lib/brotli/dec/state.h", string)},
	{"dec/static_init.h", #load("../lib/brotli/dec/static_init.h", string)},
}
BROTLI_DECODER_C := [][2]string {
	{"common/constants", #load("../lib/brotli/common/constants.c", string)},
	{"common/context", #load("../lib/brotli/common/context.c", string)},
	{"common/dictionary", #load("../lib/brotli/common/dictionary.c", string)},
	{"common/platform", #load("../lib/brotli/common/platform.c", string)},
	{"common/shared_dictionary", #load("../lib/brotli/common/shared_dictionary.c", string)},
	{"common/transform", #load("../lib/brotli/common/transform.c", string)},
	{"dec/bit_reader", #load("../lib/brotli/dec/bit_reader.c", string)},
	{"dec/decode", #load("../lib/brotli/dec/decode.c", string)},
	{"dec/huffman", #load("../lib/brotli/dec/huffman.c", string)},
	{"dec/prefix", #load("../lib/brotli/dec/prefix.c", string)},
	{"dec/state", #load("../lib/brotli/dec/state.c", string)},
	{"dec/static_init", #load("../lib/brotli/dec/static_init.c", string)},
}

// The vendored files, for the cache's name: see `BUILT_IN_HASHES`.
BROTLI_HASHES :: [?]u64 {
	#load_hash("../lib/brotli/dictionary.gz", "fnv64a"),
	#load_hash("../lib/brotli/include/brotli/decode.h", "fnv64a"),
	#load_hash("../lib/brotli/include/brotli/port.h", "fnv64a"),
	#load_hash("../lib/brotli/include/brotli/shared_dictionary.h", "fnv64a"),
	#load_hash("../lib/brotli/include/brotli/types.h", "fnv64a"),
	#load_hash("../lib/brotli/common/constants.h", "fnv64a"),
	#load_hash("../lib/brotli/common/context.h", "fnv64a"),
	#load_hash("../lib/brotli/common/dictionary.h", "fnv64a"),
	#load_hash("../lib/brotli/common/platform.h", "fnv64a"),
	#load_hash("../lib/brotli/common/shared_dictionary_internal.h", "fnv64a"),
	#load_hash("../lib/brotli/common/static_init.h", "fnv64a"),
	#load_hash("../lib/brotli/common/transform.h", "fnv64a"),
	#load_hash("../lib/brotli/common/version.h", "fnv64a"),
	#load_hash("../lib/brotli/dec/bit_reader.h", "fnv64a"),
	#load_hash("../lib/brotli/dec/huffman.h", "fnv64a"),
	#load_hash("../lib/brotli/dec/prefix.h", "fnv64a"),
	#load_hash("../lib/brotli/dec/prefix_inc.h", "fnv64a"),
	#load_hash("../lib/brotli/dec/state.h", "fnv64a"),
	#load_hash("../lib/brotli/dec/static_init.h", "fnv64a"),
	#load_hash("../lib/brotli/common/constants.c", "fnv64a"),
	#load_hash("../lib/brotli/common/context.c", "fnv64a"),
	#load_hash("../lib/brotli/common/dictionary.c", "fnv64a"),
	#load_hash("../lib/brotli/common/platform.c", "fnv64a"),
	#load_hash("../lib/brotli/common/shared_dictionary.c", "fnv64a"),
	#load_hash("../lib/brotli/common/transform.c", "fnv64a"),
	#load_hash("../lib/brotli/dec/bit_reader.c", "fnv64a"),
	#load_hash("../lib/brotli/dec/decode.c", "fnv64a"),
	#load_hash("../lib/brotli/dec/huffman.c", "fnv64a"),
	#load_hash("../lib/brotli/dec/prefix.c", "fnv64a"),
	#load_hash("../lib/brotli/dec/state.c", "fnv64a"),
	#load_hash("../lib/brotli/dec/static_init.c", "fnv64a"),
}

// A digest of all the vendored codec sources a prepared strict runtime carries,
// in the same order prepare29.py concatenates them.
brotli_sources_digest :: proc() -> string {
	b := strings.builder_make()
	for h in BROTLI_HEADERS do strings.write_string(&b, h[1])
	for file in BROTLI_DECODER_C do strings.write_string(&b, file[1])
	strings.write_string(&b, BROTLI_DICTIONARY_GZ)
	return sha256_hex(transmute([]u8)strings.to_string(b))
}
