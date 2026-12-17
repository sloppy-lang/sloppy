package sloppy

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

/*
`any<T>()`, behind `import std/test`, is a value of `T` that a `sim test`'s seed picks. Making one is the prelude's `__anyOf`, written in Sloppy with
`match type`, `fieldsOf` and `variantsOf`, and runtime/any.c keeps the choices a run drew and shrinks a failing run's. What's here is what only the
compiler knows: whether a call is somewhere a seed picks values, whether its type can be made at all, which of a union's variants end soonest, and
the bounds a type's rule writes out on its fields, so most of what's made keeps it the first time.
*/

checking_test: ^Test_Decl // the test whose own body is being checked, which says whether it's a `sim test`

// A call of `any<T>()`, or of `c.any<T>()` in a type's own `any`: in a test that has seeds, and of a type it can make.
check_any_call :: proc(e: ^Expr, f: ^Fn_Info, fresh: []^Type) {
	if f.owner == nil && checking_test != nil && c.in_fn == nil && !checking_test.is_sim {
		report(c.file, e.pos, e.end, "`any` only makes values in a `sim test`, whose seed picks them", fmt.tprintf("Write `sim test \"%s\" {{ ... }}`, which runs once for each of 100 seeds and shrinks a failure to the smallest that still fails.", checking_test.name))
		return
	}
	if len(fresh) != 1 do return
	t := prune(fresh[0])
	if !is_whole_type(t) do return
	name := type_name(t)
	// A type's own `any` that asks for one of itself asks again, for ever.
	if in_own := c.in_fn; f.owner != nil && in_own != nil && in_own.name == "any" && in_own.owner != nil && !in_own.has_self && (t.kind == .Named || t.kind == .Prim) && t.info == in_own.owner {
		help := fmt.tprintf("Make each of its fields with `c.any<...>()`, and build the `%s` from them.", name)
		if t.info.kind == .Distinct && t.info.base != nil do help = fmt.tprintf("Make what it holds with `c.any<%s>()`, and build the `%s` from that.", type_name(subst(t.info.base, t.info.params, t.args)), name)
		report(c.file, e.pos, e.end, fmt.tprintf("`%s.any` asks for one of its own type, which would ask again, for ever", t.info.name), help)
		return
	}
	seen := make(map[string]bool, context.temp_allocator)
	if why, help := cannot_make(t, &seen, "", 0); why != "" {
		report(c.file, e.pos, e.end, fmt.tprintf("`any` can't make a `%s`, as %s", name, why), help)
	} else if any_rank(t) >= ANY_DEEPEST {
		report(c.file, e.pos, e.end, fmt.tprintf("`any` can't make a `%s`, as every one holds another, with no end", name), "Give it a variant, or a field that can be empty, as a `List` or a `T?`, where it can stop.")
	}
}

// What to write for a type `any` can't make on its own: an `any` of its own, or, for a library's, one for the type that holds it.
@(private = "file")
own_any_help :: proc(info: ^Named_Info, name: string) -> string {
	if info.is_prelude || info.pkg != nil && info.pkg.lib != nil {
		return fmt.tprintf("Give the type that holds it a `test pub fn T.any(c: test.Choices): T` of its own, which `any` uses instead. `%s` doesn't say how one is made.", info.is_prelude ? "the prelude" : info.pkg.path)
	}
	return fmt.tprintf("Give `%s` a `test pub fn %s.any(c: test.Choices): %s` that makes one, which `any` uses wherever one is needed.", name, name, name)
}

// Whether nothing in it is still to be worked out, as a template's `T` is.
@(private = "file")
is_whole_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	#partial switch t.kind {
	case .Var, .Param, .Poison: return false
	case .Named, .Variant:
		for a in t.args do if !is_whole_type(a) do return false
	case .Fn:
		return true
	}
	return true
}

