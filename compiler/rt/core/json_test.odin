#+build !wasi
package core

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"

import "../abi"

// Writes a text that's only for this call.
@(private = "file")
put :: proc(j: ^Json, write: proc "c" (j: ^Json, text: ^abi.String), text: string) {
	s := made_of(text)
	defer release(s)
	write(j, s)
}

// Everything that was written, and the end of the writer.
@(private = "file")
is_written :: proc(t: ^testing.T, j: ^Json, want: string, loc := #caller_location) {
	is_new(t, sl_json_take(j), want, loc)
	sl_json_free(j)
}

@(test)
writes_a_record :: proc(t: ^testing.T) {
	j := sl_json_new()
	put(j, sl_json_raw, `{"id":`)
	sl_json_int(j, min(i64))
	put(j, sl_json_raw, `,"name":`)
	put(j, sl_json_text, "a \"b\"\n")
	put(j, sl_json_raw, `,"data":`)
	put(j, sl_json_base64, "\x00\xff")
	put(j, sl_json_raw, `,"price":`)
	put(j, sl_json_decimal, "9.90")
	put(j, sl_json_raw, `,"none":`)
	sl_json_none(j)
	put(j, sl_json_raw, `}`)
	is_written(t, j, `{"id":-9223372036854775808,"name":"a \"b\"\n","data":"AP8=","price":"9.90","none":null}`)
}

// Each byte there is to escape, at each place in the 16 bytes that are looked at together and past them.
@(test)
escapes_what_has_to_be :: proc(t: ^testing.T) {
	plain := strings.repeat("\u00E9", 20, context.temp_allocator)
	for before in 0 ..= 40 do for c in u8(0) ..< 0x80 {
		text := fmt.tprintf("%s%c\u00E9", plain[:before &~ 1], rune(c))
		escaped := fmt.tprintf("%c", rune(c))
		switch c {
		case '"': escaped = `\"`
		case '\\': escaped = `\\`
		case '\n': escaped = `\n`
		case '\r': escaped = `\r`
		case '\t': escaped = `\t`
		case 0 ..< 0x20: escaped = fmt.tprintf(`\u%04x`, c)
		}
		j := sl_json_new()
		put(j, sl_json_text, text)
		is_written(t, j, fmt.tprintf("\"%s%s\u00E9\"", plain[:before &~ 1], escaped))
	}
	for count in 0 ..= 200 { // and nothing else, which is when it's the longest
		j := sl_json_new()
		put(j, sl_json_text, strings.repeat("\x01", count, context.temp_allocator))
		is_written(t, j, fmt.tprintf("\"%s\"", strings.repeat(`\u0001`, count, context.temp_allocator)))
	}
}

// Keys have each casing's spelling in them, from the first, which is as written, to the fifth.
@(test)
writes_as_a_format_has_it :: proc(t: ^testing.T) {
	FIRST :: "{\"userId\":\x01{\"user_id\":\x01{\"user-id\":\x01{\"UserId\":\x01{\"userId\":"
	LAST :: ",\"lastName\":\x01,\"last_name\":\x01,\"last-name\":\x01,\"LastName\":\x01,\"lastName\":"
	kind := made_of("kind")
	none := made_of("")
	defer {release(kind); release(none)}
	wanted := []string {
		`{"userId":1,"lastName":2}`,
		`{"user_id":1,"last_name":2}`,
		`{"user-id":1,"last-name":2}`,
		`{"UserId":1,"LastName":2}`,
		`{"userId":1,"lastName":2}`,
	}
	for want, casing in wanted {
		j := sl_json_new()
		sl_json_spell(j, i64(casing), kind)
		testing.expect_value(t, sl_json_spells(j), casing > 0)
		put(j, sl_json_key, FIRST)
		sl_json_int(j, 1)
		put(j, sl_json_key, LAST)
		sl_json_int(j, 2)
		put(j, sl_json_raw, "}")
		is_written(t, j, want)
	}

	j := sl_json_new()
	sl_json_sparse(j)
	sl_json_numbers(j)
	put(j, sl_json_raw, `{"a":`)
	sl_json_none(j)
	put(j, sl_json_raw, `,"b, \":":`) // the key has a quote in it, and what's before the next key too
	sl_json_none(j)
	put(j, sl_json_raw, `,"c":`)
	put(j, sl_json_decimal, "1.50")
	put(j, sl_json_raw, `,"d":`)
	sl_json_none(j)
	put(j, sl_json_raw, `,"e":[`)
	sl_json_none(j)
	put(j, sl_json_raw, `]}`)
	is_written(t, j, `{"c":1.50,"e":[null]}`)
}

@(private = "file")
CLASH :: "`Paid` has a field that this format calls `kind`, which is what says which variant a union is, so one of the two needs another name"

