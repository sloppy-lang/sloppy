package sloppy

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "../sql"

// A statement writes a parameter straight to a column bound to a type with a rule, and the column can be narrower than the rule: a `type
// Code(string) where self.length == 10` sent as `insert into notes (code) values (${code})` to a `varchar(5)`. Every such value passes the rule and
// then fails the statement, unless the program keeps it from the statement some other way, which is why this is `sloppy lint`'s
// `rule-wider-than-column` and not an error, and a build does none of it. The lint says so at the parameter, once for the type and the column on
// each database, and only when it has a value to name: one made up here, run through the rule by the checker's own evaluator (`rule_holds_for`),
// which the rule lets by, and which the column, as it is after every migration, can't hold. Whatever isn't sure says nothing:
//
//   - Only a parameter written as it is: `${code}`, and not `left(${code.value}, 5)` or `${code}::varchar(5)`, which SQL makes fit. A column a
//     program only reads, a view's, and one nothing writes, as an identity, are never asked about. Nor is a value written in the SQL itself, or
//     one the statement uses elsewhere too, as a `where` that can keep it from being written. One value the build knows, as `${Code("ab")}` or a
//     constant made so, is asked about as itself, and said, as it is, only if the column can't hold it; one it can't read says nothing. See
//     `known_value` in sql_lower.odin.
//   - A guard in the program before the statement isn't seen. A cast in the SQL is how to say the value is kept from it; for text it also has
//     PostgreSQL cut it to fit, and for a number it changes nothing else. One finding of a type and a column counts the other places that write
//     it so, as a cast is one statement's.
//   - A rule the evaluator can't work out, as one that calls a function or names a constant, gives no answer, and nothing is said. This runs
//     where SQL is lowered, before the package is checked, so the rule is as it's written: a constant isn't known yet, nor a conversion. A rule
//     settled from the left as the program settles it is an answer; a right side that would settle it over a left side not known isn't.
//   - Where the evaluator's arithmetic isn't the program's, nothing is asked: arithmetic on a narrower type than an `int`, which the evaluator
//     does in 64 bits, and `/` or `%` on a `Decimal`, which it does on whole numbers here, before checking. A `Decimal` compared with a number
//     that isn't whole is compared as a `float`, so only numbers of 15 digits or fewer are made up or asked about, which a `float` keeps in order.
//   - A side the rule leaves open isn't asked about, as a type with no rule isn't: `type Count(int) where self >= 0` on an `int4`, or a `Decimal`
//     whose rule doesn't count its places on a `numeric(10, 2)`. A side is open if the rule lets by a value far past everything it's written with.
//     A number written in the rule is still asked about, as `self <= 0.999` on a `numeric(2, 2)`, as it's the rule's own.
//   - Text past `COLUMN_RULE_LONGEST` isn't made up, so a rule that only bounds a length past it says nothing.
//   - A column whose type the catalog can't be sure of: one set before a statement it doesn't follow, as a `do` block that could widen it, or a
//     domain it can't tell from another of the same name (`sql.type_followed`).
//
// What can't be held, and why each is so without asking a server:
//
//   - PostgreSQL's `varchar(n)` and `char(n)`, and a domain over one, refuse a text of more than n characters, unless what's past the nth is all
//     spaces, which are cut off. They count characters and `.length` counts bytes, which is why the column's side is worked out from the text itself.
//     The made-up texts are ASCII letters, whose bytes are their characters, and the texts the rule is written with.
//   - PostgreSQL's `int2` and `int4` refuse a number outside -32768..32767 and -2147483648..2147483647.
//   - A `numeric(p, s)` on PostgreSQL, or a `text(p, s) collate decimal` on SQLite, is sent only a `Decimal` with at most s places and less than
//     10 to the p - s either way: the generated code refuses anything else before it's sent (`Decimal.$toNumeric`), and `sql.numeric_unfit` is
//     the same test here.
//   - Nothing else. SQLite holds text of any length in a `varchar(n)`, and any 64-bit number in any column, a `strict` table's too, which refuses
//     only a value of another kind, and a binding that checks can't send one. A `check` constraint isn't read.
//
// A value is only named once the evaluator has said yes to it, so a wrong guess here costs a missed finding and never a false one.