// A type's own `any`: a function of it without `self`, which takes the run's choices and gives one of it. `wrong` says how one of that name isn't.
own_any :: proc(info: ^Named_Info) -> (has: bool, wrong: string) {
	if info == nil do return false, ""
	m, ok := info.methods["any"]
	if !ok do return false, ""
	if m.has_self do return true, "takes `self`"
	takes := len(m.params) == 1
	if takes {
		p := prune(m.params[0].type)
		takes = p.kind == .Named && p.info.is_prelude && p.info.name == "Choices"
	}
	if !takes do return true, "doesn't take one `test.Choices`"
	if m.ret != nil {
		r := prune(m.ret)
		if (r.kind != .Named && r.kind != .Prim) || r.info != info do return true, fmt.tprintf("doesn't give a `%s`", info.name)
	}
	return true, ""
}

// Why `any` can't make a `t`, or nothing if it can, and what to do about it. `path` is where `t` is in what was asked for, as `lines.price`, or
// nothing for all of it.
@(private = "file")
cannot_make :: proc(t: ^Type, seen: ^map[string]bool, path: string, depth: int) -> (why: string, help: string) {
	t := prune(t)
	if depth > 64 do return "", ""
	name := type_name(t)
	who := path == "" ? fmt.tprintf("`%s`", name) : fmt.tprintf("`%s`, a `%s`,", path, name)
	#partial switch t.kind {
	case .Prim, .Poison, .Void:
		return "", ""
	case .Fn:
		return fmt.tprintf("%s is a function, which can't be made from choices", who), ""
	case .Variant:
		return parts_cannot(variant_fields(t), seen, path, depth)
	case .Named:
	case:
		return fmt.tprintf("%s has no values to make", who), ""
	}
	info := t.info
	// The prelude's own, which it knows how to make.
	switch {
	case info == option_info, info == result_info, info == list_info, info.is_prelude && (info.name == "Map" || info.name == "Set"):
		for a in t.args do if why, help := cannot_make(a, seen, path, depth + 1); why != "" do return why, help
		return "", ""
	case info == bytes_info, info == error_info, info.is_prelude && (info.name == "Duration" || info.name == "Uuid"):
		return "", ""
	case info.is_tuple:
		return parts_cannot(info.fields, seen, path, depth, info.params, t.args)
	}
	if has, wrong := own_any(info); has {
		if wrong != "" do return fmt.tprintf("%s has an `any` that %s, so it isn't what makes one", who, wrong), fmt.tprintf("Give it another name. `any<%s>()` uses a `test pub fn %s.any(c: test.Choices): %s` when there is one, so a function of that name that isn't one is in its way.", name, name, name)
		return "", ""
	}
	if info.is_prelude do return fmt.tprintf("%s can't be made from choices", who), ""
	if info.kind == .Interface do return fmt.tprintf("%s is an interface, and any type could be behind one", who), ""
	if info.kind == .Foreign do return fmt.tprintf("%s is C's", who), ""
	if info.is_opaque do return fmt.tprintf("%s is `opaque`, so only `%s` knows what it's made of", who, info.pkg.path), own_any_help(info, name)
	// By the whole type, as `Box<int>` can be made where `Box<fn(int): int>` can't.
	if name in seen do return "", ""
	seen[name] = true
	for bounds in fields_bounds(t) {
		if bounds_empty(bounds) do return fmt.tprintf("%s has a rule, `%s`, that nothing keeps", who, rule_written(t)), own_any_help(info, name)
	}
	switch info.kind {
	case .Distinct:
		if info.base == nil do return "", ""
		return cannot_make(subst(info.base, info.params, t.args), seen, path, depth + 1)
	case .Record:
		return parts_cannot(info.fields, seen, path, depth, info.params, t.args)
	case .Union:
		for _, i in info.variants {
			variant := Type{kind = .Variant, info = info, args = t.args, variant = i}
			if why, help := parts_cannot(variant_fields(&variant), seen, path, depth); why != "" do return why, help
		}
	case .Interface, .Prim, .Foreign:
	}
	return "", ""
}

@(private = "file")
parts_cannot :: proc(fields: []Field, seen: ^map[string]bool, path: string, depth: int, params: []^Type = nil, args: []^Type = nil) -> (why: string, help: string) {
	for f in fields {
		at := path == "" ? f.name : fmt.tprintf("%s.%s", path, f.name)
		if why, help := cannot_make(subst(f.type, params, args), seen, at, depth + 1); why != "" do return why, help
	}
	return "", ""
}

