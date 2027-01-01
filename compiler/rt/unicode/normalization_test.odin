#+build !wasi
package unicode_text

import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

import "../core"

// The Unicode Character Database's own test: in each line, what five columns of text are in each form. Its first part lists every character that some form changes.
@(test)
normalizes_as_unicode_says :: proc(t: ^testing.T) {
	lines := #load("../../tests/unicode/NormalizationTest.txt", string)
	listed := make([]bool, utf8.MAX_RUNE + 1)
	defer delete(listed)
	checked := 0
	part: string
	for line in strings.split_lines_iterator(&lines) {
		if strings.has_prefix(line, "@Part") do part = line[:6]
		if line == "" || line[0] == '#' || line[0] == '@' do continue
		columns: [5]string
		rest := line
		for &column in columns {
			field, _ := strings.split_iterator(&rest, ";")
			column = text_of_hex(field)
		}
		if part == "@Part1" do listed[utf8.rune_at(columns[0], 0)] = true
		for column, i in columns {
			later := i >= 3 // the last two are of the forms for compatibility already
			s := made_of(column)
			defer core.release(s)
			for want, form in ([4]string{columns[later ? 3 : 1], columns[later ? 4 : 2], columns[3], columns[4]}) {
				made := sl_unicode_normalize(s, i64(form))
				if core.text_of(made) != want do testing.expectf(t, false, "%v of %q is %q, not %q", form, column, core.text_of(made), want)
				core.release(made)
			}
		}
		checked += 1
		free_all(context.temp_allocator)
	}
	testing.expect(t, checked > 20_000)
	for known, c in listed {
		changes := look_up(&decomposition_of, u32(c)) != 0 || u32(c) - SYLLABLES < SYLLABLE_COUNT
		testing.expectf(t, known == changes, "U+%4X changes: %v", c, changes)
	}
}

// It lends the text, which comes back itself if it's ASCII, and in NFC also if it has nothing from U+0300 on, wherever in the text that is.
@(test)
normalizes_without_taking_the_text :: proc(t: ^testing.T) {
	plain, latin, accented := made_of("plain"), made_of("\u00E9\u02FF"), made_of("e\u0301")
	defer core.release(plain)
	defer core.release(latin)
	defer core.release(accented)
	for form in i64(0) ..< 4 {
		lends(t, plain, sl_unicode_normalize(plain, form), "plain", true)
		lends(t, latin, sl_unicode_normalize(latin, form), form % 2 == 0 ? "\u00E9\u02FF" : "e\u0301\u02FF", form == 0)
		lends(t, accented, sl_unicode_normalize(accented, form), form % 2 == 0 ? "\u00E9" : "e\u0301", false)
	}
	for before in 0 ..= 70 do for after in 0 ..= 3 {
		around := [2]string{strings.repeat("x", before, context.temp_allocator), strings.repeat("y", after * 9, context.temp_allocator)}
		s := made_of(strings.concatenate({around[0], "a\u0300", around[1]}, context.temp_allocator))
		is_new(t, sl_unicode_normalize(s, 0), strings.concatenate({around[0], "\u00E0", around[1]}, context.temp_allocator))
		core.release(s)
		free_all(context.temp_allocator)
	}
}

// A run of marks is sorted in one way if it's short and in another if it's long: by class, and as they came in each class.
@(test)
sorts_runs_of_marks_of_every_length :: proc(t: ^testing.T) {
	// Each with its class, two of them of the same one.
	Mark :: struct {
		text:  string,
		class: int,
	}
	MARKS := []Mark{{"\u0301", 230}, {"\u0316", 220}, {"\u0300", 230}, {"\u0327", 202}, {"\u0345", 240}, {"\u0334", 1}}
	for length in 0 ..= 70 {
		marks: [70]Mark
		for &mark, i in marks[:length] do mark = MARKS[i * 7 % 11 % len(MARKS)]
		given, want := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
		strings.write_string(&given, "\u4E2D")
		strings.write_string(&want, "\u4E2D")
		for mark in marks[:length] do strings.write_string(&given, mark.text)
		slice.stable_sort_by(marks[:length], proc(a, b: Mark) -> bool {return a.class < b.class})
		for mark in marks[:length] do strings.write_string(&want, mark.text)
		strings.write_string(&given, "\u0E01y")
		strings.write_string(&want, "\u0E01y")
		s := made_of(strings.to_string(given))
		is_new(t, sl_unicode_normalize(s, 1), strings.to_string(want))
		core.release(s)
		free_all(context.temp_allocator)
	}
}

@(test)
joins_only_what_nothing_stands_between :: proc(t: ^testing.T) {
	for c in ([][2]string {
		{"a\u0323\u0302", "\u1EAD"}, {"a\u0302\u0323", "\u1EAD"}, // in either order, once they're sorted
		{"a\u0301\u0301", "\u00E1\u0301"}, // the second of a class has the first in its way
		{"a\u0345\u0301", "\u00E1\u0345"}, {"a\u05B0\u0301", "\u00E1\u05B0"}, // but not one of another class
		{"a\u0E01\u0301", "a\u0E01\u0301"}, // nor does it go past another letter
		{"\u0301a", "\u0301a"}, {"\u0308\u0301", "\u0308\u0301"}, {"\u0301\u0345e\u0301", "\u0301\u0345\u00E9"}, // a mark with nothing before it
		{"\u1100\u1161\u11A8", "\uAC01"}, {"\u1100\u1161\u11A7", "\uAC00\u11A7"}, {"\uAC00\u11A8", "\uAC01"}, {"\uAC01\u11A8", "\uAC01\u11A8"}, {"\u1100\u1100\u1161", "\u1100\uAC00"},
		{"\u1112\u1175\u11C2", "\uD7A3"}, {"\u1113\u1161", "\u1113\u1161"}, {"\u1100\u1176", "\u1100\u1176"}, // Korean, and next to where it ends
		{"\u0344", "\u0308\u0301"}, {"\u212B", "\u00C5"}, {"\u0958", "\u0915\u093C"}, // those that are only ever taken apart
		{"\U000110A5\U000110BA", "\U000110AB"}, // past the first plane
		{"e\u0301\u007F\u0080\u07FF\u0800\uFFFF\U00010000", "\u00E9\u007F\u0080\u07FF\u0800\uFFFF\U00010000"}, // the first and the last of each length
	}) {
		s := made_of(c[0])
		defer core.release(s)
		is_new(t, sl_unicode_normalize(s, 0), c[1])
	}
}
