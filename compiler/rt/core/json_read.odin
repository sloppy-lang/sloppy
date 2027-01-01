package core

import "core:simd"

import "../abi"
import "../libc"

// What reads JSON straight into a type. A program's code for each type asks for what it wants next, as `$readJson` in src/prelude.slop says. It's only for
// what's right: where it isn't sure it gives up, and the long way in the prelude says what's wrong. So it can be stricter than that, and never looser.
Json_In :: struct {
	using state:  struct {
		text:             []u8, // with the NUL after it, which nothing here takes for the start of anything, so running into it stops whatever's reading
		at:               int,
		key:              string, // the last one, as it reads
		depth, max_depth: i64, // `json.decode`'s `maxDepth`
		seen:             int, // how many keys are noted
		casing:           int, // as `Json`'s
		tag:              ^abi.String, // or nil for `type`. It's lent
		escaped:          ^Key_Buffer, // what noted keys point into where they aren't in the text
		first:            bool, // an object or a list has been opened and nothing in it read yet
		failed:           bool,
	},
	// The keys noted of every object that's open, to find one that's there twice.
	seen_keys:    [SEEN_KEYS]string,
	// As `sl_string_hash` has it, so keys that a map can't tell apart cost what they cost there. Only from an object's 65th key on, and apart from the keys,
	// which are looked through more often and so are packed together.
	seen_hashes:  [SEEN_KEYS]u64,
}

@(private = "file")
SEEN_KEYS :: 256
_ :: simd // for where there are no VECTORS

@(private = "file")
Key_Buffer :: struct {
	previous:   ^Key_Buffer,
	room, slot: int, // `slot` is how many keys were noted when it was made
	bytes:      [0]u8,
}

// How many bytes JSON has as they are, up to a `"`, a `\` or a control character.
@(private)
json_plain :: #force_inline proc "contextless" (text: []u8) -> int {
	at := 0
	when VECTORS {
		for whole := len(text) &~ (size_of(Block) - 1); at < whole; at += size_of(Block) {
			block := block_at(text, at)
			special := simd.lanes_lt(block, Block(0x20)) | simd.lanes_eq(block, Block('"')) | simd.lanes_eq(block, Block('\\'))
			if lane, found := first(special); found do return at + lane
		}
	}
	for at < len(text) && text[at] >= 0x20 && text[at] != '"' && text[at] != '\\' do at += 1
	return at
}

@(export)
sl_json_in_new :: proc "c" (text: ^abi.String, max_depth: i64) -> ^Json_In {
	r := (^Json_In)(libc.malloc(size_of(Json_In)))
	if r == nil do libc.abort()
	r.state = {text = text.bytes[:text.len + 1], max_depth = max_depth}
	return r
}

@(export)
sl_json_in_free :: proc "c" (r: ^Json_In) {
	for r.escaped != nil do drop_key(r)
	libc.free(r)
}

@(private = "file")
drop_key :: proc "contextless" (r: ^Json_In) {
	key := r.escaped
	r.escaped = key.previous
	libc.free(key)
}

// What comes next, past any space.
@(private = "file")
next :: #force_inline proc "contextless" (r: ^Json_In) -> u8 {
	for {
		c := r.text[r.at]
		if c != ' ' && c != '\n' && c != '\t' && c != '\r' do return c
		r.at += 1
	}
}

@(private = "file")
left :: #force_inline proc "contextless" (r: ^Json_In) -> int {return len(r.text) - 1 - r.at}

@(export)
sl_json_in_finished :: proc "c" (r: ^Json_In) -> bool {
	_ = next(r)
	return !r.failed && left(r) == 0
}

@(export)
sl_json_in_failed :: proc "c" (r: ^Json_In) -> bool {return r.failed}

// The first byte of what comes next, which `json.Value`'s reader goes by. The text ends in a NUL, which starts nothing.
@(export)
sl_json_in_peek :: proc "c" (r: ^Json_In) -> i64 {return i64(next(r))}

