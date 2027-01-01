#+build !wasi
package cut

import "core:strings"
import "core:testing"
import "core:unicode/utf8"

import "../abi"
import "../core"

@(private = "file")
Value :: union {
	string,
	[]Value,
}

// As the compiler's code for text and for a list does it.
@(private = "file")
show :: proc "c" (b: ^abi.Builder, c: ^Cut, value: rawptr) {
	switch v in (^Value)(value) {
	case string:
		s := abi.String {
			bytes = raw_data(v),
			len   = i64(len(v)),
		}
		if c.inside == 0 do sl_out_cut_string(b, c, &s)
		else do sl_out_cut_quoted(b, c, &s)
	case []Value:
		if sl_out_cut_open(b, c, "[", "]") == 0 do return
		for &item, i in v {
			if sl_out_cut_next(b, c, i64(i), i == 0 ? "" : ", ") == 0 do break
			show(b, c, &item)
		}
		sl_out_cut_close(b, c, "]")
	}
}

@(private = "file")
ALL :: max(i64) // as the compiler has a limit that isn't given

@(private = "file")
shown :: proc(value: Value, depth := i64(ALL), items := i64(ALL), chars := i64(ALL), total := i64(ALL)) -> string {
	value := value
	made := sl_out_cut_debug(show, &value, depth, items, chars, total)
	defer core.release(made)
	return strings.clone(core.text_of(made), context.temp_allocator)
}

@(test)
cuts_at_each_limit :: proc(t: ^testing.T) {
	list := []Value{"a", []Value{`b "é" \`, []Value{""}}, ""}
	testing.expect_value(t, shown(list), `["a", ["b \"é\" \\", [""]], ""]`)
	testing.expect_value(t, shown(list, depth = 2), `["a", ["b \"é\" \\", […]], ""]`)
	testing.expect_value(t, shown(list, depth = 1), `["a", […], ""]`)
	testing.expect_value(t, shown(list, depth = 0), `[…]`)
	testing.expect_value(t, shown([]Value{[]Value{}, []Value{"a"}}, depth = 2), `[[], ["a"]]`)
	testing.expect_value(t, shown(list, items = 2), `["a", ["b \"é\" \\", [""]], …]`)
	testing.expect_value(t, shown(list, items = 1), `["a", …]`)
	testing.expect_value(t, shown(list, items = 0), `[…]`)
	testing.expect_value(t, shown(list, chars = 4), `["a", ["b \"é…", [""]], ""]`)
	testing.expect_value(t, shown(list, chars = 0), `["…", ["…", [""]], ""]`)
	testing.expect_value(t, shown(list, depth = -1, items = -5), `[…]`)
	testing.expect_value(t, shown(list, total = -1), `…`)
	testing.expect_value(t, shown([]Value{}, depth = 1, items = 0), `[]`)
	testing.expect_value(t, shown("héllo", depth = 0, items = 0), "héllo")
	testing.expect_value(t, shown("héllo", chars = 5), "héllo")
	testing.expect_value(t, shown("héllo", chars = 2), "hé…")
}

// Whatever `total` is, it's what would be shown without it, up to the last character that ends by then.
@(test)
cuts_all_of_it_at_a_character :: proc(t: ^testing.T) {
	list := []Value{"é\"€", []Value{"\U0001F600${", ""}, "a"}
	all := shown(list)
	for total in 0 ..< len(all) {
		end := total
		for !utf8.rune_start(all[end]) do end -= 1
		testing.expect_value(t, shown(list, total = i64(total)), strings.concatenate({all[:end], "…"}, context.temp_allocator))
	}
	testing.expect_value(t, shown(list, total = i64(len(all))), all)
}
