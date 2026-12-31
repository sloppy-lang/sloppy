package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/posix"

import sql "../sql"

// A directory is a package, and its files share what they declare. Imports are per file, and names can reach a program in three ways:
// `time.PlainDate`, a name listed in `{ ... }`, or all of a package's with `.*`. The program's own declarations always win.

Package :: struct {
	name:    string, // what code calls it, unless an import says `as`: the last word of its path
	path:    string, // what an `import` names: `editor/ui`, or a library's name
	dir:     string, // its real path, for telling whether two imports are the same package. Empty for a library
	project: ^Project, // the project it belongs to, where its own imports start. Nil for a library
	exported: bool, // whether other projects can import it, so what it shows can't be made of what they can't
	file:    ^Source_File,
	ast:     ^File_AST,
	lib:     ^Library,
	types:   map[string]^Named_Info,
	fns:     map[string]^Fn_Info,
	consts:  map[string]^Binding,
	imports: []File_Imports, // by the package file that wrote them
	row_count_queries: map[string]bool, // the generated functions for statements that only say how many rows they touched
	// What a lint keeps of its queries, for lint_undone.odin: the generated functions for those that write, and whether one is a `begin` or the like.
	writing_queries: map[string]Query_Write,
	begins_by_hand:  bool,
	failed:  bool, // an import already reported, so what's asked of it isn't reported too
	hinted:  map[string]int, // names already reported as needing an import, by where
	step_lines: [dynamic]Step_Line, // each line of a `.feature` file and the step it was bound to, for an editor: see gherkin.odin
	// What's generated for this package on its engine's `Db`, which belongs to SQL: `db.migrate()`, its own migrations, and a query's function
	// when the package has more than one database, so the receiver's type says which.
	db_methods: map[^Named_Info]map[string]^Fn_Info, // by the type they're on: its engine's `Db`, or a database another package named
	engine:  string, // "postgres" or "sqlite": its `Db`'s, or an engine's own package's. Empty for anything else
	db_engines: [dynamic]string, // every engine its databases use, which is more than `engine` when a named one is on the other
	// Queries that didn't check against one of this package's databases, by function and database. Said only if the query is run on that one.
	sql_failures: map[string]map[string][]Diagnostic,
	databases: [dynamic]string, // what this package's queries can be on: `Db`, if it has a schema without a name, then each named one
	sql_catalogs: map[string]^sql.Catalog, // what each of those has, from its schema, for `sloppy sql verify` and for other packages' queries on it
	sql_migrations: map[string][]string, // and the migrations that made it, which SQLite replays for a query in another package
	sql_name_scripts: map[string][]Name_Script, // and where each is, for going to a constraint another package names
	sql_bindings: map[string]map[string]string, // and its `column` bindings, by column, to the type's name here
	sql_stated:   map[string]map[string]string, // and its array columns whose `column` line says no element is NULL, to that line
	sql_library: map[string][]^Library_Part, // and what libraries make in it because its schema names them, as `money_currency`
	sql_wire_asks: [dynamic]Sql_Wire_Ask, // types its SQL reads from JSON without their saying `Marshal`, for the checker to ask
	sql_lints: [dynamic]Sql_Lint, // what `sloppy lint` says of its queries, as an index a filter would want
	sql_public: [dynamic]string, // those named by a `pub schema`, which a package that imports this one can query
	sql_qualifiers: map[string]^Package, // the names generated code here gives packages whose databases it queries; no file imports them by those names
	foreign_owners: map[string]^Named_Info, // what the generated code here declares another package's database's methods on, for that type
	pins: map[string]^Type, // what the generated code here calls a type it knows and can't write, as a field of another package's record is. See derived_lower.odin
	sql_deferred: map[string]^Deferred_Set, // by a query's function: a `set ${...}` whose change is only known once it's checked. See `lower_deferred`
	// `let shop = openapi.client("shop.json")`: a top-level name that's a package a function made when the program was built. See mapped.odin.
	spaces:     map[string]^Package,
	literal_facts: string, // a made package's first file argument, for a checker using its schema type
	pub_spaces: map[string]bool, // those said `pub`, which another package can import by name
	sql_names:  ^Package, // what its `import std/sql` names, for its engine: see `sql_package`
}

Qualifier :: struct {
	name: string,
	pkg:  ^Package,
}

File_Imports :: struct {
	qualified: [dynamic]Qualifier,
	listed:    [dynamic]Qualifier, // by name, each from a package where it's public
	stars:     [dynamic]^Package,
	failed_star:  bool, // `import nope.*`, which could have brought in anything
	failed_names: [dynamic]string, // `import nope { a }`, or a name its package doesn't show
}

Name_Kind :: enum {
	Type,
	Fn,
	Const,
}

// The nearest directory up from here with a `sloppy.scoop`, which is where import paths start.
find_project_root :: proc(path: string) -> string {
	// The program that makes a mapped package is written into the cache, and its function is in the project that asked: see mapped.odin.
	if strings.contains(path, MAPPER_DIR) {
		if root := os.get_env(MAPPER_ROOT_VARIABLE, context.temp_allocator); root != "" do return root
	}
	real, err := absolute_path(path, context.allocator)
	if err != nil {
		// An unsaved file is taken to be where its path says, if that path is absolute.
		if !filepath.is_abs(path) do return ""
		real = path
	}
	dir := path_is_dir(real) ? real : filepath.dir(real)
	for {
		marker, _ := filepath.join({dir, "sloppy.scoop"}, context.allocator)
		note_input(.File, marker)
		if path_exists(marker) do return dir
		parent := filepath.dir(dir)
		if parent == dir do return ""
		dir = parent
	}
}

// A `sloppy.scoop` and the packages under its source directory. A project's imports mean its own packages or, when a path starts with the name of one of
// its `deps`, what that one exports. So a package added to a library can't clash with anything in a project that uses it, and what a dependency uses isn't
// importable through it.
Project :: struct {
	root:    string, // where its `sloppy.scoop` is
	source:  string, // the directory its own imports start in
	marker:  string, // its `sloppy.scoop`, as a message shows it
	name:    string, // what it calls itself: the start of its packages' paths in a program that depends on it, whatever that program calls it
	exports: [dynamic]string, // which of its packages other projects can import, as paths under `source`, with `.` for `source` itself
	deps:    map[string]^Project, // by what this project calls each. Nil for a broken one, already reported in a `sloppy.scoop`
	origin:  ^Vendored, // what `sloppy install` fetched it as, for one under `vendor`
	overridden: [dynamic]Related, // each dependency it names at one commit where the program's own `deps` says another, which is the one it's built with
	made:    bool, // the one package a build function made, in the cache: see mapped.odin
}

// Reads a project and what it depends on, each once, so two can name each other. Mistakes in a `sloppy.scoop` are reported there, so each one read is
// kept in `c.root_files`.
load_project :: proc(root: string, origin: ^Vendored = nil) -> ^Project {
	if root == "" do return nil
	if known, seen := c.projects[root]; seen do return known
	project := new(Project)
	project.root = root
	project.origin = origin
	// The first one read is the program's, and every project in the program is found in its `vendor`.
	if len(c.projects) == 0 {
		c.vendor_root = root
		project.origin = vendored_at(root)
	}
	c.projects[root] = project
	marker, _ := filepath.join({root, "sloppy.scoop"}, context.allocator)
	note_input(.File, marker)
	file := new(Source_File)
	file.path, file.text = shown_path(marker), read_source(marker)
	project.marker = file.path
	append(&c.root_files, file)
	is_program := len(c.projects) == 1 // this one, just added
	manifest := read_manifest(file, entries = is_program)
	if is_program && check_entries do for entry in manifest.entries do missing_entry(file, root, entry, warn = true)
	project.source = source_directory(root, manifest)
	if named, said := manifest.source.?; said && !path_is_dir(project.source) {
		report(file, named.pos, named.end, fmt.tprintf("`source` names `%s`, which isn't a directory", named.text), fmt.tprintf("A path in `source` starts where this `sloppy.scoop` is, so that's `%s`.", shown_path(project.source)))
	}
	if named, said := manifest.name.?; said {
		project.name = named.text
		// Its packages would be `std/...` in a program that depends on it, which is the standard libraries' own.
		if named.text == "std" do report(file, named.pos, named.end, "a project can't be called `std`, as `std/...` is where the standard libraries are", "Give it another `name`.")
	}
	for named in manifest.exports {
		dir, _ := filepath.join({project.source, named.text}, context.allocator)
		if len(slop_files_in(dir)) == 0 {
			report(file, named.pos, named.end, fmt.tprintf("`exports` names `%s`, which isn't a package here", named.text), fmt.tprintf("That would be `.slop` files in `%s`. A path in `exports` starts in this project's source directory, and `.` is that directory.", shown_path(dir)))
			continue
		}
		append(&project.exports, named.text)
	}
	if len(manifest.exports) > 0 && project.name == "" {
		report(file, manifest.exports_at, manifest.exports_at.offset + len("exports"), "a project with `exports` has to say its `name`", "Add `name: \"...\"`. It's what its packages are known by in a program that uses them, whatever that program calls it.")
	}
	// What the program's own project pins has the last word, so what another asks of the same repository isn't held against `vendor`.
	if root == c.vendor_root {
		for dep in manifest.deps do if dep.is_git do c.root_git[vendor_key(dep.git.text, dep.path.text)] = true
	}
	// After its name and exports, since a project that names this one back reads them.
	for dep in manifest.deps do project.deps[dep.name] = load_dep(project, file, dep)
	return project
}

@(private = "file")
load_dep :: proc(project: ^Project, file: ^Source_File, dep: Named_Dep) -> ^Project {
	named := dep.dir
	if dep.is_git do named.text = "..."
	if dep.name == "std" {
		report(file, dep.pos, dep.end, "a dependency can't be called `std`, as `import std/...` is always a standard library", fmt.tprintf("Call it something else here, as in `deps: {{ my_std: \"%s\" }}`. It's only this project's name for it.", named.text))
		return nil
	}
	local, _ := filepath.join({project.source, dep.name}, context.allocator)
	if path_is_dir(local) {
		for under in package_dirs_under(local) {
			if len(slop_files_in(under)) == 0 do continue
			report(file, dep.pos, dep.end, fmt.tprintf("`%s` is a package of this project's, so a dependency can't be called `%s`", shown_path(under), dep.name), fmt.tprintf("Call it something else here, as in `deps: {{ other_%s: \"%s\" }}`, so that `import %s/...` means one thing.", dep.name, named.text, dep.name))
			return nil
		}
	}
	real: string
	origin: ^Vendored
	if dep.is_git || project.origin != nil {
		// Reported at the dependency's name here, since no directory was written.
		named = Named_Root{dep.name, dep.pos, dep.end}
		origin = vendored_dep(project, file, dep)
		if origin == nil do return nil
		real = origin.dir
	} else {
		whole := named.text
		if !filepath.is_abs(whole) do whole, _ = filepath.join({project.root, whole}, context.allocator)
		found, err := absolute_path(whole, context.allocator)
		if err != nil || !path_is_dir(found) {
			report(file, named.pos, named.end, fmt.tprintf("`deps` names `%s`, which isn't a directory", named.text), fmt.tprintf("A path in `deps` starts where this `sloppy.scoop` is, so that's `%s`.", shown_path(whole)))
			return nil
		}
		if found == project.root {
			report(file, named.pos, named.end, fmt.tprintf("`deps` names this project's own root, `%s`", named.text), "Take it out: a project's imports always start at its own source directory, and `deps` is for other projects.")
			return nil
		}
		real = found
	}
	marker, _ := filepath.join({real, "sloppy.scoop"}, context.allocator)
	note_input(.File, marker)
	if !path_exists(marker) {
		report(file, named.pos, named.end, fmt.tprintf("`%s` has no `sloppy.scoop`, so it doesn't offer anything", named.text), fmt.tprintf("Add one at `%s`, with `name: \"%s\"` and `exports: [\"...\"]`, the packages other projects can import.", shown_path(marker), dep.name))
		return nil
	}
	found := load_project(real, origin)
	if len(found.exports) == 0 {
		report(file, named.pos, named.end, fmt.tprintf("`%s` doesn't export anything", named.text), fmt.tprintf("Add `exports: [\"...\"]`%s to `%s`, with the packages other projects can import.", found.name == "" ? fmt.tprintf(" and `name: \"%s\"`", dep.name) : "", found.marker))
		return nil
	}
	// Already reported where it's written.
	if found.name == "" do return nil
	return found
}

// The directory a project's own packages are in, given the directory its `sloppy.scoop` is in. What's wrong in that file is said by `load_project`.
project_source :: proc(root: string) -> string {
	file := new(Source_File)
	marker, _ := filepath.join({root, "sloppy.scoop"}, context.allocator)
	file.path, file.text = marker, read_source(marker)
	return source_directory(root, read_manifest(file))
}

@(private = "file")
source_directory :: proc(dir: string, manifest: Manifest) -> string {
	named, said := manifest.source.?
	text := said ? named.text : "src"
	if filepath.is_abs(text) do return text
	whole, _ := filepath.join({dir, text}, context.allocator)
	return whole
}

Named_Root :: struct {
	text: string,
	pos:  Pos,
	end:  int,
}

Named_Dep :: struct {
	name: string,
	pos:  Pos,
	end:  int,
	dir:  Named_Root, // for one that's a directory
	is_git: bool, // or a commit in a repository, which `sloppy install` copies into `vendor`
	git, rev: Named_Root, // `rev` with no text until `sloppy install --update` has written one
	path: Named_Root, // the library's directory in the repository; `.` for the whole repository
	tag, branch: Named_Root, // the tag or branch `rev` stands for, which only `--update` reads
}

