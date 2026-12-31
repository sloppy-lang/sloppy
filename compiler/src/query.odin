package sloppy

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// `sloppy definition`, `references`, `rename`, `hover`, `complete` and `symbols`: an editor's questions, answered from `query_index.odin` in one run, one line per result.

is_query_command :: proc(command: string) -> bool {
	switch command {
	case "definition", "references", "rename", "hover", "complete", "symbols", "library-files":
		return true
	}
	return false
}

// The answer: its lines and exit code. A refusal or a badly asked question is 1; "nothing there" is still an answer.
@(private = "file")
Answer :: struct {
	lines: [dynamic]string,
	code:  int,
}

@(private = "file")
say :: proc(answer: ^Answer, fields: ..string) {
	escaped := make([]string, len(fields), context.temp_allocator)
	for field, i in fields do escaped[i] = machine_text(field)
	append(&answer.lines, strings.join(escaped, "\t"))
}

run_query :: proc(command: string, args: []string) -> int {
	positional := make([dynamic]string)
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--machine": machine = true
		case "--stdin-as":
			i += 1
			if i >= len(args) do return query_usage()
			set_stdin_as(args[i])
		case: append(&positional, args[i])
		}
	}
	wanted := command == "rename" ? 2 : (command == "library-files" ? 0 : 1)
	if len(positional) != wanted do return query_usage()
	lines, code := query_answer_lines(command, wanted > 0 ? positional[0] : "", wanted > 1 ? positional[1] : "")
	if code == 2 do return query_usage()
	for line in lines do fmt.println(machine ? line : human_line(line))
	return code
}

@(private = "file")
query_usage :: proc() -> int {
	fmt.eprintln("usage: sloppy definition|references|hover|complete [--machine] [--stdin-as FILE] FILE:LINE:COLUMN")
	fmt.eprintln("       sloppy rename [--machine] [--stdin-as FILE] FILE:LINE:COLUMN NEW_NAME")
	fmt.eprintln("       sloppy symbols [--machine] [--stdin-as FILE] FILE")
	fmt.eprintln("       sloppy library-files [--machine]")
	return 2
}

// `path:line:col: the rest`, for a person, from the same fields.
@(private = "file")
human_line :: proc(line: string) -> string {
	fields := strings.split(line, "\t", context.temp_allocator)
	if len(fields) >= 4 {
		if _, is_line := strconv.parse_int(fields[2]); is_line {
			if _, is_col := strconv.parse_int(fields[3]); is_col {
				return fmt.tprintf("%s:%s:%s: %s %s", fields[1], fields[2], fields[3], fields[0], strings.join(fields[4:], " ", context.temp_allocator))
			}
		}
	}
	return strings.join(fields, " ", context.temp_allocator)
}

@(private = "file")
Place :: struct {
	path:   string,
	line:   int,
	column: int,
}

// A file name can contain colons, so the numbers are what's after the last two.
@(private = "file")
parse_place :: proc(text: string) -> (Place, bool) {
	last := strings.last_index_byte(text, ':')
	if last <= 0 do return {}, false
	before := strings.last_index_byte(text[:last], ':')
	if before <= 0 do return {}, false
	line, line_ok := strconv.parse_int(text[before + 1:last], 10)
	column, column_ok := strconv.parse_int(text[last + 1:], 10)
	if !line_ok || !column_ok || line < 1 || column < 1 do return {}, false
	return Place{text[:before], line, column}, true
}

@(private = "file")
Embedded_File :: struct {
	name, text: string,
}

@(private = "file")
embedded_files :: proc() -> []Embedded_File {
	files := make([dynamic]Embedded_File, context.temp_allocator)
	append(&files, Embedded_File{"prelude.slop", PRELUDE}, Embedded_File{"prelude_sql.slop", PRELUDE_SQL}, Embedded_File{"prelude_pg.slop", PRELUDE_PG}, Embedded_File{"prelude_sqlite.slop", PRELUDE_SQLITE}, Embedded_File{"prelude_engine.slop", PRELUDE_ENGINE})
	append(&files, Embedded_File{"sloppy.c", RUNTIME_C}, Embedded_File{"sloppy.h", RUNTIME_H}, Embedded_File{"sloppy_pg.h", RUNTIME_PG_H}, Embedded_File{"sloppy_sqlite.h", RUNTIME_SQLITE_H}, Embedded_File{"sloppy_db.h", RUNTIME_DB_H}, Embedded_File{"sloppy_vector.h", RUNTIME_VECTOR_H}, Embedded_File{"sl_decimal.h", RUNTIME_DECIMAL_H}, Embedded_File{"sl_sqlite_decimal.c", SQLITE_DECIMAL_C})
	append(&files, Embedded_File{"tasks.c", TASKS_LIB.c}, Embedded_File{"tasks.h", TASKS_LIB.h}, Embedded_File{"sl_unicode.c", UNICODE_LIB.c}, Embedded_File{"sl_unicode.h", UNICODE_LIB.h}, Embedded_File{"http_tls.c", TLS_LIB.c}, Embedded_File{"fetch_tls.c", FETCH_TLS_LIB.c}, Embedded_File{"sl_net_tls.c", NET_TLS_LIB.c}, Embedded_File{"tls_client.h", TLS_CLIENT_H}, Embedded_File{"ktls.h", KTLS_H}, Embedded_File{"fetch_h2.c", FETCH_H2_C}, Embedded_File{"http_h2.c", HTTP_H2_LIB.c}, Embedded_File{"h2.c", H2_C}, Embedded_File{"h2.h", H2_H}, Embedded_File{"hpack.c", HPACK_C}, Embedded_File{"hpack.h", HPACK_H},Embedded_File{"sl_crypto_openssl.c", CRYPTO_OPENSSL_LIB.c}, Embedded_File{"sl_crypto_argon2.c", CRYPTO_ARGON2_LIB.c}, Embedded_File{"sl_zstd_enc.c", ZSTD_ENC_LIB.c}, Embedded_File{"websocket.h", WEBSOCKET_H}, Embedded_File{"sl_sha1.h", SHA1_H}, Embedded_File{"sl_crc32.h", CRC32_H}, Embedded_File{"clay.h", CLAY_H}, Embedded_File{"nanosvg.h", NANOSVG_H}, Embedded_File{"nanosvgrast.h", NANOSVGRAST_H})
	for lib in LIBRARIES {
		// All of it, `with` parts included, since a position in one counts on from the end of the text before it.
		append(&files, Embedded_File{fmt.tprintf("%s.slop", lib.name), all_with(lib, context.temp_allocator)})
		if lib.c != "" do append(&files, Embedded_File{fmt.tprintf("%s.c", lib.c_name), lib.c})
		if lib.h != "" do append(&files, Embedded_File{fmt.tprintf("%s.h", lib.c_name), lib.h})
		if lib.sqlite_c != "" do append(&files, Embedded_File{fmt.tprintf("%s_sqlite.c", lib.c_name), lib.sqlite_c})
		if lib.postgres_c != "" do append(&files, Embedded_File{fmt.tprintf("%s_postgres.c", lib.c_name), lib.postgres_c})
	}
	return files[:]
}

@(private = "file")
extracted_dir: string

// The libraries and the prelude live inside the compiler, so to be read they're written out once, read-only, to a directory named after their content. A changed compiler gets a
// new directory instead of changing files under whoever's reading the old one. Empty if there's nowhere to put them.
@(private = "file")
library_dir :: proc() -> string {
	// Written again if the cache has been cleaned since, as a language server lives long.
	if extracted_dir != "" && path_is_dir(extracted_dir) do return extracted_dir
	base := cache_dir()
	if base == "" do return ""
	files := embedded_files()
	// Named for this build of the compiler, which a look at its file says, where hashing all of what's in it took 5 ms. WebAssembly has no file to look at.
	key := compiler_identity()
	if key == "" || ODIN_OS == .WASI {
		h := strings.builder_make(context.temp_allocator)
		for f in files do strings.write_string(&h, f.text)
		key = strings.to_string(h)
	}
	dir := fmt.aprintf("%s/source-%x", base, hash.fnv64a(transmute([]u8)key))
	if err := make_directories(dir); err != nil && err != .Exist do return ""
	_ = os.change_times(dir, time.now(), time.now()) // when it was last used, which is what pruning goes by: see cache.odin
	for f in files {
		path := fmt.aprintf("%s/%s", dir, f.name)
		if path_exists(path) do continue
		// A nested library's, as `queue/admin.slop`, in a directory of its parent's name.
		if strings.contains_rune(f.name, '/') {
			if err := make_directories(filepath.dir(path)); err != nil && err != .Exist do return ""
		}
		unfinished := private_name(path)
		if os.write_entire_file(unfinished, f.text) != nil do return ""
		_ = os.chmod(unfinished, os.Permissions_Read_All)
		if os.rename(unfinished, path) != nil do return ""
	}
	extracted_dir = dir
	return dir
}

// Where a file is, for whoever asked: the same path, or where an embedded file was extracted to.
shown_file :: proc(path: string) -> string {
	if !strings.has_prefix(path, "<") do return path
	dir := library_dir()
	if dir == "" do return path
	return fmt.aprintf("%s/%s", dir, path[1:len(path) - 1])
}

// `<gooey.slop>` for an extracted file, from any version of this compiler; otherwise its whole path.
@(private = "file")
key_of_path :: proc(path: string) -> string {
	whole, err := absolute_path(path, context.allocator)
	if err != nil do whole = path
	// The last, as the cache itself can be under a directory with that in its path.
	if at := strings.last_index(whole, "/sloppy/source-"); at >= 0 {
		// Its path in that directory, which for a nested library's is under its parent's name, as `queue/admin.slop`.
		inside := strings.index_byte(whole[at + len("/sloppy/source-"):], '/')
		if inside < 0 do return whole
		name := whole[at + len("/sloppy/source-") + inside + 1:]
		for f in embedded_files() {
			if f.name == name do return fmt.aprintf("<%s>", name)
		}
	}
	return whole
}

query_library_files :: proc() -> Answer {
	answer: Answer
	dir := library_dir()
	if dir == "" {
		say(&answer, "refused", "there's nowhere to put the libraries' source: check that the cache directory can be written", "")
		answer.code = 1
		return answer
	}
	say(&answer, "library-files", dir)
	return answer
}

Target :: struct {
	path:    string,
	library: string, // or what's embedded: a library's name, or `prelude`
}

// A directory is one package, unless it's a directory of programs that each have a `main`.
@(private = "file")
has_many_mains :: proc(files: []string) -> bool {
	mains := 0
	for path in files {
		text := read_source(path)
		if strings.has_prefix(text, "fn main(") || strings.contains(text, "\nfn main(") do mains += 1
		if mains > 1 do return true
	}
	return false
}

// The program that a query about this file checks.
target_of_file :: proc(key: string) -> Target {
	if strings.has_prefix(key, "<") {
		name := strings.trim_suffix(key[1:len(key) - 1], ".slop")
		if name == "prelude" || find_library(name) != nil do return Target{library = name}
		return Target{path = shown_file(key)}
	}
	dir := filepath.dir(key)
	files := slop_files_in(dir)
	// A `.feature` file is a part of the package beside it: the file of its own name, if there's one, as that's whose it is when the
	// file stands alone, and the directory otherwise.
	if strings.has_suffix(key, ".feature") {
		beside := fmt.tprintf("%s.slop", strings.trim_suffix(key, ".feature"))
		if path_exists(beside) do return target_of_file(beside)
		if len(files) > 0 do return Target{path = dir}
	}
	in_it := false
	for f in files {
		if filepath.base(f) != filepath.base(key) do continue // each of the others would be resolved for nothing, for every question asked
		whole, err := absolute_path(f, context.temp_allocator)
		if err == nil && whole == key do in_it = true
	}
	// An unsaved file isn't in the listing. A file in a directory of programs stands alone, as does one with no project to belong to.
	if !in_it || has_many_mains(files) do return Target{path = key}
	if len(files) > 1 || find_project_root(key) != "" do return Target{path = dir}
	return Target{path = key}
}

