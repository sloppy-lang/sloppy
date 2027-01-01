#+build !wasi
package sloppy

// Reads the runtime's Odin for the tests in waits_test.odin, which read a package's C themselves.

import "core:fmt"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"

// What each name that a package declares goes by: what C and a program call it, if they can, and `rt/core:name` if not, or `rt/core/memory:name` for what's private to
// that file.
@(private = "file")
Names :: map[string]string

@(private = "file")
Declared :: struct {
	decl:    ^ast.Value_Decl,
	file:    ^ast.File,
	outside: bool, // in a `foreign` block
}

@(private = "file")
Runtime_Package :: struct {
	path:     string,
	names:    Names,
	private:  map[^ast.File]Names,
	declared: [dynamic]Declared,
}

// What's being read, and where it goes.
@(private = "file")
Runtime_Reader :: struct {
	m:         ^C_Mentions,
	packages:  map[string]^Runtime_Package, // by path, as `rt/core`
	types:     map[string]bool, // the types that are procedures, by what they go by
	runs:      map[string]bool, // and the procedures
	elsewhere: map[string]bool, // what's C's own, though one system's file can have a name of ours for it
	fields:    map[string]bool, // the names of what's a procedure in a struct
	here:      ^Runtime_Package,
	file:      ^ast.File,
	imports:   map[string]^Runtime_Package, // by what this file calls each, with nil for one that isn't the runtime's
	key:       string, // what the declaration goes by
}

@(private)
read_the_runtime :: proc(t: ^testing.T, m: ^C_Mentions) {
	r := Runtime_Reader{m = m}
	for from in RUNTIME_PACKAGES {
		pkg, ok := parser.parse_package_from_path(from.name)
		testing.expectf(t, ok, "%s can't be read", from.name)
		p := new(Runtime_Package)
		p.path = from.name
		r.packages[p.path] = p
		paths := make([dynamic]string)
		for path in pkg.files do if !strings.has_suffix(path, "_test.odin") do append(&paths, path)
		slice.sort(paths[:])
		for path in paths do declarations(&p.declared, pkg.files[path], pkg.files[path].decls[:], false)
		for d in p.declared do for name in d.decl.names {
			ident := name.derived.(^ast.Ident) or_continue
			into := &p.names
			if is_private(d) {
				if d.file not_in p.private do p.private[d.file] = make(Names)
				into = &p.private[d.file]
			}
			into[ident.name] = goes_by(p, d, ident.name)
			if d.outside do r.elsewhere[into[ident.name]] = true
		}
	}
	for _, p in r.packages do for d in p.declared {
		begin_declaration(&r, p, d)
		if d.decl.is_mutable || len(d.decl.values) != 1 do continue
		if is_procedure_type(&r, d.decl.values[0]) do r.types[r.key] = true
		if _, runs := d.decl.values[0].derived.(^ast.Proc_Lit); runs do r.runs[r.key] = true
	}
	for _, p in r.packages do for d in p.declared {
		begin_declaration(&r, p, d)
		for value in d.decl.values do walk_with(&r, value, note_procedure_fields)
	}
	for _, p in r.packages do for d in p.declared do read_declaration(&r, p, d)
}

@(private = "file")
declarations :: proc(into: ^[dynamic]Declared, file: ^ast.File, statements: []^ast.Stmt, outside: bool) {
	for statement in statements {
		#partial switch s in statement.derived {
		case ^ast.Value_Decl:
			append(into, Declared{s, file, outside})
		case ^ast.Block_Stmt:
			declarations(into, file, s.stmts, outside)
		case ^ast.When_Stmt:
			declarations(into, file, {s.body}, outside)
			if s.else_stmt != nil do declarations(into, file, {s.else_stmt}, outside)
		case ^ast.Foreign_Block_Decl:
			if s.body != nil do declarations(into, file, {s.body}, true)
		}
	}
}

// A name that's another one in a release is what it is without.
@(private = "file")
goes_by :: proc(p: ^Runtime_Package, d: Declared, name: string) -> string {
	outside := d.outside
	for attribute in d.decl.attributes do for elem in attribute.elems {
		#partial switch e in elem.derived {
		case ^ast.Ident:
			if e.name == "export" do outside = true
		case ^ast.Field_Value:
			field := e.field.derived.(^ast.Ident).name
			if field == "export" do outside = true // in one way of building, if not in all
			if field != "link_name" do continue
			value := e.value
			if either, ok := value.derived.(^ast.Ternary_When_Expr); ok do value = either.y
			if literal, ok := value.derived.(^ast.Basic_Lit); ok {
				said, _, _ := strconv.unquote_string(literal.tok.text)
				return said
			}
		}
	}
	if outside do return name
	file := ""
	if is_private(d) do file = fmt.tprintf("/%s", filepath.stem(d.file.fullpath))
	return fmt.aprintf("%s%s:%s", p.path, file, name)
}

