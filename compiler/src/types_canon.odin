package sloppy

// Each type's one interned copy, and the key that says which it is. Apart from codegen.odin so they outlive the C generator.

import "core:slice"
import "core:strings"

// A type with every unknown settled and every generic replaced, ready to name. Returns the one copy `intern` keeps, unless a generic's
// parameter got through, which is a bug `ctype` reports.
canon :: #force_inline proc(t: ^Type) -> ^Type {
	if t != nil && is_interned(t) do return t
	return canon_in(t, nil, nil)
}

// `canon(subst(t, from, to))` in one walk, making nothing new for a type seen before.
canon_in :: proc(t: ^Type, from, to: []^Type) -> ^Type {
	t := prune(t)
	if t == nil do return intern(t_void^)
	if is_interned(t) do return t // which has nothing left to replace
	// These leaves need neither substitutions nor a walk of their shape.
	// Only reuse this pass's interned copy, with the same identity as in
	// same_shape. A collision just goes back through the full table.
	if t.kind == .Prim {
		tc := type_caches()
		if p := tc.prim_types[t.prim]; p != nil && p.info == t.info do return p
		p := intern(t^)
		if lab_ir_keeps() do tc.prim_types[t.prim] = p
		return p
	}
	if t.kind == .Named && len(t.args) == 0 && t.info.database == nil {
		tc := type_caches()
		slot := (uintptr(t.info) >> 4) % len(tc.named_leaves)
		if p := tc.named_leaves[slot]; p != nil && p.info == t.info do return p
		p := intern(t^)
		if lab_ir_keeps() do tc.named_leaves[slot] = p
		return p
	}
	return canon_other(t, from, to)
}

@(private = "file")
canon_other :: #force_no_inline proc(t: ^Type, from, to: []^Type) -> ^Type {
	#partial switch t.kind {
	case .Param:
		for f, i in from {
			if f == t do return canon(to[i])
		}
		return t
	case .Var:
		#partial switch t.literal {
		case .Int: return canon(t_int)
		case .Float: return canon(t_float)
		}
		return intern(t_void^)
	case .Poison, .Never, .Void:
		return intern(t^)
	case .Named, .Variant:
		// `Orders` from `schema Orders "..."` is its engine's `Db`: once checked, that's all a connection is.
		if t.kind == .Named && t.info.database != nil do return intern(Type{kind = .Named, info = t.info.database})
		if len(t.args) == 0 do return intern(t^)
		buf: [8]^Type
		args := len(t.args) <= len(buf) ? buf[:len(t.args)] : make([]^Type, len(t.args), context.temp_allocator)
		all := true
		for a, i in t.args {
			args[i] = canon_in(a, from, to)
			all = all && is_interned(args[i])
		}
		// Defaults in particular reach the same Option<T> many times in
		// both discovery and generation. Compare only after substitution.
		if all && t.kind == .Named && len(args) == 1 {
			tc := type_caches()
			slot := ((uintptr(t.info) >> 4) ~ uintptr(args[0].canon_id)) % len(tc.named_single)
			if p := tc.named_single[slot]; p != nil && p.info == t.info && p.args[0] == args[0] do return p
			shape := t^
			shape.args = args
			p := intern(shape)
			if lab_ir_keeps() do tc.named_single[slot] = p
			return p
		}
		shape := t^
		shape.args = args
		if all do return intern(shape)
		out := type_clone(shape)
		out.args = slice.clone(args)
		return out
	case .Fn:
		buf: [8]^Type
		params := len(t.params) <= len(buf) ? buf[:len(t.params)] : make([]^Type, len(t.params), context.temp_allocator)
		all := true
		for a, i in t.params {
			params[i] = canon_in(a, from, to)
			all = all && is_interned(params[i])
		}
		shape := t^
		shape.params = params
		shape.ret = canon_in(t.ret, from, to)
		if all && is_interned(shape.ret) do return intern(shape)
		out := type_clone(shape)
		out.params = slice.clone(params)
		return out
	case .Set:
		// What a parameter stands for can be a union itself, which `prune` flattens into this one.
		if len(from) > 0 do return canon(subst(t, from, to))
		// `Order.Draft | Order.Paid` is just an `Order` in memory, so members are distinct only by layout.
		// Most sets have only two members. As with arguments above, intern
		// copies the final slice. Keep the first representative of each
		// layout key, including when two different variants share it.
		buf: [8]^Type
		keys: [len(buf)]string
		members := buf[:]
		large := len(type_members(t)) > len(buf)
		seen: map[string]bool
		if large {
			members = make([]^Type, len(type_members(t)), context.temp_allocator)
			seen = make(map[string]bool, context.temp_allocator)
		}
		n := 0
		all := true
		for m in type_members(t) {
			c_m := canon(m)
			if c_m.kind == .Variant do c_m = parent_of(c_m)
			if c_m.kind == .Void do continue // a generic's `E` that nothing ever settled
			k := type_key(c_m)
			if large {
				if k in seen do continue
				seen[k] = true
			} else {
				if slice.contains(keys[:n], k) do continue
				keys[n] = k
			}
			members[n] = c_m
			n += 1
			all = all && is_interned(c_m)
		}
		if n == 0 do return intern(t_void^)
		if n == 1 do return members[0]
		if large {
			slice.sort_by(members[:n], proc(a, b: ^Type) -> bool {return type_key(a) < type_key(b)})
		} else {
			// We already have the keys for these few members.
			for i in 1 ..< n {
				for j := i; j > 0 && keys[j] < keys[j-1]; j -= 1 {
					keys[j], keys[j-1] = keys[j-1], keys[j]
					members[j], members[j-1] = members[j-1], members[j]
				}
			}
		}
		// intern copies the extra and its members only on a miss.
		shape := t^
		extra := Type_Extra{members = members[:n]}
		shape.extra = &extra
		if all do return intern(shape)
		out := type_clone(shape)
		out.extra.members = slice.clone(members[:n])
		return out
	}
	return t
}