// What a variant holds, by name, or by position as `0`, `1` and on.
@(private = "file")
variant_fields :: proc(t: ^Type) -> []Field {
	v := t.info.variants[t.variant]
	out := make([dynamic]Field, context.temp_allocator)
	for f in v.fields do append(&out, Field{f.name, subst(f.type, t.info.params, t.args), false, nil})
	for p, i in v.payload do append(&out, Field{fmt.tprintf("%d", i), subst(p, t.info.params, t.args), false, nil})
	return out[:]
}

// What a variant holds, by name or by position.
@(private = "file")
variant_parts :: proc(t: ^Type) -> []^Type {
	out := make([dynamic]^Type, context.temp_allocator)
	for f in variant_fields(t) do append(&out, f.type)
	return out[:]
}

ANY_DEEPEST :: 1 << 20

// How deep a value of `t` has to go, at least, where a list, a map, a set and an option can always be empty. A union's variant that holds its own
// union again, with nothing that can be empty in between, goes deeper than one that doesn't, which is how a value of a recursive type ends.
any_rank :: proc(t: ^Type) -> int {
	visiting := make(map[^Named_Info]bool, context.temp_allocator)
	return rank_of(t, &visiting, 0)
}

// The position of the union's variant a value can end soonest in, the first of those as deep as each other. The union itself counts as being made, so a
// variant that holds it again, with nothing that can be empty in between, is never the nearest while another isn't.
any_nearest :: proc(t: ^Type) -> int {
	t := prune(t)
	if t.kind != .Named || t.info.kind != .Union do return 0
	visiting := make(map[^Named_Info]bool, context.temp_allocator)
	visiting[t.info] = true
	nearest, least := 0, ANY_DEEPEST + 1
	for _, i in t.info.variants {
		variant := Type{kind = .Variant, info = t.info, args = t.args, variant = i}
		if rank := rank_of(&variant, &visiting, 0); rank < least do nearest, least = i, rank
	}
	return nearest
}

@(private = "file")
rank_of :: proc(t: ^Type, visiting: ^map[^Named_Info]bool, depth: int) -> int {
	t := prune(t)
	if depth > 64 do return ANY_DEEPEST
	#partial switch t.kind {
	case .Variant:
		deepest := 0
		for p in variant_parts(t) do deepest = max(deepest, rank_of(p, visiting, depth + 1))
		return min(ANY_DEEPEST, deepest + 1)
	case .Named:
	case:
		return 0
	}
	info := t.info
	switch {
	case info == option_info, info == list_info, info.is_prelude && (info.name == "Map" || info.name == "Set"):
		return 0
	case info == result_info:
		least := ANY_DEEPEST
		for a in t.args do least = min(least, rank_of(a, visiting, depth + 1))
		return min(ANY_DEEPEST, least + 1)
	}
	if has, wrong := own_any(info); has && wrong == "" do return 0
	if info.is_prelude && !info.is_tuple do return 0
	if info in visiting do return ANY_DEEPEST
	visiting[info] = true
	defer delete_key(visiting, info)
	switch info.kind {
	case .Distinct:
		if info.base != nil do return rank_of(subst(info.base, info.params, t.args), visiting, depth + 1)
	case .Record:
		deepest := 0
		for f in info.fields do deepest = max(deepest, rank_of(subst(f.type, info.params, t.args), visiting, depth + 1))
		return min(ANY_DEEPEST, deepest + 1)
	case .Union:
		least := ANY_DEEPEST
		for _, i in info.variants {
			variant := Type{kind = .Variant, info = info, args = t.args, variant = i}
			least = min(least, rank_of(&variant, visiting, depth + 1))
		}
		return least
	case .Interface, .Prim, .Foreign:
	}
	return 0
}

// What a type's rule says of one of its fields: `least` to `most` for a whole number, `low` to `high` for a float, each end open or closed, and
// `shortest` to `longest` for the length of text, `Bytes` or a list.
Rule_Bounds :: struct {
	least, most, shortest, longest: i64,
	low, high:                      f64,
	low_open, high_open:            bool,
}