@(test)
says_which_variant_it_is :: proc(t: ^testing.T) {
	kind, open, variant, fields := made_of("kind"), made_of("{"), made_of(`"Paid"`), made_of("amount\x01amount\x02theKind\x01kind")
	defer {release(kind); release(open); release(variant); release(fields)}
	j := sl_json_new()
	testing.expect_value(t, sl_json_tag(j, open, variant, fields), nil)
	sl_json_spell(j, 1, kind)
	is_new(t, sl_json_tag(j, open, variant, fields), CLASH)
	sl_json_spell(j, 0, kind)
	testing.expect_value(t, sl_json_tag(j, open, variant, fields), nil)
	is_written(t, j, `{"type":"Paid"{"kind":"Paid"`)
}

@(test)
writes_no_deeper_than_the_stack_goes :: proc(t: ^testing.T) {
	catch_failures()
	j := sl_json_new()
	for _ in 0 ..< 1000 do put(j, sl_json_raw, `[`)
	put(j, sl_json_raw, `[]`)
	put(j, sl_json_raw, `]`)
	put(j, sl_json_raw, `{"a":`)
	testing.expect_value(t, said_on_failing(t), "")
	put(j, sl_json_raw, `[`)
	testing.expect_value(t, said_on_failing(t), "this is nested more than 1000 deep, which is too deep to write as JSON")
	sl_json_free(j)
}

// A reader of this text, which it's only lent. Both go at the end of the block that has them.
@(private = "file", deferred_out = drop_reader)
reader_of :: proc(text: string, max_depth := i64(128)) -> (r: ^Json_In, s: ^abi.String) {
	s = made_of(text)
	return sl_json_in_new(s, max_depth), s
}
@(private = "file")
drop_reader :: proc(r: ^Json_In, s: ^abi.String) {
	sl_json_in_free(r)
	release(s)
}

// Whether all of it is one right value, read as one that isn't wanted.
@(private = "file")
is_right :: proc(text: string, max_depth := i64(128)) -> bool {
	r, _ := reader_of(text, max_depth)
	return sl_json_in_skip(r, 0) && sl_json_in_finished(r)
}

@(test)
reads_a_record :: proc(t: ^testing.T) {
	id, name := made_of("id"), made_of("name")
	defer {release(id); release(name)}
	r, _ := reader_of(" { \"id\" : -7 , \"more\" : [ { } , 1.5 ] ,\n\"na\\u006de\":\"x\",\"ok\":true,\"none\":null } ")
	testing.expect_value(t, sl_json_in_peek(r), '{')
	testing.expect(t, sl_json_in_object(r))
	mark := sl_json_in_mark(r)
	testing.expect(t, sl_json_in_key(r) == 1 && sl_json_in_key_is(r, id) && !sl_json_in_key_is(r, name) && sl_json_in_note(r, mark))
	testing.expect_value(t, sl_json_in_int(r), -7)
	testing.expect(t, sl_json_in_key(r) == 1 && sl_json_in_note(r, mark) && sl_json_in_skip(r, mark))
	testing.expect(t, sl_json_in_key(r) == 1 && sl_json_in_key_is(r, name) && sl_json_in_note(r, mark))
	is_new(t, sl_json_in_text(r), "x")
	testing.expect(t, sl_json_in_key(r) == 1 && sl_json_in_note(r, mark) && sl_json_in_bool(r))
	testing.expect_value(t, sl_json_in_key(r), 1)
	is_new(t, sl_json_in_last_key(r), "none")
	testing.expect(t, !sl_json_in_finished(r) && sl_json_in_null(r))
	testing.expect_value(t, sl_json_in_key(r), 0)
	sl_json_in_leave(r, mark)
	testing.expect(t, sl_json_in_finished(r) && !sl_json_in_failed(r))
}

