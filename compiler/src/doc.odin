package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// `sloppy doc`: what's there to use, from the compiler itself, since the prelude and the libraries live inside it and someone writing a program elsewhere has no file
// to read. It only parses, so it works on code that doesn't check yet, and it shows what was written rather than what was inferred.

@(private = "file")
Doc_Kind :: enum {
	Fn,
	Type,
	Interface,
	Const,
}

@(private = "file")
Doc_Item :: struct {
	kind:   Doc_Kind,
	source: ^Doc_Source,
	owner:  string,
	name:   string,
	pos:    Pos,
	public: bool,
	test:   bool, // only for tests: declared `test`, or on a `test type`
	fn:     ^Fn_Decl,
	type:   ^Type_Decl,
	iface:  ^Interface_Decl,
	const:  ^Const_Decl,
	file:   ^Source_File, // where it's declared, when that isn't its source's file, as for the prelude's `Map` under `collections`
	// A method a type took from an interface's default: the interface as it's written where it's used, and where it's declared, which is
	// what the default's types are read in. See `taken_defaults`.
	taken_from:   string,
	taken_source: ^Doc_Source,
}

// A package, or what the compiler has in place of one.
@(private = "file")
Doc_Source :: struct {
	name:     string, // what it's imported as, or `prelude`
	file:     ^Source_File,
	imported: bool, // what's in it is written `name.thing`
	own:      bool, // this project's, where asking about something private makes sense
	std:      bool, // a standard library, imported as `std/name`
	items:    [dynamic]Doc_Item,
}

// A source only inside the compiler has a name for a path; `--machine` gives it as where the file was written out to read.
@(private = "file")
add_source :: proc(sources: ^[dynamic]^Doc_Source, name: string, imported: bool, paths, texts: []string) {
	file := join_files(paths[0], paths, texts)
	file.internal = true // the prelude's or a standard library's, whose `$x` are their own: see `tokenize`
	append(sources, collect_items(&Doc_Source{name = name, file = file, imported = imported, std = imported}))
}

// What a library imports under a name of its own, as `import std/json as jsonText`, by that name. A signature names the package by its own name,
// which is what a program imports it by.
@(private = "file")
import_aliases: map[string]string

// What each package imports by name, as `import std/json { Value }`, with the package each name is from, and the packages it imports with `.*`. A signature
// names another package's type with that package, as `yaml.parse(...): Result<json.Value, ...>`, so it says where the type is.
@(private = "file")
bare_imports: map[^Doc_Source]map[string]string
@(private = "file")
star_imports: map[^Doc_Source][dynamic]string
@(private = "file")
source_named: map[string]^Doc_Source
// What each package imports, by the name it's written with: a package by its last word or its `as`, and a type by its own name, as
// `import std/http { Answer }` does, each with the path it's imported from. See `said_interface`.
@(private = "file")
Doc_Imports :: struct {
	packages, names: map[string]string,
}
@(private = "file")
doc_imports: map[^Doc_Source]Doc_Imports
// While a signature is made: what a type parameter of an interface stands for, written, where a method leaves out what its interface says.
@(private = "file")
doc_said_as: map[string]string
// And the package of that interface, when it's another's, which a name it declares is written with: `http.Status`.
@(private = "file")
doc_qualified_by: string

// The package of what a signature is being made for, which a bare name in it is looked up from.
@(private = "file")
shown_source: ^Doc_Source

// Parse errors are left for `check` to report.
@(private = "file")
collect_items :: proc(start: ^Doc_Source) -> ^Doc_Source {
	source := new_clone(start^)
	ast := parse_file(source.file)
	if !source.own do for d in ast.imports do if d.alias != "" && !is_made_name(d.alias) do import_aliases[d.alias] = d.path[strings.last_index_byte(d.path, '/') + 1:]
	if lib := find_library(source.name); lib != nil && len(lib.with) > 0 do keep_last_of_each(source.file, ast)
	names := make(map[string]string)
	stars := make([dynamic]string)
	for d in ast.imports {
		pkg := d.path[strings.last_index_byte(d.path, '/') + 1:]
		for n in d.names do names[n.name] = pkg
		if d.star do append(&stars, pkg)
	}
	bare_imports[source] = names
	star_imports[source] = stars
	imported := Doc_Imports{make(map[string]string), make(map[string]string)}
	for d in ast.imports {
		imported.packages[d.alias != "" ? d.alias : d.path[strings.last_index_byte(d.path, '/') + 1:]] = d.path
		for n in d.names do imported.names[n.name] = d.path
	}
	doc_imports[source] = imported
	if source.name not_in source_named do source_named[source.name] = source
	add :: proc(source: ^Doc_Source, item: Doc_Item) {
		if hidden_name(source, item.name) || hidden_name(source, item.owner) do return
		// Nor is a function that takes or returns something only the compiler can name, as a type's own `marshal` does: nobody can call it.
		if item.kind == .Fn {
			if type_is_internal(item.fn.ret) do return
			for a in item.fn.args do if type_is_internal(a.type) do return
		}
		item := item
		item.source = source
		append(&source.items, item)
	}
	everything_shows := source.name == "prelude"
	for d in ast.types {
		// `type fs.Info` is under `fs`, as its functions are.
		owner, name := "", d.name
		if dot := strings.index_byte(d.name, '.'); dot >= 0 do owner, name = d.name[:dot], d.name[dot + 1:]
		add(source, Doc_Item{kind = .Type, owner = owner, name = name, pos = d.pos, public = d.is_pub || everything_shows, test = d.is_test, type = d})
	}
	for d in ast.interfaces do add(source, Doc_Item{kind = .Interface, name = d.name, pos = d.pos, public = d.is_pub || everything_shows, iface = d})
	for d in ast.consts do add(source, Doc_Item{kind = .Const, owner = d.owner, name = d.name, pos = d.pos, public = d.is_pub || everything_shows, test = d.is_test, const = d})
	for d in ast.fns {
		if d.default_of != nil do continue // an interface's default, which is shown in the interface and on each type that took it
		add(source, Doc_Item{kind = .Fn, owner = d.owner, name = d.name, pos = d.pos, public = d.is_pub || everything_shows, test = d.is_test || owner_is_test(ast, d.owner), fn = d})
	}
	return source
}

@(private = "file")
owner_is_test :: proc(ast: ^File_AST, owner: string) -> bool {
	for d in ast.types do if d.name == owner do return d.is_test
	return false
}

