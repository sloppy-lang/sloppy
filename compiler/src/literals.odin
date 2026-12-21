package sloppy

// Literals as the program's data: text, numbers, decimals and bytes. Apart from codegen.odin so they outlive the C generator.

import "core:slice"
import "core:strconv"
import "core:strings"

// How an object that's never counted or freed starts.
IMMORTAL_HEADER :: "{{{1, SL_IMMORTAL}}, NULL}"

c_string :: proc(text: string) -> string {
	b := strings.builder_make(0, len(text) + 2, context.temp_allocator)
	strings.write_byte(&b, '"')
	for i := 0; i < len(text); i += 1 {
		// What needs nothing done to it goes a run at a time, which is nearly all of any text.
		plain := i
		#no_bounds_check for plain < len(text) && C_PLAIN[text[plain]] do plain += 1
		if plain > i {
			strings.write_string(&b, text[i:plain])
			i = plain
			if i >= len(text) do break
		}
		ch := text[i]
		switch {
		case ch == '"': strings.write_string(&b, "\\\"")
		case ch == '\\': strings.write_string(&b, "\\\\")
		case ch == '\n': strings.write_string(&b, "\\n")
		case ch == '?': strings.write_string(&b, "\\?") // no trigraphs
		case ch == '!' && i > 0 && text[i - 1] == '%': strings.write_string(&b, "\\041") // so that only a slip in a format string can write `%!(`, which `generate_pass` looks for
		case ch < 0x20 || ch >= 0x7f: sbprintf(&b, "\\%03o", ch)
		case: strings.write_byte(&b, ch)
		}
	}
	strings.write_byte(&b, '"')
	return strings.clone(strings.to_string(b))
}

// The bytes `c_string` writes as they are: printable ASCII but `"`, `\`, `?` and `!`, which each have something to be asked first.
@(private = "file", rodata)
C_PLAIN := [256]bool {
	0x20 = true,
	0x23 ..= 0x3e = true,
	0x40 ..= 0x5b = true,
	0x5d ..= 0x7e = true,
}

// A string literal is one immortal object, so using it never allocates or counts.
string_literal :: proc(text: string) -> string {
	if g.no_text do return "(&lit)"
	if name, ok := g.literals[text]; ok do return name
	name := aprintf("(&lit_%d)", stable_id(tprintf("lit %s", text)))
	id := name[6:len(name) - 1]
	sbprintf(&g.protos, "static SlString lit_%s = SL_LITERAL(%s);\n", id, c_string(text))
	g.literals[strings.clone(text)] = name
	return name
}

// In a check only an assertion needs the temporaries it makes, to decide which values to show (`part_still_there`).
discard_temps :: #force_inline proc() -> bool {
	return g.no_text && gf.fc != nil && gf.fc.parts == nil
}

strip_underscores :: proc(text: string) -> string {
	out, _ := strings.remove_all(text, "_")
	return out
}

// A number written out as a `Decimal`, as its two words, which the checker made sure it fits.
decimal_literal_c :: proc(text: string, negative: bool) -> string {
	coef, scale, _, big := decimal_literal(text)
	ctype(t_decimal)
	if big do return decimal_heap_literal(decimal_literal_digits(text), scale, negative)
	hi := u64(coef >> 64) | u64(scale) << 49 | (negative && coef != 0 ? 1 << 63 : 0)
	return aprintf("SL_DEC_LIT(0x%xULL, 0x%xULL)", u64(coef), hi)
}

// One past 34 digits, or at 16383 places, is an immortal `SlDecHeap` laid out in the C, as a string literal is, and the value points to it.
@(private = "file")
decimal_heap_literal :: proc(digits: string, scale: i64, negative: bool) -> string {
	key := tprintf("\x00decimal %s %d", digits, scale)
	name, made := g.literals[key]
	if !made {
		name = aprintf("declit_%d", stable_id(tprintf("decimal %s %d", digits, scale)))
		// Base 10^9 limbs, the least significant first.
		limbs := strings.builder_make(context.temp_allocator)
		count := 0
		for end := len(digits); end > 0; end -= 9 {
			from := max(end - 9, 0)
			limb := 0
			for ch in digits[from:end] do limb = limb * 10 + int(ch - '0')
			sbprintf(&limbs, "%s%d", count > 0 ? ", " : "", limb)
			count += 1
		}
		// A type of its own for each length, named, as a split build declares the object in every file.
		room := max(count, 1)
		type_key := tprintf("\x00decimal type %d", room)
		if type_key not_in g.literals {
			sbprintf(&g.types, "typedef struct {{ SlObj h; int32_t scale, len; uint32_t limb[%d]; }} SlDecLit%d;\n", room, room)
			g.literals[strings.clone(type_key)] = ""
		}
		sbprintf(&g.protos, "static SlDecLit%d %s = {{%s, %d, %d, {{%s}}}};\n", room, name, IMMORTAL_HEADER, scale, count, strings.to_string(limbs))
		g.literals[strings.clone(key)] = name
	}
	hi := u64(0x7FFE000000000000) | (negative && digits != "" ? 1 << 63 : 0)
	return aprintf("SL_DEC_LIT((uint64_t)(uintptr_t)&%s, 0x%xULL)", name, hi)
}