@(test)
reads_numbers_that_fit :: proc(t: ^testing.T) {
	TWO_TO_63 :: 9223372036854775808.0
	Case :: struct {
		text:  string,
		int:   Maybe(i64),
		u64:   Maybe(u64),
		float: Maybe(f64),
	}
	for c in ([]Case {
		{"0", 0, 0, 0},
		{"-0", 0, 0, 0},
		{"9223372036854775807", max(i64), 1 << 63 - 1, TWO_TO_63},
		{"9223372036854775808", nil, 1 << 63, TWO_TO_63},
		{"-9223372036854775808", min(i64), nil, -TWO_TO_63},
		{"-9223372036854775809", nil, nil, -TWO_TO_63},
		{"18446744073709551615", nil, max(u64), 2 * TWO_TO_63},
		{"18446744073709551616", nil, nil, 2 * TWO_TO_63},
		{"100000000000000000000", nil, nil, 1e20},
		{"1.5", nil, nil, 1.5},
		{"1e2", nil, nil, 100},
		{"-2.5E-1", nil, nil, -0.25},
		{"1e-400", nil, nil, 0},
		{"1e400", nil, nil, nil},
		{"01", nil, nil, nil},
		{"-", nil, nil, nil},
		{"+1", nil, nil, nil},
		{".5", nil, nil, nil},
		{"1.", nil, nil, nil},
		{"1e", nil, nil, nil},
		{"1e+", nil, nil, nil},
		{"nan", nil, nil, nil},
		{`"1"`, nil, nil, nil},
		{"", nil, nil, nil},
	}) {
		a, _ := reader_of(c.text)
		as_int := sl_json_in_int(a)
		testing.expectf(t, c.int == nil ? sl_json_in_failed(a) : sl_json_in_finished(a) && as_int == c.int, "%s is the int %d", c.text, as_int)
		b, _ := reader_of(c.text)
		as_u64 := sl_json_in_u64(b)
		testing.expectf(t, c.u64 == nil ? sl_json_in_failed(b) : sl_json_in_finished(b) && as_u64 == c.u64, "%s is the u64 %d", c.text, as_u64)
		f, _ := reader_of(c.text)
		as_float := sl_json_in_float(f)
		testing.expectf(t, c.float == nil ? sl_json_in_failed(f) : sl_json_in_finished(f) && as_float == c.float, "%s is the float %f", c.text, as_float)
		testing.expectf(t, is_right(c.text) == (c.float != nil || c.text == "1e400" || c.text == `"1"`), "%s", c.text)
	}
	r, _ := reader_of("-0.0")
	testing.expect(t, math.sign_bit(sl_json_in_float(r)))
}

@(test)
reads_text :: proc(t: ^testing.T) {
	for c in ([][2]string {
		{`""`, ""},
		{`"plain \u00e9 é, and more than sixteen bytes"`, "plain \u00E9 \u00E9, and more than sixteen bytes"},
		{`"\"\\\/\b\f\n\r\t"`, "\"\\/\b\f\n\r\t"},
		{`"\u0001\u007F\u07ff\u0800\uFFFF"`, "\x01\x7F\u07FF\u0800\uFFFF"},
		{`"\uD83D\ude00 \uDBFF\uDFFF"`, "\U0001F600 \U0010FFFF"},
	}) {
		r, _ := reader_of(c[0])
		made := sl_json_in_text(r)
		if testing.expectf(t, made != nil && sl_json_in_finished(r), "%s", c[0]) do is_new(t, made, c[1])
	}
	wrong := []string {
		``,
		`1`,
		`"`,
		`"a`,
		`"\"`,
		`"\x"`,
		`"\u12"`,
		`"\u12g4"`,
		"\"a\x01\"",
		"\"a\nb\"",
		"\"a\x00b\"",
		`"\u0000"`, // the long way decides about it, and about half of a pair
		`"\ud800"`,
		`"\ud800\n"`,
		`"\ud800\u0041"`,
		`"\ud800\ue000"`,
		`"\udc00"`,
	}
	for text in wrong {
		r, _ := reader_of(text)
		testing.expectf(t, sl_json_in_text(r) == nil && sl_json_in_failed(r), "%q", text)
	}
	for c in ([]struct {
		text:   string,
		hidden: bool,
	}{{`"***"`, true}, {` "\u002a*\u002A"`, true}, {`"**"`, false}, {`"****"`, false}, {`"*a*"`, false}, {`null`, false}, {`"wrong`, true}}) {
		r, _ := reader_of(c.text)
		testing.expectf(t, sl_json_in_hidden(r) == c.hidden, "%s", c.text)
	}
}

@(test)
reads_no_further_than_the_text :: proc(t: ^testing.T) {
	whole := `{"a":[1,-2.5e+3,"x\ud83d\ude00\n"],"b":{"c":true,"d":false,"\u0065":null}}`
	testing.expect(t, is_right(whole))
	for _, end in whole do testing.expectf(t, !is_right(whole[:end]), "%s", whole[:end])
	wrong := []string {
		"{} 1",
		"{]",
		"[}",
		"[1,]",
		"[,1]",
		"[1 2]",
		`{"a"}`,
		`{"a":}`,
		`{"a":1,}`,
		`{,"a":1}`,
		`{a:1}`,
		`{"a":1 "b":2}`,
		"True",
		"nulL",
		"\x00",
		"[\x00]",
	}
	for text in wrong do testing.expectf(t, !is_right(text), "%q", text)
}

@(test)
reads_no_deeper_than_it_may :: proc(t: ^testing.T) {
	testing.expect(t, is_right(`[{"a":[1]},[[2]]]`, 3))
	testing.expect(t, !is_right(`[{"a":[1]},[[2]]]`, 2))
	testing.expect(t, !is_right("[]", 0))
}