// Everything `import` could name from here, and what needs no import.
@(private = "file")
doc_sources :: proc() -> []^Doc_Source {
	// What the last call found, which a test that asks twice in one process may have freed.
	import_aliases, bare_imports, star_imports, source_named, doc_imports = nil, nil, nil, nil, nil
	sources := make([dynamic]^Doc_Source)
	add_source(&sources, "prelude", false, {"prelude.slop"}, {PRELUDE})
	for lib in LIBRARIES {
		// Its declarations are the SQL preludes'.
		if lib.name == "sql" {
			add_source(&sources, "sql", true, {"prelude_sql.slop", "prelude_engine.slop", "prelude_pg.slop", "prelude_sqlite.slop"}, {PRELUDE_SQL, PRELUDE_ENGINE, PRELUDE_PG, PRELUDE_SQLITE})
			continue
		}
		// Documented as part of the library it's shown as, below, and nowhere else.
		if !importable(lib) do continue
		// A library with SQL declares the same things for each engine, so one engine will do.
		if lib.sqlite != "" {
			add_source(&sources, lib.name, true, {fmt.aprintf("%s.slop", lib.name), fmt.aprintf("%s_sqlite.slop", lib.name)}, {lib.slop, lib.sqlite})
		} else if lib.postgres != "" {
			add_source(&sources, lib.name, true, {fmt.aprintf("%s.slop", lib.name), fmt.aprintf("%s_postgres.slop", lib.name)}, {lib.slop, lib.postgres})
		} else {
			paths := make([dynamic]string)
			texts := make([dynamic]string)
			append(&paths, fmt.aprintf("%s.slop", lib.name))
			append(&texts, lib.slop)
			if lib.beside_postgres != "" {
				append(&paths, fmt.aprintf("%s_postgres.slop", lib.name))
				append(&texts, lib.beside_postgres)
			}
			for each in lib.with {
				append(&paths, fmt.aprintf("%s_%s.slop", lib.name, each.library))
				append(&texts, each.slop)
			}
			// Last, so its declarations are what's kept over the aliases that give them here.
			for shown in LIBRARIES {
				if shown.shown_as != lib.name do continue
				append(&paths, fmt.aprintf("%s.slop", shown.name))
				append(&texts, shown.slop)
			}
			add_source(&sources, lib.name, true, paths[:], texts[:])
		}
	}
	// What the prelude declares that only a library's import names, as `Map` and `fs`, is shown under that library. See `IMPORTED_NAMES`.
	prelude := sources[0]
	kept := make([dynamic]Doc_Item)
	first := make(map[^Doc_Source]int, context.temp_allocator) // how many of a library's own types the prelude declares have gone at its start
	for item in prelude.items {
		library := prelude_library(item.owner != "" ? item.owner : item.name)
		if item.owner == "" && slice.contains(PRIVATE_NAMES, item.name) do continue
		if library == "" {
			append(&kept, item)
			continue
		}
		item := item
		item.source, item.file = source_named[library], prelude.file
		// `json.Value` and `json.Numeral` come first, where `lib/json.slop` had them.
		if item.owner == "" && slice.contains(QUALIFIED_NAMES, item.name) {
			inject_at(&item.source.items, first[item.source], item)
			first[item.source] += 1
			continue
		}
		append(&item.source.items, item)
	}
	prelude.items = kept

	root := find_project_root(".")
	project := load_project(root)
	dirs: []string
	if root != "" {
		dirs = package_dirs_under(shown_path(project.source))
	} else {
		dirs = {"."}
	}
	for dir in dirs {
		paths := slop_files_in(dir)
		if len(paths) == 0 do continue
		name := dir
		if root != "" && dir == shown_path(project.source) {
			name = filepath.base(root)
		} else if dir == "." {
			whole, _ := absolute_path(dir, context.allocator)
			name = filepath.base(whole)
		} else if root != "" {
			whole, _ := absolute_path(dir, context.allocator)
			name, _ = filepath.rel(project.source, whole, context.allocator)
		}
		append(&sources, collect_items(&Doc_Source{name = name, file = load_files(dir, paths), imported = true, own = true}))
	}
	// Then what its dependencies export, imported under the names this project gives them.
	if project != nil {
		names := make([dynamic]string, context.temp_allocator)
		for name in project.deps do append(&names, name)
		slice.sort(names[:])
		for local in names {
			dep := project.deps[local]
			if dep == nil do continue
			for export in dep.exports {
				dir, _ := filepath.join({dep.source, export}, context.allocator)
				paths := slop_files_in(dir)
				if len(paths) == 0 do continue
				name := export == "." ? local : fmt.aprintf("%s/%s", local, export)
				append(&sources, collect_items(&Doc_Source{name = name, file = load_files(shown_path(dir), paths), imported = true}))
			}
		}
	}
	doc_all_sources = sources[:]
	return sources[:]
}

// What `doc_sources` last gave, for what a comment is looked up in: see `fulfilled_comment`.
@(private = "file")
doc_all_sources: []^Doc_Source

// Whether a name is the standard library's or the compiler's own, which no program can write: a standard library's `$x`, and the
// prelude's C functions. A program's or a user package's `__x` is its own, and listed as anything else of theirs is.
@(private = "file")
hidden_name :: proc(source: ^Doc_Source, name: string) -> bool {
	return is_made_name(name) || source.file.internal && strings.has_prefix(name, "sl_")
}

// Whether a type names something of the standard library's or the compiler's own, which can't be written in a program. A tuple is `$Tuple`
// only underneath.
@(private = "file")
type_is_internal :: proc(t: ^Type_Expr) -> bool {
	if t == nil do return false
	switch v in t.v {
	case Type_Name:
		last := v.parts[len(v.parts) - 1]
		if strings.has_prefix(last, "$") && !strings.has_prefix(last, "$Tuple") do return true
		for a in v.args do if type_is_internal(a) do return true
	case Type_Optional:
		return type_is_internal(v.inner)
	case Type_Union:
		for m in v.members do if type_is_internal(m) do return true
	case Type_Fn:
		for p in v.params do if type_is_internal(p) do return true
		return type_is_internal(v.ret)
	}
	return false
}

// A field that isn't listed: one named for the compiler, or holding a type only the compiler can name.
@(private = "file")
field_is_internal :: proc(f: Field_Decl) -> bool {
	return is_made_name(f.name) || type_is_internal(f.type)
}

@(private = "file")
type_text :: proc(t: ^Type_Expr) -> string {
	if t == nil do return "_"
	switch v in t.v {
	case Type_Name:
		if len(v.parts) == 1 && len(v.args) == 0 {
			if said, ok := doc_said_as[v.parts[0]]; ok do return said
		}
		name := strings.join(v.parts, ".", context.temp_allocator)
		if len(v.parts) == 1 {
			if pkg := imported_from_package(v.parts[0]); pkg != "" do name = fmt.tprintf("%s.%s", pkg, name)
			else if doc_qualified_by != "" && declares_type(shown_source, v.parts[0]) do name = fmt.tprintf("%s.%s", doc_qualified_by, name)
		}
		if len(v.parts) > 1 {
			if real, aliased := import_aliases[v.parts[0]]; aliased do name = strings.join({real, name[len(v.parts[0]) + 1:]}, ".", context.temp_allocator)
		}
		// `httpstatus.Status` is `http.Status`, as a message says too.
		if len(v.parts) > 1 {
			if lib := find_library(v.parts[0]); lib != nil && lib.shown_as != "" do name = strings.join({lib.shown_as, name[len(v.parts[0]) + 1:]}, ".", context.temp_allocator)
		}
		if strings.has_prefix(name, "$Tuple") || strings.has_prefix(name, "Tuple") {
			if len(v.args) > 0 do return fmt.tprintf("(%s)", types_text(v.args))
		}
		if len(v.args) == 0 do return name
		return fmt.tprintf("%s<%s>", name, types_text(v.args))
	case Type_Optional:
		if _, nested := v.inner.v.(Type_Optional); nested do return fmt.tprintf("Option<%s>", type_text(v.inner))
		return fmt.tprintf("%s?", type_text(v.inner))
	case Type_Union:
		parts := make([dynamic]string, context.temp_allocator)
		for m in v.members do append(&parts, type_text(m))
		return strings.join(parts[:], " | ", context.temp_allocator)
	case Type_Fn:
		ret := v.ret != nil ? fmt.tprintf(": %s", type_text(v.ret)) : ""
		return fmt.tprintf("%sfn(%s)%s", v.mutable ? "mutable " : "", types_text(v.params), ret)
	}
	return "_"
}

// The package a bare type name in the shown package's signatures is from, if it's another's: `json` for a `Value` that `yaml` imports from it.
// A name the package declares itself, or a type parameter, is its own.
@(private = "file")
imported_from_package :: proc(name: string) -> string {
	source := shown_source
	if source == nil do return ""
	for item in source.items do if item.owner == "" && item.name == name && (item.kind == .Type || item.kind == .Interface) do return ""
	pkg, named := bare_imports[source][name]
	if !named {
		for star in star_imports[source] {
			other := source_named[star] or_continue
			for item in other.items {
				if item.owner == "" && item.name == name && item.public && (item.kind == .Type || item.kind == .Interface) {
					pkg, named = star, true
					break
				}
			}
			if named do break
		}
	}
	if !named || pkg == "sql" || prelude_library(name) == pkg && !slice.contains(QUALIFIED_NAMES, name) do return ""
	if lib := find_library(pkg); lib != nil && lib.shown_as != "" do return lib.shown_as
	return pkg
}

// The interfaces a type says it is, as `: log.Sink`, which is what makes it one. Its form on the wire, `Marshal`, is said in its comment,
// and an interface its package keeps to itself isn't shown.
@(private = "file")
says_it_is_text :: proc(item: Doc_Item, d: ^Type_Decl) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	outer: for te in d.conforms {
		named, is_name := te.v.(Type_Name)
		if !is_name || len(named.parts) == 0 || named.parts[len(named.parts) - 1] == "Marshal" do continue
		if len(named.parts) == 1 {
			for other in item.source.items do if other.kind == .Interface && other.owner == "" && other.name == named.parts[0] && !other.public do continue outer
		}
		append(&parts, type_text(te))
	}
	if len(parts) == 0 do return ""
	return fmt.tprintf(": %s", strings.join(parts[:], ", ", context.temp_allocator))
}

@(private = "file")
types_text :: proc(types: []^Type_Expr) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for t in types do append(&parts, type_text(t))
	return strings.join(parts[:], ", ", context.temp_allocator)
}

@(private = "file")
type_params_text :: proc(params: []Type_Param_Decl) -> string {
	if len(params) == 0 do return ""
	parts := make([dynamic]string, context.temp_allocator)
	for p in params {
		said := p.name
		for b, i in p.bounds do said = fmt.tprintf("%s%s%s", said, i == 0 ? ": " : " + ", type_text(b))
		append(&parts, p.default != nil ? fmt.tprintf("%s = %s", said, type_text(p.default)) : said)
	}
	return fmt.tprintf("<%s>", strings.join(parts[:], ", ", context.temp_allocator))
}