no_bounds :: proc() -> Rule_Bounds {
	return {min(i64), max(i64), 0, max(i64), math.inf_f64(-1), math.inf_f64(1), false, false}
}

// The bounds as the prelude's `$ruleBound` gives them, by number: `least`, `most`, `shortest`, `longest`, the bits of `low` and `high`, and whether
// each of those is open, as 1.
rule_bound_words :: proc(b: Rule_Bounds) -> [8]i64 {
	return {b.least, b.most, b.shortest, b.longest, transmute(i64)b.low, transmute(i64)b.high, b.low_open ? 1 : 0, b.high_open ? 1 : 0}
}

// A whole number as C has it, where the least one can't be written as a literal.
int64_text :: proc(n: i64) -> string {
	return n == min(i64) ? "INT64_MIN" : fmt.tprintf("INT64_C(%d)", n)
}

// Whether nothing at all keeps these bounds.
bounds_empty :: proc(b: Rule_Bounds) -> bool {
	return b.least > b.most || b.shortest > b.longest || b.low > b.high || b.low == b.high && (b.low_open || b.high_open)
}

@(private = "file")
Bounded :: enum {
	Nothing,
	Whole,
	Real,
	Length,
}

// What bounds on a field of this type are read as: a whole number's, a float's, a length, or none, as for a `Decimal`, which is asked instead.
@(private = "file")
bounded_as :: proc(t: ^Type) -> Bounded {
	t := prune(t)
	#partial switch t.kind {
	case .Prim:
		if is_int_prim(t.prim) do return .Whole
		if is_float_prim(t.prim) do return .Real
		if t.prim == .String do return .Length
	case .Named:
		if t.info == list_info || t.info == bytes_info do return .Length
	}
	return .Nothing
}

// What a type's rule says of one of its fields, where it's written as bounds joined by `&&`: `self >= 18` and `self.length <= 40` of what a type of
// one value holds, `self.age >= 18` and `0.0 < self.share && self.share < 1.0` of a record's fields. Anything else in the rule is left to asking it,
// and each value that doesn't keep it is made again. `field` is the field's name, as `fieldsOf` gives it, and `type` its type.
rule_bounds :: proc(t: ^Type, field: string, type: ^Type) -> Rule_Bounds {
	bounds := no_bounds()
	t := prune(t)
	if t.kind != .Named || t.info.type_decl == nil || t.info.type_decl.rule == nil do return bounds
	#partial switch t.info.kind {
	case .Distinct: bound_by(t.info.type_decl.rule, "", bounded_as(type), &bounds)
	case .Record: bound_by(t.info.type_decl.rule, field, bounded_as(type), &bounds)
	}
	return bounds
}

// The bounds of each of a type's fields, in the order `fieldsOf` has them.
fields_bounds :: proc(t: ^Type) -> []Rule_Bounds {
	t := prune(t)
	if t.kind != .Named do return nil
	#partial switch t.info.kind {
	case .Distinct:
		if t.info.base == nil do return nil
		out := make([]Rule_Bounds, 1, context.temp_allocator)
		out[0] = rule_bounds(t, "", subst(t.info.base, t.info.params, t.args))
		return out
	case .Record:
		out := make([]Rule_Bounds, len(t.info.fields), context.temp_allocator)
		for f, i in t.info.fields do out[i] = rule_bounds(t, f.name, subst(f.type, t.info.params, t.args))
		return out
	}
	return nil
}

