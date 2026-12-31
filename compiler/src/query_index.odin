package sloppy

import "core:fmt"
import "core:strings"

// What each name in a program means, for an editor's questions. The checker has already worked that out and left it on the tree, so this walks the tree afterwards
// and records one `Use` per name, without changing how anything is checked. A symbol is known by where it's declared: that holds across the separate checker runs a
// whole project takes, and across `A(x) | B(x)` and a `${for}`'s values, which declare one name many times. Half-typed code just has fewer uses.

Sym_Kind :: enum {
	Local,
	Parameter,
	Self,
	Constant,
	Function,
	Method,
	Type,
	Field,
	Variant,
	Type_Parameter,
	Package,
	Import_Alias,
	Builtin,
}

Sym_Key :: struct {
	path: string,
	at:   int,
}

Symbol :: struct {
	kind:      Sym_Kind,
	name:      string,
	key:       Sym_Key,
	// Where going to it lands, which for code generated from SQL isn't where it's declared.
	def_file:  ^Source_File,
	def_at:    int, // an offset in `def_file.text`
	def_len:   int,
	generated: bool,
	binding:   ^Binding,
	fn:        ^Fn_Info,
	info:      ^Named_Info,
	variant:   int,
	pkg:       ^Package,
	type:      ^Type,
	taken_by:  ^Named_Info, // a use of an interface's method that's its default, taken by this type, which hover says
}

// How a name that's two things at once has to change, since `{ lines }` is both the field `lines` and the name `lines`.
Shorthand :: enum {
	None,
	Record_Field, // the field of `T { x }` or `T { a.x }`
	Record_Value, // the `x` of `T { x }`
	Record_Path, // the `x` of `T { a.x }`, which is a field of what `a` is
	Pattern_Field, // the field of `Draft { lines }`
	Pattern_Name, // the name it binds
	View_Item, // what a view's `{ name }` is of: the record's field or method; `insert_at` is where ` = other` is inserted
	View_Field, // the view's own field there, which keeps its name; `insert_at` is after its `: Through`, or -1
	Change_Item, // what a change's `{ name }` is of, which is also the change's field, since a change can't rename one
	Into_Copy, // a field `into` copies, of its source or of what it makes, which nothing names where it's written: the use is the word `into`, which is listed and never edited
}

// Whether this is what a view or a change lists, rather than what it declares by listing it. That's what to answer about a name in the list.
is_list_item :: proc(use: ^Use) -> bool {
	return use.shorthand == .View_Item || use.shorthand == .Change_Item
}

Use :: struct {
	symbol:    Symbol,
	file:      ^Source_File,
	path:      string,
	at:        int, // in that file, not counting the package's other files
	offset:    int, // in `file.text`
	length:    int,
	is_def:    bool,
	shorthand: Shorthand,
	insert_at: int, // for a shorthand: where `name: ` would go, as an offset
	expr:      ^Expr, // what it's the name of, for its type
	written:   ^Type_Expr, // a type with its arguments, for hover
}

Span :: struct {
	file:     ^Source_File,
	from, to: int,
}

Typed_Expr :: struct {
	file: ^Source_File,
	expr: ^Expr,
}

Found_Error :: struct {
	path:    string,
	at:      int,
	file:    ^Source_File,
	offset:  int,
	message: string,
	help:    string,
}

Index :: struct {
	uses:     [dynamic]Use,
	exprs:    [dynamic]Typed_Expr,
	bodies:   [dynamic]Span, // each function and test, as far as a local name can be seen
	unnamed:  [dynamic]Span, // words that aren't names of anything, as in `column users.id`
	errors:   [dynamic]Found_Error,
	packages: [dynamic]^Package, // what was walked
	// A change's field, by its key, and the field of what it changes that it is. They share one name, so they're renamed and found together.
	links:    map[Sym_Key]Symbol,
}

// Declarations whose text isn't their package's: the SQL prelude and code generated from queries. Their positions are in that text.
merged_sources: map[rawptr]^Source_File
// Which query a generated row type is for, keyed by `<File_AST pointer>/<row type name>`.
sql_row_origins: map[string]^Sql_Query

note_merged_source :: proc(parsed: ^File_AST, source: ^Source_File) {
	for d in parsed.types do merged_sources[d] = source
	for d in parsed.fns do merged_sources[d] = source
}

note_row_origin :: proc(ast: ^File_AST, row: string, q: ^Sql_Query) {
	key := fmt.aprintf("%p/%s", ast, row)
	if key not_in sql_row_origins do sql_row_origins[key] = q
}

real_paths: map[string]string

part_start :: proc(file: ^Source_File, offset: int) -> int {
	start := 0
	for part in file.parts {
		if part.start > offset do break
		start = part.start
	}
	return start
}

// What identifies a file: its whole path or, for what's embedded in the compiler, `<name>` as `library_files` extracts it.
path_key :: proc(file: ^Source_File, offset: int) -> string {
	shown := path_at(file, offset)
	if real, known := real_paths[shown]; known do return real
	key := shown
	if !strings.has_prefix(shown, "<") {
		if whole, err := absolute_path(shown, context.allocator); err == nil do key = whole
	} else {
		switch shown {
		case "<prelude>": key = "<prelude.slop>"
		case "<generated from SQL>":
		case "<sql prelude>": key = "<prelude_sql.slop>"
		case "<sql postgres>", "<sql sqlite>": key = "<prelude_engine.slop>"
		case: key = fmt.aprintf("<%s.slop>", shown[1:len(shown) - 1])
		}
	}
	real_paths[shown] = key
	return key
}

// An offset's line and column, from 1, counting characters as the compiler's other answers do.
line_and_column :: proc(file: ^Source_File, offset: int) -> (line, column: int) {
	line, column = 1, 1
	for i in part_start(file, offset) ..< min(offset, len(file.text)) {
		if file.text[i] == '\n' {
			line += 1
			column = 1
		} else if file.text[i] & 0xC0 != 0x80 {
			column += 1
		}
	}
	return line, column
}

