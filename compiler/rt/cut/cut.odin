// `debug(value, depth:, items:, chars:, total:)`. Only a program that gives `debug` a limit has this. What the compiler writes for each type
// (src/backend_lab_cuts.odin) shows its values through it: past a limit nothing is written or walked, and `…` says so. They're calls in a release too, as a
// server has such code for each type of error it logs, and it's three times as much with these written out in it.
package cut

import "../abi"
import "../core"

@(private)
Cut :: struct {
	depth:  i64, // how many values inside one another are shown
	items:  i64, // of each list, map and record
	chars:  i64, // of each string
	total:  i64, // bytes in all
	inside: i64, // how many values it's in now
	full:   bool, // `total` was reached, so nothing more is shown
}

// `debug` of a value that `write` shows. A limit that isn't given is the largest number, and one below nought is nought.
@(export)
sl_out_cut_debug :: proc "c" (write: proc "c" (b: ^abi.Builder, c: ^Cut, value: rawptr), value: rawptr, depth, items, chars, total: i64) -> ^abi.String {
	b: abi.Builder = ---
	core.sl_b_init(&b)
	c := Cut{depth = max(depth, 0), items = max(items, 0), chars = max(chars, 0), total = max(total, 0)}
	write(&b, &c, value)
	return core.sl_b_finish(&b)
}

@(export)
sl_out_cut_full :: proc "c" (c: ^Cut) -> i64 {return i64(c.full)}

@(export)
sl_out_cut_text :: #force_no_inline proc "c" (b: ^abi.Builder, c: ^Cut, text: cstring) {
	write(b, c, string(text))
}

// After something was written: past `total` bytes it's cut at the last whole character before that, and `…` comes in its place.
@(export)
sl_out_cut_over :: #force_no_inline proc "c" (b: ^abi.Builder, c: ^Cut) {
	if c.full || b.len <= c.total do return
	for b.len = c.total; b.len > 0 && inside_character(b.bytes[b.len]); b.len -= 1 {}
	core.write_text(b, "…")
	c.full = true
}

// A string as itself, as `debug` shows one that isn't inside anything.
@(export)
sl_out_cut_string :: #force_no_inline proc "c" (b: ^abi.Builder, c: ^Cut, s: ^abi.String) {
	if c.full do return
	shown := shown_of(b, c, s)
	core.sl_b_bytes(b, s.bytes, shown)
	if shown < s.len do core.write_text(b, "…")
	sl_out_cut_over(b, c)
}

// A string inside another value, in quotes, with `…` inside them where it's cut.
@(export)
sl_out_cut_quoted :: #force_no_inline proc "c" (b: ^abi.Builder, c: ^Cut, s: ^abi.String) {
	if c.full do return
	part := s^
	part.len = shown_of(b, c, s)
	core.sl_b_quoted(b, &part)
	if part.len < s.len {
		b.len -= 1
		core.write_text(b, `…"`)
	}
	sl_out_cut_over(b, c)
}

// Goes into a value inside another, after `open`, which has its name in it, as `Quiet { `. One that's already `depth` deep is `…` and `close`, and then it's 0.
@(export)
sl_out_cut_open :: #force_no_inline proc "c" (b: ^abi.Builder, c: ^Cut, open, close: cstring) -> i64 {
	sl_out_cut_text(b, c, open)
	if c.full do return 0
	if c.inside >= c.depth {
		write(b, c, "…")
		sl_out_cut_text(b, c, close)
		return 0
	}
	c.inside += 1
	return 1
}

// Whether the item at `at` of a list, a map or a record is shown, after `before`, as `, n: `. If not it's 0, and so for all after it.
@(export)
sl_out_cut_next :: #force_no_inline proc "c" (b: ^abi.Builder, c: ^Cut, at: i64, before: cstring) -> i64 {
	if c.full do return 0
	if at >= c.items {
		write(b, c, at > 0 ? ", …" : "…")
		return 0
	}
	sl_out_cut_text(b, c, before)
	return i64(!c.full)
}

@(export)
sl_out_cut_close :: #force_no_inline proc "c" (b: ^abi.Builder, c: ^Cut, close: cstring) {
	c.inside -= 1
	sl_out_cut_text(b, c, close)
}

@(private)
write :: proc "contextless" (b: ^abi.Builder, c: ^Cut, text: string) {
	if c.full do return
	core.write_text(b, text)
	sl_out_cut_over(b, c)
}

// How many of a string's bytes are shown: `chars` characters, or as many as there's room for, so that a long one is never copied.
@(private)
shown_of :: proc "contextless" (b: ^abi.Builder, c: ^Cut, s: ^abi.String) -> i64 {
	most := min(c.chars, c.total - b.len)
	for byte, at in s.bytes[:s.len] {
		if inside_character(byte) do continue
		if most == 0 do return i64(at)
		most -= 1
	}
	return s.len
}

// Whether it's one of a character's bytes after the first.
@(private)
inside_character :: #force_inline proc "contextless" (byte: u8) -> bool {return byte & 0xC0 == 0x80}