@(private = "file")
project_targets :: proc(root: string) -> []Target {
	out := make([dynamic]Target)
	for dir in package_dirs_under(root) {
		files := slop_files_in(dir)
		if len(files) == 0 do continue
		if has_many_mains(files) {
			for f in files {
				whole, err := absolute_path(f, context.allocator)
				append(&out, Target{path = err == nil ? whole : f})
			}
		} else {
			append(&out, Target{path = dir})
		}
	}
	return out[:]
}

// The same, as `load_file` takes them.
project_package_paths :: proc(root: string) -> []string {
	out := make([dynamic]string)
	for target in project_targets(root) do append(&out, target.path)
	return out[:]
}

@(private = "file")
index_target :: proc(index: ^Index, target: Target) -> ^Package {
	file: ^Source_File
	if target.library != "" {
		// A program that only imports it, from somewhere with no project to get in the way.
		file = new(Source_File)
		dir := library_dir()
		file.path = fmt.aprintf("%s/query.slop", dir != "" ? dir : "/")
		file.text = target.library == "prelude" ? "" : fmt.aprintf("import std/%s\n", target.library)
	} else {
		file = load_file(target.path)
	}
	check_program(file)
	for source in files_with_errors(file) {
		move_to_queries(source)
		for d in source.diagnostics {
			at := d.pos.offset - part_start(source, d.pos.offset)
			append(&index.errors, Found_Error{path_key(source, d.pos.offset), at, source, d.pos.offset, d.message, d.help})
		}
	}
	pkg := c.root
	if target.library == "prelude" {
		pkg = c.prelude
	} else if target.library != "" {
		for candidate in c.packages {
			if candidate.lib != nil && candidate.lib.name == target.library do pkg = candidate
		}
	}
	walk_package(index, pkg)
	return pkg
}

@(private = "file")
Cursor :: struct {
	file:   ^Source_File,
	offset: int,
	pkg:    ^Package,
}

// The offset of a line and column in one of a package's files, for what's on that line. A column past its end is its end.
@(private = "file")
find_cursor :: proc(pkg: ^Package, key: string, place: Place) -> (Cursor, bool) {
	if pkg == nil || pkg.file == nil do return {}, false
	file := pkg.file
	from, to := 0, len(file.text)
	found := false
	if len(file.parts) == 0 {
		found = path_key(file, 0) == key
	} else {
		for part in file.parts {
			if path_key(file, part.start) == key {
				from, to, found = part.start, part.end, true
			}
		}
	}
	if !found do return {}, false
	i := from
	for line := 1; line < place.line; line += 1 {
		next := strings.index_byte(file.text[i:to], '\n')
		if next < 0 do return {}, false
		i += next + 1
	}
	column := 1
	for i < to && file.text[i] != '\n' && column < place.column {
		i += 1
		for i < to && file.text[i] & 0xC0 == 0x80 do i += 1
		column += 1
	}
	return Cursor{file, i, pkg}, true
}

@(private = "file")
Pick :: enum {
	Definition, // the field of `{ lines }`, which is what it comes from
	Name, // the name of `{ lines }`, for what can be done to it
}

@(private = "file")
use_at :: proc(index: ^Index, cursor: Cursor, pick: Pick) -> ^Use {
	best: ^Use
	touching: ^Use
	for &use in index.uses {
		// `into` copies many fields, and stands for none of them in particular.
		if use.file != cursor.file || use.shorthand == .Into_Copy do continue
		if cursor.offset >= use.offset && cursor.offset < use.offset + use.length {
			if best == nil || prefers(&use, best, pick) do best = &use
		} else if cursor.offset == use.offset + use.length && touching == nil {
			touching = &use
		}
	}
	return best != nil ? best : touching
}

@(private = "file")
prefers :: proc(a, b: ^Use, pick: Pick) -> bool {
	// A name a view or a change lists is the field or method of what it's of, whichever is asked: the view's own field there is a use away.
	if is_list_item(a) != is_list_item(b) do return is_list_item(a)
	as_name := a.shorthand == .Pattern_Name || a.shorthand == .Record_Value || a.shorthand == .Record_Path
	as_field := a.shorthand == .Pattern_Field || a.shorthand == .Record_Field
	return pick == .Definition ? as_field : as_name
}

@(private = "file")
kind_name :: proc(kind: Sym_Kind) -> string {
	switch kind {
	case .Local: return "local"
	case .Parameter: return "parameter"
	case .Self: return "self"
	case .Constant: return "constant"
	case .Function: return "function"
	case .Method: return "method"
	case .Type: return "type"
	case .Field: return "field"
	case .Variant: return "variant"
	case .Type_Parameter: return "type-parameter"
	case .Package: return "package"
	case .Import_Alias: return "import-alias"
	case .Builtin: return "builtin"
	}
	return "unknown"
}

@(private = "file")
place_fields :: proc(file: ^Source_File, offset: int) -> (path, line, column: string) {
	l, col := line_and_column(file, offset)
	return shown_file(path_key(file, offset)), fmt.tprintf("%d", l), fmt.tprintf("%d", col)
}

@(private = "file")
query_definition :: proc(place: Place) -> Answer {
	answer: Answer
	key := key_of_path(place.path)
	index: Index
	pkg := index_target(&index, target_of_file(key))
	cursor, found := find_cursor(pkg, key, place)
	if !found {
		say(&answer, "none", "that isn't in this program, or it's past the end of the file")
		return answer
	}
	if use := use_at(&index, cursor, .Definition); use != nil {
		say_definition(&answer, use.symbol)
		return answer
	}
	if constraint_definition(&answer, cursor) do return answer
	if in_sql_definition(&answer, cursor) do return answer
	if guessed_definition(&answer, &index, cursor) do return answer
	say(&answer, "none", "there's nothing to go to from here")
	return answer
}

@(private = "file")
say_definition :: proc(answer: ^Answer, s: Symbol) {
	if s.def_file == nil {
		say(answer, "none", fmt.tprintf("`%s` is built in, so it isn't written anywhere", s.name))
		return
	}
	path, line, column := place_fields(s.def_file, s.def_at)
	kind := s.generated ? "generated" : kind_name(s.kind)
	say(answer, "definition", path, line, column, fmt.tprintf("%d", max(s.def_len, 1)), kind, s.name, strings.has_prefix(path_key(s.def_file, s.def_at), "<") ? "readonly" : "")
	if s.fn != nil && s.fn.decl.is_extern do say_c_definition(answer, s.fn)
}

// An `extern` only declares what's in C. That's in what the package links or includes or, for a library, what ships with it.
@(private = "file")
say_c_definition :: proc(answer: ^Answer, f: ^Fn_Info) {
	Candidate :: struct {
		shown, text: string,
	}
	candidates := make([dynamic]Candidate, context.temp_allocator)
	_, merged := merged_sources[f.decl]
	if f.pkg.lib != nil || f.pkg == c.prelude || merged {
		for e in embedded_files() {
			if strings.has_suffix(e.name, ".c") || strings.has_suffix(e.name, ".h") do append(&candidates, Candidate{fmt.tprintf("<%s>", e.name), e.text})
		}
	} else {
		dir := filepath.dir(path_key(f.pkg.file, f.decl.pos.offset))
		named := make([dynamic]string, context.temp_allocator)
		for link in f.pkg.ast.links do if strings.has_suffix(link.path, ".c") || strings.has_suffix(link.path, ".h") do append(&named, link.path)
		append(&named, ..f.pkg.ast.includes[:])
		for name in named {
			path := fmt.tprintf("%s/%s", dir, name)
			if text, err := os.read_entire_file(path, context.temp_allocator); err == nil do append(&candidates, Candidate{path, string(text)})
		}
	}
	slice.stable_sort_by(candidates[:], proc(a, b: Candidate) -> bool {return strings.has_suffix(a.shown, ".c") && !strings.has_suffix(b.shown, ".c")})
	for candidate in candidates {
		if at, ok := c_definition_of(candidate.text, f.name); ok {
			file := new(Source_File)
			file.text = candidate.text
			line, column := line_and_column(file, at)
			say(answer, "c", shown_file(candidate.shown), fmt.tprintf("%d", line), fmt.tprintf("%d", column), fmt.tprintf("%d", len(f.name)), f.name, strings.has_prefix(candidate.shown, "<") ? "readonly" : "")
			return
		}
	}
}

// Where C says what this is: a line starting at the margin with the name in front of a `(`. A definition beats a prototype.
@(private = "file")
c_definition_of :: proc(text, name: string) -> (int, bool) {
	prototype := -1
	start := 0
	for start < len(text) {
		end := start
		for end < len(text) && text[end] != '\n' do end += 1
		line := text[start:end]
		if len(line) > 0 && line[0] != ' ' && line[0] != '\t' && line[0] != '#' && line[0] != '/' && line[0] != '*' {
			from := 0
			for {
				at := strings.index(line[from:], name)
				if at < 0 do break
				at += from
				if word_at(line, at, name) && at + len(name) < len(line) && line[at + len(name)] == '(' {
					if !strings.has_suffix(strings.trim_right_space(line), ";") do return start + at, true
					if prototype < 0 do prototype = start + at
				}
				from = at + len(name)
			}
		}
		start = end + 1
	}
	return prototype, prototype >= 0
}

@(private = "file")
word_around :: proc(text: string, offset: int) -> (from: int, word: string) {
	at := min(offset, len(text))
	from = at
	for from > 0 && is_word_char(text[from - 1]) do from -= 1
	to := at
	for to < len(text) && is_word_char(text[to]) do to += 1
	return from, text[from:to]
}

// `Db.sql { unique users (email) }`, at the words in the schema that made the constraint, or the `create table` that made its table.
@(private = "file")
constraint_definition :: proc(answer: ^Answer, cursor: Cursor) -> bool {
	n := constraint_at(cursor)
	if n == nil || n.made_offset < 0 do return false
	return constraint_definition_as(answer, n, cursor.file, "definition")
}

// Where the schema makes it: as a definition, or as the definition among references.
@(private = "file")
constraint_definition_as :: proc(answer: ^Answer, n: ^Sql_Name, here: ^Source_File, as: string) -> bool {
	if n.made_path == "" {
		file := n.made_file != nil ? n.made_file : here
		path, line, column := place_fields(file, n.made_offset)
		if as == "definition" do say(answer, "definition", path, line, column, "1", "sql", n.text, "")
		else do say(answer, "reference", path, line, column, "1", "definition", line_text(file, n.made_offset), "readonly")
		return true
	}
	contents, err := os.read_entire_file(n.made_path, context.temp_allocator)
	if err != nil || n.made_offset > len(contents) do return false
	file := new(Source_File, context.temp_allocator)
	file.text = string(contents)
	line, column := line_and_column(file, n.made_offset)
	if as == "definition" do say(answer, "definition", n.made_path, fmt.tprintf("%d", line), fmt.tprintf("%d", column), "1", "sql", n.text, "")
	else do say(answer, "reference", n.made_path, fmt.tprintf("%d", line), fmt.tprintf("%d", column), "1", "definition", line_text(file, n.made_offset), "readonly")
	return true
}