Manifest :: struct {
	source:  Maybe(Named_Root),
	name:    Maybe(Named_Root),
	exports: [dynamic]Named_Root,
	exports_at: Pos, // where `exports` is written, for what's wrong with having them
	deps:    [dynamic]Named_Dep,
	reports: [dynamic]Report, // how `sloppy test` reports results when the command line doesn't say
	layers:  [dynamic]Test_Layer, // the project's tests in the groups they're run in, in that order
	rerun_on: [dynamic]string, // non-source files a watched test run restarts for, as patterns from the project's root
	entries: [dynamic]Run_Entry, // what `sloppy run NAME` runs, from anywhere in the project
}

// The key of the table of named entries in a `sloppy.scoop`, said only here, as `run` is the command that uses it.
RUN_KEY :: "run"

// Whether to say when an entry's program isn't there: in `sloppy check`, which is for finding what's wrong, and nowhere else, as building the project
// doesn't need it. It's a warning, which leaves the exit code alone. A path that's checked is read before its project is, so an entry that isn't there is
// never the program being checked.
check_entries: bool

// `sloppy run seed` for `seed: { path: "tools/seed.slop", args: ["--small"] }`: a program by its path from the `sloppy.scoop`, and arguments that come
// before what's typed.
Run_Entry :: struct {
	name: string,
	path: Named_Root,
	args: []string,
}

// Some of a project's tests, by where their files are.
Test_Layer :: struct {
	name:   string,
	paths:  []string, // directories and patterns, from the project's root
	except: []string,
	watch:  bool, // whether `sloppy test --watch` runs it; true unless told otherwise
}

// What a `sloppy.scoop` can say: `source: "lib"` (where this project's packages are, if not `src`), `deps: { editor: "../editor" }`, for a library
// `name: "editor"` and `exports: ["highlight"]`, and `test: { reports: [.Console] }`. A dependency can also be `{ git: "https://...", rev: "..." }`.
// Where a field's name ends, past its quotes if it has them, as a name that isn't a word does.
@(private = "file")
name_end :: proc(file: ^Source_File, pos: Pos, name: string) -> int {
	quoted := pos.offset < len(file.text) && file.text[pos.offset] == '"'
	return pos.offset + len(name) + (quoted ? 2 : 0)
}

// `entries` is for the project whose programs `sloppy run NAME` runs. Another project's `run` table is its own business, so it's not read at all.
read_manifest :: proc(file: ^Source_File, entries := false) -> (m: Manifest) {
	said_exports, said_deps, said_test, said_run := false, false, false, false
	for field in parse_data_fields(file) {
		switch field.name {
		case "source":
			if m.source != nil {
				report(file, field.pos, field.end, "this says `source` twice", "Keep the one you mean.")
				continue
			}
			named, ok := plain_directory(field.value)
			if !ok {
				report(file, field.value.pos, field.value.end, "`source` is a directory in double quotes", "Write where this project's packages are, as in `source: \"lib\"`, or leave it out for `src`.")
				continue
			}
			m.source = named
		case "name":
			if m.name != nil {
				report(file, field.pos, field.end, "this says `name` twice", "Keep the one you mean.")
				continue
			}
			named, ok := plain_directory(field.value)
			if !ok || !is_project_name(named.text) {
				report(file, field.value.pos, field.value.end, "`name` is words in double quotes, with `/` between them if there are several", "Write what this project is known by, as in `name: \"editor\"`. Letters, digits and `_` make a word.")
				continue
			}
			m.name = named
		case "exports":
			if said_exports {
				report(file, field.pos, field.end, "this says `exports` twice", "Put them in one list.")
				continue
			}
			said_exports = true
			m.exports_at = field.pos
			list, is_list := field.value.v.(List_Lit)
			if !is_list {
				report(file, field.value.pos, field.value.end, "`exports` is a list of packages in double quotes", EXPORTS_HELP)
				continue
			}
			for item in list.items {
				named, ok := plain_directory(item)
				if !ok || !is_export_path(named.text) {
					report(file, item.pos, item.end, "`exports` is a list of packages in double quotes", EXPORTS_HELP)
					continue
				}
				append(&m.exports, named)
			}
		case "deps":
			if said_deps {
				report(file, field.pos, field.end, "this says `deps` twice", "Put them in one.")
				continue
			}
			said_deps = true
			read_deps(file, field, &m)
		case "test":
			if said_test {
				report(file, field.pos, field.end, "this says `test` twice", "Put it all in one.")
				continue
			}
			said_test = true
			read_test_section(file, field, &m)
		case RUN_KEY:
			if said_run {
				report(file, field.pos, field.end, fmt.tprintf("this says `%s` twice", RUN_KEY), "Put them in one.")
				continue
			}
			said_run = true
			if entries do read_run_section(file, field, &m)
		case:
			report(file, field.pos, field.pos.offset + len(field.name), fmt.tprintf("a `sloppy.scoop` can't say `%s`", field.name), fmt.tprintf("It can say `name`, `source`, `exports`, `deps`, `test` and `%s`.", RUN_KEY))
		}
	}
	return
}

RUN_HELP :: "Write the programs `sloppy run NAME` runs, by their paths from this `sloppy.scoop`, as in `run: { dev: \"dev.slop\" }`, with `{ path: \"tools/seed.slop\", args: [\"--small\"] }` for arguments that come before what's typed."

// The `run` table. Whether each entry's program is there is for `sloppy check` and for running that entry, as one that's missing mustn't stop the
// rest of the project from building: see `missing_entry`.
@(private = "file")
read_run_section :: proc(file: ^Source_File, field: Record_Field, m: ^Manifest) {
	section, is_section := field.value.v.(Record_Lit)
	if !is_section || section.target != nil {
		report(file, field.value.pos, field.value.end, fmt.tprintf("`%s` is fields in braces", RUN_KEY), RUN_HELP)
		return
	}
	said := make(map[string]bool, context.temp_allocator)
	for inner in section.fields {
		end := name_end(file, inner.pos, inner.name)
		if !is_word(inner.name) {
			report(file, inner.pos, end, fmt.tprintf("an entry can't be called `%s`", inner.name), "It's what's typed after `sloppy run`, so it's letters, digits and `_`.")
			continue
		}
		if said[inner.name] {
			report(file, inner.pos, end, fmt.tprintf("there are two entries called `%s`", inner.name), "Keep the one you mean.")
			continue
		}
		said[inner.name] = true
		entry := Run_Entry{name = inner.name}
		if named, ok := plain_directory(inner.value); ok {
			entry.path = named
		} else if record, is_record := inner.value.v.(Record_Lit); is_record && record.target == nil {
			args: [dynamic]string
			for part in record.fields {
				switch part.name {
				case "path":
					named, ok := plain_directory(part.value)
					if !ok {
						report(file, part.value.pos, part.value.end, "`path` is a path in double quotes", RUN_HELP)
						continue
					}
					entry.path = named
				case "args":
					list, is_list := part.value.v.(List_Lit)
					if !is_list {
						report(file, part.value.pos, part.value.end, "`args` is a list of words in double quotes", RUN_HELP)
						continue
					}
					for item in list.items {
						named, ok := plain_directory(item)
						if !ok {
							report(file, item.pos, item.end, "`args` is a list of words in double quotes", RUN_HELP)
							continue
						}
						append(&args, named.text)
					}
				case:
					report(file, part.pos, part.pos.offset + len(part.name), fmt.tprintf("an entry can't say `%s`", part.name), "It can say `path` and `args`.")
				}
			}
			entry.args = args[:]
			if entry.path.text == "" {
				report(file, inner.value.pos, inner.value.end, fmt.tprintf("`%s` doesn't say its `path`", inner.name), RUN_HELP)
				continue
			}
		} else {
			report(file, inner.value.pos, inner.value.end, fmt.tprintf("`%s` is a path in double quotes, or `{{ path, args }}`", inner.name), RUN_HELP)
			continue
		}
		append(&m.entries, entry)
	}
}

// What `entry` runs, in full, from the `sloppy.scoop` in `root`.
entry_path :: proc(root: string, entry: Run_Entry) -> string {
	whole, _ := filepath.join({root, entry.path.text}, context.temp_allocator)
	if filepath.is_abs(entry.path.text) do whole, _ = filepath.clean(entry.path.text, context.temp_allocator)
	return whole
}

// Says so in `file`, the `sloppy.scoop` in `root`, if what `entry` runs isn't there: as an error, or with `warn`, a warning, which doesn't stop anything.
missing_entry :: proc(file: ^Source_File, root: string, entry: Run_Entry, warn := false) -> bool {
	if path_exists(entry_path(root, entry)) do return false
	message := fmt.tprintf("`%s` names `%s`, which isn't there", entry.name, entry.path.text)
	help :: "A path in `run` starts where this `sloppy.scoop` is, and is a `.slop` file or a directory of them."
	if warn {
		fmt.eprintfln("%s:%d:%d: warning: %s\n  help: %s", file.path, entry.path.pos.line, entry.path.pos.col, message, help)
	} else {
		report(file, entry.path.pos, entry.path.end, message, help)
	}
	return true
}

EXPORTS_HELP :: "Write the packages other projects can import, by their paths under the source directory, as in `exports: [\"highlight\", \"ui/theme\"]`, with `.` for that directory itself."
DEP_HELP :: "Write what this project calls each one and where it is, as in `deps: { editor: \"../editor\" }`, or `{ git: \"https://example.org/someone/editor\", rev: \"...\" }` for a commit in a repository."
GIT_DEP_HELP :: "Write `{ git: \"https://example.org/someone/editor\", rev: \"...\" }`, with `path: \"libs/editor\"` if the library is a directory in the repository, and `tag: \"v1.2.0\"` or `branch: \"main\"` for what `sloppy install --update` looks up."

REPORT_HELP :: "Write `.Console`, `.JUnit { path: \"out.xml\" }` or `.Command { run: [\"program\", \"argument\"] }`."

@(private = "file")
is_word :: proc(text: string) -> bool {
	if text == "" || ('0' <= text[0] && text[0] <= '9') do return false
	for r in text {
		if !(r == '_' || ('0' <= r && r <= '9') || ('a' <= r && r <= 'z') || ('A' <= r && r <= 'Z')) do return false
	}
	return true
}

is_project_name :: proc(text: string) -> bool {
	for word in strings.split(text, "/", context.temp_allocator) do if !is_word(word) do return false
	return true
}

// `.`, or a package's path as an import would write it.
@(private = "file")
is_export_path :: proc(text: string) -> bool {
	return text == "." || (text != "" && !strings.has_prefix(text, "/") && !strings.has_suffix(text, "/") && !strings.contains(text, "//") && !strings.contains(text, ".."))
}

@(private = "file")
read_deps :: proc(file: ^Source_File, field: Record_Field, m: ^Manifest) {
	section, is_section := field.value.v.(Record_Lit)
	if !is_section || section.target != nil {
		report(file, field.value.pos, field.value.end, "`deps` is fields in braces", DEP_HELP)
		return
	}
	for inner in section.fields {
		end := name_end(file, inner.pos, inner.name)
		if !is_word(inner.name) {
			report(file, inner.pos, end, fmt.tprintf("a dependency can't be called `%s`", inner.name), "It's the first word of an `import`, so it's letters, digits and `_`.")
			continue
		}
		twice := false
		for dep in m.deps do twice = twice || dep.name == inner.name
		if twice {
			report(file, inner.pos, end, fmt.tprintf("this says `%s` twice", inner.name), "Keep the one you mean.")
			continue
		}
		if from, is_git := inner.value.v.(Record_Lit); is_git && from.target == nil {
			if dep, ok := read_git_dep(file, inner, from); ok do append(&m.deps, dep)
			continue
		}
		named, ok := plain_directory(inner.value)
		if !ok {
			report(file, inner.value.pos, inner.value.end, "a dependency is a directory in double quotes, or a git repository in braces", DEP_HELP)
			continue
		}
		append(&m.deps, Named_Dep{name = inner.name, pos = inner.pos, end = end, dir = named})
	}
}

