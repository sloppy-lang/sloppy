package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// `import std/zstd` is sl_zstd.c, the decoder, with zstd 1.5.7's own decoder under it. Its encoder is sl_zstd_enc.c with zstd's, built only in a program that
// calls something named `sl_zstd_enc_`, as `CRYPTO_OPENSSL_LIB` is. zstd's match finders for levels above 4 are most of the encoder's size and compile time, so
// they're built only when a program might ask for one of those levels: see `note_zstd_level`.
//
// zstd is from its release tarball, whose SHA-256 is eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3. Only the files a build compiles are
// here, unchanged: not the threads, the dictionary builder, the legacy formats or the assembly. Its licence is lib/zstd/LICENSE.
ZSTD_ENC_LIB := Library {
	name = "zstd",
	c_name = "sl_zstd_enc",
	c = #load("../lib/sl_zstd_enc.c", string),
	on_tasks = true,
	extra = build_zstd_encoder,
}
ZSTD_ENC_PREFIX :: "sl_zstd_enc_"

// What every part of zstd is built with: no assembly, no BMI2 copies, one Huffman decoder and one sequence decoder, and no error strings, which make the decoder
// 49 KB rather than 125, and 3 to 10% slower. Nothing in it is visible outside the program, so a shared library with a zstd of its own keeps its own. Small pieces
// are worked on a task's stack, which has a guard page, as `ON_TASKS_FLAGS` says.
@(private = "file")
ZSTD_FLAGS := []string {
	"-fvisibility=hidden", "-fstack-clash-protection", "-DZSTDLIB_VISIBLE=", "-DZSTDERRORLIB_VISIBLE=", "-DZSTD_DISABLE_ASM", "-DDYNAMIC_BMI2=0", "-DHUF_FORCE_DECOMPRESS_X1",
	"-DZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT", "-DZSTD_STRIP_ERROR_STRINGS", "-DZSTD_LEGACY_SUPPORT=0", "-DZSTD_NO_TRACE",
}

// Levels 1 to 4 need only the fast and double-fast match finders. Without the rest, the encoder is 204 KB rather than 505, and compiles in a third of the time.
@(private = "file")
ZSTD_LOW_LEVELS := []string {
	"-DZSTD_EXCLUDE_GREEDY_BLOCK_COMPRESSOR", "-DZSTD_EXCLUDE_LAZY_BLOCK_COMPRESSOR", "-DZSTD_EXCLUDE_LAZY2_BLOCK_COMPRESSOR", "-DZSTD_EXCLUDE_BTLAZY2_BLOCK_COMPRESSOR",
	"-DZSTD_EXCLUDE_BTOPT_BLOCK_COMPRESSOR", "-DZSTD_EXCLUDE_BTULTRA_BLOCK_COMPRESSOR",
}

// The encoder's files those flags change, which are built once for each way. The rest are the same either way.
@(private = "file")
ZSTD_BY_LEVELS := []string{"compress/zstd_compress", "compress/zstd_lazy", "compress/zstd_opt", "compress/zstd_ldm"}

// zstd's headers, written under `zstd/` in the cache, where the files above include them.
@(private = "file")
write_zstd_headers :: proc(cc: C_Compiler) {
	for header in ZSTD_HEADERS {
		path := fmt.aprintf("%s/zstd/%s", cc.cache, header[0])
		if path_exists(path) do continue
		_ = make_directories(filepath.dir(path))
		write_atomic(path, header[1])
	}
}

// Writes and queues zstd's files, and returns their objects. `flags` go after `ZSTD_FLAGS`, and `tag` names objects built with them.
@(private = "file")
build_zstd_files :: proc(cc: C_Compiler, files: [][2]string, flags: []string, tag: string, out: ^[dynamic]string) {
	all := make([dynamic]string)
	append(&all, ..ZSTD_FLAGS)
	append(&all, ..flags)
	for file in files {
		source := fmt.aprintf("%s/zstd/%s.c", cc.cache, file[0])
		if !path_exists(source) {
			_ = make_directories(filepath.dir(source))
			write_atomic(source, file[1])
		}
		object := fmt.aprintf("%s/zstd/%s%s.o", cc.cache, file[0], tag)
		compile_once(cc, source, object, all[:])
		append(out, object)
	}
}