int_literal :: proc(text: string, t: ^Type, negative: bool) -> string {
	if n := held_number(t); n.kind == .Prim && n.prim == .Decimal do return decimal_literal_c(text, negative)
	ct := ctype(t)
	if discard_temps() do return "number"
	digits := strip_underscores(text)
	n := held_number(t)
	suffix := "LL"
	if n.kind == .Prim && n.prim == .U64 do suffix = "ULL"
	if n.kind == .Prim && is_float_prim(n.prim) do suffix = ""
	return aprintf("((%s)%s%s%s)", ct.name, negative ? "-" : "", digits, suffix)
}

// What a type of one value holds underneath, for its arithmetic: a `Quantity` is an `int`.
held_number :: proc(t: ^Type) -> ^Type {
	t := t
	for t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil do t = canon_in(t.info.base, t.info.params, t.args)
	return t
}

// finish_call folds this case before discovering a List<int> instance.
// Copy on every invocation, even for zero bytes: Weak can see the lifetime.
lab_bytes_literal :: proc(l: ^Lab_Lowering, e, arg: ^Expr) -> (int, bool) {
	if l.gen.ir_only != nil do return 0, false
	data, ok := literal_bytes(arg)
	if !ok do return 0, false
	name := aprintf("fn_bytes_copy_%s_%d", gf.fc.name, len(l.fn.calls))
	l.globals[name] = aprintf("(sl_where = %s, sl_string_copy(%s, %d))", source_location(gf.file, e.pos), c_string(data), len(data))
	call := Lab_Call{instance = name, result = .Obj, records = slice.clone([]string{lab_record_key(lab_body_type(l, e))})}
	return lab_text_call(l, e, call), true
}

// A literal byte sequence needs no temporary List<int>. Keep the ordinary
// call for any expression or bad byte, including its evaluation and panic.
literal_bytes :: proc(arg: ^Expr) -> (string, bool) {
	if arg == nil do return "", false
	list, ok := arg.v.(List_Lit)
	if !ok do return "", false
	data := make([]byte, len(list.items), context.temp_allocator)
	for item, i in list.items {
		lit, whole := item.v.(Int_Lit)
		if !whole do return "", false
		digits := strip_underscores(lit.text)
		// Leave any spelling C might read as octal to int_literal.
		if len(digits) > 1 && digits[0] == '0' && digits[1] != 'x' do return "", false
		n, parsed := strconv.parse_u64(digits)
		if !parsed || n > 255 do return "", false
		data[i] = byte(n)
	}
	return string(data), true
}

// Whether literal data has been checked where it's written, as a generic type's method is checked for each type instead, and only literals,
// variants and lists are in it.
resolved_data :: proc(e: ^Expr) -> bool {
	if e == nil || e.type == nil do return false
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit:
		return true
	case String_Lit:
		return len(v.parts) == 0
	case List_Lit:
		for item in v.items do if !resolved_data(item) do return false
		return true
	case Record_Lit:
		if _, ok := e.res.(Res_Record); !ok do return false
		for field in v.fields do if !resolved_data(field.value) do return false
		return true
	case Call:
		res, ok := e.res.(Res_Variant_Call)
		if !ok do return false
		for slot in res.slots do if !resolved_data(slot) do return false
		return true
	case Ident, Field_Expr, Dot_Name:
		_, is_unit := e.res.(Res_Unit)
		return is_unit
	}
	return false
}

constant_record_key :: proc(t: ^Type, e: ^Expr) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, type_key(t))
	literal_key(&b, e)
	return strings.to_string(b)
}

// What literal data that `resolved_data` allows is, as text that two are the same by when they're the same value of the same type.
@(private = "file")
literal_key :: proc(b: ^strings.Builder, e: ^Expr) {
	#partial switch v in e.v {
	case Int_Lit: sbprintf(b, "i%s;", v.text)
	case Float_Lit: sbprintf(b, "f%s;", v.text)
	case Bool_Lit: sbprintf(b, "b%v;", v.value)
	case Char_Lit: sbprintf(b, "c:%d;", v.value)
	case String_Lit: sbprintf(b, "s:%d:%s;", len(v.segments[0]), v.segments[0])
	case List_Lit:
		strings.write_byte(b, '[')
		for item in v.items do literal_key(b, item)
		strings.write_byte(b, ']')
	case Record_Lit:
		sbprintf(b, "{{%d", e.res.(Res_Record).variant)
		for field in v.fields {
			sbprintf(b, "%s=", field.name)
			literal_key(b, field.value)
		}
		strings.write_byte(b, '}')
	case Call:
		res := e.res.(Res_Variant_Call)
		sbprintf(b, "(%d", res.index)
		for slot in res.slots do literal_key(b, slot)
		strings.write_byte(b, ')')
	case Ident, Field_Expr, Dot_Name:
		sbprintf(b, "u:%d;", e.res.(Res_Unit).index)
	}
}
