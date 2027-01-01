package core

import "../abi"
import "../libc"

// What `json.encode` writes into. A program's code for each type writes a piece at a time between `sl_json_new` and `sl_json_take`, as `$writeJson` in
// src/prelude.slop says.
Json :: struct {
	buffer:  []u8,
	size:    int, // of what's been written
	casing:  int, // a `json.Format`'s, by `Casing.__number`: 0 as written, then snake_case, kebab-case, PascalCase and camelCase
	tag:     []u8, // `"kind":`, written out, or nil for `"type":`
	depth:   int, // how many `{` and `[` are open
	numbers: bool, // a `Decimal` is a number, as `json.format(decimalForm: .Number)` has it
	sparse:  bool, // a `None` in an object is left out with its key, as `json.format(noneForm: .LeftOut)` has it
}

// Each level takes a writer's call or two, so a value nested deep enough would run out of stack, and this is well inside a task's stack in a debug build.
@(private = "file")
MAX_DEPTH :: 1000

@(export)
sl_json_new :: proc "c" () -> ^Json {
	j := (^Json)(libc.malloc(size_of(Json)))
	first := ([^]u8)(sl_buf_alloc(256))
	if j == nil || first == nil do libc.abort()
	j^ = {buffer = first[:256]}
	return j
}

@(export)
sl_json_free :: proc "c" (j: ^Json) {
	sl_buf_free(raw_data(j.buffer))
	give_back(j.tag)
	libc.free(j)
}

// What's been written, as a string. The buffer goes with it, so there's nothing to write into after this.
@(export)
sl_json_take :: proc "c" (j: ^Json) -> ^abi.String {
	bytes, size := j.buffer, j.size
	bytes[size] = 0
	j.buffer, j.size = nil, 0
	return sl_string_take(raw_data(bytes), i64(size))
}

// Where the next `count` bytes go, with room for the NUL that a string ends with after them. Whoever writes them counts them.
@(private = "file")
json_room :: #force_inline proc "contextless" (j: ^Json, count: int) -> []u8 {
	if len(j.buffer) - j.size < count + 1 do json_grow(j, count)
	return j.buffer[j.size:][:count]
}

@(private = "file", cold)
json_grow :: #force_no_inline proc "contextless" (j: ^Json, count: int) {
	size := max(len(j.buffer) * 2, j.size + count + 1)
	grown := ([^]u8)(sl_buf_grow(raw_data(j.buffer), uint(size)))
	if grown == nil do libc.abort()
	j.buffer = grown[:size]
}

@(private = "file")
json_add :: #force_inline proc "contextless" (j: ^Json, text: string) {
	copy_bytes(raw_data(json_room(j, len(text))), transmute([]u8)text)
	j.size += len(text)
}

// A piece of what's around the values: a bracket, a comma, or a key with what's before and after it.
@(private = "file")
json_piece :: #force_inline proc "contextless" (j: ^Json, piece: string) {
	if len(piece) == 0 do return
	// A piece that opens a level starts with `{` or `[` and doesn't end with `}` or `]`, and one that closes it is only that. `| 0x20` makes a `[` a `{` and a
	// `]` a `}`.
	switch piece[0] | 0x20 {
	case '{':
		if piece[len(piece) - 1] | 0x20 == '}' do break
		if j.depth >= MAX_DEPTH {
			fail(sl_where, "this is nested more than 1000 deep, which is too deep to write as JSON")
			return
		}
		j.depth += 1
	case '}':
		if len(piece) == 1 do j.depth -= 1
	}
	// The `,` between two entries, where the one before it was left out and this is now the object's first.
	unwanted := j.sparse && piece[0] == ',' && j.size > 0 && j.buffer[j.size - 1] == '{'
	json_add(j, piece[int(unwanted):])
}

@(export)
sl_json_raw :: proc "c" (j: ^Json, text: ^abi.String) {
	json_piece(j, text_of(text))
}

// A record's key, with what's around it, as each casing spells it: see `spelling_of`.
@(export)
sl_json_key :: proc "c" (j: ^Json, spellings: ^abi.String) {
	json_piece(j, spelling_of(text_of(spellings), j.casing))
}

// A `None`: `null`, or nothing where a format leaves them out. In an object its key goes too, with the `,` before it: what's written ends with the key and its
// `:`, and a `"` inside a key has a `\` before it, so the key starts at the last `"` that has none. In a list it stays `null`, as leaving it out would move the
// rest.
@(export)
sl_json_none :: proc "c" (j: ^Json) {
	if !j.sparse || j.size <= 2 || j.buffer[j.size - 1] != ':' {
		json_add(j, "null")
		return
	}
	at := j.size - 3
	for j.buffer[at] != '"' || j.buffer[at - 1] == '\\' do at -= 1
	if j.buffer[at - 1] == ',' do at -= 1
	j.size = at
}