@(private = "file")
is_private :: proc(d: Declared) -> bool {
	for attribute in d.decl.attributes do for elem in attribute.elems {
		said := elem.derived.(^ast.Field_Value) or_continue
		if said.field.derived.(^ast.Ident).name == "private" do return true
	}
	return false
}

@(private = "file")
begin_declaration :: proc(r: ^Runtime_Reader, p: ^Runtime_Package, d: Declared) {
	r.here, r.file = p, d.file
	clear(&r.imports)
	for i in d.file.imports {
		path, _, _ := strconv.unquote_string(i.relpath.text)
		name := i.name.text if i.name.text != "" else path[strings.last_index_any(path, "/:") + 1:]
		// `../core` from `rt/tasks`, and `core:sync` is nobody's here.
		r.imports[name] = r.packages[fmt.tprintf("rt/%s", strings.trim_prefix(path, "../"))]
	}
	r.key, _ = named_by(r, d.decl.names[0])
}

// What an expression names, of what the runtime's packages declare.
@(private = "file")
named_by :: proc(r: ^Runtime_Reader, expr: ^ast.Expr) -> (key: string, ok: bool) {
	#partial switch e in expr.derived {
	case ^ast.Ident:
		own := r.here.private[r.file]
		if of_file, found := own[e.name]; found do return of_file, true
		return r.here.names[e.name]
	case ^ast.Selector_Expr:
		of := e.expr.derived.(^ast.Ident) or_return
		p := r.imports[of.name] or_return
		if p == nil do return
		return p.names[e.field.name]
	}
	return
}

@(private = "file")
is_procedure_type :: proc(r: ^Runtime_Reader, type: ^ast.Expr) -> bool {
	if type == nil do return false
	#partial switch e in type.derived {
	case ^ast.Proc_Type:
		return true
	case ^ast.Distinct_Type:
		return is_procedure_type(r, e.type)
	}
	key, ok := named_by(r, type)
	return ok && key in r.types
}

@(private = "file")
walk_with :: proc(r: ^Runtime_Reader, node: ^ast.Node, visit: proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor) {
	v := ast.Visitor{visit, r}
	ast.walk(&v, node)
}

@(private = "file")
note_procedure_fields :: proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil do return nil
	r := (^Runtime_Reader)(v.data)
	if s, ok := node.derived.(^ast.Struct_Type); ok {
		for field in s.fields.list do if is_procedure_type(r, field.type) do for name in field.names do r.fields[name.derived.(^ast.Ident).name] = true
	}
	return v
}

@(private = "file")
read_declaration :: proc(r: ^Runtime_Reader, p: ^Runtime_Package, d: Declared) {
	begin_declaration(r, p, d)
	for name in d.decl.names {
		r.key = named_by(r, name) or_continue
		if r.key in r.elsewhere do continue
		if strings.has_prefix(r.key, "rt/") do r.m.own[r.key] = true
		else do r.m.home[r.key] = p.path
		if r.key not_in r.m.of do r.m.of[r.key] = make(map[string]bool)
		for attribute in d.decl.attributes do for elem in attribute.elems do walk_with(r, elem, note_mentioned)
		if d.decl.type != nil do walk_with(r, d.decl.type, note_mentioned)
		for value in d.decl.values do walk_with(r, value, note_mentioned)
		// What's put in a variable that only the runtime can see is found where that's done. What others can put there can be anything.
		if d.decl.is_mutable && is_procedure_type(r, d.decl.type) && !strings.has_prefix(r.key, "rt/") do r.m.kept[r.key] = true
		r.m.text[r.key] = strings.concatenate({r.m.text[r.key], words_alone(d.file.src[d.decl.pos.offset:d.decl.end.offset])})
	}
}

// Without its comments, and what's between words.
@(private = "file")
words_alone :: proc(source: string) -> string {
	b := strings.builder_make()
	t: tokenizer.Tokenizer
	tokenizer.init(&t, source, "")
	for {
		token := tokenizer.scan(&t)
		if token.kind == .EOF do break
		if token.kind != .Comment && token.text != "\n" do strings.write_string(&b, token.text)
	}
	return strings.to_string(b)
}