// Types the compiler has with no declaration anywhere, so `doc`'s text for each is kept here. One that gets methods in the prelude but isn't
// here has no description, which a test catches.
@(private = "file")
Built_In :: struct {
	name:    string,
	comment: string,
}

@(private = "file")
BUILT_INS := []Built_In {
	{"string", "Text, which is always valid UTF-8 and never changes. `.length` and every position in it count bytes, and `.chars()` gets its characters."},
	{"int", "A whole number of 64 bits, from -9223372036854775808 to 9223372036854775807. Arithmetic that goes past either end panics, as it does for every whole number."},
	{"float", "A number with a fraction, of 64 bits, as IEEE 754 has it, so dividing by zero is an infinity or NaN and not a panic."},
	{"bool", "`true` or `false`."},
	{"Char", "One Unicode character, written `'a'`, which is from 1 to 4 bytes of a `string`."},
	{"Decimal", "An exact number, for money and quantities, with as many digits after the point as it was given. A number written where one goes is one, so `let price: Decimal = 12.50` has 2 places, and `Decimal(n)` makes one of an `int`. `+`, `-`, `*` and `%` are exact, and `+`, `-` and `*` take an `int` on either side. `/` is only by a number written out of 2s and 5s, as `/ 4`; anything else is `divide`, which says where to stop. `==` and order go by value, so `2.0 == 2.00`, and `\"${d}\"` keeps the places. `d.scale` is how many places it has, and `d.sign` is -1, 0 or 1. Up to 34 digits it takes 16 bytes, and past that it shares one counted copy, up to PostgreSQL's 131072 digits before the point and 16383 after. Past those it panics. On the wire it's text, as `\"12.50\"`, and a number is read from its text too; `json.format(decimalForm: .Number)` writes numbers. It's `decimal`'s: `import std/decimal { Decimal }`, or `decimal.Decimal`."},
	{"i8", "A whole number of 8 bits, from -128 to 127."},
	{"i16", "A whole number of 16 bits, from -32768 to 32767."},
	{"i32", "A whole number of 32 bits, from -2147483648 to 2147483647."},
	{"i64", "A whole number of 64 bits, as `int` is, and a type of its own, so `int(x)` is what makes one an `int`."},
	{"u8", "A whole number of 8 bits with no sign, from 0 to 255: a byte."},
	{"u16", "A whole number of 16 bits with no sign, from 0 to 65535."},
	{"u32", "A whole number of 32 bits with no sign, from 0 to 4294967295."},
	{"u64", "A whole number of 64 bits with no sign, from 0 to 18446744073709551615, which is more than an `int` can hold."},
	{"f32", "A number with a fraction, of 32 bits, for a format or a C function that has one. `float` is what most things take."},
}

@(private = "file")
built_in_comment :: proc(name: string) -> string {
	for each in BUILT_INS do if each.name == name do return each.comment
	return ""
}

// A type with no fields and functions that take no `self`: a name to group them under, which is how the prelude makes `fs` and `env`.
@(private = "file")
is_namespace :: proc(item: Doc_Item) -> bool {
	if item.kind != .Type || item.type.kind != .Record || len(item.type.fields) > 0 || item.type.is_opaque || item.type.rule_text != "" do return false
	found := false
	for other in item.source.items {
		if other.owner != item.name || other.kind != .Fn do continue
		if other.fn.has_self do return false
		found = true
	}
	return found
}

// Its name in its package, which its members are under: `Instant`, or `fs.Info` for a type under `fs`.
@(private = "file")
declared_name :: proc(item: Doc_Item) -> string {
	return item.owner != "" ? fmt.tprintf("%s.%s", item.owner, item.name) : item.name
}

// Its name as written where it's used: `time.Instant`, `string.slice`, `http.text`.
@(private = "file")
item_name :: proc(item: Doc_Item) -> string {
	path := item.owner != "" ? fmt.tprintf("%s.%s", item.owner, item.name) : item.name
	// `fs.readText`, as `import std/fs` gives the namespace by the library's name.
	if is_namespace_library(item.source.name) do return path
	// A package is called by the last part of its path, as `admin.reads` for `std/queue/admin`.
	return item.source.imported ? fmt.tprintf("%s.%s", last_segment(item.source.name), path) : path
}

@(private = "file")
fields_list_text :: proc(fields: []Field_Decl, opaque: bool, text: string) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for f in fields {
		if (opaque && !f.is_pub) || field_is_internal(f) do continue
		default := f.default != nil ? fmt.tprintf(" = %s", text[f.default.pos.offset:f.default.end]) : ""
		append(&parts, fmt.tprintf("%s%s: %s%s", f.is_var ? "var " : "", f.name, type_text(f.type), default))
	}
	return strings.join(parts[:], ", ", context.temp_allocator)
}

// `view Box<T> { value, name = label }`, from its word to the brace that closes its list, on one line and without comments.
@(private = "file")
derived_text :: proc(text: string, from: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	depth := 0
	in_string := false
	for i := from; i < len(text); i += 1 {
		ch := text[i]
		if !in_string && ch == '/' && i + 1 < len(text) && text[i + 1] == '/' {
			for i < len(text) && text[i] != '\n' do i += 1
			strings.write_byte(&b, ' ')
			continue
		}
		strings.write_byte(&b, ch)
		switch {
		case ch == '"':
			in_string = !in_string
		case in_string:
		case ch == '{':
			depth += 1
		case ch == '}':
			depth -= 1
			if depth == 0 do return strings.join(strings.fields(strings.to_string(b), context.temp_allocator), " ", context.temp_allocator)
		}
	}
	return "..."
}