// In `Db.sql { unique users (email) }`: on the table, each form on that table; on a column, each form with that column; anywhere else in
// it, each form that names the same constraint, and where the schema makes it. In every package of the program, on that database.
@(private = "file")
constraint_references :: proc(answer: ^Answer, cursor: Cursor) -> bool {
	n := constraint_at(cursor)
	if n == nil do return false
	owner := n.from != nil ? n.from : cursor.pkg
	on_table := cursor.offset >= n.table_at && cursor.offset <= n.table_at + len(n.table)
	_, word := word_around(cursor.file.text, cursor.offset)
	column := ""
	if !on_table do for each in n.columns do if strings.equal_fold(strings.trim(each, "\""), strings.trim(word, "\"")) do column = strings.trim(each, "\"")
	packages := make([dynamic]^Package, context.temp_allocator)
	append(&packages, c.root)
	for p in c.packages do if p != c.root do append(&packages, p)
	if !slice.contains(packages[:], cursor.pkg) do append(&packages, cursor.pkg)
	if n.made_offset >= 0 && !on_table && column == "" do constraint_definition_as(answer, n, cursor.file, "reference")
	for p in packages {
		if p.ast == nil do continue
		for other in p.ast.sql.names {
			if other.failed || other.text == "" || other.file == nil do continue
			if (other.from != nil ? other.from : p) != owner || other.database != n.database || other.table_raw != n.table_raw || other.schema_raw != n.schema_raw do continue
			at, length := other.pos.offset, other.end - other.pos.offset
			switch {
			case on_table:
				at, length = other.table_at, len(other.table)
			case column != "":
				hit := false
				for each in other.columns do hit = hit || strings.equal_fold(strings.trim(each, "\""), column)
				if !hit do continue
			case:
				if other.text != n.text || other.kind != n.kind do continue
			}
			path, line, col := place_fields(other.file, at)
			say(answer, "reference", path, line, col, fmt.tprintf("%d", length), "use", line_text(other.file, at), "")
		}
	}
	return true
}

// The constraint named around the cursor, past its receiver, which is the database's type, or nil.
@(private = "file")
constraint_at :: proc(cursor: Cursor) -> ^Sql_Name {
	if cursor.pkg == nil || cursor.pkg.ast == nil do return nil
	for n in cursor.pkg.ast.sql.names {
		if n.failed || n.text == "" do continue
		if cursor.offset < n.pos.offset || cursor.offset >= n.end || cursor.offset < n.receiver.end do continue
		return n
	}
	return nil
}

// The word `sql` itself, or a word in a block of SQL, goes to what the schema says about it, or to the schema if it doesn't mention it.
@(private = "file")
in_sql_definition :: proc(answer: ^Answer, cursor: Cursor) -> bool {
	ast := cursor.pkg.ast
	text := cursor.file.text
	from, word := word_around(text, cursor.offset)
	inside := word == "sql" && from > 0 && text[from - 1] == '.'
	if !inside {
		for q in ast.sql.queries do inside = inside || (cursor.offset > q.pos.offset && cursor.offset < q.end)
		for s in ast.sql.schemas do inside = inside || (s.path == "" && cursor.offset > s.pos.offset && cursor.offset < s.end)
	}
	if !inside do return false
	for s in ast.sql.schemas {
		if s.path == "" {
			if word != "" {
				if at, ok := schema_mention(text, s.body_offset, s.end, word); ok && at != from {
					path, line, column := place_fields(cursor.file, at)
					say(answer, "definition", path, line, column, fmt.tprintf("%d", len(word)), "sql", word, "")
					return true
				}
			}
			continue
		}
		dir := filepath.dir(path_key(cursor.file, s.pos.offset))
		named := fmt.tprintf("%s/%s", dir, s.path)
		files := make([dynamic]string, context.temp_allocator)
		if path_is_dir(named) {
			entries, _ := read_directory(named, context.temp_allocator)
			for e in entries do if strings.has_suffix(e.name, ".sql") do append(&files, e.fullpath)
			slice.sort(files[:])
		} else {
			append(&files, named)
		}
		for path in files {
			contents, err := os.read_entire_file(path, context.temp_allocator)
			if err != nil do continue
			if at, ok := schema_mention(string(contents), 0, len(contents), word); ok {
				file := new(Source_File)
				file.text = string(contents)
				line, column := line_and_column(file, at)
				say(answer, "definition", path, fmt.tprintf("%d", line), fmt.tprintf("%d", column), fmt.tprintf("%d", len(word)), "sql", word, "")
				return true
			}
		}
	}
	if len(ast.sql.schemas) > 0 {
		first := ast.sql.schemas[0]
		path, line, column := place_fields(cursor.file, first.pos.offset)
		say(answer, "definition", path, line, column, "6", "sql", "schema", "")
		return true
	}
	return false
}

// Where this word first comes up, in any case, preferring a mention after `create table`.
@(private = "file")
schema_mention :: proc(text: string, from, to: int, word: string) -> (int, bool) {
	if word == "" do return 0, false
	lowered := strings.to_lower(text[from:to], context.temp_allocator)
	wanted := strings.to_lower(word, context.temp_allocator)
	for intro in ([]string{"table ", "type ", "view "}) {
		at := 0
		for {
			next := strings.index(lowered[at:], intro)
			if next < 0 do break
			at += next + len(intro)
			name := strings.trim_left_space(lowered[at:])
			if word_at(name, 0, wanted) do return from + len(lowered) - len(name), true
		}
	}
	at := 0
	for {
		next := strings.index(lowered[at:], wanted)
		if next < 0 do return 0, false
		at += next
		if word_at(lowered, at, wanted) do return from + at, true
		at += len(wanted)
	}
}

// A word the checker never got to, as in a function it couldn't place or a query with a mistake: a name declared before it in its function, or anything else with that name.
@(private = "file")
guessed_definition :: proc(answer: ^Answer, index: ^Index, cursor: Cursor) -> bool {
	text := cursor.file.text
	from, word := word_around(text, cursor.offset)
	if word == "" || from != cursor.offset && !is_word_char(text[from]) do return false
	if _, is_keyword := keyword_kind(word); is_keyword do return false
	span := body_around(index, cursor.file, from)
	best: ^Use
	for &use in index.uses {
		if use.file != cursor.file || !use.is_def || use.symbol.name != word || use.offset >= from do continue
		if use.offset < span.from || use.offset >= span.to do continue
		if best == nil || use.offset > best.offset do best = &use
	}
	if best != nil {
		say_definition(answer, best.symbol)
		return true
	}
	pos := Pos{offset = from}
	end := from + len(word)
	if f, ok := fn_in_scope(word, pos, end, true); ok {
		say_definition(answer, symbol_of_fn(f))
		return true
	}
	if info, ok := type_in_scope(word, pos, end, true); ok {
		say_definition(answer, symbol_of_type(info))
		return true
	}
	if pkg := qualifier_in_scope(word, pos, end, true); pkg != nil {
		say_definition(answer, symbol_of_package(pkg))
		return true
	}
	return false
}

@(private = "file")
body_around :: proc(index: ^Index, file: ^Source_File, offset: int) -> Span {
	best := Span{file, 0, len(file.text)}
	for span in index.bodies {
		if span.file == file && offset >= span.from && offset < span.to && span.to - span.from < best.to - best.from do best = span
	}
	return best
}

// Whether something outside this one package could mention it. A local can't, and neither can what's private, except that a private type's fields and methods can
// still be reached through a public signature.
@(private = "file")
reaches_other_packages :: proc(s: Symbol) -> bool {
	switch s.kind {
	case .Local, .Self, .Import_Alias: return false
	case .Parameter, .Type_Parameter, .Field, .Variant, .Method, .Package, .Builtin: return true // a call can name either of those two
	case .Function: return s.fn == nil || s.fn.decl.is_pub
	case .Constant: return s.binding == nil || s.binding.is_pub
	case .Type: return s.info == nil || s.info.is_pub
	}
	return true
}

// Everything else in the project that could use it, each checked as the program it is, since a package's tests only count when that package is what's built.
@(private = "file")
index_rest_of_project :: proc(index: ^Index, first: Target, s: Symbol) -> []Target {
	targets := make([dynamic]Target)
	append(&targets, first)
	if first.library != "" || !reaches_other_packages(s) do return targets[:]
	root := find_project_root(first.path)
	if root == "" do return targets[:]
	for target in project_targets(root) {
		if target.path == first.path do continue
		index_target(index, target)
		append(&targets, target)
	}
	return targets[:]
}

@(private = "file")
line_text :: proc(file: ^Source_File, offset: int) -> string {
	start := offset
	for start > 0 && file.text[start - 1] != '\n' do start -= 1
	end := offset
	for end < len(file.text) && file.text[end] != '\n' do end += 1
	text := strings.trim_space(file.text[start:end])
	// A line of a list: a very long one is no use there, and editors' streams cut those in two.
	if len(text) <= 240 do return text
	cut := 240
	for cut > 0 && text[cut] & 0xC0 == 0x80 do cut -= 1
	return text[:cut]
}

@(private = "file")
query_references :: proc(place: Place) -> Answer {
	answer: Answer
	key := key_of_path(place.path)
	index: Index
	target := target_of_file(key)
	pkg := index_target(&index, target)
	cursor, found := find_cursor(pkg, key, place)
	if !found {
		say(&answer, "none", "that isn't in this program, or it's past the end of the file")
		return answer
	}
	if constraint_references(&answer, cursor) do return answer
	use := use_at(&index, cursor, .Name)
	if use == nil {
		say(&answer, "none", "there's no name here to look for")
		return answer
	}
	// Copied first, since indexing the rest of the project grows what `use` points into.
	asked := use.symbol
	index_rest_of_project(&index, target, asked)
	s := rename_root(&index, asked)
	wanted := named_together(&index, s)

	Row :: struct {
		path:   string,
		offset: int,
		file:   ^Source_File,
		length: int,
		is_def: bool,
	}
	rows := make([dynamic]Row)
	seen := make(map[Sym_Key]bool)
	for &found_use in index.uses {
		if found_use.symbol.key not_in wanted && !asked_by_has(found_use.symbol, s) do continue
		place_key := Sym_Key{found_use.path, found_use.at}
		if place_key in seen do continue
		seen[place_key] = true
		append(&rows, Row{found_use.path, found_use.offset, found_use.file, found_use.length, found_use.is_def})
	}
	slice.sort_by(rows[:], proc(a, b: Row) -> bool {
		if a.path != b.path do return a.path < b.path
		return a.offset < b.offset
	})
	for row in rows {
		path, line, column := place_fields(row.file, row.offset)
		say(&answer, "reference", path, line, column, fmt.tprintf("%d", row.length), row.is_def ? "definition" : "use", line_text(row.file, row.offset), strings.has_prefix(row.path, "<") ? "readonly" : "")
	}
	if len(rows) == 0 do say(&answer, "none", fmt.tprintf("nothing here uses `%s`", s.name))
	return answer
}

@(private = "file")
collapsed :: proc(text: string) -> string {
	return strings.join(strings.fields(text, context.temp_allocator), " ", context.temp_allocator)
}


@(private = "file")
fn_signature :: proc(f: ^Fn_Info) -> string {
	d := f.decl
	// What a view or a change comes with was written by the compiler, so there's no text to show; it's described from what it is.
	if d.is_generated && f.owner != nil && f.owner.type_decl != nil && f.owner.type_decl.derived != nil {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "fn %s.%s(", f.owner.name, f.name)
		count := 0
		if f.has_self {
			strings.write_string(&b, "self")
			count += 1
		}
		for p in f.params {
			if p.name == "self" do continue
			fmt.sbprintf(&b, "%s%s: %s", count > 0 ? ", " : "", p.name, type_name(p.type))
			count += 1
		}
		strings.write_string(&b, ")")
		if ret := prune(f.ret); ret != nil && ret.kind != .Void do fmt.sbprintf(&b, ": %s", type_name(ret))
		return strings.to_string(b)
	}
	file := f.pkg.file
	if source, merged := merged_sources[d]; merged do file = source
	text := file.text
	if d.pos.offset >= len(text) do return d.name
	// From its name to its body, or to the end of what it returns or takes.
	end := d.end
	switch {
	case d.body != nil && d.body.pos.offset > d.pos.offset && !d.is_generated:
		end = d.body.pos.offset
	case d.ret != nil:
		end = d.ret.end
	case:
		depth := 0
		for i := d.end; i < len(text); i += 1 {
			if text[i] == '(' do depth += 1
			if text[i] == ')' {
				depth -= 1
				if depth == 0 {
					end = i + 1
					break
				}
			}
		}
	}
	if end > len(text) || end < d.pos.offset do return d.name
	written := collapsed(text[d.pos.offset:end])
	word := d.is_component ? "component" : "fn"
	if d.ret == nil && f.ret != nil {
		ret := prune(f.ret)
		if ret != nil && ret.kind != .Void do return fmt.tprintf("%s %s: %s", word, written, type_name(ret))
	}
	return fmt.tprintf("%s %s", word, written)
}