is_word_char :: proc(c: u8) -> bool {
	return c == '_' || c == '$' || c >= 0x80 || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// Whether that exact word is in the text here. This also keeps what the compiler made up, such as the `Some` around a value, from counting as written.
word_at :: proc(text: string, offset: int, word: string) -> bool {
	if word == "" || offset < 0 || offset + len(word) > len(text) || text[offset:offset + len(word)] != word do return false
	if offset > 0 && is_word_char(text[offset - 1]) do return false
	return offset + len(word) == len(text) || !is_word_char(text[offset + len(word)])
}

// The next place this word is written from here, skipping comments. The parser doesn't keep every name's position, and it's between things it does keep.
find_word :: proc(text: string, from, to: int, word: string) -> (int, bool) {
	i := max(from, 0)
	limit := min(to, len(text))
	for i < limit {
		if text[i] == '/' && i + 1 < len(text) && text[i + 1] == '/' {
			for i < limit && text[i] != '\n' do i += 1
			continue
		}
		if text[i] == '/' && i + 1 < len(text) && text[i + 1] == '*' {
			close := strings.index(text[i + 2:], "*/")
			if close < 0 do return 0, false
			i += close + 4
			continue
		}
		if word_at(text, i, word) do return i, true
		i += 1
	}
	return 0, false
}

@(private = "file")
set_def :: proc(s: ^Symbol, file: ^Source_File, offset, length: int) {
	s.def_file, s.def_at, s.def_len = file, offset, length
	s.key = Sym_Key{path_key(file, offset), offset - part_start(file, offset)}
}

// Code generated from SQL has no place of its own, so it goes where it came from: the query, at the column if that can be found, or the schema.
@(private = "file")
set_generated :: proc(s: ^Symbol, pkg: ^Package, owner, word: string) {
	s.generated = true
	s.key = Sym_Key{fmt.aprintf("<generated %s %s>", owner, word), 0}
	if pkg == nil || pkg.ast == nil do return
	if q, found := sql_row_origins[fmt.tprintf("%p/%s", pkg.ast, owner)]; found {
		s.def_file, s.def_at, s.def_len = pkg.file, q.pos.offset, 1
		if at, ok := find_word(pkg.file.text, q.pos.offset, q.end, word); ok {
			s.def_at, s.def_len = at, len(word)
		}
		return
	}
	for schema in pkg.ast.sql.schemas {
		s.def_file, s.def_at, s.def_len = pkg.file, schema.pos.offset, 1
		if schema.path == "" {
			if at, ok := find_word(pkg.file.text, schema.pos.offset, schema.end, sql_spelling(word)); ok {
				s.def_at, s.def_len = at, len(sql_spelling(word))
			}
		}
		return
	}
	s.def_file, s.def_at, s.def_len = pkg.file, 0, 0
}

// `OrderStatus` is the type a schema calls `order_status`.
@(private = "file")
sql_spelling :: proc(word: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(word) {
		c := word[i]
		if c >= 'A' && c <= 'Z' {
			if i > 0 do strings.write_byte(&b, '_')
			c += 'a' - 'A'
		}
		strings.write_byte(&b, c)
	}
	return strings.to_string(b)
}

symbol_of_type :: proc(info: ^Named_Info) -> Symbol {
	s := Symbol{kind = .Type, name = info.name, info = info, variant = -1}
	if info.kind == .Prim || info.is_tuple {
		s.kind = .Builtin
		s.key = Sym_Key{fmt.aprintf("<builtin %s>", info.name), 0}
		set_builtin_place(&s, info.name)
		return s
	}
	decl: rawptr = rawptr(info.type_decl) if info.type_decl != nil else rawptr(info.iface_decl)
	if source, merged := merged_sources[decl]; merged && source.path == "<generated from SQL>" {
		set_generated(&s, info.pkg, info.name, info.name)
		return s
	} else if merged {
		set_def(&s, source, info.pos.offset, len(info.name))
		return s
	}
	if info.pkg == nil do return s
	set_def(&s, info.pkg.file, info.pos.offset, len(info.name))
	// A change written inside another has only its field's name written, where that field is declared too, so it goes there and is known
	// by the `{` after it.
	if brace, word, inline := inline_change_brace(info); inline {
		s.def_len = word
		s.key = Sym_Key{path_key(info.pkg.file, brace), brace - part_start(info.pkg.file, brace)}
	}
	return s
}

// Where the list of a change written inside another starts, as the `{` of `home { city }`, and the length of the field name before it. Its
// type's name, `UpdateUserHome`, isn't written anywhere.
inline_change_brace :: proc(info: ^Named_Info) -> (brace, word: int, inline: bool) {
	d := info.type_decl
	if d == nil || d.derived == nil || !d.derived.changes || info.pkg == nil || info.pkg.file == nil do return
	text := info.pkg.file.text
	at := info.pos.offset
	if at < 0 || at >= len(text) || word_at(text, at, info.name) do return
	i := at
	for i < len(text) && is_word_char(text[i]) do i += 1
	word = i - at
	for i < len(text) && (text[i] == ' ' || text[i] == '\t') do i += 1
	if word == 0 || i >= len(text) || text[i] != '{' do return
	return i, word, true
}

// A change written inside another is named after it and its field, as `UpdateUserHome` for `home { city }` in `UpdateUser`, so renaming
// either renames it. This is each one whose name would change after renaming what `keys` are to `new_name`.
Made_Name :: struct {
	key:           Sym_Key,
	old, new_name: string,
}

renamed_changes :: proc(index: ^Index, keys: map[Sym_Key]bool, new_name: string) -> []Made_Name {
	out := make([dynamic]Made_Name)
	inside :: proc(pkg: ^Package, d: ^Type_Decl, old_name, made_name: string, keys: map[Sym_Key]bool, new_name: string, out: ^[dynamic]Made_Name) {
		of := d.derived.target_info
		if of == nil && d.derived.target != nil do of = pkg.types[d.derived.target.name]
		for item in d.derived.items {
			if !item.is_nested || item.name == "" do continue
			old := fmt.aprintf("%s%s%s", old_name, strings.to_upper(item.name[:1], context.temp_allocator), item.name[1:])
			inner, found := pkg.types[old]
			if !found || inner.type_decl == nil || inner.type_decl.derived == nil do continue
			field := item.name
			if of != nil {
				if f, is_field := symbol_of_field(of, -1, item.name); is_field && f.key in keys do field = new_name
			}
			made := fmt.aprintf("%s%s%s", made_name, strings.to_upper(field[:1], context.temp_allocator), field[1:])
			key := symbol_of_type(inner).key
			seen := false
			for m in out do seen = seen || m.key == key
			if made != old && !seen do append(out, Made_Name{key, old, made})
			inside(pkg, inner.type_decl, old, made, keys, new_name, out)
		}
	}
	for pkg in index.packages {
		if pkg.ast == nil do continue
		for d in pkg.ast.types {
			if d.derived == nil || !d.derived.changes do continue
			info, found := pkg.types[d.name]
			if !found || info.type_decl != d do continue
			if _, _, inline := inline_change_brace(info); inline do continue
			inside(pkg, d, d.name, symbol_of_type(info).key in keys ? new_name : d.name, keys, new_name, &out)
		}
	}
	return out[:]
}

// `int` and `string` aren't declared anywhere, so they go to the prelude's first method for them, where what they can do starts.
@(private = "file")
set_builtin_place :: proc(s: ^Symbol, owner: string) {
	if c.prelude == nil || c.prelude.ast == nil do return
	for d in c.prelude.ast.fns {
		if d.owner == owner {
			s.def_file, s.def_at, s.def_len = c.prelude.file, d.pos.offset, len(owner)
			return
		}
	}
}

symbol_of_fn :: proc(f: ^Fn_Info) -> Symbol {
	// An interface's default is the interface's method, wherever it's met: as the body itself, or as a method of a type that took it. So a
	// rename of the method renames it for those types, and going to it lands on the default.
	if of := f.taken != nil ? prune(f.taken_as).info : f.default_of; of != nil {
		if m := of.methods[f.name]; m != nil && m != f {
			s := symbol_of_fn(m)
			if f.taken != nil do s.taken_by = f.owner
			return s
		}
	}
	s := Symbol{kind = f.owner != nil ? .Method : .Function, name = f.name, fn = f, info = f.owner, variant = -1}
	d := f.decl
	name_at := d.end - len(d.name)
	if source, merged := merged_sources[d]; merged {
		if source.path == "<generated from SQL>" {
			set_generated(&s, f.pkg, d.owner, d.name)
		} else {
			set_def(&s, source, name_at, len(d.name))
		}
		return s
	}
	// A type's own `of`, which is what declared it.
	if d.is_generated {
		set_def(&s, f.pkg.file, d.pos.offset, d.end - d.pos.offset)
		s.generated = true
		s.key = Sym_Key{fmt.aprintf("<generated %s.%s>", d.owner, d.name), 0}
		return s
	}
	set_def(&s, f.pkg.file, name_at, len(d.name))
	return s
}

symbol_of_variant :: proc(info: ^Named_Info, index: int) -> Symbol {
	s := Symbol{kind = .Variant, info = info, variant = index}
	if info.type_decl == nil || index < 0 || index >= len(info.type_decl.variants) {
		if index >= 0 && index < len(info.variants) do s.name = info.variants[index].name
		return s
	}
	v := info.type_decl.variants[index]
	s.name = v.name
	if source, merged := merged_sources[info.type_decl]; merged && source.path == "<generated from SQL>" {
		set_generated(&s, info.pkg, info.name, v.name)
	} else if merged {
		set_def(&s, source, v.pos.offset, len(v.name))
	} else {
		set_def(&s, info.pkg.file, v.pos.offset, len(v.name))
	}
	return s
}

symbol_of_field :: proc(info: ^Named_Info, variant: int, name: string) -> (Symbol, bool) {
	s := Symbol{kind = .Field, name = name, info = info, variant = variant}
	if info == nil || info.is_tuple do return s, false
	if info.kind == .Prim {
		s.key = Sym_Key{fmt.aprintf("<builtin %s.%s>", info.name, name), 0}
		s.kind = .Builtin
		set_builtin_place(&s, info.name)
		return s, true
	}
	if info.type_decl == nil do return s, false
	// `.value` of a type of one value that didn't name what it holds. It isn't written anywhere, so it can't be renamed. Going to it goes
	// to the type, which says what it holds.
	if d := info.type_decl; d.kind == .Distinct && d.held_name == "" && name == "value" && variant < 0 {
		owner := symbol_of_type(info)
		s.kind, s.type = .Builtin, info.base
		s.key = Sym_Key{fmt.aprintf("<held %s.value>", qualified_name(info)), 0}
		s.def_file, s.def_at, s.def_len = owner.def_file, owner.def_at, owner.def_len
		return s, true
	}
	// What a type of one value holds, by the name its declaration gave it.
	if d := info.type_decl; d.kind == .Distinct && d.held_name != "" && name == d.held_name && variant < 0 {
		s.type = info.base
		source, merged := merged_sources[d]
		set_def(&s, merged ? source : info.pkg.file, d.held_pos.offset, len(name))
		return s, true
	}
	// What a union's variants each have, as `status.code`, declared in the type's header.
	if variant < 0 {
		for f in info.type_decl.values {
			if f.name != name do continue
			if m, ok := info.methods[fmt.tprintf("$value_%s", name)]; ok do s.type = m.ret
			source, merged := merged_sources[info.type_decl]
			set_def(&s, merged ? source : info.pkg.file, f.pos.offset, len(name))
			return s, true
		}
	}
	fields := info.type_decl.fields
	if variant >= 0 {
		if variant >= len(info.type_decl.variants) do return s, false
		fields = info.type_decl.variants[variant].fields
	}
	for f in fields {
		if f.name != name do continue
		s.type = resolved_field_type(info, variant, name)
		if source, merged := merged_sources[info.type_decl]; merged && source.path == "<generated from SQL>" {
			set_generated(&s, info.pkg, info.name, name)
		} else if merged {
			set_def(&s, source, f.pos.offset, len(name))
		} else {
			set_def(&s, info.pkg.file, f.pos.offset, len(name))
		}
		return s, true
	}
	return s, false
}

@(private = "file")
resolved_field_type :: proc(info: ^Named_Info, variant: int, name: string) -> ^Type {
	fields := info.fields
	if variant >= 0 && variant < len(info.variants) do fields = info.variants[variant].fields
	for f in fields {
		if f.name == name do return f.type
	}
	return nil
}

// Which declared field a name on a value of this type is. A field every variant of a union shares goes to the first one's.
@(private = "file")
field_on_type :: proc(t: ^Type, name: string) -> (Symbol, bool) {
	t := prune(t)
	if t == nil do return {}, false
	#partial switch t.kind {
	case .Prim:
		for f in t.info.fields {
			if f.name == name do return symbol_of_field(t.info, -1, name)
		}
	case .Named:
		if t.info == option_info && len(t.args) == 1 do return field_on_type(t.args[0], name)
		if t.info.is_prelude && (t.info.name == "Bytes" || t.info.name == "MutBytes" || t.info.name == "Range") && name == "length" do return symbol_of_field(c.prims["string"].info, -1, name)
		if t.info.kind == .Record || t.info.kind == .Distinct do return symbol_of_field(t.info, -1, name)
		if t.info.kind == .Union {
			for _, i in t.info.variants {
				if s, ok := symbol_of_field(t.info, i, name); ok do return s, true
			}
		}
	case .Variant:
		return symbol_of_field(t.info, t.variant, name)
	case .Set:
		for m in type_members(t) {
			if s, ok := field_on_type(m, name); ok do return s, true
		}
	}
	return {}, false
}

@(private = "file")
method_on_type :: proc(t: ^Type, name: string) -> ^Fn_Info {
	t := prune(t)
	if t == nil do return nil
	#partial switch t.kind {
	case .Prim, .Variant:
		return t.info.methods[name]
	case .Named:
		if t.info == option_info && len(t.args) == 1 {
			if m, ok := t.info.methods[name]; ok do return m
			return method_on_type(t.args[0], name)
		}
		return t.info.methods[name]
	}
	return nil
}

