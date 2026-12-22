package sloppy

// Literals as the program's data: text, numbers, decimals and bytes.

import "core:strings"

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
		case ch == '!' && i > 0 && text[i - 1] == '%': strings.write_string(&b, "\\041") // so that only a slip in a format string can write `%!(`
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

strip_underscores :: proc(text: string) -> string {
	out, _ := strings.remove_all(text, "_")
	return out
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