@(private = "file")
bound_by :: proc(e: ^Expr, field: string, as: Bounded, bounds: ^Rule_Bounds) {
	v, is_binary := e.v.(Binary)
	if !is_binary || as == .Nothing do return
	if v.op == .And {
		bound_by(v.left, field, as, bounds)
		bound_by(v.right, field, as, bounds)
		return
	}
	op := v.op
	length, n, exact, ok := bound_parts(v.left, v.right, field)
	if !ok {
		length, n, exact, ok = bound_parts(v.right, v.left, field)
		if !ok do return
		#partial switch op {
		case .Lt: op = .Gt
		case .Gt: op = .Lt
		case .Le: op = .Ge
		case .Ge: op = .Le
		}
	}
	// A length is only that of text, `Bytes` or a list, and a value's bounds only those of a number.
	if length != (as == .Length) do return
	if as == .Real {
		#partial switch op {
		case .Ge, .Gt:
			if n > bounds.low || n == bounds.low && op == .Gt do bounds.low, bounds.low_open = n, op == .Gt
		case .Le, .Lt:
			if n < bounds.high || n == bounds.high && op == .Lt do bounds.high, bounds.high_open = n, op == .Lt
		case .Eq:
			bound_by_real_eq(n, bounds)
		}
		return
	}
	// A whole number's ends are whole too, and a bound past them, or with a fraction, is left to asking the rule.
	whole, is_whole := exact.?
	if !is_whole {
		if n != math.floor(n) || n < -9.2e18 || n > 9.2e18 do return
		whole = i64(n)
	}
	low, high := &bounds.least, &bounds.most
	if length do low, high = &bounds.shortest, &bounds.longest
	#partial switch op {
	case .Ge: low^ = max(low^, whole)
	case .Gt: low^ = max(low^, whole + 1)
	case .Le: high^ = min(high^, whole)
	case .Lt: high^ = min(high^, whole - 1)
	case .Eq:
		low^ = max(low^, whole)
		high^ = min(high^, whole)
	}
}

@(private = "file")
bound_by_real_eq :: proc(n: f64, bounds: ^Rule_Bounds) {
	if n > bounds.low || n == bounds.low do bounds.low, bounds.low_open = n, bounds.low_open && n == bounds.low
	if n < bounds.high || n == bounds.high do bounds.high, bounds.high_open = n, bounds.high_open && n == bounds.high
}

// The field on one side, as `self` of a type of one value or `self.age` of a record, or its `.length`, and a number written out on the other.
@(private = "file")
bound_parts :: proc(subject_side, number_side: ^Expr, field: string) -> (length: bool, n: f64, exact: Maybe(i64), ok: bool) {
	at := subject_side
	if s, is_field := at.v.(Field_Expr); is_field && s.name == "length" && !field_optional(s) && !is_field_of_self(at, field) {
		length = true
		at = s.base
	}
	if !is_field_of_self(at, field) do return
	negative := false
	number := number_side
	if u, is_unary := number.v.(Unary); is_unary && u.op == .Neg {
		negative = true
		number = u.value
	}
	// A whole number written out is kept exactly, as a float can't hold every `int`.
	#partial switch lit in number.v {
	case Int_Lit:
		digits, _ := strings.remove_all(lit.text, "_", context.temp_allocator)
		whole, parsed := strconv.parse_i64(digits)
		if !parsed do return
		if negative do whole = -whole
		return length, f64(whole), whole, true
	case Float_Lit:
		digits, _ := strings.remove_all(lit.text, "_", context.temp_allocator)
		value, parsed := strconv.parse_f64(digits)
		if !parsed do return
		return length, negative ? -value : value, nil, true
	}
	return
}

// `self`, for a type of one value, whose one field is what `self` is in its rule, or `self.field` for a record's.
@(private = "file")
is_field_of_self :: proc(e: ^Expr, field: string) -> bool {
	if field == "" {
		id, is_ident := e.v.(Ident)
		return is_ident && id.name == "self"
	}
	f, is_field := e.v.(Field_Expr)
	if !is_field || field_optional(f) || f.name != field do return false
	base, is_ident := f.base.v.(Ident)
	return is_ident && base.name == "self"
}

// A type's rule as it's written, for saying that `any` couldn't keep it.
rule_written :: proc(t: ^Type) -> string {
	t := prune(t)
	if t.kind != .Named || t.info.type_decl == nil || t.info.type_decl.rule == nil || t.info.pkg == nil || t.info.pkg.file == nil do return "its rule"
	rule := t.info.type_decl.rule
	text := t.info.pkg.file.text
	if rule.pos.offset < 0 || rule.end > len(text) || rule.pos.offset >= rule.end do return "its rule"
	return text[rule.pos.offset:rule.end]
}