// A package has no single place, so it goes to the top of its first file or, for a library, of the extracted file.
symbol_of_package :: proc(pkg: ^Package) -> Symbol {
	s := Symbol{kind = .Package, name = pkg.name, pkg = pkg, variant = -1}
	if pkg.file != nil && (len(pkg.file.text) > 0 || pkg.lib != nil) {
		s.def_file, s.def_at = pkg.file, 0
	}
	s.key = Sym_Key{fmt.aprintf("<package %s>", pkg.dir != "" ? pkg.dir : pkg.path), 0}
	return s
}

@(private = "file")
Walker :: struct {
	index:      ^Index,
	pkg:        ^Package,
	file:       ^Source_File,
	tparams:    [dynamic]Tparam,
	// Where a binding says it was declared, when that isn't where its name is: `while let`'s and `else e`'s, and the later options of `A(x) | B(x)`.
	moved:      map[Moved_Key]int,
	params:     map[int]bool,
	value_at:   int, // the name of a shorthand `T { x }` or `T { a.x }`, while walking that value
	value_role: Shorthand,
	value_from: int,
	taken:      ^Type, // in a `match type` arm checked with a type in place of `T`: that `T`, with `taken_as` what replaced it
	taken_as:   ^Type,
	has_method: string, // in a `match type` arm such as `has toWire`, the method it asks for, which is the language's own there
	imports:    map[Import_Key]int, // which of the package's imports gives a file a name
}

@(private = "file")
Import_Key :: struct {
	part: int, // where the file starts
	name: string,
}

@(private = "file")
Tparam :: struct {
	name: string,
	at:   int,
}

@(private = "file")
Moved_Key :: struct {
	offset: int,
	name:   string,
}

@(private = "file")
add_use :: proc(w: ^Walker, offset: int, name: string, symbol: Symbol, is_def := false, shorthand := Shorthand.None, insert_at := 0, expr: ^Expr = nil, written: ^Type_Expr = nil) {
	if !word_at(w.file.text, offset, name) do return
	use := Use {
		symbol    = symbol,
		file      = w.file,
		path      = path_key(w.file, offset),
		at        = offset - part_start(w.file, offset),
		offset    = offset,
		length    = len(name),
		is_def    = is_def,
		shorthand = shorthand,
		insert_at = insert_at,
		expr      = expr,
		written   = written,
	}
	if offset == w.value_at && shorthand == .None {
		use.shorthand = w.value_role
		use.insert_at = w.value_from
	}
	append(&w.index.uses, use)
}

@(private = "file")
symbol_of_local :: proc(w: ^Walker, b: ^Binding) -> Symbol {
	s := Symbol{kind = .Local, name = b.name, binding = b, variant = -1}
	offset := b.pos.offset
	if moved, ok := w.moved[Moved_Key{offset, b.name}]; ok do offset = moved
	if b.name == "self" do s.kind = .Self
	else if offset in w.params do s.kind = .Parameter
	s.def_file, s.def_at, s.def_len = w.file, offset, len(b.name)
	s.key = Sym_Key{path_key(w.file, offset), offset - part_start(w.file, offset)}
	return s
}

@(private = "file")
symbol_of_const :: proc(w: ^Walker, b: ^Binding) -> Symbol {
	if b.pkg == nil do return symbol_of_local(w, b)
	s := Symbol{kind = .Constant, name = b.name, binding = b, variant = -1}
	set_def(&s, b.pkg.file, b.end - len(b.name), len(b.name))
	return s
}

// The import that gives a file this name for a package, which says whether it's the package's own name or one the file chose.
@(private = "file")
import_named :: proc(w: ^Walker, name: string, offset: int) -> (Import_Decl, bool) {
	if i, found := w.imports[Import_Key{part_start(w.file, offset), name}]; found do return w.pkg.ast.imports[i], true
	return {}, false
}

@(private = "file")
alias_at :: proc(w: ^Walker, d: Import_Decl) -> (int, bool) {
	line_end := d.end
	for line_end < len(w.file.text) && w.file.text[line_end] != '\n' do line_end += 1
	as_word, has_as := find_word(w.file.text, d.pos.offset + len(d.path), line_end, "as")
	if !has_as do return 0, false
	return find_word(w.file.text, as_word + 2, line_end, d.alias)
}

@(private = "file")
symbol_of_qualifier :: proc(w: ^Walker, name: string, pkg: ^Package, offset: int) -> Symbol {
	s := symbol_of_package(pkg)
	if d, found := import_named(w, name, offset); found && d.alias != "" {
		if at, ok := alias_at(w, d); ok {
			s.kind, s.name = .Import_Alias, d.alias
			s.key = Sym_Key{path_key(w.file, at), at - part_start(w.file, at)}
		}
	}
	return s
}

// A name that isn't a value, in front of a dot. Whether it's a package or a type, it wasn't checked as an expression.
// Which of the type parameters in scope is called `name`, the innermost, or -1.
@(private = "file")
tparam_named :: proc(w: ^Walker, name: string) -> int {
	for i := len(w.tparams) - 1; i >= 0; i -= 1 do if w.tparams[i].name == name do return i
	return -1
}

@(private = "file")
walk_qualifier :: proc(w: ^Walker, e: ^Expr) -> (pkg: ^Package, info: ^Named_Info) {
	if e == nil do return nil, nil
	#partial switch v in e.v {
	case Ident:
		// `T` in `T.make()`, in a `match type` arm: the function's type parameter, as it is anywhere else in the function.
		if i := tparam_named(w, v.name); i >= 0 {
			add_use(w, e.pos.offset, v.name, symbol_at(w, .Type_Parameter, v.name, w.tparams[i].at))
			return nil, nil
		}
		if p := qualifier_in_scope(v.name, e.pos, e.end, true); p != nil {
			add_use(w, e.pos.offset, v.name, symbol_of_qualifier(w, v.name, p, e.pos.offset))
			return p, nil
		}
		if found, ok := type_in_scope(v.name, e.pos, e.end, true); ok {
			add_use(w, e.pos.offset, v.name, symbol_of_type(found))
			return nil, found
		}
		if t, ok := c.prims[v.name]; ok {
			add_use(w, e.pos.offset, v.name, symbol_of_type(t.info))
			return nil, t.info
		}
	case Field_Expr:
		base_pkg, base_info := walk_qualifier(w, v.base)
		if base_pkg != nil {
			if found, ok := base_pkg.types[v.name]; ok {
				add_use(w, v.name_pos.offset, v.name, symbol_of_type(found))
				return nil, found
			}
		}
		// `fs.Kind`, a type under a prelude namespace.
		if base_info != nil && is_namespace_type(base_info) {
			if found := namespaced_type(base_info.name, v.name); found != nil {
				add_use(w, v.name_pos.offset, v.name, symbol_of_type(found))
				return nil, found
			}
		}
	}
	return nil, nil
}

// `pkg.name`, or `Type.name`, by what's there.
@(private = "file")
add_member_of_qualifier :: proc(w: ^Walker, v: Field_Expr, pkg: ^Package, info: ^Named_Info, expr: ^Expr) {
	at := v.name_pos.offset
	switch {
	case pkg != nil:
		if f, ok := pkg.fns[v.name]; ok do add_use(w, at, v.name, symbol_of_fn(f), expr = expr)
		else if t, is_type := pkg.types[v.name]; is_type do add_use(w, at, v.name, symbol_of_type(t), expr = expr)
		else if b, is_const := pkg.consts[v.name]; is_const do add_use(w, at, v.name, symbol_of_const(w, b), expr = expr)
	case info != nil:
		for variant, i in info.variants {
			if variant.name == v.name {
				add_use(w, at, v.name, symbol_of_variant(info, i), expr = expr)
				return
			}
		}
		if m, ok := info.methods[v.name]; ok do add_use(w, at, v.name, symbol_of_fn(m), expr = expr)
		else if b, is_const := info.consts[v.name]; is_const do add_use(w, at, v.name, symbol_of_const(w, b), expr = expr)
	}
}

// A value's type as the `match type` arm it's in takes it: `value.length` in a `string` arm is a string's.
@(private = "file")
read_as :: proc(w: ^Walker, t: ^Type) -> ^Type {
	return w.taken_as if w.taken != nil && prune(t) == w.taken else t
}

@(private = "file")
walk_type :: proc(w: ^Walker, te: ^Type_Expr) {
	if te == nil do return
	switch v in te.v {
	case Type_Optional:
		walk_type(w, v.inner)
	case Type_Union:
		for m in v.members do walk_type(w, m)
	case Type_Fn:
		for p in v.params do walk_type(w, p)
		walk_type(w, v.ret)
	case Type_Name:
		walk_type_name(w, te, v)
	}
}

@(private = "file")
walk_type_name :: proc(w: ^Walker, te: ^Type_Expr, v: Type_Name) {
	for a in v.args do walk_type(w, a)
	if len(v.parts) == 0 do return
	text := w.file.text
	at := te.pos.offset
	// `f.Type`, in an `inline for`.
	if b, typed := c.comptime.typed_by[te]; typed && len(v.parts) == 2 {
		add_use(w, at, v.parts[0], symbol_of_local(w, b))
		add_use(w, at + len(v.parts[0]) + 1, "Type", Symbol{kind = .Builtin, name = "Type", key = Sym_Key{"<builtin inline for.Type>", 0}})
		return
	}
	name := v.parts[0]
	parts := v.parts
	if len(parts) == 1 {
		for i := len(w.tparams) - 1; i >= 0; i -= 1 {
			if w.tparams[i].name != name do continue
			add_use(w, at, name, symbol_at(w, .Type_Parameter, name, w.tparams[i].at))
			return
		}
		if t, ok := c.prims[name]; ok {
			add_use(w, at, name, symbol_of_type(t.info))
			return
		}
	}
	info: ^Named_Info
	if len(parts) >= 2 {
		if pkg := qualifier_in_scope(name, te.pos, te.pos.offset + len(name), true); pkg != nil {
			add_use(w, at, name, symbol_of_qualifier(w, name, pkg, at))
			parts = parts[1:]
			name = parts[0]
			next, found := find_word(text, at + len(v.parts[0]), te.end, name)
			if !found do return
			at = next
			target, exists := pkg.types[name]
			if !exists do return
			info = target
		} else if under := namespaced_type(name, parts[1]); under != nil {
			// `fs.Info`: the namespace, then the type under it.
			add_use(w, at, name, symbol_of_type(c.prelude.types[name]))
			parts = parts[1:]
			name = parts[0]
			next, found := find_word(text, at + len(v.parts[0]), te.end, name)
			if !found do return
			at = next
			info = under
		}
	}
	if info == nil {
		found: bool
		info, found = type_in_scope(name, te.pos, te.pos.offset + len(name), true)
		if !found {
			if t, is_prim := c.prims[name]; is_prim do info = t.info
			else do return
		}
	}
	add_use(w, at, name, symbol_of_type(info), written = len(w.tparams) == 0 ? te : nil)
	if len(parts) >= 2 {
		variant_at, found := find_word(text, at + len(name), te.end, parts[1])
		if !found do return
		for variant, i in info.variants {
			if variant.name == parts[1] do add_use(w, variant_at, parts[1], symbol_of_variant(info, i))
		}
	}
}