// The longest text made up to ask a rule about: the longest `varchar(n)` PostgreSQL has, and one more. Every text asked about is the start of
// one text of `a`s, kept for the whole build and grown as needed, so a build costs at most one of these, and only for a rule that's written
// with a length as long. `column_rule_done` gives it back.
COLUMN_RULE_LONGEST :: 10485761

@(private = "file")
column_rule_letters: [dynamic]u8

column_rule_done :: proc() {
	delete(column_rule_letters)
	column_rule_letters = nil
}

// How many values made up from a rule's numbers and texts it's asked about, each way, so a rule written with thousands costs no more than one
// with a hundred.
COLUMN_RULE_ASKED :: 200

// What a column holds, for asking a rule about what it doesn't.
Column_Room :: struct {
	kind:      enum {
		None,
		Text, // `length` characters
		Whole, // `least` to `most`, of a type that holds `held_least` to `held_most`
		Decimal, // `numeric(precision, scale)`
	},
	shown:     string, // the column's type as a schema writes it, as `varchar(5)`, in backticks, or a domain and what it's over
	length:    int,
	least, most: i64,
	held_least, held_most: i64,
	precision, scale: int,
}

// A value the rule lets by and the column can't hold: as it's written in Sloppy, why the column can't hold it, and the part of a rule that keeps
// within the column on that side, as it's written and as the evaluator asks it.
Column_Witness :: struct {
	value:   string,
	why:     string,
	tighten: string,
	tighten_expr: ^Expr,
}

// A value the rule lets by that the column can't hold, and what added to the rule with `&&` leaves nothing more to name, or "" if a few of
// what's added one side at a time don't. Each side added is one the column holds to, so the rule with them all keeps within it.
column_rule_gap :: proc(rule: ^Type_Decl, room: Column_Room) -> (witness: Column_Witness, tighten: string, found: bool) {
	witness = column_witness(rule, room) or_return
	// `self.length` and `self.scale` are what the type holds when that's its name, so they'd bound something else.
	if is_held_name(rule, "length") || is_held_name(rule, "scale") do return witness, "", true
	parts := make([dynamic]string, context.temp_allocator)
	narrowed := new_clone(rule^, context.temp_allocator)
	next := witness
	for _ in 0 ..< 4 {
		append(&parts, next.tighten)
		both := new(Expr, context.temp_allocator)
		both.v = Binary{.And, narrowed.rule, next.tighten_expr}
		narrowed.rule = both
		more: bool
		next, more = column_witness(narrowed, room)
		if !more do return witness, strings.join(parts[:], " && ", context.temp_allocator), true
	}
	return witness, "", true
}

// `self`, `self.length`, `self.scale` compared with a number, as a part to add to a rule.
@(private = "file")
self_compared :: proc(field: string, op: Binary_Op, number: ^Expr) -> ^Expr {
	self := new(Expr, context.temp_allocator)
	self.v = Ident{"self"}
	if field != "" {
		named := new(Expr, context.temp_allocator)
		named.v = Field_Expr{base = self, name = field}
		self = named
	}
	e := new(Expr, context.temp_allocator)
	e.v = Binary{op, self, number}
	return e
}

// What's written in a rule: whole numbers, other numbers as written, and texts. Each number and text in it is somewhere its value might change.
@(private = "file")
Rule_Literals :: struct {
	wholes:   [dynamic]i64,
	decimals: [dynamic]string,
	texts:    [dynamic]string,
	inexact:  bool, // a number a `float` can't tell from its neighbours, which is how the evaluator compares one that isn't whole
	floats:   bool, // a number that isn't whole, so what's compared with it is compared as a `float`
	// Arithmetic, which the evaluator does in 64 bits, as an `int` does and a narrower type doesn't, and division, which it does as an `int` does
	// and a `Decimal` doesn't.
	arithmetic, divides: bool,
}