@(private = "file")
opens :: #force_inline proc "contextless" (r: ^Json_In, bracket: u8) -> bool {
	if next(r) != bracket || r.depth >= r.max_depth do return false
	r.at += 1
	r.depth += 1
	r.first = true
	return true
}

@(export)
sl_json_in_object :: proc "c" (r: ^Json_In) -> bool {return opens(r, '{')}
@(export)
sl_json_in_array :: proc "c" (r: ^Json_In) -> bool {return opens(r, '[')}

// Whether there's another thing before the closing bracket, past the comma if there is one: 1, 0 at the end, which is read, or -1 if it's neither.
@(private = "file")
more :: #force_inline proc "contextless" (r: ^Json_In, bracket: u8) -> i64 {
	c := next(r)
	if c == bracket {
		r.at += 1
		r.depth -= 1
		r.first = false
		return 0
	}
	if r.first {
		r.first = false
		return 1
	}
	if c != ',' do return -1
	r.at += 1
	_ = next(r)
	return 1
}

// 1 and the bytes left from the start of the item, 0 at the end of the list, or -1 if it's wrong.
@(export)
sl_json_in_item :: proc "c" (r: ^Json_In) -> i64 {
	another := more(r, ']')
	return another <= 0 ? another : 1 + i64(left(r))
}

@(export)
sl_json_in_left :: proc "c" (r: ^Json_In) -> i64 {return i64(left(r))}

// Goes on just past a complete item of the outermost list, with `bytes_left` to go. A reader that gave up may have been several objects deep, and none of their
// keys are needed for the next item.
@(export)
sl_json_in_resume_list :: proc "c" (r: ^Json_In, bytes_left: i64) {
	r.at = len(r.text) - 1 - int(bytes_left)
	r.depth = 1
	r.first, r.failed = false, false
	r.seen = 0
}

// The next key of an object, as `sl_json_in_item`, and past its colon.
@(export)
sl_json_in_key :: proc "c" (r: ^Json_In) -> i64 {
	if another := more(r, '}'); another <= 0 do return another
	if r.text[r.at] != '"' do return -1
	start := r.at + 1
	end := start + json_plain(r.text[start:])
	if r.text[end] == '"' {
		r.key = string(r.text[start:end])
		r.at = end + 1
	} else if !escaped_key(r, start) {
		return -1
	}
	if next(r) != ':' do return -1
	r.at += 1
	return 1
}

// Known fields only compare the key, and maps take a copy. Only a note keeps what it points at, and it advances `seen`. So the next escaped key can be in the
// same buffer, unless it's still noted. They're let go of at the next escape, which keeps plain keys and the ends of objects cheap.
@(private = "file")
escaped_key :: #force_no_inline proc "contextless" (r: ^Json_In, start: int) -> bool {
	size, after := read_string(r.text, start, nil)
	if after < 0 do return false
	for r.escaped != nil && r.escaped.slot > r.seen do drop_key(r)
	if r.escaped != nil && r.escaped.slot == r.seen && r.escaped.room < size do drop_key(r)
	if r.escaped == nil || r.escaped.slot < r.seen {
		made := (^Key_Buffer)(libc.malloc(uint(size_of(Key_Buffer) + size)))
		if made == nil do libc.abort()
		made.previous, made.slot, made.room = r.escaped, r.seen, size
		r.escaped = made
	}
	bytes := raw_data(&r.escaped.bytes)
	read_string(r.text, start, bytes)
	r.key = string(bytes[:size])
	r.at = after
	return true
}

@(private = "file")
key_is :: #force_inline proc "contextless" (r: ^Json_In, name: string) -> bool {
	return len(r.key) == len(name) && libc.memcmp(raw_data(r.key), raw_data(name), len(name)) == 0
}

@(export)
sl_json_in_key_is :: proc "c" (r: ^Json_In, name: ^abi.String) -> bool {return key_is(r, text_of(name))}

// An unescaped key can itself have the separator in it, so it's compared with just this casing's spelling.
@(export)
sl_json_in_key_spelled :: proc "c" (r: ^Json_In, spellings: ^abi.String) -> bool {return key_is(r, spelling_of(text_of(spellings), r.casing))}

