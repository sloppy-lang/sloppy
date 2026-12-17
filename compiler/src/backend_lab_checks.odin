#+build linux
package sloppy

import "core:strings"

// The checks of calls into other C, which `extern_checks` writes for the C compiler to complain about. They're nearly always right, so each is
// looked at here first, and the C compiler only reads them when one isn't plainly right. Then it reads them all, and says what it always
// said. So nothing here may take what the C compiler wouldn't: types have to be the same but for what's listed in `cc_takes`.

CC_CONST :: 1
CC_VOLATILE :: 2
CC_RESTRICT :: 4
CC_Flavour :: enum u8 {None, Char, Long_Long, Enum} // what types of the same size and sign are told apart by

// Whether a unit is the checks that are under settings of their own.
cc_is_checks :: proc(text: string) -> bool {
	rest := text
	for line in strings.split_lines_iterator(&rest) do if line != "" && !strings.has_prefix(line, "#line ") do return line == "#pragma GCC diagnostic push"
	return false
}

cc_checks :: proc(whole: ^CC, text: string) -> string {
	b := strings.builder_make()
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "#") {
			strings.write_string(&b, line)
			strings.write_byte(&b, '\n')
			continue
		}
		// Either side of a condition has settings alone.
		switch line {
		case "#ifdef __clang__", "#ifndef __clang__", "#else", "#endif":
		case: if !strings.has_prefix(line, "#pragma GCC diagnostic ") && !strings.has_prefix(line, "#line ") do return "a directive in the checks"
		}
	}
	c := new(CC)
	c.source, c.strict = whole.source, true
	cc_start(c, whole.shared)
	toks := cc_tokens(c, strings.to_string(b))
	if c.bad == "" {
		c.toks, c.i = toks, 0
		for c.i < len(c.toks) && c.bad == "" do cc_check(c)
	}
	for name, state in c.looked do whole.looked[name] = state
	return c.bad
}

@(private = "file")
cc_check :: proc(c: ^CC) {
	c.scopes = nil
	for word in ([]string{"static", "inline", "void"}) do cc_want(c, word)
	name := cc_peek(c)
	c.i += 1
	signs := strings.has_prefix(name, "sl_extern_signs_")
	if !signs && !strings.has_prefix(name, "sl_extern_check_") && !strings.has_prefix(name, "sl_extern_call_") && !strings.has_prefix(name, "sl_extern_returns_") do cc_fail(c, "a check of another kind")
	passed := make(map[string]^CC_Type)
	cc_want(c, "(")
	for c.bad == "" {
		base, _ := cc_base(c)
		param, t, _ := cc_declarator(c, base)
		if t.kind == .Array || t.kind == .Func do cc_fail(c, "a check's parameter")
		passed[param] = t
		if !cc_take(c, ",") do break
	}
	cc_want(c, ")")
	cc_want(c, "{")
	for c.bad == "" && !cc_take(c, "}") {
		if cc_take(c, "typedef") {
			cc_check_result(c, passed)
			continue
		}
		for word in ([]string{"(", "void", ")"}) do cc_want(c, word)
		_ = cc_check_call(c, passed, signs)
		cc_want(c, ";")
	}
}

// What a call gives: `typedef __typeof__(call) sl_extern_returned;`, then that it's one of some types. For a function only named as what drops
// something, that it takes one of some types, and then that it gives nothing or a number.
@(private = "file")
cc_check_result :: proc(c: ^CC, passed: map[string]^CC_Type) {
	cc_want(c, "__typeof__")
	cc_want(c, "(")
	f := cc_check_call(c, passed, false)
	for word in ([]string{")", "sl_extern_returned", ";", "_Static_assert", "("}) do cc_want(c, word)
	if c.bad != "" do return
	found, drops := false, false
	for c.bad == "" {
		cc_want(c, "__builtin_types_compatible_p")
		cc_want(c, "(")
		if cc_take(c, "__typeof__") {
			drops = true
			cc_want(c, "(")
			cc_want(c, "&")
			if cc_find(c, cc_peek(c)) == nil || cc_find(c, cc_peek(c)).type != f do cc_fail(c, "a check's function")
			c.i += 1
			for word in ([]string{")", ",", "sl_extern_returned", "(", "*", ")", "("}) do cc_want(c, word)
			t := cc_type_name(c)
			cc_want(c, ")")
			found ||= c.bad == "" && len(f.params) == 1 && !f.variadic && cc_exact(f.params[0], t, true)
		} else {
			cc_want(c, "sl_extern_returned")
			cc_want(c, ",")
			t := cc_type_name(c)
			found ||= c.bad == "" && t.quals == 0 && cc_exact(f.base, t, true) // a value has no `const` of its own
		}
		cc_want(c, ")")
		if !cc_take(c, "||") do break
	}
	cc_want(c, ",")
	if cc_next_kind(c) != .Str do cc_fail(c, "a check's message")
	for cc_next_kind(c) == .Str do c.i += 1
	cc_want(c, ")")
	cc_want(c, ";")
	if drops {
		if f.base.flavour == .Enum || f.base.kind != .Void && !cc_is_int(f.base) && !cc_is_float(f.base) do found = false
		cc_want(c, "_Static_assert")
	} else {
		// The same types asked about again, for the C compiler to say which it is.
		cc_want(c, "enum")
	}
	for c.bad == "" && c.i < len(c.toks) && cc_peek(c) != ";" do c.i += 1
	cc_want(c, ";")
	if !found do cc_fail(c, "a check that isn't plainly right")
}