@(private = "file")
walk_block :: proc(w: ^Walker, b: ^Block) {
	if b == nil do return
	for s in b.stmts do walk_stmt(w, s)
}

@(private = "file")
add_local_def :: proc(w: ^Walker, offset: int, name: string, binding: ^Binding, shorthand := Shorthand.None) {
	if name == "_" do return
	s := symbol_at(w, offset in w.params ? .Parameter : .Local, name, offset)
	s.binding = binding
	add_use(w, offset, name, s, is_def = true, shorthand = shorthand)
}

@(private = "file")
walk_stmt :: proc(w: ^Walker, s: ^Stmt) {
	if s == nil do return
	switch v in s.v {
	case Let_Stmt:
		walk_type(w, v.type)
		walk_expr(w, v.value)
		if let_pattern(v) != nil {
			walk_pattern(w, let_pattern(v))
		} else {
			add_local_def(w, v.name_pos.offset, v.name, c.bindings[s])
		}
		if let_err_name(v) != "" && v.otherwise != nil && v.value != nil {
			if at, ok := find_word(w.file.text, v.value.end, v.otherwise.pos.offset, let_err_name(v)); ok {
				w.moved[Moved_Key{s.pos.offset, let_err_name(v)}] = at
				add_local_def(w, at, let_err_name(v), c.bindings[rawptr(uintptr(s) + 1)])
			}
		}
		walk_block(w, v.otherwise)
	case Assign_Stmt:
		walk_expr(w, v.target)
		walk_expr(w, v.value)
	case Expr_Stmt:
		walk_expr(w, v.expr)
	case Return_Stmt:
		walk_expr(w, v.value)
	case Jump_Stmt:
	case While_Stmt:
		if v.let_name != "" && v.cond != nil {
			if at, ok := find_word(w.file.text, s.pos.offset, v.cond.pos.offset, v.let_name); ok {
				w.moved[Moved_Key{v.cond.pos.offset, v.let_name}] = at
				add_local_def(w, at, v.let_name, c.bindings[s])
			}
		}
		if v.pattern != nil do walk_pattern(w, v.pattern)
		walk_expr(w, v.cond)
		walk_block(w, v.body)
	case For_Stmt:
		if for_index_name(v) != "" do add_local_def(w, for_index_pos(v).offset, for_index_name(v), c.bindings[rawptr(uintptr(s) + 2)])
		add_local_def(w, v.name_pos.offset, v.name, c.bindings[s])
		if for_table(v) != nil {
			// The word `cases` isn't a name, so a function called that can still be renamed.
			append(&w.index.unnamed, Span{w.file, s.pos.offset, s.pos.offset + len("cases")})
			for column in for_table(v).columns do if column.type != nil do walk_type(w, column.type)
		}
		walk_expr(w, v.iterable)
		walk_block(w, v.body)
	case Defer_Stmt:
		walk_expr(w, v.expr)
	case Assert_Stmt:
		walk_expr(w, v.cond)
	case Scope_Stmt:
		add_local_def(w, v.name_pos.offset, v.name, c.bindings[s])
		walk_block(w, v.body)
	}
}

// A shorthand `T { x }` is both the field and a value, which is a name or `a.x`.
// A field `into` copied: the field of what's made, and the source's it's copied from, both at the word `into`. What the source is was walked
// where it's written, as the literal's `from`.
@(private = "file")
copied_by_into :: proc(w: ^Walker, f: Record_Field, info: ^Named_Info, variant: int) {
	add :: proc(w: ^Walker, offset: int, s: Symbol) {
		append(&w.index.uses, Use{symbol = s, file = w.file, path = path_key(w.file, offset), at = offset - part_start(w.file, offset), offset = offset, length = len("into"), shorthand = .Into_Copy})
	}
	if info != nil {
		if s, ok := symbol_of_field(info, variant, f.name); ok do add(w, f.pos.offset, s)
	}
	read, is_read := f.value.v.(Field_Expr)
	if !is_read || read.base.type == nil do return
	#partial switch from := prune(read.base.type); from.kind {
	case .Named:
		if s, ok := symbol_of_field(from.info, -1, read.name); ok do add(w, f.pos.offset, s)
	case .Variant:
		if s, ok := symbol_of_field(from.info, from.variant, read.name); ok do add(w, f.pos.offset, s)
	}
}

@(private = "file")
walk_record_fields :: proc(w: ^Walker, fields: []Record_Field, info: ^Named_Info, variant: int) {
	for f in fields {
		if f.from_default do continue
		if f.copied {
			copied_by_into(w, f, info, variant)
			continue
		}
		saved_at, saved_role, saved_from := w.value_at, w.value_role, w.value_from
		name_at := f.pos.offset
		role := Shorthand.None
		if f.value != nil && f.value.pos.offset == f.pos.offset {
			#partial switch value in f.value.v {
			case Ident:
				if value.name == f.name do role = .Record_Value
			case Field_Expr:
				if value.name == f.name {
					role = .Record_Path
					name_at = value.name_pos.offset
				}
			}
		}
		if info != nil {
			if s, ok := symbol_of_field(info, variant, f.name); ok {
				add_use(w, name_at, f.name, s, shorthand = role != .None ? .Record_Field : .None, insert_at = f.pos.offset)
			}
		}
		if role != .None {
			w.value_at, w.value_role, w.value_from = name_at, role, f.pos.offset
		}
		walk_expr(w, f.value)
		w.value_at, w.value_role, w.value_from = saved_at, saved_role, saved_from
	}
}

@(private = "file")
dot_name_at :: proc(w: ^Walker, e: ^Expr, name: string) -> int {
	at, ok := find_word(w.file.text, e.pos.offset + 1, e.end, name)
	return at if ok else -1
}

// `name`, `get`, `hasDefault`, `doc` and the rest of an `inline for`'s `f`, and `name`, `of`, `doc` and `isMember` of its `v`, which are the language's own.
@(private = "file")
field_of_inline_for :: proc(w: ^Walker, v: Field_Expr) -> bool {
	// `v.value.code`, what the variant `v.value` is has as `code`, as `v.code` is.
	if value, is_field := v.base.v.(Field_Expr); is_field && value.name == "value" {
		if local, is_local := value.base.res.(Res_Local); is_local && local.binding.comptime != nil && local.binding.comptime.is_variant {
			owner := local.binding.comptime.owner
			if owner != nil && (owner.kind == .Named || owner.kind == .Variant) {
				if s, ok := symbol_of_field(owner.info, -1, v.name); ok {
					add_use(w, v.name_pos.offset, v.name, s)
					return true
				}
			}
		}
	}
	local, is_local := v.base.res.(Res_Local)
	if !is_local || local.binding.comptime == nil do return false
	// A field is its path as a value, so `f.under(outer)` is `FieldPath`'s.
	if m, is_path := c.prelude.types["FieldPath"].methods[v.name]; is_path && !local.binding.comptime.is_variant {
		add_use(w, v.name_pos.offset, v.name, symbol_of_fn(m))
		return true
	}
	// `v.value`, and `v.code` of a union whose variants each have a `code`.
	if local.binding.comptime.is_variant && v.name != "name" && v.name != "of" && v.name != "doc" && v.name != "isMember" {
		if v.name == "value" {
			add_use(w, v.name_pos.offset, v.name, Symbol{kind = .Builtin, name = v.name, key = Sym_Key{"<builtin inline for.value>", 0}})
			return true
		}
		owner := local.binding.comptime.owner
		if owner != nil && (owner.kind == .Named || owner.kind == .Variant) {
			if s, ok := symbol_of_field(owner.info, -1, v.name); ok {
				add_use(w, v.name_pos.offset, v.name, s)
				return true
			}
		}
		// Over a type parameter's variants, it's what each type the function is made for has, and no one thing here.
		if owner == nil || owner.kind == .Param {
			append(&w.index.unnamed, Span{w.file, v.name_pos.offset, v.name_pos.offset + len(v.name)})
			return true
		}
		return false
	}
	switch v.name {
	case "name", "get", "of", "hasDefault", "default", "doc", "defaultIsLiteral", "readOnly", "isMember":
	case: return false
	}
	add_use(w, v.name_pos.offset, v.name, Symbol{kind = .Builtin, name = v.name, key = Sym_Key{fmt.aprintf("<builtin inline for.%s>", v.name), 0}})
	return true
}

// A member of `parts[i]` in a template as it's written, where the value is every field's at once and has no one type. The word names
// something of each field's type, which isn't known until the template is made for a type, so it's no one thing's name here.
@(private = "file")
of_a_held_value :: proc(w: ^Walker, v: Field_Expr, at: int) -> bool {
	index, is_index := v.base.v.(Index_Expr)
	if !is_index do return false
	local, is_local := index.base.res.(Res_Local)
	if !is_local || local.binding.each_held == nil || !local.binding.each_held.abstract do return false
	append(&w.index.unnamed, Span{w.file, at, at + len(v.name)})
	return true
}

