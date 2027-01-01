#+build !wasi
package core

import "core:strings"
import "core:testing"

import "../abi"

@(private = "file")
Case :: struct {
	bytes, hex, base32, base64: string,
}

@(private = "file", rodata)
CASES := []Case { // RFC 4648's own, and some bytes that the two base64 alphabets write differently
	{"", "", "", ""},
	{"f", "66", "MY======", "Zg=="},
	{"fo", "666f", "MZXQ====", "Zm8="},
	{"foo", "666f6f", "MZXW6===", "Zm9v"},
	{"foob", "666f6f62", "MZXW6YQ=", "Zm9vYg=="},
	{"fooba", "666f6f6261", "MZXW6YTB", "Zm9vYmE="},
	{"foobar", "666f6f626172", "MZXW6YTBOI======", "Zm9vYmFy"},
	{"\x00\xff", "00ff", "AD7Q====", "AP8="},
}

@(test)
writes_and_reads_every_encoding :: proc(t: ^testing.T) {
	for c in CASES {
		data := made_of(c.bytes)
		defer release(data)
		check :: proc(t: ^testing.T, made: ^abi.String, want: string, data: ^abi.String, kind: i64) {
			testing.expect_value(t, text_of(made), want)
			testing.expect_value(t, made.bytes[made.len], 0)
			back := sl_out_unbase(made, kind)
			if testing.expect(t, back != nil) {
				testing.expect_value(t, text_of(back), text_of(data))
				testing.expect_value(t, back.bytes[back.len], 0)
				testing.expect_value(t, back.refs, 1)
				release(back)
			}
			testing.expect_value(t, sl_out_unbase_fault(made, kind), 0)
			release(made)
		}
		unpadded :: proc(text: string) -> string {
			text := text
			for len(text) > 0 && text[len(text) - 1] == '=' do text = text[:len(text) - 1]
			return text
		}
		check(t, sl_out_hex(data), c.hex, data, 4)
		check(t, sl_out_base32(data, true), c.base32, data, 5)
		check(t, sl_out_base32(data, false), unpadded(c.base32), data, 5)
		check(t, sl_out_base64(data, false, true), c.base64, data, 6)
		check(t, sl_out_base64(data, false, false), unpadded(c.base64), data, 6)
		testing.expect_value(t, data.refs, 1)
	}
	data := made_of("\xfb\xff\xbf")
	defer release(data)
	for url in ([2]bool{false, true}) {
		made := sl_out_base64(data, url, true)
		testing.expect_value(t, text_of(made), url ? "-_-_" : "+/+/")
		other := sl_out_unbase(made, url ? 6 : 7) // in the other alphabet
		testing.expect(t, other == nil)
		release(made)
	}
}

@(test)
says_what_is_wrong_and_where :: proc(t: ^testing.T) {
	Wrong :: struct {
		text:  string,
		kind:  i64,
		at:    i64,
		fault: i64,
	}
	NOT_IN_ALPHABET, CUT_SHORT, BAD_PADDING, STRAY_BITS :: 1, 2, 3, 4
	for w in ([]Wrong {
		{"0g", 4, 1, NOT_IN_ALPHABET}, {"00 0", 4, 2, NOT_IN_ALPHABET}, {"00\xff0", 4, 2, NOT_IN_ALPHABET}, {"00=", 4, 2, NOT_IN_ALPHABET}, {"000", 4, 3, CUT_SHORT},
		{"MZXW6Y1B", 5, 6, NOT_IN_ALPHABET}, {"MZX=", 5, 3, CUT_SHORT}, {"MZXQ===", 5, 4, BAD_PADDING}, {"MZXR====", 5, 3, STRAY_BITS}, {"========", 5, 0, BAD_PADDING},
		{"Zm9v-_", 6, 4, NOT_IN_ALPHABET}, {"Zm9v+/", 7, 4, NOT_IN_ALPHABET}, {"Zm9vY", 6, 5, CUT_SHORT}, {"Zm9vYg=", 6, 6, BAD_PADDING}, {"Zg==Zg==", 6, 4, BAD_PADDING},
		{"Zm9v====", 6, 4, BAD_PADDING}, {"Zm9=x", 6, 4, BAD_PADDING}, {"Zh==", 6, 1, STRAY_BITS}, {"Zm9vYmF", 7, 6, STRAY_BITS}, {"Zm9v\xffmFy", 6, 4, NOT_IN_ALPHABET},
	}) {
		text := made_of(w.text)
		defer release(text)
		testing.expectf(t, sl_out_unbase(text, w.kind) == nil, "%q is taken", w.text)
		said := sl_out_unbase_fault(text, w.kind)
		testing.expectf(t, said == w.at * 8 + w.fault, "%q: %d at byte %d, not %d at byte %d", w.text, said & 7, said >> 3, w.fault, w.at)
	}
}

// Each byte where the last character of a whole group goes, and where there's no whole group, as the two are read in different ways.
@(test)
knows_every_character_of_each_alphabet :: proc(t: ^testing.T) {
	Alphabet :: struct {
		kind:         i64,
		group, width: int, // how many characters are a whole number of bytes, and how many bits each is worth
		letters:      string,
		any_case:     bool,
	}
	LETTERS :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
	for a in ([]Alphabet {
		{4, 2, 4, "0123456789abcdef", true}, {5, 8, 5, "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567", true}, {6, 4, 6, LETTERS + "+/", false}, {7, 4, 6, LETTERS + "-_", false},
	}) {
		for c in 0 ..< 256 {
			b := u8(c)
			worth := strings.index_byte(a.letters, b)
			if worth < 0 && a.any_case do worth = strings.index_byte(a.letters, b >= 'A' && b <= 'z' ? b ~ 0x20 : 0)
			if b == '=' && a.kind != 4 do continue // it's in none, but it can end one
			zero := a.letters[0]
			text: [8]u8 = zero
			text[a.group - 1] = b
			whole := made_of(string(text[:a.group]))
			defer release(whole)
			made := sl_out_unbase(whole, a.kind)
			if testing.expectf(t, (made != nil) == (worth >= 0), "kind %d takes byte %d: %v", a.kind, c, made != nil) && made != nil {
				testing.expectf(t, int(made.bytes[made.len - 1]) == worth, "kind %d, byte %d: worth %d", a.kind, c, made.bytes[made.len - 1])
				release(made)
			}
			if made == nil do testing.expect_value(t, sl_out_unbase_fault(whole, a.kind), i64(a.group - 1) * 8 + 1)

			// Two characters are one byte and some bits over, which have to be 0. So the second can only be one that's worth a multiple of what those bits hold.
			if a.kind == 4 do continue
			short := made_of(string([]u8{zero, b}))
			defer release(short)
			over := uint(2 * a.width - 8)
			fits := worth >= 0 && worth & (1 << over - 1) == 0
			made = sl_out_unbase(short, a.kind)
			testing.expectf(t, (made != nil) == fits, "kind %d takes byte %d as the second of two: %v", a.kind, c, made != nil)
			if made != nil {
				testing.expect_value(t, int(made.bytes[0]), worth >> over)
				release(made)
			} else {
				testing.expect_value(t, sl_out_unbase_fault(short, a.kind), 1 * 8 + (worth < 0 ? 1 : 4))
			}
		}
	}
}