// A call with a check's own parameters, and the type of the function that's called.
@(private = "file")
cc_check_call :: proc(c: ^CC, passed: map[string]^CC_Type, signs: bool) -> ^CC_Type {
	if cc_next_kind(c) != .Name {
		cc_fail(c, "a check's call")
		return nil
	}
	s := cc_find(c, cc_peek(c))
	c.i += 1
	if c.bad == "" && (s == nil || s.kind != .Func || s.type.kind != .Func || s.odd || s.weak || s.type.unspecified) do cc_fail(c, "a check of something else than a plain function")
	cc_want(c, "(")
	if c.bad != "" do return nil
	f := s.type
	at := 0
	for c.bad == "" && cc_peek(c) != ")" {
		a: ^CC_Type
		if cc_take(c, "0") do a = nil
		else {
			through: ^CC_Type
			if cc_take(c, "(") {
				through = cc_type_name(c)
				cc_want(c, ")")
				if c.bad == "" && (through.kind != .Ptr || through.base.kind != .Void) do cc_fail(c, "a check's cast")
			}
			known: bool
			if a, known = passed[cc_peek(c)]; !known do cc_fail(c, "a check's argument")
			c.i += 1
			if c.bad == "" && through != nil {
				if a.kind != .Ptr do cc_fail(c, "a check's cast")
				a = through
			}
		}
		if c.bad != "" do return nil
		if at < len(f.params) {
			if !cc_takes(f.params[at], a, signs) do cc_fail(c, "a check that isn't plainly right")
		} else if !f.variadic do cc_fail(c, "a check with too many arguments")
		at += 1
		if !cc_take(c, ",") do break
	}
	cc_want(c, ")")
	if at < len(f.params) do cc_fail(c, "a check with too few arguments")
	return c.bad == "" ? f : nil
}

// Whether a parameter takes an argument with nothing lost and nothing said. `a` is nil for a `0`.
@(private = "file")
cc_takes :: proc(p, a: ^CC_Type, signs: bool) -> bool {
	if p.atomic || p.kind == .Odd || a != nil && (a.atomic || a.kind == .Odd) do return false
	if a == nil do return p.kind == .Ptr || cc_is_int(p) || cc_is_float(p)
	if cc_exact(p, a, true) do return true
	if p.kind == .Ptr && a.kind == .Ptr {
		to, from := p.base, a.base
		if from.quals &~ to.quals != 0 || to.atomic || from.atomic do return false
		if to.kind == .Func || from.kind == .Func do return false
		if to.kind == .Array || from.kind == .Array do return cc_exact(to, from) // whose `const` is its items'
		if to.kind == .Void || from.kind == .Void do return true
		if cc_exact(to, from, true) do return true
		// A number of the other sign, where that isn't asked about.
		if signs || !cc_is_int(to) || !cc_is_int(from) || to.kind == .Bool || from.kind == .Bool || to.flavour == .Enum || from.flavour == .Enum do return false
		return to.size == from.size && (to.flavour == .Long_Long) == (from.flavour == .Long_Long)
	}
	if p.flavour == .Enum || a.flavour == .Enum || p.kind == .Bool do return false
	if p.kind == a.kind do return cc_is_int(p) || cc_is_float(p)
	if p.kind == .F64 && a.kind == .F32 do return true
	if !cc_is_int(p) || !cc_is_int(a) || p.size <= a.size do return false
	return cc_is_unsigned(a) || !cc_is_unsigned(p)
}

