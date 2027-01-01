#+build !wasi
package unicode_text

import "core:strings"
import "core:testing"

import "../core"

// Holds a text to the clusters that it should be cut into.
@(private = "file")
cuts_into :: proc(t: ^testing.T, clusters: []string, loc := #caller_location) {
	s := made_of(strings.concatenate(clusters, context.temp_allocator))
	defer core.release(s)
	at: i64
	for cluster in clusters {
		end := sl_grapheme_end(s, at)
		if !testing.expectf(t, string(s.bytes[at:end]) == cluster, "%q is cut into %q at %d, not %q", core.text_of(s), s.bytes[at:end], at, cluster, loc = loc) do return
		next: i64
		is_new(t, sl_grapheme_at(s, at, &next), cluster, loc)
		testing.expect_value(t, next, end, loc)
		at = end
	}
	testing.expect_value(t, at, s.len, loc)
}

// The Unicode Character Database's own test, where each line has characters with a mark between them that says whether they're parted.
@(test)
cuts_as_unicode_says :: proc(t: ^testing.T) {
	lines := #load("../../tests/unicode/GraphemeBreakTest.txt", string)
	checked := 0
	for line in strings.split_lines_iterator(&lines) {
		if line == "" || line[0] == '#' do continue
		clusters := make([dynamic]string, context.temp_allocator)
		rest := line[:strings.index_byte(line, '#')]
		for cluster in strings.split_iterator(&rest, "\u00F7") {
			joined, _ := strings.remove_all(cluster, "\u00D7", context.temp_allocator)
			if text := text_of_hex(joined); text != "" do append(&clusters, text)
		}
		cuts_into(t, clusters[:])
		checked += 1
		free_all(context.temp_allocator)
	}
	testing.expect(t, checked > 700)
}

@(test)
cuts_what_looks_far_back :: proc(t: ^testing.T) {
	FAMILY, NORWAY :: "\U0001F469\u200D\U0001F469\u200D\U0001F467", "\U0001F1F3\U0001F1F4"
	cuts_into(t, {NORWAY, NORWAY, "\U0001F1F3"}) // flags are two at a time, and the last one has no second
	cuts_into(t, {NORWAY + "\u0301", "\U0001F1F3\u0301", "\U0001F1F4"}) // what extends one ends the pair
	cuts_into(t, {FAMILY, "x", "\U0001F469\U0001F3FD\u0301\u200D\U0001F467"}) // pictographs, through skin tones and marks
	cuts_into(t, {"x\u200D", "\U0001F469", "\U0001F469\u200D\u200D", "\U0001F467", "\U0001F469\u200D", "x"}) // but not after a letter, or two joiners
	cuts_into(t, {"\u0915\u094D\u0937\u093F", "\u0915", "\u0937", "\u0915\u093C\u094D\u200D\u0937"}) // conjuncts need a linker
	cuts_into(t, {"\u0915\u094D\u0915\u094D\u0937", "\u0915\u094D\u0301\u0937", "\u0915\u094D", "a", "\u0937"})
	cuts_into(t, {"\u0915\u094D\u200C", "\u0937", "\U0001F469\u094D\u200C\u200D\U0001F467"}) // U+200C undoes a linker. After a pictograph both are marks like any other
	cuts_into(t, {"\u1100\u1161\u11A8", "\uAC00\u11A8", "\uAC01\u11A8", "\uAC01", "\uAC00", "\u1100\u1100\uAC01\u11A8\u11A8", "\u1161"}) // Korean
	cuts_into(t, {"a", "\r\n", "\r", "\t", "\n", "\u0301", "\r", "\u0600a", "\u0600", "\n", "e\u0301\u0302\u0303"})
	cuts_into(t, {"a", "b", "\u00E9", "c"})
}