@(export)
sl_json_in_last_key :: proc "c" (r: ^Json_In) -> ^abi.String {return sl_string_copy(raw_data(r.key), i64(len(r.key)))}

// How a `json.Format` spells what's read from here on.
@(export)
sl_json_in_spell :: proc "c" (r: ^Json_In, casing: i64, tag: ^abi.String) {r.casing, r.tag = int(casing), tag}

@(private = "file")
tag_of :: #force_inline proc "contextless" (r: ^Json_In) -> string {
	return r.tag == nil ? "type" : text_of(r.tag)
}

@(export)
sl_json_in_tag_is :: proc "c" (r: ^Json_In) -> bool {return key_is(r, tag_of(r))}

// nil, or what's wrong if the format spells one of the variant's fields as the tag, as for writing it.
@(export)
sl_json_in_tag_free :: proc "c" (r: ^Json_In, variant, fields: ^abi.String) -> ^abi.String {
	return tag_clash(r.casing, tag_of(r), text_of(variant), text_of(fields))
}

// Notes of an object's keys, which start at its `mark`.

@(export)
sl_json_in_mark :: proc "c" (r: ^Json_In) -> i64 {return i64(r.seen)}
@(export)
sl_json_in_leave :: proc "c" (r: ^Json_In, mark: i64) {r.seen = int(mark)}

// Notes the last key, or says false if it's there already, or there's no more room for them.
@(export)
sl_json_in_note :: proc "c" (r: ^Json_In, mark: i64) -> bool {
	noted := r.seen_keys[mark:r.seen]
	// An object's first 64 keys are compared by what they read as: there are seldom more, and a hash of each costs more than those comparisons.
	if len(noted) >= 64 do return note_by_hash(r, int(mark))
	for key in noted do if key_is(r, key) do return false
	if r.seen == SEEN_KEYS do return false
	r.seen_keys[r.seen] = r.key
	r.seen += 1
	return true
}

// From the 65th the search is by hash, so a search of 256 is a comparison of numbers.
@(private = "file")
note_by_hash :: #force_no_inline proc "contextless" (r: ^Json_In, mark: int) -> bool {
	hash_of :: proc "contextless" (key: string) -> u64 {
		hash := u64(1469598103934665603)
		for c in transmute([]u8)key do hash = (hash ~ u64(c)) * 1099511628211
		return hash
	}
	if r.seen - mark == 64 { // the first past them, so the ones before get their hashes now
		for i in mark ..< r.seen do r.seen_hashes[i] = hash_of(r.seen_keys[i])
	}
	hash := hash_of(r.key)
	for i in mark ..< r.seen do if r.seen_hashes[i] == hash && key_is(r, r.seen_keys[i]) do return false
	if r.seen == SEEN_KEYS do return false
	r.seen_keys[r.seen], r.seen_hashes[r.seen] = r.key, hash
	r.seen += 1
	return true
}

// Where the number that starts at `from` ends, and whether it's a whole one.
@(private = "file")
number_end :: #force_inline proc "contextless" (text: []u8, from: int) -> (end: int, whole, ok: bool) {
	digits :: #force_inline proc "contextless" (text: []u8, from: int) -> (end: int) {
		end = from
		for is_digit(text[end]) do end += 1
		return
	}
	start := from + int(text[from] == '-')
	at := digits(text, start)
	if at == start || text[start] == '0' && at > start + 1 do return
	whole = true
	if text[at] == '.' {
		whole = false
		start = at + 1
		at = digits(text, start)
		if at == start do return
	}
	if text[at] == 'e' || text[at] == 'E' {
		whole = false
		start = at + 1
		if text[start] == '+' || text[start] == '-' do start += 1
		at = digits(text, start)
		if at == start do return
	}
	return at, whole, true
}

