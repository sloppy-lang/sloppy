package sloppy

import "core:strings"

// What could be written at a place, for `sloppy complete`. The name being typed there gets `COMPLETING` appended, so it can't exist, and the program is
// checked as usual. Whatever looks that name up finds nothing, and where the checker would list what is there instead, it's recorded here. So a
// completion is what the checker would have accepted at that place, by the checker's own rules for scope and privacy, and half-typed code is as much of a
// problem as it is for `sloppy check`.

COMPLETING :: "zq9Completing"

Completion_Kind :: enum {
	Local,
	Constant,
	Function,
	Method,
	Field,
	Variant,
	Type,
	Type_Parameter,
	Package,
	Keyword,
	Sql, // in `Db.sql { unique users (email) }`: a table, a column or a constraint's name, as `detail` says
}

Completion :: struct {
	kind:    Completion_Kind,
	name:    string,
	rank:    int, // how near it is: a block's own names, then the package's, then what's imported or always there
	type:    ^Type, // a local's, a constant's or a field's
	fn:      ^Fn_Info,
	info:    ^Named_Info, // a type, or the type a variant belongs to
	variant: int,
	pkg:     ^Package,
	detail:  string, // a `.Sql`'s
}

Completing :: struct {
	on:    bool,
	found: bool, // something looked the name up, even if nothing fits there
	items: [dynamic]Completion,
}

completing: Completing

// Whether this is the name being typed. What's offered next replaces what an earlier lookup offered, since a body can be checked twice.
is_completing :: proc(name: string) -> bool {
	if !completing.on || !strings.has_suffix(name, COMPLETING) do return false
	completing.found = true
	clear(&completing.items)
	return true
}

@(private = "file")
offer :: proc(item: Completion) {
	if item.name == "" || item.name == "_" || is_internal_name(item.name) || strings.has_suffix(item.name, COMPLETING) do return
	// A query's row has a name only the compiler gave it, which nobody can write.
	if item.kind == .Type && is_query_row(item.info) do return
	for other in completing.items do if other.name == item.name do return
	append(&completing.items, item)
}

@(private = "file")
KEYWORDS := []string{"let", "var", "return", "if", "else", "match", "for", "while", "in", "is", "try", "defer", "assert", "break", "continue", "scope", "with", "into", "true", "false", "self"}

// A value's name: what the enclosing blocks declare, nearest first, then functions, constants and types, the packages this file imports, and the keywords.
complete_names :: proc(pos: Pos) {
	depth := 0
	for s := c.scope; s != nil; s = s.parent {
		for n in s.bindings do if n.binding != nil do offer({kind = .Local, name = n.name, rank = depth, type = n.binding.type})
		depth += 1
	}
	names := make([dynamic]string, context.temp_allocator)
	names_in_scope(&names, .Fn, pos.offset)
	for name in names {
		if f, found := fn_in_scope(name, pos, pos.offset, quiet = true); found do offer({kind = .Function, name = name, rank = rank_of(f.pkg), fn = f})
	}
	clear(&names)
	names_in_scope(&names, .Const, pos.offset)
	for name in names {
		if b, found := const_in_scope(name, pos, pos.offset, quiet = true); found do offer({kind = .Constant, name = name, rank = rank_of(b.pkg), type = b.type})
	}
	complete_type_names(pos)
	for info in ([]^Named_Info{option_info, result_info}) {
		for variant, i in info.variants do offer({kind = .Variant, name = variant.name, rank = 300, info = info, variant = i})
	}
	for word in KEYWORDS do offer({kind = .Keyword, name = word, rank = 400})
}

@(private = "file")
rank_of :: proc(pkg: ^Package) -> int {
	return pkg == c.pkg ? 100 : (pkg == c.prelude || pkg == nil ? 300 : 200)
}

@(private = "file")
complete_type_names :: proc(pos: Pos) {
	names := make([dynamic]string, context.temp_allocator)
	names_in_scope(&names, .Type, pos.offset)
	for name in names {
		if info, found := type_in_scope(name, pos, pos.offset, quiet = true); found do offer({kind = .Type, name = name, rank = rank_of(info.pkg), info = info})
	}
	if imports := imports_at(pos.offset); imports != nil {
		for q in imports.qualified do offer({kind = .Package, name = q.name, rank = 200, pkg = q.pkg})
	}
}

// A type's name: those in scope, the function's own `T`, the built-in ones, and the packages this file imports.
complete_types :: proc(pos: Pos, params: []^Type) {
	for p in params do offer({kind = .Type_Parameter, name = p.name, rank = 0})
	complete_type_names(pos)
	for name, t in c.prims do offer({kind = .Type, name = name, rank = 300, info = t.info})
	offer({kind = .Keyword, name = "void", rank = 300})
}