@(private = "file")
rule_literals :: proc(e: ^Expr, into: ^Rule_Literals, negative := false) {
	if e == nil do return
	#partial switch v in e.v {
	case Int_Lit:
		n, ok := strconv.parse_i64(v.text)
		if !ok {
			into.inexact = true
			return
		}
		if negative do n = -n
		append(&into.wholes, n)
		text := fmt.tprintf("%d", n)
		append(&into.decimals, text)
		if significant_digits(text) > 15 do into.inexact = true
	case Float_Lit:
		text, _ := strings.remove_all(v.text, "_", context.temp_allocator)
		if v.reciprocal || strings.contains_any(text, "xXpP") || significant_digits(text) > 15 {
			into.inexact = true
			return
		}
		into.floats = true
		append(&into.decimals, negative ? strings.concatenate({"-", text}, context.temp_allocator) : text)
	case String_Lit:
		if len(v.parts) == 0 && len(v.segments) == 1 do append(&into.texts, v.segments[0])
	case Ident:
		if res, is_const := e.res.(Res_Const); is_const && res.binding.const_value != nil do rule_literals(res.binding.const_value, into, negative)
	case Field_Expr:
		if res, is_const := e.res.(Res_Const); is_const && res.binding.const_value != nil {
			rule_literals(res.binding.const_value, into, negative)
		} else {
			rule_literals(v.base, into)
		}
	case Unary:
		#partial switch _ in v.value.v {
		case Int_Lit, Float_Lit:
		case:
			if v.op == .Neg do into.arithmetic = true
		}
		rule_literals(v.value, into, v.op == .Neg ? !negative : negative)
	case Binary:
		#partial switch v.op {
		case .Add, .Sub, .Mul, .Add_Wrap, .Sub_Wrap, .Mul_Wrap: into.arithmetic = true
		case .Div, .Rem: into.arithmetic, into.divides = true, true
		}
		rule_literals(v.left, into)
		rule_literals(v.right, into)
	case Call:
		rule_literals(v.callee, into)
		for arg in v.args do rule_literals(arg.value, into)
	}
}

// How many digits a number written out has, from its first that isn't 0 to its last: `0.0010` has 1, and `120` 2.
@(private = "file")
significant_digits :: proc(text: string) -> int {
	mantissa := text
	if at := strings.index_any(text, "eE"); at >= 0 do mantissa = text[:at]
	digits := strings.builder_make(context.temp_allocator)
	for c in mantissa do if c >= '0' && c <= '9' do strings.write_rune(&digits, c)
	d := strings.trim_right(strings.trim_left(strings.to_string(digits), "0"), "0")
	return len(d)
}

// Whether PostgreSQL's `varchar(n)` or `char(n)` refuses this text: more than n characters, unless what's past the nth is spaces, which it cuts off.
column_refuses_text :: proc(text: string, n: int) -> bool {
	count := 0
	for _, i in text {
		if count == n {
			for c in transmute([]u8)text[i:] do if c != ' ' do return true
			return false
		}
		count += 1
	}
	return false
}

// A value the rule lets by that the column can't hold, or nothing if none is found.
column_witness :: proc(rule: ^Type_Decl, room: Column_Room) -> (Column_Witness, bool) {
	if rule == nil || rule.rule == nil do return {}, false
	literals: Rule_Literals
	literals.wholes = make([dynamic]i64, context.temp_allocator)
	literals.decimals = make([dynamic]string, context.temp_allocator)
	literals.texts = make([dynamic]string, context.temp_allocator)
	rule_literals(rule.rule, &literals)
	switch room.kind {
	case .None:
	case .Text:
		return text_witness(rule, room, &literals)
	case .Whole:
		if room.held_most != max(i64) && literals.arithmetic do return {}, false
		if literals.floats && literals.inexact do return {}, false
		return whole_witness(rule, room, &literals)
	case .Decimal:
		if literals.inexact || literals.divides do return {}, false
		return decimal_witness(rule, room, &literals)
	}
	return {}, false
}

// The first `COLUMN_RULE_ASKED` of what could be asked.
@(private = "file")
first :: proc(all: []$T) -> []T {return all[:min(len(all), COLUMN_RULE_ASKED)]}