@(private = "file")
item_signature :: proc(item: Doc_Item) -> string {
	was := shown_source
	shown_source = item.taken_source != nil ? item.taken_source : item.source
	defer shown_source = was
	if item.test {
		plain := item
		plain.test = false
		return fmt.tprintf("test %s", item_signature(plain))
	}
	text := item_file(item).text
	switch item.kind {
	case .Fn:
		d := item.fn
		parts := make([dynamic]string, context.temp_allocator)
		if d.has_self do append(&parts, "self")
		// What a method leaves out, its interface says: shown as it's said there, of what its type gives the interface.
		said, iface, as := fulfilled(item)
		for a, i in d.args {
			if a.type == nil && said != nil && i < len(said.args) && said.args[i].type != nil {
				append(&parts, fmt.tprintf("%s: %s", a.name, interface_text(said.args[i].type, iface, as)))
				continue
			}
			append(&parts, arg_text(a, text))
		}
		ret := d.ret != nil ? fmt.tprintf(": %s", type_text(d.ret)) : ""
		if d.ret == nil && said != nil && said.ret != nil do ret = fmt.tprintf(": %s", interface_text(said.ret, iface, as))
		word := d.is_component ? "component" : "fn"
		return fmt.tprintf("%s %s%s(%s)%s", word, item_name(item), type_params_text(d.params), strings.join(parts[:], ", ", context.temp_allocator), ret)
	case .Type:
		d := item.type
		word := "type"
		if d.is_opaque do word = "opaque type"
		if d.is_mutable do word = "mutable type"
		head := fmt.tprintf("%s %s%s", word, item_name(item), type_params_text(d.params))
		rule := d.rule_text != "" ? fmt.tprintf(" where %s", d.rule_text) : ""
		said := says_it_is_text(item, d)
		switch d.kind {
		case .Record:
			// A type with no fields and functions on it only groups them, as `fs` does, and is shown as its name alone.
			if is_namespace(item) do return item_name(item)
			// A view or a change is shown as it's written, as its fields are only worked out when it's checked.
			if d.derived != nil do return fmt.tprintf("%s = %s", head, derived_text(text, d.derived.word.offset))
			fields := fields_list_text(d.fields, d.is_opaque, text)
			// A struct of C's that keeps what it doesn't name says so, as its declaration does.
			if d.c_struct != nil && d.c_struct.rest do return fmt.tprintf("%s = {{ %s%s.. }}", head, fields, fields != "" ? ", " : "")
			if len(d.fields) == 0 do return fmt.tprintf("%s%s = {{}}%s", head, said, rule)
			// One whose fields are all hidden shows only its name, as an opaque one does.
			if fields == "" do return fmt.tprintf("%s%s", head, said)
			return fmt.tprintf("%s%s = {{ %s }}%s", head, said, fields, rule)
		case .Union:
			parts := make([dynamic]string, context.temp_allocator)
			head := head
			// `type http.Status(code: int, title: string) = | NotFound(404, "Not Found")`, with what each has.
			if len(d.values) > 0 {
				header := make([dynamic]string, context.temp_allocator)
				for f in d.values do append(&header, fmt.tprintf("%s: %s", f.name, type_text(f.type)))
				head = fmt.tprintf("%s(%s)", head, strings.join(header[:], ", ", context.temp_allocator))
			}
			for v in d.variants {
				switch {
				case len(v.values) > 0:
					written := make([dynamic]string, context.temp_allocator)
					for value in v.values do append(&written, text[value.pos.offset:value.end])
					append(&parts, fmt.tprintf("%s(%s)", v.name, strings.join(written[:], ", ", context.temp_allocator)))
				case len(v.payload) > 0:
					append(&parts, fmt.tprintf("%s(%s)", v.name, types_text(v.payload)))
				case len(v.fields) > 0:
					append(&parts, fmt.tprintf("%s {{ %s }}", v.name, fields_list_text(v.fields, false, text)))
				case:
					append(&parts, v.name)
				}
			}
			return fmt.tprintf("%s%s = | %s", head, said, strings.join(parts[:], " | ", context.temp_allocator))
		case .Alias:
			return fmt.tprintf("alias %s%s = %s", item_name(item), type_params_text(d.params), type_text(d.target))
		case .Distinct:
			// An opaque one shows what it holds only where it marks it `pub`, as an opaque record shows only its `pub` fields.
			if d.is_opaque && !d.held_pub do return fmt.tprintf("%s%s%s", head, said, rule)
			named := d.held_name != "" ? fmt.tprintf("%s: ", d.held_name) : ""
			return fmt.tprintf("%s(%s%s)%s%s", head, named, type_text(d.target), said, rule)
		case .Foreign:
			// What C function closes one is the library's business.
			return head
		}
		return head
	case .Interface:
		d := item.iface
		parts := make([dynamic]string, context.temp_allocator)
		for m in d.methods {
			if is_made_name(m.name) do continue
			inner := Doc_Item{kind = .Fn, source = item.source, name = m.name, fn = m}
			append(&parts, fmt.tprintf("%s%s", strings.trim_prefix(item_signature(inner), item.source.imported ? fmt.tprintf("fn %s.", last_segment(item.source.name)) : "fn "), default_text(m, text)))
		}
		word := d.is_mutable ? "mutable interface" : "interface"
		listed := ""
		if len(d.asks) > 0 do listed = fmt.tprintf(": %s", types_text(d.asks))
		if len(d.listed) > 0 do listed = fmt.tprintf("%s for %s", listed, types_text(d.listed))
		if len(parts) == 0 do return fmt.tprintf("%s %s%s%s", word, item_name(item), type_params_text(d.params), listed)
		return fmt.tprintf("%s %s%s%s {{ %s }}", word, item_name(item), type_params_text(d.params), listed, strings.join(parts[:], "; ", context.temp_allocator))
	case .Const:
		d := item.const
		value := d.value != nil && d.value.end <= len(text) && d.value.pos.offset <= d.value.end ? text[d.value.pos.offset:d.value.end] : "..."
		if strings.contains_rune(value, '\n') do value = "..."
		written := d.type != nil ? fmt.tprintf(": %s", type_text(d.type)) : ""
		// How a value of the package's own opaque type is made is the package's business, as its fields are.
		if d.type != nil {
			if named, ok := d.type.v.(Type_Name); ok && len(named.parts) == 1 {
				for other in item.source.items {
					if other.kind == .Type && other.name == named.parts[0] && other.type.is_opaque do return fmt.tprintf("let %s%s", item_name(item), written)
				}
			}
		}
		return fmt.tprintf("let %s%s = %s", item_name(item), written, value)
	}
	return item.name
}

// An interface method's default, after its signature: the body when it's one short line, as ` { return [] }`, and ` { ... }` for one that's more.
@(private = "file")
default_text :: proc(m: ^Fn_Decl, text: string) -> string {
	if m.default == nil || m.default.body == nil do return ""
	body := m.default.body
	if body.pos.offset < 0 || body.end > len(text) || body.end <= body.pos.offset do return " { ... }"
	written := text[body.pos.offset:body.end]
	if len(written) > 60 || strings.contains_rune(written, '\n') || names_made(written) do return " { ... }"
	return fmt.tprintf(" %s", unaliased(written))
}

// The methods a type took from the defaults of the interfaces it says: each one an interface gives a body for that the type doesn't write. They're
// read from the declarations, as everything here is, so an interface is found by the name the type gives it: its own package's, the prelude's,
// or `package.Name`. A type of one value isn't shown any, as what it holds may have the method, which comes first. Nor is a method two of
// its interfaces have, which the type has to write.
@(private = "file")
taken_defaults :: proc(item: Doc_Item, sources: []^Doc_Source, written: []Doc_Item) -> []Doc_Item {
	if item.kind != .Type || item.type == nil || item.type.kind == .Distinct || item.type.kind == .Alias || len(item.type.conforms) == 0 do return nil
	said := make([dynamic]Doc_Item, context.temp_allocator)
	for te in item.type.conforms {
		named, is_name := te.v.(Type_Name)
		if !is_name || len(named.parts) == 0 || len(named.parts) > 2 do continue
		found: ^Doc_Item
		for source in sources {
			if len(named.parts) == 1 && source != item.source && source.name != "prelude" do continue
			if len(named.parts) == 2 {
				// `admin.Sink` is the package its file imports as `admin`, as `std/queue/admin`.
				if path, imported := doc_imports[item.source].packages[named.parts[0]]; imported {
					if source.name != strings.trim_prefix(path, STD) || source.std != strings.has_prefix(path, STD) do continue
				} else if source.name != named.parts[0] {
					continue
				}
			}
			for &other in source.items {
				if other.kind != .Interface || other.owner != "" || other.name != named.parts[len(named.parts) - 1] do continue
				// The type's own package first, and one of the project's before a standard library of the same name.
				if found == nil || source == item.source || found.source.std && !source.std do found = &other
			}
		}
		if found != nil do append(&said, found^)
	}
	taken := make([dynamic]Doc_Item, context.temp_allocator)
	for iface in said {
		next: for m in iface.iface.methods {
			if m.default == nil || is_made_name(m.name) do continue
			for member in written do if member.kind == .Fn && member.name == m.name do continue next
			for other in said do if other.iface != iface.iface {
				for theirs in other.iface.methods do if theirs.name == m.name do continue next
			}
			append(&taken, Doc_Item{kind = .Fn, source = item.source, owner = declared_name(item), name = m.name, pos = m.default.pos, public = item.public && iface.public, test = item.test, fn = m.default, file = item_file(iface), taken_from = item_name(iface), taken_source = iface.source})
		}
	}
	return taken[:]
}

// Whether a default names something of the standard library's own, which a reader couldn't write: read as the package it's in reads it.
@(private = "file")
names_made :: proc(text: string) -> bool {
	scratch := Source_File{internal = shown_source != nil && shown_source.file.internal}
	for t in tokenize(&scratch, text) do if t.kind == .Ident && is_made_name(t.text) do return true
	return false
}

// A parameter as a signature writes it: `checks: List<Check> = []`.
@(private = "file")
arg_text :: proc(a: Param_Decl, text: string) -> string {
	part := a.type != nil ? fmt.tprintf("%s%s: %s", a.comptime ? "comptime " : "", a.name, type_text(a.type)) : a.name
	if a.default != nil && a.default.end <= len(text) && a.default.pos.offset <= a.default.end {
		default := text[a.default.pos.offset:a.default.end]
		part = fmt.tprintf("%s = %s", part, names_made(default) ? "..." : unaliased(default))
	}
	return part
}

// Code as written in a library, with each package it imports under a name of its own named by its real one: `format.PathForm.Accessor`.
@(private = "file")
unaliased :: proc(code: string) -> string {
	out := code
	for alias, real in import_aliases {
		b := strings.builder_make(context.temp_allocator)
		rest := out
		for {
			at := strings.index(rest, strings.concatenate({alias, "."}, context.temp_allocator))
			if at < 0 do break
			// Only where a name starts, so `myjsonText.x` stays as it is.
			starts := at == 0 || !(rest[at - 1] == '_' || rest[at - 1] == '.' || ('a' <= rest[at - 1] && rest[at - 1] <= 'z') || ('A' <= rest[at - 1] && rest[at - 1] <= 'Z') || ('0' <= rest[at - 1] && rest[at - 1] <= '9'))
			strings.write_string(&b, rest[:at])
			strings.write_string(&b, starts ? real : alias)
			rest = rest[at + len(alias):]
		}
		strings.write_string(&b, rest)
		out = strings.to_string(b)
	}
	return out
}

// A parameter's or field's own comment: above its line, or after it on that line, when the line is its own. On the line of what it's in, or
// on a line shared with another, the comment belongs to that instead.
@(private = "file")
part_comment :: proc(text: string, at: Pos, owner_line: int, lines: []int) -> string {
	if int(at.line) == owner_line do return ""
	sharing := 0
	for line in lines do if line == int(at.line) do sharing += 1
	if sharing > 1 do return ""
	return doc_comment_at(text, at.offset)
}