// An object's 65th key is where the way of finding one that's there twice changes, and 256 of every object that's open is the most it can note.
@(test)
finds_a_key_that_is_there_twice :: proc(t: ^testing.T) {
	object :: proc(keys: int, last: string) -> string {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '{')
		for i in 0 ..< keys do fmt.sbprintf(&b, `"key%d":%d,`, i, i)
		fmt.sbprintf(&b, `"%s":null}`, last)
		return strings.to_string(b)
	}
	for keys in ([]int{1, 2, 63, 64, 65, 66, 255}) {
		testing.expectf(t, is_right(object(keys, "last")), "%d keys", keys + 1)
		for twice in ([]int{0, keys / 2, keys - 1}) {
			testing.expectf(t, !is_right(object(keys, fmt.tprintf("key%d", twice))), "%d keys, and key%d again", keys, twice)
			testing.expectf(t, !is_right(object(keys, fmt.tprintf(`\u006bey%d`, twice))), "%d keys, and key%d again, escaped", keys, twice)
		}
	}
	testing.expect(t, !is_right(object(256, "last")))
	testing.expect(t, is_right(fmt.tprintf(`[%s,%s]`, object(200, "last"), object(200, "last")))) // the first one's are forgotten
	inside := "null"
	for objects in 1 ..= 5 {
		inside, _ = strings.replace(object(63, "last"), "null", inside, 1, context.temp_allocator)
		testing.expectf(t, is_right(inside) == (objects <= 4), "%d objects of 64 keys inside one another", objects)
	}
}

// A key with an escape in it is unescaped into a buffer, which the next one uses too, unless it's still noted.
@(test)
keeps_the_keys_it_notes :: proc(t: ^testing.T) {
	INSIDE :: `{"\u0061":{"\u0062":1,"\u0063":{"\u0061":2},"longer \u0064":3},"\u0062":4,"\u0063":{"\u0064":5}`
	testing.expect(t, is_right(INSIDE + `}`))
	for key in ([]string{"a", "b", "c", `\u0061`, `\u0062`, `\u0063`}) do testing.expectf(t, !is_right(fmt.tprintf(`%s,"%s":6}`, INSIDE, key)), "%s again", key)
	for key in ([]string{"d", `\u0064`, `longer d`}) do testing.expectf(t, is_right(fmt.tprintf(`%s,"%s":6}`, INSIDE, key)), "%s", key)
}

// How `json.decode` of a list goes on after an item that the long way had to read.
@(test)
goes_on_after_an_item :: proc(t: ^testing.T) {
	r, _ := reader_of(`[1,{"a":{"b":"?"}},3]`)
	testing.expect(t, sl_json_in_array(r))
	testing.expect_value(t, sl_json_in_item(r), 1 + 20)
	testing.expect_value(t, sl_json_in_int(r), 1)
	testing.expect_value(t, sl_json_in_item(r), 1 + 18)
	testing.expect(t, sl_json_in_object(r) && sl_json_in_key(r) == 1 && sl_json_in_note(r, 0) && sl_json_in_object(r))
	_ = sl_json_in_int(r)
	testing.expect(t, sl_json_in_failed(r))
	sl_json_in_resume_list(r, 3)
	testing.expect_value(t, sl_json_in_left(r), 3)
	testing.expect_value(t, sl_json_in_mark(r), 0)
	testing.expect_value(t, sl_json_in_item(r), 1 + 2)
	testing.expect_value(t, sl_json_in_int(r), 3)
	testing.expect(t, sl_json_in_item(r) == 0 && sl_json_in_finished(r))
}

@(test)
reads_as_a_format_has_it :: proc(t: ^testing.T) {
	spellings, kind := made_of("userId\x01user_id\x01user-id"), made_of("kind")
	variant, fields := made_of("Paid"), made_of("theKind\x01kind")
	defer {release(spellings); release(kind); release(variant); release(fields)}
	r, _ := reader_of(`{"type":1,"user_id":2,"kind":3}`)
	testing.expect(t, sl_json_in_object(r) && sl_json_in_key(r) == 1 && sl_json_in_tag_is(r) && sl_json_in_skip(r, 0))
	testing.expect(t, sl_json_in_key(r) == 1 && !sl_json_in_key_spelled(r, spellings) && !sl_json_in_tag_is(r))
	testing.expect_value(t, sl_json_in_tag_free(r, variant, fields), nil)
	sl_json_in_spell(r, 1, kind)
	testing.expect(t, sl_json_in_key_spelled(r, spellings) && sl_json_in_skip(r, 0))
	testing.expect(t, sl_json_in_key(r) == 1 && sl_json_in_tag_is(r))
	is_new(t, sl_json_in_tag_free(r, variant, fields), CLASH)
}