// Whether this is the one copy of a concrete type that `intern` keeps. A copy of it isn't, though it has the same number, nor is one kept by an earlier pass.
is_interned :: #force_inline proc(t: ^Type) -> bool {
	id := int(t.canon_id)
	return id != 0 && id <= len(g.interned) && g.interned[id - 1] == t
}

// The one copy of a concrete type of this shape, whose parts are each the one copy of theirs, so a type's key and C type are each worked out
// once. `shape`'s parts can be temporary, as they're copied the first time. Two differ by what `type_key` and their C read: a `fn`'s
// `mutable` counts, and what it captured, which is only for the checker's messages, doesn't. So does whether a variant is meant, which the
// same C type can be either way, as what it's handed to sees its union only when it isn't (see `widen_handed`).
intern :: proc(shape: Type) -> ^Type {
	mix :: #force_inline proc(h: u64, v: u64) -> u64 {return (h ~ v) * 0x100000001b3}
	ids :: proc(h: u64, types: []^Type) -> u64 {
		h := mix(h, u64(len(types)))
		for t in types do h = mix(h, u64(t.canon_id))
		return h
	}
	h := mix(0xcbf29ce484222325, u64(shape.kind))
	#partial switch shape.kind {
	case .Prim: h = mix(mix(h, u64(shape.prim)), u64(uintptr(shape.info)))
	case .Named: h = ids(mix(h, u64(uintptr(shape.info))), shape.args)
	case .Variant: h = ids(mix(mix(mix(h, u64(uintptr(shape.info))), u64(shape.variant)), shape.taken_apart ? 1 : 0), shape.args)
	case .Fn: h = mix(ids(mix(h, u64(shape.mutable)), shape.params), u64(shape.ret.canon_id))
	case .Set: h = ids(h, shape.extra.members)
	}
	// Repeated specializations often alternate between a few layouts.
	// Keep only intern's own copies, never the caller's temporary shape.
	tc := type_caches()
	slot := (h ~ (h >> 32)) % len(tc.recent_shapes)
	if p := tc.recent_shapes[slot]; p != nil && same_shape(p, shape) do return p
	for {
		id, taken := g.intern_slots[h]
		if !taken do break
		if p := g.interned[id - 1]; same_shape(p, shape) {
			if lab_ir_keeps() do tc.recent_shapes[slot] = p
			return p
		}
		h += 1
	}
	out := type_clone(shape)
	// A helper built off the main thread interns nothing: what it's given is a copy no one else has, and it's built again in order.
	keep := lab_ir_may_write()
	#partial switch shape.kind {
	case .Named, .Variant: out.args = len(shape.args) > 0 ? slice.clone(shape.args) : nil
	case .Fn: out.params = slice.clone(shape.params)
	case .Set: out.extra.members = slice.clone(shape.extra.members)
	}
	if !keep do return out
	append(&g.interned, out)
	append(&g.interned_keys, "")
	append(&g.ctype_of, nil)
	append(&g.lab_ir_ids, Lab_IR_Id{})
	out.canon_id = u32(len(g.interned))
	g.intern_slots[h] = out.canon_id
	tc.recent_shapes[slot] = out
	return out
}