// Each commented parameter of a function or field of a type: its name, how it's written, where it is and its comment.
Doc_Part :: struct {
	kind:      string, // `param` or `field`
	name:      string,
	signature: string,
	pos:       Pos,
	comment:   string,
}

@(private = "file")
item_parts :: proc(item: Doc_Item) -> []Doc_Part {
	was := shown_source
	shown_source = item.source
	defer shown_source = was
	parts := make([dynamic]Doc_Part, context.temp_allocator)
	text := item_file(item).text
	#partial switch item.kind {
	case .Fn:
		lines := make([dynamic]int, context.temp_allocator)
		for a in item.fn.args do append(&lines, int(a.pos.line))
		for a in item.fn.args {
			if comment := part_comment(text, a.pos, int(item.pos.line), lines[:]); comment != "" {
				append(&parts, Doc_Part{"param", a.name, arg_text(a, text), a.pos, comment})
			}
		}
	case .Type:
		d := item.type
		if d.kind != .Record do break
		lines := make([dynamic]int, context.temp_allocator)
		for f in d.fields do append(&lines, int(f.pos.line))
		for f in d.fields {
			if (d.is_opaque && !f.is_pub) || field_is_internal(f) do continue
			if comment := part_comment(text, f.pos, int(item.pos.line), lines[:]); comment != "" {
				append(&parts, Doc_Part{"field", f.name, fmt.tprintf("%s%s: %s", f.is_var ? "var " : "", f.name, type_text(f.type)), f.pos, comment})
			}
		}
	}
	return parts[:]
}

// The `//` lines right above a line, or else the comment after code on it, skipping section headings, one line each as written.
comment_at :: proc(text: string, offset: int) -> string {
	if offset > len(text) do return ""
	start := offset
	for start > 0 && text[start - 1] != '\n' do start -= 1
	lines := make([dynamic]string, context.temp_allocator)
	at := start
	for at > 0 {
		before := at - 1
		from := before
		for from > 0 && text[from - 1] != '\n' do from -= 1
		line := strings.trim_space(text[from:before])
		if !strings.has_prefix(line, "//") || strings.has_prefix(line, "// ---") do break
		inject_at(&lines, 0, strings.trim_space(line[2:]))
		at = from
	}
	if len(lines) > 0 do return strings.join(lines[:], "\n", context.temp_allocator)
	end := offset
	for end < len(text) && text[end] != '\n' do end += 1
	// After the code, and not inside a string.
	quotes := 0
	for i := offset; i + 1 < end; i += 1 {
		if text[i] == '"' do quotes += 1
		if text[i] == '/' && text[i + 1] == '/' && quotes % 2 == 0 do return strings.trim_space(text[i + 2:end])
	}
	return ""
}

// A comment as `doc` shows it. Source wraps a line wherever it got long, which means nothing, so a paragraph's lines are joined, and every
// line break left is meant:
// - an empty line between paragraphs,
// - a line starting with spaces, which is a sample and keeps them,
// - the lines of a ``` fence, which are a sample too,
// - a line starting with `- `, which is a list item.
// Each `line` is what followed the `//` and one space.
@(private = "file")
paragraphs :: proc(lines: []string) -> string {
	Last :: enum {
		Nothing,
		Prose,
		Item,
		Sample,
	}
	b := strings.builder_make(context.temp_allocator)
	last := Last.Nothing
	gap := false
	started := false
	fenced := false
	for written in lines {
		line := written
		trimmed := strings.trim_space(line)
		// A fence's lines are a sample, shown as an indented one is, without the fence.
		if strings.has_prefix(trimmed, "```") {
			fenced = !fenced
			gap = started
			last = .Nothing
			continue
		}
		if fenced && trimmed != "" do line = fmt.tprintf("  %s", line)
		if trimmed == "" {
			gap = started
			last = .Nothing
			continue
		}
		indented := line[0] == ' ' || line[0] == '\t'
		kind := Last.Prose
		if strings.has_prefix(trimmed, "- ") && !indented {
			kind = .Item
		} else if indented {
			kind = last == .Item ? .Item : .Sample
		}
		continues := !gap && ((kind == .Prose && last == .Prose) || (kind == .Item && indented))
		if continues {
			strings.write_byte(&b, ' ')
			strings.write_string(&b, trimmed)
		} else {
			if started do strings.write_string(&b, gap ? "\n\n" : "\n")
			strings.write_string(&b, kind == .Sample ? strings.trim_right_space(line) : trimmed)
		}
		started = true
		gap = false
		last = kind
	}
	return strings.to_string(b)
}

// `comment_at`, as paragraphs. What an editor shows and a type's description on the wire still use `comment_at`, line for line.
@(private = "file")
doc_comment_at :: proc(text: string, offset: int) -> string {
	if offset > len(text) do return ""
	start := offset
	for start > 0 && text[start - 1] != '\n' do start -= 1
	lines := make([dynamic]string, context.temp_allocator)
	at := start
	for at > 0 {
		before := at - 1
		from := before
		for from > 0 && text[from - 1] != '\n' do from -= 1
		line := strings.trim_space(text[from:before])
		if !strings.has_prefix(line, "//") || strings.has_prefix(line, "// ---") do break
		inject_at(&lines, 0, strings.trim_prefix(line[2:], " "))
		at = from
	}
	if len(lines) > 0 do return paragraphs(lines[:])
	return comment_at(text, offset)
}

@(private = "file")
item_comment :: proc(item: Doc_Item) -> string {
	comment := doc_comment_at(item_file(item).text, item.pos.offset)
	if comment == "" && item.taken_from == "" do comment = fulfilled_comment(item)
	// What a type didn't write says where it came from first, as that's where to read what it does.
	if item.taken_from != "" do return fmt.tprintf("From `%s`'s default.%s%s", item.taken_from, comment != "" ? " " : "", comment)
	return comment
}

// A method with no comment of its own that's one an interface its type says asks for, which is `pub` with its type: what the interface says
// of it, or what `Marshal<W>` and `Ord` ask of it.
@(private = "file")
fulfilled_comment :: proc(item: Doc_Item) -> string {
	if item.kind != .Fn || item.owner == "" || item.fn == nil || item.source == nil do return ""
	owner := owner_decl(item)
	if owner == nil do return ""
	for te in owner.conforms {
		iface := said_interface(te, item.source)
		if iface == nil || iface.source.name != "prelude" do continue
		named := te.v.(Type_Name)
		switch {
		case iface.name == "Marshal" && len(named.args) == 1:
			if item.name == "marshal" do return fmt.tprintf("What it's sent as, for `%s`.", type_text(te))
			if item.name == "unmarshal" do return fmt.tprintf("It again, from what it was sent as, for `%s`.", type_text(te))
		case iface.name == "Ord":
			if item.name == "compare" do return "Below 0, 0 or above 0, as this is before, the same as or after the other, for `Ord`."
		}
	}
	said, iface, as := fulfilled(item)
	if said == nil do return ""
	comment := doc_comment_at(item_file(iface^).text, said.pos.offset)
	return comment != "" ? fmt.tprintf("For `%s`: %s", type_text(as), comment) : ""
}

// The declaration of the type a method is of, in its package.
@(private = "file")
owner_decl :: proc(item: Doc_Item) -> ^Type_Decl {
	for other in item.source.items do if other.kind == .Type && other.type != nil && other.owner == "" && other.name == item.owner do return other.type
	return nil
}

// The method of an interface its type says that a method is, with the interface and how the type says it, as `Conv<int>`, or nil for one
// that's its type's own.
@(private = "file")
fulfilled :: proc(item: Doc_Item) -> (said: ^Fn_Decl, iface: ^Doc_Item, as: ^Type_Expr) {
	if item.kind != .Fn || item.owner == "" || item.fn == nil || item.source == nil || item.taken_from != "" do return nil, nil, nil
	owner := owner_decl(item)
	if owner == nil do return nil, nil, nil
	for te in owner.conforms {
		found := said_interface(te, item.source)
		if found == nil || found.iface == nil do continue
		for m in found.iface.methods do if m.name == item.name do return m, found, te
	}
	return nil, nil, nil
}