@(private = "file")
asks :: proc(rule: ^Type_Decl, witness: ^Expr) -> bool {
	holds, known := rule_holds_for(rule, witness)
	return holds && known
}

@(private = "file")
refuses :: proc(rule: ^Type_Decl, witness: ^Expr) -> bool {
	holds, known := rule_holds_for(rule, witness)
	return !holds && known
}

@(private = "file")
text_expr :: proc(text: string) -> ^Expr {
	e := new(Expr, context.temp_allocator)
	segments := make([]string, 1, context.temp_allocator)
	segments[0] = text
	e.v = String_Lit{segments = segments}
	return e
}

@(private = "file")
number_expr :: proc(text: string, decimal: bool) -> ^Expr {
	e := new(Expr, context.temp_allocator)
	if decimal && strings.contains_any(text, ".eE") {
		e.v = Float_Lit{text = text}
	} else {
		e.v = Int_Lit{text = text}
	}
	if decimal do e.type = t_decimal
	return e
}

@(private = "file")
text_witness :: proc(rule: ^Type_Decl, room: Column_Room, literals: ^Rule_Literals) -> (Column_Witness, bool) {
	n := i64(room.length)
	// Past the column and past every number in the rule, where a rule made of lengths and numbers says what it says of every longer text.
	far := n
	for v in literals.wholes do far = max(far, v)
	if far >= COLUMN_RULE_LONGEST do return {}, false
	far += 1
	// One text of `a`s, as long as the longest asked about, which each made-up text is the start of.
	if i64(len(column_rule_letters)) < far {
		from := len(column_rule_letters)
		resize(&column_rule_letters, int(far))
		slice.fill(column_rule_letters[from:], 'a')
	}
	letters := column_rule_letters[:far]
	of_length :: proc(letters: []u8, length: i64) -> ^Expr {return text_expr(string(letters[:length]))}
	if !refuses(rule, of_length(letters, far)) do return {}, false
	lengths := make([dynamic]i64, context.temp_allocator)
	append(&lengths, n + 1)
	for v in literals.wholes do for near in ([]i64{v - 1, v, v + 1}) do if near > n + 1 && near < far do append(&lengths, near)
	slice.sort(lengths[1:])
	help := fmt.tprintf("self.length <= %d", n)
	help_expr := self_compared("length", .Le, number_expr(fmt.tprintf("%d", n), false))
	for length in first(lengths[:]) {
		if !asks(rule, of_length(letters, length)) do continue
		value := length <= 24 ? fmt.tprintf("`\"%s\"` (%d characters)", string(letters[:length]), length) : fmt.tprintf("a text of %d `a`s", length)
		return {value, fmt.tprintf("%s holds at most %s", room.shown, characters(n)), help, help_expr}, true
	}
	// A text written in the rule, as in `self == "ready" || self == "waiting for review"`, counted as the column counts it, in characters.
	for text in first(literals.texts[:]) {
		if !utf8.valid_string(text) || strings.contains_rune(text, 0) || !column_refuses_text(text, room.length) do continue
		if !asks(rule, text_expr(text)) do continue
		return {fmt.tprintf("`%s` (%s)", quoted_text(text), characters(i64(utf8.rune_count(text)))), fmt.tprintf("%s holds at most %s", room.shown, characters(n)), help, help_expr}, true
	}
	return {}, false
}

characters :: proc(n: i64) -> string {return n == 1 ? "1 character" : fmt.tprintf("%d characters", n)}