@(private = "file")
walk_callee :: proc(w: ^Walker, e: ^Expr, v: Call) {
	callee := v.callee
	if callee == nil do return
	#partial switch target in callee.v {
	case Ident:
		#partial switch res in e.res {
		case Res_Call:
			add_use(w, callee.pos.offset, target.name, symbol_of_fn(res.f), expr = e)
			return
		case Res_Variant_Call:
			add_use(w, callee.pos.offset, target.name, symbol_of_variant(res.info, res.index), expr = e)
			return
		case Res_Conversion:
			add_use(w, callee.pos.offset, target.name, symbol_of_type(res.info), expr = e)
			return
		}
		// A call that failed before it found out what it was calling.
		if callee.res == nil && callee.type == nil {
			if f, ok := fn_in_scope(target.name, callee.pos, callee.end, true); ok {
				add_use(w, callee.pos.offset, target.name, symbol_of_fn(f), expr = e)
				return
			}
			if info, ok := type_in_scope(target.name, callee.pos, callee.end, true); ok {
				add_use(w, callee.pos.offset, target.name, symbol_of_type(info), expr = e)
				return
			}
		}
		walk_expr(w, callee)
	case Dot_Name:
		if res, ok := e.res.(Res_Variant_Call); ok {
			add_use(w, dot_name_at(w, callee, target.name), target.name, symbol_of_variant(res.info, res.index), expr = e)
		}
	case Field_Expr:
		at := target.name_pos.offset
		is_value := target.base != nil && target.base.type != nil
		pkg: ^Package
		info: ^Named_Info
		if is_value {
			walk_expr(w, target.base)
		} else {
			pkg, info = walk_qualifier(w, target.base)
		}
		if field_of_inline_for(w, target) do return
		if is_value && of_a_held_value(w, target, at) do return
		#partial switch res in e.res {
		case Res_Call:
			// `status.code`, which calls what's made for it.
			if res.f.owner != nil && strings.has_prefix(res.f.name, "$value_") {
				name := res.f.name[len("$value_"):]
				s, _ := symbol_of_field(res.f.owner, -1, name)
				add_use(w, at, name, s, expr = e)
				return
			}
			add_use(w, at, target.name, symbol_of_fn(res.f), expr = e)
			return
		case Res_Variant_Call:
			add_use(w, at, target.name, symbol_of_variant(res.info, res.index), expr = e)
			return
		case Res_Conversion:
			add_use(w, at, target.name, symbol_of_type(res.info), expr = e)
			return
		}
		if is_value {
			if m := method_on_type(read_as(w, target.base.type), target.name); m != nil {
				add_use(w, at, target.name, symbol_of_fn(m), expr = e)
			} else if s, ok := field_on_type(read_as(w, target.base.type), target.name); ok {
				add_use(w, at, target.name, s, expr = e)
			} else if target.name == w.has_method {
				add_use(w, at, target.name, Symbol{kind = .Builtin, name = target.name, key = Sym_Key{"<builtin match type has>", 0}}, expr = e)
			}
		} else if pkg == nil && info == nil && target.name == w.has_method {
			// `make` in `T.make()`, in a `has make` arm: what the arm asks the type for, whichever type it turns out to be.
			add_use(w, at, target.name, Symbol{kind = .Builtin, name = target.name, key = Sym_Key{"<builtin match type has>", 0}}, expr = e)
		} else {
			add_member_of_qualifier(w, target, pkg, info, e)
		}
	case:
		walk_expr(w, callee)
	}
}

@(private = "file")
walk_expr :: proc(w: ^Walker, e: ^Expr) {
	if e == nil do return
	if e.type != nil do append(&w.index.exprs, Typed_Expr{w.file, e})
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit:
	case String_Lit:
		// `Db.sql { unique users (email) }` uses `Db`.
		if v.name != nil do walk_qualifier(w, v.name.receiver)
		for part in v.parts do walk_expr(w, part)
	case List_Lit:
		for item in v.items do walk_expr(w, item)
	case Ident:
		#partial switch res in e.res {
		case Res_Local:
			add_use(w, e.pos.offset, v.name, symbol_of_local(w, res.binding), expr = e)
		case Res_Const:
			add_use(w, e.pos.offset, v.name, symbol_of_const(w, res.binding), expr = e)
		case Res_Fn:
			add_use(w, e.pos.offset, v.name, symbol_of_fn(res.f), expr = e)
		case Res_Unit:
			add_use(w, e.pos.offset, v.name, symbol_of_variant(res.info, res.index), expr = e)
		case:
			// What couldn't be a value is reported as such, and it's still that name: `T` in `T.make()` is the function's type parameter.
			if i := tparam_named(w, v.name); i >= 0 {
				add_use(w, e.pos.offset, v.name, symbol_at(w, .Type_Parameter, v.name, w.tparams[i].at))
			} else if info, ok := type_in_scope(v.name, e.pos, e.end, true); ok {
				add_use(w, e.pos.offset, v.name, symbol_of_type(info), expr = e)
			} else if pkg := qualifier_in_scope(v.name, e.pos, e.end, true); pkg != nil {
				add_use(w, e.pos.offset, v.name, symbol_of_qualifier(w, v.name, pkg, e.pos.offset), expr = e)
			}
		}
	case Field_Expr:
		walk_field(w, e, v)
	case Dot_Name:
		if res, ok := e.res.(Res_Unit); ok {
			add_use(w, dot_name_at(w, e, v.name), v.name, symbol_of_variant(res.info, res.index), expr = e)
		}
	case Call:
		walk_callee(w, e, v)
		for t in v.type_args do walk_type(w, t)
		for written in call_type_arg_names(v) {
			if written.name == "" do continue
			if res, ok := e.res.(Res_Call); ok && res.f != nil do add_type_param_use(w, written, res.f)
			// `Pair.Both<B = Shape, A = int>(...)`, whose names are its type's.
			if res, ok := e.res.(Res_Variant_Call); ok && res.info != nil && res.info.type_decl != nil && res.info.pkg != nil {
				for p in res.info.type_decl.params {
					if p.name != written.name do continue
					s := Symbol{kind = .Type_Parameter, name = p.name, variant = -1}
					set_def(&s, res.info.pkg.file, p.pos.offset, len(p.name))
					add_use(w, written.pos.offset, p.name, s)
				}
			}
		}
		for arg in v.args {
			if arg.name != "" {
				if res, ok := e.res.(Res_Call); ok && res.f != nil do add_param_use(w, arg, res.f)
			}
			walk_expr(w, arg.value)
		}
		walk_expr(w, call_trailing(v))
	case Record_Lit:
		for t in record_type_args(v) do walk_type(w, t)
		// `T { inline for f in fieldsOf<T>() { f: value } }`, and `(inline for ...)`: the loop's names, what it's over and its value.
		if each := each_of(e); each != nil {
			target: Ident
			is_name := false
			written := v.target
			if written != nil do target, is_name = written.v.(Ident)
			if is_name {
				known := false
				for i := len(w.tparams) - 1; i >= 0 && !known; i -= 1 {
					if w.tparams[i].name != target.name do continue
					add_use(w, written.pos.offset, target.name, symbol_at(w, .Type_Parameter, target.name, w.tparams[i].at))
					known = true
				}
				if !known do walk_record_target(w, e, Record_Lit{target = written})
			}
			if each.index_name != "" do add_local_def(w, each.index_pos.offset, each.index_name, c.bindings[rawptr(uintptr(each) + 2)])
			add_local_def(w, each.name_pos.offset, each.name, c.bindings[each])
			walk_expr(w, each.iterable)
			if b := c.bindings[each]; b != nil && !each.held && v.fields[0].name == each.name do add_use(w, each.field_pos.offset, each.name, symbol_of_local(w, b))
			walk_expr(w, v.fields[0].value)
			return
		}
		if path := record_path(v); path != nil {
			walk_path(w, path)
			return
		}
		walk_expr(w, record_from(v))
		info, variant := walk_record_target(w, e, v)
		walk_record_fields(w, v.fields, info, variant)
	case Path_Expr:
		// One that checking never reached, as after an error before it.
		unchecked := v
		walk_path(w, &unchecked)
	case Into_Expr:
		// One that checking never reached; one it did is a literal by now.
		walk_expr(w, v.base)
		walk_expr(w, v.literal)
	case With_Expr:
		walk_expr(w, v.base)
		info: ^Named_Info
		variant := -1
		if v.base != nil && v.base.type != nil {
			base := prune(v.base.type)
			if base.kind == .Named || base.kind == .Variant do info = base.info
			if base.kind == .Variant do variant = base.variant
		}
		walk_record_fields(w, v.fields, info, variant)
	case Lambda:
		res, has_res := e.res.(Res_Lambda)
		for p, i in v.params {
			binding: ^Binding
			if has_res && i < len(res.params) do binding = res.params[i]
			add_local_def(w, p.pos.offset, p.name, binding)
			walk_type(w, p.type)
		}
		walk_type(w, v.ret)
		walk_expr(w, v.body)
	case Binary:
		walk_expr(w, v.left)
		walk_expr(w, v.right)
	case Unary:
		walk_expr(w, v.value)
	case Try_Expr:
		walk_expr(w, v.value)
	case If_Expr:
		if v.let_name != "" do add_local_def(w, if_let_pos(v).offset, v.let_name, c.bindings[e])
		walk_expr(w, v.cond)
		for clause in if_clauses(v) {
			if clause.pattern != nil do walk_pattern(w, clause.pattern)
			walk_expr(w, clause.value)
		}
		walk_block(w, v.then)
		walk_expr(w, v.otherwise)
	case Match_Expr:
		walk_expr(w, v.subject)
		for arm in v.arms {
			walk_pattern(w, arm.pattern)
			walk_expr(w, arm.guard)
			walk_expr(w, arm.body)
		}
	case Match_Type:
		walk_type(w, v.subject)
		for arm in v.arms {
			walk_type(w, arm.type)
			// `has toWire` names a method of whatever type it's asked of, so it's the language's own.
			if arm.name != "" do add_use(w, arm.name_pos.offset, arm.name, Symbol{kind = .Builtin, name = arm.name, key = Sym_Key{"<builtin match type has>", 0}})
			walk_expr(w, arm.guard)
			saved, saved_taken, saved_as := w.has_method, w.taken, w.taken_as
			if arm.kind == .Has do w.has_method = arm.name
			if arm.taken != nil do w.taken, w.taken_as = arm.taken, arm.taken_as
			walk_expr(w, arm.body)
			w.has_method, w.taken, w.taken_as = saved, saved_taken, saved_as
		}
	case Is_Expr:
		walk_expr(w, v.value)
		walk_pattern(w, v.pattern)
	case Block_Expr:
		walk_block(w, v.block)
	case Range_Expr:
		walk_expr(w, v.from)
		walk_expr(w, v.to)
	case Index_Expr:
		walk_expr(w, v.base)
		walk_expr(w, v.index)
	}
}

