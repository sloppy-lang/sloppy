// The runtime every program has: memory and counting, text, numbers, files, and what happens when something fails. A program's code, the runtime's other parts and
// the C of packages call what's exported here, whose names start with `sl_`.
//
// None of it has a `context`: a program's code and its C have none to give.
package core

import "base:intrinsics"

import "../abi"
import "../libc"

// The object keeps what it points at, so a program, its C and this can each count it.
retain :: #force_inline proc "contextless" (o: ^abi.Object) {
	if o == nil do return
	if intrinsics.expect(o.flags != {}, false) do sl_retain_slow(o)
	else do o.refs += 1
}

release :: #force_inline proc "contextless" (o: ^abi.Object) {
	if o == nil do return
	if intrinsics.expect(o.flags != {}, false) {
		sl_release_slow(o)
		return
	}
	o.refs -= 1
	if o.refs == 0 do sl_free(o)
}

// Whether nothing else holds this, so it can be changed in place. An immortal object never is.
unique :: #force_inline proc "contextless" (o: ^abi.Object) -> bool {
	return o.flags == {} && o.refs == 1
}

// What a string or `Bytes` holds.
bytes_of :: #force_inline proc "contextless" (s: ^abi.String) -> []u8 {
	return s.bytes[:s.len]
}

text_of :: #force_inline proc "contextless" (s: ^abi.String) -> string {
	return string(s.bytes[:s.len])
}

// The character at a byte, and where the next one starts.
char_at :: #force_inline proc "contextless" (s: ^abi.String, at: i64) -> (c: u32, next: i64) {
	lead := s.bytes[at]
	if lead < 0x80 do return u32(lead), at + 1
	c = sl_char_decode(s, at, &next)
	return
}

// What a panic says about where it was. `sl_where`, which the program sets right before it calls a built-in function, is nil on a thread where it hasn't yet.
place_said :: proc "contextless" (place: cstring) -> cstring {
	return place != nil ? place : "a built-in function"
}

// Ends the task that did it, if the program has tasks, and comes back then. Otherwise it ends the program.
fail :: proc "contextless" (place, why: cstring) {
	if sl_panic_soft_hook != nil do sl_panic_soft_hook(place, why)
	else do sl_panic(place, why)
}

// What the runtime relies on being true of its own state, checked in every build, release included. A failure is the runtime's mistake, or that of C linked with it, and
// the state it would unwind through is what's wrong. So it says where and what, and stops there. Each costs a compare and a branch that's never taken, so it's only
// for what's that cheap to check.
invariant :: #force_inline proc "contextless" (condition: bool, text := #caller_expression(condition), at := #caller_location) {
	if intrinsics.expect(!condition, false) do broken(cstring(raw_data(text)), cstring(raw_data(at.file_path)), at.line)
}

// The same, for a check that showed up in a timing: only a build under a sanitizer has it, which the tests run under.
invariant_slow :: #force_inline proc "contextless" (condition: bool, text := #caller_expression(condition), at := #caller_location) {
	when SANITIZED do if intrinsics.expect(!condition, false) do broken(cstring(raw_data(text)), cstring(raw_data(at.file_path)), at.line)
}

// What it's given are constants, which Odin puts a 0 after. It doesn't take the location itself, as each check would then have a constant of 40 bytes for its own, with two
// addresses in it that are put right when the program starts.
@(private, cold)
broken :: proc "contextless" (text, file: cstring, line: i32) -> ! {
	said: [512]u8
	libc.snprintf(raw_data(said[:]), len(said), "%s:%d: %s", file, line, text)
	sl_invariant_failed(cstring(raw_data(said[:])))
}

TRACE :: #config(TRACE, false) // a panic can name the functions it went through, as in a build that kept its symbols
RELEASE :: #config(RELEASE, false) // the release's, whose writer has its own of the five procedures that are called the most
SIM :: #config(SIM, false) // for a program with a `sim test`, which runs on a clock and a network of its own
MUSL :: #config(MUSL, false) // linked with musl, whose malloc and memcpy are slow at what's small, and not with glibc

// A test has Odin's own flag. The kit has a define, as it's clang that puts a sanitizer's code in there: see kit/prepare.
ADDRESS_SANITIZER :: .Address in ODIN_SANITIZER_FLAGS || #config(ADDRESS_SANITIZER, false)
THREAD_SANITIZER :: .Thread in ODIN_SANITIZER_FLAGS || #config(THREAD_SANITIZER, false)
SANITIZED :: ADDRESS_SANITIZER || THREAD_SANITIZER

// Working space from malloc, with nothing in it.
space :: proc "contextless" ($T: typeid, count: int) -> []T {
	at := ([^]T)(libc.malloc(uint(max(count, 1) * size_of(T))))
	if at == nil do libc.abort()
	return at[:count]
}

give_back :: proc "contextless" (space: []$T) {
	libc.free(raw_data(space))
}