// `{ git: "https://example.org/someone/kit", rev: "<a whole commit SHA>", path: "libs/icons", tag: "v1.4.0" }`. Everything here ends up as an argument to `git`
// or a path under `vendor`, and a library's own manifest is somebody else's text, so each field must be something that can only mean one thing.
@(private = "file")
read_git_dep :: proc(file: ^Source_File, field: Record_Field, from: Record_Lit) -> (dep: Named_Dep, ok: bool) {
	dep = Named_Dep{name = field.name, pos = field.pos, end = field.pos.offset + len(field.name), is_git = true}
	ok = true
	for inner in from.fields {
		into: ^Named_Root
		switch inner.name {
		case "git": into = &dep.git
		case "rev": into = &dep.rev
		case "path": into = &dep.path
		case "tag": into = &dep.tag
		case "branch": into = &dep.branch
		case:
			report(file, inner.pos, inner.pos.offset + len(inner.name), fmt.tprintf("a git dependency can't say `%s`", inner.name), "It can say `git`, `rev`, `path`, `tag` and `branch`.")
			ok = false
			continue
		}
		named, plain := plain_directory(inner.value)
		if !plain || named.text == "" {
			report(file, inner.value.pos, inner.value.end, fmt.tprintf("`%s` is text in double quotes", inner.name), GIT_DEP_HELP)
			ok = false
			continue
		}
		if into.text != "" {
			report(file, inner.pos, inner.end, fmt.tprintf("this says `%s` twice", inner.name), "Keep the one you mean.")
			ok = false
			continue
		}
		into^ = named
	}
	if dep.git.text == "" {
		report(file, field.value.pos, field.value.end, "a dependency in braces says which `git` repository it's in", GIT_DEP_HELP)
		return dep, false
	}
	if why := git_url_problem(dep.git.text); why != "" {
		report(file, dep.git.pos, dep.git.end, fmt.tprintf("`git` can't be `%s`: %s", dep.git.text, why), "Write a repository's whole URL, as in `https://example.org/someone/editor`, `ssh://git@example.org/someone/editor` or `file:///srv/git/editor`.")
		ok = false
	}
	if dep.rev.text != "" && !is_commit_sha(dep.rev.text) {
		report(file, dep.rev.pos, dep.rev.end, "`rev` is a whole commit SHA, 40 digits of lowercase hex", fmt.tprintf("Write `tag: \"%s\"` and run `sloppy %s --update %s`, which writes the commit here. A short SHA can come to match two commits, and a tag can be moved.", is_ref_name(dep.rev.text) ? dep.rev.text : "v1.2.0", INSTALL_COMMAND, dep.name))
		ok = false
	}
	if dep.path.text == "" {
		dep.path.text = "."
	} else if !is_tree_path(dep.path.text) {
		report(file, dep.path.pos, dep.path.end, "`path` is a directory inside the repository", "Write it from the repository's top, as in `path: \"libs/icons\"`, with no `..` in it, or leave it out when the repository is the library.")
		ok = false
	}
	if dep.tag.text != "" && dep.branch.text != "" {
		report(file, dep.branch.pos, dep.branch.end, "a dependency follows a `tag` or a `branch`, and this says both", fmt.tprintf("Keep the one `sloppy %s --update` should look up.", INSTALL_COMMAND))
		ok = false
	}
	for ref in ([]Named_Root{dep.tag, dep.branch}) {
		if ref.text != "" && !is_ref_name(ref.text) {
			report(file, ref.pos, ref.end, fmt.tprintf("`%s` isn't a tag's or a branch's name", ref.text), "Letters, digits and `. _ / + @ -` make one, and it can't start with `-`.")
			ok = false
		}
	}
	return
}

// 40 digits for SHA-1, or 64 in a repository that uses SHA-256.
is_commit_sha :: proc(text: string) -> bool {
	if len(text) != 40 && len(text) != 64 do return false
	for r in text do if !(('0' <= r && r <= '9') || ('a' <= r && r <= 'f')) do return false
	return true
}

is_ref_name :: proc(text: string) -> bool {
	if text == "" || text[0] == '-' || strings.contains(text, "..") do return false
	for r in text {
		if !(r == '_' || r == '.' || r == '/' || r == '+' || r == '@' || r == '-' || ('0' <= r && r <= '9') || ('a' <= r && r <= 'z') || ('A' <= r && r <= 'Z')) do return false
	}
	return true
}

// A directory under a repository's top or a file under a library's, as git names it: nothing that climbs out, starts with `/` or `-`, is git's own, or would need
// escaping.
is_tree_path :: proc(text: string) -> bool {
	if text == "" || text[0] == '-' do return false
	for i in 0 ..< len(text) {
		switch text[i] {
		case 0 ..< 0x20, 0x7f, '"', '\\', '$', ':': return false
		}
	}
	for part in strings.split(text, "/", context.temp_allocator) {
		if part == "" || part == "." || part == ".." || strings.equal_fold(part, ".git") do return false
	}
	return true
}

// Why this can't be given to `git` as a repository, or "" if it can. Only protocols that just fetch are allowed: `ext::` would run a command.
git_url_problem :: proc(text: string) -> string {
	for i in 0 ..< len(text) {
		switch text[i] {
		case 0 ..= 0x20, 0x7f, '"', '\\', '$': return "it has a space or a character that would need escaping"
		}
	}
	scheme := strings.index(text, "://")
	if scheme < 0 do return "it has to say how it's fetched, with `https://`, `ssh://`, `git://`, `http://` or `file://`"
	switch text[:scheme] {
	case "https", "http", "ssh", "git", "file":
	case: return fmt.tprintf("`%s` isn't a way to fetch that's allowed", text[:scheme])
	}
	rest := text[scheme + 3:]
	if rest == "" do return "it names nothing"
	if rest[0] == '-' || strings.contains(rest, "@-") do return "a host can't start with `-`"
	return ""
}

@(private = "file")
read_test_section :: proc(file: ^Source_File, field: Record_Field, m: ^Manifest) {
	section, is_section := field.value.v.(Record_Lit)
	if !is_section || section.target != nil {
		report(file, field.value.pos, field.value.end, "`test` is fields in braces", "Write `test: { reports: [.Console] }`.")
		return
	}
	said := make(map[string]bool, context.temp_allocator)
	for inner in section.fields {
		if inner.name != "reports" && inner.name != "layers" && inner.name != "rerunOn" {
			report(file, inner.pos, inner.pos.offset + len(inner.name), fmt.tprintf("`test` can't say `%s`", inner.name), "It can say `reports`, `layers` and `rerunOn`.")
			continue
		}
		if said[inner.name] {
			report(file, inner.pos, inner.end, fmt.tprintf("`test` says `%s` twice", inner.name), "Put them in one list.")
			continue
		}
		said[inner.name] = true
		list, is_list := inner.value.v.(List_Lit)
		if !is_list {
			switch inner.name {
			case "reports": report(file, inner.value.pos, inner.value.end, "`reports` is a list", "Write `reports: [.Console]`.")
			case "layers": report(file, inner.value.pos, inner.value.end, "`layers` is a list", LAYER_HELP)
			case "rerunOn": report(file, inner.value.pos, inner.value.end, "`rerunOn` is a list of patterns in double quotes", RERUN_HELP)
			}
			continue
		}
		for item in list.items {
			switch inner.name {
			case "reports":
				if made, ok := report_from_data(file, item); ok do append(&m.reports, made)
			case "layers":
				made, ok := layer_from_data(file, item)
				if !ok do continue
				for other in m.layers {
					if other.name != made.name do continue
					report(file, item.pos, item.end, fmt.tprintf("there are two layers called `%s`", made.name), "Give each a name of its own, as that's what `--layer` asks for.")
					ok = false
				}
				if ok do append(&m.layers, made)
			case "rerunOn":
				if pattern, ok := plain_pattern(item); ok {
					append(&m.rerun_on, pattern)
				} else {
					report(file, item.pos, item.end, "`rerunOn` is a list of patterns in double quotes", RERUN_HELP)
				}
			}
		}
	}
}

LAYER_HELP :: "Write `layers: [.Layer { name: \"unit\", paths: [\"src\"] }]`. A layer can also say `except: [\"src/**/*_ui_test.slop\"]` and `watch: false`."
RERUN_HELP :: "Write what a watched run of the tests starts again for, from the project's root, as in `rerunOn: [\"testdata/**\", \"snapshots/*.png\"]`."

// A directory or pattern from the project's root, which can't be elsewhere or climb out of it.
@(private = "file")
plain_pattern :: proc(value: ^Expr) -> (string, bool) {
	text, is_text := value.v.(String_Lit)
	if !is_text || len(text.parts) > 0 do return "", false
	pattern := strings.trim_right(strings.trim_prefix(text.segments[0], "./"), "/")
	if pattern == "" || filepath.is_abs(pattern) do return "", false
	for part in strings.split(pattern, "/", context.temp_allocator) do if part == ".." || part == "" do return "", false
	return pattern, true
}

@(private = "file")
layer_from_data :: proc(file: ^Source_File, item: ^Expr) -> (made: Test_Layer, ok: bool) {
	literal, is_literal := item.v.(Record_Lit)
	kind: Dot_Name
	named := false
	if is_literal && literal.target != nil do kind, named = literal.target.v.(Dot_Name)
	if !named || kind.name != "Layer" {
		report(file, item.pos, item.end, "this isn't a layer", LAYER_HELP)
		return
	}
	made.watch = true
	ok = true
	patterns :: proc(file: ^Source_File, field: Record_Field, ok: ^bool) -> []string {
		list, is_list := field.value.v.(List_Lit)
		out := make([dynamic]string)
		if !is_list {
			report(file, field.value.pos, field.value.end, fmt.tprintf("a layer's `%s` is a list of directories and patterns in double quotes", field.name), LAYER_HELP)
			ok^ = false
			return nil
		}
		for entry in list.items {
			if pattern, fine := plain_pattern(entry); fine {
				append(&out, pattern)
			} else {
				report(file, entry.pos, entry.end, fmt.tprintf("a layer's `%s` is a list of directories and patterns in double quotes", field.name), "Each is from the project's root, as `\"tests/integration\"` or `\"src/**/*_ui_test.slop\"`, where `**` is any directories and `*` anything in a name.")
				ok^ = false
			}
		}
		return out[:]
	}
	for field in literal.fields {
		switch field.name {
		case "name":
			text, is_text := field.value.v.(String_Lit)
			if !is_text || len(text.parts) > 0 || !is_word(text.segments[0]) {
				report(file, field.value.pos, field.value.end, "a layer's `name` is a word in double quotes", "Letters, digits and `_` make a word, as in `name: \"integration\"`.")
				ok = false
				continue
			}
			made.name = text.segments[0]
		case "paths": made.paths = patterns(file, field, &ok)
		case "except": made.except = patterns(file, field, &ok)
		case "watch":
			said, is_bool := field.value.v.(Bool_Lit)
			if !is_bool {
				report(file, field.value.pos, field.value.end, "a layer's `watch` is `true` or `false`", "`watch: false` keeps `sloppy test --watch` from running it.")
				ok = false
				continue
			}
			made.watch = said.value
		case:
			report(file, field.pos, field.pos.offset + len(field.name), fmt.tprintf("a layer can't say `%s`", field.name), "It can say `name`, `paths`, `except` and `watch`.")
			ok = false
		}
	}
	if ok && made.name == "" {
		report(file, item.pos, item.end, "this layer has no `name`", LAYER_HELP)
		ok = false
	}
	if ok && len(made.paths) == 0 {
		report(file, item.pos, item.end, fmt.tprintf("the layer `%s` has no `paths`, so no test can be in it", made.name), LAYER_HELP)
		ok = false
	}
	return
}

// One way `sloppy test` reports a run, as `--report` or a `sloppy.scoop` asks. test_reports.odin writes them.
Report_Kind :: enum {
	Console,
	Junit,
	Command,
}

Report :: struct {
	kind:   Report_Kind,
	target: string, // the file for JUnit, and what to run for a command
	argv:   []string, // what to run, for a command that a `sloppy.scoop` names
	dir:    string, // where the `sloppy.scoop` is; what it names is found from there
}

@(private = "file")
report_from_data :: proc(file: ^Source_File, item: ^Expr) -> (made: Report, ok: bool) {
	if name, is_name := item.v.(Dot_Name); is_name && name.name == "Console" do return {kind = .Console}, true
	literal, is_literal := item.v.(Record_Lit)
	kind: Dot_Name
	named := false
	if is_literal && literal.target != nil do kind, named = literal.target.v.(Dot_Name)
	if !named || len(literal.fields) != 1 {
		report(file, item.pos, item.end, "this isn't a report", REPORT_HELP)
		return
	}
	field := literal.fields[0]
	switch {
	case kind.name == "JUnit" && field.name == "path":
		text, is_text := field.value.v.(String_Lit)
		if !is_text || len(text.parts) > 0 || text.segments[0] == "" {
			report(file, field.value.pos, field.value.end, "a JUnit report's `path` is a file in double quotes", REPORT_HELP)
			return
		}
		return {kind = .Junit, target = text.segments[0]}, true
	case kind.name == "Command" && field.name == "run":
		list, is_list := field.value.v.(List_Lit)
		if !is_list || len(list.items) == 0 {
			report(file, field.value.pos, field.value.end, "a command's `run` is a list of a program and its arguments", REPORT_HELP)
			return
		}
		argv := make([]string, len(list.items))
		for arg, i in list.items {
			text, is_text := arg.v.(String_Lit)
			if !is_text || len(text.parts) > 0 {
				report(file, arg.pos, arg.end, "a command's `run` is a list of a program and its arguments", REPORT_HELP)
				return
			}
			argv[i] = text.segments[0]
		}
		return {kind = .Command, argv = argv}, true
	}
	report(file, item.pos, item.end, "this isn't a report", REPORT_HELP)
	return
}

// What the project around `path` says about its tests, and its root, which the paths it names start from. Mistakes in the file are left for the compiler to report
// when it reads it again, unless `loudly`, which is for callers with nothing to compile.
project_test_section :: proc(path: string, loudly := false) -> (root: string, manifest: Manifest, ok: bool) {
	root = find_project_root(path != "" ? path : ".")
	if root == "" do return "", {}, false
	file := project_marker(root)
	manifest = read_manifest(file, entries = true)
	if len(file.diagnostics) > 0 {
		if loudly do say_errors(file)
		return root, {}, false
	}
	return root, manifest, true
}

// The `sloppy.scoop` in `root`, read.
project_marker :: proc(root: string) -> ^Source_File {
	marker, _ := filepath.join({root, "sloppy.scoop"}, context.allocator)
	file := new(Source_File)
	file.path = shown_path(marker)
	file.text = read_source(marker)
	return file
}