// `@Order.lines[i].quantity`: the type it starts from, each step as the field it names, and what's in the brackets. Hover on a step says what
// the path is so far.
@(private = "file")
walk_path :: proc(w: ^Walker, v: ^Path_Expr) {
	walk_type(w, v.root)
	for s in v.steps {
		if s.index != nil {
			walk_expr(w, s.index)
			continue
		}
		if s.owner == nil do continue
		if sym, ok := symbol_of_field(s.owner, s.variant, s.name); ok {
			add_use(w, s.pos.offset, s.name, sym, expr = s.so_far)
		} else if s.owner.kind == .Union {
			// A union's `type`, which says which variant it is, and a variant's one unnamed value, which are where a union has them on the wire.
			add_use(w, s.pos.offset, s.name, Symbol{kind = .Builtin, name = s.name, info = s.owner, key = Sym_Key{fmt.aprintf("<builtin union %s>", s.name), 0}}, expr = s.so_far)
		}
	}
}

@(private = "file")
add_param_use :: proc(w: ^Walker, arg: Call_Arg, f: ^Fn_Info) {
	for a in f.decl.args {
		if a.name != arg.name do continue
		s := Symbol{kind = .Parameter, name = a.name, fn = f, variant = -1}
		file := f.pkg.file
		if source, merged := merged_sources[f.decl]; merged do file = source
		set_def(&s, file, a.pos.offset, len(a.name))
		add_use(w, arg.pos.offset, arg.name, s)
		return
	}
}

@(private = "file")
add_type_param_use :: proc(w: ^Walker, written: Type_Arg_Name, f: ^Fn_Info) {
	for p in f.decl.params {
		if p.name != written.name do continue
		s := Symbol{kind = .Type_Parameter, name = p.name, variant = -1}
		file := f.pkg.file
		if source, merged := merged_sources[f.decl]; merged do file = source
		set_def(&s, file, p.pos.offset, len(p.name))
		add_use(w, written.pos.offset, p.name, s)
		return
	}
}

@(private = "file")
walk_field :: proc(w: ^Walker, e: ^Expr, v: Field_Expr) {
	at := v.name_pos.offset
	// `fieldsOf<T>().length`, which is the language's own.
	if written, _ := comptime_header(v.base); written != nil && v.name == "length" {
		walk_expr(w, v.base)
		add_use(w, at, v.name, Symbol{kind = .Builtin, name = v.name, key = Sym_Key{"<builtin fieldsOf.length>", 0}})
		return
	}
	// Resolved as a value, or else it's a package or a type.
	if v.base != nil && v.base.type != nil {
		walk_expr(w, v.base)
		if field_of_inline_for(w, v) do return
		if of_a_held_value(w, v, at) do return
		#partial switch res in e.res {
		case Res_Fn:
			add_use(w, at, v.name, symbol_of_fn(res.f), expr = e)
			return
		}
		if s, ok := field_on_type(read_as(w, v.base.type), v.name); ok {
			add_use(w, at, v.name, s, expr = e)
		} else if m := method_on_type(read_as(w, v.base.type), v.name); m != nil {
			add_use(w, at, v.name, symbol_of_fn(m), expr = e)
		}
		return
	}
	pkg, info := walk_qualifier(w, v.base)
	#partial switch res in e.res {
	case Res_Const:
		add_use(w, at, v.name, symbol_of_const(w, res.binding), expr = e)
	case Res_Fn:
		add_use(w, at, v.name, symbol_of_fn(res.f), expr = e)
	case Res_Unit:
		add_use(w, at, v.name, symbol_of_variant(res.info, res.index), expr = e)
	case:
		add_member_of_qualifier(w, v, pkg, info, e)
	}
}

@(private = "file")
walk_record_target :: proc(w: ^Walker, e: ^Expr, v: Record_Lit) -> (^Named_Info, int) {
	info: ^Named_Info
	variant := -1
	if res, ok := e.res.(Res_Record); ok {
		info, variant = res.info, res.variant
	}
	if v.target == nil do return info, variant
	#partial switch target in v.target.v {
	case Ident:
		if info == nil {
			if found, ok := type_in_scope(target.name, v.target.pos, v.target.end, true); ok do info = found
		}
		if info != nil do add_use(w, v.target.pos.offset, target.name, symbol_of_type(info))
	case Dot_Name:
		if info != nil && variant >= 0 do add_use(w, dot_name_at(w, v.target, target.name), target.name, symbol_of_variant(info, variant))
	case Field_Expr:
		pkg, owner := walk_qualifier(w, target.base)
		if info == nil do info = owner
		if pkg != nil {
			if found, ok := pkg.types[target.name]; ok {
				if info == nil do info = found
				add_use(w, target.name_pos.offset, target.name, symbol_of_type(found))
			}
		} else if info != nil {
			for candidate, i in info.variants {
				if candidate.name == target.name {
					variant = i
					add_use(w, target.name_pos.offset, target.name, symbol_of_variant(info, i))
				}
			}
		}
	}
	return info, variant
}

@(private = "file")
walk_pattern :: proc(w: ^Walker, p: ^Pattern) {
	if p == nil do return
	switch v in p.v {
	case Pat_Wild:
	case Pat_Bind:
		add_local_def(w, p.pos.offset, v.name, c.bindings[p])
	case Pat_Lit:
		walk_expr(w, v.value)
	case Pat_Typed:
		if v.name != "_" do add_local_def(w, p.pos.offset, v.name, c.bindings[p])
		if v.type != nil do walk_type(w, v.type)
	case Pat_Range:
		walk_expr(w, v.from)
		walk_expr(w, v.to)
	case Pat_Alt:
		// Every option binds the same names, which are one name to whoever reads them.
		first: map[string]int
		defer delete(first)
		for option, i in v.options {
			before := len(w.index.uses)
			walk_pattern(w, option)
			for use in w.index.uses[before:] {
				if !use.is_def || use.symbol.kind != .Local do continue
				if i == 0 {
					first[use.symbol.name] = use.offset
				} else if canonical, shared := first[use.symbol.name]; shared {
					w.moved[Moved_Key{use.offset, use.symbol.name}] = canonical
				}
			}
			if i > 0 {
				for &use in w.index.uses[before:] {
					if use.is_def && use.symbol.kind == .Local {
						if canonical, shared := first[use.symbol.name]; shared {
							use.symbol.key = Sym_Key{use.path, canonical - part_start(w.file, canonical)}
							use.symbol.def_at = canonical
							use.is_def = false
						}
					}
				}
			}
		}
	case Pat_Ctor:
		walk_ctor(w, p, v)
	}
}

@(private = "file")
walk_ctor :: proc(w: ^Walker, p: ^Pattern, v: Pat_Ctor) {
	text := w.file.text
	info := v.info
	variant := -1
	if len(v.parts) > 0 {
		name := v.parts[len(v.parts) - 1]
		// The names in front of the last are packages and types.
		at := p.pos.offset
		if v.dotted {
			at, _ = find_word(text, p.pos.offset + 1, p.end, name)
		}
		prefix_pkg: ^Package
		namespace: ^Named_Info // `fs` in `fs.Kind.Dir`
		for part, i in v.parts[:len(v.parts) - 1] {
			if i == 0 {
				prefix_pkg = qualifier_in_scope(part, p.pos, p.pos.offset, true)
				if prefix_pkg != nil {
					add_use(w, at, part, symbol_of_qualifier(w, part, prefix_pkg, at))
				} else if found, ok := type_in_scope(part, p.pos, p.pos.offset + len(part), true); ok {
					add_use(w, at, part, symbol_of_type(found))
					if is_namespace_type(found) {
						namespace = found
					} else if info == nil {
						info = found
					}
				}
			} else if prefix_pkg != nil {
				if found, ok := prefix_pkg.types[part]; ok {
					add_use(w, at, part, symbol_of_type(found))
					if info == nil do info = found
				}
			} else if namespace != nil {
				if found := namespaced_type(namespace.name, part); found != nil {
					add_use(w, at, part, symbol_of_type(found))
					if info == nil do info = found
				}
			}
			next, found := find_word(text, at + len(part), p.end, v.parts[i + 1])
			if !found do break
			at = next
		}
		if info == nil && namespace != nil do info = namespaced_type(namespace.name, name) // `fs.Info { ... }`
		if info == nil && !v.dotted {
			if found, ok := type_in_scope(name, p.pos, p.pos.offset + len(name), true); ok do info = found
		}
		if info != nil {
			for candidate, i in info.variants {
				if candidate.name == name do variant = i
			}
			if v.written != "" {
				// An alias, which the checker made its type's name: the word is the alias's.
				if alias, ok := type_in_scope(v.written, p.pos, p.pos.offset + len(v.written), true); ok do add_use(w, at, v.written, symbol_of_type(alias))
			} else if variant >= 0 {
				add_use(w, at, name, symbol_of_variant(info, variant))
			} else {
				add_use(w, at, name, symbol_of_type(info))
			}
		}
	}
	for a in v.args do walk_pattern(w, a)
	for &f in v.fields {
		positional := f.pattern != nil && f.pattern.pos.offset == f.pos.offset
		if f.pattern != nil {
			if !positional && info != nil {
				if s, ok := symbol_of_field(info, variant, f.name); ok do add_use(w, f.pos.offset, f.name, s)
			}
			walk_pattern(w, f.pattern)
			continue
		}
		field_found := false
		if info != nil {
			if s, ok := symbol_of_field(info, variant, f.name); ok {
				add_use(w, f.pos.offset, f.name, s, shorthand = .Pattern_Field, insert_at = f.pos.offset)
				field_found = true
			}
		}
		add_local_def(w, f.pos.offset, f.name, c.bindings[&f], shorthand = field_found ? .Pattern_Name : .None)
	}
}