// What a type parameter is bound by, as written where it's declared: `: Ord + Shown`, or nothing.
@(private = "file")
bounds_written :: proc(s: Symbol) -> string {
	if s.def_file == nil do return ""
	text := s.def_file.text
	at := s.def_at + s.def_len
	for at < len(text) && text[at] == ' ' do at += 1
	if at >= len(text) || text[at] != ':' do return ""
	depth := 0
	for i in at ..< len(text) {
		switch text[i] {
		case '<', '(', '{', '[': depth += 1
		case ')', '}', ']': depth -= 1
		case '>':
			if depth == 0 do return collapsed(text[at:i])
			depth -= 1
		case ',', '=', '\n':
			if depth == 0 do return collapsed(text[at:i])
		}
	}
	return ""
}

@(private = "file")
type_expr_text :: proc(file: ^Source_File, te: ^Type_Expr) -> string {
	if te != nil && te.text != "" do return te.text
	if te == nil || te.end > len(file.text) || te.pos.offset > te.end do return "_"
	return collapsed(file.text[te.pos.offset:te.end])
}

@(private = "file")
fields_text :: proc(file: ^Source_File, fields: []Field_Decl) -> string {
	b := strings.builder_make(context.temp_allocator)
	for f, i in fields {
		if i > 0 do strings.write_string(&b, ", ")
		if i == 12 {
			strings.write_string(&b, "...")
			break
		}
		fmt.sbprintf(&b, "%s: %s", f.name, type_expr_text(file, f.type))
	}
	return strings.to_string(b)
}

@(private = "file")
variant_text :: proc(file: ^Source_File, v: Variant_Decl) -> string {
	if len(v.fields) > 0 do return fmt.tprintf("%s {{ %s }}", v.name, fields_text(file, v.fields))
	if len(v.payload) > 0 {
		parts := make([dynamic]string, context.temp_allocator)
		for t in v.payload do append(&parts, type_expr_text(file, t))
		return fmt.tprintf("%s(%s)", v.name, strings.join(parts[:], ", ", context.temp_allocator))
	}
	return v.name
}

@(private = "file")
type_signature :: proc(info: ^Named_Info) -> string {
	if info.kind == .Prim do return fmt.tprintf("built-in type %s", info.name)
	file := info.pkg != nil ? info.pkg.file : nil
	if info.iface_decl != nil do return fmt.tprintf("interface %s%s {{ %d methods }}", info.name, info.asks_marshal ? ": Marshal" : "", len(info.iface_decl.methods))
	d := info.type_decl
	if d == nil || file == nil do return fmt.tprintf("type %s", info.name)
	if source, merged := merged_sources[d]; merged do file = source
	params := ""
	if len(d.params) > 0 {
		names := make([dynamic]string, context.temp_allocator)
		for p in d.params {
			said := p.name
			for b, i in p.bounds do said = fmt.tprintf("%s%s%s", said, i == 0 ? ": " : " + ", type_expr_text(file, b))
			append(&names, said)
		}
		params = fmt.tprintf("<%s>", strings.join(names[:], ", ", context.temp_allocator))
	}
	word := d.is_mutable ? "mutable type" : (d.is_opaque ? "opaque type" : "type")
	switch d.kind {
	case .Foreign: return d.drops.text != "" && !is_internal_name(d.drops.text) && info.pkg != nil && info.pkg.lib == nil ? fmt.tprintf("extern type %s drops %s", d.name, d.drops.text) : fmt.tprintf("extern type %s", d.name)
	case .Record:
		// A view or a change, with what each listed field comes to be, one per line: what's written is under the pointer already.
		if d.derived != nil {
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, "%s %s%s = %s %s {{", word, d.name, params, d.derived.changes ? "changes" : "view", type_expr_text(file, d.derived.of))
			for f, i in d.fields {
				if i == 12 {
					strings.write_string(&b, "\n  ...")
					break
				}
				fmt.sbprintf(&b, "\n  %s: %s", f.name, type_expr_text(file, f.type))
			}
			strings.write_string(&b, "\n}")
			return strings.to_string(b)
		}
		// A library's opaque type shows only the fields it marks `pub`, as `sloppy doc` does, and one with none shows only its name.
		shown := make([dynamic]Field_Decl, context.temp_allocator)
		for f in d.fields do if !is_internal_name(f.name) && (!d.is_opaque || f.is_pub || !info.is_prelude && info.pkg.lib == nil) do append(&shown, f)
		if len(shown) == 0 && len(d.fields) > 0 do return fmt.tprintf("%s %s%s", word, d.name, params)
		// A struct of C's that keeps what it doesn't name says so, as its declaration does.
		if d.c_struct != nil && d.c_struct.rest do return fmt.tprintf("%s %s = {{ %s%s.. }}", word, d.name, fields_text(file, shown[:]), len(shown) > 0 ? ", " : "")
		return fmt.tprintf("%s %s%s = {{ %s }}", word, d.name, params, fields_text(file, shown[:]))
	case .Union:
		parts := make([dynamic]string, context.temp_allocator)
		for v, i in d.variants {
			if i == 12 {
				append(&parts, "...")
				break
			}
			append(&parts, variant_text(file, v))
		}
		return fmt.tprintf("%s %s%s = | %s", word, d.name, params, strings.join(parts[:], " | ", context.temp_allocator))
	case .Alias:
		return fmt.tprintf("alias %s%s = %s", d.name, params, type_expr_text(file, d.target))
	case .Distinct:
		named := d.held_name != "" ? fmt.tprintf("%s: ", d.held_name) : ""
		return fmt.tprintf("%s %s%s(%s%s)", word, d.name, params, named, type_expr_text(file, d.target))
	}
	return fmt.tprintf("type %s", d.name)
}

// Inside what's passed for a `StringTemplate`, which the checker turned into the closure that makes one, which might never be called.
@(private = "file")
template_argument_note :: proc(index: ^Index, cursor: Cursor) -> string {
	for typed in index.exprs {
		e := typed.expr
		if typed.file != cursor.file || cursor.offset < e.pos.offset || cursor.offset >= e.end do continue
		if record, is_record := e.v.(Record_Lit); is_record && record.on_stack {
			return "This is passed as a `StringTemplate`, so it runs only if it's needed."
		}
	}
	return ""
}

@(private = "file")
layout_hover :: proc(use: ^Use, pkg: ^Package) -> string {
	s := use.symbol
	t: ^Type
	#partial switch s.kind {
	case .Type, .Field:
		if s.info == nil do return ""
		if use.written != nil {
			saved_pkg, saved_file := enter_package(pkg)
			t = resolve_type(use.written, nil, quiet = true)
			c.pkg, c.file = saved_pkg, saved_file
		} else if s.info.type_decl != nil && s.info.type_decl.kind == .Alias {
			return ""
		} else if len(s.info.params) == 0 {
			t = named_type(s.info, nil)
		} else if use.expr != nil {
			t = prune(use.expr.type)
			if field, ok := use.expr.v.(Field_Expr); ok && s.kind == .Field do t = prune(field.base.type)
			if t == nil || t.info != s.info do return ""
		}
	case .Local, .Self, .Parameter, .Constant:
		if s.binding != nil do t = s.binding.type
		if use.expr != nil && use.expr.type != nil do t = use.expr.type
	case: return ""
	}
	if !lab_result_closed(t) || too_big(t) do return ""
	t = prune(t)
	if t.kind != .Named && t.kind != .Set && t.kind != .Variant do return ""
	kept := keep_gen()
	defer restore_gen(kept)
	walk_gen_fresh(use.file)
	layout, _ := visible_layout(t, pkg)
	if s.kind == .Field {
		for f in layout.fields {
			if f.runtime || f.name != s.name || s.variant >= 0 && (s.variant >= len(s.info.variants) || s.info.variants[s.variant].name != f.variant) do continue
			return fmt.tprintf("In `%s`: %d byte%s at offset %d%s.", layout.name, f.size, f.size == 1 ? "" : "s", f.offset, f.pointer ? " (pointer)" : "")
		}
		return ""
	}
	return fmt.tprintf("In memory: %s.", layout_summary(layout))
}