// What's wrong in `file`, and how many, as the end of `sloppy check` says it.
say_errors :: proc(file: ^Source_File) {
	fmt.eprint(format_diagnostics(file))
	count := shown_count(file)
	fmt.eprintfln("%d error%s", count, count == 1 ? "" : "s")
}

project_reports :: proc(path: string) -> []Report {
	root, manifest, ok := project_test_section(path)
	if !ok do return nil
	for &made in manifest.reports do made.dir = root
	return manifest.reports[:]
}

plain_directory :: proc(value: ^Expr) -> (Named_Root, bool) {
	text, is_text := value.v.(String_Lit)
	if !is_text || len(text.parts) > 0 do return {}, false
	return Named_Root{text.segments[0], value.pos, value.end}, true
}

// A path's first word and the rest, with `.` as the rest when there's only one word, as `exports` writes the top of a source directory.
@(private = "file")
split_import :: proc(path: string) -> (first, rest: string) {
	slash := strings.index_byte(path, '/')
	if slash < 0 do return path, "."
	return path[:slash], path[slash + 1:]
}

// The directory and project an import from this project means, if that's a package it can see. Empty if not, for the caller to explain, or not.
import_dir :: proc(from: ^Project, path: string) -> (dir: string, project: ^Project) {
	if from == nil do return "", nil
	first, rest := split_import(path)
	in_project, inner := from, path
	if dep, is_dep := from.deps[first]; is_dep {
		if dep == nil || !slice.contains(dep.exports[:], rest) do return "", nil
		in_project, inner = dep, rest
	}
	joined, _ := filepath.join({in_project.source, inner}, context.allocator)
	if len(slop_files_in(joined)) == 0 do return "", nil
	return shown_path(joined), in_project
}

// What a package of this project is known by in this program: what an import inside it writes or, when the project is a dependency of the program's, that
// after the project's own name. So what a project calls its dependency reaches neither its symbols nor `sloppy_migrations`, and a program's own packages keep
// their short paths when the project gets dependents of its own.
@(private = "file")
package_path :: proc(project: ^Project, inner: string) -> string {
	if project == c.project && inner != "." do return inner
	return dependency_package_path(project, inner)
}

dependency_package_path :: proc(project: ^Project, inner: string) -> string {
	if inner == "." do return project.name
	return strings.concatenate({project.name, "/", inner})
}

// How to show a path in a message: from where the compiler was started, if it's under there.
shown_path :: proc(path: string) -> string {
	cwd, err := os.get_working_directory(context.allocator)
	if err != nil do return path
	rel, rel_err := filepath.rel(cwd, path, context.allocator)
	if rel_err != nil || strings.has_prefix(rel, "..") do return path
	return rel
}

// A file that isn't Sloppy but is read when a program is built, as a migration or a settings file, for reporting a mistake in it there.
// Each is made once, and kept with the program's `sloppy.scoop`s.
file_with_mistakes :: proc(path, text: string) -> ^Source_File {
	shown := shown_path(path)
	for f in c.root_files do if f.path == shown do return f
	file := new(Source_File)
	file.path, file.text = shown, text
	append(&c.root_files, file)
	return file
}

// A type that SQL reads from JSON, as `Meta` in `column posts.meta: Meta`. It needn't say `Marshal`, as nothing else on the wire does, but what
// it's made of has to be able to go there, which the checker asks once types are known, as it does of `json.encode`'s. It's asked to be
// read, and to be written too when a query of the same package writes the column. A query elsewhere that writes it is asked where it encodes.
Sql_Wire_Ask :: struct {
	type:    string,
	label:   string, // what asks, as `column posts.meta`
	pos:     Pos,
	end:     int,
	column:  bool, // a column bound to it, which a query can write, and not what a query reads into it
	written: bool, // a query of this package writes it to a column
}

new_package :: proc(file: ^Source_File, path: string) -> ^Package {
	pkg := new(Package)
	pkg.file, pkg.path = file, path
	pkg.name = path[strings.last_index_byte(path, '/') + 1:]
	return pkg
}

// The package a program was asked to compile. Its path is where it sits in its project, if it has one.
new_root_package :: proc(file: ^Source_File) -> ^Package {
	real, err := absolute_path(file.path, context.allocator)
	is_dir := path_is_dir(file.path)
	name := "main"
	if err == nil do name = strings.trim_suffix(filepath.base(real), ".slop")
	// A project's source directory is the project, whatever that directory is called.
	at_source := err == nil && is_dir && c.project != nil && real == c.project.source
	if at_source do name = filepath.base(c.project_root)
	pkg := new_package(file, name)
	pkg.project = c.project
	if err == nil && is_dir {
		pkg.dir = real
		c.by_dir[real] = pkg
		if c.project != nil {
			under_source := strings.has_prefix(real, strings.concatenate({c.project.source, "/"}, context.temp_allocator))
			if real != c.project.root && !at_source {
				// The path an `import` would use, for a package under the source directory.
				if rel, rel_err := filepath.rel(under_source ? c.project.source : c.project.root, real, context.allocator); rel_err == nil do pkg.path = rel
			}
			if at_source {
				pkg.exported = slice.contains(c.project.exports[:], ".")
			} else if under_source {
				pkg.exported = slice.contains(c.project.exports[:], pkg.path)
			}
		}
		c.by_path[pkg.path] = real
	}
	return pkg
}

part_index :: proc(file: ^Source_File, offset: int) -> int {
	index := 0
	for part, i in file.parts {
		if part.start > offset do break
		index = i
	}
	return index
}

// Loads and checks everything a package imports, so it's all ready by the time the package is declared.
resolve_imports :: proc(pkg: ^Package) {
	pkg.imports = make([]File_Imports, max(len(pkg.file.parts), 1))
	for d in pkg.ast.imports {
		target := package_for_import(pkg, d)
		c.pkg, c.file = pkg, pkg.file
		imports := &pkg.imports[part_index(pkg.file, d.pos.offset)]
		// Called what the import says, so a link to a package answers to the link's name.
		name := d.alias != "" ? d.alias : d.path[strings.last_index_byte(d.path, '/') + 1:]
		if target == nil {
			// One mistake, one error: it still answers to that name, but says nothing about what it has.
			nothing := new_package(new(Source_File), d.path)
			nothing.failed = true
			if earlier := named_in_file(imports, name); earlier != nil do earlier.pkg = nothing
			else do append(&imports.qualified, Qualifier{name, nothing})
			imports.failed_star = imports.failed_star || d.star
			for n in d.names do append(&imports.failed_names, n.name)
			continue
		}
		if earlier := named_in_file(imports, name); earlier != nil && earlier.pkg != target {
			// Two packages by one name: said once, here, and neither answers to it after, so no use of it is a second error.
			if !earlier.pkg.failed do report_import_clash(pkg.file, d, name, earlier^, target)
			nothing := new_package(new(Source_File), name)
			nothing.failed = true
			earlier.pkg = nothing
		} else if earlier == nil {
			append(&imports.qualified, Qualifier{name, target})
		}
		if d.star do append(&imports.stars, target)
		for n in d.names {
			// A name that's a package made at build time is that package here too.
			if space, is_space := target.spaces[n.name]; is_space {
				if n.name in target.pub_spaces {
					append(&imports.qualified, Qualifier{n.name, space})
				} else {
					report(pkg.file, n.pos, n.end, fmt.tprintf("`%s` isn't `pub` in `%s`", n.name, target.name), fmt.tprintf("Write `pub let %s = ...` there to use it from here.", n.name))
					append(&imports.failed_names, n.name)
				}
				continue
			}
			// A library's type with a prelude type's name would be hidden by the prelude's if it were listed. What `collections` lists is the prelude's own, so there's nothing to hide,
			// and one only an import names, as `Map` is, hides nothing either.
			if own, is_type := target.types[n.name]; is_type && n.name in c.prelude.types && !needs_import(c.prelude.types[n.name]) && own != c.prelude.types[n.name] && target != c.prelude && own.type_decl != nil && prelude_alias(own.type_decl) == nil && has_public(target, n.name) {
				report(pkg.file, n.pos, n.end, fmt.tprintf("`%s` is the prelude's, so `%s`'s can't be listed in the import", n.name, name), fmt.tprintf("Leave it out of the list, and write `%s.%s`.", name, n.name))
				append(&imports.failed_names, n.name)
			} else if has_public(target, n.name) {
				append(&imports.listed, Qualifier{n.name, target})
			} else {
				report_no_member(target, n.name, n.pos, n.end)
				append(&imports.failed_names, n.name)
			}
		}
	}
}

// The package a file already calls this, if it has one.
@(private = "file")
named_in_file :: proc(imports: ^File_Imports, name: string) -> ^Qualifier {
	for &q in imports.qualified do if q.name == name do return &q
	return nil
}

// `import std/http` and `import ops/http` in one file: each is called `http`, by the last part of its path, so one needs `as`.
@(private = "file")
report_import_clash :: proc(file: ^Source_File, d: Import_Decl, name: string, earlier: Qualifier, target: ^Package) {
	written :: proc(pkg: ^Package, name: string) -> string {
		return name == pkg.name ? import_path(pkg) : fmt.tprintf("%s as %s", import_path(pkg), name)
	}
	// A name made of the whole path, as `opshttp` for `ops/http`, for one whose path has more to it than the name, and only one nothing in the
	// package has, so following the help doesn't make another mistake: not `if` for `i/f`, nor `opshttp` where the file imports `opshttp` too.
	whole :: proc(file: ^Source_File, pkg: ^Package, name: string) -> string {
		joined, _ := strings.remove_all(strings.trim_prefix(import_path(pkg), STD), "/", context.temp_allocator)
		if joined == name || !is_plain_name(joined) || strings.contains_rune(joined, '.') || ('0' <= joined[0] && joined[0] <= '9') do return ""
		if _, keyword := keyword_kind(joined); keyword do return ""
		if c.prelude != nil && (joined in c.prelude.types || joined in c.prelude.fns || joined in c.prelude.consts) do return ""
		if find_library(joined) != nil || written_in(file.text, joined) do return ""
		return joined
	}
	help := fmt.tprintf("Give one of them a name of its own with `as`, as in `import %s as ...`.", import_path(target))
	if renamed := whole(file, target, name); renamed != "" {
		help = fmt.tprintf("Give one of them a name of its own with `as`, as in `import %s as %s`.", import_path(target), renamed)
	} else if renamed := whole(file, earlier.pkg, name); renamed != "" {
		help = fmt.tprintf("Give one of them a name of its own with `as`, as in `import %s as %s`.", import_path(earlier.pkg), renamed)
	}
	report(file, d.pos, d.path_end, fmt.tprintf("this file has two imports called `%s`: `%s` and `%s`", name, written(earlier.pkg, earlier.name), written(target, name)), fmt.tprintf("A package is called by the last part of its path unless `as` names it. %s", help))
}

// Whether this word is in the text as a word of its own, not part of a longer one.
@(private = "file")
written_in :: proc(text, word: string) -> bool {
	is_word :: proc(b: u8) -> bool {return b == '_' || ('a' <= b && b <= 'z') || ('A' <= b && b <= 'Z') || ('0' <= b && b <= '9')}
	for at := 0; at < len(text); {
		found := strings.index(text[at:], word)
		if found < 0 do return false
		start, end := at + found, at + found + len(word)
		if (start == 0 || !is_word(text[start - 1])) && (end == len(text) || !is_word(text[end])) do return true
		at = start + 1
	}
	return false
}

// Whether an import that's already been reported is why this name isn't here. One mistake, one error.
from_failed_import :: proc(name: string, offset: int) -> bool {
	imports := imports_at(offset)
	if imports == nil do return false
	return imports.failed_star || slice.contains(imports.failed_names[:], name)
}

// One package however many times it's asked for.
library_package :: proc(lib: ^Library) -> ^Package {
	for pkg in c.packages {
		if pkg.lib == lib do return pkg
	}
	source := new(Source_File)
	source.path = fmt.aprintf("<%s>", lib.name)
	source.text = library_source(lib)
	source.internal = true
	pkg := new_package(source, lib.name)
	pkg.lib = lib
	if lib.name == "layout" do c.uses_layout = true
	check_package(pkg)
	return pkg
}

// `import std/sql`: what a `schema` brings, by its names, with this package's engine's `Db`. A program with both engines has a `Db` for each, so each
// package that imports it has its own, made from `sql_scope`, and nothing else ever looks one up.
@(private = "file")
sql_package :: proc(from: ^Package, d: Import_Decl) -> ^Package {
	if c.sql_pkg == nil {
		report(from.file, d.pos, d.path_end, "`std/sql` names what a `schema` brings, and this program has none", "Write `schema { ... }` for PostgreSQL, or `schema sqlite { ... }`, in the package with the queries.")
		return nil
	}
	if from.sql_names != nil do return from.sql_names
	pkg := new_package(new(Source_File), "sql")
	pkg.name, pkg.lib = "sql", find_library("sql")
	saved := c.pkg
	c.pkg = from
	#reverse for each in sql_scope() do if each != nil {
		for name, info in each.types do if info.is_pub do pkg.types[name] = info
	}
	c.pkg = saved
	from.sql_names = pkg
	return pkg
}

// The standard library an import's path names, as `std/http`, or nil. Nothing else under `std/` is a package.
std_library :: proc(path: string) -> ^Library {
	if !strings.has_prefix(path, STD) do return nil
	return find_library(path[len(STD):])
}

// What every standard library's import path starts with, so that no package of a project's is ever one, and a library added later can't take a name a project uses.
STD :: "std/"