@(private = "file")
walk_params :: proc(w: ^Walker, params: []Type_Param_Decl) {
	for p in params {
		append(&w.tparams, Tparam{p.name, p.pos.offset})
		add_use(w, p.pos.offset, p.name, symbol_at(w, .Type_Parameter, p.name, p.pos.offset), is_def = true)
		for b in p.bounds do walk_type(w, b) // `T: Ord + Shown`
		walk_type(w, p.default)
	}
}

// The parameters of a method's type are in scope in it, and are declared with the type.
@(private = "file")
owner_params :: proc(w: ^Walker, owner: string) {
	info, ok := w.pkg.types[owner]
	if !ok do return
	params: []Type_Param_Decl
	if info.type_decl != nil do params = info.type_decl.params
	if info.iface_decl != nil do params = info.iface_decl.params
	for p in params do append(&w.tparams, Tparam{p.name, p.pos.offset})
}

@(private = "file")
find_declared_fn :: proc(pkg: ^Package, d: ^Fn_Decl) -> ^Fn_Info {
	if d.owner == "" {
		f := pkg.fns[d.name]
		return f if f != nil && f.decl == d else nil
	}
	if info, ok := pkg.types[d.owner]; ok {
		f := info.methods[d.name]
		return f if f != nil && f.decl == d else nil
	}
	if t, ok := c.prims[d.owner]; ok {
		f := t.info.methods[d.name]
		return f if f != nil && f.decl == d else nil
	}
	return nil
}

@(private = "file")
walk_fn :: proc(w: ^Walker, d: ^Fn_Decl, f: ^Fn_Info, body_of: ^Fn_Info = nil) {
	base := len(w.tparams)
	defer resize(&w.tparams, base)
	generated_rule := strings.has_prefix(d.name, "$where_")
	if !generated_rule {
		if d.owner != "" && d.default_of == nil {
			owner_params(w, d.owner)
			if info, ok := w.pkg.types[d.owner]; ok {
				add_use(w, d.pos.offset, d.owner, symbol_of_type(info))
			} else if t, is_prim := c.prims[d.owner]; is_prim {
				add_use(w, d.pos.offset, d.owner, symbol_of_type(t.info))
			}
		}
		name_at := d.end - len(d.name)
		s: Symbol
		if f != nil {
			s = symbol_of_fn(f)
		} else {
			// One declared twice, or on a type that doesn't exist, is still something to look at.
			s = symbol_at(w, d.owner != "" ? .Method : .Function, d.name, name_at)
		}
		add_use(w, name_at, d.name, s, is_def = true)
		walk_params(w, d.params)
		for a in d.args {
			w.params[a.pos.offset] = true
			binding: ^Binding
			// An interface's default has the method's parameters as its own names.
			if checked := body_of != nil ? body_of : f; checked != nil {
				for bound in checked.bindings {
					if bound != nil && bound.pos.offset == a.pos.offset do binding = bound
				}
			}
			add_local_def(w, a.pos.offset, a.name, binding)
			walk_type(w, a.type)
			walk_expr(w, a.default)
		}
		if sig := d.c_sig; sig != nil {
			// What a caller doesn't pass has a name only C's header cares for, and so has what a length is of. `frees sqlite3_free` names a C
			// function, as a call to it would.
			frees :: proc(w: ^Walker, named: Token, f: ^Fn_Info) {
				if named.text == "" do return
				if f != nil do add_use(w, named.pos.offset, named.text, symbol_of_fn(f))
				else do append(&w.index.unnamed, Span{w.file, named.pos.offset, named.pos.offset + len(named.text)})
			}
			for p in sig.params {
				if p.arg < 0 {
					append(&w.index.unnamed, Span{w.file, p.pos.offset, p.pos.offset + len(p.name)})
					walk_type(w, p.type)
				}
				if p.length_of.text != "" do append(&w.index.unnamed, Span{w.file, p.length_of.pos.offset, p.length_of.pos.offset + len(p.length_of.text)})
				frees(w, p.frees, p.frees_fn)
			}
			frees(w, sig.frees, sig.frees_fn)
			if sig.ret != nil do walk_type(w, sig.ret)
		} else {
			walk_type(w, d.ret)
		}
		if d.fixture_provides != nil do walk_type(w, d.fixture_provides)
	}
	if d.body != nil {
		from := d.pos.offset
		if !generated_rule && d.body.end > from do append(&w.index.bodies, Span{w.file, from, d.body.end})
	}
	walk_block(w, d.body)
}

walk_package :: proc(index: ^Index, pkg: ^Package) {
	if pkg == nil || pkg.ast == nil do return
	append(&index.packages, pkg)
	saved_pkg, saved_file := c.pkg, c.file
	defer c.pkg, c.file = saved_pkg, saved_file
	c.pkg, c.file = pkg, pkg.file
	w := Walker {
		index    = index,
		pkg      = pkg,
		file     = pkg.file,
		value_at = -1,
	}
	ast := pkg.ast
	// Room for a name in every 10 bytes, where programs have one in 11 to 25. The list is the largest thing here, and growing it copies it.
	reserve(&index.uses, len(index.uses) + len(pkg.file.text) / 10)
	for d, i in ast.imports {
		key := Import_Key{part_start(pkg.file, d.pos.offset), d.alias != "" ? d.alias : d.path[strings.last_index_byte(d.path, '/') + 1:]}
		if key not_in w.imports do w.imports[key] = i
	}
	for &d in ast.imports do walk_import(&w, &d)
	for d in ast.sql.bindings {
		append(&index.unnamed, Span{pkg.file, d.pos.offset, d.type_pos.offset})
		// A pair's parts and columns, as `{ amount: price }`, name what the type and the schema say.
		if d.type_end < d.end do append(&index.unnamed, Span{pkg.file, d.type_end, d.end})
	}
	for q in ast.sql.queries {
		for w in q.words do append(&index.unnamed, Span{pkg.file, w[0], w[0] + w[1]})
	}
	for d in ast.types {
		if d.pos.offset < 0 do continue
		if _, merged := merged_sources[d]; merged do continue
		walk_type_decl(&w, d)
	}
	// `schema Orders "db/orders"` declares `Orders`, whose type is generated, and each later `schema Orders` declares it again.
	for schema in ast.sql.schemas {
		if schema.name == "" do continue
		info := pkg.types[schema.name]
		add_use(&w, schema.name_pos.offset, schema.name, info != nil ? symbol_of_type(info) : symbol_at(&w, .Type, schema.name, schema.name_pos.offset), is_def = info != nil && info.type_decl != nil && info.type_decl.pos.offset == schema.name_pos.offset)
	}
	for d in ast.interfaces {
		info := pkg.types[d.name]
		add_use(&w, d.pos.offset, d.name, info != nil && info.iface_decl == d ? symbol_of_type(info) : symbol_at(&w, .Type, d.name, d.pos.offset), is_def = true)
		base := len(w.tparams)
		walk_params(&w, d.params)
		for te in d.asks do walk_type(&w, te)
		for te in d.listed do walk_type(&w, te)
		for m in d.methods {
			var_f: ^Fn_Info
			if info != nil && info.iface_decl == d do var_f = info.methods[m.name]
			// A default is walked as the method it's the body of, so its names are found and what it uses is used.
			if m.default != nil {
				walk_fn(&w, m.default, var_f, info != nil && info.iface_decl == d ? info.method_defaults[m.name] : nil)
			} else {
				walk_fn(&w, m, var_f)
			}
		}
		resize(&w.tparams, base)
	}
	for d in ast.fns {
		if _, merged := merged_sources[d]; merged do continue
		if d.is_generated || d.default_of != nil do continue
		walk_fn(&w, d, find_declared_fn(pkg, d))
	}
	for d in ast.consts {
		name_at := d.end - len(d.name)
		s := symbol_at(&w, .Constant, d.name, name_at)
		if b := pkg.consts[d.name]; b != nil && d.owner == "" do s.binding = b
		add_use(&w, name_at, d.name, s, is_def = true)
		if d.owner != "" {
			if info, ok := type_in_scope(d.owner, d.pos, d.end, true); ok do add_use(&w, d.pos.offset, d.owner, symbol_of_type(info))
		}
		walk_type(&w, d.type)
		walk_expr(&w, d.value)
	}
	// A step is known by its sentence, and a line of a `.feature` file that it runs is a use of it. Neither is a name in the text, so
	// they're put in as they are, and not through `add_use`, which looks for one.
	step_symbols := make(map[^Step_Decl]Symbol, context.temp_allocator)
	for s in ast.steps {
		f := find_declared_fn(pkg, s.fn)
		if f == nil do continue
		symbol := Symbol{kind = .Function, name = s.fn.shown_as, fn = f, variant = -1}
		set_def(&symbol, pkg.file, s.pos.offset + 1, len(s.sentence))
		step_symbols[s] = symbol
		append(&index.uses, Use{symbol = symbol, file = pkg.file, path = path_key(pkg.file, symbol.def_at), at = symbol.def_at - part_start(pkg.file, symbol.def_at), offset = symbol.def_at, length = symbol.def_len, is_def = true})
	}
	step_lines_seen := make(map[int]bool, context.temp_allocator)
	for line in pkg.step_lines {
		symbol, known := step_symbols[line.step]
		if !known || step_lines_seen[line.offset] do continue
		step_lines_seen[line.offset] = true
		append(&index.uses, Use{symbol = symbol, file = pkg.file, path = path_key(pkg.file, line.offset), at = line.offset - part_start(pkg.file, line.offset), offset = line.offset, length = line.length})
	}
	for d in ast.tests {
		if d.body != nil do append(&index.bodies, Span{pkg.file, d.pos.offset, d.body.end})
		if d.timeout_value != nil do walk_expr(&w, d.timeout_value)
		walk_block(&w, d.body)
	}
	for d in ast.sql.bindings {
		if d.list != nil {
			walk_type(&w, d.list)
			continue
		}
		// `money.Currency` is the type after the package's name.
		name, at := d.type, d.type_pos.offset
		if dot := strings.index_byte(name, '.'); dot >= 0 {
			for imports in pkg.imports {
				for q in imports.qualified do if q.name == name[:dot] && q.pkg != nil {
					if info := q.pkg.types[name[dot + 1:]]; info != nil do add_use(&w, at + dot + 1, name[dot + 1:], symbol_of_type(info))
				}
			}
			continue
		}
		if info, ok := type_in_scope(name, d.pos, d.end, true); ok do add_use(&w, at, name, symbol_of_type(info))
	}
	for q in ast.sql.queries do walk_query(&w, q)
}