// A whole number, if that's what's next and it's under 2^64, without its sign, and where it ends.
@(private = "file")
whole_number :: #force_inline proc "contextless" (r: ^Json_In) -> (magnitude: u64, negative: bool, end: int, ok: bool) {
	negative = next(r) == '-'
	text, start := r.text, r.at + int(negative)
	for end = start; is_digit(text[end]); end += 1 {
		digit := u64(text[end] - '0')
		if end - start >= 19 && magnitude > (max(u64) - digit) / 10 do return // the first 19 always fit
		magnitude = magnitude * 10 + digit
	}
	count := end - start
	ok = count > 0 && (count == 1 || text[start] != '0') && text[end] != '.' && text[end] | 0x20 != 'e'
	return
}

@(export)
sl_json_in_int :: proc "c" (r: ^Json_In) -> i64 {
	magnitude, negative, end, ok := whole_number(r)
	if !ok || magnitude > u64(max(i64)) + u64(negative) { // one more for a negative, which reaches -2^63
		r.failed = true
		return 0
	}
	r.at = end
	return i64(negative ? 0 - magnitude : magnitude)
}

// All of a `u64`. `-0` is 0, as the long way reads it, and anything else that's negative is refused.
@(export)
sl_json_in_u64 :: proc "c" (r: ^Json_In) -> u64 {
	magnitude, negative, end, ok := whole_number(r)
	if !ok || negative && magnitude != 0 {
		r.failed = true
		return 0
	}
	r.at = end
	return magnitude
}

@(export)
sl_json_in_float :: proc "c" (r: ^Json_In) -> f64 {
	_ = next(r)
	if end, _, ok := number_end(r.text, r.at); ok {
		value := float_of(r.text[r.at:end])
		if abs(value) <= max(f64) {
			r.at = end
			return value
		}
	}
	r.failed = true
	return 0
}

// A number as it's written, or text, for a `Decimal`, which nothing of may go through a float. nil if it's neither.
@(export)
sl_json_in_number_or_text :: proc "c" (r: ^Json_In) -> ^abi.String {
	if next(r) == '"' do return sl_json_in_text(r)
	end, _, ok := number_end(r.text, r.at)
	if !ok {
		r.failed = true
		return nil
	}
	number := r.text[r.at:end]
	r.at = end
	return sl_string_copy(raw_data(number), i64(len(number)))
}

// Whether this word is next, which is read then.
@(private = "file")
word :: #force_inline proc "contextless" (r: ^Json_In, text: string) -> bool {
	// With a length that's known here this is a compare or two, where `==` is a call.
	if left(r) < len(text) || libc.memcmp(raw_data(r.text[r.at:]), raw_data(text), len(text)) != 0 do return false
	r.at += len(text)
	return true
}

@(export)
sl_json_in_bool :: proc "c" (r: ^Json_In) -> bool {
	_ = next(r)
	if word(r, "true") do return true
	if !word(r, "false") do r.failed = true
	return false
}

@(export)
sl_json_in_null :: proc "c" (r: ^Json_In) -> bool {
	_ = next(r)
	return word(r, "null")
}

@(export)
sl_json_in_text :: proc "c" (r: ^Json_In) -> ^abi.String {
	if next(r) == '"' {
		start := r.at + 1
		end := start + json_plain(r.text[start:])
		if r.text[end] != '"' do return escaped_text(r, start)
		r.at = end + 1
		return sl_string_copy(raw_data(r.text[start:]), i64(end - start))
	}
	r.failed = true
	return nil
}

// Out of line, so that most text, which has nothing escaped, doesn't pay for it.
@(private = "file")
escaped_text :: #force_no_inline proc "contextless" (r: ^Json_In, start: int) -> ^abi.String {
	size, after := read_string(r.text, start, nil)
	if after < 0 {
		r.failed = true
		return nil
	}
	s, bytes := new_string(size)
	read_string(r.text, start, raw_data(bytes))
	r.at = after
	return s
}