// What keeps a package apart from every other in the symbols and in `sloppy_migrations`: a standard library's is its import path, which no package of a project's can have.
package_key :: proc(pkg: ^Package) -> string {
	if pkg.lib != nil do return strings.concatenate({STD, pkg.path}, context.temp_allocator)
	return pkg.path
}

// How an import of this package is written: `std/http` for a library, and its path for anything else.
import_path :: proc(pkg: ^Package) -> string {
	return pkg.lib != nil ? strings.concatenate({STD, pkg.path}, context.temp_allocator) : pkg.path
}

// The standard libraries, as a sentence for a message.
@(private = "file")
libraries_listed :: proc() -> string {
	known := make([dynamic]string, context.temp_allocator)
	for lib in LIBRARIES do if importable(lib) do append(&known, lib.name)
	return fmt.tprintf("A standard library is `std/` and its name: `%s`.", strings.join(known[:], "`, `", context.temp_allocator))
}

// The standard libraries whose last part is this name, as `std/queue/admin` for `admin`, each written out and joined by "or". Empty if none is.
@(private = "file")
libraries_called :: proc(name: string) -> string {
	found := make([dynamic]string, context.temp_allocator)
	for lib in LIBRARIES do if importable(lib) && lib.name != name && last_segment(lib.name) == name do append(&found, fmt.tprintf("`std/%s`", lib.name))
	return strings.join(found[:], " or ", context.temp_allocator)
}

// The standard libraries just under this one's name, as `std/queue/admin` under `queue`.
@(private = "file")
libraries_under :: proc(parent: string) -> string {
	found := make([dynamic]string, context.temp_allocator)
	for lib in LIBRARIES {
		if importable(lib) && strings.has_prefix(lib.name, parent) && len(lib.name) > len(parent) && lib.name[len(parent)] == '/' && !strings.contains_rune(lib.name[len(parent) + 1:], '/') {
			append(&found, fmt.tprintf("`std/%s`", lib.name))
		}
	}
	return strings.join(found[:], " and ", context.temp_allocator)
}

// What an import of this path is called where it has no `as`: its last part, as `admin` for `std/queue/admin`.
last_segment :: proc(path: string) -> string {
	return path[strings.last_index_byte(path, '/') + 1:]
}

@(private = "file")
package_for_import :: proc(from: ^Package, d: Import_Decl) -> ^Package {
	project := from.project
	if d.path == "std" || strings.has_prefix(d.path, STD) {
		// `std` can't be a package of a project's, or an import of one would mean two things.
		if project != nil {
			if mine, _ := filepath.join({project.source, "std"}, context.temp_allocator); path_is_dir(mine) && len(slop_files_under(mine)) > 0 {
				report(from.file, d.pos, d.path_end, fmt.tprintf("`%s` can't be a package of this project's, as `std/...` is always a standard library", shown_path(mine)), "Rename the directory.")
				return nil
			}
		}
		lib := std_library(d.path)
		// One that's another library's part is only a library to the libraries.
		if lib != nil && !importable(lib^) && from.lib == nil do lib = nil
		if lib == nil {
			name := d.path[min(len(d.path), len(STD)):]
			known := make([dynamic]string, context.temp_allocator)
			for lib in LIBRARIES do if importable(lib) do append(&known, lib.name)
			help := libraries_listed()
			if name == "" {
				help = fmt.tprintf("`std` is where the standard libraries are, as in `import std/time`. %s", libraries_listed())
			} else if close := closest_name(name, known[:]); close != "" {
				help = fmt.tprintf("Did you mean `std/%s`?", close)
			} else if called := libraries_called(name); called != "" {
				// `std/admin` for `std/queue/admin`, which is called `admin` where it's imported.
				help = fmt.tprintf("Did you mean %s?", called)
			} else if slash := strings.last_index_byte(name, '/'); slash > 0 && find_library(name[:slash]) != nil {
				help = fmt.tprintf("`std/%s` is a standard library, and none under it is called `%s`.", name[:slash], name[slash + 1:])
				if under := libraries_under(name[:slash]); under != "" do help = fmt.tprintf("%s Under it there's %s.", help, under)
			}
			report(from.file, d.pos, d.path_end, name == "" ? "there's no package called `std`" : fmt.tprintf("there's no standard library called `%s`", name), help)
			return nil
		}
		if lib.name == "sql" do return sql_package(from, d)
		// Libraries that import each other would be checked one inside the other forever.
		for loading in c.loading {
			if loading.lib == lib {
				report_cycle(from, loading, d)
				return nil
			}
		}
		return library_package(lib)
	}

	// A standard library's name alone, where this project has no package by that name.
	if find_library(d.path) != nil {
		if local, _ := import_dir(project, d.path); local == "" {
			written := strings.concatenate({STD, from.file.text[d.pos.offset:d.stop]}, context.temp_allocator)
			said := report(from.file, d.pos, d.path_end, fmt.tprintf("there's no package called `%s`", d.path), fmt.tprintf("`%s` is a standard library, so write `import %s`. Without `std/`, an import names a package of this project's.", d.path, written))
			fixed(said, d.pos.offset, d.pos.offset, STD)
			return nil
		}
	}
	if project == nil {
		report(from.file, d.pos, d.end, fmt.tprintf("there's no package called `%s`", d.path), fmt.tprintf("Add a `sloppy.scoop` at the project's root. A package of your own is found from there, and none of the directories above this has one. %s", libraries_listed()))
		return nil
	}
	first, rest := split_import(d.path)
	if dep, is_dep := project.deps[first]; is_dep {
		// Already reported where it's named.
		if dep == nil do return nil
		if !slice.contains(dep.exports[:], rest) {
			offered := make([dynamic]string, context.temp_allocator)
			for export in dep.exports do append(&offered, export == "." ? first : fmt.tprintf("%s/%s", first, export))
			// Exporting what isn't there wouldn't help, so a package `first` doesn't have is said to be missing.
			if wanted, _ := filepath.join({dep.source, rest}, context.temp_allocator); rest != "." && len(slop_files_in(wanted)) == 0 {
				report(from.file, d.pos, d.end, fmt.tprintf("`%s` has no package called `%s`", first, rest), fmt.tprintf("That would be `.slop` files in `%s`. It offers `%s`.", shown_path(wanted), strings.join(offered[:], "`, `", context.temp_allocator)))
				return nil
			}
			report(from.file, d.pos, d.end, rest == "." ? fmt.tprintf("`%s` is a dependency, and it doesn't export its top directory", first) : fmt.tprintf("`%s` doesn't export `%s`", first, rest), fmt.tprintf("It offers `%s`. To offer this too, add it to `exports` in `%s`.", strings.join(offered[:], "`, `", context.temp_allocator), dep.marker))
			return nil
		}
		dir, _ := filepath.join({dep.source, rest}, context.allocator)
		// An `exports` entry naming nothing has been reported there.
		if len(slop_files_in(dir)) == 0 do return nil
		return load_package(from, d, dir, dep, rest)
	}
	dir, _ := filepath.join({project.source, d.path}, context.allocator)
	if len(slop_files_in(dir)) == 0 {
		// Most likely a project from before imports started at `src`, or a package left beside it.
		at_top, _ := filepath.join({project.root, d.path}, context.temp_allocator)
		if project.source != project.root && at_top != project.source && len(slop_files_in(at_top)) > 0 {
			report(from.file, d.pos, d.end, fmt.tprintf("there's no package called `%s`", d.path), fmt.tprintf("`%s` has one, but imports start at `%s`. Move it there, or say `source: \".\"` in `sloppy.scoop` to have them start where that is.", shown_path(at_top), shown_path(project.source)))
			return nil
		}
		help := fmt.tprintf("That would be `.slop` files in `%s`.", shown_path(dir))
		// A directory that only has packages under it, as `src/deep` with `src/deep/inner`, says which they are. The standard libraries are
		// named only when one is close to what's written.
		known := make([dynamic]string, context.temp_allocator)
		for lib in LIBRARIES do if importable(lib) do append(&known, lib.name)
		inside := make([dynamic]string, context.temp_allocator)
		if path_is_dir(dir) {
			for under in package_dirs_under(dir) {
				if under == dir do continue
				if rel, err := filepath.rel(project.source, under, context.temp_allocator); err == nil do append(&inside, rel)
			}
		}
		if len(inside) > 0 {
			slice.sort(inside[:])
			help = fmt.tprintf("`%s` has no `.slop` files of its own, but the packages under it can be imported: `%s`.", shown_path(dir), strings.join(inside[:], "`, `", context.temp_allocator))
		} else if close := closest_name(d.path, known[:]); close != "" {
			help = fmt.tprintf("%s Or did you mean the standard library, `import std/%s`?", help, close)
		}
		if project.made do help = "Import only standard libraries here, as `import std/json`. A package made when the program is built is in no project."
		if len(project.deps) > 0 {
			names := make([dynamic]string, context.temp_allocator)
			for name in project.deps do append(&names, name)
			slice.sort(names[:])
			help = fmt.tprintf("%s A dependency's start with its name here: `%s/...`. What those depend on has to be named in `deps` to be imported.", help, strings.join(names[:], "/...`, `", context.temp_allocator))
		}
		report(from.file, d.pos, d.end, fmt.tprintf("there's no package called `%s`", d.path), help)
		return nil
	}
	return load_package(from, d, dir, project, d.path)
}

load_package :: proc(from: ^Package, d: Import_Decl, whole: string, project: ^Project, inner: string) -> ^Package {
	// Shown the way messages show its files' paths.
	dir := shown_path(whole)
	paths := slop_files_in(dir)
	real, err := absolute_path(dir, context.allocator)
	if err != nil do real = dir
	if existing, seen := c.by_dir[real]; seen {
		if slice.contains(c.loading[:], existing) {
			report_cycle(from, existing, d)
			return nil
		}
		return existing
	}
	path := package_path(project, inner)
	if other, taken := c.by_path[path]; taken && other != real {
		report(from.file, d.pos, d.end, fmt.tprintf("`%s` and `%s` would both be `%s` in this program", shown_path(other), shown_path(real), path), "Change one project's `name`, or rename the directory. That path is what tells packages apart in the C and in `sloppy_migrations`.")
		return nil
	}
	c.by_path[path] = real
	parsed, was_parsed := c.parsed[real]
	pkg := new_package(was_parsed ? parsed.file : load_files(dir, paths), path)
	pkg.ast = parsed.ast
	pkg.dir = real
	pkg.project = project
	pkg.file.overridden = project.overridden[:]
	pkg.exported = slice.contains(project.exports[:], inner)
	c.by_dir[real] = pkg
	check_package(pkg)
	return pkg
}

@(private = "file")
report_cycle :: proc(from, target: ^Package, d: Import_Decl) {
	chain := make([dynamic]string, context.temp_allocator)
	on_it := false
	for pkg in c.loading {
		on_it = on_it || pkg == target
		if on_it do append(&chain, pkg.path)
	}
	append(&chain, target.path)
	report(from.file, d.pos, d.end, fmt.tprintf("these packages import each other: %s", strings.join(chain[:], " -> ", context.temp_allocator)), "Move what they share into a package of its own. Packages can't import each other in a circle, as each is checked using what it imports.")
}

@(private = "file")
is_public_type :: proc(pkg: ^Package, name: string) -> bool {
	info, ok := pkg.types[name]
	return ok && info.is_pub
}

@(private = "file")
is_public_fn :: proc(pkg: ^Package, name: string) -> bool {
	f, ok := pkg.fns[name]
	return ok && f.decl.is_pub
}

is_public_const :: proc(pkg: ^Package, name: string) -> bool {
	b, ok := pkg.consts[name]
	return ok && b.is_pub
}

has_public :: proc(pkg: ^Package, name: string) -> bool {
	return is_public_type(pkg, name) || is_public_fn(pkg, name) || is_public_const(pkg, name)
}

public_names :: proc(pkg: ^Package) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	for name in pkg.types do if is_public_type(pkg, name) do append(&names, name)
	for name in pkg.fns do if is_public_fn(pkg, name) do append(&names, name)
	for name in pkg.consts do if is_public_const(pkg, name) do append(&names, name)
	slice.sort(names[:])
	return names[:]
}