@(private = "file")
note_mentioned :: proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil do return nil
	r := (^Runtime_Reader)(v.data)
	into := &r.m.of[r.key]
	// A field that's being compared or set isn't taken out, so what it's in is all that's looked at. Nor is a procedure called where it's compared.
	beside :: proc(v: ^ast.Visitor, expr: ^ast.Expr) {
		r := (^Runtime_Reader)(v.data)
		field, ok := ast.unparen_expr(expr).derived.(^ast.Selector_Expr)
		key, named := named_by(r, ast.unparen_expr(expr))
		if ok && !named do ast.walk(v, field.expr)
		else if key not_in r.runs do ast.walk(v, expr)
	}
	#partial switch n in node.derived {
	case ^ast.Ident, ^ast.Selector_Expr:
		if key, ok := named_by(r, (^ast.Expr)(node)); ok {
			into[key] = true
			return nil
		}
		field := node.derived.(^ast.Selector_Expr) or_break
		if of, ok := field.expr.derived.(^ast.Ident); ok && of.name in r.imports do return nil
		// It's called, or it's taken out to be called.
		if field.field.name in r.fields do into[calls(field.field.name)] = true
		ast.walk(v, field.expr)
		return nil
	case ^ast.Implicit_Selector_Expr, ^ast.Enum_Type:
		return nil
	case ^ast.Field_Value:
		ast.walk(v, n.value)
		return nil
	case ^ast.Field:
		if n.type != nil do ast.walk(v, n.type)
		if n.default_value != nil do ast.walk(v, n.default_value)
		return nil
	case ^ast.Value_Decl:
		if n.type != nil do ast.walk(v, n.type)
		for value in n.values do ast.walk(v, value)
		return nil
	case ^ast.Binary_Expr:
		if n.op.kind != .Cmp_Eq && n.op.kind != .Not_Eq do break
		beside(v, n.left)
		beside(v, n.right)
		return nil
	case ^ast.Assign_Stmt:
		for to in n.lhs {
			beside(v, to)
			for from in n.rhs do note_put(r, to, from)
		}
		for from in n.rhs do ast.walk(v, from)
		return nil
	case ^ast.Call_Expr:
		if is_atomic_load(n) {
			for arg in n.args {
				lent := arg.derived.(^ast.Unary_Expr) or_continue
				ast.walk(v, lent.expr)
			}
			return nil
		}
		for arg, i in n.args do if lent, ok := arg.derived.(^ast.Unary_Expr); ok && lent.op.kind == .And {
			for other, j in n.args do if j != i do note_put(r, lent.expr, other)
		}
		// Anything but a name, a field or a type, for what has to be made into a procedure before it's called. What's loaded first is a variable or a field too.
		#partial switch e in ast.unparen_expr(n.expr).derived {
		case ^ast.Call_Expr: if !is_atomic_load(e) do into[CALLS_A_FIELD] = true
		case ^ast.Index_Expr, ^ast.Deref_Expr, ^ast.Ternary_If_Expr, ^ast.Or_Else_Expr, ^ast.Type_Assertion, ^ast.Type_Cast: into[CALLS_A_FIELD] = true
		}
	case ^ast.Unary_Expr:
		if n.op.kind == .And do note_put(r, n.expr, nil)
	}
	return v
}

@(private = "file")
is_atomic_load :: proc(call: ^ast.Call_Expr) -> bool {
	f, ok := call.expr.derived.(^ast.Selector_Expr)
	return ok && strings.has_prefix(f.field.name, "atomic_load")
}

@(private = "file")
calls :: proc(field: string) -> string {
	switch field {
	case "drop":  return CALLS_A_DROP
	case "trace": return "a call of a trace"
	}
	return CALLS_A_FIELD
}

// `to = from`, or a call that's handed `&to` and `from`: what's put in a variable that keeps a procedure can be called by whoever calls that. And it's noted that
// this puts something there.
@(private = "file")
note_put :: proc(r: ^Runtime_Reader, to, from: ^ast.Expr) {
	key, ok := named_by(r, ast.unparen_expr(to))
	if !ok do return
	into := &r.m.of[r.key]
	into[strings.clone(changes(key))] = true
	if from == nil do return
	put: string
	put, ok = named_by(r, ast.unparen_expr(from))
	if !ok do return
	if key not_in r.m.of do r.m.of[key] = make(map[string]bool)
	(&r.m.of[key])[put] = true
}