// Whether what's next is text that reads as `***`, which is what a `Redacted` was written as and can't be read back as. Or text that's wrong, which the reader
// gives up on anyway. Nothing is read.
@(export)
sl_json_in_hidden :: proc "c" (r: ^Json_In) -> bool {
	if next(r) != '"' do return false
	size, after := read_string(r.text, r.at + 1, nil)
	if after < 0 do return true
	if size != 3 do return false
	text: [3]u8 = ---
	read_string(r.text, r.at + 1, raw_data(&text))
	return string(text[:]) == "***"
}

// How many bytes the string that starts at `from` reads as, and where it ends, after its quote, or -1 if it's wrong. The bytes are written to `into`, if that
// isn't nil. Where it ends comes last because whoever reads on waits for that, and only the last result is given back in a register.
@(private = "file")
read_string :: proc "contextless" (text: []u8, from: int, into: [^]u8) -> (size, after: int) {
	at := from
	for {
		plain := json_plain(text[at:])
		if into != nil do copy_bytes(into[size:], text[at:][:plain])
		size += plain
		at += plain
		if text[at] == '"' do return size, at + 1
		if text[at] != '\\' do return 0, -1
		c := text[at + 1]
		at += 2
		switch c {
		case '"', '\\', '/':
		case 'b': c = 8
		case 'f': c = 12
		case 'n': c = '\n'
		case 'r': c = '\r'
		case 't': c = '\t'
		case 'u':
			char, next, ok := escaped_char(text, at)
			if !ok do return 0, -1
			word, count := encode_char(char)
			bytes := transmute([4]u8)word
			if into != nil do for b, i in bytes[:count] do into[size + i] = b
			size += count
			at = next
			continue
		case: return 0, -1
		}
		if into != nil do into[size] = c
		size += 1
	}
}

// The character that's after a `\u`, and where what follows it starts. A NUL, and half of a pair that has no other half, are for the long way to decide.
@(private = "file")
escaped_char :: proc "contextless" (text: []u8, from: int) -> (c: u32, after: int, ok: bool) {
	c = four_hex(text, from) or_return
	switch c {
	case 0, 0xDC00 ..= 0xDFFF: return
	case 0xD800 ..= 0xDBFF:
		if text[from + 4] != '\\' || text[from + 5] != 'u' do return
		low := four_hex(text, from + 6) or_return
		if low < 0xDC00 || low > 0xDFFF do return
		return 0x10000 + (c - 0xD800) << 10 + (low - 0xDC00), from + 10, true
	}
	return c, from + 4, true
}

@(private = "file")
four_hex :: proc "contextless" (text: []u8, from: int) -> (value: u32, ok: bool) {
	for at in from ..< from + 4 {
		digit: u8
		switch c := text[at]; c {
		case '0' ..= '9': digit = c - '0'
		case 'a' ..= 'f': digit = c - 'a' + 10
		case 'A' ..= 'F': digit = c - 'A' + 10
		case: return
		}
		value = value * 16 + u32(digit)
	}
	return value, true
}

// Past a value that isn't wanted, which still has to be right.
@(export)
sl_json_in_skip :: proc "c" (r: ^Json_In, mark: i64) -> bool {return skip(r)}

@(private = "file")
skip :: proc "contextless" (r: ^Json_In) -> bool {
	switch next(r) {
	case '"':
		_, after := read_string(r.text, r.at + 1, nil)
		if after < 0 do return false
		r.at = after
		return true
	case '{':
		if !opens(r, '{') do return false
		mark := sl_json_in_mark(r)
		for {
			another := sl_json_in_key(r)
			if another == 0 do break
			if another < 0 || !sl_json_in_note(r, mark) || !skip(r) do return false
		}
		sl_json_in_leave(r, mark)
		return true
	case '[':
		if !opens(r, '[') do return false
		for {
			another := more(r, ']')
			if another == 0 do return true
			if another < 0 || !skip(r) do return false
		}
	case 't': return word(r, "true")
	case 'f': return word(r, "false")
	case 'n': return word(r, "null")
	}
	end, _, ok := number_end(r.text, r.at)
	if ok do r.at = end
	return ok
}