// `time.Secret` or `import std/time { Secret }`, when the package doesn't show that.
report_no_member :: proc(pkg: ^Package, name: string, pos: Pos, end: int) {
	if pkg.failed do return
	if is_completing(name) {
		complete_package(pkg)
		return
	}
	_, is_type := pkg.types[name]
	_, is_fn := pkg.fns[name]
	_, is_const := pkg.consts[name]
	// `json.isNumeral`, which the prelude declares for `json.Numeral`'s rule, is `json`'s private function as it was when `json` declared it.
	is_fn = is_fn || pkg.lib != nil && slice.contains(PRIVATE_NAMES, name) && prelude_library(name) == pkg.lib.name
	if (is_type || is_fn || is_const) && !is_internal_name(name) {
		report(c.file, pos, end, fmt.tprintf("`%s` is private to `%s`", name, pkg.path), "Only what's declared with `pub` can be used outside its package.")
		return
	}
	names := public_names(pkg)
	if now := renamed_to(pkg, name); now != "" && slice.contains(names, now) {
		d := report(c.file, pos, end, fmt.tprintf("`%s` has nothing public called `%s`", pkg.path, name), fmt.tprintf("It's `%s.%s` now.", called_at(pkg, pos.offset), now))
		fixed(d, end - len(name), end, now)
		return
	} else if now != "" {
		// Somewhere else now, as `crypto.fromHex` is `Bytes.fromHex`: written over the package and the name, where both are written.
		d := report(c.file, pos, end, fmt.tprintf("`%s` has nothing public called `%s`", pkg.path, name), renamed_help(now))
		text := c.file.text
		if strings.has_prefix(now, "format.") || !is_plain_name(now) || pos.offset < 0 || end > len(text) || pos.offset > end do return
		from := pos.offset
		if text[from:end] == name && from > 0 && text[from - 1] == '.' {
			from -= 1
			for from > 0 && is_plain_name(text[from - 1:from]) && text[from - 1] != '.' do from -= 1
		}
		if strings.has_suffix(text[from:end], fmt.tprintf(".%s", name)) do fixed(d, from, end, now)
		return
	}
	help := ""
	if pkg.lib != nil && pkg.lib.name == "sql" && engine_hint(name) != "" {
		help = engine_hint(name)
	} else if from := library_naming(name); from != "" && pkg.path != from {
		help = is_namespace_library(from) ? fmt.tprintf("It comes with `import std/%s`, and then it's just `%s`.", from, name) : fmt.tprintf("It's in `%s`: `import std/%s {{ %s }}`, and then it's just `%s`.", from, from, name, name)
	} else if _, ok := c.prelude.types[name]; ok && !is_internal_name(name) {
		help = fmt.tprintf("`%s` is always there, with no import, so it's just `%s`.", name, name)
	} else if other := same_meaning(name, names); other != "" {
		help = fmt.tprintf("Write `%s.%s`.", called_at(pkg, pos.offset), other)
	} else if elsewhere := library_with(pkg, called_at(pkg, pos.offset), name); elsewhere != "" {
		help = elsewhere
	} else if close := closest_name(name, names); close != "" {
		help = fmt.tprintf("Did you mean `%s`?", close)
	} else {
		help = what_is_there(pkg.path, names)
	}
	report(c.file, pos, end, fmt.tprintf("`%s` has nothing public called `%s`", pkg.path, name), help)
}

// What another standard library has by this name, for a library that doesn't: `http.raw` is in `html`.
@(private = "file")
library_with :: proc(pkg: ^Package, called, name: string) -> string {
	if pkg.lib == nil do return ""
	// A name that starts with `__` is a library's own, which no program can reach in any of them.
	if strings.has_prefix(name, "$") do return ""
	// What it has only in a program that imports another library too, as `http.zstd` with `import std/zstd`.
	for each in pkg.lib.with {
		if library_shows(each.slop, name) do return fmt.tprintf("`%s.%s` comes with `import std/%s`.", called, name, each.library)
	}
	for &lib in LIBRARIES {
		if &lib != pkg.lib && importable(lib) && library_shows(lib.slop, name) do return fmt.tprintf("`%s` has one: `%s.%s`, with `import std/%s`.", lib.name, last_segment(lib.name), name, lib.name)
	}
	return ""
}

imports_at :: proc(offset: int) -> ^File_Imports {
	if len(c.pkg.imports) == 0 do return nil
	// The offsets of `layout`'s argument are in the argument. Use the first file's imports.
	if c.file != nil && c.file.path == "<type>" do return &c.pkg.imports[0]
	return &c.pkg.imports[part_index(c.pkg.file, offset)]
}

// What the file at this offset calls a package, for code written there: the name an import of it gives, or the last part of its path.
called_at :: proc(pkg: ^Package, offset: int) -> string {
	if imports := imports_at(offset); imports != nil {
		for q in imports.qualified do if q.pkg == pkg do return q.name
	}
	return pkg.name
}

// What the file at this offset calls a type, for code written into it: `Color` where it's imported by name or with `.*`, and
// `gooey.Color` where only its package is.
type_written_at :: proc(info: ^Named_Info, offset: int) -> string {
	// `collections.Map` or `sql.Db` where the file imports it without listing it.
	if library := library_naming(info.name); library != "" && (needs_import(info) || is_sql_pkg(info.pkg)) {
		if d := library_import(offset, library); d != nil && len(d.names) == 0 && !d.star do return fmt.tprintf("%s.%s", d.alias != "" ? d.alias : last_segment(library), info.name)
	}
	if info.pkg == nil || info.pkg == c.pkg || info.is_prelude do return info.name
	if imports := imports_at(offset); imports != nil {
		if slice.contains(imports.stars[:], info.pkg) do return info.name
		for q in imports.listed do if q.pkg == info.pkg && q.name == info.name do return info.name
		for q in imports.qualified do if q.pkg == info.pkg do return fmt.tprintf("%s.%s", q.name, info.name)
	}
	return qualified_name(info)
}

// Where a file of this package lists this name in an import's `{ ... }`. A declaration of the package's own with that name would hide it there.
listed_in_import :: proc(name: string) -> (from: ^Package, at: Import_Name, listed: bool) {
	if c.pkg == nil || c.pkg.ast == nil do return
	for d in c.pkg.ast.imports {
		for n in d.names {
			if n.name != name do continue
			imports := imports_at(n.pos.offset)
			if imports == nil do continue
			for q in imports.listed do if q.name == name do return q.pkg, n, true
		}
	}
	return
}

// Which imported packages show this name to the file at this offset: usually none, and two is enough to complain.
@(private = "file")
imported_from :: proc(name: string, offset: int, has: proc(pkg: ^Package, name: string) -> bool) -> (first, second: ^Package) {
	imports := imports_at(offset)
	if imports == nil do return nil, nil
	add :: proc(pkg: ^Package, first, second: ^^Package) {
		switch {
		case first^ == nil: first^ = pkg
		case first^ != pkg && second^ == nil: second^ = pkg
		}
	}
	for listed in imports.listed {
		if listed.name == name && has(listed.pkg, name) do add(listed.pkg, &first, &second)
	}
	for pkg in imports.stars {
		if has(pkg, name) do add(pkg, &first, &second)
	}
	return first, second
}

@(private = "file")
report_clash :: proc(name: string, a, b: ^Package, pos: Pos, end: int) {
	report(c.file, pos, end, fmt.tprintf("`%s` could be from `%s` or from `%s`, since this file imports it from both", name, a.path, b.path), fmt.tprintf("Say which one, as in `%s.%s`.", a.name, name))
}

// A package with queries sees what SQL brings before what it imports, since code generated for it counts on that. Any other package in a
// program with SQL can name its public part, with each engine's `Db` the same type everywhere; imports come first so adding a `schema`
// elsewhere changes nothing here. An engine's own package counts as having SQL, since it's made of what SQL brings.
package_has_sql :: proc() -> bool {
	return c.pkg.engine != "" || c.pkg.ast != nil && (len(c.pkg.ast.sql.queries) > 0 || len(c.pkg.ast.sql.schemas) > 0)
}

is_sql_pkg :: proc(pkg: ^Package) -> bool {
	return pkg != nil && (pkg == c.sql_pkg || pkg.engine != "" && c.sql_engines[pkg.engine] == pkg)
}

// What a query's failures are kept by, for a database: its name in its own package, and with that package's path in another.
database_key :: proc(from: ^Package, name: string) -> string {
	return fmt.aprintf("%s.%s", from.path, name)
}

// What SQL brings that a package can name: its engine's `Db` first, then any other engine one of its databases is on, then what every engine shares.
@(private = "file")
sql_scope :: proc() -> []^Package {
	out := make([dynamic]^Package, context.temp_allocator)
	append(&out, engine_pkg())
	if c.pkg != nil {
		for engine in c.pkg.db_engines {
			if pkg := c.sql_engines[engine]; pkg != nil && pkg != out[0] do append(&out, pkg)
		}
	}
	append(&out, c.sql_pkg)
	return out[:]
}

type_in_scope :: proc(name: string, pos: Pos, end: int, quiet := false) -> (^Named_Info, bool) {
	if info, found := type_in_scope_any(name, pos, end, quiet); found && !(names_internal(name) && !(info.pkg == c.pkg && info.type_decl != nil && !info.type_decl.is_generated)) do return info, true
	return nil, false
}

@(private = "file")
type_in_scope_any :: proc(name: string, pos: Pos, end: int, quiet: bool) -> (^Named_Info, bool) {
	if info, ok := c.pkg.types[name]; ok do return info, true
	// A type generated code knows and can't write, where it makes one. See derived_lower.odin.
	if pin, is_pin := c.pkg.pins[name]; is_pin {
		if t := prune(pin); t != nil && t.kind == .Named do return t.info, true
	}
	written := program_writes() && !is_made_name(name)
	if info, ok := c.prelude.types[name]; ok && !(needs_import(info) && written && !namespace_imported(name, pos.offset)) do return info, true
	if c.sql_pkg != nil && package_has_sql() && !written {
		for pkg in sql_scope() do if pkg != nil {
			if info, ok := pkg.types[name]; ok do return info, true
		}
	}
	first, second := imported_from(name, pos.offset, is_public_type)
	if first == nil {
		if c.sql_pkg != nil && !written {
			for pkg in sql_scope() do if pkg != nil && is_public_type(pkg, name) do return pkg.types[name], true
		}
		return nil, false
	}
	if second != nil && !quiet do report_clash(name, first, second, pos, end)
	return first.types[name], true
}

// `fs.Info`: a type the prelude declares under one of its namespaces, as `type fs.Info = ...`, which only the prelude can. It's
// known by that whole name, so a program's own `Info` is another type. A variable called `fs` hides these with the namespace. Where `fs` is written at `pos`,
// it needs its import, as `fs` alone does.
namespaced_type :: proc(namespace, name: string, pos := Pos{offset = -1}) -> ^Named_Info {
	if namespace not_in c.prelude.types do return nil
	if _, shown := type_in_scope(namespace, pos, pos.offset + len(namespace), quiet = true); !shown do return nil
	return c.prelude.types[fmt.tprintf("%s.%s", namespace, name)]
}

// `fs`, `env` or `program`: a record of the prelude's with no fields and a lowercase name, which holds functions, constants and types under it.
is_namespace_type :: proc(info: ^Named_Info) -> bool {
	return info.is_prelude && info.kind == .Record && len(info.fields) == 0 && len(info.name) > 0 && 'a' <= info.name[0] && info.name[0] <= 'z'
}

// One mistake gets one error: what would come next would only be guessing which type was meant.
type_clashes :: proc(name: string, pos: Pos) -> bool {
	if name in c.pkg.types || name in c.prelude.types do return false
	if c.sql_pkg != nil && package_has_sql() {
		for pkg in sql_scope() do if pkg != nil && name in pkg.types do return false
	}
	_, second := imported_from(name, pos.offset, is_public_type)
	return second != nil
}

fn_in_scope :: proc(name: string, pos: Pos, end: int, quiet := false) -> (^Fn_Info, bool) {
	if f, found := fn_in_scope_any(name, pos, end, quiet); found && !(names_internal(name) && !users_own_fn(f)) do return f, true
	return nil, false
}

@(private = "file")
fn_in_scope_any :: proc(name: string, pos: Pos, end: int, quiet: bool) -> (^Fn_Info, bool) {
	if f, ok := c.pkg.fns[name]; ok do return f, true
	if f, ok := c.prelude.fns[name]; ok && !(prelude_library(name) != "" && program_writes() && !is_made_name(name)) do return f, true
	if c.sql_pkg != nil && package_has_sql() {
		for pkg in sql_scope() do if pkg != nil {
			if f, ok := pkg.fns[name]; ok do return f, true
		}
	}
	first, second := imported_from(name, pos.offset, is_public_fn)
	if first == nil do return nil, false
	if second != nil && !quiet do report_clash(name, first, second, pos, end)
	return first.fns[name], true
}

const_in_scope :: proc(name: string, pos: Pos, end: int, quiet := false) -> (^Binding, bool) {
	if b, found := const_in_scope_any(name, pos, end, quiet); found && !(names_internal(name) && b.pkg != c.pkg) do return b, true
	return nil, false
}

// Whether the program's own code names one of the prelude's C functions, as `sl_json_new`, which it can't. The prelude, the standard libraries and
// what the compiler writes can. The standard library's and the compiler's other own names are `$x`, which no program can write: see `is_made_name`.
names_internal :: proc(name: string) -> bool {
	return strings.has_prefix(name, "sl_") && program_writes() && c.pkg.lib == nil && c.pkg.engine == "" && c.pkg != c.sql_pkg && !c.file.internal
}

// A type of the prelude's or a standard library's, whose `$` fields are its own.
is_library_type :: proc(info: ^Named_Info) -> bool {
	return info.is_prelude || info.pkg != nil && (info.pkg.lib != nil || is_sql_pkg(info.pkg))
}

// Whether a field of a library's type is the library's own, which the program's code being checked here can't reach however it goes about it: by name, by
// `fieldsOf`, or in a `view` or `changes` of the type. The library itself, the prelude and what the compiler writes for itself can.
library_own_field :: proc(info: ^Named_Info, name: string) -> bool {
	return strings.has_prefix(name, "$") && is_library_type(info) && !c.in_prelude && c.pkg != nil && c.pkg.lib == nil && c.pkg.engine == "" && c.pkg != c.sql_pkg
}

// The compiler's own tests of what's internal, as the JSON writer a type's `$writeJson` is made into. Only these files, in the tests of the
// checkout this compiler was built from, can name it: no program anywhere else can.
@(private = "file")
INTERNALS_TESTED :: []string{"json_union_writer.slop", "json_record_writer.slop", "json_direct.slop", "json_format.slop", "json_read.slop", "marshal_sets_tuples_bytes.slop", "marshal_union.slop", "template.slop", "queue_otel.slop", "http_page.slop", "zip.slop", "mut_bytes_batches.slop"}

