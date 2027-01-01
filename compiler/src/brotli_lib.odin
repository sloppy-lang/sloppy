package sloppy

import "core:strings"

// `import std/brotli` is sl_brotli.c with brotli 1.2.0's decoder under it. There's no encoder.
//
// brotli is from its GitHub tag archive, whose SHA-256 is 816c96e8e8f193b40151dad7e8ff37b1221d019dbcb9c35cd3fadbfe6477dfec. Only the decoder's files are here,
// unchanged, and its licence is lib/brotli/LICENSE. Its dictionary isn't dictionary_inc.h but lib/brotli/dictionary.gz, the same 122,784 bytes made with
// `gzip -9n`, whose SHA-256 is 20e42eb1b511c21806d4d227d07e5dd06877d8ce7b3a817f378f313653f35c70 as RFC 7932 gives it. The program holds those 58,916 bytes, and
// sl_brotli.c inflates them the first time it reads a stream, with `import std/gzip`'s inflater.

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

// A digest of all the vendored codec sources a prepared runtime carries,
// in the same order kit/prepare.py concatenates them.
brotli_sources_digest :: proc() -> string {
	b := strings.builder_make()
	for h in BROTLI_HEADERS do strings.write_string(&b, h[1])
	for file in BROTLI_DECODER_C do strings.write_string(&b, file[1])
	strings.write_string(&b, BROTLI_DICTIONARY_GZ)
	return sha256_hex(transmute([]u8)strings.to_string(b))
}
