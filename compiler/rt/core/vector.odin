package core

import "base:intrinsics"
import "core:simd"

// What's looked through 16 bytes at a time where every CPU of a kind can: with SSE2 on x86-64, and with NEON on ARM64. Elsewhere, as on WebAssembly, it's a byte
// at a time, and that's also how the bytes after the last whole block go. So nothing past the end is ever read.
@(private)
VECTORS :: ODIN_ARCH == .amd64 || ODIN_ARCH == .arm64

@(private)
Block :: #simd[16]u8

// The 16 bytes from `at`, all of which have to be there.
@(private)
block_at :: #force_inline proc "contextless" (bytes: []u8, at: int) -> Block {
	return intrinsics.unaligned_load((^Block)(raw_data(bytes[at:][:16])))
}

// The first lane that matched, if one did. A lane that did is all ones, as `simd.lanes_eq` and the like leave it.
@(private)
first :: #force_inline proc "contextless" (matches: Block) -> (lane: int, found: bool) {
	when ODIN_ARCH == .amd64 {
		bits := transmute(u16)simd.extract_msbs(matches)
		return int(intrinsics.count_trailing_zeros(bits)), bits != 0
	} else {
		// NEON has nothing that takes a bit of each lane. The middle byte of each two lanes has 4 bits of each, in order.
		pairs := simd.shr(transmute(#simd[8]u16)matches, 4)
		bits := transmute(u64)simd.swizzle(transmute(Block)pairs, 0, 2, 4, 6, 8, 10, 12, 14)
		return int(intrinsics.count_trailing_zeros(bits) / 4), bits != 0
	}
}

@(private)
all_ascii :: #force_inline proc "contextless" (block: Block) -> bool {
	when ODIN_ARCH == .amd64 do return transmute(u16)simd.extract_msbs(block) == 0
	else do return simd.reduce_max(block) < 0x80
}

// Fewer than 16 bytes, with zeros after them. They come from the two ends, which overlap if it's less than both, so none past the end is read.
@(private)
in_words :: #force_inline proc "contextless" (bytes: []u8) -> [2]u64 {
	word_at :: #force_inline proc "contextless" ($Word: typeid, bytes: []u8, at: uint) -> u64 {
		return u64(intrinsics.unaligned_load((^Word)(&bytes[at])))
	}
	n := uint(len(bytes))
	switch n {
	case 0: return {}
	case 1 ..< 4: return {u64(bytes[0]) | u64(bytes[n / 2]) << (n / 2 * 8) | u64(bytes[n - 1]) << ((n - 1) * 8), 0}
	case 4 ..< 8: return {word_at(u32, bytes, 0) | word_at(u32, bytes, n - 4) << ((n - 4) * 8), 0}
	}
	return {word_at(u64, bytes, 0), word_at(u64, bytes, n - 8) >> ((15 - n) * 8) >> 8}
}

// Looking bytes up in a table of 16: each lane gets the one that its lane of `at` says, or 0 if that's 0xFF. Every ARM64 CPU can do so, but on x86-64 it takes SSSE3,
// which those from before 2006 don't have. So a procedure that uses this has to be marked with `enable_target_feature = LOOK_UP`, and only be called where
// `can_look_up` says so. `simd.runtime_swizzle` isn't for x86-64: without SSSE3 in the whole build it goes a byte at a time, and takes 0xFF for 15.
when ODIN_ARCH == .amd64 {
	@(private)
	LOOK_UP :: "ssse3"

	@(private, enable_target_feature = LOOK_UP)
	look_up :: #force_inline proc "contextless" (table, at: Block) -> Block {
		return pshufb(table, at)
	}

	@(private = "file", default_calling_convention = "none")
	foreign _ {
		@(link_name = "llvm.x86.ssse3.pshuf.b.128")
		pshufb :: proc(table, at: Block) -> Block ---
	}

	// The CPU is asked once.
	@(private)
	can_look_up :: #force_inline proc "contextless" () -> bool {
		answer := intrinsics.atomic_load_explicit(&has_ssse3, .Relaxed)
		if answer == .Not_Asked {
			_, _, features, _ := intrinsics.x86_cpuid(1, 0)
			answer = features & (1 << 9) != 0 ? .Yes : .No
			intrinsics.atomic_store_explicit(&has_ssse3, answer, .Relaxed)
		}
		return answer == .Yes
	}

	@(private = "file")
	has_ssse3: enum u8 {Not_Asked, No, Yes}
} else {
	@(private)
	LOOK_UP :: ""

	@(private)
	look_up :: #force_inline proc "contextless" (table, at: Block) -> Block {
		return simd.runtime_swizzle(table, at)
	}

	@(private)
	can_look_up :: #force_inline proc "contextless" () -> bool {
		return true
	}
}