@(private = "file")
query_hover :: proc(place: Place) -> Answer {
	answer: Answer
	key := key_of_path(place.path)
	index: Index
	pkg := index_target(&index, target_of_file(key))
	cursor, found := find_cursor(pkg, key, place)
	if !found {
		say(&answer, "none", "that isn't in this program, or it's past the end of the file")
		return answer
	}
	// `Db.sql { unique users (email) }`: the text, on the database's engine.
	if n := constraint_at(cursor); n != nil {
		database := n.from != nil ? fmt.tprintf("%s.%s", n.from.name, n.database) : n.database
		said := n.engine == "SQLite" ? "what a violation's `constraint` says" : "its name, which a violation's `constraint` is"
		say(&answer, "hover", "sql", "", fmt.tprintf("%s.sql {{ %s }}: string", database, n.shown), fmt.tprintf("On %s, %s: `%s`.", n.engine, said, n.text))
		return answer
	}
	use := use_at(&index, cursor, .Name)
	if use == nil {
		// Not a name, so it's a value or a block of SQL, and the smallest one around here says what it is.
		best: ^Expr
		for typed in index.exprs {
			e := typed.expr
			if typed.file != cursor.file || cursor.offset < e.pos.offset || cursor.offset >= e.end do continue
			if best == nil || e.end - e.pos.offset < best.end - best.pos.offset do best = e
		}
		for q in pkg.ast.sql.queries {
			if q.call == nil || q.call.type == nil || cursor.offset < q.pos.offset || cursor.offset >= q.end do continue
			if best == nil || best.end - best.pos.offset >= q.call.end - q.call.pos.offset {
				say(&answer, "hover", "sql", "", fmt.tprintf("query: %s", type_name(q.call.type)), strings.join(q.notes[:], "\n\n", context.temp_allocator))
				return answer
			}
		}
		if best == nil {
			say(&answer, "none", "there's nothing to say about this")
			return answer
		}
		say(&answer, "hover", "expression", "", type_name(best.type), template_argument_note(&index, cursor))
		return answer
	}
	s := use.symbol
	signature := s.name
	doc := ""
	switch s.kind {
	case .Local, .Parameter, .Self:
		word := s.kind == .Parameter ? "parameter" : "let"
		if s.binding != nil && s.binding.is_var do word = "var"
		shown: ^Type = s.binding != nil ? s.binding.type : nil
		if use.expr != nil && use.expr.type != nil do shown = use.expr.type
		signature = shown != nil ? fmt.tprintf("%s %s: %s", word, s.name, type_name(shown)) : fmt.tprintf("%s %s", word, s.name)
		// An `inline for`'s, which is each field in turn.
		if s.binding != nil && s.binding.comptime != nil do signature = fmt.tprintf("inline for %s: a %s of %s", s.name, s.binding.comptime.is_variant ? "variant" : "field", type_name(s.binding.comptime.owner))
	case .Constant:
		signature = s.binding != nil ? fmt.tprintf("let %s: %s", s.name, type_name(s.binding.type)) : fmt.tprintf("let %s", s.name)
		// A generic type's `at`, which is what it's into where it's used.
		if s.binding == nil && use.expr != nil && use.expr.type != nil do signature = fmt.tprintf("let %s: %s", s.name, type_name(use.expr.type))
	case .Function, .Method:
		if s.fn != nil do signature = fn_signature(s.fn)
		if use.expr != nil && use.expr.type != nil && s.fn != nil && len(s.fn.tparams) + (s.info != nil ? len(s.info.params) : 0) > 0 {
			signature = fmt.tprintf("%s\nhere: %s", signature, type_name(use.expr.type))
		}
	case .Type:
		if s.info != nil do signature = type_signature(s.info)
	case .Field:
		owner := s.info != nil ? s.info.name : ""
		if s.variant >= 0 && s.info != nil && s.variant < len(s.info.variants) do owner = fmt.tprintf("%s.%s", owner, s.info.variants[s.variant].name)
		shown := s.type
		if use.expr != nil && use.expr.type != nil do shown = use.expr.type
		signature = shown != nil ? fmt.tprintf("%s.%s: %s", owner, s.name, type_name(shown)) : fmt.tprintf("%s.%s", owner, s.name)
		// A query's row has a name nobody wrote, so its column is shown on its own, then the row it belongs to.
		if is_query_row(s.info) && shown != nil {
			signature = fmt.tprintf("%s: %s", s.name, type_name(shown))
			parts := make([dynamic]string, context.temp_allocator)
			for f in s.info.fields do append(&parts, fmt.tprintf("%s: %s", f.name, type_name(f.type)))
			doc = fmt.tprintf("A column of a query's row: {{ %s }}", strings.join(parts[:], ", ", context.temp_allocator))
		}
	case .Variant:
		signature = s.info != nil ? fmt.tprintf("%s.%s", s.info.name, s.name) : s.name
		if s.info != nil && s.info.type_decl != nil && s.variant >= 0 && s.variant < len(s.info.type_decl.variants) {
			file := s.info.pkg.file
			if source, merged := merged_sources[s.info.type_decl]; merged do file = source
			signature = fmt.tprintf("%s.%s", s.info.name, variant_text(file, s.info.type_decl.variants[s.variant]))
		}
	case .Type_Parameter:
		signature = fmt.tprintf("type parameter %s%s", s.name, bounds_written(s))
	case .Package:
		signature = s.pkg != nil ? fmt.tprintf("package %s", import_path(s.pkg)) : fmt.tprintf("package %s", s.name)
	case .Import_Alias:
		signature = s.pkg != nil ? fmt.tprintf("import %s as %s", import_path(s.pkg), s.name) : s.name
	case .Builtin:
		signature = s.info != nil ? fmt.tprintf("built in: %s", s.info.name) : "built in"
		if s.name != "" && s.info != nil && s.name != s.info.name do signature = fmt.tprintf("built in: %s.%s", s.info.name, s.name)
	}
	if s.def_file != nil && s.kind != .Local && s.kind != .Self && s.kind != .Package && s.kind != .Import_Alias && s.kind != .Builtin && !s.generated {
		doc = comment_at(s.def_file.text, s.def_at)
	}
	// What a view or a change comes with has no comment, since nobody wrote it, so what each does is said here.
	if s.fn != nil && s.fn.decl.is_generated && s.fn.owner != nil && s.fn.owner.type_decl != nil && s.fn.owner.type_decl.derived != nil {
		switch s.fn.name {
		case "from": doc = "This view of `value`: its fields copied, and its methods called."
		case "applyTo": doc = "`value` with what this sets, or what's wrong with that: the rule of what's made is asked, and never panics."
		case "setFields": doc = "The fields this sets, as `name` and `address.city`."
		case "then": doc = "This and then `later`, as one change: where both set a field, `later` is what counts."
		}
	}
	// A method the type didn't write: where it came from, which is where to read what it does.
	taken := ""
	if s.taken_by != nil && s.fn != nil && s.fn.owner != nil do taken = fmt.tprintf("The default of `%s`, taken by `%s`.", qualified_name(s.fn.owner), qualified_name(s.taken_by))
	notes := [3]string{taken, (s.kind == .Function || s.kind == .Method) && s.fn != nil ? template_note(s.fn.decl) : "", template_argument_note(&index, cursor)}
	for note in notes {
		if note != "" do doc = doc == "" ? note : fmt.tprintf("%s\n%s", doc, note)
	}
	if len(index.errors) == 0 {
		if note := layout_hover(use, pkg); note != "" do doc = doc == "" ? note : fmt.tprintf("%s\n\n%s", doc, note)
	}
	say(&answer, "hover", kind_name(s.kind), s.name, signature, doc)
	return answer
}

// What could be written at a place, likeliest first: see complete.odin for how the checker is asked. The column is where the next character would go,
// so the name being typed is what's before it.
@(private = "file")
query_complete :: proc(place: Place) -> Answer {
	answer: Answer
	key := key_of_path(place.path)
	if strings.has_prefix(key, "<") {
		say(&answer, "none", "what's inside the compiler isn't for changing")
		return answer
	}
	text := read_source(key)
	at := 0
	for line := 1; line < place.line; line += 1 {
		next := strings.index_byte(text[at:], '\n')
		if next < 0 {
			say(&answer, "none", "that's past the end of the file")
			return answer
		}
		at += next + 1
	}
	line_start := at
	for column := 1; at < len(text) && text[at] != '\n' && column < place.column; column += 1 {
		at += 1
		for at < len(text) && text[at] & 0xC0 == 0x80 do at += 1
	}
	from, to := at, at
	for from > line_start && is_word_char(text[from - 1]) do from -= 1
	for to < len(text) && is_word_char(text[to]) do to += 1
	typed := text[from:at]
	// A number isn't the start of a name, and `1.` is one that isn't finished.
	if len(typed) > 0 && typed[0] >= '0' && typed[0] <= '9' || from > line_start + 1 && text[from - 1] == '.' && text[from - 2] >= '0' && text[from - 2] <= '9' {
		say(&answer, "none", "a number is being written here")
		return answer
	}
	before := strings.trim_left(text[line_start:from], " \t")
	importing := strings.has_prefix(before, "import ") && !strings.contains(before, "{") && !strings.contains(before, " as ")
	if importing {
		for from > line_start && (is_word_char(text[from - 1]) || text[from - 1] == '/') do from -= 1
		for to < len(text) && (is_word_char(text[to]) || text[to] == '/') do to += 1
		typed = text[from:at]
	}

	if source_overrides == nil do source_overrides = make(map[string]string)
	// With nothing typed, a lowercase letter is a value's name or a new one, and a capital is what a pattern needs to mean a variant. So the second is tried when the first finds nothing.
	marks := typed == "" ? []string{COMPLETING, "Q" + COMPLETING} : []string{fmt.aprintf("%s%s", typed, COMPLETING)}
	completing = {}
	for mark in marks {
		source_overrides[key] = fmt.aprintf("%s%s%s", text[:from], importing ? "zq9import" : mark, text[to:])
		completing = Completing{on = true}
		check_program(load_file(target_of_file(key).path))
		completing.on = false
		if len(completing.items) > 0 || importing do break
	}
	source_overrides[key] = text

	Row :: struct {
		rank:                    int,
		kind, name, detail, doc: string,
	}
	rows := make([dynamic]Row)
	if importing {
		for lib in LIBRARIES do if importable(lib) do append(&rows, Row{rank = 1, kind = "package", name = fmt.aprintf("std/%s", lib.name), detail = fmt.aprintf("import std/%s", lib.name)})
		if project := c.project; project != nil {
			for dir in package_dirs_under(project.source) {
				inner, err := filepath.rel(project.source, dir, context.allocator)
				if err != nil || inner == "." || len(slop_files_in(dir)) == 0 do continue
				if own, own_err := filepath.rel(dir, filepath.dir(key), context.temp_allocator); own_err == nil && own == "." do continue
				append(&rows, Row{rank = 0, kind = "package", name = inner, detail = fmt.aprintf("import %s", inner)})
			}
			for name, dep in project.deps {
				if dep == nil do continue
				for exported in dep.exports {
					path := exported == "." ? name : fmt.aprintf("%s/%s", name, exported)
					append(&rows, Row{rank = 0, kind = "package", name = path, detail = fmt.aprintf("import %s", path)})
				}
			}
		}
	}
	for item in completing.items {
		row := Row{rank = item.rank, name = item.name}
		switch item.kind {
		case .Local:
			row.kind = "local"
			if item.type != nil do row.detail = type_name(item.type)
		case .Constant:
			row.kind = "constant"
			if item.type != nil do row.detail = type_name(item.type)
		case .Field:
			row.kind = "field"
			if item.type != nil do row.detail = type_name(item.type)
		case .Function, .Method:
			row.kind = item.kind == .Method ? "method" : "function"
			if item.fn != nil && item.fn.decl != nil {
				row.detail = fn_signature(item.fn)
				if s := symbol_of_fn(item.fn); s.def_file != nil && !s.generated do row.doc = comment_at(s.def_file.text, s.def_at)
			}
		case .Variant:
			row.kind = "variant"
			row.detail = fmt.aprintf("%s.%s", item.info.name, item.name)
			if d := item.info.type_decl; d != nil && item.variant < len(d.variants) {
				file := item.info.pkg.file
				if source, merged := merged_sources[d]; merged do file = source
				row.detail = fmt.aprintf("%s.%s", item.info.name, variant_text(file, d.variants[item.variant]))
			}
		case .Type:
			row.kind = "type"
			if item.info != nil {
				row.detail = type_signature(item.info)
				if s := symbol_of_type(item.info); s.def_file != nil && s.kind == .Type && !s.generated do row.doc = comment_at(s.def_file.text, s.def_at)
			}
		case .Type_Parameter:
			row.kind = "type-parameter"
		case .Package:
			row.kind = "package"
			if item.pkg != nil do row.detail = fmt.aprintf("package %s", import_path(item.pkg))
		case .Keyword:
			row.kind = "keyword"
		case .Sql:
			row.kind = "sql"
			row.detail = item.detail
		}
		append(&rows, row)
	}
	// What's typed is the start of what's meant, in any case, and exact-case matches come first.
	wanted := strings.to_lower(typed)
	kept := make([dynamic]Row)
	for row in rows {
		row := row
		name := row.name
		// `import ht` finds `std/http` too, after what starts with what's typed.
		if importing && strings.has_prefix(name, STD) && !strings.has_prefix(strings.to_lower(name), wanted) {
			name = name[len(STD):]
			row.rank += 500
		}
		if !strings.has_prefix(strings.to_lower(name), wanted) do continue
		if !strings.has_prefix(name, typed) do row.rank += 1000
		append(&kept, row)
	}
	slice.sort_by(kept[:], proc(a, b: Row) -> bool {
		if a.rank != b.rank do return a.rank < b.rank
		return a.name < b.name
	})
	for row in kept do say(&answer, "complete", row.kind, row.name, row.detail, row.doc)
	if len(kept) == 0 do say(&answer, "none", "there's nothing to offer here")
	return answer
}

