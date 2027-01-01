package unicode_text

import "../abi"
import "../core"

// Grapheme clusters, which are what a reader takes for one character, as Unicode's annex 29 has extended ones.

// What a character is to a cluster, by the names that Unicode has for it.
@(private = "file")
Kind :: enum u8 {
	Other,
	CR, LF, Control,
	Extend, ZWJ, // an accent, and whatever else is drawn with what it's after, and the joiner
	Regional_Indicator, // two are a flag
	Prepend, Spacing_Mark,
	L, V, T, LV, LVT, // the parts of a Korean syllable, and whole ones
	Pictographic,
	Consonant, // of a script that can link two into one
	Linker, Unlinked, // an Extend that does that, and one that ends it
}
@(private = "file")
Kinds :: bit_set[Kind; u32]

@(private = "file")
MARKS :: Kinds{.Extend, .ZWJ, .Spacing_Mark, .Linker, .Unlinked}

// What's never parted from a character when it comes right after it.
@(private = "file", rodata)
STAYS := [Kind]Kinds {
	.Other = MARKS, .Extend = MARKS, .ZWJ = MARKS, .Regional_Indicator = MARKS, .Spacing_Mark = MARKS,
	.Pictographic = MARKS, .Consonant = MARKS, .Linker = MARKS, .Unlinked = MARKS,
	.CR = {.LF}, .LF = {}, .Control = {},
	.Prepend = ~Kinds{.CR, .LF, .Control},
	.L = MARKS + {.L, .V, .LV, .LVT},
	.V = MARKS + {.V, .T}, .LV = MARKS + {.V, .T},
	.T = MARKS + {.T}, .LVT = MARKS + {.T},
}

// What a cluster has at its end, for the three rules that look further back than one character, and what stays after that too.
@(private = "file")
End :: enum u8 {Nothing, Half_Flag, Picture, Joined_Picture, Consonant, Linked_Consonant}
@(private = "file", rodata)
STAYS_TOO := [End]Kinds {
	.Nothing = {}, .Picture = {}, .Consonant = {},
	.Half_Flag = {.Regional_Indicator},
	.Joined_Picture = {.Pictographic},
	.Linked_Consonant = {.Consonant},
}

// What that is once another character has stayed.
@(private = "file", rodata)
END_WITH := [End][Kind]End {
	.Nothing = #partial {.Regional_Indicator = .Half_Flag, .Pictographic = .Picture, .Consonant = .Consonant},
	.Half_Flag = {},
	.Picture = #partial {.Extend = .Picture, .Linker = .Picture, .Unlinked = .Picture, .ZWJ = .Joined_Picture},
	.Joined_Picture = #partial {.Pictographic = .Picture},
	.Consonant = #partial {.Extend = .Consonant, .ZWJ = .Consonant, .Linker = .Linked_Consonant},
	.Linked_Consonant = #partial {.Extend = .Linked_Consonant, .ZWJ = .Linked_Consonant, .Linker = .Linked_Consonant, .Consonant = .Consonant},
}

// Where the cluster that starts at `at` ends.
@(export)
sl_grapheme_end :: proc "c" (s: ^abi.String, at: i64) -> i64 {
	text := core.bytes_of(s)[at:]
	// Two characters of ASCII are always parted, but for CR LF.
	if text[0] < 0x80 && (len(text) == 1 || text[1] < 0x80 && !(text[0] == '\r' && text[1] == '\n')) do return at + 1

	c, size := first_char(text)
	kind, end := Kind(look_up(&kinds, c)), End.Nothing
	for {
		end = END_WITH[end][kind]
		stays := STAYS[kind] + STAYS_TOO[end]
		text = text[size:]
		if len(text) == 0 do break
		c, size = first_char(text)
		kind = Kind(look_up(&kinds, c))
		if kind not_in stays do break
	}
	return s.len - i64(len(text))
}

@(export)
sl_grapheme_at :: proc "c" (s: ^abi.String, at: i64, next: ^i64) -> ^abi.String {
	next^ = sl_grapheme_end(s, at)
	return core.sl_string_copy(s.bytes[at:], next^ - at)
}