// A text as it's written in Sloppy, cut short past 40 characters.
quoted_text :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	count := 0
	for r in text {
		if count == 40 {
			strings.write_string(&b, "…")
			break
		}
		switch r {
		case '"', '\\', '$':
			strings.write_byte(&b, '\\')
			strings.write_rune(&b, r)
		case '\n':
			strings.write_string(&b, "\\n")
		case '\t':
			strings.write_string(&b, "\\t")
		case:
			if r < 0x20 do fmt.sbprintf(&b, "\\u{{%x}}", r)
			else do strings.write_rune(&b, r)
		}
		count += 1
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
whole_witness :: proc(rule: ^Type_Decl, room: Column_Room, literals: ^Rule_Literals) -> (Column_Witness, bool) {
	whole :: proc(n: i64) -> ^Expr {return number_expr(fmt.tprintf("%d", n), false)}
	// Compared with a number that isn't whole, as a `float`, which keeps 15 digits in order.
	exact :: proc(literals: ^Rule_Literals, n: i64) -> bool {return !literals.floats || significant_digits(fmt.tprintf("%d", n)) <= 15}
	// Far past the column: the furthest the type holds, or for an `int`, a number past every one in the rule that leaves room for arithmetic.
	far_up, far_down := room.held_most, room.held_least
	if room.held_most == max(i64) {
		far_up, far_down = i64(1) << 62, -(i64(1) << 62)
		for v in literals.wholes {
			if v >= far_up do far_up = room.held_most
			if v <= far_down do far_down = room.held_least
		}
	}
	if room.held_most > room.most && refuses(rule, whole(far_up)) {
		candidates := make([dynamic]i64, context.temp_allocator)
		append(&candidates, room.most + 1)
		for v in literals.wholes do for near in ([]i64{v - 1, v, v + 1}) do if near > room.most + 1 && near < far_up do append(&candidates, near)
		slice.sort(candidates[1:])
		for v in first(candidates[:]) do if exact(literals, v) && asks(rule, whole(v)) do return {fmt.tprintf("`%d`", v), fmt.tprintf("%s holds at most %d", room.shown, room.most), fmt.tprintf("self <= %d", room.most), self_compared("", .Le, whole(room.most))}, true
	}
	if room.held_least < room.least && refuses(rule, whole(far_down)) {
		candidates := make([dynamic]i64, context.temp_allocator)
		append(&candidates, room.least - 1)
		for v in literals.wholes do for near in ([]i64{v - 1, v, v + 1}) do if near < room.least - 1 && near > far_down do append(&candidates, near)
		slice.sort_by(candidates[1:], proc(a, b: i64) -> bool {return a > b})
		for v in first(candidates[:]) do if exact(literals, v) && asks(rule, whole(v)) do return {fmt.tprintf("`%d`", v), fmt.tprintf("%s holds at least %d", room.shown, room.least), fmt.tprintf("self >= %d", room.least), self_compared("", .Ge, whole(room.least))}, true
	}
	return {}, false
}

// A `Decimal` is compared as a `float` where the rule has a number that isn't whole, so only numbers of 15 digits or fewer are made up or asked
// about, which a `float` keeps in order. Values are made as text: 10 to the power of the digits a `numeric(p, s)` has before its point, and a whole
// number with one more place than it has.
@(private = "file")
decimal_witness :: proc(rule: ^Type_Decl, room: Column_Room, literals: ^Rule_Literals) -> (Column_Witness, bool) {
	before := room.precision - room.scale
	if before < 0 || before > 30 || room.scale < 0 do return {}, false
	ten_to :: proc(n: int) -> string {return strings.concatenate({"1", strings.repeat("0", n, context.temp_allocator)}, context.temp_allocator)}
	decimal :: proc(text: string) -> ^Expr {return number_expr(text, true)}
	value_of :: proc(text: string) -> f64 {
		v, _ := strconv.parse_f64(text)
		return v
	}
	unfit :: proc(room: Column_Room, text: string) -> bool {return sql.numeric_unfit(text, room.precision, room.scale) != ""}
	// Past its digits before the point, whatever its places: the same test with as many places as anything here has.
	too_big :: proc(room: Column_Room, text: string) -> bool {
		return sql.numeric_unfit(text, room.precision - room.scale + 400, 400) != ""
	}
	digits_before := before
	for text in literals.decimals do digits_before = max(digits_before, len(fmt.tprintf("%.0f", abs(value_of(text)))))
	if digits_before + 1 > 300 do return {}, false
	bound := ten_to(before)
	far := fmt.tprintf("1e%d", digits_before + 1)
	// What's past its digits, each way.
	for side in ([]int{1, -1}) {
		sign := side > 0 ? "" : "-"
		if !refuses(rule, decimal(strings.concatenate({sign, far}, context.temp_allocator))) do continue
		candidates := make([dynamic]string, context.temp_allocator)
		append(&candidates, strings.concatenate({sign, bound}, context.temp_allocator))
		for text in literals.decimals {
			if (side > 0) == strings.has_prefix(text, "-") do continue
			if too_big(room, text) && significant_digits(text) <= 15 do append(&candidates, text)
			if n, is_whole := strconv.parse_i64(text); is_whole do for near in ([]i64{n - 1, n + 1}) {
				near_text := fmt.tprintf("%d", near)
				if (near > 0) == (side > 0) && too_big(room, near_text) && significant_digits(near_text) <= 15 do append(&candidates, near_text)
			}
		}
		slice.sort_by(candidates[1:], proc(a, b: string) -> bool {return abs(value_of(a)) < abs(value_of(b))})
		for text in first(candidates[:]) {
			if !too_big(room, text) || !asks(rule, decimal(text)) do continue
			limit := strings.concatenate({sign, bound}, context.temp_allocator)
			return {fmt.tprintf("`%s`", text), fmt.tprintf("%s holds less than %s either way", room.shown, bound), fmt.tprintf("self %s %s", side > 0 ? "<" : ">", limit), self_compared("", side > 0 ? .Lt : .Gt, decimal(limit))}, true
		}
	}
	// What has more places than it keeps, for a rule that counts places. A whole number the rule lets by, with places added, is asked about: far
	// past the column's places first, which only a rule that counts them refuses, and then one past them.
	wholes := make([dynamic]i64, context.temp_allocator)
	append(&wholes, 0, 1, -1)
	for v in literals.wholes do append(&wholes, v - 1, v, v + 1)
	far_places := room.scale
	for v in literals.wholes do if v >= 0 && v <= 30 do far_places = max(far_places, int(v))
	far_places += 2
	with_places :: proc(whole: i64, places: int) -> string {
		return fmt.tprintf("%s%d.%s1", whole < 0 ? "-" : "", abs(whole), strings.repeat("0", places - 1, context.temp_allocator))
	}
	counted := make([dynamic]i64, context.temp_allocator)
	for whole in first(wholes[:]) {
		text := fmt.tprintf("%d", whole)
		if unfit(room, text) || !asks(rule, decimal(text)) do continue
		far_text := with_places(whole, far_places)
		if significant_digits(far_text) > 15 do continue
		holds, known := rule_holds_for(rule, decimal(far_text))
		// It lets by as many places as can be had, or can't say, so places aren't asked about but for the rule's own numbers, below.
		if !known || holds {
			clear(&counted)
			break
		}
		append(&counted, whole)
	}
	places := make([dynamic]int, context.temp_allocator)
	append(&places, room.scale + 1)
	for v in literals.wholes do if v > i64(room.scale + 1) && v < i64(far_places) do append(&places, int(v))
	slice.sort(places[1:])
	for n in first(places[:]) do for whole in counted {
		text := with_places(whole, n)
		if significant_digits(text) > 15 || !unfit(room, text) || !asks(rule, decimal(text)) do continue
		return {fmt.tprintf("`%s`", text), fmt.tprintf("%s keeps %d places", room.shown, room.scale), fmt.tprintf("self.scale <= %d", room.scale), self_compared("scale", .Le, number_expr(fmt.tprintf("%d", room.scale), false))}, true
	}
	// A number written in the rule with more places than the column keeps, which the rule lets by, as `self <= 0.999` on a `numeric(2, 2)`.
	// It's the rule's own, so this isn't a rule that leaves places open.
	for text in first(literals.decimals[:]) {
		if significant_digits(text) > 15 || too_big(room, text) || !unfit(room, text) || !asks(rule, decimal(text)) do continue
		return {fmt.tprintf("`%s`", text), fmt.tprintf("%s keeps %d places", room.shown, room.scale), fmt.tprintf("self.scale <= %d", room.scale), self_compared("scale", .Le, number_expr(fmt.tprintf("%d", room.scale), false))}, true
	}
	return {}, false
}