// The interface a type says it is, as written in its package: its own, one imported by name, as `import std/http { Answer }` does, one of a
// package it imports, by the name or the `as` it's imported with, or the prelude's.
@(private = "file")
said_interface :: proc(te: ^Type_Expr, from: ^Doc_Source) -> ^Doc_Item {
	named, is_name := te.v.(Type_Name)
	if !is_name || len(named.parts) == 0 || len(named.parts) > 2 do return nil
	called := named.parts[len(named.parts) - 1]
	in_source :: proc(source: ^Doc_Source, called: string) -> ^Doc_Item {
		if source == nil do return nil
		for &item in source.items do if item.kind == .Interface && item.owner == "" && item.name == called do return &item
		return nil
	}
	at_path :: proc(path: string) -> ^Doc_Source {
		path := strings.trim_prefix(path, "std/")
		for source in doc_all_sources do if source.name == path do return source
		return nil
	}
	imported := doc_imports[from]
	if len(named.parts) == 2 {
		path, ok := imported.packages[named.parts[0]]
		return in_source(at_path(path), called) if ok else nil
	}
	if found := in_source(from, called); found != nil do return found
	if path, ok := imported.names[called]; ok do return in_source(at_path(path), called)
	for star in star_imports[from] {
		if found := in_source(source_named[star] or_else nil, called); found != nil && found.public do return found
	}
	return in_source(source_named["prelude"] or_else nil, called)
}

// A type an interface's method is declared with, as the type that says `as` gets it: in the interface's package's terms, with its own type
// parameters as what `as` gives them.
@(private = "file")
interface_text :: proc(t: ^Type_Expr, iface: ^Doc_Item, as: ^Type_Expr) -> string {
	given := as.v.(Type_Name).args
	said_as := make(map[string]string, context.temp_allocator)
	for p, i in iface.iface.params do if i < len(given) do said_as[p.name] = type_text(given[i])
	qualified := ""
	if iface.source != shown_source {
		qualified = iface.source.name[strings.last_index_byte(iface.source.name, '/') + 1:]
		if lib := find_library(qualified); lib != nil && lib.shown_as != "" do qualified = lib.shown_as
	}
	was, was_said, was_qualified := shown_source, doc_said_as, doc_qualified_by
	shown_source, doc_said_as, doc_qualified_by = iface.source, said_as, qualified
	defer shown_source, doc_said_as, doc_qualified_by = was, was_said, was_qualified
	return type_text(t)
}

// Whether a package declares a type or an interface of this name.
@(private = "file")
declares_type :: proc(source: ^Doc_Source, name: string) -> bool {
	if source == nil do return false
	for item in source.items do if item.owner == "" && item.name == name && (item.kind == .Type || item.kind == .Interface) do return true
	return false
}

// What's passed for a `StringTemplate` isn't run up front, which a caller needs to know, since a `${expensive()}` in it might never run.
template_note :: proc(fn_decl: ^Fn_Decl) -> string {
	if fn_decl == nil do return ""
	for a in fn_decl.args {
		if a.type == nil do continue
		if name, ok := a.type.v.(Type_Name); ok && len(name.parts) == 1 && (name.parts[0] == "StringTemplate" || name.parts[0] == "HtmlTemplate") {
			return fmt.tprintf("What's passed for `%s` is %s, so it runs only if it's needed.", a.name, name.parts[0] == "HtmlTemplate" ? "an `HtmlTemplate`" : "a `StringTemplate`")
		}
	}
	return ""
}

// A function's comment, and that note.
@(private = "file")
item_comment_and_notes :: proc(item: Doc_Item) -> string {
	comment := item_comment(item)
	note := template_note(item.fn) if item.kind == .Fn else ""
	if note == "" do return comment
	if comment == "" do return note
	return fmt.tprintf("%s\n%s", comment, note)
}

// A package's description of itself: the comment at the very top, before any blank line.
@(private = "file")
package_comment :: proc(source: ^Doc_Source) -> string {
	lines := make([dynamic]string, context.temp_allocator)
	rest := source.file.text
	for line in strings.split_lines_iterator(&rest) {
		trimmed := strings.trim_space(line)
		if !strings.has_prefix(trimmed, "//") do break
		// Text indented past the one space is a sample, and must still look like one.
		append(&lines, strings.trim_right_space(strings.trim_prefix(trimmed[2:], " ")))
	}
	return paragraphs(lines[:])
}

// For skimming: a comment's first sentence, taken from its first paragraph however the source wrapped it.
@(private = "file")
first_sentence :: proc(text: string) -> string {
	line := text
	if at := strings.index_byte(line, '\n'); at >= 0 do line = line[:at]
	for i := 0; i + 1 < len(line); i += 1 {
		if line[i] == '.' && line[i + 1] == ' ' do return line[:i + 1]
	}
	return line
}

@(private = "file")
item_place :: proc(item: Doc_Item) -> (path: string, line, col: int) {
	return path_at(item_file(item), item.pos.offset), int(item.pos.line), int(item.pos.col)
}

@(private = "file")
item_file :: proc(item: Doc_Item) -> ^Source_File {
	return item.file != nil ? item.file : item.source.file
}

// `a`, `a.b` or `a.b.c`, where a package can come first and a package's path may contain slashes.
@(private = "file")
find_items :: proc(sources: []^Doc_Source, query: string) -> (found: [dynamic]Doc_Item, package_named: ^Doc_Source) {
	found = make([dynamic]Doc_Item)
	// A package of the project's own comes first, as `import http` would be that one.
	for source in sources {
		if source.name == query && !source.std do return found, source
	}
	for source in sources {
		if source.name == query do return found, source
	}
	parts := strings.split(query, ".", context.temp_allocator)
	look_in :: proc(found: ^[dynamic]Doc_Item, source: ^Doc_Source, owner, name: string) {
		for item in source.items {
			if !item.public && !source.own do continue
			if item.owner == owner && item.name == name do append(found, item)
		}
	}
	switch len(parts) {
	case 1:
		for source in sources do look_in(&found, source, "", parts[0])
		// A method somewhere, if it's nothing else anywhere: `slice`. A built-in type such as `i8` is something, though nothing declares it.
		if len(found) == 0 && built_in_comment(parts[0]) == "" {
			for source in sources {
				for item in source.items {
					if item.name == parts[0] && (item.public || source.own) do append(&found, item)
				}
			}
		}
	case 2:
		for source in sources {
			look_in(&found, source, source.name == parts[0] && !is_namespace_library(source.name) ? "" : parts[0], parts[1])
		}
	case 3:
		for source in sources {
			if source.name != parts[0] do continue
			// A namespace library's type is under its name, as `fs.Info`, and so are its methods.
			look_in(&found, source, is_namespace_library(source.name) ? fmt.tprintf("%s.%s", parts[0], parts[1]) : parts[1], parts[2])
		}
	}
	// As a program writes it, by the last part of the package's path: `admin.reads` for `queue/admin.reads`, and `admin` for the package, when nothing
	// has that name itself.
	if len(found) == 0 && !strings.contains_rune(parts[0], '/') {
		for source in sources {
			if source.name == parts[0] || last_segment(source.name) != parts[0] do continue
			switch len(parts) {
			case 1: if built_in_comment(parts[0]) == "" do return found, source
			case 2: look_in(&found, source, "", parts[1])
			case 3: look_in(&found, source, parts[1], parts[2])
			}
		}
	}
	return found, nil
}

// A field or a variant asked for by name: `http.Response.status`, `Option.Some`.
@(private = "file")
find_part :: proc(sources: []^Doc_Source, query: string) -> (signature, comment: string, found: bool) {
	at := strings.last_index_byte(query, '.')
	if at < 0 do return
	owner_found, _ := find_items(sources, query[:at])
	if query[:at] == "string" && query[at + 1:] == "length" do return "field string.length: int", "How many bytes it is, which is what its positions count in too.", true
	if query[:at] == "Bytes" && query[at + 1:] == "length" do return "field Bytes.length: int", "How many bytes it is, which is what its positions count in too.", true
	if query[:at] == "MutBytes" && query[at + 1:] == "length" do return "field MutBytes.length: int", "How many bytes it holds now.", true
	for item in owner_found {
		// A parameter, which `--machine` lists as `http.App.static.fallback`.
		if item.kind == .Fn {
			was := shown_source
			shown_source = item.source
			defer shown_source = was
			text := item_file(item).text
			lines := make([dynamic]int, context.temp_allocator)
			for a in item.fn.args do append(&lines, int(a.pos.line))
			for a in item.fn.args {
				if a.name != query[at + 1:] do continue
				written := strings.trim_prefix(arg_text(a, text), "comptime ")
				return fmt.tprintf("param %s%s.%s", a.comptime ? "comptime " : "", item_name(item), written), part_comment(text, a.pos, int(item.pos.line), lines[:]), true
			}
			continue
		}
		if item.kind != .Type do continue
		d := item.type
		text := item_file(item).text
		// A field on its type's line, or sharing one with another, has no comment of its own: what's there is about more than it.
		lines := make([dynamic]int, context.temp_allocator)
		for f in d.fields do append(&lines, int(f.pos.line))
		for f in d.fields {
			if f.name == query[at + 1:] && (!d.is_opaque || f.is_pub) && !field_is_internal(f) do return fmt.tprintf("field %s.%s: %s", item_name(item), f.name, type_text(f.type)), part_comment(text, f.pos, int(item.pos.line), lines[:]), true
		}
		// What a one-value type holds, by the name it gave it. An opaque one keeps what it holds hidden, unless it's `pub`.
		if d.kind == .Distinct && d.held_name != "" && d.held_name == query[at + 1:] && (!d.is_opaque || d.held_pub) {
			return fmt.tprintf("field %s.%s: %s", item_name(item), d.held_name, type_text(d.target)), fmt.tprintf("What `%s` holds.", item_name(item)), true
		}
		for v in d.variants {
			if v.name != query[at + 1:] do continue
			shown := v.name
			if len(v.payload) > 0 do shown = fmt.tprintf("%s(%s)", v.name, types_text(v.payload))
			if len(v.fields) > 0 do shown = fmt.tprintf("%s {{ %s }}", v.name, fields_list_text(v.fields, false, text))
			if len(v.values) > 0 {
				written := make([dynamic]string, context.temp_allocator)
				for value, i in v.values do append(&written, fmt.tprintf("%s: %s", i < len(d.values) ? d.values[i].name : "_", text[value.pos.offset:value.end]))
				shown = fmt.tprintf("%s(%s)", v.name, strings.join(written[:], ", ", context.temp_allocator))
			}
			return fmt.tprintf("variant %s.%s", item_name(item), shown), doc_comment_at(text, v.pos.offset), true
		}
	}
	return
}

