package unicode_text

import "../abi"
import "../core"

// Case, as Unicode's full mappings have it, so that `ß` is `SS` in capitals. No language has rules of its own here.

@(private)
Mapping :: enum {Lower, Upper, Fold} // folding is for comparing without case

// How a character changes, by `Mapping`, which is alike for many.
@(private)
Case :: struct {
	// What to add to it for the one character that it becomes. Only the low 16 bits change, as none of them leaves its plane.
	simple: [3]u16,
	// Where in `case_parts` the characters are that it becomes instead, or 0. They're for text, where one can become three.
	full: [3]u16,
}

// These three take the text.
@(export)
sl_unicode_lower :: proc "c" (s: ^abi.String) -> ^abi.String {return change_case(s, .Lower)}
@(export)
sl_unicode_upper :: proc "c" (s: ^abi.String) -> ^abi.String {return change_case(s, .Upper)}
@(export)
sl_unicode_fold :: proc "c" (s: ^abi.String) -> ^abi.String {return change_case(s, .Fold)}

// The letters of ASCII change the same way whatever else is in the text, so that's done first, and for most text that's all of it.
@(private = "file")
change_case :: #force_inline proc "contextless" (s: ^abi.String, $which: Mapping) -> ^abi.String {
	made, done := core.change_ascii_case(s, which == .Upper ? 'a' : 'A')
	return done ? made : change_rest(made, which)
}

// Of a text whose ASCII has changed already. Most text comes out as long as it was.
@(private = "file")
change_rest :: proc "contextless" (s: ^abi.String, which: Mapping) -> ^abi.String {
	text := core.bytes_of(s)
	made, to := core.new_string(len(text) + MOST)
	written := 0
	for at := 0; at < len(text); {
		if len(to) - written < MOST do made, to = lengthen(made, written)
		if text[at] < 0x80 {
			to[written] = text[at]
			at, written = at + 1, written + 1
			continue
		}
		c, size := first_char(text[at:])
		change := &cases[look_up(&case_of, c)]
		if full := change.full[int(which)]; full != 0 {
			for part in parts_at(full) do written = write_char(to, written, u32(part))
		} else if which == .Lower && c == CAPITAL_SIGMA && ends_word(text[:at], text[at + size:]) {
			written = write_char(to, written, FINAL_SIGMA)
		} else {
			written = write_char(to, written, changed(c, change.simple[int(which)]))
		}
		at += size
	}
	core.release(s)
	return end_text(made, written)
}

@(private = "file", cold)
lengthen :: #force_no_inline proc "contextless" (s: ^abi.String, written: int) -> (longer: ^abi.String, to: []u8) {
	longer, to = core.new_string(core.fit(int, s.len * 2))
	copy(to, s.bytes[:written])
	core.release(s)
	return
}

@(private = "file")
changed :: #force_inline proc "contextless" (c: u32, add: u16) -> u32 {
	return c &~ 0xFFFF | u32(u16(c) + add)
}

@(private = "file")
parts_at :: #force_inline proc "contextless" (at: u16) -> []u16 {
	return case_parts[at + 1:][:case_parts[at]]
}

@(private = "file")
CAPITAL_SIGMA, FINAL_SIGMA :: 0x3A3, 0x3C2

// Whether a letter between these is the last of its word, as Unicode has it: one with case comes before it and none after, whatever there is in between that case
// ignores, such as an accent or an apostrophe.
@(private = "file")
ends_word :: proc "contextless" (before, after: []u8) -> bool {
	before, after := before, after
	for {
		if len(before) == 0 do return false
		c, size := last_char(before)
		if !in_ranges(case_ignorable[:], c) {
			if !in_ranges(cased[:], c) do return false
			break
		}
		before = before[:len(before) - size]
	}
	for len(after) > 0 {
		c, size := first_char(after)
		if !in_ranges(case_ignorable[:], c) do return !in_ranges(cased[:], c)
		after = after[size:]
	}
	return true
}

// `ranges` are in order, each as its first character << 11 and how many more there are in it.
@(private = "file")
in_ranges :: proc "contextless" (ranges: []u32, c: u32) -> bool {
	from, to := 0, len(ranges)
	for from < to {
		middle := (from + to) / 2
		if c > ranges[middle] >> 11 + ranges[middle] & 0x7FF do from = middle + 1
		else do to = middle
	}
	return from < len(ranges) && c >= ranges[from] >> 11
}

// Whether two texts are the same once they're folded, without writing either.
@(export)
sl_unicode_equal_folded :: proc "c" (a, b: ^abi.String) -> bool {
	x, y := core.bytes_of(a), core.bytes_of(b)
	same := 0 // how far they're both ASCII, and the same
	for same < min(len(x), len(y)) && (x[same] | y[same]) < 0x80 {
		if fold_letter(x[same]) != fold_letter(y[same]) do return false
		same += 1
	}
	return equal_rest(x[same:], y[same:])
}

@(private = "file")
fold_letter :: #force_inline proc "contextless" (b: u8) -> u8 {
	return b ~ u8(b - 'A' < 26) << 5
}

@(private = "file")
equal_rest :: proc "contextless" (a, b: []u8) -> bool {
	x, y := Folded{text = a}, Folded{text = b}
	for {
		c, more := next_folded(&x)
		d, more_too := next_folded(&y)
		if c != d || more != more_too do return false
		if !more do return true
	}
}

@(private = "file")
Folded :: struct {
	text:  []u8,
	parts: []u16, // what's left of a character that became more than one
}

@(private = "file")
next_folded :: #force_inline proc "contextless" (f: ^Folded) -> (c: u32, more: bool) {
	if len(f.parts) > 0 {
		c, f.parts = u32(f.parts[0]), f.parts[1:]
		return c, true
	}
	if len(f.text) == 0 do return 0, false
	size: int
	c, size = first_char(f.text)
	f.text = f.text[size:]
	if c < 0x80 do return u32(fold_letter(u8(c))), true
	change := &cases[look_up(&case_of, c)]
	if change.full[int(Mapping.Fold)] != 0 {
		parts := parts_at(change.full[int(Mapping.Fold)])
		f.parts = parts[1:]
		return u32(parts[0]), true
	}
	return changed(c, change.simple[int(Mapping.Fold)]), true
}

// The one character that a `Char` becomes, which for `ß` is itself.
@(export)
sl_unicode_char_case :: proc "c" (c: u32, upper: bool) -> u32 {
	return changed(c, cases[look_up(&case_of, c)].simple[int(upper ? Mapping.Upper : Mapping.Lower)])
}