@(private = "file")
query_symbols :: proc(path: string) -> Answer {
	answer: Answer
	key := key_of_path(path)
	file := new(Source_File)
	file.path = path
	if strings.has_prefix(key, "<") {
		for e in embedded_files() {
			if fmt.tprintf("<%s>", e.name) == key do file.text = e.text
		}
		file.internal = true // a standard library's or a prelude's, whose `$x` are their own
	} else {
		file.text = read_source(key)
	}
	if !strings.has_suffix(key, ".slop") && !strings.has_suffix(key, ".slop>") {
		say(&answer, "none", "that isn't Sloppy")
		return answer
	}
	ast := parse_file(file)
	Row :: struct {
		kind, name: string,
		offset:     int,
		length:     int,
		depth:      int,
	}
	rows := make([dynamic]Row)
	fields_of :: proc(rows: ^[dynamic]Row, fields: []Field_Decl, depth: int) {
		for f in fields do append(rows, Row{"field", f.name, f.pos.offset, len(f.name), depth})
	}
	for d in ast.types {
		append(&rows, Row{"type", d.name, d.pos.offset, len(d.name), 0})
		if d.kind == .Distinct && d.held_name != "" do append(&rows, Row{"field", d.held_name, d.held_pos.offset, len(d.held_name), 1})
		fields_of(&rows, d.fields, 1)
		for v in d.variants {
			append(&rows, Row{"variant", v.name, v.pos.offset, len(v.name), 1})
			fields_of(&rows, v.fields, 2)
		}
	}
	for d in ast.interfaces {
		append(&rows, Row{"interface", d.name, d.pos.offset, len(d.name), 0})
		for m in d.methods do append(&rows, Row{"method", m.name, m.pos.offset, len(m.name), 1})
	}
	for d in ast.fns {
		if d.is_generated || d.default_of != nil || strings.has_prefix(d.name, "$") do continue
		kind := d.is_component ? "component" : (d.owner != "" ? "method" : "function")
		name := d.owner != "" ? fmt.aprintf("%s.%s", d.owner, d.name) : d.name
		append(&rows, Row{kind, name, d.pos.offset, max(d.end - d.pos.offset, 1), 0})
	}
	for d in ast.consts do append(&rows, Row{"constant", d.name, d.pos.offset, max(d.end - d.pos.offset, 1), 0})
	for d in ast.tests do append(&rows, Row{"test", d.name, d.pos.offset, 4, 0})
	for d in ast.sql.schemas do append(&rows, Row{"schema", d.engine != "" ? d.engine : "schema", d.pos.offset, 6, 0})
	slice.stable_sort_by(rows[:], proc(a, b: Row) -> bool {return a.offset < b.offset})
	for row in rows {
		line, column := line_and_column(file, row.offset)
		say(&answer, "symbol", row.kind, row.name, fmt.tprintf("%d", line), fmt.tprintf("%d", column), fmt.tprintf("%d", row.length), fmt.tprintf("%d", row.depth))
	}
	return answer
}

@(private = "file")
refuse :: proc(answer: ^Answer, message: string, help := "", file: ^Source_File = nil, offset := 0) -> Answer {
	answer.code = 1
	clear(&answer.lines)
	if file != nil {
		path, line, column := place_fields(file, offset)
		say(answer, "refused", message, help, path, line, column)
	} else {
		say(answer, "refused", message, help, "", "", "")
	}
	return answer^
}

@(private = "file")
Edit :: struct {
	file:         ^Source_File,
	path:         string,
	offset:       int, // in `file.text`
	at:           int, // in that file alone
	length:       int,
	text:         string,
	name_in_text: int, // where the new name is in `text`, or -1 if it's the old name that's being given a label
}

@(private = "file")
add_edit :: proc(edits: ^[dynamic]Edit, use: ^Use, offset, length: int, text: string, name_in_text: int) {
	for e in edits {
		if e.file == use.file && e.offset == offset && e.length == length && e.text == text do return
	}
	append(edits, Edit{use.file, use.path, offset, offset - part_start(use.file, offset), length, text, name_in_text})
}

@(private = "file")
is_capitalised :: proc(name: string) -> bool {
	return len(name) > 0 && name[0] >= 'A' && name[0] <= 'Z'
}

// Why this can't be renamed, from what it is alone, before looking at any uses. Empty if nothing rules it out.
@(private = "file")
refusal_for_symbol :: proc(s: Symbol, new_name: string) -> (message, help: string) {
	switch s.kind {
	case .Builtin:
		return fmt.tprintf("`%s` is built in", s.name), ""
	case .Self:
		return "`self` is what a method's value is always called", ""
	case .Package:
		return fmt.tprintf("`%s` is the name of a package, which comes from its directory", s.name), fmt.tprintf("Rename the directory, or write `import ... as %s` in this file.", new_name)
	case .Local, .Parameter, .Constant, .Function, .Method, .Type, .Field, .Variant, .Type_Parameter, .Import_Alias:
	}
	if s.fn != nil && strings.has_prefix(s.fn.decl.shown_as, "step ") {
		return "a step has a sentence, not a name, and lines of a `.feature` file are matched against it", "Change the sentence where the step is declared, and the lines that it's to match."
	}
	if s.generated {
		return fmt.tprintf("`%s` is generated, from SQL or a type's `where`, so nothing wrote that name", s.name), "Change what it comes from, such as the column it's named after."
	}
	if strings.has_prefix(s.key.path, "<") {
		return fmt.tprintf("`%s` belongs to the compiler's own libraries, which can't be changed from here", s.name), ""
	}
	if s.fn != nil && s.fn.decl.is_extern {
		return fmt.tprintf("`%s` is what C calls it, and C wouldn't be told", s.name), "Wrap it in a Sloppy function with the name you'd rather have."
	}
	if s.kind == .Type && s.info != nil && s.info.kind == .Foreign {
		return fmt.tprintf("`%s` is declared for C", s.name), ""
	}
	if s.kind == .Type && s.info != nil {
		if _, word, inline := inline_change_brace(s.info); inline {
			field := s.info.pkg.file.text[s.info.pos.offset:][:word]
			return fmt.tprintf("`%s` is named after the change it's in and its field `%s`, so nothing wrote that name", s.name, field), fmt.tprintf("Rename either of those, which renames this with it, or declare a change by a name of your own and write `%s: ThatChange`.", field)
		}
	}
	// Its name is what's on the wire, so everything would still check and clients would stop understanding it.
	// What a type of one value holds goes on the wire as itself, so its name is only the program's.
	if (s.kind == .Field || s.kind == .Variant) && s.info != nil && s.info.type_decl != nil && s.info.type_decl.kind != .Distinct {
		if says := says_marshal(s.info.type_decl); says != nil && len(says.v.(Type_Name).args) == 0 {
			return fmt.tprintf("`%s` is part of what `%s: Marshal` reads and writes, so renaming it would change that without an error", s.name, s.info.name), ""
		}
	}
	// A method an interface gives a default for is taken by a type that doesn't write it. So renaming a type's own would leave that type
	// with the default, with everything still checking. The other way round is `parted_from_a_default`, once the whole project is indexed.
	if s.kind == .Method && s.fn != nil && s.fn.owner != nil {
		if of := s.fn.owner; of.kind != .Interface && s.fn.taken == nil {
			for target in of.conforms {
				said := prune(target)
				if said.kind == .Named && s.name in said.info.method_defaults {
					return fmt.tprintf("`%s.%s` is `%s`'s `%s`, written in place of its default, so renaming it would leave `%s` with the default, without an error", of.name, s.name, said.info.name, s.name, of.name), fmt.tprintf("Change the name by hand, here and where `%s` declares it, or take this method out if the default is what's wanted.", said.info.name)
				}
			}
		}
	}
	if s.kind == .Function || s.kind == .Method {
		for special in ([]string{"main", "toString", "compare", "marshal", "unmarshal"}) {
			if s.name == special do return fmt.tprintf("`%s` is a name the language looks for, so renaming it would change what the program does without an error", special), ""
			if new_name == special do return fmt.tprintf("`%s` is a name the language looks for, so this would change what the program does without an error", special), ""
		}
		// A type of one value with a rule is read from the wire through its own `of`, if that takes what's on the wire.
		if owner := s.fn != nil ? s.fn.owner : nil; owner != nil && owner.kind == .Distinct && owner.type_decl != nil && owner.type_decl.rule != nil && (s.name == "of" || new_name == "of") {
			return fmt.tprintf("`%s.of` is a name the language looks for, so this would change what the program does without an error", owner.name), ""
		}
	}
	return "", ""
}

// One word that could be a name, of the same kind as the one it replaces, since whether a name starts with a capital changes how a pattern reads it.
@(private = "file")
refusal_for_name :: proc(old, new_name: string) -> string {
	if new_name == old do return fmt.tprintf("it's already called `%s`", old)
	throwaway := new(Source_File)
	tokens := tokenize(throwaway, new_name)
	if len(tokens) != 2 || tokens[0].kind != .Ident || tokens[0].text != new_name || tokens[1].kind != .EOF {
		if _, is_keyword := keyword_kind(new_name); is_keyword do return fmt.tprintf("`%s` is a keyword", new_name)
		return fmt.tprintf("`%s` isn't a name", new_name)
	}
	if new_name == "_" do return "`_` is how to say a name isn't wanted, so nothing can be called that"
	// `$x` isn't a name a program can write, which `tokenize` has said, and a program's `sl_x` is its own like any other: one the prelude has, as
	// `sl_json_new`, is refused as any prelude name is, by checking again.
	if new_name == "self" do return "`self` is what a method's value is always called"
	if is_capitalised(old) != is_capitalised(new_name) {
		return fmt.tprintf("`%s` %s with a capital and `%s` %s, and that changes what a pattern means", old, is_capitalised(old) ? "starts" : "doesn't start", new_name, is_capitalised(new_name) ? "does" : "doesn't")
	}
	return ""
}

// A word spelled like this that nothing's been resolved for: it might be this name in code that didn't check, and leaving it alone could break it.
@(private = "file")
find_unknown_word :: proc(index: ^Index, s: Symbol, scope_file: ^Source_File, word: string) -> (^Source_File, int, bool) {
	Scan :: struct {
		file:     ^Source_File,
		from, to: int,
	}
	scans := make([dynamic]Scan, context.temp_allocator)
	if !reaches_other_packages(s) && scope_file != nil && s.kind != .Function && s.kind != .Type && s.kind != .Constant {
		// The file for an import's name, and the enclosing function for a local.
		span := s.kind == .Import_Alias ? Span{} : body_around(index, scope_file, s.def_at)
		if s.kind == .Import_Alias || span.from == 0 && span.to == len(scope_file.text) {
			start := part_start(scope_file, s.def_at)
			end := len(scope_file.text)
			for part in scope_file.parts {
				if part.start == start do end = part.end
			}
			append(&scans, Scan{scope_file, start, end})
		} else {
			append(&scans, Scan{scope_file, span.from, span.to})
		}
	} else {
		seen := make(map[^Source_File]bool, context.temp_allocator)
		for pkg in index.packages {
			if pkg.file in seen do continue
			seen[pkg.file] = true
			if len(pkg.file.parts) == 0 {
				append(&scans, Scan{pkg.file, 0, len(pkg.file.text)})
			} else {
				for part in pkg.file.parts do if !part.not_sloppy do append(&scans, Scan{pkg.file, part.start, part.end})
			}
		}
	}
	known := make(map[int]bool, context.temp_allocator)
	for scan in scans {
		clear(&known)
		for &use in index.uses {
			if use.file == scan.file do known[use.offset] = true
		}
		if offset, found := unknown_in(scan.file, scan.from, scan.to, word, index, &known); found {
			return scan.file, offset, true
		}
	}
	return nil, 0, false
}

@(private = "file")
unknown_in :: proc(file: ^Source_File, from, to: int, word: string, index: ^Index, known: ^map[int]bool) -> (int, bool) {
	throwaway := new(Source_File)
	throwaway.internal = file.internal
	tokens := tokenize(throwaway, file.text[from:to], Pos{from, 1, 1})
	for t in tokens {
		#partial switch t.kind {
		case .Ident:
			if (word != "" && t.text != word) || t.pos.offset in known do continue
			unnamed := false
			for span in index.unnamed do unnamed = unnamed || (span.file == file && t.pos.offset >= span.from && t.pos.offset < span.to)
			if !unnamed do return t.pos.offset, true
		case .String, .Sql_Block, .Literal_Block:
			// What's in `${...}` is code, whatever's around it.
			i := 0
			for i + 1 < len(t.text) {
				if t.kind != .Literal_Block && t.text[i] == '\\' {
					i += 2
					continue
				}
				if t.text[i] == '$' && t.text[i + 1] == '{' {
					end, _ := skip_interpolation(t.text, i)
					if offset, found := unknown_in(file, t.pos.offset + i + 2, t.pos.offset + max(end - 1, i + 2), word, index, known); found do return offset, true
					i = max(end, i + 2)
					continue
				}
				i += 1
			}
		}
	}
	return 0, false
}