// `import std/zstd`'s decoder, and what the encoder shares with it.
build_zstd_decoder :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_zstd_headers(cc)
	out := make([dynamic]string)
	build_zstd_files(cc, ZSTD_DECODER_C, nil, "", &out)
	return out[:]
}

@(private = "file")
build_zstd_encoder :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_zstd_headers(cc)
	out := make([dynamic]string)
	same := make([dynamic][2]string)
	by_levels := make([dynamic][2]string)
	for file in ZSTD_ENCODER_C {
		if slice_has(ZSTD_BY_LEVELS, file[0]) do append(&by_levels, file)
		else do append(&same, file)
	}
	build_zstd_files(cc, same[:], nil, "", &out)
	if program_zstd_all_levels() do build_zstd_files(cc, by_levels[:], nil, "-all", &out)
	else do build_zstd_files(cc, by_levels[:], ZSTD_LOW_LEVELS, "-low", &out)
	return out[:]
}

@(private = "file")
slice_has :: proc(list: []string, s: string) -> bool {
	for each in list do if each == s do return true
	return false
}

// The index of `level` among this function's parameters if it's one of those that pass a level on to zstd's encoder, or -1.
zstd_level_param :: proc(f: ^Fn_Info) -> int {
	if f == nil || f.owner != nil || f.decl == nil || f.decl.body == nil do return -1
	takes := (f.library == "zstd" && (f.name == "compress" || f.name == "compressor")) || (f.library == "http" && f.name == "zstd")
	if !takes do return -1
	for p, i in f.params do if p.name == "level" do return i
	return -1
}

// A level written out, as `3` or a top-level `let` that's `3`.
written_level :: proc(e: ^Expr) -> (int, bool) {
	if e == nil do return 0, false
	e := e
	if res, is_const := e.res.(Res_Const); is_const && res.binding.const_value != nil do e = res.binding.const_value
	lit, is_int := e.v.(Int_Lit)
	if !is_int do return 0, false
	text, _ := strings.replace_all(lit.text, "_", "", context.temp_allocator)
	n, ok := strconv.parse_int(text)
	return n, ok
}

