package opt

// What the passes say to each other of what values can be. simplify_fold.odin works it out.

// What a word can be: a signed number from `low` to `high`. A Bool is from 0 to 1.
Span :: struct {
	low, high: i64,
}
ANY_WORD :: Span{min(i64), max(i64)}

// How two words can compare, a bit for each way: the same, or less or more as signed numbers, and then as unsigned ones.
Way :: enum u8 {Same, Less_Less, Less_More, More_Less, More_More}
Ways :: distinct bit_set[Way;u8]
ANY_WAY :: Ways{.Same, .Less_Less, .Less_More, .More_Less, .More_More}

// What's known of values in one place, for a pass that knows more there than what they're made of says. Whoever knows something has this as the first thing
// of a struct of its own, and the two procedures come to that by it.
Known :: struct {
	// What a value can be there. False where nothing more is known of it than what it's made of, which is looked at then.
	span: proc(known: ^Known, id: Id) -> (is: Span, more: bool),
	// The ways in which two words can compare there.
	ways: proc(known: ^Known, a, b: Id) -> Ways,
}