// Each use as the text it needs to become. `{ lines }` keeps the other name it's also standing for.
@(private = "file")
edits_for :: proc(uses: []^Use, old, new_name: string, made: []Made_Name = nil) -> []Edit {
	edits := make([dynamic]Edit)
	// A change written inside another is renamed with what it's named after. It's another name, and what it is gets checked like anything else that isn't renamed.
	uses := uses
	kept := make([dynamic]^Use, context.temp_allocator)
	outer: for use in uses {
		for m in made {
			if use.symbol.key != m.key do continue
			add_edit(&edits, use, use.offset, use.length, m.new_name, -1)
			continue outer
		}
		append(&kept, use)
	}
	uses = kept[:]
	// `T { t.x }` where the field of `T` and of `t` are one field: the same word, the same change.
	both := make(map[Sym_Key]bool)
	for use in uses {
		if use.shorthand == .Record_Field {
			for other in uses {
				if other.shorthand == .Record_Path && other.path == use.path && other.at == use.at do both[Sym_Key{use.path, use.at}] = true
			}
		}
	}
	for use in uses {
		is_both := Sym_Key{use.path, use.at} in both
		switch use.shorthand {
		case .None, .Change_Item:
			add_edit(&edits, use, use.offset, use.length, new_name, 0)
		case .View_Item:
			// The view keeps its field's name, and so what a client sees: `{ name }` becomes `{ name = fullName }`.
			add_edit(&edits, use, use.insert_at, 0, fmt.aprintf(" = %s", new_name), 3)
		case .View_Field:
			if use.insert_at < 0 {
				add_edit(&edits, use, use.offset, 0, fmt.aprintf("%s = ", new_name), 0)
			} else {
				// `home: HomeCard` becomes `place: HomeCard = home`.
				add_edit(&edits, use, use.offset, use.length, new_name, 0)
				add_edit(&edits, use, use.insert_at, 0, fmt.aprintf(" = %s", old), -1)
			}
		case .Pattern_Field, .Record_Field:
			if is_both {
				add_edit(&edits, use, use.offset, use.length, new_name, 0)
			} else {
				add_edit(&edits, use, use.insert_at, 0, fmt.aprintf("%s: ", new_name), 0)
			}
		case .Pattern_Name, .Record_Value:
			add_edit(&edits, use, use.offset, use.length, fmt.aprintf("%s: %s", old, new_name), len(old) + 2)
		case .Record_Path:
			if !is_both do add_edit(&edits, use, use.insert_at, 0, fmt.aprintf("%s: ", old), -1)
			add_edit(&edits, use, use.offset, use.length, new_name, 0)
		case .Into_Copy:
			// Matched by name, with nothing written to change: what's renamed on one side and not the other is an error the check finds.
		}
	}
	slice.sort_by(edits[:], proc(a, b: Edit) -> bool {
		if a.path != b.path do return a.path < b.path
		if a.at != b.at do return a.at < b.at
		return a.length < b.length
	})
	return edits[:]
}

@(private = "file")
overlapping :: proc(edits: []Edit) -> bool {
	for i in 1 ..< max(len(edits), 1) {
		if edits[i - 1].path == edits[i].path && edits[i - 1].at + edits[i - 1].length > edits[i].at do return true
	}
	return false
}

@(private = "file")
forward :: proc(edits: []Edit, path: string, at: int) -> int {
	moved := at
	for e in edits {
		if e.path != path do continue
		if e.at < at || (e.at == at && e.length == 0) do moved += len(e.text) - e.length
	}
	return moved
}

@(private = "file")
Use_Key :: struct {
	path: string,
	at:   int,
	key:  Sym_Key,
}

@(private = "file")
query_rename :: proc(place: Place, new_name: string) -> Answer {
	answer: Answer
	key := key_of_path(place.path)
	index: Index
	first := target_of_file(key)
	pkg := index_target(&index, first)
	cursor, found := find_cursor(pkg, key, place)
	if !found do return refuse(&answer, "that isn't in this program, or it's past the end of the file")
	use := use_at(&index, cursor, .Name)
	if use == nil do return refuse(&answer, "there's no name here to rename", "", cursor.file, cursor.offset)
	s := use.symbol
	if problem := refusal_for_name(s.name, new_name); problem != "" do return refuse(&answer, problem)
	clash, is_clash := clash_at(cursor.file, use)
	targets: []Target
	// A change's field is the field of what it changes, which can be another package's, so the rest of the project is indexed before deciding what's renamed.
	if !is_clash && is_change_field(s) do targets = index_rest_of_project(&index, first, s)
	s = rename_root(&index, s)
	if message, help := refusal_for_symbol(s, new_name); message != "" do return refuse(&answer, message, help, cursor.file, cursor.offset)

	uses := make([dynamic]^Use)
	keys := make(map[Sym_Key]bool)
	made: []Made_Name
	if is_clash {
		keys[s.key] = true
		// The second of two declarations in a package's files, which the checker ignored, so uses of the name in its own file mean the first. Only that file changes.
		targets = slice.clone([]Target{first})
		file := cursor.file
		first_key := Sym_Key{path_key(file, clash.first), clash.first - part_start(file, clash.first)}
		from, to := part_start(file, clash.second), len(file.text)
		for part in file.parts {
			if part.start == from do to = part.end
		}
		known := make(map[int]bool, context.temp_allocator)
		for &candidate in index.uses {
			if candidate.file != file || candidate.offset < from || candidate.offset >= to do continue
			known[candidate.offset] = true
			if candidate.symbol.key == s.key || candidate.symbol.key == first_key do append(&uses, &candidate)
		}
		if offset, unknown := unknown_in(file, from, to, s.name, &index, &known); unknown do return refuse_unknown(&answer, &index, s.name, file, offset)
	} else {
		if targets == nil do targets = index_rest_of_project(&index, first, s)
		if message, help, file, offset := parted_from_a_default(&index, s, new_name); message != "" do return refuse(&answer, message, help, file, offset)
		keys = named_together(&index, s)
		made = renamed_changes(&index, keys, new_name)
		for &candidate in index.uses {
			if candidate.symbol.key in keys || asked_by_has(candidate.symbol, s) do append(&uses, &candidate)
			for m in made do if candidate.symbol.key == m.key do append(&uses, &candidate)
		}
		// Code that doesn't check might mean this name in places that can't be known, so the rename is only sure if there are none. Mistakes elsewhere in the code aren't a reason to refuse.
		if file, offset, unknown := find_unknown_word(&index, s, s.def_file, s.name); unknown do return refuse_unknown(&answer, &index, s.name, file, offset)
	}

	edits := edits_for(uses[:], s.name, new_name, made)
	if overlapping(edits) do return refuse(&answer, fmt.tprintf("the places `%s` is written overlap, which isn't something a rename can do", s.name), "", cursor.file, cursor.offset)
	for e in edits {
		if strings.has_prefix(e.path, "<") do return refuse(&answer, fmt.tprintf("`%s` is written in the compiler's own libraries", s.name), "", e.file, e.offset)
	}

	if problem, file, offset, help := check_rename(&index, targets, edits, s, keys, made, new_name, is_clash ? uses[:] : nil); problem != "" {
		return refuse(&answer, problem, help, file, offset)
	}

	files := make(map[string]bool, context.temp_allocator)
	for e in edits do files[e.path] = true
	say(&answer, "rename", s.name, new_name, fmt.tprintf("%d", len(edits)), fmt.tprintf("%d", len(files)))
	for e in edits {
		path, line, column := place_fields(e.file, e.offset)
		say(&answer, "edit", path, line, column, fmt.tprintf("%d", e.length), e.text)
	}
	// A change can only call its field what the changed type calls it, so it's renamed too, and a `Marshal` one is then sent under the new
	// name, which nothing in the program would notice.
	Note :: struct {
		use:  ^Use,
		text: string,
	}
	notes := make([dynamic]Note, context.temp_allocator)
	for &u in index.uses {
		if !u.is_def || u.symbol.key == s.key || u.symbol.key not_in keys || u.symbol.info == nil || u.symbol.info.type_decl == nil do continue
		says := says_marshal(u.symbol.info.type_decl)
		if says == nil || len(says.v.(Type_Name).args) > 0 do continue
		seen := false
		for n in notes do seen = seen || n.use.symbol.key == u.symbol.key
		if seen do continue
		append(&notes, Note{&u, fmt.tprintf("`%s: Marshal` changes `%s`, which is renamed with it, so a client sends `%s` for it now, and `setFields` says that", u.symbol.info.name, s.name, new_name)})
	}
	slice.sort_by(notes[:], proc(a, b: Note) -> bool {
		if a.use.path != b.use.path do return a.use.path < b.use.path
		return a.use.at < b.use.at
	})
	for n in notes {
		path, line, column := place_fields(n.use.file, n.use.offset)
		say(&answer, "note", path, line, column, n.text)
	}
	// A `has` arm asks whatever type it's made for, so which method it means isn't known until then, and renaming one renames it for all.
	for u in uses {
		if u.symbol.key.path != HAS_ARM || !strings.has_prefix(u.file.text[u.offset - min(u.offset, len("has ")):], "has ") do continue
		others := make([dynamic]string, context.temp_allocator)
		for pkg in c.packages {
			for _, info in pkg.types {
				if info != s.info && s.name in info.methods do append(&others, fmt.tprintf("`%s.%s`", info.name, s.name))
			}
		}
		slice.sort(others[:])
		also := len(others) > 0 ? fmt.tprintf(", so %s no longer has what it asks for", strings.join(others[:], ", ")) : ""
		path, line, column := place_fields(u.file, u.offset)
		say(&answer, "note", path, line, column, fmt.tprintf("`has %s` asks any type for a method of that name, so it's renamed for every type%s", s.name, also))
	}
	return answer
}

// Renaming an interface's method that has a default, where a type anywhere in the project writes its own: the type's would stop being the
// interface's, and the type would take the default, with everything still checking. Where there's no default that's an error, which is
// what refuses it.
@(private = "file")
parted_from_a_default :: proc(index: ^Index, s: Symbol, new_name: string) -> (message, help: string, file: ^Source_File, offset: int) {
	if s.kind != .Method || s.fn == nil || s.fn.owner == nil || s.fn.owner.kind != .Interface do return
	for use in index.uses {
		own := use.symbol.fn
		if !use.is_def || use.symbol.kind != .Method || use.symbol.name != s.name || own == nil || own.owner == nil || own.owner.kind == .Interface || own.taken != nil do continue
		for target in own.owner.conforms {
			said := prune(target)
			if said.kind != .Named || said.info.kind != .Interface || s.name not_in said.info.method_defaults do continue
			if symbol_of_fn(said.info.methods[s.name]).key != s.key do continue
			return fmt.tprintf("`%s` writes its own `%s`, which would stop being `%s`'s and leave it with the default, without an error", own.owner.name, s.name, said.info.name), fmt.tprintf("Change the name by hand, here and on `%s.%s`, or take that method out first if the default is what's wanted.", own.owner.name, s.name), use.file, use.offset
		}
	}
	return
}

// What a `match type` arm such as `has toWire` names, and what's called on the value inside it.
@(private = "file")
HAS_ARM :: "<builtin match type has>"

// Whether `use` is a `has` arm's name, or a call inside one, that asks for a method of the name `s` has.
@(private = "file")
asked_by_has :: proc(use, s: Symbol) -> bool {
	return use.key.path == HAS_ARM && use.name == s.name && s.kind == .Method
}

// A change's field is the field of what it changes, and a change of a change's field is that one's, so this follows to the end, which is what's renamed.
@(private = "file")
rename_root :: proc(index: ^Index, s: Symbol) -> Symbol {
	s := s
	for _ in 0 ..< 16 {
		next, linked := index.links[s.key]
		if !linked do break
		s = next
	}
	return s
}

// Everything with the same name as `root` because it's a change's field that is `root`, however many changes away.
@(private = "file")
named_together :: proc(index: ^Index, root: Symbol) -> map[Sym_Key]bool {
	keys := make(map[Sym_Key]bool)
	keys[root.key] = true
	for key, field in index.links {
		if rename_root(index, field).key == root.key do keys[key] = true
	}
	return keys
}