@(export)
sl_json_text :: proc "c" (j: ^Json, text: ^abi.String) {
	rest := bytes_of(text)
	to := json_room(j, len(rest) + 2) // enough if nothing has to be escaped, and each thing that does makes sure of the room again
	to[0] = '"'
	at := 1
	for {
		plain := json_plain(rest)
		copy_bytes(raw_data(to[at:]), rest[:plain])
		at += plain
		if plain == len(rest) do break
		c := rest[plain]
		rest = rest[plain + 1:]
		j.size += at
		to = json_room(j, 6 + len(rest) + 1) // the longest this one can be, what's left, and the quote
		to[0] = '\\'
		at = 2
		switch c {
		case '"', '\\': to[1] = c
		case '\n': to[1] = 'n'
		case '\r': to[1] = 'r'
		case '\t': to[1] = 't'
		case:
			DIGITS := "0123456789abcdef"
			copy(to[1:], "u00")
			to[4], to[5] = DIGITS[c >> 4], DIGITS[c & 15]
			at = 6
		}
	}
	to[at] = '"'
	j.size += at + 1
}

// Between quotes, which is all it needs, as nothing in the alphabet is escaped.
@(export)
sl_json_base64 :: proc "c" (j: ^Json, data: ^abi.String) {
	size := base64_size(int(data.len), true)
	to := json_room(j, size + 2)
	to[0], to[size + 1] = '"', '"'
	base64_into(to[1:][:size], bytes_of(data), false, true)
	j.size += size + 2
}

@(export)
sl_json_int :: proc "c" (j: ^Json, value: i64) {
	room: [20]u8 = ---
	json_add(j, string(signed_digits_of(&room, value)))
}

// A `Decimal`'s text, which has nothing to escape.
@(export)
sl_json_decimal :: proc "c" (j: ^Json, text: ^abi.String) {
	if !j.numbers do json_add(j, `"`)
	json_add(j, text_of(text))
	if !j.numbers do json_add(j, `"`)
}

// How a `json.Format` has what's written from here on. Only a program that has one is given writers that ask.

@(export)
sl_json_spell :: proc "c" (j: ^Json, casing: i64, tag: ^abi.String) {
	j.casing = int(casing)
	// Written, copied, and taken back.
	start := j.size
	sl_json_text(j, tag)
	json_add(j, ":")
	give_back(j.tag)
	j.tag = space(u8, j.size - start)
	copy(j.tag, j.buffer[start:j.size])
	j.size = start
}

// Whether names are spelled in a casing, and not as they're written.
@(export)
sl_json_spells :: proc "c" (j: ^Json) -> bool {return j.casing != 0}
@(export)
sl_json_numbers :: proc "c" (j: ^Json) {j.numbers = true}
@(export)
sl_json_sparse :: proc "c" (j: ^Json) {j.sparse = true}

// A key as each casing spells it, in `Casing.__number`'s order, separated by a 1 byte, which written JSON can't contain. They're one string, as each string
// that's passed is counted on the way in and out. All five are always there. A reader asks for each field that a key could be, so this stays small enough for
// a release to have `sl_json_in_key_spelled` in the program itself.
@(private)
spelling_of :: proc "contextless" (spellings: string, casing: int) -> string {
	at, end := raw_data(spellings), raw_data(spellings)[len(spellings):]
	for _ in 0 ..< casing do at = ([^]u8)(libc.memchr(at, 1, uint(uintptr(end) - uintptr(at))))[1:]
	stop := ([^]u8)(libc.memchr(at, 1, uint(uintptr(end) - uintptr(at))))
	return string(at[:uintptr(stop == nil ? end : stop) - uintptr(at)])
}

// What's before the first `separator` and what's after it, or all of it and nothing.
@(private = "file")
cut_at :: #force_inline proc "contextless" (text: string, separator: u8) -> (before, after: string) {
	at := uintptr(libc.memchr(raw_data(text), i32(separator), len(text)))
	if at == 0 do return text, ""
	size := int(at - uintptr(raw_data(text)))
	return text[:size], text[size + 1:]
}

// A variant's fields go beside its tag, so one that a format spells as the tag would be one key twice. `fields` are each field's spellings, with a 2 byte
// between fields. What's wrong, if anything, is for the caller to panic with, so that `catchPanic` can catch it.
@(private)
tag_clash :: proc "contextless" (casing: int, tag, variant, fields: string) -> ^abi.String {
	rest := fields
	for len(rest) > 0 {
		field: string
		field, rest = cut_at(rest, 2)
		if spelling_of(field, casing) != tag do continue
		why: [512]u8 = ---
		length := libc.snprintf(raw_data(&why), len(why),
			"`%.*s` has a field that this format calls `%.*s`, which is what says which variant a union is, so one of the two needs another name",
			i32(len(variant)), raw_data(variant), i32(len(tag)), raw_data(tag))
		return sl_string_copy(raw_data(&why), i64(min(int(length), len(why) - 1)))
	}
	return nil
}

// The key that says which variant a union is, between what goes before and after it, for a variant with these fields. nil once it's written, or why it can't
// be.
@(export)
sl_json_tag :: proc "c" (j: ^Json, before, after, fields: ^abi.String) -> ^abi.String {
	tag := j.tag == nil ? `"type":` : string(j.tag)
	if fields.len > 0 {
		variant := text_of(after)[1:after.len - 1] // it's in quotes, and so is the tag
		if why := tag_clash(j.casing, tag[1:len(tag) - 2], variant, text_of(fields)); why != nil do return why
	}
	sl_json_raw(j, before)
	json_add(j, tag)
	sl_json_raw(j, after)
	return nil
}