// What a package exposes: `time.` and `import std/time { }`.
complete_package :: proc(pkg: ^Package, types_only := false) {
	for name in public_names(pkg) {
		if info, is_type := pkg.types[name]; is_type && info.is_pub {
			offer({kind = .Type, name = name, info = info})
		} else if types_only {
			continue
		} else if f, is_fn := pkg.fns[name]; is_fn {
			offer({kind = .Function, name = name, fn = f})
		} else if b, is_const := pkg.consts[name]; is_const {
			offer({kind = .Constant, name = name, type = b.type})
		}
	}
}

@(private = "file")
method_is_visible :: proc(m: ^Fn_Info) -> bool {
	return m.decl == nil || m.decl.is_pub || m.pkg == c.pkg || m.pkg == c.prelude
}

// What's on a value: its fields, then its methods. `after` ranks them behind what was offered before. In a one-value type's rule, where `self.` reaches
// both, the held value's members come after the type's own.
complete_members :: proc(t: ^Type, after := 0) {
	t := prune(t)
	#partial switch t.kind {
	case .Param:
		for bound in type_constraints(t) {
			b := prune(bound)
			if b.kind != .Named do continue
			for name, m in b.info.methods do if m.has_self do offer({kind = .Method, name = name, rank = after + 1, fn = m})
		}
		return
	case .Named:
		// The fields every variant of a union has, which is all that can be read before knowing which variant it is.
		if t.info.kind == .Union && len(t.info.variants) > 0 {
			for f in t.info.variants[0].fields {
				if shared, is_shared := find_field(t, f.name); is_shared do offer({kind = .Field, name = f.name, rank = after, type = shared.type})
			}
		}
		// What a type of one value holds, by its declared name, or `value` if it has none, where it can be read.
		if is_one_value(t) && !held_hidden(t.info) do offer({kind = .Field, name = held_name(t.info.type_decl), rank = after, type = t.info.base})
	}
	for name in field_names(t) {
		if m, is_method := t.info.methods[name]; is_method {
			if m.has_self && method_is_visible(m) do offer({kind = .Method, name = name, rank = after + 1, fn = m})
			continue
		}
		if f, found := find_field(t, name); found do offer({kind = .Field, name = name, rank = after, type = f.type})
	}
}

// What's on a type itself: its variants, and its visible functions without `self` and constants.
complete_statics :: proc(info: ^Named_Info) {
	complete_variants(info)
	for name, m in info.methods {
		if !m.has_self && method_is_visible(m) do offer({kind = .Function, name = name, rank = 1, fn = m})
	}
	for name, b in info.consts {
		if b.is_pub || b.pkg == c.pkg || b.pkg == c.prelude do offer({kind = .Constant, name = name, rank = 1, type = b.type})
	}
}

// A step of an `@` path: a field, then the path's own methods. See paths.odin.
offer_field :: proc(name: string, type: ^Type, rank: int) {
	offer({kind = .Field, name = name, rank = rank, type = type})
}

offer_method :: proc(name: string, m: ^Fn_Info, rank: int) {
	offer({kind = .Method, name = name, rank = rank, fn = m})
}

complete_variants :: proc(info: ^Named_Info) {
	for variant, i in info.variants do offer({kind = .Variant, name = variant.name, info = info, variant = i})
	// And the types under a namespace, as `fs.Info`.
	if is_namespace_type(info) {
		for name, under in c.prelude.types do if strings.has_prefix(name, info.name) && len(name) > len(info.name) && name[len(info.name)] == '.' {
			offer({kind = .Type, name = name[len(info.name) + 1:], rank = 1, info = under})
		}
	}
}

// The fields a record being written can still be given.
complete_fields :: proc(fields: []Field, written: []Record_Field) {
	next: for f in fields {
		for w in written do if w.name == f.name do continue next
		offer({kind = .Field, name = f.name, type = f.type})
	}
}

// What a pattern can match a value against.
complete_patterns :: proc(subject: ^Type) {
	ctors, listed := constructors(subject)
	if !listed do return
	for ctor in ctors {
		// `Order.Paid` is offered as `Paid`, the part after the last dot.
		label := ctor.label
		if dot := strings.last_index_byte(label, '.'); dot >= 0 do label = label[dot + 1:]
		variant := -1
		if ctor.info != nil {
			for v, i in ctor.info.variants do if v.name == label do variant = i
		}
		if variant >= 0 {
			offer({kind = .Variant, name = label, info = ctor.info, variant = variant})
		} else if ctor.info != nil {
			offer({kind = .Type, name = label, info = ctor.info})
		} else {
			offer({kind = .Keyword, name = label})
		}
	}
}

// The fields a pattern such as `Paid { cents }` can bind.
complete_pattern_fields :: proc(names: []string, types: []^Type) {
	for name, i in names do offer({kind = .Field, name = name, type = types[i]})
}

// In `Db.sql { unique users (email) }`, what the schema has where the name being typed is: a table, a column, or a constraint's name.
complete_sql :: proc(names: []string, detail: string) {
	for name in names do offer(Completion{kind = .Sql, name = name, rank = 0, detail = detail})
}