@(private = "file")
is_change_field :: proc(s: Symbol) -> bool {
	return s.kind == .Field && s.info != nil && s.info.type_decl != nil && s.info.type_decl.derived != nil && s.info.type_decl.derived.changes
}

// A word a rename can't be sure about. In a function declared in two files, it's in the second one's body, which is never checked, so that one should be renamed first.
@(private = "file")
refuse_unknown :: proc(answer: ^Answer, index: ^Index, name: string, file: ^Source_File, offset: int) -> Answer {
	line, column := line_and_column(file, offset)
	span := body_around(index, file, offset)
	for clash in c.name_clashes {
		if clash.file == file && clash.second >= span.from && clash.second < span.to && span.to - span.from < len(file.text) {
			return refuse(answer, fmt.tprintf("can't be sure about `%s` at line %d, column %d, because it's in the `%s` that's declared in two files, and only the first is checked", name, line, column, clash.name), fmt.tprintf("Rename that `%s` first.", clash.name), file, offset)
		}
	}
	return refuse(answer, fmt.tprintf("can't be sure about `%s` at line %d, column %d, because the compiler couldn't work out what it is", name, line, column), "Fix what's wrong there, and try again.", file, offset)
}

// The clash this is the second declaration of, as the checker that's just run saw it.
@(private = "file")
clash_at :: proc(file: ^Source_File, use: ^Use) -> (Name_Clash, bool) {
	if !use.is_def do return {}, false
	for clash in c.name_clashes {
		if clash.file == file && clash.second == use.offset && clash.name == use.symbol.name do return clash, true
	}
	return {}, false
}

// Whether there's a name here a rename could be for, and which part of the text it is, before anyone has to think of a new one. It says what `query_rename` would without
// a new name: looking at the whole project and at the new name waits until that's asked.
@(private = "file")
query_prepare_rename :: proc(place: Place) -> Answer {
	answer: Answer
	key := key_of_path(place.path)
	index: Index
	pkg := index_target(&index, target_of_file(key))
	cursor, found := find_cursor(pkg, key, place)
	if !found do return refuse(&answer, "that isn't in this program, or it's past the end of the file")
	use := use_at(&index, cursor, .Name)
	if use == nil do return refuse(&answer, "there's no name here to rename", "", cursor.file, cursor.offset)
	if message, help := refusal_for_symbol(rename_root(&index, use.symbol), "NAME"); message != "" do return refuse(&answer, message, help, cursor.file, cursor.offset)
	path, line, column := place_fields(use.file, use.offset)
	say(&answer, "prepare-rename", path, line, column, fmt.tprintf("%d", use.length), use.symbol.name)
	return answer
}

// Makes the change for real, in memory, and checks everything again. Whatever it would clash with, shadow or capture, or an interface it would stop satisfying, shows up as a new
// error or as a name meaning something else, so this doesn't have to know the rules that would be broken. Empty if everything means what it did.
@(private = "file")
check_rename :: proc(index: ^Index, targets: []Target, edits: []Edit, s: Symbol, keys: map[Sym_Key]bool, made: []Made_Name, new_name: string, renamed: []^Use) -> (problem: string, file: ^Source_File, offset: int, help: string) {
	// Each edit says what the file becomes; what was given is put back for whoever asks next.
	saved := make(map[string]string)
	defer {
		clear(&source_overrides)
		for path, text in saved do source_overrides[path] = text
	}
	for path, text in source_overrides do saved[path] = text

	i := 0
	for i < len(edits) {
		j := i
		for j < len(edits) && edits[j].path == edits[i].path do j += 1
		source := edits[i].file
		start := part_start(source, edits[i].offset)
		end := len(source.text)
		for part in source.parts {
			if part.start == start do end = part.end
		}
		b := strings.builder_make()
		from := start
		for e in edits[i:j] {
			strings.write_string(&b, source.text[from:e.offset])
			strings.write_string(&b, e.text)
			from = e.offset + e.length
		}
		strings.write_string(&b, source.text[from:end])
		source_overrides[edits[i].path] = strings.to_string(b)
		i = j
	}

	after: Index
	for target in targets do index_target(&after, target)

	// Each new error, by where it would have been.
	before_errors := make(map[Sym_Key]bool)
	for e in index.errors do before_errors[Sym_Key{e.path, forward(edits, e.path, e.at)}] = true
	for e in after.errors {
		if (Sym_Key{e.path, e.at}) not_in before_errors {
			line, column := line_and_column(e.file, e.offset)
			return fmt.tprintf("this would cause an error, at line %d, column %d: %s", line, column, e.message), nil, 0, e.help
		}
	}

	new_uses := make(map[Use_Key]bool)
	for &use in after.uses do new_uses[Use_Key{use.path, use.at, use.symbol.key}] = true

	// Where the new name ends up, and so what it's known by now.
	result_of :: proc(edits: []Edit, e: Edit) -> int {
		return forward(edits, e.path, e.at) - (e.length == 0 ? len(e.text) : 0) + max(e.name_in_text, 0)
	}
	// Everything renamed together (as a change's field is with its record's), where it's declared now. A view's own field that's given a
	// name in front of `=` stays where it was.
	new_keys := make(map[Sym_Key]bool)
	for key in keys {
		moved := Sym_Key{key.path, forward(edits, key.path, key.at)}
		for e in edits {
			if e.path == key.path && e.at == key.at && e.name_in_text >= 0 do moved.at = result_of(edits, e)
		}
		new_keys[moved] = true
	}
	means_it :: proc(new_uses: map[Use_Key]bool, new_keys: map[Sym_Key]bool, path: string, at: int) -> bool {
		for key in new_keys do if (Use_Key{path, at, key}) in new_uses do return true
		return false
	}
	for e in edits {
		if e.name_in_text < 0 do continue
		// A `has` arm renamed with it asks for the new name, as it would of any type, so it's still the language's own.
		if s.kind == .Method && (Use_Key{e.path, result_of(edits, e), Sym_Key{HAS_ARM, 0}}) in new_uses do continue
		if !means_it(new_uses, new_keys, e.path, result_of(edits, e)) {
			line, column := line_and_column(e.file, e.offset)
			return fmt.tprintf("`%s` at line %d, column %d wouldn't mean the same thing any more", new_name, line, column), e.file, e.offset, ""
		}
	}
	// What's generated for a type, as a view's `from`, is known by the type's name, which is what's renamed.
	renamed_types := make(map[string]string, context.temp_allocator)
	if s.kind == .Type do renamed_types[s.name] = new_name
	for m in made do renamed_types[m.old] = m.new_name
	moved_key :: proc(edits: []Edit, key: Sym_Key, renamed_types: map[string]string) -> Sym_Key {
		GENERATED :: "<generated "
		if strings.has_prefix(key.path, GENERATED) {
			if dot := strings.index_byte(key.path, '.'); dot > 0 {
				if to, renamed := renamed_types[key.path[len(GENERATED):dot]]; renamed do return Sym_Key{fmt.tprintf("%s%s%s", GENERATED, to, key.path[dot:]), key.at}
			}
		}
		return Sym_Key{key.path, forward(edits, key.path, key.at)}
	}
	// A clash's second declaration, renamed, takes what's in its file from the first: `x` in `Slot { x: 1 }` was the first `Slot`'s field, and becomes its own.
	Member_Key :: struct {
		path:        string,
		at:          int,
		kind:        Sym_Kind,
		name, owner: string,
	}
	owner_of :: proc(s: Symbol) -> string {
		if s.kind == .Parameter && s.fn != nil do return s.fn.name
		if (s.kind == .Field || s.kind == .Variant || s.kind == .Method) && s.info != nil do return s.info.name
		return ""
	}
	taken_over := make(map[Member_Key]bool)
	if renamed != nil {
		for &use in after.uses {
			if use.path == s.key.path && owner_of(use.symbol) == new_name do taken_over[Member_Key{use.path, use.at, use.symbol.kind, use.symbol.name, new_name}] = true
		}
	}
	for &use in index.uses {
		// What a rename makes refer to it, as with a clash's second declaration, is checked above.
		if use.symbol.key in keys || slice.contains(renamed, &use) do continue
		if renamed != nil && use.path == s.key.path && owner_of(use.symbol) == s.name {
			if (Member_Key{use.path, forward(edits, use.path, use.at), use.symbol.kind, use.symbol.name, new_name}) in taken_over do continue
		}
		new_at := forward(edits, use.path, use.at)
		// `T { a.x }` with `a`'s `x` renamed: `T`'s `x` is now the label put in front of it. And `home: HomeCard` with the view's `home` renamed:
		// the record's `home` is now after `=`.
		if use.shorthand == .Record_Field || use.shorthand == .View_Item {
			label_at := use.insert_at - part_start(use.file, use.insert_at)
			for e in edits {
				if e.path == use.path && e.at == label_at && e.length == 0 && e.name_in_text < 0 do new_at = result_of(edits, e) + max(strings.index(e.text, use.symbol.name), 0)
			}
		}
		if (Use_Key{use.path, new_at, moved_key(edits, use.symbol.key, renamed_types)}) not_in new_uses {
			line, column := line_and_column(use.file, use.offset)
			return fmt.tprintf("`%s` at line %d, column %d would then mean something else", use.symbol.name, line, column), use.file, use.offset, ""
		}
	}
	// And nothing else came to mean this.
	placed := make(map[Sym_Key]bool)
	for e in edits {
		if e.name_in_text >= 0 do placed[Sym_Key{e.path, result_of(edits, e)}] = true
	}
	for &use in after.uses {
		if use.shorthand == .Into_Copy do continue
		if use.symbol.key in new_keys && (Sym_Key{use.path, use.at}) not_in placed {
			line, column := line_and_column(use.file, use.offset)
			return fmt.tprintf("`%s` at line %d, column %d would then mean this, and it doesn't now", use.symbol.name, line, column), nil, 0, ""
		}
	}
	return "", nil, 0, ""
}

query_answer_lines :: proc(command: string, place_text: string, new_name := "") -> (lines: []string, code: int) {
	place, ok := parse_place(place_text)
	if !ok && command != "symbols" && command != "library-files" do return nil, 2
	answer: Answer
	switch command {
	case "library-files": answer = query_library_files()
	case "definition": answer = query_definition(place)
	case "references": answer = query_references(place)
	case "hover": answer = query_hover(place)
	case "complete": answer = query_complete(place)
	case "rename": answer = query_rename(place, new_name)
	case "prepare-rename": answer = query_prepare_rename(place)
	case "symbols": answer = query_symbols(place_text)
	}
	return answer.lines[:], answer.code
}

// Every word in a program that nothing's been resolved for, as `file:line:column word`, for a test to check there are none.
unknown_words_of :: proc(path: string) -> []string {
	index: Index
	pkg := index_target(&index, Target{path = path})
	known := make(map[int]bool)
	for &use in index.uses do known[use.offset] = true
	out := make([dynamic]string)
	for part in parts_of(pkg.file) {
		if part.not_sloppy do continue
		for {
			offset, found := unknown_in(pkg.file, part.start, part.end, "", &index, &known)
			if !found do break
			known[offset] = true
			line, column := line_and_column(pkg.file, offset)
			_, word := word_around(pkg.file.text, offset)
			append(&out, fmt.aprintf("%s:%d:%d %s", part.path, line, column, word))
		}
	}
	return out[:]
}

// The program a file is part of, checked as `sloppy check` would, or nil if it's inside the compiler.
checked_program_of :: proc(path: string) -> ^Source_File {
	key := key_of_path(path)
	if strings.has_prefix(key, "<") do return nil
	file := load_file(target_of_file(key).path)
	check_program(file)
	ask_rules_to_check(file)
	if !program_has_errors(file) do check_as_built(file)
	return file
}

// Clears what each run leaves in these, for when several run in one process and what they point at is freed.
query_reset :: proc() {
	real_paths = nil
	source_overrides = nil
	extracted_dir = ""
}