tests_internals :: proc(path: string) -> bool {
	if !slice.contains(INTERNALS_TESTED, filepath.base(path)) do return false
	real, err := absolute_path(path, context.temp_allocator)
	tests, _ := filepath.join({filepath.dir(strings.trim_suffix(#directory, "/")), "tests"}, context.temp_allocator)
	return err == nil && strings.has_prefix(real, tests) && len(real) > len(tests) && real[len(tests)] == '/'
}

// A file whose `$x` are its own, read from where it's kept: the standard libraries' and the preludes' in the checkout this compiler was built from, and
// the tests above. A library or prelude the compiler has built in is internal without this, as it isn't read from a file.
source_is_internal :: proc(path: string) -> bool {
	if !strings.has_suffix(path, ".slop") do return false
	if tests_internals(path) do return true
	real, err := absolute_path(path, context.temp_allocator)
	if err != nil do return false
	src := strings.trim_suffix(#directory, "/")
	lib, _ := filepath.join({filepath.dir(src), "lib"}, context.temp_allocator)
	return filepath.dir(real) == lib || filepath.dir(real) == src && strings.has_prefix(filepath.base(real), "prelude")
}

// A function the program declared itself, and not one the compiler made for it, as a type's `$marshal`.
users_own_fn :: proc(f: ^Fn_Info) -> bool {
	return f.library == "" && f.decl != nil && !f.decl.is_generated
}

@(private = "file")
const_in_scope_any :: proc(name: string, pos: Pos, end: int, quiet: bool) -> (^Binding, bool) {
	if b, ok := c.pkg.consts[name]; ok do return b, true
	if b, ok := c.prelude.consts[name]; ok do return b, true
	first, second := imported_from(name, pos.offset, is_public_const)
	if first == nil do return nil, false
	if second != nil && !quiet do report_clash(name, first, second, pos, end)
	return first.consts[name], true
}

// The package an expression names, as the `time` in `time.PlainDate`. Anything in the program with that name comes first.
package_named_by :: proc(e: ^Expr, quiet := false) -> ^Package {
	ident, is_ident := e.v.(Ident)
	if !is_ident || lookup(ident.name) != nil do return nil
	return qualifier_in_scope(ident.name, e.pos, e.end, quiet)
}

qualifier_in_scope :: proc(name: string, pos: Pos, end: int, quiet := false) -> ^Package {
	if pkg, generated := c.pkg.sql_qualifiers[name]; generated do return pkg
	if name in c.pkg.types || name in c.pkg.fns || name in c.pkg.consts do return nil
	imports := imports_at(pos.offset)
	if imports == nil do return nil
	found: ^Package
	for q in imports.qualified {
		if q.name != name do continue
		// `import std/fs` gives the prelude's `fs`, whose functions aren't the library's own: see `IMPORTED_NAMES`.
		if q.pkg.lib != nil && is_namespace_library(q.pkg.lib.name) do continue
		if found != nil && found != q.pkg {
			if !quiet do report(c.file, pos, end, fmt.tprintf("`%s` could be `%s` or `%s`, since this file imports both", name, import_path(found), import_path(q.pkg)), fmt.tprintf("Give one its own name: `import %s as ...`.", import_path(q.pkg)))
			return found
		}
		found = q.pkg
	}
	return found
}

// A package's path under its project's source directory, as `exports` writes it.
path_in_project :: proc(pkg: ^Package) -> string {
	inner, err := filepath.rel(pkg.project.source, pkg.dir, context.temp_allocator)
	return err == nil ? inner : pkg.path
}

// The package in this project that a type's name comes from, if other projects can't import it.
unexported_package_of :: proc(name: Type_Name, pos: Pos) -> ^Package {
	first := name.parts[0]
	found: ^Package
	if len(name.parts) > 1 {
		found = qualifier_in_scope(first, pos, pos.offset + len(first), quiet = true)
	} else if first not_in c.pkg.types {
		imports := imports_at(pos.offset)
		if imports == nil do return nil
		for listed in imports.listed do if listed.name == first do found = listed.pkg
		if found == nil do for star in imports.stars do if is_public_type(star, first) do found = star
	}
	if found == nil || found.project != c.pkg.project || found.exported do return nil
	return found
}

// What the file at this offset can see of these, for "did you mean".
names_in_scope :: proc(names: ^[dynamic]string, kind: Name_Kind, offset: int) {
	add_own :: proc(names: ^[dynamic]string, kind: Name_Kind, pkg: ^Package, offset: int) {
		switch kind {
		case .Type: for n, info in pkg.types do if pkg != c.prelude || !needs_import(info) || namespace_imported(n, offset) do append(names, n)
		case .Fn: for n in pkg.fns do if pkg != c.prelude || prelude_library(n) == "" do append(names, n)
		case .Const: for n in pkg.consts do append(names, n)
		}
	}
	add_own(names, kind, c.pkg, offset)
	if c.prelude != c.pkg do add_own(names, kind, c.prelude, offset)
	imports := imports_at(offset)
	if imports == nil do return
	shows := [Name_Kind]proc(pkg: ^Package, name: string) -> bool{.Type = is_public_type, .Fn = is_public_fn, .Const = is_public_const}
	for listed in imports.listed {
		if shows[kind](listed.pkg, listed.name) do append(names, listed.name)
	}
	for pkg in imports.stars {
		for name in public_names(pkg) {
			if shows[kind](pkg, name) do append(names, name)
		}
	}
}

// `PlainDate`, written in a file that has `import std/time`: it's right there, under its package's name.
// Where a type goes, only a library's types count: `a: number` isn't `random.number`, which is a function.
import_hint :: proc(name: string, offset: int, types_only := false) -> string {
	if hint := library_hint(name, offset, types_only); hint != "" do return hint
	// `json.encode(x)` with no `import std/json`: the name is a library's, whatever else has something called that.
	for other in c.pkg.imports {
		for q in other.qualified do if q.name == name && !q.pkg.failed {
			written := q.name == q.pkg.name ? import_path(q.pkg) : fmt.tprintf("%s as %s", import_path(q.pkg), q.name)
			return fmt.tprintf("Write `import %s` at the top of this file too. Another file here imports `%s`, and imports are per file.", written, name)
		}
	}
	imports := imports_at(offset)
	// `time.Instant` after `import std/time as t`: the package is here, under the other name.
	if imports != nil {
		for q in imports.qualified do if q.name != name && !q.pkg.failed && q.pkg.name == name {
			// `http.api()` after `import std/queue/http as jobs`, which could as well be the standard library `http`, not imported.
			if lib := find_library(name); lib != nil && importable(lib^) && q.pkg.lib != lib {
				return fmt.tprintf("This file imports `%s` as `%s`: if that's what's meant, write `%s` here. If it's the standard library `%s`, write `import std/%s` at the top.", import_path(q.pkg), q.name, q.name, name, name)
			}
			return fmt.tprintf("This file imports `%s` as `%s`, so write `%s` here.", import_path(q.pkg), q.name, q.name)
		}
	}
	if find_library(name) != nil {
		said := fmt.tprintf("`%s` is a standard library, which this file doesn't import. Write `import std/%s` at the top.", name, name)
		if called := libraries_called(name); called != "" do said = fmt.tprintf("%s %s is called `%s` too.", said, called, name)
		return said
	}
	if called := libraries_called(name); called != "" do return fmt.tprintf("There's %s, which this file doesn't import. Write its import at the top, and then it's `%s` here.", called, name)
	// `store.save(x)`, where `src/store` is a package of this project's.
	if project := c.pkg.project; project != nil && c.pkg.lib == nil && c.pkg.path != name {
		if dir, err := filepath.join({project.source, name}, context.temp_allocator); err == nil && len(slop_files_in(dir)) > 0 {
			return fmt.tprintf("`%s` is a package of this project's, which this file doesn't import. Write `import %s` at the top.", name, name)
		}
	}
	if imports == nil do return ""
	for q in imports.qualified {
		if has_public(q.pkg, name) do return fmt.tprintf("That's `%s.%s`, or write `import %s {{ %s }}` to use it on its own.", q.name, name, import_path(q.pkg), name)
	}
	// Imports are per file, so another file having it doesn't help this one.
	for other in c.pkg.imports {
		for q in other.qualified {
			if has_public(q.pkg, name) do return missing_import_hint(name, q.pkg.path, import_path(q.pkg))
		}
	}
	// `Decimal` is the compiler's own, named by `import std/decimal`.
	if name == "Decimal" do return missing_import_hint(name, "decimal", "std/decimal")
	// `Db`, `Pool` and `DbError` in a program with no `schema` yet, where `library_naming` has no package to ask.
	if c.sql_pkg == nil {
		for text in ([]string{PRELUDE_SQL, PRELUDE_ENGINE}) {
			if library_shows(text, name, types_only) do return fmt.tprintf("It's in `sql`, which comes with a `schema`. Write `schema {{ ... }}` for PostgreSQL, or `schema sqlite {{ ... }}`, and `import std/sql {{ %s }}`.", name)
		}
	}
	// `Problems` is `format`'s and `proto`'s, and nothing here says which was meant.
	having := make([dynamic]string, context.temp_allocator)
	for library in LIBRARIES {
		if importable(library) && (library_shows(library.slop, name, types_only) || prelude_shows_for(library.name, name, types_only)) do append(&having, library.name)
	}
	switch len(having) {
	case 0:
		return ""
	case 1:
		return missing_import_hint(name, having[0], strings.concatenate({STD, having[0]}, context.temp_allocator))
	}
	shown := make([dynamic]string, context.temp_allocator)
	for library in having do append(&shown, fmt.tprintf("`import std/%s {{ %s }}`", library, name))
	return fmt.tprintf("%d standard libraries have one, and this file imports none of them. Write %s.", len(having), strings.join(shown[:], " or ", context.temp_allocator))
}

@(private = "file")
missing_import_hint :: proc(name, shown, path: string) -> string {
	return fmt.tprintf("It's in `%s`, which this file doesn't import. Write `import %s {{ %s }}`, or `import %s.*`.", shown, path, name, path)
}

// Whether the prelude declares this as `library`'s, as it does `json.Value`, so the library has it in public though its text doesn't.
@(private = "file")
prelude_shows_for :: proc(library, name: string, types_only: bool) -> bool {
	if prelude_library(name) != library || slice.contains(PRIVATE_NAMES, name) do return false
	if _, ok := c.prelude.types[name]; ok do return true
	_, is_fn := c.prelude.fns[name]
	return is_fn && !types_only
}

// Whether a standard library other than `library` has this in public too, as `dbus`, `toml` and `proto` have a `Value` as well as `json`.
@(private = "file")
others_show :: proc(library, name: string, types_only: bool) -> bool {
	for other in LIBRARIES do if other.name != library && importable(other) && library_shows(other.slop, name, types_only) do return true
	return false
}

// Whether a library nothing has imported yet has this in public. Only lookups after a mistake get here, so it can afford to read the text.
@(private = "file")
library_shows :: proc(text, name: string, types_only := false) -> bool {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		words := strings.trim_left_space(line)
		if !strings.has_prefix(words, "pub ") do continue
		fields := strings.fields(words, context.temp_allocator)
		for field, i in fields {
			if i == 0 || i + 1 >= len(fields) || !(field == "type" || field == "alias" || field == "fn" || field == "component" || field == "let" || field == "interface") do continue
			declared := fields[i + 1]
			for r, at in declared {
				if !(r == '_' || r == '$' || ('0' <= r && r <= '9') || ('a' <= r && r <= 'z') || ('A' <= r && r <= 'Z')) {
					declared = declared[:at]
					break
				}
			}
			// `pub fn Currency.parse` is a method of `Currency`, not what declares it.
			if declared == name && !strings.has_prefix(fields[i + 1][len(declared):], ".") && (!types_only || field == "type" || field == "alias" || field == "interface") do return true
			break
		}
	}
	return false
}

// A missing import is one mistake, however often the file uses what it would bring in. Imports are per file, so with an offset, it's once in each,
// and said again where it was said, as a body is checked again when a pass finds more and what it said the first time is forgotten.
already_hinted :: proc(name: string, offset := -1) -> bool {
	key := offset < 0 ? name : fmt.tprintf("%s in %d", name, part_index(c.pkg.file, offset))
	if at, said := c.pkg.hinted[key]; said do return offset < 0 || at != offset
	c.pkg.hinted[key] = offset
	return false
}

// What the prelude declares that only an import names, with the library whose import does. They're the prelude's, so what's on them, the prelude's own use of
// them and their C are as they were, but the program's code, or a library's, writes the name only after that import. A value of one needs nothing, as `env.all()`
// gives a `Map` and `req.gone` is a `Cancel`. `fs`, `env` and `program` are namespaces with their library's name, which `import std/fs` gives as they are, as in
// `fs.readText(path)`, with what's under them, as `fs.Info`. See `check_package`.
IMPORTED_NAMES :: [][2]string {
	{"Map", "collections"},
	{"MutMap", "collections"},
	{"Set", "collections"},
	{"MutSet", "collections"},
	{"MapEntry", "collections"},
	{"SharedMap", "collections"},
	{"hashOf", "collections"},
	{"fs", "fs"},
	{"env", "env"},
	{"program", "program"},
	{"stdin", "io"},
	{"stdout", "io"},
	{"stderr", "io"},
	{"Atom", "tasks"},
	{"Counter", "tasks"},
	{"TaskLocal", "tasks"},
	{"Restore", "tasks"},
	{"Weak", "tasks"},
	{"Cancel", "tasks"},
	{"Cancelled", "tasks"},
	{"catchPanic", "tasks"},
	{"snapshot", "test"},
	{"any", "test"},
	{"Choices", "test"},
	{"Uuid", "uuid"},
	{"Html", "html"},
	{"Redacted", "format"},
	{"FieldChange", "format"},
	{"NestedChange", "format"},
	{"FieldPath", "format"},
	{"Located", "format"},
	{"nameOf", "shape"},
	{"nameOfValue", "shape"},
	{"docOf", "shape"},
	{"ruleOf", "shape"},
	{"literalsOf", "shape"},
	{"interfacesOf", "shape"},
	{"ownPackages", "shape"},
	{"Rule", "shape"},
	{"Limit", "shape"},
	{"Literal", "shape"},
	{"Constant", "shape"},
	{"Value", "json"},
	{"Numeral", "json"},
	{"isNumeral", "json"},
}

// What's listed above only so that it's no program's name: `json.Numeral`'s rule is `isNumeral(self)`, which a message and `sloppy doc` show, and
// which was `json`'s own function, never a public one. No import gives it.
PRIVATE_NAMES :: []string{"isNumeral"}

// What's `json`'s own in everything but where it's declared: the prelude's tree is what a `json.Value` is, so the prelude declares it, and a
// message, a description and a document call it `json`'s, as they would if `lib/json.slop` declared it.
QUALIFIED_NAMES :: []string{"Value", "Numeral"}

// The library a prelude type is called as part of, as `json.Value`, or "" for one called by its name alone, as `Map` is.
prelude_qualifier :: proc(info: ^Named_Info) -> string {
	if info == nil || !info.is_prelude || !slice.contains(QUALIFIED_NAMES, info.name) do return ""
	return prelude_library(info.name)
}

// The library whose import names this prelude name, or "" for one every program has. A type under a namespace, as `fs.Info`, is the namespace's.
prelude_library :: proc(name: string) -> string {
	root := name
	if dot := strings.index_byte(name, '.'); dot >= 0 do root = name[:dot]
	for row in IMPORTED_NAMES do if row[0] == root do return row[1]
	return ""
}

needs_import :: proc(info: ^Named_Info) -> bool {
	return info.is_prelude && prelude_library(info.name) != ""
}

// `fs`, `env` or `program`, whose import gives the namespace by the library's own name rather than a package.
is_namespace_library :: proc(library: string) -> bool {
	for row in IMPORTED_NAMES do if row[0] == library && row[1] == library do return true
	return false
}

// Whether the file at this offset has the import that gives this namespace, as `import std/fs` gives `fs`.
@(private = "file")
namespace_imported :: proc(name: string, offset: int) -> bool {
	return is_namespace_library(name) && library_import(offset, name) != nil
}

// Whether what's being checked is a program's or a library's own code, and not the prelude's or what the compiler wrote, which can name what only an
// import brings without the import, and the prelude's C functions. Told by where it is: a declaration, a function or a file the compiler made, or code
// it made inside a program's function, which is marked so (`c.made_here`), never by the text at a position. See `names_internal`.
program_writes :: proc() -> bool {
	if c.in_prelude || c.generated != nil || c.compiler_wrote || c.made_here || c.pkg == nil || c.file == nil || is_sql_pkg(c.pkg) do return false
	if c.file.made || c.in_fn != nil && c.in_fn.decl != nil && c.in_fn.decl.is_generated do return false
	return true
}

// The standard library that names this, when only its import does: `collections` for `Map`, `tasks` for `catchPanic`, and `sql` for `Db` in a program with SQL.
library_naming :: proc(name: string, types_only := false) -> string {
	if info, ok := c.prelude.types[name]; ok && needs_import(info) do return prelude_library(name)
	if _, ok := c.prelude.fns[name]; ok && !types_only && prelude_library(name) != "" && !slice.contains(PRIVATE_NAMES, name) do return prelude_library(name)
	if c.sql_pkg == nil do return ""
	if is_public_type(c.sql_pkg, name) do return "sql"
	for _, pkg in c.sql_engines do if is_public_type(pkg, name) do return "sql"
	return ""
}

// What `sql` called a column's text before it said so, for the error about the old name.
SQL_TEXT_RENAMED :: [][2]string{{"Date", "DateText"}, {"Time", "TimeText"}, {"Timestamp", "TimestampText"}, {"Interval", "IntervalText"}, {"Json", "JsonText"}}

@(private = "file")
sql_renamed :: proc(name: string) -> string {
	if c.sql_pkg == nil do return ""
	for row in SQL_TEXT_RENAMED do if row[0] == name do return row[1]
	return ""
}

// Whether the file at `offset` imports this standard library.
imports_library :: proc(offset: int, library: string) -> bool { return library_import(offset, library) != nil }

// The file's import of this library, as `import std/collections`, if the file at this offset has one.
@(private = "file")
library_import :: proc(offset: int, library: string) -> ^Import_Decl {
	if c.pkg.ast == nil do return nil
	part := part_index(c.pkg.file, offset)
	path := strings.concatenate({STD, library}, context.temp_allocator)
	for &d in c.pkg.ast.imports {
		if d.path == path && part_index(c.pkg.file, d.pos.offset) == part do return &d
	}
	return nil
}

// The import with this name added to what it lists, as it's written with it.
@(private = "file")
listed_with :: proc(d: ^Import_Decl, name: string) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for n in d.names do append(&names, n.name)
	append(&names, name)
	return fmt.tprintf("import %s {{ %s }}", d.path, strings.join(names[:], ", ", context.temp_allocator))
}

// `Map` where the file doesn't import `std/collections`, or `Db` where it doesn't import `std/sql`, or doesn't list it: what to write, which
// `import_fix` writes.
@(private = "file")
library_hint :: proc(name: string, offset: int, types_only := false) -> string {
	if now := sql_renamed(name); now != "" do return fmt.tprintf("It's `%s` now, with `import std/sql {{ %s }}`.", now, now)
	library := library_naming(name, types_only)
	if library == "" do return ""
	d := library_import(offset, library)
	if d == nil && others_show(library, name, types_only) do return "" // `Value`, which `dbus`, `toml` and `proto` have too: `import_hint` names them all
	if is_namespace_library(library) do return d == nil ? fmt.tprintf("It's in `%s`, which this file doesn't import. Write `import std/%s` at the top.", library, library) : ""
	if d == nil do return missing_import_hint(name, library, strings.concatenate({STD, library}, context.temp_allocator))
	if len(d.names) > 0 do return fmt.tprintf("It's in `%s`, and this file's import of it doesn't list it. Write `%s`.", library, listed_with(d, name))
	qualifier := d.alias != "" ? d.alias : library
	return fmt.tprintf("That's `%s.%s`, or write `import std/%s {{ %s }}` to use it on its own.", qualifier, name, library, name)
}

// What `sloppy fix` writes for a name only an import brings: the name added to the file's import, or the import, after the others or at the top. The
// first such error in a file has it, so two new imports never land in one place, and the next round adds the next name to the one written.
import_fix :: proc(d: ^Diagnostic, name: string, offset: int, types_only := false) {
	if now := sql_renamed(name); now != "" && d != nil {
		fixed(d, offset, offset + len(name), now)
		return
	}
	library := library_naming(name, types_only)
	if d == nil || library == "" || already_hinted(fmt.tprintf("an import of %s written", library), offset) do return
	if library_import(offset, library) == nil && others_show(library, name, types_only) do return // which one was meant isn't known
	if listed := library_import(offset, library); listed != nil {
		if is_namespace_library(library) do return
		if len(listed.names) > 0 {
			fixed(d, listed.names[len(listed.names) - 1].end, listed.names[len(listed.names) - 1].end, fmt.tprintf(", %s", name))
		} else if listed.alias == "" && !listed.star {
			fixed(d, listed.stop, listed.stop, fmt.tprintf(" {{ %s }}", name))
		}
		return
	}
	line := is_namespace_library(library) ? fmt.tprintf("import std/%s", library) : fmt.tprintf("import std/%s {{ %s }}", library, name)
	part := parts_of(c.pkg.file)[part_index(c.pkg.file, offset)]
	last := -1
	for other in c.pkg.ast.imports {
		if part_index(c.pkg.file, other.pos.offset) != part_index(c.pkg.file, offset) || strings.has_prefix(other.alias, "$") do continue
		last = max(last, other.stop)
	}
	if last >= 0 {
		fixed(d, last, last, fmt.tprintf("\n%s", line))
		return
	}
	// One at the top in a round, which the next round's go after.
	if already_hinted("an import written at the top", offset) do return
	// After the comment at the top, which says what the file is, unless it's about what comes right after it.
	text := c.pkg.file.text
	at := part.start
	for at < part.end && strings.has_prefix(strings.trim_left(text[at:part.end], " \t"), "//") {
		next := strings.index_byte(text[at:part.end], '\n')
		if next < 0 do break
		at += next + 1
	}
	if at > part.start && (at >= part.end || text[at] == '\n') {
		fixed(d, at, at, fmt.tprintf("%s\n", line))
	} else {
		fixed(d, part.start, part.start, fmt.tprintf("%s\n\n", line))
	}
}

// A directory's `.slop` files, sorted, because the order decides what a build writes and which of two duplicates gets the error. As with
// a shell's `*.slop`, that leaves out hidden files, which are mostly editors' temporary ones.
slop_files_in :: proc(path: string) -> []string {
	note_input(.Dir, path)
	if kept, ok := listings[path]; ok && keep_listings do return kept
	if !path_is_dir(path) do return nil
	paths := make([dynamic]string)
	is_slop :: proc(name: string) -> bool {return strings.has_suffix(name, ".slop") && !strings.has_prefix(name, ".")}
	when ODIN_OS == .WASI {
		entries, err := read_directory(path, context.allocator)
		if err != nil do return nil
		for e in entries do if is_slop(e.name) && e.type != .Directory do append(&paths, filepath.join({path, e.name}) or_else "")
	} else {
		// From the directory alone, as Odin's own listing asks the system for each entry's whole path.
		dir := posix.opendir(strings.clone_to_cstring(path, context.temp_allocator))
		if dir == nil do return nil
		for entry := posix.readdir(dir); entry != nil; entry = posix.readdir(dir) {
			name := string(cstring(&entry.d_name[0]))
			if !is_slop(name) || entry.d_type == .DIR do continue
			joined, _ := filepath.join({path, name})
			if entry.d_type == .UNKNOWN && path_is_dir(joined) do continue
			append(&paths, joined)
		}
		posix.closedir(dir)
	}
	slice.sort(paths[:])
	if keep_listings do listings[strings.clone(path)] = paths[:]
	return paths[:]
}

// Whether `slop_files_in` keeps what it found for the rest of the run: a check of a big program asks again for each import, 616 times for dbui. Only a run
// that ends before what it reads can change sets it, as `main` does for a check, a build or an editor's question, with the run's own allocator.
keep_listings: bool
@(private = "file")
listings: map[string][]string

// Every directory from here down that could be a package, in order. As with a package's files, hidden ones are left out, as are `build`
// directories, and any with their own `sloppy.scoop`, which are projects of their own. Links aren't followed, so this can't go in a circle.
package_dirs_under :: proc(root: string) -> []string {
	out := make([dynamic]string)
	walk :: proc(out: ^[dynamic]string, dir: string) {
		append(out, dir)
		note_input(.Tree, dir)
		entries, err := read_directory(dir, context.allocator)
		if err != nil do return
		names := make([dynamic]string, 0, len(entries))
		for e in entries {
			if e.type == .Directory && !strings.has_prefix(e.name, ".") && e.name != "build" do append(&names, e.name)
		}
		slice.sort(names[:])
		for name in names {
			sub, _ := filepath.join({dir, name})
			marker, _ := filepath.join({sub, "sloppy.scoop"})
			if !path_exists(marker) do walk(out, sub)
		}
	}
	walk(&out, root)
	return out[:]
}

slop_files_under :: proc(root: string) -> []string {
	out := make([dynamic]string)
	for dir in package_dirs_under(root) do append(&out, ..slop_files_in(dir))
	return out[:]
}

// `check --stdin-as FILE`: stdin holds FILE's current text, for an editor with unsaved changes. There's only one stdin, so that's one file.
@(private = "file")
stdin_as: string

set_stdin_as :: proc(path: string) {
	whole, err := absolute_path(path, context.allocator)
	stdin_as = err == nil ? whole : path
}

// Text to use for a file instead of what's on disk: what stdin held and, for a rename, what the edits would make of it. By whole path.
source_overrides: map[string]string

read_source :: proc(path: string) -> string {
	if stdin_as != "" || len(source_overrides) > 0 {
		// An unsaved file has no whole path to find, so its text is under the path it was given as.
		whole, err := absolute_path(path, context.allocator)
		if err != nil do whole = path
		if text, given := source_overrides[whole]; given do return text
		// There's only one stdin, however many times this is asked for that file, so what it held is kept.
		if whole == stdin_as {
			data, read_err := os.read_entire_file(os.stdin, context.allocator)
			if read_err != nil {
				fmt.eprintfln("sloppy: can't read stdin: %s", os.error_string(read_err))
				os.exit(1)
			}
			source_overrides[whole] = string(data)
			return string(data)
		}
	}
	note_input(.File, path)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("sloppy: can't read %s: %s", path, os.error_string(err))
		os.exit(1)
	}
	return string(data)
}

load_files :: proc(path: string, paths: []string) -> ^Source_File {
	texts := make([]string, len(paths))
	for p, i in paths do texts[i] = read_source(p)
	return join_files(path, paths, texts)
}