@(private = "file")
members_of :: proc(item: Doc_Item, sources: []^Doc_Source) -> []Doc_Item {
	members := make([dynamic]Doc_Item, context.temp_allocator)
	for source in sources {
		// A method can only be declared by the package that owns the type, or by the compiler on a package's type.
		if source != item.source && !(source.own && item.source.own) do continue
		for member in source.items {
			if member.owner == declared_name(item) && (member.public || source.own) do append(&members, member)
		}
	}
	// A namespace's functions come first, then the types they take and give, as `fs.Info`.
	slice.stable_sort_by(members[:], proc(a, b: Doc_Item) -> bool {return a.kind != .Type && b.kind == .Type})
	// Then what it took from its interfaces' defaults, which it has without writing.
	for taken in taken_defaults(item, sources, members[:]) do if taken.public || item.source.own do append(&members, taken)
	return members[:]
}

@(private = "file")
mentions :: proc(t: ^Type_Expr, name: string) -> bool {
	if t == nil do return false
	#partial switch v in t.v {
	case Type_Name:
		if strings.join(v.parts, ".", context.temp_allocator) == name do return true
		if len(v.parts) == 1 && (v.parts[0] == "Result" || v.parts[0] == "List") && len(v.args) > 0 do return mentions(v.args[0], name)
	case Type_Optional:
		return mentions(v.inner, name)
	}
	return false
}

@(private = "file")
made_by :: proc(item: Doc_Item) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	for other in item.source.items {
		if other.kind != .Fn || other.fn.has_self || !other.public || other.owner == declared_name(item) do continue
		if mentions(other.fn.ret, declared_name(item)) do append(&names, item_name(other))
	}
	return names[:]
}

@(private = "file")
print_short :: proc(item: Doc_Item, indent: string) {
	comment := first_sentence(item_comment(item))
	// What a type took from a default says whose first, and then what the default's own comment starts with.
	if item.taken_from != "" {
		own := first_sentence(doc_comment_at(item_file(item).text, item.pos.offset))
		comment = fmt.tprintf("From `%s`'s default.%s%s", item.taken_from, own != "" ? " " : "", own)
	}
	if comment != "" {
		fmt.printfln("%s%s  // %s", indent, item_signature(item), comment)
	} else {
		fmt.printfln("%s%s", indent, item_signature(item))
	}
}

@(private = "file")
print_item :: proc(item: Doc_Item, sources: []^Doc_Source) {
	fmt.println(item_signature(item))
	if !item.public do fmt.println("  (private to its package)")
	if comment := item_comment_and_notes(item); comment != "" {
		rest := comment
		for line in strings.split_lines_iterator(&rest) do fmt.println(line == "" ? "" : fmt.tprintf("  %s", line))
	}
	for part in item_parts(item) {
		said, _ := strings.replace_all(part.comment, "\n", " ", context.temp_allocator)
		fmt.printfln("  %s  // %s", part.signature, said)
	}
	if item.kind == .Type {
		for member in members_of(item, sources) do print_short(member, "  ")
		if made := made_by(item); len(made) > 0 do fmt.printfln("  made by: %s", strings.join(made, ", ", context.temp_allocator))
	}
	path, line, _ := item_place(item)
	fmt.printfln("  %s:%d", path, line)
}

@(private = "file")
print_package :: proc(source: ^Doc_Source, sources: []^Doc_Source) {
	if source.imported {
		fmt.printfln("import %s%s", source.std ? STD : "", source.name)
	} else {
		fmt.println("Always there, with no import.")
	}
	if comment := package_comment(source); comment != "" do fmt.println(comment)
	fmt.println()
	// Each type with its members, then the rest. Test-only items go last, under their own heading.
	for item in source.items {
		if !item.public || item.test || item.owner != "" || item.kind == .Fn do continue
		print_short(item, "")
		if item.kind == .Type || item.kind == .Interface {
			for member in members_of(item, sources) do if !member.test do print_short(member, "  ")
		}
	}
	for item in source.items {
		if item.public && !item.test && item.owner == "" && item.kind == .Fn do print_short(item, "")
	}
	for owner in undeclared_owners(source) {
		if comment := built_in_comment(owner); comment != "" {
			fmt.printfln("type %s  // %s", owner, first_sentence(comment))
		} else {
			fmt.printfln("%s, built in:", owner)
		}
		for member in source.items {
			if member.owner == owner && member.public && !member.test do print_short(member, "  ")
		}
	}
	headed := false
	heading :: proc(headed: ^bool) {
		if !headed^ do fmt.println("\nOnly for tests, and not in a program:")
		headed^ = true
	}
	for item in source.items {
		if !item.public || !item.test || item.owner != "" || item.kind == .Fn do continue
		heading(&headed)
		print_short(item, "")
		for member in members_of(item, sources) do print_short(member, "  ")
	}
	for item in source.items {
		if !item.public || !item.test || item.kind != .Fn && item.owner == "" || owner_listed_as_test(source, item.owner) do continue
		heading(&headed)
		print_short(item, "")
	}
}

// A method of a `test type` is shown under it, as for any other type.
@(private = "file")
owner_listed_as_test :: proc(source: ^Doc_Source, owner: string) -> bool {
	for item in source.items do if declared_name(item) == owner && item.kind == .Type do return item.test && item.public
	return false
}

// Types with methods here but no declaration: `string`, `int`.
@(private = "file")
undeclared_owners :: proc(source: ^Doc_Source) -> []string {
	owners := make([dynamic]string, context.temp_allocator)
	for item in source.items {
		if item.owner == "" || !item.public || slice.contains(owners[:], item.owner) do continue
		declared := false
		for other in source.items do declared = declared || (declared_name(other) == item.owner && other.kind != .Fn)
		if !declared do append(&owners, item.owner)
	}
	return owners[:]
}

@(private = "file")
names_listed :: proc(source: ^Doc_Source, kinds: bit_set[Doc_Kind], namespaces := false) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for item in source.items {
		if item.public && !item.test && item.owner == "" && item.kind in kinds && is_namespace(item) == namespaces do append(&names, item.name)
	}
	slice.sort(names[:])
	return strings.join(names[:], ", ", context.temp_allocator)
}

// An overview of everything, short enough to read before starting.
print_doc_index :: proc() {
	sources := doc_sources()
	fmt.println("`sloppy doc NAME` shows a package, or one thing in it: `time`, `time.Instant`, `string.slice`.")
	fmt.println("`sloppy reference` is the language itself, on one page.")
	fmt.println()
	for source in sources {
		if source.imported do continue
		if source.name == "prelude" {
			fmt.println("Always there, with no import (`sloppy doc prelude`):")
		} else {
			fmt.printfln("Always there in a program with a `schema` (`sloppy doc %s`):", source.name)
		}
		fmt.printfln("  types: %s", names_listed(source, {.Type, .Interface}))
		if functions := names_listed(source, {.Fn}); functions != "" do fmt.printfln("  functions: %s", functions)
		if under := names_listed(source, {.Type}, namespaces = true); under != "" do fmt.printfln("  functions under: %s", under)
		if built_in := undeclared_owners(source); len(built_in) > 0 {
			slice.sort(built_in)
			fmt.printfln("  methods on: %s", strings.join(built_in, ", ", context.temp_allocator))
		}
	}
	fmt.println()
	// A dependency's packages are listed with the project's own, as they're imported the same way.
	for std in ([]bool{true, false}) {
		listed := false
		for source in sources {
			if !source.imported || source.std != std do continue
			if !listed do fmt.println(std ? "Standard libraries, by `import std/NAME`:" : "Packages in this project, by `import NAME`:")
			listed = true
			fmt.printfln("  %s: %s", source.name, first_sentence(package_comment(source)))
		}
		if listed && std do fmt.println()
	}
}