// Something that only has its place to go on.
@(private = "file")
symbol_at :: proc(w: ^Walker, kind: Sym_Kind, name: string, offset: int) -> Symbol {
	s := Symbol{kind = kind, name = name, variant = -1}
	s.def_file, s.def_at, s.def_len = w.file, offset, len(name)
	s.key = Sym_Key{path_key(w.file, offset), offset - part_start(w.file, offset)}
	return s
}

// `db.sql<User> { ... }` names a type, and `${x}` written twice in a query was only parsed once, so what the first means holds for the rest.
@(private = "file")
walk_query :: proc(w: ^Walker, q: ^Sql_Query) {
	text := w.file.text
	if q.target != "" {
		start := max(q.pos.offset - len(q.target) - 32, 0)
		if open := strings.last_index_byte(text[start:q.pos.offset], '<'); open >= 0 {
			if at, ok := find_word(text, start + open, q.pos.offset, q.target); ok {
				if info, found := type_in_scope(q.target, q.pos, q.end, true); found do add_use(w, at, q.target, symbol_of_type(info))
			}
		}
	}
	// `items.map(...)` directly in a query has no call to `map` once it's read as what it maps, and it's a `List`'s if it checked.
	if q.batch != nil && q.batch.map_at > 0 && q.batch.rows.type != nil {
		rows := prune(q.batch.rows.type)
		if rows.kind == .Named && rows.info == list_info {
			if m, ok := list_info.methods["map"]; ok do add_use(w, q.batch.map_at, "map", symbol_of_fn(m))
		}
	}
	first_of_number: map[int]Sql_Placeholder
	defer delete(first_of_number)
	for ph in q.placeholders {
		if q.batch != nil && ph.number == q.batch.first do continue
		first, seen := first_of_number[ph.number]
		if !seen {
			first_of_number[ph.number] = ph
			continue
		}
		// One `${...}` that the SQL reads more than once, as `set ${patch}` into a column of JSON does, is in one place, whose uses are there.
		if ph.source == first.source do continue
		// The same text, trimmed the same, somewhere else.
		first_inner := skip_spaces(text, first.source + 2)
		this_inner := skip_spaces(text, ph.source + 2)
		delta := this_inner - first_inner
		count := len(w.index.uses)
		for i in 0 ..< count {
			use := w.index.uses[i]
			if use.file != w.file || use.offset < first.source || use.offset >= first.source_end do continue
			moved := use
			moved.offset += delta
			moved.at += delta
			if word_at(text, moved.offset, use.symbol.name) do append(&w.index.uses, moved)
		}
	}
}

@(private = "file")
skip_spaces :: proc(text: string, from: int) -> int {
	i := from
	for i < len(text) && (text[i] == ' ' || text[i] == '\t' || text[i] == '\n' || text[i] == '\r') do i += 1
	return i
}

@(private = "file")
walk_type_decl :: proc(w: ^Walker, d: ^Type_Decl) {
	info := w.pkg.types[d.name]
	own := info != nil && info.type_decl == d
	add_use(w, d.pos.offset, d.name, own ? symbol_of_type(info) : symbol_at(w, .Type, d.name, d.pos.offset), is_def = true)
	base := len(w.tparams)
	defer resize(&w.tparams, base)
	walk_params(w, d.params)
	for t in d.conforms do walk_type(w, t)
	field_defs :: proc(w: ^Walker, fields: []Field_Decl, info: ^Named_Info, own: bool, variant: int) {
		for f in fields {
			s: Symbol
			ok := false
			if own do s, ok = symbol_of_field(info, variant, f.name)
			if !ok do s = symbol_at(w, .Field, f.name, f.pos.offset)
			add_use(w, f.pos.offset, f.name, s, is_def = true)
			walk_type(w, f.type)
			walk_expr(w, f.default)
		}
	}
	// A view's or change's fields are where it lists them, and their types are worked out, so there's nothing written to walk but what it's
	// of and what a field goes through. A name alone there is two things, as `{ x }` in a literal is: the field it declares, and the field or
	// method of what it's of that it's made from.
	if d.derived != nil {
		walk_type(w, d.derived.of)
		of: ^Named_Info
		if d.derived.target != nil do of = d.derived.target_info != nil ? d.derived.target_info : w.pkg.types[d.derived.target.name]
		for item in d.derived.items {
			s: Symbol
			ok := false
			if own do s, ok = symbol_of_field(info, -1, item.name)
			if !ok do s = symbol_at(w, .Field, item.name, item.pos.offset)
			// Fields first, as making it looks them up, and a change lists only fields.
			member: Symbol
			has_member := false
			if of != nil {
				member, has_member = symbol_of_field(of, -1, item.from)
				if !has_member && !d.derived.changes {
					if method, is_method := of.methods[item.from]; is_method && !method.decl.is_generated do member, has_member = symbol_of_fn(method), true
				}
			}
			bare := item.from_pos.line == 0
			through_end := item.type != nil ? item.type.end : -1
			if has_member && bare {
				add_use(w, item.pos.offset, item.from, member, shorthand = d.derived.changes ? .Change_Item : .View_Item, insert_at = through_end >= 0 ? through_end : item.end)
			}
			// `"user-id" = userId` has a key where a name would be, and the field is called what it's made from, so there's no name of its own here to go to or rename.
			if item.key == "" do add_use(w, item.pos.offset, item.name, s, is_def = true, shorthand = has_member && bare && !d.derived.changes ? .View_Field : .None, insert_at = through_end)
			if has_member && ok && d.derived.changes do w.index.links[s.key] = member
			walk_type(w, item.type)
			// `total = amount`: `amount` is the field or the method of what it's a view of.
			if has_member && !bare do add_use(w, item.from_pos.offset, item.from, member)
		}
		return
	}
	field_defs(w, d.fields, info, own, -1)
	field_defs(w, d.values, info, own, -1)
	for v, i in d.variants {
		add_use(w, v.pos.offset, v.name, own ? symbol_of_variant(info, i) : symbol_at(w, .Variant, v.name, v.pos.offset), is_def = true)
		field_defs(w, v.fields, info, own, i)
		for t in v.payload do walk_type(w, t)
	}
	if d.kind == .Distinct && d.held_name != "" {
		s: Symbol
		ok := false
		if own do s, ok = symbol_of_field(info, -1, d.held_name)
		if !ok do s = symbol_at(w, .Field, d.held_name, d.held_pos.offset)
		add_use(w, d.held_pos.offset, d.held_name, s, is_def = true)
	}
	walk_type(w, d.target)
	// `drops conn_close` names a C function, as a call to it would.
	// One the block doesn't declare is C's alone, with nothing here to go to.
	if own && info.drops != nil && !info.drops.decl.drops_only do add_use(w, d.drops.pos.offset, d.drops.text, symbol_of_fn(info.drops))
	else if d.drops.text != "" && info.drops != nil && info.drops.decl.drops_only do append(&w.index.unnamed, Span{w.file, d.drops.pos.offset, d.drops.pos.offset + len(d.drops.text)})
	// `len: csize = lengthOf ptr` in a C struct: the length is C's field alone, which nothing here reads or sets, and `ptr` is the field it's the length of.
	if d.c_struct != nil {
		for length in d.c_struct.lengths {
			append(&w.index.unnamed, Span{w.file, length.pos.offset, length.pos.offset + len(length.name)})
			walk_type(w, length.type)
			s, ok := Symbol{}, false
			if own do s, ok = symbol_of_field(info, -1, length.length_of.text)
			if ok do add_use(w, length.length_of.pos.offset, length.length_of.text, s)
			else do append(&w.index.unnamed, Span{w.file, length.length_of.pos.offset, length.length_of.pos.offset + len(length.length_of.text)})
		}
	}
	// A `where` is walked with the function it becomes.
}

@(private = "file")
walk_import :: proc(w: ^Walker, d: ^Import_Decl) {
	text := w.file.text
	start := part_start(w.file, d.pos.offset)
	part := 0
	for &file_part, i in w.pkg.file.parts {
		if file_part.start == start do part = i
	}
	given := d.alias != "" ? d.alias : d.path[strings.last_index_byte(d.path, '/') + 1:]
	target: ^Package
	if part < len(w.pkg.imports) {
		for q in w.pkg.imports[part].qualified {
			if q.name == given do target = q.pkg
		}
	}
	if target == nil do return
	// Each word of its path is that package.
	at := d.pos.offset
	segments := strings.split(d.path, "/", context.temp_allocator)
	for segment in segments {
		next, found := find_word(text, at, len(text), segment)
		if !found do break
		add_use(w, next, segment, symbol_of_package(target))
		at = next + len(segment)
	}
	if d.alias != "" {
		if alias, ok := alias_at(w, d^); ok {
			s := symbol_of_package(target)
			s.kind, s.name = .Import_Alias, d.alias
			s.key = Sym_Key{path_key(w.file, alias), alias - part_start(w.file, alias)}
			add_use(w, alias, d.alias, s, is_def = true)
		}
	}
	for n in d.names {
		if t, ok := target.types[n.name]; ok && t.is_pub {
			add_use(w, n.pos.offset, n.name, symbol_of_type(t))
		} else if f, is_fn := target.fns[n.name]; is_fn && f.decl.is_pub {
			add_use(w, n.pos.offset, n.name, symbol_of_fn(f))
		} else if b, is_const := target.consts[n.name]; is_const && b.is_pub {
			add_use(w, n.pos.offset, n.name, symbol_of_const(w, b))
		}
	}
}