@(private = "file")
same_shape :: proc(a: ^Type, b: Type) -> bool {
	same :: proc(x, y: []^Type) -> bool {
		if len(x) != len(y) do return false
		for t, i in x {
			if t != y[i] do return false
		}
		return true
	}
	if a.kind != b.kind do return false
	#partial switch a.kind {
	case .Prim: return a.prim == b.prim && a.info == b.info
	case .Named: return a.info == b.info && same(a.args, b.args)
	case .Variant: return a.info == b.info && a.variant == b.variant && a.taken_apart == b.taken_apart && same(a.args, b.args)
	case .Fn: return a.mutable == b.mutable && a.ret == b.ret && same(a.params, b.params)
	case .Set: return same(type_members(a), b.extra.members)
	}
	return true
}

parent_of :: proc(t: ^Type) -> ^Type {
	if is_interned(t) do return intern(Type{kind = .Named, info = t.info, args = t.args})
	out := new(Type)
	out.kind, out.info, out.args = .Named, t.info, t.args
	return out
}

mono :: proc(t: ^Type) -> ^Type {
	if gf.fc == nil do return canon(t)
	return canon_in(t, gf.fc.from, gf.fc.to)
}

unique_type_name :: proc(info: ^Named_Info) -> string {
	// A prelude type that only a library's import names, as `Html` or `shape`'s `Limit`, goes by that library's key where the program has a type of its own
	// called the same: `std/html`, as a library's package is keyed, and never a package of the program's called `html`, which has a type of that name too.
	if info.is_prelude && c.root != nil && info.name in c.root.types && needs_import(info) do return tprintf("%s%s:%s", STD, prelude_library(info.name), info.name)
	if info.pkg == nil || info.pkg == c.root || info.is_prelude do return info.name
	return tprintf("%s:%s", package_key(info.pkg), info.name)
}

type_key :: proc(t: ^Type) -> string {
	t := prune(t)
	if t == nil do return "void"
	// The one copy of a concrete type keeps its key, as it's asked for often.
	if is_interned(t) {
		if key := g.interned_keys[t.canon_id - 1]; key != "" do return key
		if !lab_ir_keeps() do return type_key_of(t)
		key := strings.clone(type_key_of(t))
		g.interned_keys[t.canon_id - 1] = key
		return key
	}
	return type_key_of(t)
}

@(private = "file")
type_key_of :: proc(t: ^Type) -> string {
	switch t.kind {
	case .Poison, .Never, .Void:
		return "void"
	case .Prim:
		return t.prim == .Decimal ? "decimal.Decimal" : t.info.name // as a program can have a type of its own called `Decimal`
	case .Var:
		#partial switch t.literal {
		case .Int: return "int"
		case .Float: return "float"
		}
		return "void"
	case .Param:
		return tprintf("<%s>", t.name)
	case .Fn:
		return "fn"
	case .Named, .Variant:
		if len(t.args) == 0 do return unique_type_name(t.info)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, unique_type_name(t.info))
		strings.write_byte(&b, '<')
		for a, i in t.args {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, type_key(a))
		}
		strings.write_byte(&b, '>')
		return strings.to_string(b)
	case .Set:
		b := strings.builder_make(context.temp_allocator)
		for m, i in type_members(t) {
			if i > 0 do strings.write_byte(&b, '|')
			strings.write_string(&b, type_key(m))
		}
		return strings.to_string(b)
	}
	return "?"
}

// A union whose variants hold nothing, as `type Color = | Red | Blue`. Each of its values is one immortal object, made once (see `gen_unit`), so
// it's never counted: keeping one, or letting it go, does nothing.
is_enum :: proc(info: ^Named_Info) -> bool {
	if info.kind != .Union || is_by_value_union(info) do return false
	for v in info.variants do if len(v.fields) > 0 || len(v.payload) > 0 do return false
	return true
}