ZSTD_HEADERS := [][2]string {
	{"zstd.h", #load("../lib/zstd/zstd.h", string)},
	{"zstd_errors.h", #load("../lib/zstd/zstd_errors.h", string)},
	{"common/allocations.h", #load("../lib/zstd/common/allocations.h", string)},
	{"common/bits.h", #load("../lib/zstd/common/bits.h", string)},
	{"common/bitstream.h", #load("../lib/zstd/common/bitstream.h", string)},
	{"common/compiler.h", #load("../lib/zstd/common/compiler.h", string)},
	{"common/cpu.h", #load("../lib/zstd/common/cpu.h", string)},
	{"common/debug.h", #load("../lib/zstd/common/debug.h", string)},
	{"common/error_private.h", #load("../lib/zstd/common/error_private.h", string)},
	{"common/fse.h", #load("../lib/zstd/common/fse.h", string)},
	{"common/huf.h", #load("../lib/zstd/common/huf.h", string)},
	{"common/mem.h", #load("../lib/zstd/common/mem.h", string)},
	{"common/portability_macros.h", #load("../lib/zstd/common/portability_macros.h", string)},
	{"common/xxhash.h", #load("../lib/zstd/common/xxhash.h", string)},
	{"common/zstd_deps.h", #load("../lib/zstd/common/zstd_deps.h", string)},
	{"common/zstd_internal.h", #load("../lib/zstd/common/zstd_internal.h", string)},
	{"common/zstd_trace.h", #load("../lib/zstd/common/zstd_trace.h", string)},
	{"compress/clevels.h", #load("../lib/zstd/compress/clevels.h", string)},
	{"compress/hist.h", #load("../lib/zstd/compress/hist.h", string)},
	{"compress/zstd_compress_internal.h", #load("../lib/zstd/compress/zstd_compress_internal.h", string)},
	{"compress/zstd_compress_literals.h", #load("../lib/zstd/compress/zstd_compress_literals.h", string)},
	{"compress/zstd_compress_sequences.h", #load("../lib/zstd/compress/zstd_compress_sequences.h", string)},
	{"compress/zstd_compress_superblock.h", #load("../lib/zstd/compress/zstd_compress_superblock.h", string)},
	{"compress/zstd_cwksp.h", #load("../lib/zstd/compress/zstd_cwksp.h", string)},
	{"compress/zstd_double_fast.h", #load("../lib/zstd/compress/zstd_double_fast.h", string)},
	{"compress/zstd_fast.h", #load("../lib/zstd/compress/zstd_fast.h", string)},
	{"compress/zstd_lazy.h", #load("../lib/zstd/compress/zstd_lazy.h", string)},
	{"compress/zstd_ldm_geartab.h", #load("../lib/zstd/compress/zstd_ldm_geartab.h", string)},
	{"compress/zstd_ldm.h", #load("../lib/zstd/compress/zstd_ldm.h", string)},
	{"compress/zstd_opt.h", #load("../lib/zstd/compress/zstd_opt.h", string)},
	{"compress/zstd_preSplit.h", #load("../lib/zstd/compress/zstd_preSplit.h", string)},
	{"decompress/zstd_ddict.h", #load("../lib/zstd/decompress/zstd_ddict.h", string)},
	{"decompress/zstd_decompress_block.h", #load("../lib/zstd/decompress/zstd_decompress_block.h", string)},
	{"decompress/zstd_decompress_internal.h", #load("../lib/zstd/decompress/zstd_decompress_internal.h", string)},
}
ZSTD_DECODER_C := [][2]string {
	{"common/entropy_common", #load("../lib/zstd/common/entropy_common.c", string)},
	{"common/error_private", #load("../lib/zstd/common/error_private.c", string)},
	{"common/fse_decompress", #load("../lib/zstd/common/fse_decompress.c", string)},
	{"common/xxhash", #load("../lib/zstd/common/xxhash.c", string)},
	{"common/zstd_common", #load("../lib/zstd/common/zstd_common.c", string)},
	{"decompress/huf_decompress", #load("../lib/zstd/decompress/huf_decompress.c", string)},
	{"decompress/zstd_ddict", #load("../lib/zstd/decompress/zstd_ddict.c", string)},
	{"decompress/zstd_decompress_block", #load("../lib/zstd/decompress/zstd_decompress_block.c", string)},
	{"decompress/zstd_decompress", #load("../lib/zstd/decompress/zstd_decompress.c", string)},
}
ZSTD_ENCODER_C := [][2]string {
	{"compress/fse_compress", #load("../lib/zstd/compress/fse_compress.c", string)},
	{"compress/hist", #load("../lib/zstd/compress/hist.c", string)},
	{"compress/huf_compress", #load("../lib/zstd/compress/huf_compress.c", string)},
	{"compress/zstd_compress", #load("../lib/zstd/compress/zstd_compress.c", string)},
	{"compress/zstd_compress_literals", #load("../lib/zstd/compress/zstd_compress_literals.c", string)},
	{"compress/zstd_compress_sequences", #load("../lib/zstd/compress/zstd_compress_sequences.c", string)},
	{"compress/zstd_compress_superblock", #load("../lib/zstd/compress/zstd_compress_superblock.c", string)},
	{"compress/zstd_double_fast", #load("../lib/zstd/compress/zstd_double_fast.c", string)},
	{"compress/zstd_fast", #load("../lib/zstd/compress/zstd_fast.c", string)},
	{"compress/zstd_lazy", #load("../lib/zstd/compress/zstd_lazy.c", string)},
	{"compress/zstd_ldm", #load("../lib/zstd/compress/zstd_ldm.c", string)},
	{"compress/zstd_opt", #load("../lib/zstd/compress/zstd_opt.c", string)},
	{"compress/zstd_preSplit", #load("../lib/zstd/compress/zstd_preSplit.c", string)},
}

// The vendored files, for the cache's name: see `BUILT_IN_HASHES`.
ZSTD_HASHES :: [?]u64 {
	#load_hash("../lib/zstd/zstd.h", "fnv64a"),
	#load_hash("../lib/zstd/zstd_errors.h", "fnv64a"),
	#load_hash("../lib/zstd/common/allocations.h", "fnv64a"),
	#load_hash("../lib/zstd/common/bits.h", "fnv64a"),
	#load_hash("../lib/zstd/common/bitstream.h", "fnv64a"),
	#load_hash("../lib/zstd/common/compiler.h", "fnv64a"),
	#load_hash("../lib/zstd/common/cpu.h", "fnv64a"),
	#load_hash("../lib/zstd/common/debug.h", "fnv64a"),
	#load_hash("../lib/zstd/common/error_private.h", "fnv64a"),
	#load_hash("../lib/zstd/common/fse.h", "fnv64a"),
	#load_hash("../lib/zstd/common/huf.h", "fnv64a"),
	#load_hash("../lib/zstd/common/mem.h", "fnv64a"),
	#load_hash("../lib/zstd/common/portability_macros.h", "fnv64a"),
	#load_hash("../lib/zstd/common/xxhash.h", "fnv64a"),
	#load_hash("../lib/zstd/common/zstd_deps.h", "fnv64a"),
	#load_hash("../lib/zstd/common/zstd_internal.h", "fnv64a"),
	#load_hash("../lib/zstd/common/zstd_trace.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/clevels.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/hist.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_compress_internal.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_compress_literals.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_compress_sequences.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_compress_superblock.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_cwksp.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_double_fast.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_fast.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_lazy.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_ldm_geartab.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_ldm.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_opt.h", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_preSplit.h", "fnv64a"),
	#load_hash("../lib/zstd/decompress/zstd_ddict.h", "fnv64a"),
	#load_hash("../lib/zstd/decompress/zstd_decompress_block.h", "fnv64a"),
	#load_hash("../lib/zstd/decompress/zstd_decompress_internal.h", "fnv64a"),
	#load_hash("../lib/zstd/common/entropy_common.c", "fnv64a"),
	#load_hash("../lib/zstd/common/error_private.c", "fnv64a"),
	#load_hash("../lib/zstd/common/fse_decompress.c", "fnv64a"),
	#load_hash("../lib/zstd/common/xxhash.c", "fnv64a"),
	#load_hash("../lib/zstd/common/zstd_common.c", "fnv64a"),
	#load_hash("../lib/zstd/decompress/huf_decompress.c", "fnv64a"),
	#load_hash("../lib/zstd/decompress/zstd_ddict.c", "fnv64a"),
	#load_hash("../lib/zstd/decompress/zstd_decompress_block.c", "fnv64a"),
	#load_hash("../lib/zstd/decompress/zstd_decompress.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/fse_compress.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/hist.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/huf_compress.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_compress.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_compress_literals.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_compress_sequences.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_compress_superblock.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_double_fast.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_fast.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_lazy.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_ldm.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_opt.c", "fnv64a"),
	#load_hash("../lib/zstd/compress/zstd_preSplit.c", "fnv64a"),
}

// A digest of all the vendored codec sources a prepared strict runtime carries,
// in the same order prepare29.py concatenates them.
zstd_sources_digest :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, ZSTD_ENC_LIB.c)
	for h in ZSTD_HEADERS do strings.write_string(&b, h[1])
	for file in ZSTD_DECODER_C do strings.write_string(&b, file[1])
	for file in ZSTD_ENCODER_C do strings.write_string(&b, file[1])
	return sha256_hex(transmute([]u8)strings.to_string(b))
}
