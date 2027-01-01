package unicode_text

import "../abi"
import "../core"
import "../libc"

// Normalization, as Unicode's annex 15 has it, so that the same text is the same bytes: characters are taken apart, marks are put in order, and for NFC and NFKC
// what goes together is joined again.

@(private = "file")
Form :: enum i64 {NFC, NFD, NFKC, NFKD} // as the prelude numbers them

// A character, and what it is to those before it.
@(private = "file")
Part :: bit_field u32 {
	c:    u32 | 24,
	mark: u32 | 8, // where that is in `marks`. 0 is for what stands by itself, as most do
}
@(private)
Mark :: struct {
	class:  u8, // marks of different classes can be written in any order, and have one here. 0 is for what isn't a mark
	second: u8, // which it is of the characters that can be the second of a pair, or 0
}

// What comes before a character's own in `decompositions`: how many units there are for the canonical forms, which is none if only the others take it apart, and
// how many after those for compatibility, unless they're the same ones.
@(private = "file")
Decomposition :: bit_field u16 {
	canonical:  u16  | 5,
	compatible: u16  | 5,
	same:       bool | 1,
}

// It lends the text, which comes back held once more if it's sure to be in that form.
@(export)
sl_unicode_normalize :: proc "c" (s: ^abi.String, form: i64) -> ^abi.String {
	text, form := core.bytes_of(s), Form(form)
	largest: u8
	for b in text do largest = max(largest, b)
	// Nothing changes in ASCII, and in NFC nothing before U+0300, where the characters begin that have a byte of 0xCC or more.
	if largest < (form == .NFC ? 0xCC : 0x80) {
		core.retain(s)
		return s
	}
	parts: core.Pile(Part)
	for rest := text; len(rest) > 0; {
		c, size := first_char(rest)
		take_apart(&parts, c, form == .NFKC || form == .NFKD)
		rest = rest[size:]
	}
	sort_marks(core.all(parts))
	if form == .NFC || form == .NFKC do parts.count = join(core.all(parts))

	length := 0
	for part in core.all(parts) do length += 1 + int(part.c >= 0x80) + int(part.c >= 0x800) + int(part.c >= 0x1_0000)
	made, to := core.new_string(length + 3) // as four bytes are written for the last one too
	at := 0
	for part in core.all(parts) do at = write_char(to, at, part.c)
	libc.free(parts.items)
	return end_text(made, length)
}

@(private = "file")
take_apart :: proc "contextless" (parts: ^core.Pile(Part), c: u32, compatible: bool) {
	at := look_up(&decomposition_of, c)
	if at == 0 {
		push(parts, c)
		return
	}
	head := Decomposition(decompositions[at])
	units := decompositions[at + 1:][:head.canonical]
	if compatible && !head.same do units = decompositions[at + 1 + head.canonical:][:head.compatible]
	if len(units) == 0 do push(parts, c)
	for i := 0; i < len(units); i += 1 {
		unit := u32(units[i])
		if unit - 0xD800 < 0x400 { // the first of two that are one character, as it's in UTF-16
			i += 1
			unit = 0x1_0000 + (unit - 0xD800) << 10 + (u32(units[i]) - 0xDC00)
		}
		push(parts, unit)
	}
}

// Korean syllables are a block of every first consonant with every vowel and every last consonant or none, in order, so what one is made of is worked out.
@(private)
SYLLABLES, FIRSTS, VOWELS, LASTS :: 0xAC00, 0x1100, 0x1161, 0x11A7 // LASTS is where none would be, and the first one after it
@(private)
FIRST_COUNT, VOWEL_COUNT, LAST_COUNT, SYLLABLE_COUNT :: 19, 21, 28, 19 * 21 * 28
@(private = "file")
KOREAN :: 1 // where `marks` has the vowels and the last consonants

@(private = "file")
push :: #force_inline proc "contextless" (parts: ^core.Pile(Part), c: u32) {
	if syllable := c - SYLLABLES; syllable < SYLLABLE_COUNT {
		core.push(parts, Part{c = FIRSTS + syllable / (VOWEL_COUNT * LAST_COUNT)})
		core.push(parts, Part{c = VOWELS + syllable / LAST_COUNT % VOWEL_COUNT, mark = KOREAN})
		if syllable % LAST_COUNT != 0 do core.push(parts, Part{c = LASTS + syllable % LAST_COUNT, mark = KOREAN})
		return
	}
	core.push(parts, Part{c = c, mark = u32(look_up(&mark_of, c))})
}

@(private = "file")
class_of :: #force_inline proc "contextless" (part: Part) -> u8 {
	return marks[part.mark].class
}

// Puts each run of marks in order of their classes, with those of one class as they came.
@(private = "file")
sort_marks :: proc "contextless" (parts: []Part) {
	for start := 0; start < len(parts); start += 1 {
		if class_of(parts[start]) == 0 do continue
		end := start + 1
		for end < len(parts) && class_of(parts[end]) != 0 do end += 1
		sort_run(parts[start:end])
		start = end
	}
}

// A short run, as real text has, is sorted in place. A long one, which only made-up text has, is counted into place, so text from outside can't make this take time
// that grows with the square of its length.
@(private = "file")
sort_run :: proc "contextless" (run: []Part) {
	if len(run) <= 32 {
		for i := 1; i < len(run); i += 1 {
			part, at := run[i], i
			for ; at > 0 && class_of(run[at - 1]) > class_of(part); at -= 1 do run[at] = run[at - 1]
			run[at] = part
		}
		return
	}
	next: [257]int // first how many there are of the class before, and then where the next one of each goes
	for part in run do next[int(class_of(part)) + 1] += 1
	for class in 1 ..< len(next) do next[class] += next[class - 1]
	sorted := core.space(Part, len(run))
	for part in run {
		sorted[next[class_of(part)]] = part
		next[class_of(part)] += 1
	}
	copy(run, sorted)
	core.give_back(sorted)
}

// Joins each character with the last one before it that isn't a mark, if the two make one and nothing between them is in the way, and says how many are left.
@(private = "file")
join :: proc "contextless" (parts: []Part) -> int {
	if len(parts) == 0 do return 0
	base, kept := 0, 1
	before := class_of(parts[0]) // of the last one that was kept. If that's a mark, it's in the way of anything that isn't of a higher class
	for part in parts[1:] {
		mark := marks[part.mark]
		if part.mark != 0 && (before == 0 || before < mark.class) {
			if made := joined(parts[base].c, part.c, mark.second); made != 0 {
				parts[base].c = made
				continue
			}
		}
		if mark.class == 0 do base = kept
		before = mark.class
		parts[kept] = part
		kept += 1
	}
	return kept
}

// The one character that two are, or 0. `second` is what `marks` says of the second one.
@(private = "file")
joined :: proc "contextless" (a, b: u32, second: u8) -> u32 {
	if a - FIRSTS < FIRST_COUNT && b - VOWELS < VOWEL_COUNT do return SYLLABLES + ((a - FIRSTS) * VOWEL_COUNT + (b - VOWELS)) * LAST_COUNT
	if a - SYLLABLES < SYLLABLE_COUNT && (a - SYLLABLES) % LAST_COUNT == 0 && b - LASTS - 1 < LAST_COUNT - 1 do return a + (b - LASTS)
	if second == 0 do return 0
	pair := a << 8 | u32(second)
	from, to := 0, len(pairs)
	for from < to {
		middle := (from + to) / 2
		if pairs[middle] < pair do from = middle + 1
		else do to = middle
	}
	return from < len(pairs) && pairs[from] == pair ? made_of_pairs[from] : 0
}
