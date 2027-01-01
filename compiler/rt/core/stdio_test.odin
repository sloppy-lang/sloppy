#+build !wasi
package core

import "core:testing"

// What's read from stdin in `lines_are_whole_when_their_start_is_taken`, a piece at a time. Before each comes, another task takes that many bytes of what's
// waiting, one at a time, as C does.
@(private = "file")
PIECES := [?]struct {
	taken: int,
	text:  string,
}{{0, "ab"}, {2, "\ncd\nef"}, {1, "g\nhi"}, {1, "j"}, {1, "k\nlm"}, {2, ""}}

@(test)
lines_are_whole_when_their_start_is_taken :: proc(t: ^testing.T) {
	@(static) next: int
	on :: proc "c" (into: [^]u8, room: uint) -> i64 {
		if next == len(PIECES) do return 0
		piece := PIECES[next]
		next += 1
		for _ in 0 ..< piece.taken do sl_stdin_byte(-1)
		return i64(copy(into[:room], piece.text))
	}
	for want in ([?]string{"", "cd", "fg", "jk"}) {
		line := sl_stdin_line(on)
		if !testing.expect(t, line != nil, want) do return
		is_new(t, line, want)
	}
	testing.expect(t, sl_stdin_line(on) == nil, "what was left had been taken when the input ended")
	testing.expect(t, sl_stdin_line(on) == nil && sl_stdin_byte(-1) == -1)
}