// Whether two types are the same to C. `top` says that their own `const` doesn't matter, as it doesn't for a value.
cc_exact :: proc(a, b: ^CC_Type, top := false) -> bool {
	if a.atomic || b.atomic || a.kind != b.kind || a.kind == .Odd || !top && a.quals != b.quals do return false
	if (a.of != nil ? a.of : a) == (b.of != nil ? b.of : b) do return true
	if a.flavour != b.flavour || a.flavour == .Enum do return false
	#partial switch a.kind {
	case .Struct, .Union: return false
	case .Ptr: return cc_exact(a.base, b.base)
	case .Array: return a.count == b.count && cc_exact(a.base, b.base)
	case .Func:
		if a.variadic != b.variadic || a.unspecified || b.unspecified || len(a.params) != len(b.params) || !cc_exact(a.base, b.base, true) do return false
		for p, i in a.params do if !cc_exact(p, b.params[i], true) do return false
	}
	return true
}

// The type with more said of it.
cc_marked :: proc(t: ^CC_Type, quals: u8, flavour := CC_Flavour.None) -> ^CC_Type {
	if quals &~ t.quals == 0 && flavour == .None do return t
	marked := new(CC_Type)
	marked^ = t^
	marked.quals |= quals
	marked.pointer = nil
	if flavour != .None do marked.flavour = flavour
	else do marked.of = t.of != nil ? t.of : t
	return marked
}

// One of the checks that isn't written as C, as outside_ask has it: whether it's plainly right. The same is asked as of one that is written.
cc_outside_check :: proc(reader: ^^CC, shared: ^CC_Shared, ask: string) -> bool {
	parts := strings.split(ask, "\t")
	if len(parts) < 3 do return false
	if reader^ == nil || reader^.bad != "" {
		c := new(CC)
		source := new(CC_Source)
		source.find = proc(data: rawptr, name: string, nth: int) -> (text: string, decl: int, ok: bool) {return}
		source.state = proc(data: rawptr, name: string) -> u64 {return 0}
		c.source, c.strict = source, true
		cc_start(c, shared)
		reader^ = c
	}
	c := reader^
	c.scopes = nil
	function :: proc(c: ^CC, name: string) -> ^CC_Type {
		// An object-like alias such as sl_fetch_ws_text names the very
		// same declaration. This only proves the check, not the link name.
		target := name
		if line, ok := c.shared.macros[name]; ok {
			if !cc_define(&c.macros, line) do return nil
			m := c.macros[name]
			if m.call || len(m.body) != 1 || m.body[0].kind != .Name do return nil
			target = m.body[0].text
			if target in c.shared.macros do return nil
		}
		s := cc_find(c, target)
		if c.bad != "" || s == nil || s.kind != .Func || s.type.kind != .Func || s.odd || s.weak || s.type.unspecified do return nil
		return s.type
	}
	type :: proc(c: ^CC, spelling: string) -> ^CC_Type {
		toks := cc_tokens(c, spelling)
		if c.bad != "" do return nil
		// A parameter's name is appended after its type. Something like
		// `int (*)` is a type, but `int (*) sl_a0` isn't a declaration.
		for tok in toks do if tok.kind != .Name && tok.text != "*" do return nil
		c.toks, c.i = toks, 0
		base, storage := cc_base(c)
		name, t, _ := cc_declarator(c, base)
		// The spelling must be a type on its own. A declarator name would
		// collide with the probe's own parameter, and a value must be complete.
		if c.bad != "" || c.i != len(c.toks) || name != "" || storage.typedef_ || storage.extern_ || storage.static_ || storage.thread || storage.auto_ do return nil
		if t.kind == .Struct || t.kind == .Union do cc_complete(c, t)
		return c.bad == "" && t.complete && !t.odd && t.kind != .Array && t.kind != .Func ? t : nil
	}
	f, nothing, read_only := function(c, parts[0]), type(c, "void *"), type(c, "const void *")
	if f == nil || nothing == nil || read_only == nil do return false
	passed := parts[3:]
	if len(passed) < len(f.params) || len(passed) > len(f.params) && !f.variadic do return false
	signs := false
	for text in passed do signs ||= text[0] == 'S' || text[0] == 'B'
	for text, i in passed {
		t := type(c, text[1:])
		if t == nil || t.kind == .Void do return false
		if i >= len(f.params) do continue
		p := f.params[i]
		if !cc_takes(p, text[0] == 'S' ? nothing : t, false) do return false
		if !signs do continue
		again: ^CC_Type
		switch text[0] {
		case 'S', 'W': again = t
		case 'B':      again = read_only
		}
		if !cc_takes(p, again, true) do return false
	}
	if parts[2] != "" do for name in strings.split(parts[2], "|") {
		free := function(c, name)
		if free == nil || len(free.params) != 1 || !cc_takes(free.params[0], nothing, false) do return false
	}
	for text in strings.split(parts[1], "|") {
		t := type(c, text)
		if t == nil do return false
		if t.quals == 0 && cc_exact(f.base, t, true) do return true
	}
	return false
}