@(private = "file")
print_machine_item :: proc(item: Doc_Item) {
	kind := "fn"
	switch item.kind {
	case .Fn:
		kind = item.fn.is_component ? "component" : "fn"
	case .Type: kind = "type"
	case .Interface: kind = "interface"
	case .Const: kind = "let"
	}
	path, line, col := item_place(item)
	// A file inside the compiler can be opened where `sloppy library-files` writes it.
	if !item.source.own do path = shown_file(fmt.tprintf("<%s>", path))
	fmt.printfln("doc\t%s\t%s\t%s\t%s\t%d\t%d\t%s", kind, machine_text(item_name(item)), machine_text(item_signature(item)), machine_text(path), line, col, machine_text(item_comment_and_notes(item)))
	for part in item_parts(item) {
		name := fmt.tprintf("%s.%s", item_name(item), part.name)
		fmt.printfln("doc\t%s\t%s\t%s\t%s\t%d\t%d\t%s", part.kind, machine_text(name), machine_text(part.signature), machine_text(path), part.pos.line, part.pos.col, machine_text(part.comment))
	}
}

// A built-in type has no place in a file, so it has none here.
@(private = "file")
print_machine_built_in :: proc(name: string) {
	fmt.printfln("doc\ttype\t%s\ttype %s\t\t0\t0\t%s", machine_text(name), machine_text(name), machine_text(built_in_comment(name)))
}

// Everything in a package, with each built-in type ahead of the first thing on it.
@(private = "file")
print_machine_source :: proc(source: ^Doc_Source, sources: []^Doc_Source) {
	built_in := undeclared_owners(source)
	said := make([dynamic]string, context.temp_allocator)
	for item in source.items {
		if !item.public do continue
		if slice.contains(built_in, item.owner) && !slice.contains(said[:], item.owner) {
			print_machine_built_in(item.owner)
			append(&said, item.owner)
		}
		print_machine_item(item)
		if item.kind == .Type {
			for member in members_of(item, sources) do if member.taken_from != "" && member.public do print_machine_item(member)
		}
	}
}

// What the language reads as its own only in one place, and the part of the reference that has each.
@(private = "file")
LANGUAGE_WORDS :: [][2]string {
	{"changes", "Views and changes"},
	{"view", "Views and changes"},
	{"where", "Types with rules"},
	{"comptime", "Types with rules"},
	{"inline", "Reading types at compile time"},
	{"fieldsOf", "Reading types at compile time"},
	{"variantsOf", "Reading types at compile time"},
	{"typeArgsOf", "Reading types at compile time"},
	{"unionOf", "Reading types at compile time"},
	{"cases", "Tests"},
	{"fixture", "Tests"},
	{"provide", "Tests"},
	{"use", "Tests"},
	{"skip", "Tests"},
	{"sim", "Tests"},
	{"bench", "Tests"},
	{"scope", "Tasks"},
	{"schema", "SQL"},
	{"column", "SQL"},
}

// The answer when what was asked for isn't there. `null` and `len` get a better answer than the nearest spelling.
@(private = "file")
nothing_there :: proc(sources: []^Doc_Source, query: string) -> string {
	if _, is_keyword := keyword_kind(query); is_keyword do return "That's part of the language: `sloppy reference` has it."
	// Words that are only the language's where they stand, so a program can still name something `view`.
	for row in LANGUAGE_WORDS do if row[0] == query do return fmt.tprintf("That's part of the language: `sloppy reference` has it, under \"%s\".", row[1])
	if help := name_habit(query); help != "" do return help
	if help := type_habit(query); help != "" do return help
	at := strings.last_index_byte(query, '.')
	last := query[at + 1:]
	names := make([dynamic]string, context.temp_allocator)
	in_owner := make([dynamic]string, context.temp_allocator)
	owner := at >= 0 ? query[:at] : ""
	for source in sources {
		for item in source.items {
			if !item.public do continue
			append(&names, item.name)
			if owner != "" && (item.owner == owner || (source.name == owner && item.owner == "")) do append(&in_owner, item.name)
			if owner != "" && item.kind == .Type && item.name == owner {
				for f in item.type.fields do if !field_is_internal(f) do append(&in_owner, f.name)
				if item.type.held_name != "" && (!item.type.is_opaque || item.type.held_pub) do append(&in_owner, item.type.held_name)
			}
		}
	}
	if owner == "string" || owner == "Bytes" || owner == "MutBytes" do append(&in_owner, "length")
	if owner != "" {
		if other := same_meaning(last, in_owner[:]); other != "" do return fmt.tprintf("Try `sloppy doc %s.%s`.", owner, other)
		if close := closest_name(last, in_owner[:]); close != "" && close != last do return fmt.tprintf("Did you mean `%s.%s`?", owner, close)
		if len(in_owner) > 0 do return what_is_there(owner, in_owner[:])
	}
	if close := closest_name(last, names[:]); close != "" && close != query do return fmt.tprintf("Did you mean `%s`?", close)
	return "`sloppy doc` lists what's there."
}

REFERENCE := #load("../docs/language.md", string)

// `sloppy reference`: the language on one page, meant to be loaded at the start of a task. It ends with what `sloppy doc` lists, so that part can't go out of date.
run_reference :: proc() -> int {
	at := strings.index(REFERENCE, "{{GENERATED}}")
	fmt.print(REFERENCE[:at])
	fmt.println("## What's there to use")
	fmt.println()
	print_doc_index()
	return 0
}

run_doc :: proc(args: []string) -> int {
	query := ""
	for arg in args {
		switch arg {
		case "--machine":
			machine = true
		case:
			if query != "" || strings.has_prefix(arg, "-") {
				fmt.eprintln("usage: sloppy doc [--machine] [NAME]")
				return 2
			}
			query = arg
		}
	}
	sources := doc_sources()
	// `std/http` is the standard library whatever the project has, and `std/http.get` something in it.
	if strings.has_prefix(query, STD) && len(query) > len(STD) {
		query = query[len(STD):]
		libraries := make([dynamic]^Doc_Source)
		for source in sources do if source.std || !source.imported do append(&libraries, source)
		sources = libraries[:]
	}
	if query == "" {
		if !machine {
			print_doc_index()
			return 0
		}
		for source in sources do print_machine_source(source, sources[:])
		return 0
	}
	found, source := find_items(sources, query)
	if source != nil {
		if machine {
			print_machine_source(source, sources[:])
		} else {
			print_package(source, sources)
		}
		return 0
	}
	if len(found) > 0 {
		for item, i in found {
			if machine {
				print_machine_item(item)
			} else {
				if i > 0 do fmt.println()
				print_item(item, sources)
			}
		}
		return 0
	}
	if signature, comment, is_part := find_part(sources, query); is_part {
		if machine {
			fmt.printfln("doc\t%s\t%s\t%s\t\t0\t0\t%s", signature[:strings.index_byte(signature, ' ')], machine_text(query), machine_text(signature), machine_text(comment))
		} else {
			fmt.println(signature)
			if comment != "" do fmt.printfln("  %s", comment)
		}
		return 0
	}
	// A type with methods and no declaration of its own, as `Decimal`, or `decimal.Decimal` with the package it's in.
	members := make([dynamic]Doc_Item, context.temp_allocator)
	owner, in_source := query, ""
	if dot := strings.index_byte(query, '.'); dot > 0 && strings.index_byte(query[dot + 1:], '.') < 0 {
		for s in sources do if s.imported && s.name == query[:dot] do owner, in_source = query[dot + 1:], s.name
	}
	for s in sources {
		if in_source != "" && s.name != in_source do continue
		for item in s.items {
			if item.owner == owner && item.public do append(&members, item)
		}
	}
	if len(members) > 0 {
		comment := built_in_comment(owner)
		if machine {
			print_machine_built_in(owner)
		} else if comment != "" {
			fmt.printfln("type %s", query)
			fmt.printfln("  %s", comment)
		}
		for member in members {
			if machine {
				print_machine_item(member)
			} else {
				print_short(member, comment != "" ? "  " : "")
			}
		}
		return 0
	}
	help := nothing_there(sources, query)
	if machine {
		fmt.printfln("refused\t%s\t%s", machine_text(fmt.tprintf("nothing called `%s`", query)), machine_text(help))
	} else {
		fmt.eprintfln("sloppy doc: nothing called `%s`", query)
		fmt.eprintfln("  help: %s", help)
	}
	return 1
}
