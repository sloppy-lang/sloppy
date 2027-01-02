package sloppy

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

PRELUDE := #load("prelude.slop", string)

option_info, result_info, error_info, refusal_info, list_info, range_info, chars_info, graphemes_info, bytes_info, template_info, html_template_info, html_info, rendered_info, redacted_info: ^Named_Info
// The prelude's bounds known here, because what they give is built in: `Ord` is `<` and `sortedBy`, `Arithmetic` is `+` and the rest, `Marshal` is the wire.
ord_info, arithmetic_info, marshal_info, shown_info: ^Named_Info

// Whether the type being resolved is written as a bound or a conformance, the only place `Ord`, `Arithmetic` and `Marshal` can go: see `is_bound_only`.
// `typeArgsOf<T, Marshal>()` names one as a bound does.
resolving_bound: bool

// The last time one of those was written as a value's type, and where, for a parameter's fix to find. What was said is kept as its place in its file's list, and
// not a pointer to it, as the list moves when it grows, and both are forgotten before each parameter's type is read: an editor checks program after program in
// one process, and a type at the address an earlier program's was at once had an earlier program's error fixed into whatever was there by then.
@(private = "file")
bound_only_file: ^Source_File
@(private = "file")
bound_only_index: int
@(private = "file")
bound_only_at: ^Type_Expr

// The prelude's interfaces that mean something only as bounds. A value of one could be any value, with nothing to do to it: their methods are operators and
// the wire, which a `T` gets from its instance and an interface's value doesn't. They're picked out by identity, not by being empty, so a program's own
// `interface Tag {}` can be a value's type like any interface.
is_bound_only :: proc(info: ^Named_Info) -> bool {
	return info != nil && (info == ord_info || info == arithmetic_info || info == marshal_info)
}
t_int, t_float, t_bool, t_string, t_char, t_decimal: ^Type

Binding :: struct {
	name:         string,
	type:         ^Type,
	pos:          Pos,
	// For the code generator.
	id:           int,
	live_walk:    int, // which of the code generator's liveness walks `live_slot` numbers it in: see `Live`
	live_slot:    int,
	read_walk:    int, // the walk for what's only read that this is a parameter of, with `read_index` saying which parameter: see `Read_Walk`
	read_index:   int,
	lambda_depth: int,
	end:          int,
	const_value:  ^Expr,
	// A top-level `let` whose value isn't known until the program runs, worked out once before `main`: see `check_started_let`.
	at_start:     ^Const_Decl,
	// For a `var` with no type written, whose type covers everything it's given: `widens_from` is the `let` that made it, and `widened`,
	// once a later assignment has widened it, says what did.
	widens_from:  ^Stmt,
	widened:      ^Widening,
	pkg:          ^Package, // a constant's
	comptime:     ^Comptime_Binding, // an `inline for`'s field or position, which is put in place where it's used: see comptime.odin
	each_held:    ^Held_Values, // `let parts = (inline for ...)`: a value for each field, each a local of its own: see comptime.odin
	start_state:  Fn_State, // whether its value has been checked yet, as a function that uses it can be checked first
	is_var:       bool,
	used:         bool, // read somewhere. Assigning to it doesn't count
	assigned:     bool,
	boxed:        bool, // a `var` a closure captures, so both have to see changes
	no_move:      bool, // a `defer` still needs it at the end of the scope, or it's only lent
	lent_item:    bool, // a loop's variable that's only read, from a list that can't change
	is_pub:       bool, // a constant's
	column:       bool, // a column of a test's `cases` table, which has no `let` to point at
	is_test:      bool, // a constant's: `test let`
	held:         bool, // the `self` of a rule of a type of one value, which is what it holds there
	written_out:  bool, // a `comptime` parameter, which whoever called wrote out, so it can be passed on as one
	from_query:   bool, // `let rows = try db.sql { ... }`, so a mistake in using it can say what the query gives
	fn_use:       enum u8 {Unknown, Invoked, Other}, // a direct invocation alone cannot keep the closure
}

// A block's names, in the order they were declared. Most blocks declare a few, so looking along them is quicker than hashing, and only
// a block with more than `SCOPE_LISTED` gets a map as well.
Scope :: struct {
	parent:   ^Scope,
	bindings: [dynamic]Scope_Name,
	by_name:  map[string]int, // where each is in `bindings`, once there are more than `SCOPE_LISTED`
}

Scope_Name :: struct {
	name:    string,
	binding: ^Binding,
}

SCOPE_LISTED :: 16

@(private = "file")
scope_index :: proc(s: ^Scope, name: string) -> int {
	if len(s.bindings) > SCOPE_LISTED {
		at, found := s.by_name[name]
		return found ? at : -1
	}
	// From the newest, which is the likeliest to be read.
	#reverse for n, i in s.bindings do if len(n.name) == len(name) && n.name == name do return i
	return -1
}

scope_get :: proc(s: ^Scope, name: string) -> (^Binding, bool) {
	at := scope_index(s, name)
	if at < 0 do return nil, false
	return s.bindings[at].binding, true
}

scope_put :: proc(s: ^Scope, name: string, b: ^Binding) {
	if at := scope_index(s, name); at >= 0 {
		s.bindings[at].binding = b
		return
	}
	if len(s.bindings) == 0 do reserve(&s.bindings, 2)
	append(&s.bindings, Scope_Name{name, b})
	if len(s.bindings) == SCOPE_LISTED + 1 {
		for n, i in s.bindings do s.by_name[n.name] = i
	} else if len(s.bindings) > SCOPE_LISTED + 1 {
		s.by_name[name] = len(s.bindings) - 1
	}
}

// The loop `break` and `continue` mean, or if there's none, what to tell someone who tries.
Loop_Target :: struct {
	stmt:    ^Stmt,
	no_loop: string,
	inline:  bool, // the nearest is an `inline for`, which isn't a loop once it's been unrolled
	into:    string, // in `into`'s braces, with the nearest loop around the `into`: what it makes
}

// What's being checked: a function, a test or a lambda. `return` and `try` refer to this.
Body :: struct {
	name:      string,
	loop:      Loop_Target,
	ret:       ^Type, // declared or expected; nil while inferring
	inferring: bool,
	in_test:   bool,
	in_fixture: bool,
	run_fixture: bool, // what's using things is itself a fixture for the whole run
	test_code: bool, // a test or anything only tests can reach, where `use` means something
	only_tests: bool, // what only tests can reach, closures in it included, where using a `test` declaration is fine: see `note_test_use`
	// While inferring: Result's two sides are collected separately, so errors from different returns can join up.
	value_ret: ^Type,
	returned:  [dynamic]Returned, // each `return` with a value, to be wrapped in `Some` if another made it optional
	ok_ret:    ^Type,
	errors:    [dynamic]^Type,
	is_result: bool,
	succeeds:  bool, // a `Result` leaves by something other than a written `Err(...)`, so it might be an `Ok`
	first_try: ^Expr,
	in_template: bool, // what's written for a `StringTemplate` parameter, which might never run
	bare_call: string, // a trailing block with no `=>`, where `return` and `try` can't go: what to write instead
	into: string, // `into`'s braces, which nothing can leave the function from: what it makes. A closure in them is a body of its own
	in_else: bool, // a `let`'s `else`, which is said to be what leaves
	last_stmt: ^Stmt, // a function's last statement, where a value is a missing `return`
	last_is_value: bool,
	started_let: string, // the value of a top-level `let` that's worked out at start, which has nowhere for `try` or `return` to go
	fn: ^Fn_Info, // the function this is the body of, and nil for a closure
	refusing: Refusing, // how it fails, if it declares `Error`: see `offer_refusal_fixes`
}

// `var s = Shape.Circle(2.0)` and then `s = .Dot`, which makes `s` a `Shape` from its start. The body is then checked again with `s` as a `Shape`.
Widening :: struct {
	type:  ^Type, // what it is now
	given: string, // what the assignment gave it, as written
	at:    Pos,
	end:   int,
}

Returned :: struct {
	value: ^Expr,
	type:  ^Type,
}

// A value of a type with a `where`, being made.
Rule_Use :: struct {
	expr:     ^Expr,
	info:     ^Named_Info,
	constant: bool, // top-level data, which has no later moment to be checked at
}

// The call in a program that reached a library's code.
Reached_From :: struct {
	file: ^Source_File,
	pos:  Pos,
	end:  int,
}

Reached_File :: struct {
	file:    ^Source_File,
	reached: Reached_From,
}

Int_Literal_Use :: struct {
	expr:     ^Expr,
	text:     string,
	negative: bool,
	type:     ^Type,
}

Checker :: struct {
	file:         ^Source_File,
	pkg:          ^Package, // what's being checked, which is `file`
	prelude:      ^Package,
	root:         ^Package, // what the compiler was asked to build
	packages:     [dynamic]^Package, // those that are done, each after what it imports
	// While the program is lowered, which isn't about any one package's files: a message names a type's package by what it's called across the program. See `package_called`.
	generating:   bool,
	loading:      [dynamic]^Package, // those in the middle of loading what they import, to spot a circle
	by_dir:       map[string]^Package,
	project_root: string,
	project:      ^Project, // the one around what's being compiled
	projects:     map[string]^Project, // every one read, by where its `sloppy.scoop` is
	by_path:      map[string]string, // each package's real directory, by the path that has to tell it apart in this program
	root_files:   [dynamic]^Source_File, // each `sloppy.scoop` read for those, and each other file with a mistake in it, as a migration: see `file_with_mistakes`
	vendor_root:  string, // the program's own project, whose `vendor` holds what was fetched for all of them
	vendor:       ^Vendor_Record, // what's there, read the first time a dependency is in a git repository
	vendor_read:  bool,
	root_git:     map[string]bool, // the repositories and paths that project names itself, whose `rev`s win
	sql_engine:   string, // the engine of the first package with a `schema`, which the whole program uses
	sql_pkg:      ^Package, // what comes with SQL in a program with any, whichever engine
	compiler_wrote: bool, // declaring what the compiler wrote for a query, whose names needn't be imported: see `program_writes`
	made_here:      bool, // checking an expression or a type read from text the compiler wrote, which is marked so: see `program_writes`
	sql_engines:  map[string]^Package, // each engine's `Db`, by "postgres" or "sqlite"
	sql_queries:  int, // how many have been numbered so far
	sqlite_decimal: bool, // a SQLite schema has a decimal column, so the program links SQLite's decimal extension, which then is on each connection
	prims:       map[string]^Type,
	next_var:     int,
	scope:        ^Scope,
	free_scopes:  ^Scope,
	body:         ^Body,
	lambda_depth: int,
	// The bindings a lambda has captured, per lambda being checked.
	lets:         [dynamic]^Binding,
	into_reading: [dynamic]^Into_Reading, // each `into` whose braces are being checked, innermost last: see `check_into`
	open_paths:   [dynamic]^Expr, // each `@Page.total` in what's being checked, whose `T` has to be worked out by its end, and each `@.total` waiting to learn what it starts from. See paths.odin
	path_roots:   map[^Expr]^Type, // what each `@.` that had to wait turned out to start from, for the body's next pass
	can_pass_again: bool, // whether what's being checked is checked again when a pass finds more, as a function's body is
	in_prelude:   bool,
	in_component: bool,
	type_params:  []^Type, // the generics in scope in the function being checked
	// For the code generator: declarations' bindings, by the syntax that introduced them.
	bindings:     map[rawptr]^Binding,
	// Names claimed in the package being declared, reused from one package to the next.
	declared_names: map[string]Claimed_Name,
	pattern_types: map[rawptr]^Type,
	next_binding: int,
	libraries_imported: map[string]bool, // anywhere in the program, known before anything's been checked
	int_literals: [dynamic]Int_Literal_Use, // checked once their final types are known
	literals: [dynamic]Literal_Use, // checked by their provider once the holes' types have settled
	rule_uses:    [dynamic]Rule_Use, // checked once the functions holding the rules have been
	in_constant:  bool, // in the value of a top-level `let`
	starting:     [dynamic]^Binding, // the package's top-level `let`s that are worked out at start, to be checked with its functions
	started_lets: int, // how many top-level `let`s in the whole program are worked out at start; with none, the code generator needn't look for what they need
	locals:       [dynamic]^Binding, // every name a body introduced, to say which were never read
	channel_uses: [dynamic]^Expr, // where channels are made, checked once their final types are known
	uses_weak: bool, // keeping an object alive past its last use can be observed
	uses_layout: bool, // a generic can print the type of a field, including a variant held inside another type
	bound_uses:   [dynamic]Bound_Use, // what's been given to a `T: Ord` or any other bound, the same way
	divisions:    map[^Type]Division, // each `T: Arithmetic` that its function divides
	bound_decls:  [dynamic]Bound_Decl, // each `T: A + B`, checked once every interface's methods are known
	key_uses:     [dynamic]^Expr, // where maps and sets are made, whose keys have to hash, the same way
	interface_values: [dynamic]Box_Use, // one interface's value made another's, said once everything's checked: see `note_interface_value`
	in_fn:        ^Fn_Info, // the function whose body is being checked, if it's one
	made_into:    ^[dynamic]Box_Use, // where what the body being checked makes an interface's value goes: see `note_made_value`
	default_made: map[^Expr]^[dynamic]Box_Use, // the same for a field's default, which is checked once and belongs to no body
	generic_uses: map[^Fn_Info][dynamic]^Expr, // by generic function, its calls of generic functions and uses of them as values: see `note_generic_use`
	implicit_uses: map[^Fn_Info][dynamic]^Expr, // and what it shows or orders of a generic type: see `note_implicit_use`
	// While a library's code is checked because the program called it: that call, which an error in it points at too. See `fn_return`.
	reached:      Reached_From,
	// What that code left to be checked later, by the expression or local it's about, as an index into `reached_files` plus one, so its errors are said
	// in its file too. See `enter_written`.
	reached_by:   map[rawptr]int,
	reached_files: [dynamic]Reached_File,
	// While a body made from a query is checked: the text its positions are in, which isn't `file`'s, and where the query is, which is
	// where anything wrong in it is said. See `error` and `checked_text`.
	generated:    ^Source_File,
	generated_at: ^Pos,
	widened:      map[^Stmt]^Widening, // each `var` a later assignment made wider, by its `let`
	widenings:    int, // how many times that's happened, to tell whether checking a body again found more
	widened_uses: [dynamic]^Expr, // where a widened `var` is read, to explain why that's an error if it is
	loosened:     map[^Expr]bool, // each value given to such a `var` that's checked against what's in it widened: see `widened_inside`
	rewrites:     [dynamic]Rewrite, // what checking changed in the syntax, such as `1` into `Some(1)`, to undo before checking it again
	pattern_rewrites: [dynamic]Pattern_Rewrite,
	shared_answers:   map[Share_Key]bool, // what `shareable` worked out, for a type that had nothing unknown in it when it was asked
	share_met_unknown: bool, // the walk under way came to a type that isn't known yet, so what it says could change
	spelling_errors:  int, // how many errors so far were about how a pattern is written, which doesn't stop it meaning what it means
	defaults_of:  ^Fn_Info, // the function whose parameters' defaults are being checked
	default_expr: ^Expr, // and the default being checked, as a whole, which is the one place `callerName()` can be
	field_defaults: map[^Expr]bool, // the fields' defaults that have been reached, and true once they've been checked
	signature_of: ^Fn_Decl, // the function whose parameters and return type are being resolved, for a `T` it didn't declare
	template_read: ^Expr, // the one `StringTemplate` parameter about to be used in an allowed way
	invoking: ^Expr, // the callee itself, not a value used to compute it
	held_read:    ^Expr, // in the rule of a type of one value: the `self` of a `self.value` or `self.ownMethod()` about to be read, which is the type's own value
	asked_as:     [dynamic]Asked_As, // in an instance, the interfaces the `match type` arms it's inside took its types as: see `reached_through`
	prelude_ast:  ^File_AST,
	libraries:    [dynamic]Loaded_Library, // what `import` brought in, each once
	user_ast:     ^File_AST,
	fixtures_used: bool, // something says `use`, so a test program has to end fixtures after each test
	calls_any: bool, // something calls `any`, so a test program has the simulation
	run_fixtures: [dynamic]^Fn_Info, // the ones for a whole run that something says `use` of
	parsed:       map[string]Parsed_Package, // each directory the program imports, read and parsed by scan_for_sql, for when it's checked
	// And each parsed package's imports of others, so a package with a `pub schema` can find the constraints others name on it.
	scanned_imports: map[^File_AST][dynamic]Scanned_Import,
	wire_known:   map[Wire_Known]Wire_Problem, // what each type declared by its fields has been found to be on the wire, each way: see `wire_own`
	wire_made:    map[^Named_Info]bool, // each type whose wire methods have been made since checking: see `make_wire_methods`
	facts_made:   map[^Named_Info]bool, // each type whose `$rule` and `$literals` have been made: see `make_fact_methods`
	delegated:    map[^Named_Info]bool, // each type of one value whose interfaces' methods have been made from what it holds: see `delegate_methods`
	default_clashes: map[^Named_Info][dynamic]string, // by type, each method two of the interfaces it says have, one with a default, which it's been told to write: see `take_defaults`
	wire_edges:   map[^Type][dynamic]Wire_Edge, // what each function's `T: Marshal` is passed on to: see `wire_ways_for`
	name_clashes: [dynamic]Name_Clash, // names declared in two files of a package, for `sloppy rename` to offer the second a name of its own
	words_written: map[string]map[string]bool, // by the text of a file of a package, the words it writes: see `name_clash`
	comptime:     Comptime_State, // templates, and what's been made of them: see comptime.odin
	walked:       [dynamic]^Instance, // each instance `walk_concrete` made, in the order it made them
	walked_marks: []string, // each `$mark` `walk_concrete` came to, which lowering starts from: see `Lab_IR_Start`
	waits:        ^Wait_Graph, // what the walk found each body calls, while linting: see `lint_waits`
	walks:        int, // how many times it went over the program to find them, which is once for nearly all
	test_unsure:  bool, // something that isn't only for tests may use a `test` declaration, so `check_test_only` has to look: see `note_test_use`
	declaring_test: bool, // the types being resolved are a `test` declaration's own
	// What `sloppy fix` needs to make a function that fails with a rule's `Refusal` declare it: see `offer_refusal_fixes`.
	refusing:     map[^Fn_Info]Refusing,
	calls_of:     map[^Fn_Info][dynamic]Use_In, // each call of a function that declares `Error`, and each use of one as a value
	passed_on:    map[^Expr]^Fn_Info, // a call whose error is only passed on, by `try` or `return`, by this function, or nil where nothing reads it
}

Claimed_Name :: struct {
	pos: Pos,
	end: int,
}

Use_In :: struct {
	e:    ^Expr,
	file: ^Source_File,
}

// A function that declares `Result<T>` or `Result<T, Error>`, and how it can fail, once its body is checked: see `offer_refusal_fixes`.
Refusing :: struct {
	file:      ^Source_File,
	said:      [dynamic]int, // its errors for a `Refusal` where it declares `Error`, by where they are in `file.diagnostics`
	other:     bool, // it fails some other way too, as with `Err(Error(...))`, which only `.context(...)` can join to a `Refusal`
	passes_on: [dynamic]^Fn_Info, // what it calls and passes the error of on with `try` or `return`, each declaring `Error`
}

Rewrite :: struct {
	at:  ^Expr,
	was: Expr,
}

// A type a `match type` arm took as an interface, as `Code` by `Marshal<string> =>`, while the arm's body is checked.
Asked_As :: struct {
	type:  ^Type,
	iface: ^Type,
}

Pattern_Rewrite :: struct {
	at:  ^Pattern,
	was: Pattern,
}

Parsed_Package :: struct {
	file: ^Source_File,
	ast:  ^File_AST,
}

// An import as scan_for_sql read it, before anything's checked: what a file calls the package, what it lists, and the package's directory.
Scanned_Import :: struct {
	name:   string,
	listed: []string,
	dir:    string,
}

c: Checker

// A program is checked in two halves: what it imports, and then what's its own.
check_program :: proc(file: ^Source_File) {
	if !goes_on_from_imports(file) do check_imports(file)
	imports_checked = false
	if !file.gave_up do check_own(c.root)
	offer_refusal_fixes()
	check_linked_defines()
	say_interface_values(file)
}

// Whether `c` is as `check_imports` left it, with nothing wrong in how the program imports what it does.
imports_checked: bool

// The first half: starts the checker afresh, with the prelude and all that `file`'s program imports, which is most of the time a small program takes. It's the
// same for the program however the rest of it changes, so what checks one again and again can do this once, and then `check_program` in a fork for each, which
// goes on from here. In a fork, as checking what's the program's own adds to what it imports. The tests' sweeps through broken code do.
check_imports :: proc(file: ^Source_File) {
	// What the last program's lowering kept is of its types, and may be gone as they may: a build reads the next one's headers before its first pass makes `g`
	// again, and asks for types then.
	walk_gen_fresh(file)
	check_prelude()
	c.project_root = find_project_root(file.path)
	c.project = load_project(c.project_root)
	c.root = new_root_package(file)
	scan_for_sql(file)
	said := len(file.diagnostics)
	imports_checked = check_imports_of(c.root) && len(file.diagnostics) == said
}

// Makes `file` the program whose imports `check_imports` checked, if it's the same one with something else in it, and what was checked would come to the same.
@(private = "file")
goes_on_from_imports :: proc(file: ^Source_File) -> bool {
	if !imports_checked || file.path != c.root.file.path || len(file.parts) != len(c.root.file.parts) do return false
	unread := file^
	check_source_is_text(file)
	ast := parse_file(file)
	if file.gave_up || !imports_the_same(file, ast) {
		file^ = unread
		return false
	}
	if named, found := c.scanned_imports[c.root.ast]; found do c.scanned_imports[ast] = named
	c.root.file, c.root.ast, c.user_ast = file, ast, ast
	return true
}

// Whether this imports what the root package does, from the same files of it, and has what `scan_for_sql` looks for where that has it.
@(private = "file")
imports_the_same :: proc(file: ^Source_File, ast: ^File_AST) -> bool {
	was := c.root.ast
	if len(ast.imports) != len(was.imports) || len(ast.sql.schemas) != len(was.sql.schemas) do return false
	if (len(ast.sql.queries) > 0) != (len(was.sql.queries) > 0) || (len(ast.sql.names) > 0) != (len(was.sql.names) > 0) do return false
	for schema, i in ast.sql.schemas {
		before := was.sql.schemas[i]
		if schema.engine != before.engine || (schema.name == "") != (before.name == "") do return false
	}
	for d, i in ast.imports {
		before := was.imports[i]
		if d.path != before.path || d.alias != before.alias || d.star != before.star || len(d.names) != len(before.names) do return false
		if part_index(file, d.pos.offset) != part_index(c.root.file, before.pos.offset) do return false
		for name, k in d.names do if name.name != before.names[k].name do return false
	}
	return true
}

@(private = "file")
check_prelude :: proc() {
	c = Checker{}
	pending_rules = make([dynamic]Pending_Rule) // not cleared: what held the last program's may be gone, as a test's allocator is after it
	comptime_uses = make([dynamic]Comptime_Use)
	merged_sources, sql_row_origins = nil, nil
	// What binding found is the last program's, and so may be gone.
	features_read, scenarios_read, steps_bound = false, 0, nil
	declare_prims()

	prelude_file := new(Source_File)
	prelude_file.path = "<prelude>"
	prelude_file.text = PRELUDE
	prelude_file.internal = true
	c.prelude = new_package(prelude_file, "prelude")
	c.pkg = c.prelude
	prelude := parse_file(prelude_file)
	// A prelude that can't be parsed is missing what everything else is made of, so nothing more can be checked. Errors from checking it are reported with the program's.
	if len(prelude_file.diagnostics) > 0 {
		fmt.eprint(format_diagnostics(prelude_file))
		fmt.eprintln("sloppy: the prelude this compiler was built with can't be read, so nothing else can be checked. Fix it in compiler/src, and build the compiler again.")
		os.exit(1)
	}
	parse_generated(prelude_file, tuple_marshal_source(), Pos{0, 1, 1}, 0, prelude)
	c.prelude.ast = prelude
	c.file = prelude_file
	c.in_prelude = true
	c.prims["string"].info.fields = make([]Field, 1)
	c.prims["string"].info.fields[0] = Field{"length", t_int, false, nil}
	t_decimal.info.fields = slice.clone([]Field{{"scale", t_int, false, nil}, {"sign", t_int, false, nil}})
	lambda_frames = nil
	declare_tuples()
	declare_all(prelude)
	for b in c.bound_decls do check_bound_decl(b)
	clear(&c.bound_decls)
	for d in prelude.types {
		if info := c.prelude.types[d.name]; info != nil && info.type_decl == d do take_defaults(info)
	}
	check_drops(prelude)
	check_bodies(prelude)
	check_unused_locals()
	for use in c.bound_uses do note_wire_edge(use)
	for use in c.bound_uses do check_bound_use(use)
	for use in c.key_uses do check_key(use)
	clear(&c.bound_uses)
	clear(&c.key_uses)
	// A program's names are numbered from here, however much the prelude holds, so adding to the prelude doesn't rename everything
	// in every program. Names only have to differ within a function, and no C function has both the prelude's and a program's.
	c.next_binding = 75
	c.prelude_ast = prelude
	c.in_prelude = false
}

// Reads a package and what it imports. Imports can't go in a circle, so each package is done before what needs it: a package is only ever
// checked on its own, and anything it looks at elsewhere is finished.
check_package :: proc(pkg: ^Package) {
	// As with the prelude: a library's names needn't differ from anything outside it, so adding to a library doesn't rename everything in the program using it.
	numbered_from := c.next_binding
	defer if pkg.lib != nil do c.next_binding = numbered_from
	if check_imports_of(pkg) do check_own(pkg)
}

// Everything a package imports, which its own part is declared and checked against. False if the package can't be read to the end.
@(private = "file")
check_imports_of :: proc(pkg: ^Package) -> bool {
	c.pkg, c.file = pkg, pkg.file
	// A package of the program's own has been parsed already, to see what it imports and whether it has SQL. See scan_for_sql.
	if pkg.ast == nil {
		if pkg.lib == nil do check_source_is_text(pkg.file)
		pkg.ast = parse_file(pkg.file)
	}
	ast := pkg.ast
	if (pkg.lib != nil && len(pkg.lib.with) > 0) || (is_sql_pkg(pkg) && (c.libraries_imported["otel"] || c.libraries_imported["notify"])) do keep_last_of_each(pkg.file, ast)
	// It stopped reading partway, so what comes next would only be errors about what it hasn't seen.
	if pkg.file.gave_up {
		pkg.failed = true
		append(&c.packages, pkg)
		return false
	}
	if pkg == c.root do c.user_ast = ast
	append(&c.loading, pkg)
	resolve_imports(pkg)
	pop(&c.loading)
	return true
}

// The rest of a package, once what it imports is checked.
@(private = "file")
check_own :: proc(pkg: ^Package) {
	ast := pkg.ast
	c.pkg, c.file = pkg, pkg.file
	append(&c.loading, pkg)
	mapped_spaces(pkg)
	pop(&c.loading)
	c.pkg, c.file = pkg, pkg.file
	// After its imports, which are checked by now, so a query here can use a database one of them named, against that one's schema.
	// A change is lowered before SQL, which writes one out as assignments, and before `Marshal`, which is generated for what a change becomes.
	lower_derived(pkg.file, ast)
	lower_sql(pkg.file, ast)
	lower_marshal(pkg.file, ast)
	if pkg.lib != nil do append(&c.libraries, Loaded_Library{pkg.lib})
	// `decimal`'s `Decimal` is the checker's own type, as `int` is, and only this package names it, so a program that never imports it has no
	// such name, and a type of its own called `Decimal` clashes only where `import std/decimal { Decimal }` is written. Its methods are declared here.
	if is_decimal_pkg(pkg) {
		t_decimal.info.pkg, t_decimal.info.is_pub = pkg, true
		pkg.types["Decimal"] = t_decimal.info
	}
	// What the prelude has that only this library's import names, as `collections` names `Map`, so a file that doesn't import it can have a `Map` of its own. A
	// namespace brings what's under it, as `fs` brings `fs.Info`. See `IMPORTED_NAMES`.
	if pkg.lib != nil {
		for row in IMPORTED_NAMES do if row[1] == pkg.lib.name && !slice.contains(PRIVATE_NAMES, row[0]) {
			if f, is_fn := c.prelude.fns[row[0]]; is_fn {
				f.decl.is_pub = true
				pkg.fns[row[0]] = f
				continue
			}
			for name, info in c.prelude.types do if name == row[0] || strings.has_prefix(name, row[0]) && len(name) > len(row[0]) && name[len(row[0])] == '.' {
				info.is_pub = true
				pkg.types[name] = info
			}
		}
	}
	declare_all(ast)
	for b in c.bound_decls do check_bound_decl(b)
	clear(&c.bound_decls)
	// A scenario's test calls steps, so it's written once their parameters have types, and checked with the other tests.
	if len(ast.steps) > 0 do bind_features(pkg)
	// What SQL reads from JSON is asked whether it can be, as what `json.decode` is given is.
	for ask in pkg.sql_wire_asks {
		info := pkg.types[ask.type]
		if info == nil || len(info.params) > 0 do continue
		at := new(Expr)
		at.pos, at.end = ask.pos, ask.end
		append(&c.bound_uses, Bound_Use{e = at, label = ask.label, param = "T", type = named_type(info, nil), bound = named_type(marshal_info, nil), index = -1, ways = ask.written ? WIRE_BOTH : {.Read}})
	}
	check_field_defaults(ast)
	check_drops(ast)
	refuse_taken_c_names(ast)
	check_public_signatures(ast)
	// In written order, since a map's order changes from run to run, and this can be what first works out a function's return type,
	// which numbers the program's names.
	for d in ast.types {
		if info := pkg.types[d.name]; info != nil && info.type_decl == d {
			delegate_methods(info)
		}
	}
	for d in ast.types {
		if info := pkg.types[d.name]; info != nil && info.type_decl == d do take_defaults(info)
	}
	for d in ast.types {
		if info := pkg.types[d.name]; info != nil && info.type_decl == d do check_conformance(info)
	}
	for d in ast.interfaces {
		if info := pkg.types[d.name]; info != nil && info.iface_decl == d do check_listed(info)
	}
	check_bodies(ast)
	if pkg == c.root do check_main_signature(pkg)
	settle_uses()
	// Once every default this package's types took has been checked, here or in a package before this one, and has said what it asks.
	for d in ast.types {
		if info := pkg.types[d.name]; info != nil && info.type_decl == d do check_default_asks(info)
	}
	for d in ast.interfaces {
		if info := pkg.types[d.name]; info != nil && info.iface_decl == d do check_listed_default_asks(info)
	}
	drop_yielding(pkg.file)
	// A library's errors are reported with the program's, from its own file. They're the compiler's to fix, but a panic here left a core dump for every
	// program checked while a library was being changed.
	append(&c.packages, pkg)
}

// Checks what has to wait for the bodies it came from, when every literal's type is settled: `let a = 300; let b: u8 = a` makes that
// 300 a `u8`. Run for a package, and for each instance of a template.
settle_uses :: proc() {
	if len(c.literals) > 0 do settle_checked_literals()
	for use in c.int_literals {
		at := enter_written(use.expr)
		check_int_range(use.expr, use.text, use.negative, use.type)
		leave_written(at)
	}
	for use in c.rule_uses {
		at := enter_written(use.expr)
		check_rule_use(use)
		leave_written(at)
	}
	check_unused_locals()
	for use in c.channel_uses {
		at := enter_written(use)
		check_channel_message(use)
		leave_written(at)
	}
	// Every function's wire edges first, as one can be called before its own have been seen, and every `T` that's divided.
	for use in c.bound_uses do note_wire_edge(use)
	spread_divisions()
	for use in c.bound_uses {
		at := enter_written(use.e)
		check_bound_use(use)
		leave_written(at)
	}
	for use in c.key_uses {
		at := enter_written(use)
		check_key(use)
		leave_written(at)
	}
	clear(&c.int_literals)
	clear(&c.rule_uses)
	clear(&c.channel_uses)
	clear(&c.bound_uses)
	clear(&c.key_uses)
}

// `type Conn drops conn_close`: a C function in the same `extern` block that takes one of them and returns nothing, or a number that's ignored
// on the last release, as the `int` of `fclose` and `sqlite3_close` is. And `frees sqlite3_free`, which is found the same way.
//
// `type Png drops free`, where nothing here is called `free`: C's own function of that name, as the header has it. It isn't declared, so
// nothing can call it, and as many types as it takes can name it, which one declared to take a `Png` couldn't be. Each type gets a function
// of its own to drop with, which is only C's name and what it's passed. A `checked` block is held to its taking one.
@(private = "file")
check_drops :: proc(ast: ^File_AST) {
	for d in ast.fns {
		sig := d.c_sig
		if sig == nil do continue
		if sig.frees_ok do sig.frees_fn = what_frees(sig.frees)
		for &x in sig.params do if x.frees_ok do x.frees_fn = what_frees(x.frees)
	}
	for d in ast.types {
		if d.c_struct != nil do check_extern_struct(d, c.in_prelude ? c.prelude.types[d.name] : c.pkg.types[d.name])
		if d.kind != .Foreign || d.drops.text == "" do continue
		info := c.in_prelude ? c.prelude.types[d.name] : c.pkg.types[d.name]
		if info == nil || info.type_decl != d do continue
		name := d.drops.text
		fns := c.in_prelude ? c.prelude.fns : c.pkg.fns
		f, ok := fns[name]
		help := fmt.tprintf("Declare it in an `extern` block as `fn %s(x: %s)`, as what closes one, and nothing else. It can return a number, as `fn %s(x: %s): cint`.", name, d.name, name, d.name)
		if !ok {
			info.drops = undeclared_drop(d, info)
			continue
		}
		if !f.decl.is_extern {
			error(d.drops.pos, d.drops.end, fmt.tprintf("`%s` drops with `%s`, which isn't a C function here", d.name, name), fmt.tprintf("What drops one is C's. %s", help))
			continue
		}
		takes := len(f.params) == 1 && prune(f.params[0].type).kind == .Named && prune(f.params[0].type).info == info
		takes = takes && (f.decl.c_sig == nil || len(f.decl.c_sig.params) == 1 && f.decl.c_sig.params[0].kind == .Plain)
		returns := f.decl.ret == nil || f.ret != nil && is_c_number(f.ret)
		if !takes || !returns {
			error(d.drops.pos, d.drops.end, fmt.tprintf("`%s` has to take one `%s`, and return nothing or a number, to drop it", name, d.name), fmt.tprintf("%s One that drops more than one type, as C's `free` does, is left out of the block, and each type names it.", help))
			continue
		}
		info.drops = f
	}
}

// What a type drops with where no block declares it: a function nobody wrote and nothing can name, which is C's own of that name, taking one.
@(private = "file")
undeclared_drop :: proc(d: ^Type_Decl, info: ^Named_Info) -> ^Fn_Info {
	decl := new(Fn_Decl)
	decl.name, decl.pos, decl.end = d.drops.text, d.drops.pos, d.drops.end
	decl.is_extern, decl.is_generated, decl.drops_only, decl.c_header = true, true, true, d.c_header
	f := new(Fn_Info)
	f.name, f.decl, f.pkg, f.state, f.ret = decl.name, decl, c.pkg, .Done, t_void
	f.library = c.in_prelude ? "prelude" : (c.pkg.lib != nil ? c.pkg.lib.name : "")
	f.params = make([]Param_Info, 1)
	f.params[0] = Param_Info{name = "x", type = named_type(info, nil)}
	return f
}

// What the program's start calls: `main` gets nothing or the command line, and gives back nothing or a `Result<void, E>`, whose `Err` it prints before
// exiting with 1. Anything else would be thrown away, or not be there to return.
@(private = "file")
check_main_signature :: proc(pkg: ^Package) {
	f := pkg.fns["main"]
	if f == nil || f.owner != nil || f.decl.body == nil do return
	d := f.decl
	if len(d.params) > 0 {
		error(d.params[0].pos, d.params[0].pos.offset + len(d.params[0].name), "`main` can't have type parameters, as nothing calls it with types", fmt.tprintf("Leave out `<%s>`.", d.params[0].name))
	}
	if len(f.params) > 1 || len(f.params) == 1 && !has_poison(f.params[0].type) && !types_equal(f.params[0].type, named_type(list_info, {t_string})) {
		name := len(d.args) > 0 && d.args[0].name != "" ? d.args[0].name : "args"
		at, end := d.pos, d.end
		if len(f.params) == 1 && d.args[0].type != nil do at, end = d.args[0].type.pos, d.args[0].type.end
		error(at, end, "`main` takes nothing, or the command line as `List<string>`", fmt.tprintf("Write `fn main(%s: List<string>)` for the command line, or `fn main()`.", name))
	}
	ret := prune(f.ret)
	if ret == nil || has_poison(ret) || ret.kind == .Void || ret.kind == .Never do return
	at, end := d.pos, d.end
	if d.ret != nil do at, end = d.ret.pos, d.ret.end
	if ret.kind == .Named && ret.info == result_info {
		// Not worked out is a `try` with no `return Ok(...)` after it, which has been said where it is.
		if prune(ret.args[0]).kind == .Void || prune(ret.args[0]).kind == .Var do return
		error(at, end, fmt.tprintf("`main` would throw away the `%s` in its `Ok`, as nothing reads it", type_name(ret.args[0])), "Return `Result<void>`, with `Ok()` at the end. To end with an exit code of your own, call `exit(code)`.")
		return
	}
	error(at, end, fmt.tprintf("`main` returns nothing or a `Result<void>`, not `%s`", type_name(ret)), fmt.tprintf("%s, and call `exit(code)` to end with an exit code of your own. An `Err` returned from `main` is printed, and the exit code is 1.", d.ret != nil ? "Leave out what it returns" : "Take the value out of its `return`"))
}

// What a package shows can't be made of what it hides: callers would get a type they can't name, write down or match on.
@(private = "file")
check_public_signatures :: proc(ast: ^File_AST) {
	check_type :: proc(te: ^Type_Expr, who: string, params: []Type_Param_Decl, naming_it := false) {
		if te == nil do return
		switch v in te.v {
		case Type_Name:
			name := v.parts[0]
			is_param := false
			for p in params do is_param = is_param || p.name == name
			if info, ok := c.pkg.types[name]; ok && !info.is_pub && !is_param {
				error(te.pos, te.pos.offset + len(name), fmt.tprintf("`%s` uses the private type `%s`", who, name), fmt.tprintf("Write `pub type %s`, or take `pub` off what uses it. Other packages can't name a private type.", name))
			}
			// `pub alias Thing = impl.Thing` is how a package that's exported gives a name to what's in one that isn't.
			if c.pkg.exported && !naming_it && !is_param {
				if hidden := unexported_package_of(v, te.pos); hidden != nil {
					last := v.parts[len(v.parts) - 1]
					written := strings.join(v.parts, ".", context.temp_allocator)
					error(te.pos, te.pos.offset + len(written), fmt.tprintf("`%s` uses `%s`, from `%s`, which this project doesn't export", who, written, hidden.path), fmt.tprintf("Add `%s` to `exports`, or name it here with `pub alias %s = %s`. Other projects can't name a type from a package that isn't exported.", path_in_project(hidden), last, written))
				}
			}
			for arg in v.args do check_type(arg, who, params, naming_it)
		case Type_Optional:
			check_type(v.inner, who, params, naming_it)
		case Type_Union:
			for member in v.members do check_type(member, who, params, naming_it)
		case Type_Fn:
			for param in v.params do check_type(param, who, params, naming_it)
			check_type(v.ret, who, params, naming_it)
		}
	}
	check_fn :: proc(d: ^Fn_Decl, who: string, outer: []Type_Param_Decl) {
		params := make([dynamic]Type_Param_Decl, context.temp_allocator)
		append(&params, ..outer)
		append(&params, ..d.params)
		for param in d.params {
			check_type(param.default, who, params[:])
			for b in param.bounds do check_type(b, who, params[:])
		}
		for arg in d.args do check_type(arg.type, who, params[:])
		check_type(d.ret, who, params[:])
	}
	for d in ast.fns {
		if !d.is_pub || d.is_generated do continue
		outer: []Type_Param_Decl
		who := fmt.tprintf("pub fn %s", d.name)
		if d.owner != "" {
			who = fmt.tprintf("pub fn %s.%s", d.owner, d.name)
			// Nothing outside can get at a private type's methods, whatever they say.
			owner, ok := c.pkg.types[d.owner]
			if ok && !owner.is_pub do continue
			if ok && owner.type_decl != nil do outer = owner.type_decl.params
		}
		check_fn(d, who, outer)
	}
	for d in ast.types {
		if !d.is_pub || d.is_generated do continue
		who := fmt.tprintf("pub %s %s", d.kind == .Alias ? "alias" : "type", d.name)
		for param in d.params {
			check_type(param.default, who, d.params)
			for b in param.bounds do check_type(b, who, d.params)
		}
		// What an opaque type of one value holds is its package's own to read, as an opaque record's fields are, unless it's `pub`.
		if !(d.kind == .Distinct && d.is_opaque && !d.held_pub) do check_type(d.target, who, d.params, d.kind == .Alias)
		for f in d.fields {
			// What an opaque type keeps to itself can be private too.
			if f.is_pub || !d.is_opaque do check_type(f.type, who, d.params)
		}
		for variant in d.variants {
			for f in variant.fields do check_type(f.type, who, d.params)
			for payload in variant.payload do check_type(payload, who, d.params)
		}
	}
	for d in ast.interfaces {
		if !d.is_pub do continue
		for param in d.params do check_type(param.default, fmt.tprintf("pub interface %s", d.name), d.params)
		for method in d.methods do check_fn(method, fmt.tprintf("pub interface %s", d.name), d.params)
	}
	for d in ast.consts {
		if d.is_pub do check_type(d.type, fmt.tprintf("pub let %s", d.name), nil)
	}
}

// The name of a private type of this package that's part of `t`, or "". Written types get this from their names, in `check_public_signatures`.
@(private = "file")
private_type_in :: proc(t: ^Type) -> string {
	p := prune(t)
	#partial switch p.kind {
	case .Named, .Variant:
		if p.info.pkg == c.pkg && !p.info.is_pub do return p.info.name
		for arg in p.args {
			if name := private_type_in(arg); name != "" do return name
		}
	}
	return ""
}

// Every string is valid UTF-8, including one written in a program.
check_source_is_text :: proc(file: ^Source_File) {
	if utf8.valid_string(file.text) do return
	pos := Pos{0, 1, 1}
	for pos.offset < len(file.text) {
		r, size := utf8.decode_rune_in_string(file.text[pos.offset:])
		if r == utf8.RUNE_ERROR && size == 1 do break
		pos.offset += size
		if r == '\n' {
			pos.line += 1
			pos.col = 1
		} else {
			pos.col += 1
		}
	}
	for d in file.diagnostics do if d.pos.offset == pos.offset && d.message == NOT_UTF8 do return
	report(file, pos, pos.offset + 1, NOT_UTF8, NOT_UTF8_HELP)
}

NOT_UTF8 :: "this file isn't valid UTF-8 here"
NOT_UTF8_HELP :: "Save the file as UTF-8. Sloppy source is UTF-8 text, and so is every string in it."

// Whether a mistake in how the code is written was found between these offsets. What checking can't work out there most likely follows
// from it, and isn't said too.
@(private = "file")
written_wrong :: proc(from, to: int) -> bool {
	for d in c.file.diagnostics do if d.syntax && d.pos.offset >= from && d.pos.offset <= to do return true
	return false
}

error :: proc(pos: Pos, end: int, message: string, help: string = "") -> ^Diagnostic {
	// A type with a mistake in it, as `List<<error>>`, comes of an error said already, and saying more about it only repeats that one in words nobody wrote.
	if strings.contains(message, "<error>") && program_has_errors(c.file) do return nil
	d := report(c.file, pos, end, message, help)
	// A position in code made from a query is in a text nobody sees, so it's shown at the query, which is what someone wrote. It keeps its
	// own until then, as what's checked again or tried out is forgotten by where it is. See `shown`.
	if d != nil && c.generated != nil && c.generated_at != nil do d.moved_to = c.generated_at^
	// A library's code says where the program reached it, which is the program's to look at, as the library's line alone doesn't say why.
	if d != nil && c.reached.file != nil && c.reached.file != c.file do relate(d, c.reached.pos, c.reached.end, "reached from this call", c.reached.file)
	return d
}

// What a library's code left for later is checked in the file it's written in, pointing at the call that reached it, as it would have been when
// that code was checked: between this and `leave_written`. What the program's own code left is where it is already.
@(private = "file")
enter_written :: proc(e: rawptr) -> Reached_File {
	saved := Reached_File{c.file, c.reached}
	if e == nil do return saved
	if at := c.reached_by[e]; at > 0 do c.file, c.reached = c.reached_files[at - 1].file, c.reached_files[at - 1].reached
	return saved
}

@(private = "file")
leave_written :: proc(saved: Reached_File) {
	c.file, c.reached = saved.file, saved.reached
}

// Whether an error has been said about something between these offsets already, in what's being checked now. A mistake there is what
// to fix first, and what comes of it would only say the same again.
errors_within :: proc(pos: Pos, end: int) -> bool {
	if c.generated != nil do return false
	for d, i in c.file.diagnostics {
		if i >= said_elsewhere[0] && i < said_elsewhere[1] do continue
		if d.lint == "" && d.yields_to[1] == 0 && d.pos.offset >= pos.offset && d.pos.offset < max(end, pos.offset + 1) do return true
	}
	return false
}

// Set while checking what's passed to a call that has already been said to be wrong, as one to something that isn't there: a closure in
// it can't know its parameters' types, and saying so is no help.
params_unknown := false

// Checks what's passed to a call that has already been said to be wrong, for what's wrong inside it.
check_args_alone :: proc(v: Call) {
	saved := params_unknown
	params_unknown = true
	defer params_unknown = saved
	for arg in v.args do check_expr(arg.value, nil)
}

// The diagnostics `errors_within` leaves out, by index: what an earlier pass of an `inline for` said of the same words, which isn't about
// this pass.
said_elsewhere: [2]int

// Whether a type has the type of a mistake in it, as `fn(<error>): <error>` does, which an error has been said about already.
has_poison :: proc(t: ^Type, depth := 0) -> bool {
	if t == nil || depth > 8 do return false
	t := prune(t)
	#partial switch t.kind {
	case .Poison:
		return true
	case .Fn:
		for p in t.params do if has_poison(p, depth + 1) do return true
		return has_poison(t.ret, depth + 1)
	case .Named, .Variant:
		for a in t.args do if has_poison(a, depth + 1) do return true
	case .Set:
		for m in type_members(t) do if has_poison(m, depth + 1) do return true
	}
	return false
}

// The text that what's being checked has its positions in: the file's, or, in a body made from a query, that code's own.
checked_text :: proc() -> string {
	return c.generated != nil ? c.generated.text : c.file.text
}

@(private = "file")
declare_prims :: proc() {
	add :: proc(name: string, p: Prim) -> ^Type {
		info := new(Named_Info)
		info.name, info.kind = name, .Prim
		t := new(Type)
		t.kind, t.prim, t.info = .Prim, p, info
		info.self_type = t
		c.prims[name] = t
		return t
	}
	t_int = add("int", .Int)
	add("i8", .I8)
	add("i16", .I16)
	add("i32", .I32)
	add("i64", .I64)
	add("u8", .U8)
	add("u16", .U16)
	add("u32", .U32)
	add("u64", .U64)
	t_float = add("float", .Float)
	add("f32", .F32)
	t_bool = add("bool", .Bool)
	t_string = add("string", .String)
	t_char = add("Char", .Char)
	// Not a name anywhere until `import std/decimal` gives it one: see `check_package`.
	t_decimal = add("Decimal", .Decimal)
	delete_key(&c.prims, "Decimal")
}

// `(a, b)` is a record with fields called `0` and `1`, so everything records can do just works, and its pattern is a record pattern.
// They're made here because no Sloppy name can be a number. Their own names can't be written either, so a program can't collide with them.
@(private = "file")
declare_tuples :: proc() {
	for size in 2 ..= MAX_TUPLE {
		info := new(Named_Info)
		info.name, info.kind, info.is_prelude, info.is_tuple = tuple_name(size), .Record, true, true
		info.params = make([]^Type, size)
		info.fields = make([]Field, size)
		for i in 0 ..< size {
			param := new(Type)
			param.kind, param.name = .Param, fmt.aprintf("T%d", i)
			info.params[i] = param
			info.fields[i] = Field{fmt.aprintf("%d", i), param, false, nil}
		}
		info.pkg = c.pkg
		c.pkg.types[info.name] = info
	}
}

named_type :: proc(info: ^Named_Info, args: []^Type) -> ^Type {
	if is_test_type(info) do note_test_use()
	// A built-in type that a package names, as `decimal.Decimal`, is that type.
	if info.kind == .Prim && info.self_type != nil do return info.self_type
	t := new(Type)
	t.kind, t.info, t.args = .Named, info, args
	return t
}

variant_type :: proc(info: ^Named_Info, args: []^Type, index: int) -> ^Type {
	if is_test_type(info) do note_test_use()
	t := new(Type)
	t.kind, t.info, t.args, t.variant = .Variant, info, args, index
	return t
}

fresh_var :: proc(literal: Literal_Kind = .None) -> ^Type {
	t := new(Type)
	t.kind, t.literal = .Var, literal
	c.next_var += 1
	t.id = c.next_var
	return t
}

fresh_vars :: proc(count: int) -> []^Type {
	out := make([]^Type, count)
	for i in 0 ..< count do out[i] = fresh_var()
	return out
}

@(private = "file")
make_params :: proc(decls: []Type_Param_Decl) -> []^Type {
	out := make([]^Type, len(decls))
	for d, i in decls {
		t := new(Type)
		t.kind, t.name = .Param, d.name
		out[i] = t
	}
	return out
}

option_of :: proc(inner: ^Type) -> ^Type {
	args := make([]^Type, 1)
	args[0] = inner
	return named_type(option_info, args)
}

@(private = "file")
result_of :: proc(ok, err: ^Type) -> ^Type {
	args := make([]^Type, 2)
	args[0], args[1] = ok, err
	return named_type(result_info, args)
}


@(private = "file")
declare_all :: proc(ast: ^File_AST) {
	before := enter_phase(.Declare)
	defer enter_phase(before)
	names := &c.declared_names
	clear(names)
	if len(ast.types) + len(ast.fns) > 0 do reserve(names, len(ast.types) + len(ast.fns))
	if len(ast.types) > 0 do reserve(&c.pkg.types, len(ast.types))
	claim :: proc(names: ^map[string]Claimed_Name, name: string, pos: Pos, end: int) {
		if name == "_" do return // which parsing refused
		first, taken := names[name]
		if !taken {
			names[name] = {pos, end}
			return
		}
		if path_at(c.file, first.pos.offset) == path_at(c.file, pos.offset) {
			relate(error(pos, end, fmt.tprintf("`%s` is already declared in this file", name)), first.pos, first.end, "first declared here")
		} else {
			name_clash(name, first.pos, first.end, pos, end)
		}
	}

	// First the names, so types can refer to each other in any order.
	for d in ast.types {
		// A second declaration is reported and otherwise ignored, so uses of the first don't get confusing errors too.
		if d.name in names {
			claim(names, d.name, d.pos, d.end)
			continue
		}
		claim(names, d.name, d.pos, d.end)
		if dot := strings.index_byte(d.name, '.'); dot >= 0 && !c.in_prelude {
			error(d.pos, d.end, fmt.tprintf("a type's name is one word, so it can't be `%s`", d.name), fmt.tprintf("Call it `%s`, and put it in a package: `%s` in a package `%s` is `%s` where it's imported.", d.name[dot + 1:], d.name[dot + 1:], d.name[:dot], d.name))
			continue
		}
		if _, is_prim := c.prims[d.name]; is_prim {
			error(d.pos, d.end, fmt.tprintf("`%s` is a built-in type, so that name is taken", d.name))
			continue
		}
		if !d.is_generated do taken_by_import(d.name, d.pos, d.end)
		// A package can say the prelude's type is its own too, as `std/time` does with `pub alias Duration = Duration`, but not make another of that name.
		if info, taken := c.prelude.types[d.name]; taken && !needs_import(info) && !c.in_prelude && prelude_alias(d) == nil {
			error(d.pos, d.end, fmt.tprintf("`%s` is part of the prelude, so that name is taken", d.name))
			continue
		}
		if c.sql_pkg != nil && !is_sql_pkg(c.pkg) && package_has_sql() && (d.name in c.sql_pkg.types || engine_pkg() != nil && d.name in engine_pkg().types) {
			error(d.pos, d.end, fmt.tprintf("`%s` comes with SQL, so that name is taken in a package with queries or a `schema`", d.name))
			continue
		}
		info := new(Named_Info)
		info.pkg, info.is_pub = c.pkg, d.is_pub
		info.name, info.pos, info.end, info.type_decl = d.name, d.pos, d.end, d
		info.is_mutable, info.is_opaque, info.is_prelude = d.is_mutable, d.is_opaque, c.in_prelude
		info.params = make_params(d.params)
		switch d.kind {
		case .Record: info.kind = .Record
		case .Union: info.kind = .Union
		case .Distinct: info.kind = .Distinct
		case .Alias: info.kind = .Distinct // replaced below
		case .Foreign: info.kind = .Foreign
		}
		c.pkg.types[d.name] = info
	}
	for d in ast.interfaces {
		if d.name in names {
			claim(names, d.name, d.pos, d.end)
			continue
		}
		claim(names, d.name, d.pos, d.end)
		taken_by_import(d.name, d.pos, d.end)
		info := new(Named_Info)
		info.pkg, info.is_pub = c.pkg, d.is_pub
		info.name, info.pos, info.end, info.iface_decl = d.name, d.pos, d.end, d
		info.kind, info.is_mutable, info.is_prelude = .Interface, d.is_mutable, c.in_prelude
		info.params = make_params(d.params)
		c.pkg.types[d.name] = info
	}

	// Signatures use these as soon as they mention `T?`, so they have to be known before anything resolves.
	if c.in_prelude {
		option_info = c.pkg.types["Option"]
		result_info = c.pkg.types["Result"]
		error_info = c.pkg.types["Error"]
		refusal_info = c.pkg.types["Refusal"]
		list_info = c.pkg.types["List"]
		range_info = c.pkg.types["Range"]
		chars_info = c.pkg.types["Chars"]
		graphemes_info = c.pkg.types["Graphemes"]
		bytes_info = c.pkg.types["Bytes"]
		template_info = c.pkg.types["StringTemplate"]
		html_template_info = c.pkg.types["HtmlTemplate"]
		html_info = c.pkg.types["Html"]
		rendered_info = c.pkg.types["RenderedTemplate"]
		redacted_info = c.pkg.types["Redacted"]
		ord_info = c.pkg.types["Ord"]
		arithmetic_info = c.pkg.types["Arithmetic"]
		marshal_info = c.pkg.types["Marshal"]
		shown_info = c.pkg.types["Shown"]
	}

	// What a type's parameters are bound by, now that every interface has a name. A `T` of a `Marshal` type is taken to be `Marshal`, and
	// what it turns out to be is checked where it goes on the wire.
	for d in ast.types {
		info := c.pkg.types[d.name]
		if info == nil || info.type_decl != d do continue
		for p, i in d.params {
			if len(p.bounds) == 0 do continue
			if d.kind == .Alias {
				error(p.bounds[0].pos, slice.last(p.bounds).end, "an alias's type parameters can't have a bound", "Leave the bound out. The aliased type already says what its parameters need.")
				continue
			}
			resolve_bounds(p, info.params[i], info.params)
		}
		// After the written bounds, which are all that's asked where a value is made.
		if says := says_marshal(d); says != nil {
			for p in info.params {
				if !is_marshal(p) do type_extra_mut(p).constraints = slice.concatenate([][]^Type{type_constraints(p), {marker(marshal_info)}})
			}
		}
	}
	// An interface's are asked where a value is taken as one, in `implements`, as that's where one is made.
	for d in ast.interfaces {
		info := c.pkg.types[d.name]
		if info == nil || info.iface_decl != d do continue
		for p, i in d.params {
			if len(p.bounds) > 0 && i < len(info.params) do resolve_bounds(p, info.params[i], info.params)
		}
	}

	// Then what's in them.
	for d in ast.types {
		info := c.pkg.types[d.name]
		if info == nil || info.type_decl != d do continue
		if d.unmarked do report_unmarked_union(d)
		resolve_type_decl(info, d)
	}
	// And whether one is without end, which can be by way of another.
	for d in ast.types {
		info := c.pkg.types[d.name]
		if info != nil && info.type_decl == d do refuse_growing_type(info, d)
	}
	for d in ast.interfaces {
		info := c.pkg.types[d.name]
		if info == nil || info.iface_decl != d do continue
		for m in d.methods {
			f := declare_fn(m, info, info.params)
			for a in m.args {
				if a.default != nil do error(a.pos, a.end, fmt.tprintf("a parameter of the interface method `%s` can't have a default, as the caller doesn't know which type's method runs", m.name), "Take an optional instead, and let each type decide what `None` means.")
			}
			if first, taken := info.methods[m.name]; taken {
				relate_first(error(m.pos, m.end, fmt.tprintf("`%s` already has a method called `%s`", info.name, m.name)), first.decl)
			} else if m.default != nil {
				declare_default(info, f)
			}
			info.methods[m.name] = f
		}
		if len(d.asks) > 0 do declare_wire_of(info, d)
		if len(d.listed) > 0 do info.listed = resolve_listed(info, d)
	}

	// Then functions, whose signatures can mention any type. Interface methods are ready, so conforming types can take types from them.
	if len(ast.fns) > 0 do reserve(&c.pkg.fns, len(ast.fns))
	for d in ast.fns {
		if d.default_of != nil do continue // an interface's default, declared with the interface's methods
		// A method's name comes after its type's: `fn Age.$rule()`.
		if d.owner == "" {
			// A second declaration is reported and otherwise ignored, as a type's is.
			if d.name in names {
				claim(names, d.name, d.pos, d.end)
				continue
			}
			if info, is_type := c.prelude.types[d.name]; is_type && !needs_import(info) || d.name in c.prims {
				error(d.pos, d.end, fmt.tprintf("`%s` is already a type", d.name))
			}
			claim(names, d.name, d.pos, d.end)
			if !d.is_generated do taken_by_import(d.name, d.pos, d.end)
			if _, taken := c.prelude.fns[d.name]; taken && !c.in_prelude && prelude_library(d.name) == "" {
				error(d.pos, d.end, fmt.tprintf("`%s` is part of the prelude, so that name is taken", d.name))
				continue
			}
			if _, taken := c.pkg.fns[d.name]; taken && !c.in_prelude do continue // `claim` has said so
			c.pkg.fns[d.name] = declare_fn(d, nil, nil)
			continue
		}
		// What's generated on a type that isn't this package's: its engine's `Db`, or another package's database.
		if c.sql_pkg != nil && d.is_generated && (d.owner == "Db" && engine_pkg() != nil || d.owner in c.pkg.foreign_owners) {
			owner := d.owner == "Db" ? engine_pkg().types["Db"] : c.pkg.foreign_owners[d.owner]
			if owner not_in c.pkg.db_methods do c.pkg.db_methods[owner] = make(map[string]^Fn_Info)
			methods := &c.pkg.db_methods[owner]
			methods[d.name] = declare_fn(d, owner, nil)
			continue
		}
		info := lookup_owner(d)
		if info == nil do continue
		if first, taken := info.methods[d.name]; taken {
			relate_first(error(d.pos, d.end, fmt.tprintf("`%s` already has a method called `%s`", info.name, d.name), "Give it another name. Sloppy has no overloading by parameter type."), first.decl)
			continue
		}
		if held := info.type_decl; held != nil && held.kind == .Distinct && held.target != nil && is_held_name(held, d.name) && !d.is_generated {
			said := held.held_name != "" ? fmt.tprintf("`%s` already calls what it holds `%s`", info.name, d.name) : fmt.tprintf("`%s` reads what it holds with `.value`", info.name)
			error(d.pos, d.end, said, fmt.tprintf("Give the method another name, as `.%s` reads what it holds.", d.name))
			continue
		}
		info.methods[d.name] = declare_fn(d, info, info.params)
		if d.name == "check" do declare_literal_checker(info, info.methods[d.name])
	}

	for d in ast.types {
		info := c.pkg.types[d.name]
		if info == nil || info.type_decl != d do continue
		conforms := make([dynamic]^Type)
		said_marshal: ^Type_Expr
		for target, i in d.conforms {
			resolving_bound = true
			t := prune(resolve_type(target, info.params))
			resolving_bound = false
			if t.kind == .Poison do continue
			if t.kind != .Named || t.info.kind != .Interface {
				error(target.pos, target.end, fmt.tprintf("`%s` isn't an interface, so `%s` can't conform to it", type_name(t), d.name))
				continue
			}
			// A type has one form on the wire. Everything already goes by the first, so keeping it changes nothing.
			if t.info == marshal_info {
				if said_marshal != nil {
					first := checked_text()[said_marshal.pos.offset:said_marshal.end]
					fixed(error(target.pos, target.end, fmt.tprintf("`%s` conforms to `%s` and `%s`, but a type has one encoded form", d.name, first, checked_text()[target.pos.offset:target.end]), fmt.tprintf("Keep `%s` and take out the other.", first)), d.conforms[i - 1].end, target.end, "")
					continue
				}
				said_marshal = target
			}
			append(&conforms, t)
		}
		info.conforms = conforms[:]
	}

	// A second declaration is reported and otherwise ignored, so every use means the first.
	waiting := make([dynamic]^Const_Decl, 0, len(ast.consts))
	for d in ast.consts {
		if d.owner == "" && d.name in names {
			claim(names, d.name, d.pos, d.end)
			continue
		}
		if d.owner == "" {
			claim(names, d.name, d.pos, d.end)
			taken_by_import(d.name, d.pos, d.end)
		}
		append(&waiting, d)
	}
	// A constant can use one declared after it, or in a later file. Whatever never becomes ready is worked out at start, and checked with the
	// functions once everything has been declared.
	for progress := true; progress; {
		progress = false
		still := 0
		for d in waiting {
			if is_constant(d.value) {
				check_const(d)
				progress = true
			} else {
				waiting[still] = d
				still += 1
			}
		}
		resize(&waiting, still)
	}
	for d in waiting {
		binding := new(Binding)
		binding.name, binding.pos, binding.end = d.name, d.pos, d.end
		if d.type != nil do binding.type = resolve_type(d.type, nil)
		binding.at_start = d
		declare_const(d, binding)
		append(&c.starting, binding)
	}
}

// Two declarations of one name in a package's files, as offsets of the names in its `file`. The second is ignored, and `sloppy rename` on it renames it
// along with its uses in its own file.
Name_Clash :: struct {
	file:          ^Source_File,
	name:          string,
	first, second: int,
}

// `import p1 { helper }` and a `helper` of the package's own: listing a name asks for it, so one of the two would be hidden. A `.*` import
// asked for no name in particular, so there the package's own wins.
@(private = "file")
taken_by_import :: proc(name: string, pos: Pos, end: int) {
	from, at, listed := listed_in_import(name)
	if !listed do return
	in_file := path_at(c.file, at.pos.offset) == path_at(c.file, pos.offset) ? "this file" : fmt.tprintf("`%s`", filepath.base(path_at(c.file, at.pos.offset)))
	d := error(pos, end, fmt.tprintf("`%s` is imported from `%s` in %s, so that name is taken", name, from.path, in_file), fmt.tprintf("Rename this one, or leave `%s` out of the import and write `%s.%s`.", name, from.name, name))
	relate(d, at.pos, at.end, "imported here")
}

// A name declared in two of a package's files. The second is ignored, so every use means the first; the fix renames the second along with its uses in its own file.
// Which files write the name is read from their text, since by now the checker has made every use mean the first.
@(private = "file")
name_clash :: proc(name: string, first: Pos, first_end: int, second: Pos, end: int) {
	text := checked_text()
	first_at, second_at := first.offset, second.offset
	if at, found := find_word(text, first.offset, len(text), name); found do first_at = at
	if at, found := find_word(text, second.offset, len(text), name); found do second_at = at
	here, there := path_at(c.file, second_at), path_at(c.file, first_at)
	others := make([dynamic]string, context.temp_allocator)
	for part in c.file.parts {
		if part.path != here && part.path != there && name in written_words(text[part.start:part.end]) do append(&others, filepath.base(part.path))
	}
	proposed := name_from_file(here, name)
	line, column := line_and_column(c.file, second_at)
	help := fmt.tprintf("Only %s writes this one, so renaming it changes nothing else: `sloppy rename %s:%d:%d %s`.", filepath.base(here), here, line, column, proposed)
	if len(others) > 0 {
		listed := others[0]
		if len(others) > 4 {
			listed = fmt.tprintf("%s and %d other files", strings.join(others[:3], ", ", context.temp_allocator), len(others) - 3)
		} else if len(others) > 1 {
			listed = fmt.tprintf("%s and %s", strings.join(others[:len(others) - 1], ", ", context.temp_allocator), others[len(others) - 1])
		}
		one := len(others) == 1
		help = fmt.tprintf("%s %s also %s `%s`, and %s %s's.", help, listed, one ? "writes" : "write", name, one ? "means" : "mean", filepath.base(there))
	}
	d := error(second, end, fmt.tprintf("`%s` is declared here and in %s", name, filepath.base(there)), help)
	relate(d, first, first_end, "first declared here, and what every use means")
	if d != nil do d.rename = Fix{second_at, second_at + len(name), proposed, true}
	append(&c.name_clashes, Name_Clash{c.file, name, first_at, second_at})
}

// The words in a file's code, including inside a string's `${}`, but not in comments or the rest of strings. Each file is read once, however many
// names it shares with others: a package of hundreds of files, each with its own `main`, read each file once for each, and kept every token, which
// ran out of memory.
@(private = "file")
written_words :: proc(text: string) -> map[string]bool {
	if words, ok := c.words_written[text]; ok do return words
	words := make(map[string]bool)
	add :: proc(words: ^map[string]bool, text: string, kept: runtime.Allocator) {
		context.allocator = context.temp_allocator
		for t in tokenize(new(Source_File), text) {
			#partial switch t.kind {
			case .Ident:
				if t.text not_in words do words[strings.clone(t.text, kept)] = true
			case .String, .Sql_Block, .Literal_Block:
				for i := 0; i + 1 < len(t.text); i += 1 {
					if t.kind != .Literal_Block && t.text[i] == '\\' {
						i += 1
					} else if t.text[i] == '$' && t.text[i + 1] == '{' {
						end, _ := skip_interpolation(t.text, i)
						add(words, t.text[i + 2:max(end - 1, i + 2)], kept)
						i = max(end, i + 2) - 1
					}
				}
			}
		}
	}
	{
		// The tokens are only for reading, so they go when this does.
		kept := context.allocator
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		add(&words, text, kept)
	}
	c.words_written[text] = words
	return words
}

// A new name for the second of two declarations, with its file's name in front: `ToolbarSlot` in toolbar.slop, `toolbarShortName` and `TOOLBAR_PITCH`.
@(private = "file")
name_from_file :: proc(path, name: string) -> string {
	stem := strings.trim_left(filepath.stem(filepath.base(path)), "0123456789_-.")
	shout := len(name) > 1 && strings.to_upper(name, context.temp_allocator) == name && strings.to_lower(name, context.temp_allocator) != name
	capital := len(name) > 0 && name[0] >= 'A' && name[0] <= 'Z'
	b := strings.builder_make(context.temp_allocator)
	words := 0
	start := -1
	for i in 0 ..= len(stem) {
		alnum := i < len(stem) && (stem[i] >= '0' && stem[i] <= '9' || stem[i] >= 'a' && stem[i] <= 'z' || stem[i] >= 'A' && stem[i] <= 'Z')
		if alnum && start < 0 do start = i
		if alnum || start < 0 do continue
		word := stem[start:i]
		start = -1
		if shout {
			if words > 0 do strings.write_byte(&b, '_')
			strings.write_string(&b, strings.to_upper(word, context.temp_allocator))
		} else {
			first := words > 0 || capital ? strings.to_upper(word[:1], context.temp_allocator) : strings.to_lower(word[:1], context.temp_allocator)
			strings.write_string(&b, first)
			strings.write_string(&b, word[1:])
		}
		words += 1
	}
	if words == 0 do strings.write_string(&b, shout ? "OTHER" : capital ? "Other" : "other")
	if shout do return fmt.aprintf("%s_%s", strings.to_string(b), name)
	if capital do return fmt.aprintf("%s%s", strings.to_string(b), name)
	return fmt.aprintf("%s%s%s", strings.to_string(b), strings.to_upper(name[:1], context.temp_allocator), name[1:])
}

// Points at where a redeclared method was first, unless that's in code nobody wrote.
@(private = "file")
relate_first :: proc(d: ^Diagnostic, first: ^Fn_Decl) {
	if first == nil || rawptr(first) in merged_sources do return
	relate(d, first.pos, first.end, "first declared here")
}

@(private = "file")
is_alias :: proc(info: ^Named_Info) -> bool {
	return info.type_decl != nil && info.type_decl.kind == .Alias
}

// A method or a constant declared on an alias. It would be on neither the alias nor its type, so it's declared on the type, by its own name.
@(private = "file")
alias_owns :: proc(info: ^Named_Info, pos: Pos, end: int, kind, name: string) {
	target := resolve_named_quietly(info)
	if prune(target).kind == .Poison do return
	owner := through_alias(info)
	if owner == info {
		error(pos, end, fmt.tprintf("`%s` is another name for `%s`, which can't have a %s of its own", info.name, type_name(target), kind == "fn" ? "method" : "constant"))
		return
	}
	error(pos, end, fmt.tprintf("`%s` is another name for `%s`, so what's declared on it goes on `%s`", info.name, type_name(target), owner.name), fmt.tprintf("Write `%s %s.%s`.", kind, owner.name, name))
}

lookup_owner :: proc(d: ^Fn_Decl) -> ^Named_Info {
	// A standard library's own type comes first, if the prelude has one of the same name.
	if info, ok := c.pkg.types[d.owner]; ok {
		if info.kind == .Interface {
			error(d.pos, d.end, fmt.tprintf("`%s` is an interface, so its methods are declared inside it", d.owner))
			return nil
		}
		if is_alias(info) && !d.is_generated {
			alias_owns(info, d.pos, d.pos.offset + len(d.owner), "fn", d.name)
			return nil
		}
		return info
	}
	// `json.Value` is the prelude's, as the tree is, and `lib/json.slop` has its methods.
	if info, ok := c.prelude.types[d.owner]; ok && !c.in_prelude && c.pkg != nil && c.pkg.lib != nil && prelude_qualifier(info) == c.pkg.lib.name do return info
	// One only an import names, as `json.Value`, is a library's to a file that imports it; to one that doesn't, it's no type at all, below.
	if info, ok := c.prelude.types[d.owner]; ok && !c.in_prelude && (!needs_import(info) || imports_library(d.pos.offset, prelude_library(info.name))) {
		error(d.pos, d.end, fmt.tprintf("can't add methods to `%s` here, because it belongs to %s", d.owner, needs_import(info) ? fmt.tprintf("`%s`", prelude_library(info.name)) : "the prelude"))
		return nil
	}
	if t, ok := c.prims[d.owner]; ok {
		if !c.in_prelude {
			error(d.pos, d.end, fmt.tprintf("can't add methods to `%s`, because it's built in", d.owner))
			return nil
		}
		return t.info
	}
	if info, ok := type_in_scope(d.owner, d.pos, d.end, true); ok {
		error(d.pos, d.pos.offset + len(d.owner), fmt.tprintf("can't add methods to `%s` here, because it belongs to %s", d.owner, is_sql_pkg(info.pkg) ? "what `db.sql` comes with" : fmt.tprintf("`%s`", info.pkg.path)), "Declare it in the type's own package.")
		return nil
	}
	if pkg := qualifier_in_scope(d.owner, d.pos, d.end, true); pkg != nil {
		error(d.pos, d.pos.offset + len(d.owner), fmt.tprintf("can't add methods to `%s` here, because it's a package", d.owner), "Declare the function in the package itself.")
		return nil
	}
	help := ""
	names := make([dynamic]string, context.temp_allocator)
	names_in_scope(&names, .Type, d.pos.offset)
	if close := closest_name(d.owner, names[:]); close != "" do help = fmt.tprintf("Did you mean `%s`?", close)
	error(d.pos, d.pos.offset + len(d.owner), fmt.tprintf("there's no type called `%s`", d.owner), help)
	return nil
}

@(private = "file")
resolve_fields :: proc(decls: []Field_Decl, params: []^Type) -> []Field {
	fields := make([]Field, len(decls))
	seen := make(map[string]int, context.temp_allocator)
	for d, i in decls {
		if first, again := seen[d.name]; again {
			relate(error(d.pos, d.end, fmt.tprintf("the field `%s` is declared twice", d.name)), decls[first].pos, decls[first].end, "first declared here")
		} else {
			seen[d.name] = i
		}
		fields[i] = Field{name = d.name, type = resolve_type(d.type, params), is_var = d.is_var, default = d.default}
	}
	return fields
}

// `type Color = Red | Green`, a union whose first variant has no `|`. Unless its names are types, as in `type Failure = Dns | TimedOut`,
// which would be another name for what's one of them.
@(private = "file")
report_unmarked_union :: proc(d: ^Type_Decl) {
	first, last := d.variants[0], d.variants[len(d.variants) - 1]
	text := checked_text()
	bare, a_type := true, false
	for v in d.variants {
		if v.fields != nil || v.payload != nil do bare = false
		_, found := type_in_scope(v.name, v.pos, v.end, quiet = true)
		_, prim := c.prims[v.name]
		a_type = a_type || found || prim
	}
	if bare && a_type {
		target := text[first.pos.offset:last.end]
		error(d.pos, last.end, fmt.tprintf("`type %s = ...` is for a record, `{{ ... }}`, or a union, `| A | B`", d.name), fmt.tprintf("Write `type %s(%s)` for a type of its own, or `alias %s = %s` for another name for `%s`.", d.name, target, d.name, target, target))
		return
	}
	help := fmt.tprintf("Write `| %s`, as the others are.", first.name)
	line_end := strings.index_byte(text[first.pos.offset:], '\n')
	rest := text[first.pos.offset:] if line_end < 0 else text[first.pos.offset:][:line_end]
	if comment := strings.index(rest, "//"); comment >= 0 do rest = rest[:comment]
	if last.pos.line == first.pos.line do help = fmt.tprintf("Write `type %s = | %s`.", d.name, strings.trim_space(rest))
	fixed(error(first.pos, first.end, "a union's variants each start with `|`", help), first.pos.offset, first.pos.offset, "| ")
}

// `type Nest<T> = | Flat(T) | Deeper(Nest<List<T>>)`: a type is made once for each type it's given, and this asks for a bigger one each time.
@(private = "file")
refuse_growing_type :: proc(info: ^Named_Info, d: ^Type_Decl) {
	if len(info.params) == 0 do return
	grows: ^Type
	for t in declared_types(info) do if grows == nil do grows = holds_itself_bigger(info, t)
	if grows == nil do return
	own := make([dynamic]string, context.temp_allocator)
	for p in info.params do append(&own, p.name)
	as_it_is := fmt.tprintf("%s<%s>", info.name, strings.join(own[:], ", ", context.temp_allocator))
	error(d.pos, d.pos.offset + len(d.name), fmt.tprintf("`%s` holds a `%s`, which holds a bigger one, without end", as_it_is, type_name(grows)), fmt.tprintf("Have it hold itself as it is, `%s`, and keep what grows in a list. A generic type is compiled once for each type it's given, so this would need one for every depth.", as_it_is))
}

// The types written in a type's declaration: its fields', its variants', or the one it's a type of its own for.
@(private = "file")
declared_types :: proc(info: ^Named_Info) -> []^Type {
	out := make([dynamic]^Type, context.temp_allocator)
	for f in info.fields do append(&out, f.type)
	for v in info.variants {
		for f in v.fields do append(&out, f.type)
		append(&out, ..v.payload)
	}
	if info.kind == .Distinct do append(&out, info.base)
	return out[:]
}

// Where `t`, which `info` holds, comes back to `info` with one of its own parameters inside something bigger: `Nest<List<T>>` in a `Nest<T>`, or
// `Cell<List<T>>` in a `Row<T>` where a `Cell<T>` holds a `Row<T>`. Gives that use, or nil. What another type is given goes on to whatever that gives it
// to, so it's without end exactly when it leads back to the parameter that grew, which it doesn't where a `Cell<T>` holds a `Row<int>`. By its own
// name, any parameter that grew is enough, though `Pair<int, List<A>>` in a `Pair<A, B>` does end.
@(private = "file")
holds_itself_bigger :: proc(info: ^Named_Info, t: ^Type) -> ^Type {
	x := prune(t)
	if x == nil do return nil
	if x.kind == .Named || x.kind == .Variant {
		for a, i in x.args {
			if x.info == info {
				if prune(a).kind != .Param && mentions_param(a) do return x
				continue
			}
			for p in info.params {
				seen := make([dynamic]^Type, context.temp_allocator)
				if is_bigger_with(a, p) && leads_to(x.info, x.info.params[i], p, &seen) do return x
			}
		}
	}
	for parts in ([?][]^Type{x.args, x.params, type_members(x), {x.ret}}) {
		for part in parts do if found := holds_itself_bigger(info, part); found != nil do return found
	}
	return nil
}

// Whether `p` is in `t`, or any type parameter with no `p`.
@(private = "file")
mentions_param :: proc(t: ^Type, p: ^Type = nil) -> bool {
	x := prune(t)
	if x == nil do return false
	if x.kind == .Param do return p == nil || x == p
	for parts in ([?][]^Type{x.args, x.params, type_members(x), {x.ret}}) {
		for part in parts do if mentions_param(part, p) do return true
	}
	return false
}

// Whether `t` has `p` inside something bigger, as `List<T>` has `T`. `T | int` hasn't: given back to itself, it's still `T | int`.
@(private = "file")
is_bigger_with :: proc(t, p: ^Type) -> bool {
	x := prune(t)
	if x == p do return false
	if x.kind != .Set do return mentions_param(x, p)
	for m in type_members(x) do if is_bigger_with(m, p) do return true
	return false
}

// Whether what's given to `from`, a parameter of `of`'s, is given on to `to`, by what `of` holds or by what that holds in turn. `seen` has the parameters
// come to already.
@(private = "file")
leads_to :: proc(of: ^Named_Info, from, to: ^Type, seen: ^[dynamic]^Type) -> bool {
	gives :: proc(t, from, to: ^Type, seen: ^[dynamic]^Type) -> bool {
		x := prune(t)
		if x == nil do return false
		if x.kind == .Named || x.kind == .Variant {
			for a, i in x.args do if mentions_param(a, from) && leads_to(x.info, x.info.params[i], to, seen) do return true
		}
		for parts in ([?][]^Type{x.args, x.params, type_members(x), {x.ret}}) {
			for part in parts do if gives(part, from, to, seen) do return true
		}
		return false
	}
	if from == to do return true
	if slice.contains(seen[:], from) do return false
	append(seen, from)
	for t in declared_types(of) do if gives(t, from, to, seen) do return true
	return false
}

@(private = "file")
resolve_type_decl :: proc(info: ^Named_Info, d: ^Type_Decl) {
	saved_test, saved_wrote := c.declaring_test, c.compiler_wrote
	c.declaring_test = d.is_test
	c.compiler_wrote = c.compiler_wrote || rawptr(d) in merged_sources
	defer c.declaring_test, c.compiler_wrote = saved_test, saved_wrote
	switch d.kind {
	case .Record:
		info.fields = resolve_fields(d.fields, info.params)
	case .Union:
		info.variants = make([]Variant, len(d.variants))
		seen := make(map[string]int, context.temp_allocator)
		for v, i in d.variants {
			if first, again := seen[v.name]; again {
				relate(error(v.pos, v.end, fmt.tprintf("the variant `%s` is declared twice", v.name)), d.variants[first].pos, d.variants[first].end, "first declared here")
			} else {
				seen[v.name] = i
			}
			payload := make([]^Type, len(v.payload))
			for p, j in v.payload do payload[j] = resolve_type(p, info.params)
			info.variants[i] = Variant{v.name, resolve_fields(v.fields, info.params), payload}
		}
	case .Distinct:
		if d.database != "" {
			// `schema Orders "db/orders"`: its engine's `Db`, whatever `Db` means in this package.
			if engine := c.sql_engines[d.database]; engine != nil {
				info.database = engine.types["Db"]
				info.base = named_type(info.database, nil)
				break
			}
		}
		info.base = resolve_type(d.target, info.params)
	case .Foreign:
	case .Alias:
		// An alias is a name for its target, so it's resolved where it's used. This reports what's wrong with it, once.
		if prelude_alias(d) != nil do break
		info.resolving = true
		info.base = resolve_type(d.target, info.params)
		info.resolving = false
	}
	if len(d.params) > 0 {
		info.defaults = make([]^Type, len(d.params))
		for p, i in d.params {
			if p.default != nil do info.defaults[i] = resolve_type(p.default, info.params)
		}
	}
}

@(private = "file")
declare_fn :: proc(d: ^Fn_Decl, owner: ^Named_Info, owner_params: []^Type) -> ^Fn_Info {
	f := new(Fn_Info)
	f.name, f.owner, f.decl, f.has_self = d.name, owner, d, d.has_self
	f.pkg = c.pkg
	f.library = c.in_prelude ? "prelude" : (c.pkg.lib != nil ? c.pkg.lib.name : "")
	saved_test, saved_wrote := c.declaring_test, c.compiler_wrote
	c.declaring_test = d.is_test || is_test_type(owner)
	c.compiler_wrote = c.compiler_wrote || rawptr(d) in merged_sources
	defer c.declaring_test, c.compiler_wrote = saved_test, saved_wrote
	if d.has_self && owner == nil {
		error(d.pos, d.end, fmt.tprintf("`%s` isn't a method, so it has no `self`", d.name), fmt.tprintf("Methods are declared as `fn Type.%s(self)`.", d.name))
		f.has_self = false
	}
	f.tparams = make_params(d.params)
	// `fn List.sorted<T: Ord>`: naming the type's `T` again asks more of it for this method alone, so it's the same `T` with a bound, not a new one.
	f.owner_params = owner_params
	for p, i in d.params {
		for o, j in owner_params {
			if o.name != p.name do continue
			if raw_data(f.owner_params) == raw_data(owner_params) do f.owner_params = slice.clone(owner_params)
			f.owner_params[j] = f.tparams[i]
		}
	}
	in_scope := slice.concatenate([][]^Type{f.owner_params, f.tparams})
	for p, i in d.params {
		if len(p.bounds) > 0 do resolve_bounds(p, f.tparams[i], in_scope)
	}
	// It keeps what the type asks of that `T`, which every value of the type has already been asked for.
	for o, j in owner_params {
		refined := f.owner_params[j]
		if refined == o || owner == nil || owner.type_decl == nil || j >= len(owner.type_decl.params) do continue
		kept := make([dynamic]^Type)
		for b in type_constraints(o)[:min(len(type_constraints(o)), len(owner.type_decl.params[j].bounds))] do append(&kept, subst(b, owner_params, f.owner_params))
		written := slice.clone(kept[:], context.temp_allocator)
		next: for b in type_constraints(refined) {
			for have in written {
				if types_equal(have, b) do continue next
			}
			append(&kept, b)
		}
		type_extra_mut(refined).constraints = kept[:]
	}
	f.tdefaults = make([]^Type, len(d.params))
	for p, i in d.params {
		if p.default != nil do f.tdefaults[i] = resolve_type(p.default, in_scope)
	}

	// A method of a type that declares it conforms can leave out what the interface already says.
	from_interface: ^Fn_Info
	interface_type: ^Type
	wire_type: ^Type // what `Marshal<string>` says `unmarshal` is given
	if owner != nil && owner.type_decl != nil {
		for target in owner.type_decl.conforms {
			t := prune(resolve_type(target, owner.params, true))
			if t.kind == .Named && t.info == c.prelude.types["Marshal"] && d.name == "unmarshal" && prune(t.args[0]).kind != .Void do wire_type = t.args[0]
			if t.kind == .Named && t.info.kind == .Interface {
				if m, ok := t.info.methods[d.name]; ok {
					from_interface = m
					interface_type = t
				}
			}
		}
	}

	// What the interface says is in its own terms, and its method's type parameters are this one's, in order.
	iface_from, iface_to: []^Type
	if from_interface != nil {
		iface_from, iface_to = interface_type.info.params, interface_type.args
		if theirs, mine := own_tparams(from_interface), own_tparams(f); len(theirs) > 0 && len(theirs) == len(mine) {
			iface_from = slice.concatenate([][]^Type{iface_from, theirs})
			iface_to = slice.concatenate([][]^Type{iface_to, mine})
			// And a default it leaves out, as a call through the interface gets it.
			for p, i in mine {
				at, _ := slice.linear_search(f.tparams, p)
				said, _ := slice.linear_search(from_interface.tparams, theirs[i])
				if f.tdefaults[at] == nil && from_interface.tdefaults[said] != nil do f.tdefaults[at] = subst(from_interface.tdefaults[said], iface_from, iface_to)
			}
		}
	}

	saved_signature := c.signature_of
	c.signature_of = d
	defer c.signature_of = saved_signature
	f.params = make([]Param_Info, len(d.args))
	for a, i in d.args {
		param := Param_Info {
			name        = a.name,
			has_default = a.default != nil,
			comptime    = a.comptime,
		}
		switch {
		case a.type != nil:
			bound_only_at, bound_only_file = nil, nil
			param.type = resolve_type(a.type, in_scope)
			if bound_only_at == a.type do offer_type_param(d, owner, in_scope, a.type)
			bound_only_at, bound_only_file = nil, nil
		case from_interface != nil && i < len(from_interface.params):
			param.type = subst(from_interface.params[i].type, iface_from, iface_to)
		case wire_type != nil && i == 0:
			param.type = wire_type
		case:
			error(a.pos, a.end, fmt.tprintf("the parameter `%s` needs a type", a.name), "Write its type, as in `x: int`. Parameters are the one place Sloppy doesn't infer, except in a method of an interface the type declares.")
			param.type = t_poison
		}
		f.params[i] = param
	}

	if d.is_extern do check_extern_signature(d, f)

	switch {
	case d.ret != nil:
		f.ret = resolve_type(d.ret, in_scope)
	case d.body == nil:
		f.ret = t_void // the prelude, or an interface method
	case from_interface != nil:
		f.ret = subst(from_interface.ret, iface_from, iface_to)
		f.ret_said = true
	}
	return f
}

// Offers `fn f<T: Ord>(x: T)` for `fn f(x: Ord)` when that's surely what was meant: a function of its own with no type parameters yet, and `T` not taken,
// so one rewrite from the `(` to the end of the type says it. Not when two parameters are written this way, as they'd want two names in one place.
@(private = "file")
offer_type_param :: proc(d: ^Fn_Decl, owner: ^Named_Info, in_scope: []^Type, te: ^Type_Expr) {
	file, index := bound_only_file, bound_only_index
	bound_only_at, bound_only_file = nil, nil
	if file == nil || index < 0 || index >= len(file.diagnostics) do return
	said := &file.diagnostics[index]
	if said.fix.has || len(d.params) > 0 || d.is_extern || owner != nil && owner.kind == .Interface do return
	for p in in_scope {
		if p.name == "T" do return
	}
	// Another parameter whose type is written `T`, `Ord`, `Arithmetic` or `Marshal` would want the same place.
	for a in d.args {
		if a.type == nil || a.type == te do continue
		if named, ok := a.type.v.(Type_Name); ok && len(named.parts) == 1 && (named.parts[0] == "T" || named.parts[0] == "Ord" || named.parts[0] == "Arithmetic" || named.parts[0] == "Marshal") do return
	}
	name, is_name := te.v.(Type_Name)
	if !is_name || len(name.parts) != 1 || len(name.args) > 0 do return
	text := checked_text()
	// Broken code can put the type before its function, or past the text, leaving no sure place for the fix.
	if d.pos.offset > te.pos.offset || te.pos.offset > te.end || te.end > len(text) do return
	open := strings.index_byte(text[d.pos.offset:te.pos.offset], '(')
	if open < 0 do return
	open += d.pos.offset
	fixed(said, open, te.end, fmt.tprintf("<T: %s>%sT", name.parts[0], text[open:te.pos.offset]))
}

// Says that C can't be passed a database connection, or give one back, where `t` is one. What one is in C is its driver's to change, so only std's own C has them.
@(private = "file")
connection_refused :: proc(t: ^Type, pos: Pos, end: int, returning: bool) -> bool {
	inner := prune(t)
	if inner.kind == .Named && inner.info == option_info do inner = prune(inner.args[0])
	if inner.kind != .Named || lab_ir_is_std(c.pkg) do return false
	if inner.info.database == nil && !(is_sql_pkg(inner.info.pkg) && (inner.info.name == "Db" || inner.info.name == "Pool")) do return false
	message, help := "be passed to", "Pass the path or the URL, so that C opens a connection of its own."
	if returning do message, help = "come back from", "Open the database in Sloppy."
	error(pos, end, fmt.tprintf("`%s` can't %s C", type_name(t), message), fmt.tprintf("%s What a `Db` is in C can change with any version of Sloppy.", help))
	return true
}

// C can only exchange what converts safely: numbers, strings and opaque pointers, and optional versions of the last two.
is_extern_type :: proc(t: ^Type, returning: bool) -> bool {
	t := prune(t)
	#partial switch t.kind {
	case .Poison, .Prim:
		return true
	case .Void:
		return returning
	case .Named:
		if t.info.kind == .Foreign || c_struct_of(t) != nil do return true
		if t.info == option_info {
			inner := prune(t.args[0])
			return inner.kind == .Named && inner.info.kind == .Foreign || inner.kind == .Prim && inner.prim == .String
		}
	}
	return false
}

@(private = "file")
check_extern_signature :: proc(d: ^Fn_Decl, f: ^Fn_Info) {
	help := "Put it in a small C helper that takes and returns simpler types: numbers, `bool`, `string`, `Bytes`, opaque `extern` types, and `T?` of the last three."
	// An `SlBytes` in C, the bytes and their length, or an `SlString *` where the header says so.
	is_bytes :: proc(t: ^Type) -> bool {
		t := prune(t)
		if t.kind == .Named && t.info == option_info do t = prune(t.args[0])
		return t.kind == .Named && t.info == bytes_info
	}
	for a in d.args {
		if a.default != nil do error(a.pos, a.end, "a C function's parameters can't have defaults", d.c_sig != nil ? "The one thing that can follow a `=` here is `lengthOf` and another parameter's name." : "")
	}
	// `fn lseek(fd: cint, at: Off, from: cint): Off` with `type Off = int "off_t"`: only here is `Off` known to be one of C's numbers, so a
	// declaration the parser thought plain gets the signature it would have had.
	if d.c_sig == nil {
		named := d.ret != nil && named_c_number(d.ret) != ""
		for a in d.args do named = named || a.type != nil && named_c_number(a.type) != ""
		if named {
			d.c_sig = new(Extern_Sig)
			d.c_sig.ret = d.ret
			d.c_sig.params = make([]Extern_Param, len(d.args))
			for a, i in d.args do d.c_sig.params[i] = Extern_Param{name = a.name, pos = a.pos, end = a.end, type = a.type, arg = i}
		}
	}
	sig := d.c_sig
	seen := make(map[string]bool, context.temp_allocator)
	if sig != nil {
		for x in sig.params {
			if x.name in seen do error(x.pos, x.end, fmt.tprintf("`%s` has two parameters called `%s`", d.shown_as != "" ? d.shown_as : d.name, x.name))
			seen[x.name] = true
		}
	} else {
		for a in d.args {
			if a.name in seen do error(a.pos, a.end, fmt.tprintf("`%s` has two parameters called `%s`", d.name, a.name))
			seen[a.name] = true
		}
	}
	if sig == nil {
		for a, i in d.args {
			if connection_refused(f.params[i].type, a.pos, a.end, false) do continue
			if !is_extern_type(f.params[i].type, false) && !is_bytes(f.params[i].type) {
				error(a.pos, a.end, fmt.tprintf("`%s` can't be passed to C", type_name(f.params[i].type)), is_mut_bytes(f.params[i].type) ? MUT_BYTES_HELP : help)
			}
		}
	} else {
		sig.runtime = f.library == "prelude"
		check_extern_params(f, sig, help)
	}
	ret_expr := sig != nil ? sig.ret : d.ret
	if sig != nil && sig.ret_c_type == "" && ret_expr != nil do sig.ret_c_type = named_c_number(ret_expr)
	if sig != nil && sig.is_const {
		ret := resolve_type(ret_expr, nil, true)
		sig.ret_resolved = ret
		if r := prune(ret); !(r.kind == .Poison || r.kind == .Prim && r.prim != .Char && r.prim != .Decimal) {
			error(d.pos, d.end, fmt.tprintf("a C constant is a number, a `bool` or a `string`, and `%s` is `%s`", d.c_name, type_name(ret)), "Read anything else through a function, in a small C helper if needed.")
		}
		return
	}
	if sig != nil && ret_expr == nil && sig.frees.text != "" {
		error(sig.frees.pos, sig.frees.end, "`frees` goes after a `string` that C made for the caller")
	}
	if ret_expr != nil {
		ret := resolve_type(ret_expr, nil, true)
		if sig != nil {
			sig.ret_resolved = ret
			r := prune(ret)
			if r.kind == .Named && r.info == option_info do r = prune(r.args[0])
			if sig.frees.text != "" && !(r.kind == .Poison || r.kind == .Prim && r.prim == .String && !sig.runtime) {
				error(sig.frees.pos, sig.frees.end, fmt.tprintf("`frees` goes after a `string` that C made for the caller, and `%s` returns `%s`", d.name, type_name(ret)), "A `string` or a `string?` is copied, and then freed with the function named. Anything else is freed by a function of its own, as an opaque type's `drops` is.")
			} else if sig.frees.text != "" && r.kind != .Poison {
				sig.frees_ok = true
			}
		}
		if !connection_refused(ret, ret_expr.pos, ret_expr.end, true) && !is_extern_type(ret, true) && !is_bytes(ret) do error(d.ret.pos, d.ret.end, fmt.tprintf("`%s` can't come back from C", type_name(ret)), help)
		if lends_a_buffer(ret) {
			error(ret_expr.pos, ret_expr.end, fmt.tprintf("`%s` can't return a `%s`, as that lends C a buffer, and one that C makes would point at memory of C's", d.name, type_name(ret)), LENT_ONLY_HELP)
		}
	}
}

// `frees sqlite3_free`: a C function declared in an `extern` block here, that takes the string and returns nothing, or a number that's ignored.
// Looked for once every function is declared, as `drops` is, since what frees can be declared after what it frees.
@(private = "file")
what_frees :: proc(named: Token) -> ^Fn_Info {
	fns := c.in_prelude ? c.prelude.fns : c.pkg.fns
	f, ok := fns[named.text]
	help := fmt.tprintf("Declare it in an `extern` block as `fn %s(text: string)`, as what frees one.", named.text)
	if !ok || !f.decl.is_extern {
		error(named.pos, named.end, fmt.tprintf("`%s` frees the string, and it isn't a C function here", named.text), help)
		return nil
	}
	takes := len(f.params) == 1 && (f.decl.c_sig == nil || len(f.decl.c_sig.params) == 1 && f.decl.c_sig.params[0].kind == .Plain && !f.decl.c_sig.params[0].pointer)
	if takes {
		t := prune(f.params[0].type)
		if t.kind == .Named && t.info == option_info do t = prune(t.args[0])
		takes = t.kind == .Prim && t.prim == .String
	}
	if !takes || !(f.decl.ret == nil || f.ret != nil && is_c_number(f.ret)) {
		error(named.pos, named.end, fmt.tprintf("`%s` has to take one `string`, and return nothing or a number, to free one", named.text), help)
		return nil
	}
	return f
}

// `type Off = int "off_t"`: what C calls the number a written type names, or nothing for any other type.
named_c_number :: proc(te: ^Type_Expr) -> string {
	if te == nil do return ""
	name, is_name := te.v.(Type_Name)
	if !is_name || len(name.args) > 0 || len(name.parts) > 2 do return ""
	info: ^Named_Info
	if len(name.parts) == 2 {
		pkg := qualifier_in_scope(name.parts[0], te.pos, te.pos.offset + len(name.parts[0]), true)
		if pkg == nil do return ""
		info = pkg.types[name.parts[1]] or_else nil
	} else {
		if name.parts[0] in c.prims do return ""
		info, _ = type_in_scope(name.parts[0], te.pos, te.pos.offset + len(name.parts[0]), true)
	}
	if info == nil || info.type_decl == nil do return ""
	return info.type_decl.c_number
}

@(private = "file")
LENT_ONLY_HELP :: "Nothing says whose that memory is, or for how long it's good. A struct that lends a buffer is passed: by value, as `pointer`, or as `inout`, which gives back the numbers around the buffer and the same buffer. What C makes is copied out by a small C helper, into a `pointer MutBytes` the program lends."

@(private = "file")
MUT_BYTES_HELP :: "Write `pointer MutBytes` to lend C the room to write into. The program makes it the size wanted first, with `MutBytes.zeroed(n)`."

@(private = "file")
is_mut_bytes :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t.kind == .Named && t.info.is_prelude && t.info.name == "MutBytes"
}

// A whole number or a float, which is what one of C's own number types can be converted to and from.
is_c_number :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t.kind != .Prim do return false
	#partial switch t.prim {
	case .Bool, .String, .Char, .Decimal: return false
	}
	return true
}

// The struct of C's a type is, or nil: one declared `type T = struct { ... }` in an `extern` block.
c_struct_of :: proc(t: ^Type) -> ^Extern_Struct {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info == nil || t.info.type_decl == nil do return nil
	return t.info.type_decl.c_struct
}

// A C struct's fields are what can be copied with nothing to free and nothing to keep: numbers, `bool`s, other such structs, and arrays of numbers.
@(private = "file")
check_extern_struct :: proc(d: ^Type_Decl, info: ^Named_Info) {
	if info == nil || info.type_decl != d do return
	// A struct that names nothing and keeps nothing would go to C as zeros and drop whatever C set in it, whatever the header has, and no
	// check against the header would find that: there's no field to compare.
	if len(d.fields) == 0 && len(d.c_struct.lengths) == 0 && !d.c_struct.rest {
		c_name := d.c_struct.c_name != "" ? d.c_struct.c_name : d.name
		error(d.pos, d.end, fmt.tprintf("`%s` names none of the fields C's `%s` has, so C would get zeros, and what C sets in one would be lost", d.name, c_name), "Write `struct { .. }` to keep C's struct whole, as C left it, which is what a struct read only through C's own functions wants. Or name the fields the program reads and sets, as in `struct { x: f32 }`.")
	}
	for f, i in info.fields {
		if i >= len(d.fields) || i >= len(d.c_struct.fields) do break
		at := d.fields[i]
		if d.c_struct.fields[i].c_type == "" {
			written := at.type
			if list, is_name := written.v.(Type_Name); d.c_struct.fields[i].count_end > 0 && is_name && len(list.args) == 1 do written = list.args[0]
			d.c_struct.fields[i].c_type = named_c_number(written)
		}
		in_c := d.c_struct.fields[i]
		t := prune(f.type)
		if t.kind == .Poison do continue
		if in_c.count_end > 0 {
			item := t.kind == .Named && len(t.args) == 1 ? prune(t.args[0]) : t
			if item.kind == .Poison do continue
			if !is_c_number(item) {
				error(at.pos, in_c.count_end, fmt.tprintf("an array in a C struct is of numbers, and `%s` is of `%s`", at.name, type_name(item)), "Anything else needs a small C helper.")
			} else if in_c.count < 1 {
				error(in_c.count_pos, in_c.count_end, fmt.tprintf("`%s` is an array of %d, and C has none that short", at.name, in_c.count))
			}
			continue
		}
		// `ptr: pointer MutBytes`: a buffer lent for the call, under the rules a lent parameter has.
		if in_c.pointer {
			if !(t.kind == .Named && t.info == bytes_info) && !is_mut_bytes(t) {
				error(at.pos, at.end, fmt.tprintf("`pointer` in a struct lends C the address of some bytes, and `%s` is `%s`", at.name, type_name(t)), "Write `pointer Bytes` for what C reads, or `pointer MutBytes` for room it writes into. A struct inside a struct is a field of that struct's type, with no `pointer`.")
			}
			continue
		}
		if is_c_number(t) || t.kind == .Prim && t.prim == .Bool do continue
		if c_struct_of(t) != nil {
			if t.info == info {
				error(at.pos, at.end, fmt.tprintf("`%s` can't hold a `%s`, which is itself", d.name, d.name), "In C that's a pointer to one, which a struct here can't have.")
			} else if through := struct_holds(t.info, info, make(map[^Named_Info]bool, context.temp_allocator)); through != "" {
				error(at.pos, at.end, fmt.tprintf("`%s` can't hold a `%s`, as `%s` holds `%s` %s", d.name, t.info.name, t.info.name, d.name, through), "A struct is copied whole, so one can't be inside itself. In C that's a pointer to one, which a struct here can't have.")
			}
			continue
		}
		why := "A field is a number, a `bool`, another `struct` of an `extern` block, or an array of numbers, as `f32[16]`. Leave out a field the program doesn't need: C has it as zero."
		if t.kind == .Named && t.info == bytes_info || is_mut_bytes(t) {
			// The one pointer a struct can have is to a buffer it's lent, which says for how long it's good: the call.
			error(at.pos, at.end, fmt.tprintf("`%s` is a pointer in C, and a struct here can't have one", at.name), fmt.tprintf("Nothing says who frees what it points at, or for how long it's good. A buffer lent for the call says `pointer`: `%s: pointer %s`, with its length in a field of its own, as `len: csize = lengthOf %s`.", at.name, type_name(t), at.name))
		} else if t.kind == .Prim && t.prim == .String || t.kind == .Named && (t.info.kind == .Foreign || t.info == option_info) {
			error(at.pos, at.end, fmt.tprintf("`%s` is a pointer in C, and a struct here can't have one", at.name), fmt.tprintf("Nothing says who frees what it points at, or for how long it's good. %s", why))
		} else {
			error(at.pos, at.end, fmt.tprintf("`%s` can't be a field of a C struct, as it's `%s`", at.name, type_name(t)), why)
		}
	}
	// `len: csize = lengthOf ptr`: a number, of a field here that lends a buffer.
	names := make(map[string]bool, context.temp_allocator)
	for f in d.fields do names[f.name] = true
	for &length in d.c_struct.lengths {
		length.source = -1
		if length.name in names do error(length.pos, length.end, fmt.tprintf("`%s` has two fields called `%s`", d.name, length.name))
		names[length.name] = true
		if length.c_type == "" do length.c_type = named_c_number(length.type)
		length.resolved = resolve_type(length.type, nil)
		t := prune(length.resolved)
		if t.kind != .Poison && !is_c_number(t) {
			error(length.pos, length.end, fmt.tprintf("`%s` is a length, and `%s` isn't a number", length.name, type_name(t)), fmt.tprintf("Write the number type C has before the `=`, as in `%s: csize = lengthOf %s`.", length.name, length.length_of.text))
		}
		for f, i in d.fields {
			if f.name == length.length_of.text do length.source = i
		}
		if length.source < 0 {
			error(length.length_of.pos, length.length_of.end, fmt.tprintf("`%s` has no field `%s` to be the length of", d.name, length.length_of.text))
		} else if !d.c_struct.fields[length.source].pointer {
			error(length.length_of.pos, length.length_of.end, fmt.tprintf("`lengthOf` in a struct is how many bytes a buffer it lends has, and `%s` isn't one", length.length_of.text), fmt.tprintf("A lent buffer is `%s: pointer Bytes` or `%s: pointer MutBytes`.", length.length_of.text, length.length_of.text))
			length.source = -1
		}
	}
}

// Whether a C struct lends a buffer, in a field of its own or of a struct inside it. Such a struct is only ever passed: C makes none, as
// nothing would say whose memory its pointer is.
lends_a_buffer :: proc(t: ^Type) -> bool {
	in_c := c_struct_of(t)
	if in_c == nil do return false
	info := prune(t).info
	for f, i in info.fields {
		if i < len(in_c.fields) && in_c.fields[i].pointer do return true
		// A struct can't be inside itself, which is an error of its own, so this ends.
		if ft := prune(f.type); ft.kind == .Named && ft.info != info && c_struct_of(ft) != nil && !holds_itself(ft.info) && lends_a_buffer(ft) do return true
	}
	return false
}

// Whether a C struct is inside itself, which has been reported, and which walking its fields wouldn't come back from.
@(private = "file")
holds_itself :: proc(info: ^Named_Info) -> bool {
	return struct_holds(info, info, make(map[^Named_Info]bool, context.temp_allocator)) != ""
}

// A struct declared with `..`, which keeps C's own struct whole, that a type is or holds, or nil. Two that look the same may differ in what
// the program can't see, so nothing here compares one, hashes one or encodes one.
keeps_c_whole :: proc(t: ^Type, seen: ^map[^Named_Info]bool) -> ^Type {
	t := prune(t)
	#partial switch t.kind {
	case .Set:
		for m in type_members(t) {
			if inside := keeps_c_whole(m, seen); inside != nil do return inside
		}
	case .Named, .Variant:
		if in_c := c_struct_of(t); in_c != nil && in_c.rest do return t
		for a in t.args {
			if inside := keeps_c_whole(a, seen); inside != nil do return inside
		}
		// As for a function inside: what's mutable is compared by which one it is, and so is a value of an interface.
		info := t.info
		if info.is_mutable || info.kind == .Interface || info.kind == .Foreign || info in seen do return nil
		seen[info] = true
		for f in info.fields {
			if inside := keeps_c_whole(subst(f.type, info.params, t.args), seen); inside != nil do return inside
		}
		for v in info.variants {
			for f in v.fields {
				if inside := keeps_c_whole(subst(f.type, info.params, t.args), seen); inside != nil do return inside
			}
			for p in v.payload {
				if inside := keeps_c_whole(subst(p, info.params, t.args), seen); inside != nil do return inside
			}
		}
	}
	return nil
}

// How a C struct has another inside it, however deep: "in turn" for a field of that type, or "through `C`", or nothing.
@(private = "file")
struct_holds :: proc(outer, wanted: ^Named_Info, seen: map[^Named_Info]bool) -> string {
	seen := seen
	if outer in seen do return ""
	seen[outer] = true
	for f in outer.fields {
		t := prune(f.type)
		if c_struct_of(t) == nil do continue
		if t.info == wanted do return "in turn"
		if struct_holds(t.info, wanted, seen) != "" do return fmt.tprintf("through `%s`", t.info.name)
	}
	return ""
}

// Each parameter C takes, where the declaration says how it's passed: see `Extern_Sig`.
@(private = "file")
check_extern_params :: proc(f: ^Fn_Info, sig: ^Extern_Sig, help: string) {
	is_bytes :: proc(t: ^Type) -> bool {
		t := prune(t)
		return t.kind == .Named && t.info == bytes_info
	}
	for &x in sig.params {
		x.resolved = x.arg >= 0 ? f.params[x.arg].type : resolve_type(x.type, nil)
		x.source = -1
		if x.c_type == "" do x.c_type = named_c_number(x.type)
		t := prune(x.resolved)
		if t.kind == .Poison || connection_refused(t, x.pos, x.end, x.kind == .Out) do continue
		if x.frees.text != "" {
			if x.kind == .Out && t.kind == .Prim && t.prim == .String && !sig.runtime {
				x.frees_ok = true
			} else {
				error(x.frees.pos, x.frees.end, fmt.tprintf("`frees` goes after a `string` that C made for the caller, and `%s` is %s`%s`", x.name, x.kind == .Out ? "an `out` " : "", type_name(t)), "An `out string` is copied, and then freed with the function named. Anything else is freed by a function of its own, as an opaque type's `drops` is.")
			}
		}
		switch {
		case x.pointer && x.length_of.text != "":
			error(x.pos, x.end, fmt.tprintf("`%s` is a `pointer`, so it can't be a length too", x.name), fmt.tprintf("A length is a number, as in `%s: csize = lengthOf %s`. What's lent with `pointer` is passed by the caller.", x.name, x.length_of.text))
			x.length_of = {}
		case x.pointer:
			if !is_bytes(t) && !is_mut_bytes(t) && c_struct_of(t) == nil {
				error(x.pos, x.end, fmt.tprintf("`pointer` lends C the address of some bytes or of a struct, and `%s` is `%s`", x.name, type_name(t)), "Write `pointer Bytes` for what C reads, `pointer MutBytes` for room it writes into, or `pointer T` for a `struct` it reads.")
			}
		case x.kind == .Out:
			inner := t
			if inner.kind == .Named && inner.info == option_info do inner = prune(inner.args[0])
			if !(is_c_number(t) || t.kind == .Prim && t.prim == .Bool || inner.kind == .Prim && inner.prim == .String || inner.kind == .Named && inner.info.kind == .Foreign || c_struct_of(t) != nil) {
				error(x.pos, x.end, fmt.tprintf("`%s` can't be an `out`, as `%s` isn't a number, a `bool`, a `string`, a `struct` or an opaque `extern` type", x.name, type_name(t)), "C fills an `out` through a pointer to it. Anything else needs a small C helper.")
			} else if lends_a_buffer(t) {
				error(x.pos, x.end, fmt.tprintf("`%s` can't be an `out`, as a `%s` lends C a buffer, and one that C fills would point at memory of C's", x.name, type_name(t)), LENT_ONLY_HELP)
			}
		case x.kind == .Inout:
			if !is_c_number(t) && c_struct_of(t) == nil do error(x.pos, x.end, fmt.tprintf("`%s` can't be an `inout`, as `%s` isn't a number or a `struct`", x.name, type_name(t)), "An `inout` is passed and comes back, as the room in a buffer and how much of it was used.")
		case x.kind == .Length:
			if !is_c_number(t) do error(x.pos, x.end, fmt.tprintf("`%s` is a length, and `%s` isn't a number", x.name, type_name(t)), fmt.tprintf("Write the number type C has before the `=`, as in `%s: csize = lengthOf %s`.", x.name, x.length_of.text))
		case is_mut_bytes(t):
			error(x.pos, x.end, "`MutBytes` can't be passed to C", MUT_BYTES_HELP)
		case:
			is_c_bytes := is_bytes(t) || t.kind == .Named && t.info == option_info && is_bytes(t.args[0])
			if !is_extern_type(t, false) && !is_c_bytes do error(x.pos, x.end, fmt.tprintf("`%s` can't be passed to C", type_name(t)), help)
		}
	}
	for &x in sig.params {
		if x.length_of.text == "" do continue
		for other, i in sig.params {
			if other.name == x.length_of.text do x.source = i
		}
		if x.source < 0 {
			error(x.length_of.pos, x.length_of.end, fmt.tprintf("`%s` has no parameter `%s` to be the length of", f.name, x.length_of.text))
			continue
		}
		of := sig.params[x.source]
		t := prune(of.resolved)
		if t.kind == .Poison do continue
		if of.arg < 0 {
			error(x.length_of.pos, x.length_of.end, fmt.tprintf("`lengthOf` is the length of something the caller passes, and `%s` isn't passed", of.name))
			x.source = -1
		} else if !(is_bytes(t) || is_mut_bytes(t) || t.kind == .Prim && t.prim == .String) {
			error(x.length_of.pos, x.length_of.end, fmt.tprintf("`lengthOf` is how many bytes a `string`, a `Bytes` or a `MutBytes` has, and `%s` is `%s`", of.name, type_name(t)))
			x.source = -1
		}
	}
}

// Turns written types into checked ones. `quiet` skips errors when something else will report them anyway.
resolve_type :: proc(te: ^Type_Expr, params: []^Type, quiet: bool = false) -> ^Type {
	if te == nil do return t_void
	was_made := c.made_here
	c.made_here = te.made
	defer c.made_here = was_made
	switch v in te.v {
	case Type_Optional:
		inner := resolve_type(v.inner, params, quiet)
		// A struct C fills is always there, and so is a number, where a pointer it leaves may be NULL.
		if v.c_out && (c_struct_of(inner) != nil || named_c_number(v.inner) != "") do return inner
		return option_of(inner)
	case Type_Union:
		members := make([dynamic]^Type)
		for m in v.members do append(&members, resolve_type(m, params, quiet))
		return make_set(members[:])
	case Type_Fn:
		t := new(Type)
		t.kind, t.mutable = .Fn, v.mutable
		t.params = make([]^Type, len(v.params))
		for p, i in v.params do t.params[i] = resolve_type(p, params, quiet)
		t.ret = v.ret != nil ? resolve_type(v.ret, params, quiet) : t_void
		return t
	case Type_Name:
		return resolve_type_name(te, v, params, quiet)
	}
	return t_poison
}

@(private = "file")
resolve_type_name :: proc(te: ^Type_Expr, v: Type_Name, params: []^Type, quiet: bool) -> ^Type {
	// Only the name a bound or a conformance is written as can be a bound, not what's inside it, such as `string` in `Marshal<string>`.
	as_bound := resolving_bound
	resolving_bound = false
	defer resolving_bound = as_bound
	name := v.parts[0]
	parts := v.parts
	// `f.Type`, in an `inline for`: the type of the field this pass is about, or `v.Type`, the variant's own.
	if len(parts) == 2 && parts[1] == "Type" && c.scope != nil {
		if b := lookup(name); b != nil && b.comptime != nil && !b.comptime.is_index do return comptime_type(te, v, b)
	}
	if len(parts) == 1 {
		if !quiet && len(v.args) > 0 && (name == "void" || name == "never" || name in c.prims) {
			error(te.pos, te.end, fmt.tprintf("`%s` takes no type arguments", name))
		}
		switch name {
		case "void": return t_void
		case "never": return t_never
		}
		// With types after it, a pin names a generic type for them, as a view of another package's `Box<T>` writes it. See derived_lower.odin.
		if pin, is_pin := c.pkg.pins[name]; is_pin && len(v.args) == 0 do return pin
		for p in params {
			if p.name == name && !p.is_self do return p
		}
		if t, ok := c.prims[name]; ok do return t
	}
	info: ^Named_Info
	found := false
	// `time.PlainDate`, or `time.Weekday.Monday`.
	if len(parts) >= 2 {
		if pkg := qualifier_in_scope(name, te.pos, te.pos.offset + len(name), quiet); pkg != nil {
			target, exists := pkg.types[parts[1]]
			member_at := Pos{te.pos.offset + len(name) + 1, te.pos.line, te.pos.col + i32(len(name)) + 1}
			if !exists || !target.is_pub || hidden_member(pkg, parts[1], member_at, member_at.offset + len(parts[1])) {
				if is_completing(parts[1]) {
					complete_package(pkg, types_only = true)
				} else if !quiet {
					report_no_member(pkg, parts[1], te.pos, te.end)
				}
				return t_poison
			}
			info, found = target, true
			parts = parts[1:]
			name = parts[0]
		} else if under := namespaced_type(name, parts[1], te.pos); under != nil {
			// `fs.Info`, or `fs.Kind.Dir`: the rest goes on as it would after a package's type.
			info, found = under, true
			parts = parts[1:]
			name = under.name
		}
	}
	if info == nil {
		info, found = type_in_scope(name, te.pos, te.pos.offset + len(name), quiet)
		if found && type_clashes(name, te.pos) do return t_poison
	}
	if !found {
		if is_completing(name) {
			complete_types(te.pos, params)
			return t_poison
		}
		if !quiet && !from_failed_import(name, te.pos.offset) {
			names := make([dynamic]string, context.temp_allocator)
			names_in_scope(&names, .Type, te.pos.offset)
			for n in c.prims do append(&names, n)
			help := engine_hint(name)
			if help == "" do help = import_hint(name, te.pos.offset, types_only = true)
			// What it's given is still looked at, as `Pool<Db>` needs two names imported, and the second would only show once the first was.
			if help != "" do for a in v.args do _ = resolve_type(a, params, quiet)
			if help != "" && already_hinted(name, te.pos.offset) do return t_poison
			if help == "" && name == "Self" && c.in_fn != nil && c.in_fn.default_self != nil do help = SELF_HAS_NO_NAME
			if help == "" do help = type_habit(name)
			generic := undeclared_type_param(name) if help == "" && len(parts) == 1 && len(v.args) == 0 else nil
			if generic != nil && already_hinted(fmt.tprintf("<%s> on %s.%s", name, generic.owner, generic.name)) do return t_poison
			if generic != nil {
				said := make([dynamic]string, context.temp_allocator)
				for p in generic.params do append(&said, p.name)
				append(&said, name)
				label := fmt.tprintf("%s.%s", generic.owner, generic.name) if generic.owner != "" else generic.name
				help = fmt.tprintf("Declare the type parameter: `fn %s<%s>(...)`.", label, strings.join(said[:], ", ", context.temp_allocator))
			}
			if close := closest_name(name, names[:]); close != "" && help == "" do help = fmt.tprintf("Did you mean `%s`?", close)
			if help == "" do help = NOTHING_BY_THAT_NAME
			d := error(te.pos, te.pos.offset + len(name), fmt.tprintf("there's no type called `%s`", name), help)
			if answer := one_type_answer(name); answer != "" do fixed(d, te.pos.offset, te.pos.offset + len(name), answer)
			import_fix(d, name, te.pos.offset, types_only = true)
			// One at a time per function, as two would go in the same place. `sloppy fix` goes round again for the next.
			if generic != nil && !already_hinted(fmt.tprintf("<> on %s.%s", generic.owner, generic.name)) {
				if len(generic.params) == 0 {
					fixed(d, generic.end, generic.end, fmt.tprintf("<%s>", name))
				} else if at := type_params_end(generic); at >= 0 {
					fixed(d, at, at, fmt.tprintf(", %s", name))
				}
			}
		}
		return t_poison
	}

	// Generic arguments, with defaults like Result's filling in what's left out.
	args := make([]^Type, len(info.params))
	if len(v.args) > len(info.params) && !quiet {
		error(te.pos, te.end, fmt.tprintf("`%s` takes %d type argument%s, but this has %d", name, len(info.params), len(info.params) == 1 ? "" : "s", len(v.args)))
	}
	for i in 0 ..< len(info.params) {
		switch {
		case i < len(v.args):
			args[i] = resolve_type(v.args[i], params, quiet)
		case info.type_decl != nil && info.type_decl.params[i].default != nil:
			saved_pkg, saved_file := enter_package(info.pkg)
			args[i] = resolve_type(info.type_decl.params[i].default, info.params, quiet)
			c.pkg, c.file = saved_pkg, saved_file
		case info.iface_decl != nil && info.iface_decl.params[i].default != nil:
			saved_pkg, saved_file := enter_package(info.pkg)
			args[i] = resolve_type(info.iface_decl.params[i].default, info.params, quiet)
			c.pkg, c.file = saved_pkg, saved_file
		case:
			if !quiet do error(te.pos, te.end, fmt.tprintf("`%s` needs %d type argument%s", name, len(info.params), len(info.params) == 1 ? "" : "s"), fmt.tprintf("For example `%s<%sstring>`.", name, strings.repeat("string, ", len(info.params) - 1, context.temp_allocator)))
			args[i] = t_poison
		}
	}

	// A variant written as a type, wherever it's written, is meant, and stays one where it's handed (see `taken_apart`).
	if len(parts) >= 2 {
		for variant, i in info.variants {
			if variant.name == parts[1] do return taken_apart(variant_type(info, args, i))
		}
		if info.type_decl != nil && info.type_decl.kind == .Union && len(info.variants) == 0 {
			// Variants not resolved yet, because this union is declared later in the file.
			for variant, i in info.type_decl.variants {
				if variant.name == parts[1] do return taken_apart(variant_type(info, args, i))
			}
		}
		if is_completing(parts[1]) {
			complete_variants(info)
		} else if !quiet && is_namespace_type(info) {
			error(te.pos, te.end, fmt.tprintf("there's no type called `%s.%s`", name, parts[1]), fmt.tprintf("`sloppy doc %s` lists what `%s` has.", name, name))
		} else if !quiet {
			error(te.pos, te.end, fmt.tprintf("`%s` has no variant called `%s`", name, parts[1]))
		}
		return t_poison
	}

	// An alias stands for its target.
	if !as_bound && is_bound_only(info) {
		if quiet do return named_type(info, args)
		bound_only_file, bound_only_index = nil, -1
		if error(te.pos, te.end, fmt.tprintf("`%s` is a bound, so it can't be a value's type", info.name), fmt.tprintf("Use it to bound a type parameter: `fn f<T: %s>(x: T)`.", info.name)) != nil do bound_only_file, bound_only_index = c.file, len(c.file.diagnostics) - 1
		bound_only_at = te
		return t_poison
	}
	if info.type_decl != nil && info.type_decl.kind == .Alias {
		if same := prelude_alias(info.type_decl); same != nil do return named_type(same, args)
		if info.resolving {
			if !quiet do error(info.pos, info.end, fmt.tprintf("the type `%s` is defined in terms of itself", name))
			return t_poison
		}
		info.resolving = true
		defer info.resolving = false
		// Its target means what it meant where the alias was written.
		saved_pkg, saved_file := enter_package(info.pkg)
		defer c.pkg, c.file = saved_pkg, saved_file
		return subst(resolve_type(info.type_decl.target, info.params, quiet), info.params, args)
	}
	return named_type(info, args)
}

// What an alias names, for reaching what's on that type, as in `Owner.of(...)`.
through_alias :: proc(info: ^Named_Info) -> ^Named_Info {
	if info.type_decl == nil || info.type_decl.kind != .Alias do return info
	if same := prelude_alias(info.type_decl); same != nil do return same
	if info.resolving do return info
	t := prune(resolve_named_quietly(info))
	return t.kind == .Named ? t.info : info
}

@(private = "file")
resolve_named_quietly :: proc(info: ^Named_Info) -> ^Type {
	info.resolving = true
	defer info.resolving = false
	saved_pkg, saved_file := enter_package(info.pkg)
	defer c.pkg, c.file = saved_pkg, saved_file
	return resolve_type(info.type_decl.target, info.params, true)
}

// `set ${...}` given what's only known once it's checked: the function `lower_deferred` made for the change it turns out to be, so the
// query gives what that change's statement gives and can break what that one can. A `T` that's only known once the function it's in is
// made for a type keeps the query's own function, which asks then.
@(private = "file")
pick_set_change :: proc(e: ^Expr, f: ^Fn_Info, set: ^Deferred_Set, to: []^Type, slots: []^Expr, ret: ^Type) -> ^Type {
	given: ^Expr
	for p, i in f.params do if p.name == set.param && i < len(slots) do given = slots[i]
	if given == nil || given.type == nil do return ret
	t := prune(given.type)
	if t.kind == .Poison do return t_poison
	// A literal with nothing to say otherwise is an `int` or a `float`.
	if t.kind == .Var && t.literal != .None {
		unify(t, t.literal == .Int ? t_int : t_float)
		t = prune(t)
	}
	if t.kind == .Param || t.kind == .Var do return ret
	// The change is what's given, or what's given is reached from it through fields, as `${patch.home}` is from `patch`: the first of
	// those that's a change.
	chain := make([dynamic]^Expr, context.temp_allocator)
	for at := given; true; {
		append(&chain, at)
		field, is_field := at.v.(Field_Expr)
		if !is_field do break
		at = field.base
	}
	change: ^Type_Decl
	steps := 0
	#reverse for at, i in chain {
		if d := change_decl(at.type); d != nil {
			change, steps = d, i
			break
		}
	}
	if change == nil {
		error(given.pos, given.end, fmt.tprintf("a `set` takes a change whole, and this is `%s`", type_name(t)), SET_TAKES_HELP)
		return t_poison
	}
	if candidate := find_set_candidate(set, change, steps); candidate != nil {
		owner := set_owner(f)
		if made, has := candidate.made[owner]; has {
			// Each of its type parameters is the query's own of that name, which what it's given settled.
			if picked := made_fn(f, made); picked != nil {
				types := make([]^Type, len(picked.tparams))
				matched := true
				for p, i in picked.tparams {
					for q, j in f.tparams do if q.name == p.name && j < len(to) do types[i] = to[j]
					matched = matched && types[i] != nil
				}
				if matched {
					e.res = res_call_with(picked, picked.tparams, types, slots, nil, 0)
					if is_test_fn(picked) do note_test_use()
					if whole, has_whole := candidate.whole[owner]; has_whole do hold_to_columns(f, made_fn(f, whole), slots, skip = set.param)
					return subst(fn_return(picked, e.pos, e.end), picked.tparams, types)
				}
			}
		}
		if said, has := candidate.said[owner]; has {
			say_set_failure(f, said)
			return t_poison
		}
	}
	error(given.pos, given.end, fmt.tprintf("a `set` can't take `%s` here, as it's a change from a package this one doesn't reach", type_name(prune(chain[steps].type))), "Write the columns out, as `name = ${...}`.")
	return t_poison
}

SET_TAKES_HELP :: "A change is a type made with `changes`, as `type UpdateUser = changes User { name }`. One column is `name = ${...}`."

// The change a type is, if it's one.
change_decl :: proc(t: ^Type) -> ^Type_Decl {
	if t == nil do return nil
	p := prune(t)
	if p.kind != .Named || p.info == nil || p.info.type_decl == nil do return nil
	d := p.info.type_decl
	return d if d.derived != nil && d.derived.changes else nil
}

// What a query's functions are methods of, as `lower_deferred` keyed what it made: "" for plain functions.
@(private = "file")
set_owner :: proc(f: ^Fn_Info) -> string {
	if f.owner == nil do return ""
	for name, info in f.pkg.foreign_owners do if info == f.owner do return name
	return f.owner.name
}

// Another function made for the query `f` is for, on what `f` is on.
@(private = "file")
made_fn :: proc(f: ^Fn_Info, name: string) -> ^Fn_Info {
	if f.owner == nil do return f.pkg.fns[name] or_else nil
	if methods, has := f.pkg.db_methods[f.owner]; has {
		if made, ok := methods[name]; ok do return made
	}
	return f.owner.methods[name] or_else nil
}

// What was wrong with writing a change out for a query, said now that it's known to be that change. With more than one database, which
// one it was checked against, as for any query.
@(private = "file")
say_set_failure :: proc(f: ^Fn_Info, said: []Diagnostic) {
	for d in said {
		help := d.help
		if help == "" && f.owner != nil do help = fmt.tprintf("This is checked against the schema of `%s`, which is what it's on.", f.owner.name)
		report(c.file, d.pos, d.end, d.message, help)
	}
}

// The query's own function made for a type that no change it was written out for is: why, said at the query. False for anything else.
set_refused :: proc(f: ^Fn_Info, t: ^Type, at: ^Expr) -> bool {
	if f == nil || f.decl == nil || f.decl.written_at == nil || f.pkg == nil do return false
	set, deferred := f.pkg.sql_deferred[f.name]
	if !deferred do return false
	if d := change_decl(t); d != nil {
		if candidate := find_set_candidate(set, d, 0); candidate != nil {
			if said, has := candidate.said[set_owner(f)]; has {
				say_set_failure(f, said)
				return true
			}
		}
	}
	report(c.file, at.pos, at.end, fmt.tprintf("a `set` takes a change whole, and this is `%s`", type_name(t)), SET_TAKES_HELP)
	return true
}

// An `update` that sets a column from a parameter takes a value or a change of one there, so the function a query calls is made for what
// it's given, and only checked once something reaches it. Here, what it's given is held to what the column takes, at the query, as any
// query's parameters are; the statement for when everything is set says what that is. See `write_set_variants`.
@(private = "file")
check_set_parameters :: proc(f: ^Fn_Info, slots: []^Expr) {
	if f.decl == nil || f.decl.written_at == nil || !f.decl.reads_types || !strings.has_prefix(f.name, "$sql_") || strings.has_suffix(f.name, "_some") do return
	name := fmt.tprintf("%s_all", f.name)
	whole: ^Fn_Info
	if f.owner != nil {
		if methods, has := f.pkg.db_methods[f.owner]; has do whole = methods[name] or_else nil
		if whole == nil do whole = f.owner.methods[name] or_else nil
	} else {
		whole = f.pkg.fns[name] or_else nil
	}
	if whole == nil || len(whole.params) != len(f.params) do return
	hold_to_columns(f, whole, slots)
}

// Each argument of `f` that it takes as a value or a change of one, held to what `whole` takes as its parameter of the same name.
@(private = "file")
hold_to_columns :: proc(f, whole: ^Fn_Info, slots: []^Expr, skip := "") {
	if whole == nil do return
	for p, i in f.params {
		if i >= len(slots) || slots[i] == nil || prune(p.type).kind != .Param || p.name == skip do continue
		given := prune(slots[i].type)
		if given == nil || given.kind == .Poison do continue
		at := -1
		for w, j in whole.params do if w.name == p.name do at = j
		if at < 0 do continue
		// Held to it without being changed to fit, since the code made for these types does any wrapping: a value for a column that can
		// be NULL may or may not be optional.
		want := prune(whole.params[at].type)
		if given.kind == .Named && given.info.is_prelude && given.info.name == "FieldChange" && len(given.args) == 1 {
			if hold_items(whole, p.name, want, given.args[0], slots[i]) do continue
			coerce(given.args[0], want, slots[i], "what this change sets", false)
			continue
		}
		if want.kind == .Named && want.info == option_info && !(given.kind == .Named && given.info == option_info) do want = want.args[0]
		if hold_items(whole, p.name, want, given, slots[i]) do continue
		coerce(given, want, slots[i], "this query parameter", false)
	}
}

// The `_items` of a query's function, which says what its arrays that take optional items hold, or nil for a query with none.
@(private = "file")
items_stub :: proc(f: ^Fn_Info) -> ^Fn_Info {
	if f == nil || !strings.has_prefix(f.name, "$sql_") do return nil
	base := f.name
	for suffix in ([]string{"_all", "_some"}) do if strings.has_suffix(base, suffix) do base = base[:len(base) - len(suffix)]
	stub_name := fmt.tprintf("%s_items", base)
	if f.owner != nil {
		if methods, has := f.pkg.db_methods[f.owner]; has do if stub := methods[stub_name] or_else nil; stub != nil do return stub
		return f.owner.methods[stub_name] or_else nil
	}
	return f.pkg.fns[stub_name] or_else nil
}

@(private = "file")
is_query_items :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t.kind == .Named && t.info == option_info && len(t.args) == 1 do t = prune(t.args[0])
	return t.kind == .Named && t.info == list_info && len(t.args) == 1 && prune(t.args[0]).kind == .Param
}

// A query's array parameter that takes optional items, as `takes_items` in sql_lower.odin makes it, is a `List<$E1>`: here what it's given is
// held to the `List<T>` of the query's `_items`, and a `List<T?>` fits it too, its `None`s sent as NULL elements. False for any other parameter.
@(private = "file")
hold_items :: proc(f: ^Fn_Info, name: string, declared, given: ^Type, at: ^Expr) -> bool {
	if f == nil || !strings.has_prefix(f.name, "$sql_") do return false
	if !is_query_items(declared) do return false
	stub := items_stub(f)
	if stub == nil do return false
	want: ^Type
	for p in stub.params do if p.name == name do want = p.type
	if want == nil do return false
	g, w := prune(given), prune(want)
	if g.kind == .Poison do return true
	// A whole list that can be missing: what's in it is held as what's in one that can't.
	if w.kind == .Named && w.info == option_info {
		w = prune(w.args[0])
		if g.kind == .Named && g.info == option_info do g = prune(g.args[0])
	}
	if g.kind == .Named && g.info == list_info && len(g.args) == 1 && w.kind == .Named && w.info == list_info && len(w.args) == 1 {
		item := prune(g.args[0])
		// `[None, None]` says nothing more of what's in it, which the column does.
		if item.kind == .Named && item.info == option_info && len(item.args) == 1 && (types_equal(item.args[0], w.args[0]) || prune(item.args[0]).kind == .Var && unify(item.args[0], w.args[0])) do return true
		if types_equal(item, w.args[0]) || item.kind == .Var && unify(item, w.args[0]) do return true
	}
	coerce(given, want, at, "this query parameter", false)
	return true
}

// `pub alias Duration = Duration` in a library: its name for a prelude type, so `time.Duration` is the prelude's own.
prelude_alias :: proc(d: ^Type_Decl) -> ^Named_Info {
	if d.kind != .Alias || d.target == nil || c.prelude == nil do return nil
	name, is_name := d.target.v.(Type_Name)
	if !is_name || len(name.parts) != 1 || name.parts[0] != d.name || len(name.args) > 0 || len(d.params) > 0 do return nil
	return c.prelude.types[d.name] or_else nil
}

enter_package :: proc(pkg: ^Package) -> (^Package, ^Source_File) {
	saved_pkg, saved_file := c.pkg, c.file
	c.pkg, c.file = pkg, pkg.file
	return saved_pkg, saved_file
}

make_set :: proc(members: []^Type) -> ^Type {
	flat := make([dynamic]^Type)
	add :: proc(flat: ^[dynamic]^Type, t: ^Type) {
		t := prune(t)
		if t.kind == .Set {
			for m in type_members(t) do add(flat, m)
			return
		}
		if t.kind == .Never do return
		for existing in flat {
			if types_equal(existing, t) do return
		}
		append(flat, t)
	}
	for m in members do add(&flat, m)
	if len(flat) == 0 do return t_never
	if len(flat) == 1 do return flat[0]
	t := new(Type)
	t.kind = .Set
	type_extra_mut(t).members = flat[:]
	return t
}

@(private = "file")
is_constant :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit:
		return true
	case String_Lit:
		return len(v.parts) == 0
	case Unary:
		return is_constant(v.value)
	case Binary:
		return is_constant(v.left) && is_constant(v.right)
	case Ident:
		b, is_const := const_in_scope(v.name, e.pos, e.end, true)
		return is_const && b.at_start == nil || v.name == "None"
	case List_Lit:
		for item in v.items {
			if !is_constant(item) do return false
		}
		return true
	case Record_Lit:
		for field in v.fields {
			if !is_constant(field.value) do return false
		}
		return true
	case Dot_Name:
		return true
	case Field_Expr:
		// `Color.Red` or `math.PI`, once whatever it names has been declared.
		if pkg := package_named_by(v.base, true); pkg != nil do return is_public_const(pkg, v.name) && pkg.consts[v.name].at_start == nil
		info, is_type := type_named_by(v.base)
		if !is_type do return false
		if b, ok := info.consts[v.name]; ok do return b.at_start == nil
		for variant in info.variants {
			if variant.name == v.name do return true
		}
		return false
	case Call:
		// `.Sans(13)`, `Some(1)` or `Email("x")`, but not a function call. The checker's own answer comes from `literal_data_problem`.
		if call_trailing(v) != nil do return false
		#partial switch callee in v.callee.v {
		case Ident:
			_, is_fn := fn_in_scope(callee.name, v.callee.pos, v.callee.end, true)
			if is_fn || !('A' <= callee.name[0] && callee.name[0] <= 'Z') do return false
		case Field_Expr:
			// `Shape.Circle(1)` or `pkg.Email("x")`, but not a method, which is worked out at start.
			if pkg := package_named_by(callee.base, true); pkg != nil {
				if callee.name not_in pkg.types do return false
			} else if info, is_type := type_named_by(callee.base); is_type {
				if callee.name in info.methods do return false
			} else {
				return false
			}
		case Dot_Name:
		case:
			return false
		}
		for arg in v.args {
			if !is_constant(arg.value) do return false
		}
		return true
	}
	return false
}

// Whether a constant is a value to build once and share, rather than a number or string written out wherever it's used.
is_literal_data :: proc(e: ^Expr) -> bool {
	#partial switch _ in e.v {
	case List_Lit, Record_Lit, Call:
		return true
	}
	return false
}

// The part of a constant that can't be laid out in memory before the program starts, or nil: the checks left once types are known. `want` is the type
// it's laid out as. A value that would need converting to be one, such as a record where an interface is expected, can't be laid out either.
@(private = "file")
literal_data_problem :: proc(e: ^Expr, want: ^Type) -> ^Expr {
	if !laid_out_as(e.type, want) do return e
	inside := prune(want)
	if inside.kind != .Named && inside.kind != .Variant do inside = nil
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, String_Lit, Dot_Name:
		return nil
	case Unary:
		if _, is_int := v.value.v.(Int_Lit); is_int && v.op == .Neg do return nil
		if _, is_float := v.value.v.(Float_Lit); is_float && v.op == .Neg do return nil
	case Ident, Field_Expr:
		#partial switch res in e.res {
		case Res_Unit:
			return nil
		case Res_Const:
			if res.binding.const_value == nil do return nil // already reported
			if is_literal_data(res.binding.const_value) do return nil
			return literal_data_problem(res.binding.const_value, res.binding.type) != nil ? e : nil
		}
	case List_Lit:
		if inside == nil || len(inside.args) != 1 do return e
		for item in v.items {
			if problem := literal_data_problem(item, inside.args[0]); problem != nil do return problem
		}
		return nil
	case Record_Lit:
		res, is_record := e.res.(Res_Record)
		if inside == nil || !is_record || v.asks do return e // what a rule asked when the program runs gives is a `Result`
		declared := res.variant >= 0 ? res.info.variants[res.variant].fields : res.info.fields
		for field in v.fields {
			for f in declared {
				if f.name != field.name do continue
				if problem := literal_data_problem(field.value, subst(f.type, inside.info.params, inside.args)); problem != nil do return field.from_default ? e : problem
			}
		}
		return nil
	case Call:
		#partial switch res in e.res {
		case Res_Variant_Call:
			if inside == nil do return e
			for slot, i in res.slots {
				if slot != nil && literal_data_problem(slot, subst(res.info.variants[res.index].payload[i], inside.info.params, inside.args)) != nil do return slot
			}
			return nil
		case Res_Conversion:
			if res.info.kind != .Prim do return literal_data_problem(v.args[0].value, v.args[0].value.type)
		}
	}
	return e
}

// Whether a value of type `got` is already a `want` in memory, so it can be laid out as one. A variant is its union; anything else has to be the
// same type. Where it isn't, such as a record where an interface is expected, the code generator would convert it.
@(private = "file")
laid_out_as :: proc(got, want: ^Type) -> bool {
	g, w := prune(got), prune(want)
	if g == nil || w == nil || g.kind == .Poison || w.kind == .Poison do return true // already said
	if g.kind == .Variant || w.kind == .Variant {
		if (g.kind != .Variant && g.kind != .Named) || (w.kind != .Variant && w.kind != .Named) || g.info != w.info || len(g.args) != len(w.args) do return false
		for a, i in g.args {
			if !types_equal(a, w.args[i]) do return false
		}
		return true
	}
	return types_equal(g, w)
}

// The type of a number literal when nothing else says, or the type itself for anything else.
@(private = "file")
as_written :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if t.kind == .Var && t.literal != .None do return t.literal == .Int ? t_int : t_float
	return t
}

// A constant has one type wherever it's used, so a number in it has to settle now.
settle_literals :: proc(t: ^Type) {
	t := prune(t)
	if t.kind == .Var && t.literal != .None do unify(t, t.literal == .Int ? t_int : t_float)
	if t.kind == .Named || t.kind == .Variant {
		for a in t.args do settle_literals(a)
	}
}

@(private = "file")
check_const :: proc(d: ^Const_Decl) {
	declared: ^Type
	saved_test := c.declaring_test
	c.declaring_test = d.is_test
	if d.type != nil do declared = resolve_type(d.type, nil)
	c.declaring_test = saved_test
	body := Body {
		name = d.name,
		ret  = t_void,
		only_tests = d.is_test,
	}
	scope := Scope{}
	c.body, c.scope = &body, &scope
	c.in_constant = true
	errors_before := len(c.file.diagnostics)
	saved_paths, saved_again, saved_made := c.open_paths, c.can_pass_again, c.made_into
	c.open_paths, c.can_pass_again = make([dynamic]^Expr), false
	defer c.can_pass_again, c.made_into = saved_again, saved_made
	// What it makes an interface's value is made at start, if it's worked out then.
	c.made_into = &d.made
	t := check_expr(d.value, declared)
	c.in_constant = false
	if declared != nil do coerce(t, declared, d.value)
	settle_open_paths()
	c.open_paths = saved_paths
	c.body, c.scope = nil, nil
	binding := new(Binding)
	binding.name, binding.pos, binding.end = d.name, d.pos, d.end
	binding.type = declared != nil ? declared : t
	binding.const_value = d.value
	declare_const(d, binding)
	if has_unknown(binding.type) {
		error(d.pos, d.end, fmt.tprintf("can't infer the type of `%s`", d.name), fmt.tprintf("Write it: `let %s: ... = ...`.", d.name))
		return
	}
	if d.is_pub && d.type == nil {
		if name := private_type_in(binding.type); name != "" {
			error(d.pos, d.end, fmt.tprintf("`pub let %s` uses the private type `%s`", d.name, name), fmt.tprintf("Write `pub type %s`, or take `pub` off what uses it. Other packages can't name a private type.", name))
		}
	}
	// A number or string where an interface goes is converted (a number into a box), so it's made at start, as a record is.
	if !is_literal_data(d.value) && len(c.file.diagnostics) == errors_before && !laid_out_as(d.value.type, binding.type) && prune(binding.type).kind == .Named && prune(binding.type).info.kind == .Interface {
		binding.const_value, binding.at_start, binding.start_state = nil, d, .Done
		finish_started_let(binding)
		return
	}
	if !is_literal_data(d.value) do return
	settle_literals(binding.type)
	if !is_shareable(binding.type) {
		error(d.value.pos, d.value.end, fmt.tprintf("`%s` would be shared by the whole program, and `%s` can change", d.name, type_name(binding.type)), top_level_help(d.name, binding.type))
		return
	}
	// What can't be laid out before the program starts, such as `[1 + 2]` or a default that calls something, is worked out at start instead.
	// One that's already wrong is left as it is.
	if len(c.file.diagnostics) == errors_before && literal_data_problem(d.value, binding.type) != nil {
		binding.const_value, binding.at_start, binding.start_state = nil, d, .Done
		finish_started_let(binding)
	}
}

// The value of a top-level `let` that isn't a constant, worked out once before `main`. It can be anything and call anything, except
// `try`, which would have nowhere to return to. It's checked with the package's functions, or earlier when one of them uses it.
check_started_let :: proc(b: ^Binding) {
	if b.start_state != .Unchecked do return
	b.start_state = .Checking
	d := b.at_start
	saved_body, saved_scope, saved_depth, saved_constant := c.body, c.scope, c.lambda_depth, c.in_constant
	saved_lets, saved_params, saved_frames, saved_component := c.lets, c.type_params, lambda_frames, c.in_component
	saved_paths, saved_made := c.open_paths, c.made_into
	defer c.open_paths, c.made_into = saved_paths, saved_made
	c.made_into = &d.made
	body := Body {
		name        = d.name,
		ret         = t_void,
		started_let = d.name,
		test_code   = d.is_test,
		only_tests  = d.is_test,
	}
	scope := Scope{}
	c.body, c.scope, c.lambda_depth, c.in_constant = &body, &scope, 0, false
	c.lets, c.type_params, lambda_frames, c.in_component = make([dynamic]^Binding), nil, nil, false
	c.open_paths = make([dynamic]^Expr)
	saved_again := c.can_pass_again
	c.can_pass_again = false
	defer c.can_pass_again = saved_again
	errors_before := len(c.file.diagnostics)
	t := check_expr(d.value, b.type)
	if b.type != nil {
		coerce(t, b.type, d.value)
	} else {
		b.type = t
	}
	finish_lets()
	c.body, c.scope, c.lambda_depth, c.in_constant = saved_body, saved_scope, saved_depth, saved_constant
	c.lets, c.type_params, lambda_frames, c.in_component = saved_lets, saved_params, saved_frames, saved_component
	b.start_state = .Done
	// An error in it can leave it with no value, which isn't another mistake.
	if len(c.file.diagnostics) > errors_before && prune(b.type).kind == .Never do b.type = t_poison
	finish_started_let(b)
}

// A constant's type, where it's used. One worked out at start may not have been checked yet; if it's being checked now, it uses itself.
const_type :: proc(b: ^Binding, e: ^Expr) -> ^Type {
	if b.at_start != nil && b.start_state == .Unchecked do check_started_let(b)
	if b.type != nil do return b.type
	error(e.pos, e.end, fmt.tprintf("the type of `%s` depends on itself, so it can't be inferred", b.name), fmt.tprintf("Write it: `let %s: ... = ...`.", b.name))
	b.type = t_poison
	return t_poison
}

// What a top-level `let` worked out at start can be: anything every thread can read at once without a lock or a count, since it's made
// immortal once made. So nothing that changes, and no way to reach state that does.
@(private = "file")
finish_started_let :: proc(b: ^Binding) {
	d := b.at_start
	c.started_lets += 1
	t := prune(b.type)
	switch {
	case t.kind == .Poison:
	case d.extern_const != nil: // what a C constant can be is its declaration's to say: see check_extern_signature
	case has_unknown(t):
		error(d.pos, d.end, fmt.tprintf("can't infer the type of `%s`", d.name), fmt.tprintf("Write it: `let %s: ... = ...`.", d.name))
	case t.kind == .Void || t.kind == .Never:
		error(d.value.pos, d.value.end, fmt.tprintf("this returns nothing, so `%s` would hold nothing", d.name), "Call it at the start of `main` instead. A top-level `let` is a value, made once before `main` if anything uses it.")
	case !holds_only_values(t):
		error(d.value.pos, d.value.end, fmt.tprintf("`%s` would be shared by the whole program, and `%s` can change", d.name, type_name(t)), top_level_help(d.name, t))
	case d.is_pub && d.type == nil:
		problem := error(d.pos, d.end, fmt.tprintf("`pub let %s` needs its type written", d.name), fmt.tprintf("Write `: %s` after the name. Public signatures are written out, so a package can be checked on its own.", type_name(t)))
		if can_be_spelled(t) do fixed(problem, d.end, d.end, fmt.tprintf(": %s", type_name(t)))
	}
}

// Whether a value of this type can be read by every thread at once, forever: nothing in it can change, and none of it reaches what can,
// as an `Atom` or a connection does.
@(private = "file")
holds_only_values :: proc(t: ^Type) -> bool {
	return shareable(t, .Forever)
}

// What to write instead, named after the constant: `FIXTURE_TABLES` would be `fn fixtureTables()`.
@(private = "file")
top_level_help :: proc(name: string, t: ^Type) -> string {
	// A `TaskLocal` is found again only by being the same one, so a function making a new one each time would never see what `holding` set.
	if held := prune(t); held.kind == .Named && held.info.name == "TaskLocal" && len(held.args) == 1 {
		return fmt.tprintf("Hold something that can't change, as `TaskLocal<List<int>>` does, or pass a `%s` to what needs it instead. A `TaskLocal` has to be a top-level `let`, as it's found again by being the same one.", type_name(held.args[0]))
	}
	b := strings.builder_make(context.temp_allocator)
	upper := false
	for ch, i in name {
		switch {
		case ch == '_' && i > 0:
			upper = true
		case upper:
			strings.write_rune(&b, unicode.to_upper(ch))
			upper = false
		case:
			strings.write_rune(&b, unicode.to_lower(ch) if strings.to_upper(name, context.temp_allocator) == name else ch)
		}
	}
	return fmt.tprintf("Make it in `main` and pass it to what needs it, or write `fn %s(): %s {{ return ... }}` to make a new one each time. Every thread reads a top-level `let`, so it can only hold what can't change.", strings.to_string(b), type_name(t))
}

@(private = "file")
declare_const :: proc(d: ^Const_Decl, binding: ^Binding) {
	binding.is_pub, binding.is_test, binding.pkg = d.is_pub, d.is_test, c.pkg
	if d.owner == "" {
		c.pkg.consts[d.name] = binding
		return
	}
	info, ok := c.pkg.types[d.owner]
	if !ok do info, ok = c.prelude.types[d.owner]
	if !ok {
		error(d.pos, d.end, fmt.tprintf("there's no type called `%s`", d.owner))
	} else if info.is_prelude && !c.in_prelude {
		error(d.pos, d.end, fmt.tprintf("can't add constants to `%s` here, because it belongs to the prelude", d.owner))
	} else if is_alias(info) {
		alias_owns(info, d.pos, d.pos.offset + len(d.owner), "let", d.name)
	} else {
		if d.name in info.consts do error(d.pos, d.end, fmt.tprintf("`%s` already has a constant called `%s`", d.owner, d.name))
		info.consts[d.name] = binding
	}
}

// Whether two types are already the same, with no inference.
types_equal :: #force_inline proc(a, b: ^Type) -> bool {
	if a == b do return true
	a, b := prune(a), prune(b)
	if a == b do return true
	if a.kind != b.kind do return false
	switch a.kind {
	case .Poison, .Never, .Void:
		return true
	case .Prim:
		return a.prim == b.prim
	case .Param, .Var:
		return false
	case .Named, .Variant:
		if a.info != b.info || len(a.args) != len(b.args) do return false
		if a.kind == .Variant && a.variant != b.variant do return false
		if len(a.args) == 0 do return true
	case .Fn, .Set:
	}
	return equal_children(a, b)
}

@(private = "file")
equal_children :: #force_no_inline proc(a, b: ^Type) -> bool {
	#partial switch a.kind {
	case .Named, .Variant:
		for x, i in a.args do if !types_equal(x, b.args[i]) do return false
		return true
	case .Fn:
		if len(a.params) != len(b.params) || !types_equal(a.ret, b.ret) do return false
		for x, i in a.params {
			if !types_equal(x, b.params[i]) do return false
		}
		return true
	case .Set:
		if len(type_members(a)) != len(type_members(b)) do return false
		for x in type_members(a) {
			found := false
			for y in type_members(b) do found = found || types_equal(x, y)
			if !found do return false
		}
		return true
	}
	return false
}

@(private = "file")
occurs :: proc(v, t: ^Type) -> bool {
	t := prune(t)
	if t == v do return true
	#partial switch t.kind {
	case .Named, .Variant:
		for a in t.args {
			if occurs(v, a) do return true
		}
	case .Fn:
		for a in t.params {
			if occurs(v, a) do return true
		}
		return occurs(v, t.ret)
	case .Set:
		for a in type_members(t) {
			if occurs(v, a) do return true
		}
	}
	return false
}

@(private = "file")
bind_var :: proc(v, t: ^Type) -> bool {
	t := t
	if v.literal != .None {
		if t.kind == .Var {
			// Merging a literal with a plain unknown keeps it a literal.
			if t.literal == .None {
				t.bound = v
				return true
			}
			if t.literal != v.literal do return false
			v.bound = t
			return true
		}
		// `var sum: T = 0` in a `T: Arithmetic`: a zero of whatever `T` turns out to be.
		if t.kind == .Param && v.literal == .Int && is_arithmetic(t) {
			v.bound = t
			return true
		}
		if t.kind != .Prim do return false
		switch v.literal {
		case .Int: if !is_int_prim(t.prim) do return false
		case .Float: if !takes_float_literal(t.prim) do return false
		case .None:
		}
	}
	if occurs(v, t) do return false
	if v.widens && t.kind == .Var do t.widens = true
	v.bound = t
	return true
}

// Makes two types the same, working out unknowns along the way. Reports nothing: callers know how to explain a mismatch.
unify :: proc(a, b: ^Type) -> bool {
	a, b := prune(a), prune(b)
	if a == b do return true
	if a.kind == .Poison || b.kind == .Poison do return true
	if a.kind == .Var do return bind_var(a, b)
	if b.kind == .Var do return bind_var(b, a)
	if a.kind != b.kind do return false
	switch a.kind {
	case .Poison, .Never, .Void:
		return true
	case .Prim:
		return a.prim == b.prim
	case .Param, .Var:
		return false
	case .Named, .Variant:
		if a.info != b.info || len(a.args) != len(b.args) do return false
		if a.kind == .Variant && a.variant != b.variant do return false
		for x, i in a.args {
			if !unify(x, b.args[i]) do return false
		}
		return true
	case .Fn:
		if len(a.params) != len(b.params) do return false
		for x, i in a.params {
			if !unify(x, b.params[i]) do return false
		}
		return unify(a.ret, b.ret)
	case .Set:
		return types_equal(a, b)
	}
	return false
}

// What a value settles an unknown as. The first item put in a collection of unknown type doesn't make it hold only that variant,
// any more than `var x = Order.Draft { ... }` does. Asking for that takes an annotation, which goes through `unify`.
@(private = "file")
settled_as :: proc(got, want: ^Type) -> ^Type {
	got, want := prune(got), prune(want)
	if want.kind == .Var && want.widens && got.kind == .Variant do return named_type(got.info, got.args)
	return got
}

// Whether a value of type `got` can be used where `want` is expected, including the widening the language allows.
assignable :: proc(got, want: ^Type) -> bool {
	got, want := prune(got), prune(want)
	if got == want || got.kind == .Poison || want.kind == .Poison || got.kind == .Never do return true
	// `Orders` is a `Db`, so a library can be handed one; it's the same connection in memory.
	if got.kind == .Named && want.kind == .Named && got.info.database != nil && got.info.database == want.info do return true
	// A number literal where a union goes is the first member it can be.
	if got.kind == .Var && got.literal != .None && want.kind == .Set {
		for m in type_members(want) {
			if unify(got, m) do return true
		}
		return false
	}
	// A number literal where an interface goes is an `int` or a `float`, if that implements it, and is boxed.
	if got.kind == .Var && got.literal != .None && want.kind == .Named && want.info.kind == .Interface {
		return implements(as_written(got), want) == "" && unify(got, as_written(got))
	}
	if got.kind == .Var || want.kind == .Var do return unify(settled_as(got, want), want)

	// `Order.Paid` is an `Order`.
	if got.kind == .Variant && want.kind == .Named && got.info == want.info {
		return unify_args(got.args, want.args)
	}

	// `A` and `A | B` both fit in `A | B | C`.
	if want.kind == .Set {
		if got.kind == .Set {
			for m in type_members(got) {
				if !assignable(m, want) do return false
			}
			return true
		}
		for m in type_members(want) {
			if types_equal(got, m) do return true
		}
		// What has an unknown in it, as `None` and `[]` do, is the one member it can be. With two, which is meant can't be told.
		if len(members_it_could_be(got, want)) > 1 && has_open_var(got) do return false
		for m in type_members(want) {
			if (got.kind != .Named || m.kind != .Named || got.info == m.info) && same_shape(got, m) && unifiable(got, m) && unify(got, m) do return true
		}
		// A variant is also its union, if that's what's in the set.
		if got.kind == .Variant {
			for m in type_members(want) {
				if m.kind == .Named && m.info == got.info do return unify_args(got.args, m.args)
			}
		}
		return false
	}

	// `Result<T, A>` fits in `Result<T, A | B>`.
	if got.kind == .Named && want.kind == .Named && got.info == want.info && got.info == result_info {
		return unify(got.args[0], want.args[0]) && assignable(got.args[1], want.args[1])
	}

	if want.kind == .Named && want.info.kind == .Interface do return implements(got, want) == ""

	// What gives a value where nothing is wanted, or never returns where a value is, is called through a closure that calls it as what it is,
	// as its function gives something else.
	if got.kind == .Fn && want.kind == .Fn {
		if len(got.params) != len(want.params) do return false
		for p, i in got.params {
			if !unify(p, want.params[i]) do return false
		}
		if prune(want.ret).kind != .Void {
			if !assignable(got.ret, want.ret) do return false
			// A union or a wider error set is laid out differently, so what this returned would be read wrong. Nothing here converts it.
			if !same_layout(got.ret, want.ret) do return false
		}
		if !want.mutable do got.went_plain = true
		return !got.mutable || want.mutable
	}

	return unify(got, want)
}

// The members of a union that a value of `got` could become, by unknowns in it being worked out.
@(private = "file")
members_it_could_be :: proc(got, want: ^Type) -> []^Type {
	got, want := prune(got), prune(want)
	found := make([dynamic]^Type, context.temp_allocator)
	for m in type_members(want) {
		pm := prune(m)
		if (got.kind != .Named || pm.kind != .Named || got.info == pm.info) && same_shape(got, pm) && unifiable(got, pm) do append(&found, m)
	}
	return found[:]
}

// The members of a union that a value like this one could have been made as, had what it was made of been widened to fit: `Some(n)`, where
// `n` is an `N`, could have been an `(N | int)?` and an `(N | string)?`. Several mean which was meant has to be written.
@(private = "file")
ambiguous_members :: proc(got, want: ^Type) -> []^Type {
	got, want := prune(got), prune(want)
	if want.kind != .Set do return nil
	if has_open_var(got) {
		if could_be := members_it_could_be(got, want); len(could_be) > 1 do return could_be
	}
	widens_into :: proc(got, want: ^Type, depth: int) -> bool {
		got, want := prune(got), prune(want)
		if depth > 16 || could_assign(got, want) do return true
		if want.kind == .Set {
			for m in type_members(want) do if widens_into(got, m, depth + 1) do return true
			return false
		}
		if got.kind == .Named && want.kind == .Named && got.info == want.info && len(got.args) == len(want.args) {
			for a, i in got.args do if !widens_into(a, want.args[i], depth + 1) do return false
			return true
		}
		return want.kind == .Named && want.info == option_info && lifts_into_option(got, want) && widens_into(got, want.args[0], depth + 1)
	}
	found := make([dynamic]^Type, context.temp_allocator)
	for m in type_members(want) do if widens_into(got, m, 0) do append(&found, m)
	return found[:]
}

@(private = "file")
same_layout :: proc(got, want: ^Type) -> bool {
	g, w := prune(got), prune(want)
	if g.kind == .Var || w.kind == .Var || g.kind == .Never || g.kind == .Poison || w.kind == .Poison do return true
	if g.kind == .Variant && w.kind == .Named && g.info == w.info do return true
	return types_equal(g, w)
}

@(private = "file")
same_shape :: proc(a, b: ^Type) -> bool {
	a, b := prune(a), prune(b)
	return a.kind == b.kind
}

@(private = "file")
unify_args :: proc(a, b: []^Type) -> bool {
	if len(a) != len(b) do return false
	for x, i in a {
		if !unify(x, b[i]) do return false
	}
	return true
}

// What to say when two values that don't join both implement interfaces. Which interface to hold them as can't be guessed (a later `.label()`
// would fail if `Shape` was picked), so it has to be written. This says how, with `%s` in `example` for the interface. It lists only the
// interfaces either one says it conforms to, and only those with methods, as `Marshal` is nothing to hold a value as.
@(private = "file")
shared_interface_help :: proc(a, b: ^Type, example: string) -> string {
	a, b := prune(a), prune(b)
	shared := make([dynamic]^Type, context.temp_allocator)
	for side in ([]^Type{a, b}) {
		if (side.kind != .Named && side.kind != .Variant) || side.info == nil do continue
		for target in side.info.conforms {
			iface := prune(target)
			if iface.kind != .Named || iface.info.iface_decl == nil || len(iface.info.iface_decl.methods) == 0 do continue
			if implements(a, iface) != "" || implements(b, iface) != "" do continue
			seen := false
			for s in shared do seen = seen || types_equal(s, iface)
			if !seen do append(&shared, iface)
		}
	}
	if len(shared) == 0 do return ""
	names := make([dynamic]string, context.temp_allocator)
	for s in shared do append(&names, fmt.tprintf("`%s`", type_name(s)))
	listed := names[0]
	if len(names) > 1 do listed = fmt.tprintf("%s and %s", strings.join(names[:len(names) - 1], ", ", context.temp_allocator), names[len(names) - 1])
	first := type_name(shared[0])
	if len(shared) == 1 do return fmt.tprintf("Both implement %s. Write that type: `%s`.", listed, fmt.tprintf(example, first))
	return fmt.tprintf("Both implement %s. Write which one it is, as in `%s`.", listed, fmt.tprintf(example, first))
}

// A parameter's default that a call through an interface can be given without knowing whose method it is: a whole number or `true` or `false`, written out.
is_default_literal :: proc(e: ^Expr) -> bool {
	if e == nil do return false
	#partial switch _ in e.v {
	case Int_Lit, Bool_Lit:
		return true
	}
	return false
}

// Why `t` doesn't implement the interface, or "" if it does. A type is one only if it says so, as in `type Square: Shape`, or the interface's
// own package lists it, as in `interface Shown for int`, and it has the methods. A primitive's value is boxed by the code generator.
implements :: proc(t, iface: ^Type, lacks: ^Lacks = nil) -> string {
	t, iface := prune(t), prune(iface)
	// A value of the interface itself matches only with the same type arguments, which also settles a `T` in what's wanted.
	if t.kind == .Named && t.info == iface.info {
		return unify_args(t.args, iface.args) ? "" : fmt.tprintf("it's a `%s`", type_name(t))
	}
	// A `T` bound by the interface has its methods. Whether what it turns out to be can be shared is asked where it's boxed, once that's known.
	if t.kind == .Param {
		if asks(t, iface) do return ""
		return fmt.tprintf("`%s` isn't declared `%s: %s`", t.name, t.name, bound_name(iface))
	}
	if reason := has_methods_of(t, iface, lacks); reason != "" do return reason
	if !says_it_is(t, iface) do return fmt.tprintf("`%s` isn't in `%s`'s declaration", type_name(iface), type_name(t))
	return ""
}

// `Marshal`, `Ord` and `Arithmetic`, which `satisfies` asks of a type by what it is, not by what it says.
@(private = "file")
is_bound_only :: proc(info: ^Named_Info) -> bool {
	return info != nil && (info == marshal_info || info == ord_info || info == arithmetic_info)
}

// Whether `t` says it's `iface`, in its own declaration, or is on the interface's list, as `int` is in `interface Shown for int`. A generic type
// on the list is listed with any type arguments.
says_it_is :: proc(t, iface: ^Type) -> bool {
	t, iface := prune(t), prune(iface)
	if iface.kind != .Named || iface.info.kind != .Interface || is_bound_only(iface.info) do return true
	if t.kind != .Named && t.kind != .Variant && t.kind != .Prim do return false
	if iface.info == shown_info && shown_by_shape(t.info) do return true
	for target in t.info.conforms {
		said := prune(target)
		if said.kind != .Named || said.info != iface.info do continue
		if len(said.args) != len(iface.args) do continue
		args := make([]^Type, len(said.args), context.temp_allocator)
		fits := true
		for a, i in said.args {
			args[i] = subst(a, t.info.params, t.args)
			fits = fits && unifiable(args[i], iface.args[i])
		}
		if fits && unify_args(args, iface.args) do return true
	}
	for listed in iface.info.listed {
		l := prune(listed)
		if l.kind == .Poison || l.info != t.info do continue
		// Written without its type arguments, it's listed with any.
		if l.kind == .Named && len(l.args) > 0 && raw_data(l.args) == raw_data(l.info.params) do return true
		whole := t.kind == .Variant ? named_type(t.info, t.args) : t
		if types_equal(l, whole) do return true
	}
	return false
}

// What to say when `t` has `iface`'s methods and doesn't say it's one, or nothing when that isn't what's wrong. The help says what to write:
// the declaration for a type of the program's own, and otherwise the interface's list or a type of one value around it.
undeclared :: proc(t, iface: ^Type) -> (message, help: string) {
	t, iface := prune(t), prune(iface)
	if iface.kind != .Named || iface.info.kind != .Interface || is_bound_only(iface.info) do return
	if t.kind != .Named && t.kind != .Variant && t.kind != .Prim do return
	if t.info == iface.info || has_methods_of(t, iface) != "" || says_it_is(t, iface) do return
	whole := t.kind == .Variant ? named_type(t.info, t.args) : t
	message = fmt.tprintf("`%s` has the methods of `%s`, but its declaration doesn't name it", type_name(whole), type_name(iface))
	if d := t.info.type_decl; d != nil && !t.info.is_prelude && t.info.pkg != nil && t.info.pkg.lib == nil {
		said := make([dynamic]string, context.temp_allocator)
		for target in t.info.conforms {
			// `: Marshal` is kept as `Marshal<void>`, and is written as it was.
			plain := prune(target)
			is_bare_marshal := plain.kind == .Named && plain.info == marshal_info && (len(plain.args) == 0 || prune(plain.args[0]).kind == .Void)
			append(&said, is_bare_marshal ? "Marshal" : type_name(target))
		}
		// Of its own parameters where it can be, as `Source<T>` for a `Cycle<T>` asked to be a `Source<int>` as a `Cycle<int>`.
		args := make([]^Type, len(iface.args), context.temp_allocator)
		for a, i in iface.args {
			args[i] = a
			for held, j in t.args do if j < len(t.info.params) && types_equal(a, held) do args[i] = t.info.params[j]
		}
		append(&said, type_name(named_type(iface.info, args)))
		params := ""
		if len(d.params) > 0 {
			names := make([dynamic]string, context.temp_allocator)
			for p in d.params do append(&names, p.name)
			params = fmt.tprintf("<%s>", strings.join(names[:], ", ", context.temp_allocator))
		}
		help = fmt.tprintf("Write `type %s%s: %s`. A type is only the interfaces it names.", d.name, params, strings.join(said[:], ", ", context.temp_allocator))
		return
	}
	if iface.info.pkg != nil && iface.info.pkg.lib == nil && !iface.info.is_prelude && len(iface.info.params) == 0 {
		help = fmt.tprintf("List it where `%s` is declared: `interface %s for %s`.", type_name(named_type(iface.info, iface.args)), iface.info.name, type_name(whole))
		return
	}
	help = fmt.tprintf("Wrap it in a type of one value that conforms, as `type Wrapped(%s): %s`, which gets its methods from what it holds.", type_name(whole), type_name(iface))
	return
}

// The types `has_methods_of` is asking about, and what of. A method that returns its own type where the interface says the interface, as
// `fn Counter.next(self): Counter` for `fn next(self): Step`, asks again whether `Counter` is a `Step`, which is taken to be so while it's
// being found out: whatever else it lacks is said by the first asking.
@(private = "file")
methods_asked: [32][2]^Type
@(private = "file")
methods_asked_count: int

// Why `t` doesn't have `iface`'s methods, or "" if it has them all, with what the interface asks of its own parameters. Whether it says it's one
// is `says_it_is`.
has_methods_of :: proc(t, iface: ^Type, lacks: ^Lacks = nil) -> string {
	t, iface := prune(t), prune(iface)
	if t.kind == .Named && t.info == iface.info do return implements(t, iface)
	if t.kind == .Param do return implements(t, iface)
	if t.kind != .Named && t.kind != .Variant && t.kind != .Prim do return fmt.tprintf("`%s` has no methods", type_name(t))
	for asked in methods_asked[:methods_asked_count] {
		if types_equal(asked[0], t) && types_equal(asked[1], iface) do return ""
	}
	// So many at once can only be a method that returns a bigger type each time, as `fn C.next(self): C<List<T>>` does.
	if methods_asked_count == len(methods_asked) do return fmt.tprintf("asking whether it's a `%s` asks it of a bigger type each time, without end", iface.info.name)
	methods_asked[methods_asked_count] = {t, iface}
	methods_asked_count += 1
	defer methods_asked_count -= 1
	return methods_of(t, iface, lacks)
}

// Why a type of an interface that says its types are `Marshal` isn't, or "". One that's declared has to say it, as `type NotFound: Marshal,
// http.HttpError`, explicitly, as what reaches a client is decided. One that can't say anything, as a type the interface lists, has to be one.
// Whether what it's made of can be written is asked where it says `Marshal`, as for any type.
@(private = "file")
unsaid_marshal :: proc(t, iface: ^Type) -> string {
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	whole := t.kind == .Variant ? named_type(t.info, t.args) : t
	if t.info.type_decl != nil && !t.info.is_prelude {
		if says_marshal(t.info.type_decl) == nil do return fmt.tprintf("it doesn't say it's `Marshal`, which `%s` is for, as in `type %s: Marshal, ...`", iface.info.name, t.info.name)
		// What it's made of was asked where it says so, but not what a generic one is given: `Box<fn(): int>` can't be written.
		return marshal_reason(whole, &seen, {.Write})
	}
	if reason := marshal_reason(whole, &seen, {.Write}); reason != "" do return fmt.tprintf("it can't be encoded, which `%s` asks of its types: %s", iface.info.name, reason)
	return ""
}

// What a reason `methods_of` gives is about, for the one who asked to say what to write: that the type has no method of that name, or that
// it lacks what only saying `Marshal` makes. Anything else is `Nothing`, as a reason about what a method takes, or one from asking it of another type.
Lacks :: enum {
	Nothing,
	Method,
	Marshal,
}

@(private = "file")
methods_of :: proc(t, iface: ^Type, lacks: ^Lacks = nil) -> string {
	if t.info.is_mutable && !iface.info.is_mutable {
		return fmt.tprintf("`%s` is a `mutable type`, and `%s` isn't a `mutable interface`, so it can't be shared safely", t.info.name, iface.info.name)
	}
	if !iface.info.is_mutable {
		if part, held := unshared_part(t); part != "" {
			h := prune(held)
			itself := h.kind == .Fn || (h.kind == .Named || h.kind == .Variant) && h.info.is_mutable
			return fmt.tprintf("%s, which %s, and `%s` isn't a `mutable interface`, so it can't be shared safely", part, itself ? "can change" : "has something in it that can change", iface.info.name)
		}
	}
	// `interface HttpError: Marshal` asks each of its types to say so itself, and a type the interface lists, which can't, to be one anyway.
	if iface.info.asks_marshal {
		if reason := unsaid_marshal(t, iface); reason != "" {
			if lacks != nil do lacks^ = .Marshal
			return reason
		}
	}
	names := make([dynamic]string, context.temp_allocator)
	for name in iface.info.methods do append(&names, name)
	slice.sort(names[:])
	for name in names {
		m := iface.info.methods[name]
		// What a held value is written with, which the interface made for itself, and which each type has as it has its writers.
		if m.decl.is_generated && is_wire_method(name) do continue
		own, ok := t.info.methods[name]
		// One the interface gives a default for is had: taken, by a type that says the interface, and through the interface for one it lists. A type
		// that says two interfaces with the method has been told to write it.
		if !ok && (name in iface.info.method_defaults || slice.contains((c.default_clashes[t.info] or_else nil)[:], name)) do continue
		// And one it took is the interface's own, so there's nothing to compare.
		if ok && own.taken != nil && prune(own.taken_as).info == iface.info do continue
		if !ok {
			if lacks != nil do lacks^ = .Method
			return fmt.tprintf("it has no method `%s`", name)
		}
		if own.has_self != m.has_self || len(own.params) < len(m.params) {
			return fmt.tprintf("its `%s` takes different parameters", name)
		}
		// More is fine if each has a default written out, as `int.toString`'s `radix: int = 10`, which a call through the interface is given.
		for p, i in own.params[len(m.params):] {
			if !p.has_default do return fmt.tprintf("its `%s` takes different parameters", name)
			if !is_default_literal(own.decl.args[len(m.params) + i].default) {
				return fmt.tprintf("its `%s` takes `%s`, whose default isn't a number or `true` or `false`, so a call through `%s` can't be given it", name, p.name, iface.info.name)
			}
		}
		// One that asks more of its type's `T`, as `fn Bag.size<T: Ord>(self)`, is only there for a `Bag` whose `T` has it. A `Bag<T>` as it's
		// declared is asked about where each one is made.
		for p in own.tparams {
			at, refines := slice.linear_search(own.owner_params, p)
			if !refines || at >= len(t.args) || at < len(t.info.params) && prune(t.args[at]) == t.info.params[at] do continue
			for b in type_constraints(p) {
				if reason := satisfies(t.args[at], subst(b, own.owner_params, t.args)); reason != "" {
					return fmt.tprintf("its `%s` is only there where its `%s` is `%s`, and %s", name, p.name, bound_name(b), reason)
				}
			}
		}
		// Its type parameters of its own are the interface's, in order, as a call through the interface gives them. It can't ask more of one than
		// the interface does, as that's all a caller is held to.
		from, to := own_params(own), t.args
		mine, theirs := own_tparams(own), own_tparams(m)
		if len(mine) != len(theirs) {
			count := len(mine) == 0 ? "no type parameters" : fmt.tprintf("%d type parameter%s", len(mine), len(mine) == 1 ? "" : "s")
			// `fn Boxed.one<T>` on a `Boxed<T>` names the type's `T` again, which isn't one of the method's own.
			again := ""
			if len(mine) < len(own.tparams) {
				for p in own.tparams do if !slice.contains(mine, p) {
					again = fmt.tprintf(", as its `%s` is `%s`'s own, named again", p.name, t.info.name)
					break
				}
			}
			return fmt.tprintf("its `%s` takes %s of its own where the interface says %d%s", name, count, len(theirs), again)
		}
		// The interface's, with what it says of its own parameters in terms of what it's of here, as `R: Conv<T>` is `R: Conv<string>` for a
		// `Src<string>`.
		iface_from, iface_to := iface.info.params, iface.args
		if len(mine) > 0 {
			given := make([]^Type, len(theirs), context.temp_allocator)
			for p, i in theirs do given[i] = type_clone(p^, context.temp_allocator)
			iface_from = slice.concatenate([][]^Type{iface.info.params, theirs}, context.temp_allocator)
			iface_to = slice.concatenate([][]^Type{iface.args, given}, context.temp_allocator)
			for p, i in theirs {
				if len(type_constraints(p)) == 0 do continue
				said := make([]^Type, len(type_constraints(p)), context.temp_allocator)
				for b, j in type_constraints(p) do said[j] = subst(b, iface_from, iface_to)
				type_extra_mut(given[i]).constraints = said
			}
			from = slice.concatenate([][]^Type{own_params(own), mine}, context.temp_allocator)
			to = slice.concatenate([][]^Type{t.args, given}, context.temp_allocator)
			for p, i in mine {
				next_bound: for b in type_constraints(p) {
					asked := subst(b, from, to)
					if reason := satisfies(given[i], asked); reason != "" {
						for have in type_constraints(given[i]) do if literal_settles(asked, have) do continue next_bound
						return fmt.tprintf("its `%s` asks for a `%s` that's `%s`, and the interface's doesn't: %s", name, p.name, bound_name(asked), reason)
					}
				}
				// A default is what a call that leaves the type out gets, through the interface as much as on the type.
				have_default, want_default := own.tdefaults[slice.linear_search(own.tparams, p) or_else 0], m.tdefaults[slice.linear_search(m.tparams, theirs[i]) or_else 0]
				if have_default != nil do have_default = subst(have_default, from, to)
				if want_default != nil do want_default = subst(want_default, iface_from, iface_to)
				if (have_default == nil) != (want_default == nil) || have_default != nil && !types_equal(have_default, want_default) {
					said :: proc(t: ^Type) -> string {return t == nil ? "no default" : fmt.tprintf("the default `%s`", type_name(t))}
					return fmt.tprintf("its `%s` gives `%s` %s where the interface gives %s", name, p.name, said(have_default), said(want_default))
				}
			}
		}
		for p, i in m.params {
			want := subst(p.type, iface_from, iface_to)
			have := subst(own.params[i].type, from, to)
			if !types_equal(have, want) && !literal_settles(have, want) {
				return fmt.tprintf("its `%s` takes `%s` where the interface says `%s`", name, type_name(have), type_name(want))
			}
		}
		want := subst(m.ret, iface_from, iface_to)
		// A written return type is enough. Checking the program's own body here could be too soon, as from a top-level `let` declared before
		// one the method reads. The prelude's and a library's are checked when something first reaches them, which this is.
		ret := own.ret
		if ret == nil || own.pkg == nil || own.pkg == c.prelude || own.pkg.lib != nil do ret = fn_return(own, Pos{}, 0)
		have := subst(ret, from, to)
		if !assignable(have, want) {
			return fmt.tprintf("its `%s` returns `%s` where the interface says `%s`", name, type_name(have), type_name(want))
		}
	}
	// What the interface asks of what it's of, as `interface Source<T: Ord>` does of its `T`. One that isn't known yet is asked once it is.
	for p, i in iface.info.params {
		if i >= len(iface.args) do break
		for b in type_constraints(p) {
			if reason := satisfies(iface.args[i], subst(b, iface.info.params, iface.args)); reason != "" {
				return fmt.tprintf("`%s` asks for a `%s` that's `%s`, and %s", iface.info.name, p.name, bound_name(b), reason)
			}
		}
	}
	return ""
}

// The first field or payload of `t` that can't go to another task, worded for an error, and its type. A value of an interface that isn't `mutable` can go anywhere a
// plain `fn` can, and its type there doesn't show what's in it, so what it holds has to be able to go there too.
unshared_part :: proc(t: ^Type) -> (part: string, held: ^Type) {
	t := prune(t)
	if t.kind != .Named && t.kind != .Variant do return "", nil
	if is_shareable(t) do return "", nil
	if t.info.kind == .Distinct && t.info.base != nil {
		base := subst(t.info.base, t.info.params, t.args)
		if !is_shareable(base) do return fmt.tprintf("it holds `%s`", type_name(base)), base
	}
	for f in t.info.fields {
		ft := subst(f.type, t.info.params, t.args)
		if !is_shareable(ft) do return fmt.tprintf("its field `%s` is `%s`", f.name, type_name(ft)), ft
	}
	for v in t.info.variants {
		for f in v.fields {
			ft := subst(f.type, t.info.params, t.args)
			if !is_shareable(ft) do return fmt.tprintf("`%s.%s`'s `%s` is `%s`", t.info.name, v.name, f.name, type_name(ft)), ft
		}
		for p in v.payload {
			pt := subst(p, t.info.params, t.args)
			if !is_shareable(pt) do return fmt.tprintf("`%s.%s` holds `%s`", t.info.name, v.name, type_name(pt)), pt
		}
	}
	for a in t.args {
		if !is_shareable(a) do return fmt.tprintf("it's of `%s`", type_name(a)), a
	}
	return "", nil
}

// What to suggest when a value can't be held as an interface because of what it holds.
interface_sharing_help :: proc(t, iface: ^Type) -> string {
	t, iface := prune(t), prune(iface)
	if iface.kind != .Named || iface.info.kind != .Interface || iface.info.is_mutable do return ""
	_, held := unshared_part(t)
	if held == nil do return ""
	h := prune(held)
	if h.kind == .Named && (h.info.name == "Db" && is_sql_pkg(h.info.pkg) || h.info.database != nil) {
		return fmt.tprintf("Hold a `Pool<%s>` instead and take a connection with `pool.use(db => ...)`, or declare `mutable interface %s`, whose values stay on one task.", type_name(h), iface.info.name)
	}
	return fmt.tprintf("Declare `mutable interface %s`, whose values stay on one task, or hold something that can't change.", iface.info.name)
}

// What to write for the methods an interface asks for and a type that says it's one doesn't have: each as the interface declares it, all of them
// at once, a generic one with its type parameters. A type that's also told to say `Marshal`, for an interface that asks for what that makes, is
// told of them in the same error. A method the interface declares with a type that's wrong is left out, as that's been said and there's nothing
// right to write for it yet. A type is named as the interface's own file would, with its package, which is the name it has in any file that
// imports that package, and a file that doesn't is told to by the error for the name.
@(private = "file")
missing_method_help :: proc(info: ^Named_Info, iface: ^Type, lacks: Lacks) -> string {
	if iface.kind != .Named || lacks == .Nothing do return ""
	names := make([dynamic]string, context.temp_allocator)
	next: for name, m in iface.info.methods {
		if name in info.methods || is_wire_method(name) || name in iface.info.method_defaults do continue
		if m.ret != nil && has_poison(m.ret) do continue
		for p in m.params do if has_poison(p.type) do continue next
		for p in own_tparams(m) {
			for b in type_constraints(p) do if has_poison(b) do continue next
		}
		for d in m.tdefaults do if d != nil && has_poison(d) do continue next
		// A bound that isn't a type is left out of what's asked of the parameter, so there are fewer than were written.
		if m.decl != nil do for p, i in m.decl.params do if i < len(m.tparams) && len(p.bounds) > len(type_constraints(m.tparams[i])) do continue next
		append(&names, name)
	}
	if len(names) == 0 do return ""
	slice.sort(names[:])
	b := strings.builder_make(context.temp_allocator)
	if lacks == .Marshal {
		strings.write_string(&b, "It has no ")
		for name, i in names do fmt.sbprintf(&b, "%s`%s`", i == 0 ? "" : i == len(names) - 1 ? " or " : ", ", name)
		strings.write_string(&b, " either: write ")
	} else {
		strings.write_string(&b, "Write ")
	}
	for name, i in names {
		fmt.sbprintf(&b, "%s`%s`", i == 0 ? "" : i == len(names) - 1 ? " and " : ", ", method_to_write(info, iface, name))
	}
	fmt.sbprintf(&b, ", which `%s` asks for.", iface.info.name)
	return strings.to_string(b)
}

// A method of `iface` as `info` would write it, for an error's help: `fn Square.area(self): float`.
@(private = "file")
method_to_write :: proc(info: ^Named_Info, iface: ^Type, name: string) -> string {
	{
		b := strings.builder_make(context.temp_allocator)
		m := iface.info.methods[name]
		fmt.sbprintf(&b, "fn %s.%s", info.name, name)
		// Its own type parameters, with what the interface asks of each and the default it gives, which the type's method has to match. One named
		// as a parameter of the type is, written on the type's method, the type's own, so it gets a letter that nothing here has.
		theirs := own_tparams(m)
		from := slice.concatenate([][]^Type{iface.info.params, theirs}, context.temp_allocator)
		to := slice.concatenate([][]^Type{iface.args, theirs}, context.temp_allocator)
		taken := make([dynamic]string, context.temp_allocator)
		for p in info.params do append(&taken, p.name)
		for p in theirs do append(&taken, p.name)
		for p, at in theirs {
			clashes := false
			for own in info.params do if own.name == p.name do clashes = true
			if !clashes do continue
			renamed := type_clone(p^, context.temp_allocator)
			for letter in "TUVWXYZABCDEFGHIJKLMNOPQRS" {
				name := fmt.tprintf("%c", letter)
				if slice.contains(taken[:], name) do continue
				renamed.name = name
				append(&taken, name)
				break
			}
			to[len(iface.args) + at] = renamed
		}
		for p, at in theirs {
			fmt.sbprintf(&b, "%s%s", at == 0 ? "<" : ", ", to[len(iface.args) + at].name)
			for bound, j in type_constraints(p) do fmt.sbprintf(&b, "%s%s", j == 0 ? ": " : " + ", bound_name(subst(bound, from, to)))
			if said, _ := slice.linear_search(m.tparams, p); m.tdefaults[said] != nil do fmt.sbprintf(&b, " = %s", type_name(subst(m.tdefaults[said], from, to)))
		}
		if len(theirs) > 0 do strings.write_string(&b, ">")
		strings.write_string(&b, "(")
		if m.has_self do strings.write_string(&b, "self")
		for p, at in m.params {
			if at > 0 || m.has_self do strings.write_string(&b, ", ")
			fmt.sbprintf(&b, "%s: %s", p.name, type_name(subst(p.type, from, to)))
		}
		strings.write_string(&b, ")")
		if m.ret != nil && prune(m.ret).kind != .Void do fmt.sbprintf(&b, ": %s", type_name(subst(m.ret, from, to)))
		return strings.to_string(b)
	}
}

@(private = "file")
check_conformance :: proc(info: ^Named_Info) {
	if info.is_prelude do return
	check_own_any_is_pub(info)
	// What it is of what it says, and `Ord` for one ordered by its `compare`, which `<` and a `T: Ord` reach from any package as they
	// would one that says so. One it isn't has been told so, and is told about what's `pub` once it is.
	is := make([dynamic]^Type, context.temp_allocator)
	if orders_itself(info) do append(&is, named_type(ord_info, nil))
	if shown_by_shape(info) do append(&is, named_type(shown_info, nil))
	for target in info.conforms {
		before := len(c.file.diagnostics)
		defer if len(c.file.diagnostics) == before do append(&is, target)
		if prune(target).kind == .Named && prune(target).info == marshal_info {
			check_marshal_conformance(info, prune(target))
			continue
		}
		args := make([]^Type, len(info.params))
		copy(args, info.params)
		// `type Quantity(int): Arithmetic` gets its base's arithmetic and order, so the base has to have them.
		if prune(target).kind == .Named && prune(target).info == arithmetic_info {
			if info.kind != .Distinct || info.base == nil || !is_numeric(info.base) {
				error(info.pos, info.end, fmt.tprintf("`%s` conforms to `Arithmetic`, but %s", info.name, info.kind == .Distinct && info.base != nil ? fmt.tprintf("it holds `%s`, which isn't a number", type_name(info.base)) : "it isn't a type of one value that holds a number"), "Wrap a number, as in `type Quantity(int): Arithmetic`, or take `Arithmetic` out.")
			}
			continue
		}
		if prune(target).kind == .Named && prune(target).info == ord_info {
			if !has_order(named_type(info, args)) do error(info.pos, info.end, fmt.tprintf("`%s` conforms to `Ord`, but has no order", info.name), "Give it a `compare(self, other): int` method.")
			continue
		}
		lacks: Lacks
		reason := implements(named_type(info, args), target, &lacks)
		renamed := strings.contains(reason, "'s own, named again")
		// Why it couldn't get a method from what it holds has been said, which is what's missing.
		if reason != "" && info in c.delegated && errors_within(info.pos, info.end) {
			before = -1
			continue
		}
		if reason != "" {
			help := interface_sharing_help(named_type(info, args), target)
			if renamed do help = fmt.tprintf("A method's type parameter named as one of `%s`'s is that one, the same for every call. Give the method's own another name, as `<R>`.", info.name)
			// A type of one value would have had them from what it holds, had that been one.
			if help == "" && info.kind == .Distinct && info.base != nil {
				if said, fix := undeclared(info.base, target); said != "" do help = fmt.tprintf("%s Then `%s` gets them from what it holds, which has them.", strings.trim_suffix(fix, " A type is only the interfaces it names."), info.name)
			}
			if help == "" do help = missing_method_help(info, prune(target), lacks)
			// The line to write, first, with what else is missing after it.
			if lacks == .Marshal && info.type_decl != nil do help = strings.trim_space(fmt.tprintf("Write `%s`. %s", declaration_saying_marshal(info), help))
			error(info.pos, info.end, fmt.tprintf("`%s` conforms to `%s`, but %s", info.name, type_name(target), strings.trim_prefix(reason, "it ")), help)
		}
	}
	check_fulfilling_is_pub(info, is[:])
}

@(private = "file")
fulfilling_conversions := []string{"marshal", "unmarshal"}
@(private = "file")
fulfilling_order := []string{"compare"}

// The methods of a type that make it the interface `iface` is: the interface's own, `marshal` and `unmarshal` for `Marshal<string>`, and `compare`
// for `Ord`. Plain `Marshal` and `Arithmetic` have none the type writes, nor has a `$` method the compiler declares on an interface.
fulfilling_names :: proc(iface: ^Type) -> []string {
	t := prune(iface)
	if t.kind != .Named || t.info == nil || t.info.kind != .Interface do return nil
	switch t.info {
	case marshal_info: return said_wire(t) != nil ? fulfilling_conversions : nil
	case ord_info: return fulfilling_order
	case arithmetic_info: return nil
	}
	d := t.info.iface_decl
	if d == nil do return nil
	names := make([dynamic]string, context.temp_allocator)
	for m in d.methods do if !strings.has_prefix(m.name, "$") do append(&names, m.name)
	return names[:]
}

// Whether a type has a `compare` of its own that orders it, as `order_method` finds one, which makes it `Ord` whether it says so or not.
@(private = "file")
orders_itself :: proc(info: ^Named_Info) -> bool {
	m, ok := info.methods["compare"]
	if !ok || m.owner != info || m.taken != nil || m.decl == nil || !m.has_self || len(m.params) != 1 do return false
	other := prune(m.params[0].type)
	if other.kind != .Named || other.info != info do return false
	ret := prune(fn_return(m, m.decl.pos, m.decl.end))
	return ret != nil && ret.kind == .Prim && ret.prim == .Int
}

// Whether a type has a `toString` of its own that `Shown` asks for, which makes it `Shown` whether it says so or not, as a `compare` makes
// one `Ord`. What a type of one value got from what it holds is `Shown` only if it says so.
shown_by_shape :: proc(info: ^Named_Info) -> bool {
	if info == nil || shown_info == nil || info == shown_info do return false
	m, ok := info.methods["toString"]
	if !ok || m.owner != info || m.taken != nil || !m.has_self do return false
	for p in m.params do if !p.has_default do return false
	ret := m.decl != nil ? prune(fn_return(m, m.decl.pos, m.decl.end)) : prune(m.ret)
	return ret != nil && ret.kind == .Prim && ret.prim == .String
}

// What `Marshal<W>` says its types are sent as, `W`, or nil for plain `Marshal` and any other interface.
said_wire :: proc(iface: ^Type) -> ^Type {
	t := prune(iface)
	if t.kind != .Named || t.info != marshal_info || len(t.args) == 0 || prune(t.args[0]).kind == .Void do return nil
	return t.args[0]
}

// What a public type does to be a public interface can be called through it from any package, so it says it can: each method that fulfils one
// is `pub`, as in Go. A default it took is public with it already (`taken_default`), and so is what a type of one value got from what it holds
// (`delegate_methods`). A private type is no package's but its own to name, and a private interface can only be called through in its own
// package, so neither asks anything.
@(private = "file")
check_fulfilling_is_pub :: proc(info: ^Named_Info, said: []^Type) {
	if !info.is_pub do return
	told := make(map[string]bool, context.temp_allocator)
	for target in said {
		iface := prune(target)
		if iface.kind != .Named || iface.info == nil || !iface.info.is_pub && !iface.info.is_prelude do continue
		for name in fulfilling_names(iface) {
			m, ok := info.methods[name]
			if !ok || name in told || m.owner != info || m.taken != nil || m.decl == nil || m.decl.is_pub || m.decl.is_generated do continue
			told[name] = true
			said_as := type_name(iface)
			if iface.info == marshal_info do said_as = fmt.tprintf("Marshal<%s>", type_name(iface.args[0]))
			d := error(m.decl.pos, m.decl.end, fmt.tprintf("`%s.%s` is part of how `%s` is `%s`, so it has to be `pub`, as `%s` is", info.name, name, info.name, said_as, info.name), fmt.tprintf("Write `%spub fn %s.%s`. Any package can call it through `%s`.", m.decl.is_test ? "test " : "", info.name, name, said_as))
			if at := fn_keyword_before(c.file, m.decl.pos.offset); at >= 0 do fixed(d, at, at, "pub ")
		}
	}
}

// A type's own `any` is called by the prelude's `test.any`, which is another package's code, as a package of the program's own that made values
// would be. So it's `pub`, whether its type is or not, and this says so where it's written rather than where a test first asks for one.
@(private = "file")
check_own_any_is_pub :: proc(info: ^Named_Info) {
	has, wrong := own_any(info)
	if !has || wrong != "" do return
	m := info.methods["any"]
	if m == nil || m.owner != info || m.decl == nil || m.decl.is_pub || m.decl.is_generated do return
	d := error(m.decl.pos, m.decl.end, fmt.tprintf("`%s.any` is how `test.any` makes one, from the prelude, so it has to be `pub`", info.name), fmt.tprintf("Write `test pub fn %s.any`. `any` calls it as another package would.", info.name))
	if at := fn_keyword_before(c.file, m.decl.pos.offset); at >= 0 do fixed(d, at, at, "pub ")
}

// Where the `fn` of a function's declaration starts, given where its name does, or -1.
@(private = "file")
fn_keyword_before :: proc(file: ^Source_File, name_at: int) -> int {
	if file == nil || name_at > len(file.text) do return -1
	at := name_at
	for at > 0 && (file.text[at - 1] == ' ' || file.text[at - 1] == '\t') do at -= 1
	if at < 2 || file.text[at - 2:at] != "fn" do return -1
	if at > 2 && !strings.contains_rune(" \t\n\r", rune(file.text[at - 3])) do return -1
	return at - 2
}

// What `interface Sent: Marshal` says: that every type that says `Sent` says `Marshal` too, which `methods_of` asks of each, and so that a value
// held as `Sent` can be written as what it holds is. Only `Marshal` can be asked, and only as itself: what each type is sent as is its own to say.
// A value held as one is written through its table, which gets the two methods a held value is written with, made here: `__marshal` for the tree,
// which the plain writer goes through too, and `__writeJsonSpelled` for a format's. Their names are the compiler's, so no file can write or call
// them, and `sloppy doc` and the rest don't show them. Each type's are found as its own writers are.
@(private = "file")
declare_wire_of :: proc(info: ^Named_Info, d: ^Interface_Decl) {
	said := false
	for te in d.asks {
		resolving_bound = true
		t := prune(resolve_type(te, info.params))
		resolving_bound = false
		if t.kind == .Poison do continue
		written := c.file != nil && te.pos.offset >= 0 && te.end <= len(c.file.text) && te.end > te.pos.offset ? c.file.text[te.pos.offset:te.end] : type_name(t)
		switch {
		case t.kind != .Named || t.info != marshal_info:
			error(te.pos, te.end, fmt.tprintf("only `Marshal` can be asked of the types that say `%s`, and `%s` isn't it", d.name, written), fmt.tprintf("Take `%s` out, and write it on each type that's one, as `type T: %s, %s`.", written, written, d.name))
		case len(t.args) > 0 && prune(t.args[0]).kind != .Void:
			error(te.pos, te.end, fmt.tprintf("`%s` can ask that its types are `Marshal`, but what each one is sent as is that type's to say", d.name), fmt.tprintf("Write `interface %s: Marshal`, and `: Marshal<%s>` on a type that's sent as that.", d.name, type_name(t.args[0])))
		case written_args(te):
			// `Marshal<void>` is `Marshal`, but saying so says what its types are sent as, which isn't the interface's to say.
			error(te.pos, te.end, fmt.tprintf("`%s` can ask that its types are `Marshal`, but what each one is sent as is that type's to say", d.name), fmt.tprintf("Write `interface %s: Marshal`.", d.name))
		case said:
			error(te.pos, te.end, fmt.tprintf("`%s` says `Marshal` twice", d.name), "Take one out.")
		case d.is_mutable:
			error(te.pos, te.end, fmt.tprintf("`%s` is a `mutable interface`, and a mutable type can't be encoded yet, so it can't ask that its types are `Marshal`", d.name), "Take `: Marshal` out, or `mutable`.")
			said = true
		case:
			said = true
			info.asks_marshal = true
		}
	}
	if !info.asks_marshal do return
	for m in parse_generated_methods(c.file, "interface Sent {\nfn $marshal(self): $Wire\nfn $writeJsonSpelled(self, out: $JsonOut)\n}\n", d.pos, d.end) {
		info.methods[m.name] = declare_fn(m, info, info.params)
	}
}

// Whether a type is written with type arguments, as `Marshal<void>` is.
@(private = "file")
written_args :: proc(te: ^Type_Expr) -> bool {
	name, is_name := te.v.(Type_Name)
	return is_name && len(name.args) > 0
}

// A type's declaration as far as `=`, saying `Marshal` first and then what it says now, as `type NotFound: Marshal, http.HttpError`.
@(private = "file")
declaration_saying_marshal :: proc(info: ^Named_Info) -> string {
	d := info.type_decl
	said := make([dynamic]string, context.temp_allocator)
	append(&said, "Marshal")
	for target in info.conforms do append(&said, type_name(target))
	params := ""
	if len(d.params) > 0 {
		names := make([dynamic]string, context.temp_allocator)
		for p in d.params do append(&names, p.name)
		params = fmt.tprintf("<%s>", strings.join(names[:], ", ", context.temp_allocator))
	}
	held := ""
	if d.kind == .Distinct && info.base != nil {
		held = d.held_name != "" ? fmt.tprintf("(%s: %s)", d.held_name, type_name(info.base)) : fmt.tprintf("(%s)", type_name(info.base))
	}
	return fmt.tprintf("type %s%s%s: %s", d.name, params, held, strings.join(said[:], ", ", context.temp_allocator))
}

// The types an interface's `for` lists, in the order written, with poison for one that's wrong, which has been reported. A generic type is listed
// with any type arguments, so it's written without them.
@(private = "file")
resolve_listed :: proc(info: ^Named_Info, d: ^Interface_Decl) -> []^Type {
	if len(info.params) > 0 {
		error(d.listed[0].pos, slice.last(d.listed).end, fmt.tprintf("`%s` has type parameters, so a list can't say which `%s` each type is", d.name, d.name), fmt.tprintf("Leave the list out, and write `: %s<...>` on each type that's one.", d.name))
		return nil
	}
	listed := make([]^Type, len(d.listed))
	for te, i in d.listed {
		listed[i] = t_poison
		named, is_name := te.v.(Type_Name)
		t := prune(resolve_type(te, nil, true))
		if t.kind == .Poison {
			resolve_type(te, nil) // to say what's wrong with it
			continue
		}
		switch {
		case t.kind == .Named && t.info == info:
			error(te.pos, te.end, fmt.tprintf("`%s` can't list itself", d.name))
			continue
		case t.kind == .Variant:
			error(te.pos, te.end, fmt.tprintf("`%s` is a variant, and only a whole type can be listed for `%s`", type_name(t), d.name), fmt.tprintf("List `%s`.", t.info.name))
			continue
		case t.kind != .Named && t.kind != .Prim:
			error(te.pos, te.end, fmt.tprintf("`%s` has no methods of its own, so it can't be listed as a `%s`", type_name(t), d.name))
			continue
		}
		// `List` alone is every `List`, and `List<int>` only that one.
		listed[i] = len(t.info.params) > 0 && is_name && len(named.args) == 0 ? named_type(t.info, t.info.params) : t
	}
	return listed
}

// Each type an interface lists has to have its methods, which is asked where the list is written.
@(private = "file")
check_listed :: proc(info: ^Named_Info) {
	d := info.iface_decl
	if d == nil || len(info.listed) != len(d.listed) do return
	iface := named_type(info, nil)
	for t, i in info.listed {
		if prune(t).kind == .Poison do continue
		if reason := has_methods_of(t, iface); reason != "" {
			error(d.listed[i].pos, d.listed[i].end, fmt.tprintf("`%s` is listed for `%s`, but %s", type_name(t), d.name, reason), interface_sharing_help(t, iface))
			continue
		}
		listed := prune(t)
		if listed.kind != .Named && listed.kind != .Variant || listed.info == nil || listed.info.is_prelude do continue
		// One of this package's, which it could have said it is: the same as if it had.
		if listed.info.pkg == c.pkg {
			check_fulfilling_is_pub(listed.info, {iface})
			continue
		}
		// Another package's, whose private method this package can't call, and so can't have called through the interface either.
		for name in fulfilling_names(iface) {
			m, ok := listed.info.methods[name]
			if !ok || m.taken != nil || m.decl == nil || m.decl.is_pub || m.pkg == c.pkg do continue
			error(d.listed[i].pos, d.listed[i].end, fmt.tprintf("`%s` is listed for `%s`, but its `%s` is private to `%s`", type_name(t), d.name, name, m.pkg.path), fmt.tprintf("Only what's declared with `pub` can be used outside its package. Wrap it in a type of one value that writes `%s`, as `type Wrapped(%s): %s`.", name, type_name(t), d.name))
			break
		}
	}
}

// `fn describe(self): string { ... }` in an interface: the body is a function of the interface's package, generic over the type that takes it,
// which has no name, then the interface's own type parameters and the method's own. Its `self` is that type, bound by the interface and so
// seen only through it, and everything else in the body means what it means in the interface's file. `f` is the method it's the default of,
// whose parameters and return it shares.
@(private = "file")
declare_default :: proc(info: ^Named_Info, f: ^Fn_Info) {
	d := new(Fn_Info)
	d.pkg, d.library, d.name, d.decl, d.has_self = f.pkg, f.library, f.name, f.decl.default, true
	self := new(Type)
	self.kind, self.name, self.is_self = .Param, "Self", true
	type_extra_mut(self).constraints = slice.clone([]^Type{named_type(info, own_params(f))})
	d.default_of, d.default_self = info, self
	mine := own_tparams(f)
	d.tparams = slice.concatenate([][]^Type{{self}, own_params(f), mine})
	d.tdefaults = make([]^Type, len(d.tparams))
	for p, i in mine {
		if at, found := slice.linear_search(f.tparams, p); found do d.tdefaults[1 + len(own_params(f)) + i] = f.tdefaults[at]
	}
	d.params, d.ret = f.params, f.ret
	if info.method_defaults == nil do info.method_defaults = make(map[string]^Fn_Info)
	info.method_defaults[f.name] = d
}

// The types a default is made for, for a type that took it: the type itself, what it says the interface is of, and the method's own.
default_types :: proc(given: ^Fn_Info, self: ^Type, iface: ^Type) -> (from, to: []^Type) {
	from = given.tparams
	to = make([]^Type, len(from))
	copy(to, from)
	to[0] = self
	for a, i in iface.args do if 1 + i < len(to) do to[1 + i] = a
	return
}

// A default as a method of a type that took it: what the interface's method is for that type, with nothing to check, as the default was
// checked where it's written. It's public with the type when the interface is, as a method written for the interface would be.
@(private = "file")
taken_default :: proc(info: ^Named_Info, iface: ^Type, given: ^Fn_Info, is_pub: bool) -> ^Fn_Info {
	m := iface.info.methods[given.name]
	decl := new_clone(given.decl^)
	decl.is_pub = is_pub
	t := new(Fn_Info)
	t.pkg, t.name, t.owner, t.decl, t.has_self, t.state = info.pkg, given.name, info, decl, true, .Done
	t.library = info.is_prelude ? "prelude" : (info.pkg != nil && info.pkg.lib != nil ? info.pkg.lib.name : "")
	t.taken, t.taken_as = given, iface
	from, to := own_params(m), iface.args
	t.tparams = slice.clone(own_tparams(m))
	t.tdefaults = make([]^Type, len(t.tparams))
	for p, i in t.tparams {
		if at, found := slice.linear_search(m.tparams, p); found && m.tdefaults[at] != nil do t.tdefaults[i] = subst(m.tdefaults[at], from, to)
	}
	t.params = make([]Param_Info, len(m.params))
	for p, i in m.params {
		t.params[i] = p
		t.params[i].type = subst(p.type, from, to)
	}
	t.ret = subst(m.ret != nil ? m.ret : t_void, from, to)
	return t
}

// What a type an interface lists calls for a method the interface gives a default for, through the interface: a bound or a value of it. It isn't
// one of the type's methods, as an `int` can't be given one, so `5.shown()` stays what it was.
listed_default :: proc(t: ^Type, iface: ^Type, name: string) -> ^Fn_Info {
	t, iface := prune(t), prune(iface)
	if iface.kind != .Named || iface.info.kind != .Interface || t.kind != .Named && t.kind != .Prim && t.kind != .Variant do return nil
	given := iface.info.method_defaults[name]
	if given == nil do return nil
	if taken, has := given.default_taken[t.info]; has do return taken
	if given.default_taken == nil do given.default_taken = make(map[^Named_Info]^Fn_Info)
	taken := taken_default(t.info, iface, given, false)
	given.default_taken[t.info] = taken
	return taken
}

// What to say where a method is asked of a type an interface lists, as `5.shown()` with `interface Shown for int`, and the method is one
// the interface gives a default for: the type has it, though only where it's a `Shown`.
@(private = "file")
only_through_interface :: proc(t: ^Type, name: string) -> string {
	t := prune(t)
	if t.kind != .Prim && t.kind != .Named && t.kind != .Variant do return ""
	// An interface lists types only in its own package, so it's one this package can see: its own, or one that's done.
	found: ^Named_Info
	look :: proc(pkg: ^Package, t: ^Type, name: string, found: ^^Named_Info) {
		if pkg == nil || found^ != nil do return
		for _, info in pkg.types {
			if info.kind != .Interface || name not_in info.method_defaults do continue
			for listed in info.listed do if prune(listed).info == t.info && (found^ == nil || info.name < found^.name) do found^ = info
		}
	}
	look(c.pkg, t, name, &found)
	for pkg in c.packages do look(pkg, t, name, &found)
	if found == nil do return ""
	of := qualified_name(found)
	return fmt.tprintf("`%s` is a default of `%s`, and `%s` is a `%s` because `%s` lists it, so it has `%s` only where it's one: `let x: %s = ...`, or in a function of a `T: %s`.", name, of, type_name(t), of, of, name, of, of)
}

// Each method a type doesn't have, that an interface it says gives a default for, becomes one of its methods: after what it wrote, and after
// what a type of one value got from what it holds. Where two of the interfaces it says have the method, it's told to write it, as which body
// runs would otherwise be decided by something its declaration doesn't show.
@(private = "file")
take_defaults :: proc(info: ^Named_Info) {
	d := info.type_decl
	if d == nil || len(info.conforms) == 0 do return
	for target in info.conforms {
		iface := prune(target)
		if iface.kind != .Named || iface.info.kind != .Interface || iface.info.iface_decl == nil || len(iface.info.method_defaults) == 0 do continue
		for m in iface.info.iface_decl.methods {
			given := iface.info.method_defaults[m.name]
			if given == nil || given.decl != m.default || m.name in info.methods do continue
			if slice.contains((c.default_clashes[info] or_else nil)[:], m.name) do continue
			if other := also_has(info, iface, m.name); other != nil {
				if info not_in c.default_clashes do c.default_clashes[info] = make([dynamic]string)
				append(&c.default_clashes[info], m.name)
				error(info.pos, info.end, fmt.tprintf("`%s` gets `%s` from both `%s` and `%s`", info.name, m.name, type_name(iface), type_name(other)), fmt.tprintf("Write `%s`, which both ask for.", method_to_write(info, iface, m.name)))
				continue
			}
			if d.kind == .Distinct && is_held_name(d, m.name) {
				error(d.pos, d.end, fmt.tprintf("`%s` reads what it holds with `.%s`, so it can't have `%s`'s `%s`", d.name, m.name, iface.info.name, m.name), fmt.tprintf("Name what it holds, as in `type %s(held: %s)`.", d.name, info.base != nil ? type_name(info.base) : "int"))
				continue
			}
			info.methods[m.name] = taken_default(info, iface, given, d.is_pub && iface.info.is_pub)
		}
	}
}

// Another interface the type says that has a method of this name, or the same one said of other types.
@(private = "file")
also_has :: proc(info: ^Named_Info, iface: ^Type, name: string) -> ^Type {
	for target in info.conforms {
		other := prune(target)
		if other == iface || other.kind != .Named || other.info.kind != .Interface || name not_in other.info.methods do continue
		if other.info == iface.info && types_equal(other, iface) do continue
		return other
	}
	return nil
}

// What a default's body gave its `self`'s type to, noted in place of asking it there, as the type isn't known: each type that takes the
// default is asked, in `check_default_asks`. True if it was noted.
@(private = "file")
note_default_ask :: proc(use: Bound_Use) -> bool {
	f := use.in_fn
	if f == nil || f.default_self == nil do return false
	of_self := occurs(f.default_self, use.type)
	// What's made of the interface's own `T` is asked here, of the `T`, as in any generic. A type that says the interface says what `T` is
	// without a call, so what a call would be asked beyond the bound is asked of it too: see `asked_of_takers`.
	if !of_self && !asked_of_takers(f, use) do return false
	if prune(use.type) == f.default_self && asks(f.default_self, use.bound) do return false
	// What's given with `self` that no type that takes the default could make fit, as a function in a tuple with it given to `json.encode`,
	// is wrong here, and is said here.
	if b := prune(use.bound); of_self && b.kind == .Named && prune(use.type) != f.default_self {
		// An order is asked part by part, and an `int` has one, so what has none with an `int` for `self` has none whatever takes it.
		if b.info == ord_info && satisfies(subst(use.type, []^Type{f.default_self}, []^Type{t_int}), use.bound, {}) != "" do return false
		// What can be encoded isn't so: an `int` key isn't text, and `int | float` can't be told apart, where a `string` does for both. So
		// only a part made without `self` that can't be encoded is said here; the rest is asked of each type that takes the default.
		if b.info == marshal_info {
			ways := wire_ways_for(use)
			if part := unfit_without_self(use.type, f.default_self, use.bound, ways); part != nil {
				seen := make(map[^Named_Info]bool, context.temp_allocator)
				problem := wire_problem(part, ways, &seen)
				cannot := ways == {.Write} ? "can't be encoded" : ways == {.Read} ? "can't be decoded" : "can't be encoded or decoded"
				at, end := call_place(use.e)
				error(at, end, fmt.tprintf("%s: %s, so `%s` %s, whichever type takes the default", use.label, wire_said(problem), type_name(use.type), cannot), problem.help)
				return true
			}
		}
	}
	noted := false
	for ask in f.default_asks do noted = noted || !ask.divides && ask.pos.offset == use.e.pos.offset && ask.label == use.label && types_equal(ask.bound, use.bound)
	if !noted {
		at, end := call_place(use.e)
		append(&f.default_asks, Default_Ask{type = use.type, bound = use.bound, label = use.label, param = use.param, pos = at, end = end, file = c.file, callee = use.callee, index = use.index, tparam = use.tparam, ways = use.ways})
	}
	return of_self
}

// A part of `t` made without a default's `self` that can't be `bound` on its own, and so can't inside `t` whatever type takes the default, as
// the function in `(self, () => 1)`. Only what holds each of its parts as they are is looked into: a tuple, a union, a list, an option, a map or a set.
// A record's own type argument might not be in what's encoded, and a map's `int` key is only wrong as a key, so those are left to each type.
@(private = "file")
unfit_without_self :: proc(t, self, bound: ^Type, ways: Wire_Ways) -> ^Type {
	t := prune(t)
	if !occurs(self, t) do return satisfies(t, bound, ways) != "" ? t : nil
	#partial switch t.kind {
	case .Fn:
		return t // a function can't be encoded, whatever it takes or gives
	case .Set:
		for m in type_members(t) do if part := unfit_without_self(m, self, bound, ways); part != nil do return part
	case .Named:
		holds := t.info.is_tuple || t.info.is_prelude && (t.info.name == "List" || t.info.name == "Option" || t.info.name == "Map" || t.info.name == "Set")
		if holds do for a in t.args do if part := unfit_without_self(a, self, bound, ways); part != nil do return part
	}
	return nil
}

// What a default asks of the type that takes it, beyond the interface, that this type can't give: why, what the default needs it for,
// and where it asks. `self` is the type and `iface` the interface as the type is one.
@(private = "file")
default_ask_failure :: proc(given: ^Fn_Info, self, iface: ^Type) -> (why, needs: string, at: Default_Ask, failed: bool) {
	ready_body(given) // a library's, which waited for something to take it
	from, to := default_types(given, self, iface)
	for ask in given.default_asks {
		asked, bound := subst(ask.type, from, to), prune(subst(ask.bound, from, to))
		ways := wire_ways_for(Bound_Use{callee = ask.callee, index = ask.index, bound = bound, ways = ask.ways})
		reason := ask.divides ? "" : satisfies(asked, bound, ways)
		// What TOML can't hold, which `Marshal` doesn't say: see `check_toml_use`.
		if reason == "" && ask.callee != nil && ask.callee.library == "toml" && (ask.callee.name == "encode" || ask.callee.name == "decode") && bound.kind == .Named && bound.info == marshal_info && prune(asked).kind != .Param {
			seen := make(map[^Named_Info]bool, context.temp_allocator)
			if p := toml_problem(asked, &seen); p.alone != "" do return wire_said(p), fmt.tprintf("The default gives it to `%s`.", ask.label), ask, true
		}
		// A `Decimal` given to what's divided, which a bound can't see: see `check_division_use`. A generic type's own `T` might be one.
		if _, divided := c.divisions[ask.tparam]; reason == "" && bound.kind == .Named && bound.info == arithmetic_info && (ask.divides || ask.tparam != nil && divided) {
			what := ask.divides ? fmt.tprintf("the default divides with `%s`", ask.label) : fmt.tprintf("the default gives it to `%s`, which divides its `%s`", ask.label, ask.param)
			if holds_decimal(asked) {
				held := is_decimal(prune(asked)) ? "a `Decimal`" : fmt.tprintf("a `%s`, which holds a `Decimal`,", type_name(asked))
				return fmt.tprintf("%s, and dividing %s needs a scale", what, held), "Say where to stop and which way to round, as `a.divide(b, scale: 2, rounding: .HalfEven)` does.", ask, true
			}
			if p := holds_number_param(asked); p != nil {
				return fmt.tprintf("%s, and `%s` could be a `Decimal`, whose division needs a scale", what, p.name), "Say where to stop and which way to round there, or how this type divides.", ask, true
			}
		}
		// `self < self` is asked as `<` asks a type that's written, which is more than a bound does: an `Error` has an order to `sorted` and none to `<`.
		operator := ask.callee == nil && ask.param == ""
		if reason == "" && operator && bound.kind == .Named && bound.info == ord_info && !is_ordered(asked) do reason = fmt.tprintf("`%s` has no order", type_name(asked))
		if reason == "" do continue
		why = reason
		if bound.kind == .Named && bound.info == marshal_info && prune(asked).kind != .Param {
			seen := make(map[^Named_Info]bool, context.temp_allocator)
			problem := wire_problem(asked, ways, &seen)
			cannot := ways == {.Write} ? "can't be encoded" : ways == {.Read} ? "can't be decoded" : "can't be encoded or decoded"
			if said := wire_said(problem); said != "" {
				why = problem.path == "" && strings.has_prefix(said, fmt.tprintf("`%s` ", type_name(asked))) ? said : fmt.tprintf("%s, so `%s` %s", said, type_name(asked), cannot)
			}
			// What would make it fit to be read, where there's something: a view that lists every field can be decoded.
			if problem.help != "" && .Read in ways do return why, fmt.tprintf("The default gives it to `%s`. %s", ask.label, problem.help), ask, true
		}
		switch {
		case bound.kind == .Named && bound.info == ord_info && operator: needs = fmt.tprintf("The default compares it with `%s`, which needs an order.", ask.label)
		case bound.kind == .Named && bound.info == ord_info: needs = fmt.tprintf("The default gives it to `%s`, which needs an order.", ask.label)
		case bound.kind == .Named && bound.info == marshal_info: needs = fmt.tprintf("The default gives it to `%s`, which needs it to be `Marshal`.", ask.label)
		case bound.kind == .Named && bound.info == arithmetic_info: needs = fmt.tprintf("The default gives it to `%s`, which needs a number.", ask.label)
		case: needs = fmt.tprintf("The default gives it to `%s`, which needs it to be `%s`.", ask.label, bound_name(bound))
		}
		return why, needs, ask, true
	}
	return
}

// A comparison in a default of what holds its `self`, as a tuple of it, which is asked of each type that takes it, as `self < self` is.
// Only where everything else in it has an order, as what hasn't is wrong whoever takes the default.
@(private = "file")
default_order_ask :: proc(e: ^Expr, l: ^Type) -> bool {
	f := c.in_fn
	if f == nil || f.default_self == nil || !occurs(f.default_self, l) do return false
	if !is_ordered(subst(l, []^Type{f.default_self}, []^Type{t_int})) do return false
	for ask in f.default_asks do if ask.pos.offset == e.pos.offset && ask.param == "" do return true
	append(&f.default_asks, Default_Ask{type = l, bound = marker(ord_info), label = strings.clone(checked_text()[e.pos.offset:min(e.end, len(checked_text()))]), pos = e.pos, end = e.end, file = c.file, index = -1})
	return true
}

// Whether what a default gave to a bounded type parameter, made of the interface's own type parameters and not of `self`, is asked again of
// each type that takes the default, once what the interface is of is known. A bound says what a type is and not all a call asks of it: a
// `Decimal` is `Arithmetic`, and can't be given to a `T` that's divided, and a view is `Marshal`, and can't be given to `json.decode`.
@(private = "file")
asked_of_takers :: proc(f: ^Fn_Info, use: Bound_Use) -> bool {
	for p in f.tparams[1:min(len(f.tparams), 1 + len(f.default_of.params))] do if occurs(p, use.type) do return true
	return false
}

// Whether a type is, or is made of, a type parameter that's a number: what a generic type that takes a default gives it.
@(private = "file")
holds_number_param :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if t.kind == .Param do return bound_of(t, arithmetic_info) != nil ? t : nil
	for t.kind == .Named && says_arithmetic(t.info) && t.info.base != nil {
		t = prune(subst(t.info.base, t.info.params, t.args))
		if t.kind == .Param do return bound_of(t, arithmetic_info) != nil ? t : nil
	}
	return nil
}

// Asks a type what each default it took asks of the type that takes it, beyond the interface. What it can't give is said at the type, which is
// where to write the method.
@(private = "file")
check_default_asks :: proc(info: ^Named_Info) {
	d := info.type_decl
	if d == nil || len(info.conforms) == 0 do return
	self := named_type(info, info.params)
	for target in info.conforms {
		iface := prune(target)
		if iface.kind != .Named || iface.info.kind != .Interface || iface.info.iface_decl == nil || len(iface.info.method_defaults) == 0 do continue
		// What the interface is of isn't what it asks for, which has been said, and every default would say it again.
		unfit := false
		for p, i in iface.info.params {
			if i >= len(iface.args) do break
			for b in type_constraints(p) do unfit = unfit || satisfies(iface.args[i], subst(b, iface.info.params, iface.args)) != ""
		}
		if unfit do continue
		for m in iface.info.iface_decl.methods {
			taken := info.methods[m.name]
			if taken == nil || taken.taken == nil || taken.taken_as != target && prune(taken.taken_as) != iface do continue
			why, needs, ask, failed := default_ask_failure(taken.taken, self, iface)
			if !failed do continue
			problem := error(info.pos, info.end, fmt.tprintf("`%s` can't take `%s` from `%s`: %s", info.name, m.name, type_name(iface), why), fmt.tprintf("Write `%s`. %s", method_to_write(info, iface, m.name), needs))
			relate(problem, ask.pos, ask.end, ask.divides ? "the default divides here" : "the default asks it here", ask.file != c.file ? ask.file : nil)
		}
	}
}

// The same of each type an interface lists, which has every default the interface gives, as a type that isn't the package's own can't write
// a method over one. It's said where the type is listed, as that's what made it take the default. A type with a method of that name of its
// own has that one, and is asked nothing.
@(private = "file")
check_listed_default_asks :: proc(info: ^Named_Info) {
	d := info.iface_decl
	if d == nil || len(info.listed) != len(d.listed) || len(info.method_defaults) == 0 do return
	iface := named_type(info, nil)
	for listed, i in info.listed {
		t := prune(listed)
		if t.kind != .Named && t.kind != .Prim do continue
		for m in d.methods {
			given := info.method_defaults[m.name]
			if given == nil || given.decl != m.default do continue
			if own := t.info.methods[m.name]; own != nil && own.taken == nil do continue
			why, needs, ask, failed := default_ask_failure(given, t, iface)
			if !failed do continue
			// Only a type of this package can be given a method of its own.
			help := fmt.tprintf("Take `%s` off the list, or change the default so it doesn't need that.", type_name(t))
			if t.info.type_decl != nil && t.info.pkg == c.pkg && !t.info.is_prelude {
				help = fmt.tprintf("Take `%s` off the list, write `%s`, or change the default so it doesn't need that.", type_name(t), method_to_write(t.info, iface, m.name))
			}
			problem := error(d.listed[i].pos, d.listed[i].end, fmt.tprintf("`%s` is listed for `%s`, but it can't take the default of `%s`: %s", type_name(t), d.name, m.name, why), fmt.tprintf("%s %s", needs, help))
			relate(problem, ask.pos, ask.end, ask.divides ? "the default divides here" : "the default asks it here", ask.file != c.file ? ask.file : nil)
		}
	}
}

// `type Email(string): Shown` gets each method of `Shown` it doesn't write from the `string` it holds, as if it were written to call the same
// method of what it holds. Only the interfaces it names are given, and only when what it holds is one, or has the methods if it's a type the
// program can't change. A parameter or a return of the type itself is unwrapped and wrapped, as `Cents + Cents` gives a `Cents`.
@(private = "file")
delegate_methods :: proc(info: ^Named_Info) {
	d := info.type_decl
	if d == nil || d.kind != .Distinct || info.base == nil || info.is_prelude || info in c.delegated || len(info.conforms) == 0 do return
	c.delegated[info] = true
	base := prune(info.base)
	// What it holds gets its own first, when it's another of this package's.
	if base.kind == .Named && base.info.pkg == c.pkg && base.info.type_decl != nil do delegate_methods(base.info)
	self_t := named_type(info, info.params)
	held := held_name(d)
	// Public with the type, as a method written for an interface would be, so another package can call it as one of the type's own.
	pub := d.is_pub ? "pub " : ""
	text := strings.builder_make(context.temp_allocator)
	made := make(map[string]bool, context.temp_allocator)
	for target in info.conforms {
		iface := prune(target)
		if iface.kind != .Named || iface.info.kind != .Interface || iface.info.iface_decl == nil || is_bound_only(iface.info) do continue
		// What it holds is asked as the interface of what it holds: `Combine<int>` for `type Cents(int): Combine<Cents>`.
		args := make([]^Type, len(iface.args), context.temp_allocator)
		for a, i in iface.args do args[i] = types_equal(a, self_t) ? info.base : a
		of_base := named_type(iface.info, args)
		if !holds_an(base, of_base) do continue
		for m in iface.info.iface_decl.methods {
			if m.name in info.methods || m.name in made || !m.has_self || strings.has_prefix(m.name, "$") do continue
			whose := iface.info.methods[m.name]
			if whose == nil do continue
			if is_held_name(d, m.name) {
				error(d.pos, d.end, fmt.tprintf("`%s` reads what it holds with `.%s`, so it can't have `%s`'s `%s`", d.name, m.name, iface.info.name, m.name), fmt.tprintf("Name what it holds, as in `type %s(held: %s)`.", d.name, type_name(info.base)))
				continue
			}
			// What it can't get from what it holds, it takes from the interface's default, if there is one: see `take_defaults`. So does what its
			// holding has only through the interface, as an `int` the interface lists has a default.
			has_default := m.name in iface.info.method_defaults
			if has_default && (base.kind != .Prim && base.kind != .Named && base.kind != .Variant || m.name not_in base.info.methods) do continue
			if len(m.params) > 0 && has_default do continue
			if len(m.params) > 0 {
				error(d.pos, d.end, fmt.tprintf("`%s` can't get `%s` from what it holds, as `%s` has type parameters of its own", d.name, m.name, m.name), fmt.tprintf("Write `fn %s.%s` yourself.", d.name, m.name))
				continue
			}
			call := strings.builder_make(context.temp_allocator)
			params := strings.builder_make(context.temp_allocator)
			fits := true
			for p, i in whose.params {
				pt := subst(p.type, iface.info.params, iface.args)
				name := m.args[i].name
				fmt.sbprintf(&params, ", %s", name)
				if i > 0 do strings.write_string(&call, ", ")
				switch {
				case types_equal(pt, self_t):
					fmt.sbprintf(&call, "%s.%s", name, held)
				case mentions_info(pt, info, 0):
					fits = false
				case:
					strings.write_string(&call, name)
				}
			}
			ret := prune(subst(whose.ret, iface.info.params, iface.args))
			wraps := types_equal(ret, self_t)
			if !wraps && mentions_info(ret, info, 0) do fits = false
			if (!fits || wraps && d.rule != nil) && has_default do continue
			if !fits {
				error(d.pos, d.end, fmt.tprintf("`%s` can't get `%s` from what it holds, as `%s` has a `%s` inside another type", d.name, m.name, m.name, d.name), fmt.tprintf("Write `fn %s.%s` yourself.", d.name, m.name))
				continue
			}
			if wraps && d.rule != nil {
				error(d.pos, d.end, fmt.tprintf("`%s` can't get `%s` from what it holds, as what `%s` returns would have to pass `%s`'s rule", d.name, m.name, m.name, d.name), fmt.tprintf("Write `fn %s.%s` yourself, and say what happens when the rule doesn't hold.", d.name, m.name))
				continue
			}
			made[m.name] = true
			forward := fmt.tprintf("self.%s.%s(%s)", held, m.name, strings.to_string(call))
			switch {
			case wraps: fmt.sbprintf(&text, "%sfn %s.%s(self%s) {{\nreturn %s(%s)\n}}\n", pub, d.name, m.name, strings.to_string(params), d.name, forward)
			case ret.kind == .Void: fmt.sbprintf(&text, "%sfn %s.%s(self%s) {{\n%s\n}}\n", pub, d.name, m.name, strings.to_string(params), forward)
			case: fmt.sbprintf(&text, "%sfn %s.%s(self%s) {{\nreturn %s\n}}\n", pub, d.name, m.name, strings.to_string(params), forward)
			}
		}
	}
	// And a `debug` with a `toString` from what it holds, when that shows other than by its `toString` for `debug`: by a `debug` of its own,
	// or as a value of an interface, which shows what it holds. As if written, so `type Link(url.Url): Shown` hides a password as a `url.Url`
	// does. A `toString` written for it is what it shows, as it was written to be.
	if "toString" in made && "debug" not_in info.methods && base.kind == .Named && ("debug" in base.info.methods || base.info.kind == .Interface && !is_bound_only(base.info)) {
		made["debug"] = true
		fmt.sbprintf(&text, "fn %s.debug(self) {{\nreturn debug(self.%s)\n}}\n", d.name, held)
	}
	if len(made) == 0 do return
	ast := info.pkg.ast
	before := len(ast.fns)
	parse_generated(info.pkg.file, strings.to_string(text), d.pos, d.end, ast)
	for decl in ast.fns[before:] {
		if decl.owner == d.name && decl.name not_in info.methods do info.methods[decl.name] = declare_fn(decl, info, info.params)
	}
}

// Whether what a type of one value holds is the interface it says it is, so it can give that interface's methods: by saying so, as any type of
// the program's own must, or by having them, for a type it can't change, as a primitive or one of a library's.
@(private = "file")
holds_an :: proc(base, iface: ^Type) -> bool {
	base := prune(base)
	if base.kind == .Prim || (base.kind == .Named || base.kind == .Variant) && (base.info.is_prelude || base.info.pkg != nil && base.info.pkg.lib != nil) {
		return has_methods_of(base, iface) == ""
	}
	return implements(base, iface) == ""
}

// Whether `t` has a `info` in it anywhere.
@(private = "file")
mentions_info :: proc(t: ^Type, info: ^Named_Info, depth: int) -> bool {
	t := prune(t)
	if t == nil || depth > 16 do return false
	#partial switch t.kind {
	case .Named, .Variant:
		if t.info == info do return true
		for a in t.args do if mentions_info(a, info, depth + 1) do return true
	case .Set:
		for m in type_members(t) do if mentions_info(m, info, depth + 1) do return true
	case .Fn:
		for p in t.params do if mentions_info(p, info, depth + 1) do return true
		return mentions_info(t.ret, info, depth + 1)
	}
	return false
}

// `Db`, in a package with no `schema` of its own, in a program that has both engines.
engine_hint :: proc(name: string) -> string {
	if engine_pkg() != nil do return ""
	for _, pkg in c.sql_engines {
		if name in pkg.types do return fmt.tprintf("Write `schema {{}}` in this package for PostgreSQL's, or `schema sqlite {{}}` for SQLite's. This program has both, so `%s` is whichever this package's `schema` says.", name)
	}
	return ""
}

// Mutable state can't cross into another task, so a value is shareable only if nothing inside it can change.
is_shareable :: proc(t: ^Type) -> bool {
	return shareable(t, .Tasks)
}

// Whether another thread can have one. That's stricter than whether another task can, as much is only safe because the tasks of a thread take turns.
// A `fn`'s type doesn't show what it holds, so what a closure given as a value captures is left to the walk that marks it, which refuses the same things.
can_cross_threads :: proc(t: ^Type) -> bool {
	return shareable(t, .Threads)
}

Crossing_Problem :: struct {
	pos:        Pos,
	end:        int,
	text, help: string,
	closure:    ^Expr, // the closure that captures it, when this is about a capture, shown beside it
}

// Where a `let`'s `else` is written, for an error about it. Its block's `{` if it can't be found.
else_at :: proc(v: Let_Stmt) -> (Pos, int) {
	text := checked_text()
	from := v.value.end
	if v.otherwise.pos.offset <= len(text) && from <= v.otherwise.pos.offset {
		if at := strings.last_index(text[from:v.otherwise.pos.offset], "else"); at >= 0 do return pos_after(v.value.pos, from + at), from + at + len("else")
	}
	return v.otherwise.pos, v.otherwise.pos.offset + 1
}

// The position of `offset`, in the text being checked, counting from `from`, which is before it.
pos_after :: proc(from: Pos, offset: int) -> Pos {
	text := checked_text()
	at := from
	for i in from.offset ..< min(offset, len(text)) {
		if text[i] == '\n' {
			at.line += 1
			at.col = 1
		} else if text[i] & 0xC0 != 0x80 {
			at.col += 1
		}
	}
	at.offset = offset
	return at
}

// Where a binary operator is written, as `??` in `a ?? b`, between its two sides. Its left side's start if it can't be found.
operator_at :: proc(v: Binary, op: string) -> (Pos, int) {
	text := checked_text()
	if v.left.end <= len(text) && v.right.pos.offset <= len(text) && v.left.end <= v.right.pos.offset {
		if at := strings.index(text[v.left.end:v.right.pos.offset], op); at >= 0 {
			return pos_after(v.left.pos, v.left.end + at), v.left.end + at + len(op)
		}
	}
	return v.left.pos, v.left.end
}

// Where an expression starts as written, which is before its first part when that's in brackets: `(wait - 1).max(1)` starts at the `(`,
// not at `wait`. Only brackets that close inside it count.
written_start :: proc(e: ^Expr) -> Pos {
	text := checked_text()
	start := e.pos
	if start.offset > len(text) || e.end > len(text) do return start
	for {
		before := start.offset - 1
		for before >= 0 && (text[before] == ' ' || text[before] == '\t') do before -= 1
		if before < 0 || text[before] != '(' do return start
		// The `(` has to close before `e` ends, or it's a call's or a group's around `e`.
		depth, closes := 1, false
		for i in start.offset ..< e.end {
			switch text[i] {
			case '(': depth += 1
			case ')':
				depth -= 1
				if depth == 0 do closes = true
			}
			if closes do break
		}
		if !closes || before < e.pos.offset - 200 do return start
		start = Pos{before, start.line, start.col - i32(start.offset - before)}
		if start.col < 1 do return e.pos
	}
}

// Where the underline of a closure shown beside an error ends: the whole of it when it's on one line, and otherwise its parameters and `=>`.
closure_head :: proc(closure: ^Expr, text := "") -> int {
	text := text if text != "" else checked_text()
	if closure.pos.offset > closure.end || closure.end > len(text) do return closure.end
	whole := text[closure.pos.offset:closure.end]
	if !strings.contains(whole, "\n") do return closure.end
	if arrow := strings.index(whole, "=>"); arrow >= 0 && !strings.contains(whole[:arrow], "\n") do return closure.pos.offset + arrow + 2
	return closure.pos.offset + strings.index_byte(whole, '\n')
}

// Reports a crossing problem, with the closure it's in.
report_crossing :: proc(file: ^Source_File, problem: Crossing_Problem) {
	d := report(file, problem.pos, problem.end, problem.text, problem.help)
	if problem.closure != nil do relate(d, problem.closure.pos, closure_head(problem.closure, file.text), "the closure")
}

// Whether a call sends what it's given to another core, given what it was given by parameter (`Res_Call.slots`). `spawn` does only where `on:` is
// written, even as a value that turns out to be `None`, so a plain `spawn` can still take what has to stay on its thread.
goes_to_another_core :: proc(f: ^Fn_Info, slots: []^Expr) -> bool {
	if f.owner == nil || !f.owner.is_prelude do return false
	if f.owner.name == "Scope" && f.name == "spawn" do return len(slots) > 1 && slots[1] != nil
	return f.owner.name == "List" && f.name == "parallelMap" || f.owner.name == "Scope" && f.name == "parallel"
}

// What's wrong with a call that sends something to another core, given its type arguments. What a closure given as a value holds can't be seen from here; the walk that
// marks it refuses the same things.
// In an instance of a generic function, what a closure captures is of the instance's types, `made_from` replaced by `made_for`.
crossing_problems :: proc(e: ^Expr, types: []^Type, name: string, made_from: []^Type = nil, made_for: []^Type = nil) -> []Crossing_Problem {
	found := make([dynamic]Crossing_Problem, context.temp_allocator)
	for t in types {
		if !can_cross_threads(t) do append(&found, Crossing_Problem{e.pos, e.end, fmt.tprintf("`%s` can't use `%s`, because it can change or is only safe on the thread that made it", name, type_name(t)), "Pass a value that can't change, such as `.freeze()` of a mutable collection. What goes to another core or comes back has to be immutable.", nil})
	}
	v := e.v.(Call)
	// What goes is the closure, whichever argument it is: `spawn`'s comes before `on:`, or in a block after it.
	closure := call_trailing(v)
	for arg in v.args {
		if closure != nil do break
		if _, is_lambda := arg.value.res.(Res_Lambda); is_lambda do closure = arg.value
	}
	if closure == nil do return found[:]
	lambda, is_lambda := closure.res.(Res_Lambda)
	if !is_lambda do return found[:]
	help := "Only immutable values, and what's made to be shared, can go to another core. Pass what it needs in, or do this part when it's finished."
	// A `spawn` is checked so only for its `on:`, and without it would be fine.
	if name == "spawn" do help = "`on:` can send it to another core, where only immutable values, and what's made to be shared, can go. Pass what it needs in, or leave `on:` out to run it on this core."
	for b in lambda.captures {
		t := made_for != nil ? canon(subst(b.type, made_from, made_for)) : b.type
		at, ok := captured_place(closure, b.name)
		if !ok do at = {closure.pos, closure.end}
		if !can_cross_threads(t) do append(&found, Crossing_Problem{at.pos, at.end, fmt.tprintf("this closure captures `%s`, which is `%s`, and that's only safe on the thread that made it", b.name, type_name(t)), help, ok ? closure : nil})
	}
	return found[:]
}

@(private = "file")
stays_on_its_thread :: proc(info: ^Named_Info) -> bool {
	if is_lazy_literal(info) do return true
	if info.is_prelude {
		switch info.name {
		case "Task", "Weak", "Scope", "StringTemplate", "HtmlTemplate":
			return true
		}
	}
	return is_connection(info)
}

// A connection a task is reading and writing, which C holds as a pointer in a plain number. It waits on the reactor of the thread that has it, and another thread could write to
// something freed under it, so no other thread may reach it.
@(private = "file")
is_connection :: proc(info: ^Named_Info) -> bool {
	if info.pkg == nil || info.pkg.lib == nil do return false
	return info.pkg.path == "http" && (info.name == "Stream" || info.name == "WebSocket") || info.pkg.path == "fetch" && info.name == "WebSocket"
}

// A handle on something in C that C itself keeps safe from any task on any thread at once, so it can go wherever a `Channel` can, though what it stands for
// changes: either half of a `net.Connection` that's been split. Every other `extern` type stays with the task that has it.
is_shared_handle :: proc(info: ^Named_Info) -> bool {
	return info.kind == .Foreign && info.name == "Half" && info.pkg != nil && info.pkg.lib != nil && info.pkg.path == "net"
}

@(private = "file")
Sharing :: enum {
	Tasks, // another task on this thread can have it
	Threads, // another thread can have it
	Walk, // the same, as the marking walk sees it, where what's in an interface is known
	Connections, // it has no connection in it
	Forever, // as for threads, and it doesn't reach changing state either, as an `Atom` does: what a top-level `let` can hold
}

// What can go to another thread but is shared to be changed, or is a handle on something outside that changes.
@(private = "file")
reaches_state :: proc(info: ^Named_Info) -> bool {
	if info.is_prelude {
		switch info.name {
		case "Atom", "Channel", "Cancel", "SharedMap", "Counter":
			return true
		}
		return false
	}
	return info.kind == .Foreign || info.database != nil || info.name == "Pool" && is_sql_pkg(info.pkg)
}

// Whether the walk that marks what crosses has to refuse a `T`.
walk_refuses :: proc(t: ^Type) -> bool {
	return !shareable(t, .Walk)
}

// Whether a `T` has a connection in it, which an `Atom`, a `Channel` or a `SharedMap` can't hold, as they're how values get to other threads. Anything else that can't cross is fine
// in one that never crosses, and the walk that marks it refuses that if it comes to it.
holds_connection :: proc(t: ^Type) -> bool {
	return !shareable(t, .Connections)
}

connection_problem :: proc(owner: string, t: ^Type) -> (text, help: string) {
	return fmt.tprintf("%s `%s` can't hold `%s`, because that's a connection, which stays on the thread serving it", owner == "Atom" ? "an" : "a", owner, type_name(t)), "Give the task that has the connection a `Channel<string>` to read from, and have it do the writing."
}

// A type that holds itself is looked at once, as going by depth alone takes its number of self-references to the power of the limit. The limit still stops one
// whose arguments grow as it goes, which has to count as something that can change, since what's past the limit hasn't been looked at.
Share_Key :: struct {
	type: ^Type,
	mode: Sharing,
}

// The walk below, once for each type and question while a function's body is checked: every name a closure captures asks, and the walk
// goes through all a type holds each time. An answer is kept only if nothing in the type was still unknown, as that could change it, and
// only once bodies are being checked, when every declaration says all it has to.
@(private = "file")
shareable :: proc(t: ^Type, mode: Sharing) -> bool {
	t := prune(t)
	key := Share_Key{t, mode}
	keeps := c.body != nil && t.kind != .Var
	if keeps {
		if known, ok := c.shared_answers[key]; ok do return known
	}
	seen := make([dynamic]^Type, context.temp_allocator)
	was := c.share_met_unknown
	c.share_met_unknown = false
	answer := shareable_within(t, 0, &seen, mode)
	if keeps && !c.share_met_unknown do c.shared_answers[key] = answer
	c.share_met_unknown = was
	return answer
}

@(private = "file")
shareable_within :: proc(t: ^Type, depth: int, seen: ^[dynamic]^Type, mode: Sharing) -> bool {
	t := prune(t)
	if t.kind == .Var do c.share_met_unknown = true
	if depth > 64 do return false
	#partial switch t.kind {
	case .Fn:
		return mode == .Connections || !t.mutable
	case .Named, .Variant:
		if mode == .Walk && t.info.kind == .Interface do return true // the walk looks at what's in it when it gets there
		if mode == .Connections {
			if is_connection(t.info) do return false
		} else {
			if t.info.is_mutable && !is_shared_handle(t.info) do return false
			if mode != .Tasks && stays_on_its_thread(t.info) do return false
			if mode == .Forever && reaches_state(t.info) do return false
		}
		for other in seen {
			if types_equal(other, t) do return true
		}
		append(seen, t)
		// A pool only says which engine's `Db` it lends, and lends each to one `use` at a time, which makes it the thing to capture.
		if t.info.name == "Pool" && is_sql_pkg(t.info.pkg) do return true
		for a in t.args {
			if !shareable_within(a, depth + 1, seen, mode) do return false
		}
		// A type of one value is what it holds.
		if t.info.kind == .Distinct && t.info.base != nil && !shareable_within(subst(t.info.base, t.info.params, t.args), depth + 1, seen, mode) do return false
		for f in t.info.fields {
			if !shareable_within(subst(f.type, t.info.params, t.args), depth + 1, seen, mode) do return false
		}
		for v in t.info.variants {
			for f in v.fields {
				if !shareable_within(subst(f.type, t.info.params, t.args), depth + 1, seen, mode) do return false
			}
			for p in v.payload {
				if !shareable_within(subst(p, t.info.params, t.args), depth + 1, seen, mode) do return false
			}
		}
	case .Set:
		for m in type_members(t) {
			if !shareable_within(m, depth + 1, seen, mode) do return false
		}
	}
	return true
}

// Whether a value of type `got` becomes a `T?` by being wrapped. Something already optional never does, so `T??` is always written out,
// and an unknown type hasn't yet said it isn't optional.
@(private = "file")
lifts_into_option :: proc(got, want: ^Type) -> bool {
	g, w := prune(got), prune(want)
	if w.kind != .Named || w.info != option_info do return false
	#partial switch g.kind {
	case .Poison, .Never, .Void:
		return false
	case .Var:
		return g.literal != .None
	case .Named:
		return g.info != option_info
	}
	return true
}

// A literal passed for a `comptime` parameter that's a type of one value is that type's value, as if `Pattern("a+")` had been written, so a
// function can ask for a checked value and still be called with what the value holds. The type's rule is then asked as it is for any value
// that's made. False for anything else, which is checked as any argument is.
@(private = "file")
written_for :: proc(at: ^Expr, want: ^Type, label: string) -> bool {
	literal := false
	#partial switch v in at.v {
	case Int_Lit, Float_Lit, Bool_Lit, List_Lit:
		literal = true
	case String_Lit:
		literal = len(v.parts) == 0
	case Unary:
		_, is_int := v.value.v.(Int_Lit)
		_, is_float := v.value.v.(Float_Lit)
		literal = v.op == .Neg && (is_int || is_float)
	case Ident:
		// A top-level value of what the type holds, as `let STAMP = "yyyy-MM-dd"` is for a pattern. One that's the type already is passed as it is.
		if lookup(v.name) == nil {
			if b, found := const_in_scope(v.name, at.pos, at.end); found && b.const_value != nil {
				held := prune(const_type(b, at))
				literal = held != nil && (held.kind != .Named || held.info != prune(want).info)
			}
		}
	}
	t := prune(want)
	if !literal || t == nil || t.kind != .Named || t.info.type_decl == nil || t.info.type_decl.kind != .Distinct || len(t.info.params) != len(t.args) do return false
	info := t.info
	holds := len(t.args) > 0 ? subst(info.base, info.params, t.args) : info.base
	held := check_expr(at, holds)
	coerce(held, holds, at, label)
	append(&c.rewrites, Rewrite{at, at^})
	inner := new_clone(at^)
	for &use in c.channel_uses {
		if use == at do use = inner
	}
	for &use in c.key_uses {
		if use == at do use = inner
	}
	for &use in c.bound_uses {
		if use.e == at do use.e = inner
	}
	for &use in c.rule_uses {
		if use.expr == at do use.expr = inner
	}
	callee := new(Expr)
	callee.pos, callee.end, callee.v = at.pos, at.pos.offset, Ident{info.name}
	args := make([]Call_Arg, 1)
	args[0] = Call_Arg{pos = at.pos, value = inner}
	at.v = Call{callee = callee, args = args}
	at.res = new_res(Res_Conversion_Data{info, t.args})
	at.type = named_type(info, t.args)
	if rule_of(info) != nil do append(&c.rule_uses, Rule_Use{at, info, c.in_constant})
	return true
}

// What's passed for a `comptime` parameter is written out where it's passed, or is a `comptime` parameter of the function that's passing it on.
@(private = "file")
has_to_be_written_out :: proc(slot: ^Expr, param, label: string, f: ^Fn_Info, type: ^Type) -> bool {
	if name, is_name := slot.v.(Ident); is_name {
		if b := lookup(name.name); b != nil && b.written_out do return true
	}
	scratch := strings.builder_make(context.temp_allocator)
	if written_as_json(&scratch, slot) do return true
	help := "Write the value out. If it comes from outside, look for the function that takes it as it is and returns a `Result`."
	text, is_text := slot.v.(String_Lit)
	worked_out := is_text && len(text.parts) > 0 // as `"at least ${n}"`
	if worked_out do help = "Write the text out without `${...}`, which is only known when the program runs. A `comptime` parameter of this function can pass on text its caller wrote out."
	// Text, which a function takes written out so that it can't hold a value, as a `Refusal`'s message can't. What depends on data is then
	// said by choosing between texts, or by a type of the program's own that answers as what the function makes does, through an interface it says.
	if prune(type) == t_string {
		first := worked_out ? "Write the text out without `${...}`, which is only known when the program runs." : "Write the text out here, as `\"...\"`."
		help = fmt.tprintf("%s If what to say depends on the data, write out one for each case. A `comptime` parameter of this function can pass on text its caller wrote out.", first)
		if said := said_by_whats_made(f); said != "" do help = fmt.tprintf("%s To tell a client something worked out, make a type of your own that says `: %s`, as `%s` does, and return that.", help, said, made_saying)
	}
	error(slot.pos, slot.end, fmt.tprintf("`%s` of `%s` has to be written out, as it's read when the program is built", param, label), help)
	return false
}

// What `said_by_whats_made` found the interface on.
@(private = "file")
made_saying: string

// An interface another package's type says, of the type a function makes or the one it's a method of, or one either holds, as `format.SaysWhere`
// for `format.ProblemIn`: how a type of the program's own can be answered in its place. Nothing for the prelude's, whose interfaces aren't that.
@(private = "file")
said_by_whats_made :: proc(f: ^Fn_Info) -> string {
	if f == nil do return ""
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	walk :: proc(t: ^Type, depth: int, seen: ^map[^Named_Info]bool) -> string {
		t := prune(t)
		if t == nil || depth > 2 || (t.kind != .Named && t.kind != .Variant) || t.info == nil || t.info in seen do return ""
		seen[t.info] = true
		info := t.info
		if !info.is_prelude && info.pkg != c.pkg {
			for i in info.conforms {
				iface := prune(i)
				if iface.kind != .Named || iface.info == nil || iface.info.is_prelude || !iface.info.is_pub do continue
				made_saying = qualified_name(info)
				return qualified_name(iface.info)
			}
		}
		for a in t.args do if said := walk(a, depth + 1, seen); said != "" do return said
		if !info.is_prelude do for field in info.fields do if said := walk(field.type, depth + 1, seen); said != "" do return said
		return ""
	}
	if f.ret != nil do if said := walk(f.ret, 0, &seen); said != "" do return said
	if f.owner != nil do return walk(named_type(f.owner, f.owner.params), 0, &seen)
	return ""
}

// Turns `at` into `Some(at)` as if it had been written that way, so everything after the checker sees nothing new.
@(private = "file")
wrap_in_some :: proc(at: ^Expr, want: ^Type) {
	append(&c.rewrites, Rewrite{at, at^})
	inner := new_clone(at^)
	// Whatever found this expression by its address has to find it at its new place.
	for &use in c.channel_uses {
		if use == at do use = inner
	}
	for &use in c.key_uses {
		if use == at do use = inner
	}
	for &use in c.bound_uses {
		if use.e == at do use.e = inner
	}
	callee := new(Expr)
	callee.pos, callee.end, callee.v = at.pos, at.pos.offset, Ident{"Some"}
	slots := make([]^Expr, 1)
	slots[0] = inner
	args := make([]Call_Arg, 1)
	args[0] = Call_Arg{pos = at.pos, value = inner}
	at.v = Call{callee = callee, args = args}
	at.res = new_res(Res_Variant_Call_Data{option_info, 0, prune(want).args, slots})
	at.type = want
}

@(private = "file")
lift :: proc(e: ^Expr, t, want: ^Type) -> bool {
	if want == nil do return false
	if w := prune(want); w.kind == .Set {
		// `M.Has(1)` where `M? | int` goes is in the one optional member it can be in, unless it's a member as it is.
		if t == nil || assignable(t, w) do return false
		// A number literal is the first it can be, as it is in a union of numbers.
		literal := prune(t).kind == .Var && prune(t).literal != .None
		found: ^Type
		for m in type_members(w) {
			if !lifts_into_option(t, m) || !could_assign(t, prune(m).args[0]) do continue
			if found != nil && !literal do return false
			if found == nil do found = m
		}
		if found == nil || !assignable(t, prune(found).args[0]) do return false
		wrap_in_some(e, found)
		return true
	}
	if !lifts_into_option(t, want) || !assignable(t, prune(want).args[0]) do return false
	wrap_in_some(e, want)
	return true
}

// Whether `assignable` could say yes, without working out any unknowns on the way.
@(private = "file")
could_assign :: proc(got, want: ^Type) -> bool {
	got, want := prune(got), prune(want)
	if got.kind == .Variant && (want.kind == .Named || want.kind == .Variant) && got.info == want.info do return true
	if want.kind == .Named && want.info.kind == .Interface do return true
	if want.kind == .Set {
		if got.kind == .Set {
			for m in type_members(got) do if !could_assign(m, want) do return false
			return true
		}
		for m in type_members(want) do if could_assign(got, m) do return true
		return false
	}
	if got.kind == .Named && want.kind == .Named && got.info == result_info && want.info == result_info {
		return unifiable(got.args[0], want.args[0]) && could_assign(got.args[1], want.args[1])
	}
	return unifiable(got, want)
}

// A branch's value wraps on its own, since the others may already be optional: `if a { 1 } else { None }`.
@(private = "file")
lift_branch :: proc(e: ^Expr, t, expected: ^Type) -> ^Type {
	return expected if lift(e, t, expected) else t
}

// Wraps a block's value as `lift` wraps an expression, once what it joined with turns out optional.
@(private = "file")
lift_last :: proc(b: ^Block, t, want: ^Type) {
	if len(b.stmts) == 0 do return
	if last, is_expr := b.stmts[len(b.stmts) - 1].v.(Expr_Stmt); is_expr do lift_value(last.expr, t, want)
}

@(private = "file")
lift_value :: proc(e: ^Expr, t, want: ^Type) {
	if block, is_block := e.v.(Block_Expr); is_block {
		lift_last(block.block, t, want)
		return
	}
	lift(e, t, want)
}

// The type a literal is checked against when an optional is expected: the `.Red` in `let c: Color? = .Red` means a `Color`.
@(private = "file")
expected_of_literal :: proc(e: ^Expr, expected: ^Type) -> ^Type {
	if expected == nil do return nil
	x := prune(expected)
	if x.kind != .Named || x.info != option_info do return expected
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, List_Lit, Record_Lit, Lambda, Unary:
		return x.args[0]
	case Dot_Name:
		if v.name != "Some" && v.name != "None" do return x.args[0]
	case Call:
		if dot, is_dot := v.callee.v.(Dot_Name); is_dot && dot.name != "Some" && dot.name != "None" do return x.args[0]
	}
	// What says it makes what's inside, as `Ok(...)` where a `Result<T>?` goes does, is wrapped once it's made.
	if says(e, x.args[0]) && !says(e, x) do return x.args[0]
	return expected
}

// What `e` is checked against when a union is expected: the one member it says it makes, as `Some(...)` says an optional and `[...]` a list,
// so that what's inside widens as it would with that member written alone, however deep. Failing that, the one optional member whose value
// it says it makes, as `M.Has(1)` does of `M? | int`, which it's then wrapped in. Otherwise the union, which can still take it as it is.
@(private = "file")
member_written :: proc(e: ^Expr, expected: ^Type) -> ^Type {
	if expected == nil do return nil
	x := prune(expected)
	if x.kind != .Set do return expected
	found: ^Type
	count := 0
	for m in type_members(x) {
		if !says(e, m) do continue
		count += 1
		found = m
	}
	if count > 1 {
		// Several of the same kind, such as `int? | string?`: the one that what's written inside can be.
		count = 0
		for m in type_members(x) {
			if !says(e, m) || !written_fits(e, m) do continue
			count += 1
			found = m
		}
	}
	if count == 1 do return found
	if count > 1 do return expected
	for m in type_members(x) {
		pm := prune(m)
		if pm.kind != .Named || pm.info != option_info || !says(e, pm.args[0]) || !written_fits(e, pm.args[0]) do continue
		count += 1
		found = m
	}
	return found if count == 1 else expected
}

// The type a type's name written at `e` names, if it is one, saying nothing about it either way.
@(private = "file")
type_said_by :: proc(e: ^Expr) -> ^Named_Info {
	#partial switch v in e.v {
	case Ident:
		if lookup(v.name) != nil do return nil
		if info, ok := type_in_scope(v.name, e.pos, e.end, true); ok do return through_alias(info)
	case Field_Expr:
		if pkg := package_named_by(v.base, true); pkg != nil {
			if info, ok := pkg.types[v.name]; ok && info.is_pub do return through_alias(info)
		}
	}
	return nil
}

// What an expression says it makes by how it's written, before it's checked: one type's value or a variant of it, a variant of whichever
// union has one by that name, or a function. Nothing for what only checking can tell, such as a variable or a call of a generic.
@(private = "file")
Made :: struct {
	info:    ^Named_Info,
	variant: string,
	is_fn:   bool,
}

@(private = "file")
made_by :: proc(e: ^Expr, depth := 0) -> Made {
	if depth > 16 do return {}
	has_variant :: proc(info: ^Named_Info, name: string) -> bool {
		for variant in info.variants do if variant.name == name do return true
		return false
	}
	// What a function says it returns, if that's one type.
	returned :: proc(f: ^Fn_Info) -> Made {
		if f == nil || f.ret == nil do return {}
		t := prune(f.ret)
		if (t.kind == .Named || t.kind == .Variant) && t.info.kind != .Interface do return {info = t.info}
		return {}
	}
	#partial switch v in e.v {
	case List_Lit:
		return {info = list_info}
	case Lambda:
		return {is_fn = true}
	case Dot_Name:
		return {variant = v.name}
	case Ident:
		if v.name == "None" && lookup(v.name) == nil do return {info = option_info}
	case Field_Expr:
		if info := type_said_by(v.base); info != nil && has_variant(info, v.name) do return {info = info}
	case Record_Lit:
		if v.target == nil do return {}
		if dot, is_dot := v.target.v.(Dot_Name); is_dot do return {variant = dot.name}
		if info := type_said_by(v.target); info != nil do return {info = info}
		if field, is_field := v.target.v.(Field_Expr); is_field {
			if info := type_said_by(field.base); info != nil do return {info = info}
		}
	case Call:
		#partial switch callee in v.callee.v {
		case Ident:
			if lookup(callee.name) != nil do return {}
			if f, is_fn := fn_in_scope(callee.name, v.callee.pos, v.callee.end, true); is_fn do return returned(f)
			if info, _, ok := global_variant(callee.name); ok do return {info = info}
			if info := type_said_by(v.callee); info != nil do return {info = info}
		case Dot_Name:
			return {variant = callee.name}
		case Field_Expr:
			if info := type_said_by(callee.base); info != nil {
				if has_variant(info, callee.name) do return {info = info}
				if m, ok := info.methods[callee.name]; ok && !m.has_self do return returned(m)
				return {}
			}
			if pkg := package_named_by(callee.base, true); pkg != nil {
				if f, ok := pkg.fns[callee.name]; ok && f.decl.is_pub do return returned(f)
				return {}
			}
			// A method of what the value before it makes, as in `Map.empty().put(k, v)`.
			if before := made_by(callee.base, depth + 1); before.info != nil {
				if m, ok := before.info.methods[callee.name]; ok && m.has_self do return returned(m)
			}
		}
	}
	return {}
}

// Whether `e`, by how it's written, makes a value of `t`'s kind: a list, an optional, one type's value, a variant of a union with that name,
// or a function. Only what it's made of can say more.
@(private = "file")
says :: proc(e: ^Expr, t: ^Type) -> bool {
	made := made_by(e)
	return made_fits(made, t)
}

@(private = "file")
made_fits :: proc(made: Made, t: ^Type) -> bool {
	t := prune(t)
	#partial switch t.kind {
	case .Set:
		for m in type_members(t) do if made_fits(made, m) do return true
	case .Fn:
		return made.is_fn
	case .Named, .Variant:
		if made.info != nil do return t.info == made.info
		if made.variant == "" || t.info.kind != .Union do return false
		for variant in t.info.variants do if variant.name == made.variant do return true
	}
	return false
}

// Whether what's written at `e` could be a `t`, by what it's made of: `Some(1)` can be an `int?` and not a `string?`. True where that
// can't be known before checking it, such as for a call of a function.
@(private = "file")
written_fits :: proc(e: ^Expr, t: ^Type, depth := 0) -> bool {
	t := prune(t)
	if depth > 16 do return true
	#partial switch t.kind {
	case .Var, .Param, .Poison:
		return true
	case .Set:
		for m in type_members(t) do if written_fits(e, m, depth + 1) do return true
		return false
	case .Named:
		if t.info.kind == .Interface do return true
	}
	// A `T` where a `T?` goes is wrapped, so it fits if it fits what's inside.
	lifted :: proc(e: ^Expr, t: ^Type, depth: int) -> bool {
		return t.kind == .Named && t.info == option_info && written_fits(e, t.args[0], depth + 1)
	}
	prim :: proc(t: ^Type, want: proc(p: Prim) -> bool) -> bool {
		return t.kind == .Prim && want(t.prim)
	}
	#partial switch v in e.v {
	case Int_Lit:
		return prim(t, proc(p: Prim) -> bool {return is_int_prim(p) || takes_float_literal(p)}) || lifted(e, t, depth)
	case Float_Lit:
		return prim(t, takes_float_literal) || lifted(e, t, depth)
	case String_Lit:
		return prim(t, proc(p: Prim) -> bool {return p == .String}) || lifted(e, t, depth)
	case Char_Lit:
		return prim(t, proc(p: Prim) -> bool {return p == .Char}) || lifted(e, t, depth)
	case Bool_Lit:
		return prim(t, proc(p: Prim) -> bool {return p == .Bool}) || lifted(e, t, depth)
	case Ident:
		if b := lookup(v.name); b != nil && b.type != nil {
			got := prune(b.type)
			return has_open_var(got) || unifiable(got, t) || got.kind == .Variant && (t.kind == .Named && t.info == got.info) || lifted(e, t, depth)
		}
	}
	if !says(e, t) {
		// What doesn't say what it makes, such as a call of a function, is known once it's checked.
		if !says_anything(e) do return true
		return lifted(e, t, depth)
	}
	#partial switch v in e.v {
	case List_Lit:
		for item in v.items do if !written_fits(item, t.args[0], depth + 1) do return false
	case Call:
		if (t.info == option_info || t.info == result_info) && len(v.args) == 1 && v.args[0].name == "" {
			name := ""
			#partial switch callee in v.callee.v {
			case Ident: name = callee.name
			case Dot_Name: name = callee.name
			case Field_Expr: name = callee.name
			}
			switch name {
			case "Some", "Ok": return written_fits(v.args[0].value, t.args[0], depth + 1)
			case "Err": return len(t.args) < 2 || written_fits(v.args[0].value, t.args[1], depth + 1)
			}
		}
	case Record_Lit:
		// A tuple's parts, by position.
		if name, is_name := v.target.v.(Ident); is_name && strings.has_prefix(name.name, "$Tuple") && t.kind == .Named && len(t.args) == len(v.fields) {
			for f, i in v.fields do if !written_fits(f.value, t.args[i], depth + 1) do return false
		}
	}
	return true
}

@(private = "file")
says_anything :: proc(e: ^Expr) -> bool {
	made := made_by(e)
	return made.info != nil || made.variant != "" || made.is_fn
}

// Whether `a` and `b` could be made the same, as `unify` would, without making them so.
@(private = "file")
unifiable :: proc(a, b: ^Type, depth := 0) -> bool {
	a, b := prune(a), prune(b)
	if a == b || a.kind == .Poison || b.kind == .Poison || depth > 32 do return true
	if a.kind == .Var && b.kind == .Var do return a.literal == .None || b.literal == .None || a.literal == b.literal
	if b.kind == .Var do a, b = b, a
	if a.kind == .Var {
		switch a.literal {
		case .None: return !occurs(a, b)
		case .Int: return b.kind == .Prim && is_int_prim(b.prim) || b.kind == .Param && is_arithmetic(b)
		case .Float: return b.kind == .Prim && takes_float_literal(b.prim)
		}
	}
	if a.kind != b.kind do return false
	#partial switch a.kind {
	case .Never, .Void:
		return true
	case .Prim:
		return a.prim == b.prim
	case .Named, .Variant:
		if a.info != b.info || len(a.args) != len(b.args) || a.kind == .Variant && a.variant != b.variant do return false
		for x, i in a.args do if !unifiable(x, b.args[i], depth + 1) do return false
		return true
	case .Fn:
		if len(a.params) != len(b.params) do return false
		for x, i in a.params do if !unifiable(x, b.params[i], depth + 1) do return false
		return unifiable(a.ret, b.ret, depth + 1)
	case .Set:
		return types_equal(a, b)
	}
	return false
}

// Whether a type has an unknown in it that nothing has said anything about, as `None` and `[]` do. A number literal's has said it's a number.
@(private = "file")
has_open_var :: proc(t: ^Type, depth := 0) -> bool {
	t := prune(t)
	if t == nil || depth > 32 do return false
	#partial switch t.kind {
	case .Var:
		return t.literal == .None
	case .Named, .Variant:
		for a in t.args do if has_open_var(a, depth + 1) do return true
	case .Fn:
		for a in t.params do if has_open_var(a, depth + 1) do return true
		return has_open_var(t.ret, depth + 1)
	}
	return false
}

// `.get("/", user)`, where `user` returns a `Response` and a `fn(Request): Reply` is wanted. Its result has to be converted, as a closure's
// last value is, so it becomes the closure `(a) => user(a)`. Only for a function by name, which is the same function each time it's read. One
// that takes more, all with defaults past what's wanted, is the closure that calls it with those. One whose result is only dropped needn't be
// made one, as any function value is called that way, but it's quicker: see `drops_its_result`.
@(private = "file")
wrap_named_fn :: proc(at: ^Expr, got, want: ^Type) -> bool {
	if at == nil do return false
	if _, by_name := at.res.(Res_Fn); !by_name do return false
	g, w := prune(got), prune(want)
	if g.kind != .Fn || w.kind != .Fn || len(g.params) < len(w.params) do return false
	// One whose last parameters have defaults goes where fewer are wanted, as `debug` does for a `fn(T): string`, and they're filled in.
	fewer := len(g.params) > len(w.params)
	f := at.res.(Res_Fn).f
	if fewer {
		for i in len(w.params) ..< len(g.params) {
			if i >= len(f.decl.args) || f.decl.args[i].default == nil do return false
		}
	}
	for p, i in w.params {
		if !unify(g.params[i], p) do return false
	}
	ret := prune(w.ret)
	if ret.kind == .Void && !fewer && prune(g.ret).kind == .Void do return false
	if ret.kind != .Void && !assignable(g.ret, ret) && !(lifts_into_option(g.ret, ret) && assignable(g.ret, ret.args[0])) do return false

	params := make([]Lambda_Param, len(w.params))
	args := make([]Call_Arg, len(w.params))
	for _, i in params {
		// A name nobody can write, so it can't be anything else's.
		name := fmt.aprintf("%d", i + 1)
		params[i] = Lambda_Param{name = name, pos = at.pos}
		arg := new(Expr)
		arg.pos, arg.end, arg.v = at.pos, at.end, Ident{name}
		// One with a default is passed by name, as a call has to.
		args[i] = Call_Arg{name = i < len(f.decl.args) && f.decl.args[i].default != nil ? f.decl.args[i].name : "", pos = at.pos, value = arg}
	}
	call := new(Expr)
	call.pos, call.end, call.v = at.pos, at.end, Call{callee = new_clone(at^), args = args}
	body := call
	// Where nothing is wanted back, what it gives is dropped, as it is for a function that takes only what's wanted.
	if ret.kind == .Void && prune(g.ret).kind != .Void {
		dropped := new(Stmt)
		dropped.pos, dropped.end, dropped.v = at.pos, at.end, Let_Stmt{name = "_", name_pos = at.pos, name_end = at.end, value = call}
		stmts := make([]^Stmt, 1)
		stmts[0] = dropped
		block := new(Block)
		block.pos, block.end, block.close, block.stmts = at.pos, at.end, at.pos, stmts
		body = new(Expr)
		body.pos, body.end, body.v = at.pos, at.end, Block_Expr{block}
	}
	append(&c.rewrites, Rewrite{at, at^})
	at.v = Lambda{params = params, body = body}
	at.res = nil
	at.type = check_lambda(at, at.v.(Lambda), want)
	return assignable(at.type, want)
}

// Whether this is a function by name that gives a value, going where a `fn` that gives nothing is wanted. Making it a closure here is only
// quicker: any other function value is called that way through an adapter. A
// closure the checker writes calls the function directly, and the adapter calls the value's own closure, which calls it: through a loop
// that calls a function by name, that measured 25 to 40% slower.
@(private = "file")
drops_its_result :: proc(at: ^Expr, got, want: ^Type) -> bool {
	if at == nil do return false
	if _, by_name := at.res.(Res_Fn); !by_name do return false
	g, w := prune(got), prune(want)
	return g.kind == .Fn && w.kind == .Fn && prune(w.ret).kind == .Void && g.ret != nil && prune(g.ret).kind != .Void
}

// The first parameter past `given` that has no default, of a function by name, so it can't go where a `fn` that takes `given` is wanted: or "".
@(private = "file")
lacks_default :: proc(at: ^Expr, given: int) -> string {
	if at == nil do return ""
	res, by_name := at.res.(Res_Fn)
	if !by_name || res.f == nil || res.f.decl == nil do return ""
	for arg, i in res.f.decl.args do if i >= given && arg.default == nil do return arg.name
	return ""
}

@(private = "file")
wants_duration :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t.kind == .Named && t.info == option_info && len(t.args) == 1 do t = prune(t.args[0])
	return t.kind == .Named && t.info.is_prelude && t.info.name == "Duration"
}

// Reports a mismatch if `got` can't go where `want` is expected, with the most helpful explanation available. Not for what an error
// has been said about already: a type with an error in it, or an expression with one inside, would only say that again.
coerce :: proc(got, want: ^Type, at: ^Expr, what: string = "", may_lift := true, label_format := "") -> bool {
	if may_lift && lift(at, got, want) {
		note_made_value(at, got, want)
		return true
	}
	// A function by name that gives something, where one that gives nothing is wanted: a closure that drops what it gives, as C can't
	// call one as the other.
	if drops_its_result(at, got, want) && wrap_named_fn(at, got, want) do return true
	if assignable(got, want) {
		note_interface_value(at, got, want)
		note_made_value(at, got, want)
		return true
	}
	if wrap_named_fn(at, got, want) do return true
	if has_poison(got) || has_poison(want) || errors_within(at.pos, at.end) do return false
	// Format the label only when there's a diagnostic to give.
	what := label_format != "" ? fmt.tprintf(label_format, what) : what
	g, w := prune(got), prune(want)
	message := fmt.tprintf("expected `%s`, but this is `%s`", type_name(w), type_name(g))
	if what != "" do message = fmt.tprintf("%s: expected `%s`, but this is `%s`", what, type_name(w), type_name(g))
	help := ""
	gives_int := g == t_int || (g.kind == .Var && g.literal == .Int)
	ambiguous := ambiguous_members(g, w)
	switch {
	case len(ambiguous) > 1:
		names := make([dynamic]string, context.temp_allocator)
		for m in ambiguous do append(&names, fmt.tprintf("`%s`", type_name(m)))
		listed := fmt.tprintf("%s or %s", strings.join(names[:len(names) - 1], ", ", context.temp_allocator), names[len(names) - 1])
		message = fmt.tprintf("this could be %s, and nothing says which", listed)
		if what != "" && !strings.has_prefix(what, "this ") do message = fmt.tprintf("%s: %s", what, message)
		help = fmt.tprintf("Say which with a `let` first, as in `let value: %s = %s`, and use `value` here.", type_name(ambiguous[0]), written(at, "..."))
	case wants_duration(w) && (g.kind == .Var && g.literal != .None || g.kind == .Prim && (is_int_prim(g.prim) || is_float_prim(g.prim))):
		help = "Write `Duration.millis(n)` or `Duration.seconds(n)`, which say the unit."
	case what == "this query parameter" && w.kind == .Named && w.info == list_info && prune(w.args[0]).kind == .Var && !(g.kind == .Named && g.info == list_info):
		message = fmt.tprintf("a list of rows goes here, and this is `%s`", type_name(g))
		help = "For one value, write `= ${x}`, or `values (${a}, ${b})`. `values ${rows}` and `in (${list})` take a list."
		// `bag.map(...)` straight in a query is read as a list's, for what it maps without making the list.
		if g.kind == .Named && g.info.pkg != c.prelude && "map" in g.info.methods do help = "Make the list first, as `let rows = bag.map(...)`, and write `${rows}`. A list of rows has to be a `List`."
		// A `Set` of values for `in (...)`, which only a list is spread into.
		if _, is_call := at.v.(Call); !is_call && g.kind == .Named && "toList" in g.info.methods {
			message = fmt.tprintf("a `List` goes here, and this is `%s`", type_name(g))
			help = fmt.tprintf("`in (${{...}})` and `values ${{...}}` take a `List`: write `${{%s.toList()}}`.", written(at))
		}
	case what == "this query parameter" && is_time_type(w, "Instant") && is_time_type(g, "ZonedDateTime"):
		// A `timestamptz` keeps the moment and not the zone, as `day.startOfDay(zone)` against `due_at`.
		value := written(at, "value")
		if strings.contains_any(value, " ?") do value = fmt.tprintf("(%s)", value)
		help = fmt.tprintf("Write `${{%s.instant}}`, as a `timestamptz` holds the moment and not its zone. To keep the zone too, store it in a column of its own and bind the two with `column t.x: ZonedDateTime`.", value)
	case g.kind == .Named && g.info == option_info && types_equal(g.args[0], w):
		help = fmt.tprintf("This might be empty. Handle that with `??`, `match`, or `let x = value else {{ ... }}`.")
	case g.kind == .Named && g.info == list_info && w.kind == .Named && w.info == list_info && len(g.args) == 1 && len(w.args) == 1 && prune(g.args[0]).kind == .Named && prune(g.args[0]).info == option_info && types_equal(prune(g.args[0]).args[0], w.args[0]):
		help = "Leave out the `None`s with `.filterMap(x => x)`."
		// A NULL element goes in only where a column can hold one, as a NULL does.
		if what == "this query parameter" {
			help = "Leave them out with `.filterMap(x => x)`. A `None` is written as NULL only to an array column that can hold one, and anywhere else it would match nothing, as `x in (..., NULL)` never matches the NULL."
		} else if c.sql_engines["postgres"] != nil do help = "Leave them out with `.filterMap(x => x)` or with `array_remove(tags, NULL)` in the query, or say none ever is with `column posts.tags: List<string>`. A PostgreSQL array can hold NULL unless something rules it out."
	case w.kind == .Named && w.info == option_info && (types_equal(w.args[0], g) || g.kind == .Var):
		help = "Write `Some(...)` here: this is one place it isn't added for you."
	case refusal_for_error(g, w):
		// A value made with a rule fails with a `Refusal`, which a `Result` written before it did says is an `Error`.
		text := written(at, "")
		contexted := text != "" ? fmt.tprintf("`%s.context(\"doing what\")`", text) : "`.context(\"doing what\")` after it"
		_, ruled := ruled_make(at)
		help = fmt.tprintf("%s fails with a `Refusal`, a code and message for whoever gave the value. Write `%s` where this is declared to keep them, or %s to make an `Error` of it.", ruled ? "A value made with a rule" : "This", fmt.tprintf("Result<%s, Refusal>", type_name(w.args[0])), contexted)
	case g.kind == .Named && g.info == result_info && types_equal(g.args[0], w) && asks_its_rule(at):
		help = fmt.tprintf("Use `try` to pass the error on, `match` to handle it, or `.expect(\"why\")` where it can't break the rule. `%s`'s rule is checked when the program runs.", type_name(w))
	case g.kind == .Named && g.info == result_info && types_equal(g.args[0], w):
		help = "This can fail. Use `try` to pass the error on, or `match` to handle it."
	case w.kind == .Named && w.info == result_info && (types_equal(w.args[0], g) || prune(w.args[0]).kind == .Var):
		help = "Wrap it in `Ok(...)` to return it."
	case w.kind == .Named && w.info == option_info && g.kind == .Named && g.info == result_info && types_equal(w.args[0], g.args[0]):
		help = "Use `.ok()` to make it optional, without why it failed."
	case g.kind == .Fn && w.kind == .Fn && len(g.params) > len(w.params) && lacks_default(at, len(w.params)) != "":
		help = fmt.tprintf("Its parameter `%s` has no default, so it can't be left out. A function goes where one that takes fewer is wanted only when each parameter past those has a default.", lacks_default(at, len(w.params)))
	case g.kind == .Fn && w.kind == .Fn && g.mutable && !w.mutable:
		message = type_captured(g) != "" ? fmt.tprintf("this closure captures `%s`, which can change, so it can't be used where a plain `fn` is expected", type_captured(g)) : fmt.tprintf("a `mutable fn` can't be used where a plain `fn` is expected")
		help = "Copy what it needs into a `let` of immutable data first. A plain `fn` may run on another task, so it can only capture immutable values."
		if g.captured_written do help = fmt.tprintf("Send the changes through a `Channel`, or share `%s` in an `Atom`: `let %s = tasks.Atom.new(...)`, and `%s.update(...)` in the closure. A plain `fn` may run on another task, so it can't change what it captures.", type_captured(g), type_captured(g), type_captured(g))
	case w.kind == .Named && w.info.kind == .Interface && w.info.is_prelude && w.info.name == "Located":
		message, help = not_that_place(g, w)
		poison_unknowns(g)
	case w.kind == .Named && w.info.kind == .Interface && g.kind == .Param && g.is_self:
		// A default's `self`, which has no name to say it's one, and is whatever type takes the default.
		message = fmt.tprintf("a default sees `self` only as `%s`, so it can't be held as `%s`", self_seen_through(g), type_name(w))
		help = fmt.tprintf("Give it to a function of a `T: %s`, which asks it of each type that takes the default, or leave the default out and write the method on each type.", bound_name(w))
	case w.kind == .Named && w.info.kind == .Interface:
		if said, fix := undeclared(as_written(g), w); said != "" {
			message, help = said, fix
			break
		}
		message = fmt.tprintf("`%s` doesn't implement `%s`: %s", type_name(g), type_name(w), implements(as_written(g), w))
		help = interface_sharing_help(g, w)
	case char_and_string(w, g):
		help = "Write a `Char` in single quotes, as `'a'`. Text in double quotes is a `string`."
	case g == t_char && w.kind == .Prim && is_int_prim(w.prim):
		// Only a pattern on a byte, or a comparison with one, takes a character as its byte. See `char_as_byte`.
		help = fmt.tprintf("Use `%s.code()` for its number. A `Char` isn't a number.", written(at, "c"))
	case w == t_int && g.kind == .Named && g.info.name == "Duration":
		help = fmt.tprintf("Convert it in the unit that's wanted, as `%s.wholeMillis()` for whole milliseconds.", written(at))
	case what == "what this change sets" && g.kind == .Named && g.info.kind == .Distinct && g.info.base != nil && types_equal(g.info.base, w):
		// A change can't be opened as a parameter can, so the column has to be said to hold the type.
		help = fmt.tprintf("Add a line after the `schema`, as `column users.name: %s` with your table and column, to read and write the column as a `%s`.", g.info.name, type_name(g))
	case what == "this query parameter" && makes_one(w, g) && holds_one(at, w):
		help = fmt.tprintf("`%s` is a `%s` already, which this column is read and written as: write `${{%s}}`.", written(at.v.(Field_Expr).base), type_name(w), written(at.v.(Field_Expr).base))
	case what == "this query parameter" && untyped_on_sqlite(g, w):
		help = fmt.tprintf("If it's a %s here, say so in the query: `cast(${{%s}} as %s)`. SQLite binds a parameter as text when the query doesn't say its type.", g == t_bool ? "`bool`" : "number", written(at), g == t_bool ? "boolean" : g.kind == .Prim && is_float_prim(g.prim) || g.kind == .Var && g.literal == .Float ? "real" : "integer")
	case w == t_string && (g.kind == .Prim || (g.kind == .Var && g.literal != .None) || shows_itself(g)):
		help = fmt.tprintf("Show it as text with interpolation: `\"${{%s}}\"`.", written(at))
	case w.kind == .Prim && (is_int_prim(w.prim) || is_float_prim(w.prim)) && (g.kind == .Var && g.literal != .None || g.kind == .Prim && (is_int_prim(g.prim) || is_float_prim(g.prim))):
		help = fmt.tprintf("Sloppy has no implicit conversions. Write `%s(%s)` to convert it.", type_name(w), written(at))
	case g.kind == .Fn && w.kind == .Fn && len(g.params) == len(w.params) && prune(w.ret).kind != .Void && !types_equal(g.ret, w.ret) && (assignable(g.ret, w.ret) || lifts_into_option(g.ret, w.ret) && assignable(g.ret, prune(w.ret).args[0])):
		// Its result has to be converted to fit, widened or made an option, which a function held in a variable doesn't get. A closure does,
		// and so does a function by name, which is made into one.
		params := make([dynamic]string, context.temp_allocator)
		for _, i in g.params do append(&params, fmt.tprintf("a%d", i + 1))
		listed := strings.join(params[:], ", ", context.temp_allocator)
		help = fmt.tprintf("It returns `%s`, and that has to be converted to `%s`. A closure does that: `(%s) => %s(%s)`.", type_name(g.ret), type_name(w.ret), listed, written(at), listed)
	case w.kind == .Named && w.info.database != nil:
		help = fmt.tprintf("A `Db` can be any database, so it doesn't become a `%s`. Make one with `%s.%s(...)`, and pass that along.", w.info.name, w.info.name, w.info.database.pkg.engine == "sqlite" ? "open" : "connect")
	case makes_one(w, g):
		help = fmt.tprintf("Write `%s(%s)` to make one.", type_written_at(w.info, at.pos.offset), written(at, "..."))
	case w.kind == .Named && w.info.base != nil && types_equal(w.info.base, g):
		help = fmt.tprintf("Write `%s(...)` to make one.", w.info.name)
	case g.kind == .Named && g.info.kind == .Distinct && g.info.base != nil && types_equal(g.info.base, w):
		help = fmt.tprintf("Write `%s` for what it holds.", held_text(at, g.info))
	}
	place, captured := Captured_At{at.pos, at.end}, false
	if g.kind == .Fn && w.kind == .Fn && g.mutable && !w.mutable && type_captured(g) != "" do place, captured = captured_place(at, type_captured(g))
	if !captured do place = {written_start(at), at.end}
	d := error(place.pos, place.end, message, help)
	if captured do relate(d, at.pos, closure_head(at), "the closure")
	// These fixes can only go one way, and don't change what's being asked for.
	// Only for what's passed or returned: what's in a top-level value has to be a constant, which these wouldn't be.
	argument := strings.has_prefix(what, "the argument")
	if text := written(at, ""); text != "" && (argument || what == "this return" || what == "") {
		switch {
		case w == t_string && argument && (g.kind == .Prim || (g.kind == .Var && g.literal != .None)):
			fixed(d, at.pos.offset, at.end, fmt.tprintf("\"${{%s}}\"", text))
		case w.kind == .Prim && g.kind == .Prim && converts_exactly(g.prim, w.prim):
			fixed(d, at.pos.offset, at.end, fmt.tprintf("%s(%s)", type_name(w), text))
		case w.kind == .Named && w.info == error_info && g == t_string:
			fixed(d, at.pos.offset, at.end, fmt.tprintf("Error(%s)", text))
		case makes_one(w, g):
			fixed(d, at.pos.offset, at.end, fmt.tprintf("%s(%s)", type_written_at(w.info, at.pos.offset), text))
		case g.kind == .Named && g.info.kind == .Distinct && g.info.base != nil && types_equal(g.info.base, w) && !held_hidden(g.info):
			fixed(d, at.pos.offset, at.end, held_text(at, g.info))
		}
	} else if text != "" && makes_one(w, g) && (what == "this default" || strings.has_prefix(what, "the field")) {
		// Making one is still a constant, so this goes in a record's field or a default too.
		fixed(d, at.pos.offset, at.end, fmt.tprintf("%s(%s)", type_written_at(w.info, at.pos.offset), text))
	}
	return false
}

// Whether `g` can make the type of one value `w`, as in `UserId(n)`: `g` is what it holds, or a number literal for one that holds a number. Only
// where `w` can be made, which an opaque one can't outside its package.
@(private = "file")
makes_one :: proc(w, g: ^Type) -> bool {
	if w.kind != .Named || w.info.kind != .Distinct || w.info.base == nil do return false
	if w.info.is_opaque && w.info.pkg != c.pkg do return false
	base := prune(w.info.base)
	if g.kind == .Var && g.literal != .None do return base.kind == .Prim && (takes_float_literal(base.prim) || g.literal == .Int && is_int_prim(base.prim))
	return types_equal(base, g)
}

// `b.url.value` where a `Url` goes: what's held was taken out of the very thing that's wanted.
@(private = "file")
holds_one :: proc(at: ^Expr, w: ^Type) -> bool {
	field, is_field := at.v.(Field_Expr)
	if !is_field || field.base == nil || field.base.type == nil do return false
	return types_equal(prune(field.base.type), w)
}

// Bindings outlive their block, but the list used to look them up doesn't.
push_scope :: proc() {
	s := c.free_scopes
	if s == nil do s = new(Scope)
	else do c.free_scopes = s.parent
	s.parent = c.scope
	c.scope = s
}

pop_scope :: proc() {
	s := c.scope
	c.scope = s.parent
	// Don't pay to clear a large map for every subsequent small block.
	if s.by_name != nil do return
	clear(&s.bindings)
	s.parent = c.free_scopes
	c.free_scopes = s
}

declare :: proc(name: string, type: ^Type, is_var: bool, pos: Pos, end: int) -> ^Binding {
	b := new(Binding)
	b.name, b.type, b.is_var, b.lambda_depth, b.pos, b.end = name, type, is_var, c.lambda_depth, pos, end
	c.next_binding += 1
	b.id = c.next_binding
	if name != "_" {
		// Generated code can have names that are only sometimes needed.
		if !is_made_name(name) do append(&c.locals, b)
		if existing, taken := scope_get(c.scope, name); taken && existing != nil {
			relate(error(pos, end, fmt.tprintf("`%s` is already declared in this block", name)), existing.pos, existing.end, "first declared here")
		}
		scope_put(c.scope, name, b)
	}
	return b
}

lookup :: proc(name: string) -> ^Binding {
	for s := c.scope; s != nil; s = s.parent {
		if b, ok := scope_get(s, name); ok do return b
	}
	return nil
}

@(private = "file")
check_field_defaults :: proc(ast: ^File_AST) {
	for d in ast.types {
		info := c.pkg.types[d.name]
		if info == nil || info.type_decl != d do continue
		for f in info.fields do check_field_default(f, info.params)
		for v in info.variants {
			for f in v.fields do check_field_default(f, info.params)
		}
	}
}

// Checks a field's default once, where it's written, with only the top level in scope. A constant that leaves the field out gets here before `check_field_defaults`
// does. Returns false while it's still being checked: then a literal in it needs it, and generating code for that would never end.
check_field_default :: proc(f: Field, params: []^Type) -> bool {
	if f.default == nil do return true
	state, known := c.field_defaults[f.default]
	if known do return state
	c.field_defaults[f.default] = false
	saved_body, saved_scope, saved_depth, saved_constant := c.body, c.scope, c.lambda_depth, c.in_constant
	saved_params, saved_frames, saved_made := c.type_params, lambda_frames, c.made_into
	c.made_into = new([dynamic]Box_Use)
	c.default_made[f.default] = c.made_into
	body := Body {
		name = f.name,
		ret  = t_void,
	}
	scope := Scope{}
	c.body, c.scope, c.lambda_depth, c.in_constant = &body, &scope, 0, false
	c.type_params, lambda_frames = params, nil
	coerce(check_expr(f.default, f.type), f.type, f.default, "this default")
	c.body, c.scope, c.lambda_depth, c.in_constant = saved_body, saved_scope, saved_depth, saved_constant
	c.type_params, lambda_frames, c.made_into = saved_params, saved_frames, saved_made
	c.field_defaults[f.default] = true
	return true
}

check_bodies :: proc(ast: ^File_AST) {
	before := enter_phase(.Check)
	defer enter_phase(before)
	for b in c.starting do check_started_let(b)
	clear(&c.starting)
	for d in ast.fns {
		f := find_fn(d)
		if f == nil do continue
		if d.is_generated && d.body == nil do continue // its type has been reported, and there's nothing more to say
		if d.is_generated && f.owner != nil && is_wire_method(d.name) do continue // when code generation first reaches it: see `ready_wire_method`
		// The prelude's own functions, and a library's, wait until something calls one or code generation reaches it: see `ready_body`. A
		// program uses few of them, and checking them all was a third of what a small program took.
		if lazy_bodies && d.body != nil && (c.in_prelude && c.pkg == c.prelude && ast == c.prelude.ast || !c.in_prelude && c.pkg != c.root && c.pkg.lib != nil) do continue
		fn_return(f, d.pos, d.end)
		// Leaving the return type out says it returns nothing, so it only has to be written for a value. A method can leave out what the
		// interface it's for says, as that's written where the interface is.
		if d.is_pub && !d.is_generated && !f.ret_said && d.ret == nil && d.body != nil && f.ret != nil && prune(f.ret).kind != .Void && prune(f.ret).kind != .Never && prune(f.ret).kind != .Poison {
			problem := error(d.pos, d.end, fmt.tprintf("`pub fn %s` needs an explicit return type", d.name), fmt.tprintf("Write `: %s` after the parameters. Public signatures are written out, so a package can be checked on its own.", type_name(f.ret)))
			// A type that can't be written, such as something still unknown or a query's row, can't be the fix.
			if d.body != nil && can_be_spelled(f.ret) {
				at := d.body.pos.offset
				for at > 0 && checked_text()[at - 1] == ' ' do at -= 1
				fixed(problem, at, at, fmt.tprintf(": %s", type_name(f.ret)))
			}
		}
		if d.body == nil && !c.in_prelude && !d.is_extern && !is_decimal_pkg(c.pkg) && !is_layout_of(f) {
			error(d.pos, d.end, fmt.tprintf("`%s` has no body", d.shown_as != "" ? d.shown_as : d.name))
		}
		// Defaults are normally checked with the body, and worked out where the function is called.
		if d.body == nil && c.in_prelude {
			for a, i in d.args {
				if a.default != nil do coerce(check_expr(a.default, f.params[i].type), f.params[i].type, a.default)
			}
		}
	}
	check_test_only(ast)
	// A package's tests are checked only when it's what's being built; what imports it needn't wait for them or answer for them.
	if c.pkg == c.root {
		for d in ast.tests {
			check_test(d)
		}
	}
}

// What a database's own type lacks, it has as its engine's `Db`: `transaction`, `close`, and this package's queries on `Db`, which a
// named database can run as any connection can. `Db` itself has what's generated for it here.
@(private = "file")
database_method :: proc(info: ^Named_Info, name: string) -> (^Fn_Info, bool) {
	if methods, has := c.pkg.db_methods[info]; has {
		if f, ok := methods[name]; ok do return f, true
	}
	if info.database != nil {
		if methods, has := c.pkg.db_methods[info.database]; has && strings.has_prefix(name, "$sql_") {
			if f, ok := methods[name]; ok do return f, true
		}
		if f, ok := info.database.methods[name]; ok do return f, true
	}
	return nil, false
}

// A query in a package with more than one database is a method of each one it checks against. This is for a receiver that isn't one of them.
@(private = "file")
query_not_on :: proc(at: ^Expr, receiver: ^Type, name: string) {
	key := ""
	if receiver.kind == .Named do key = receiver.info.pkg == c.pkg || is_sql_pkg(receiver.info.pkg) ? receiver.info.name : database_key(receiver.info.pkg, receiver.info.name)
	failures := c.pkg.sql_failures[name] if name in c.pkg.sql_failures else nil
	if said, ok := failures[key]; ok && receiver.kind == .Named {
		for d in said {
			told := d
			if told.help == "" do told.help = fmt.tprintf("This is checked against the schema of `%s`, which is what it's on.", receiver.info.name)
			append(&c.file.diagnostics, told)
		}
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	for each in c.pkg.databases do append(&names, fmt.tprintf("`%s`", each))
	help := "A query is checked against the schema of the database it's on, so what it's on has to be one of those."
	if receiver.kind == .Named && receiver.info.database != nil && receiver.info.pkg != c.pkg {
		from := receiver.info.pkg
		if slice.contains(from.sql_public[:], receiver.info.name) {
			help = fmt.tprintf("Its schema is `%s`'s, which this package would have to import to read it: `import %s`.", from.path, import_path(from))
		} else {
			help = fmt.tprintf("`%s`'s `schema` in `%s` isn't `pub schema`, so only `%s` can have queries on it.", receiver.info.name, from.path, from.path)
		}
	}
	error(at.pos, at.end, fmt.tprintf("this query is on a `%s`, and this package's queries are on %s", type_name(receiver), join_or(names[:])), help)
}

@(private = "file")
join_or :: proc(items: []string) -> string {
	if len(items) <= 1 do return strings.join(items, "")
	return fmt.tprintf("%s or %s", strings.join(items[:len(items) - 1], ", "), items[len(items) - 1])
}

@(private = "file")
find_fn :: proc(d: ^Fn_Decl) -> ^Fn_Info {
	if d.default_of != nil {
		info := c.pkg.types[d.owner]
		if info == nil || info.iface_decl != d.default_of do return nil
		f := info.method_defaults[d.name]
		return f if f != nil && f.decl == d else nil
	}
	if d.owner == "" {
		f := c.pkg.fns[d.name]
		return f if f != nil && f.decl == d else nil
	}
	if d.owner == "Db" || d.owner in c.pkg.foreign_owners {
		for _, methods in c.pkg.db_methods {
			if f, ok := methods[d.name]; ok && f.decl == d do return f
		}
	}
	if info, ok := c.pkg.types[d.owner]; ok {
		f := info.methods[d.name]
		return f if f != nil && f.decl == d else nil
	}
	if t, ok := c.prims[d.owner]; ok {
		f := t.info.methods[d.name]
		return f if f != nil && f.decl == d else nil
	}
	return nil
}

// A function's return type, checking its body first if the type has to be inferred from it.
fn_return :: proc(f: ^Fn_Info, pos: Pos, end: int) -> ^Type {
	if f.decl.body == nil do return f.ret
	// One type's wire method calling another's, as a record's does its view's, checks it with its `T`s taken to be `Marshal`, as code generation would.
	if f.state == .Unchecked && f.decl.is_generated && f.owner != nil && is_wire_method(f.name) {
		kept := make([][]^Type, len(f.owner.params), context.temp_allocator)
		for p, i in f.owner.params {
			kept[i] = type_constraints(p)
			if !is_marshal(p) do type_extra_mut(p).constraints = slice.concatenate([][]^Type{type_constraints(p), {marker(marshal_info)}})
		}
		// What its body gives to a bound is asked now, while that's so, and not with everything else at the end.
		before := len(c.bound_uses)
		check_fn_body(f)
		for use in c.bound_uses[before:] do note_wire_edge(use)
		for use in c.bound_uses[before:] {
			at := enter_written(use.e)
			check_bound_use(use)
			leave_written(at)
		}
		resize(&c.bound_uses, before)
		for p, i in f.owner.params do type_extra_mut(p).constraints = kept[i]
	}
	if f.state == .Unchecked && f.pkg != nil && f.pkg != c.pkg && (f.pkg == c.prelude || f.pkg.lib != nil) {
		// One of the prelude's own or a library's, which waited until something called it: it's checked where it's written, wherever the call is.
		saved_pkg, saved_file, saved_prelude, saved_reached := c.pkg, c.file, c.in_prelude, c.reached
		c.pkg, c.file, c.in_prelude = f.pkg, f.pkg.file, f.pkg == c.prelude
		// The program's call that reached it, which an error in it points at too. Through more of the library, it's still that call.
		if c.reached.file == nil && saved_pkg != nil && saved_pkg.lib == nil && saved_pkg != c.prelude do c.reached = {saved_file, pos, end}
		marks := [?]int{len(c.int_literals), len(c.rule_uses), len(c.channel_uses), len(c.bound_uses), len(c.key_uses), len(c.locals)}
		check_fn_body(f)
		// What it left for later, to be checked in its file too. What a function it called left has said where already.
		append(&c.reached_files, Reached_File{f.pkg.file, c.reached})
		from := len(c.reached_files)
		note :: proc(key: rawptr, from: int) {
			if key != nil && key not_in c.reached_by do c.reached_by[key] = from
		}
		for use in c.int_literals[marks[0]:] do note(use.expr, from)
		for use in c.rule_uses[marks[1]:] do note(use.expr, from)
		for use in c.channel_uses[marks[2]:] do note(use, from)
		for use in c.bound_uses[marks[3]:] do note(use.e, from)
		for use in c.key_uses[marks[4]:] do note(use, from)
		for b in c.locals[min(marks[5], len(c.locals)):] do note(b, from)
		c.pkg, c.file, c.in_prelude, c.reached = saved_pkg, saved_file, saved_prelude, saved_reached
	}
	if f.state == .Unchecked do check_fn_body(f)
	if f.ret != nil do return f.ret
	if f.state == .Checking {
		// With no `return x` in it, there's nothing to depend on. A `try` needs one too.
		if !f.decl.returns_value do return t_void
		label := f.owner != nil ? fmt.tprintf("%s.%s", f.owner.name, f.name) : f.name
		error(pos, end, fmt.tprintf("`%s`'s return type depends on itself, so it can't be inferred", label), fmt.tprintf("Write the return type on `%s`.", label))
		return t_poison
	}
	return t_poison
}

check_fn_body :: proc(f: ^Fn_Info) {
	if f.decl.format_of != nil do write_format_body(f)
	// A rule that gives a `string?` and not a `bool`, which is only known from what its other function turns out to return.
	if d := f.decl.rule_of; d != nil && f.decl.is_generated && f.pkg != nil && f.name == rule_fn_name(d.name) {
		if why := f.pkg.fns[rule_why_name(d.name)]; why != nil && why.decl.rule_of == d {
			if gives := prune(fn_return(why, d.rule.pos, d.rule.end)); gives != nil && gives.kind == .Named && gives.info == option_info {
				rule_holds_when_none(f.decl)
			}
		}
	}
	// What a build calls to work out what an `inline for` goes over is that loop's own words again, so anything wrong with them is said
	// where they're written, and here it only means the loop stays a loop.
	asks_a_loop, said_before := strings.has_prefix(f.name, "$ctEval_") && f.decl.is_generated, len(c.file.diagnostics)
	defer if asks_a_loop && len(c.file.diagnostics) > said_before {
		resize(&c.file.diagnostics, said_before)
		f.decl.not_asked = true
	}
	f.state = .Checking
	saved_body, saved_scope, saved_depth := c.body, c.scope, c.lambda_depth
	saved_lets, saved_params, saved_frames := c.lets, c.type_params, lambda_frames
	saved_component, saved_fn, saved_made := c.in_component, c.in_fn, c.made_into
	saved_binding, saved_paths, saved_again := c.next_binding, c.open_paths, c.can_pass_again
	saved_generated, saved_generated_at := c.generated, c.generated_at
	c.generated, c.generated_at = nil, nil
	if source, merged := merged_sources[f.decl]; merged && source.path == "<generated from SQL>" do c.generated, c.generated_at = source, f.decl.written_at
	defer {
		c.generated, c.generated_at = saved_generated, saved_generated_at
		c.body, c.scope, c.lambda_depth = saved_body, saved_scope, saved_depth
		c.lets, c.type_params, lambda_frames = saved_lets, saved_params, saved_frames
		c.open_paths, c.can_pass_again = saved_paths, saved_again
		c.in_component, c.in_fn, c.made_into = saved_component, saved_fn, saved_made
		// Most programs never reach one of these, so it mustn't rename everything after it in their C. As with the prelude, names only have to differ within a function.
		if f.decl.is_generated && (f.name == "$rule" || f.name == "$literals" || f.decl.rule_of != nil || strings.has_prefix(f.name, "$ruleRun_")) do c.next_binding = saved_binding
	}
	c.in_component, c.in_fn = f.decl.is_component, f
	// A template's instance is a copy of it, made before it's checked, and makes values of its own.
	f.made = {}
	c.made_into = &f.made
	// A nested check isn't inside the lambdas its caller is checking.
	lambda_frames = nil
	c.type_params = f.tparams
	if f.owner != nil do c.type_params = slice.concatenate([][]^Type{own_params(f), f.tparams})

	inferring := f.ret == nil
	mark := mark_body()
	said: map[Said]bool
	for pass := 0; ; pass += 1 {
		widenings := c.widenings
		c.can_pass_again = pass < 3
		check_fn_once(f, inferring)
		if c.widenings == widenings || pass == 3 do break
		forget_body(mark, f.decl.pos.offset, f.decl.body.end, &said)
		lambda_frames = nil
		if inferring do f.ret = nil
	}
	explain_widenings(mark, f.decl.pos.offset, f.decl.body.end, said)
	resize(&c.rewrites, mark.rewrites)
	resize(&c.pattern_rewrites, mark.pattern_rewrites)
	f.state = .Done
}

@(private = "file")
check_fn_once :: proc(f: ^Fn_Info, inferring: bool) {
	body := Body {
		name      = f.decl.shown_as != "" ? f.decl.shown_as : f.name,
		ret       = nil if inferring else f.ret,
		inferring = inferring,
		in_fixture = f.decl.is_fixture || f.decl.fixture_host,
		run_fixture = f.decl.fixture_host,
		test_code = f.decl.is_test,
		only_tests = is_test_fn(f),
		fn = f,
	}
	body.refusing.file = c.file
	c.body = &body
	c.scope = nil
	c.lambda_depth = 0
	c.lets = make([dynamic]^Binding)
	c.open_paths = make([dynamic]^Expr)
	push_scope()
	defer pop_scope()

	if f.has_self {
		args := make([]^Type, f.default_self != nil ? 0 : len(own_params(f)))
		if f.default_self == nil do copy(args, own_params(f))
		self_type := f.default_self
		if self_type == nil do self_type = f.owner.self_type if f.owner.kind == .Prim else named_type(f.owner, args)
		// A default's own name starts where the method's does, with no type before it, so its `self` is declared where `self` is written.
		at, end := f.decl.pos, f.decl.end
		if f.default_self != nil do at, end = f.decl.self_pos, f.decl.self_pos.offset + len("self")
		f.self_binding = declare("self", self_type, false, at, end)
		f.self_binding.used = true
	}
	f.bindings = make([]^Binding, len(f.params))
	for p, i in f.params {
		f.bindings[i] = declare(p.name, p.type, false, f.decl.args[i].pos, f.decl.args[i].end)
		f.bindings[i].used = true // what a function takes can be up to whoever calls it, or the interface it's for
	}
	if f.decl.holds_one && len(f.bindings) == 1 do f.bindings[0].held = true
	for p, i in f.params do f.bindings[i].written_out = p.comptime
	// A default is worked out at the call, where the parameters don't exist.
	inside := c.scope
	c.scope = nil
	push_scope()
	c.defaults_of = f
	for p, i in f.params {
		if d := f.decl.args[i].default; d != nil {
			if p.comptime && written_for(d, p.type, "this default") do continue
			c.default_expr = d
			t := check_expr(d, p.type)
			c.default_expr = nil
			coerce(t, p.type, d, "this default")
		}
	}
	c.defaults_of = nil
	pop_scope()
	c.scope = inside

	if stmts := f.decl.body.stmts; len(stmts) > 0 do body.last_stmt = stmts[len(stmts) - 1]
	check_block(f.decl.body, nil, false)
	falls_through := !block_diverges(f.decl.body) && !f.decl.body.unclosed
	// A value leaves a function only through `return`, so a value on the last line is missing its `return`.
	missing_return := body.last_is_value ? "Its last line is a value. Write `return` in front of it." : ""

	if body.inferring {
		switch {
		case body.is_result:
			if falls_through {
				if at := body.first_try; at != nil && prune(body.ok_ret).kind == .Var && f.decl.is_component {
					error(at.pos, at.end, fmt.tprintf("`try` would make `%s` return a `Result`, and a component draws what's in it", f.name), "Use `match` to handle the error here.")
				} else if at != nil && prune(body.ok_ret).kind == .Var {
					error(at.pos, at.end, fmt.tprintf("`try` makes `%s` return a `Result`, so it has to end with `return Ok(...)`", f.name), body.last_is_value ? missing_return : "Add `return Ok()` at the end, or use `match` to handle the error here.")
				} else {
					missing_return_at(f.decl.body, "this function returns a `Result` on other paths, so it needs a `return` here too", missing_return, false)
				}
			}
			err_type := len(body.errors) > 0 ? make_set(body.errors[:]) : named_type(error_info, nil)
			if !falls_through do never_succeeds(&body)
			f.ret = result_of(body.ok_ret, err_type)
		case body.value_ret != nil:
			if falls_through && prune(body.value_ret).kind != .Void {
				missing_return_at(f.decl.body, fmt.tprintf("this function returns `%s` on other paths, so it needs a `return` here too", type_name(body.value_ret)), missing_return, false)
			}
			f.ret = body.value_ret
			lift_returns(&body, f.ret)
		case:
			f.ret = t_void
		}
	} else if falls_through {
		ret := prune(f.ret)
		if ret.kind != .Void && ret.kind != .Poison && !f.decl.is_fixture { // for one, parsing has said it needs its `provide`
			missing_return_at(f.decl.body, fmt.tprintf("`%s` should return `%s`, but it can reach the end without returning", f.name, type_name(ret)), missing_return, true)
		}
	}
	if !body.inferring && declares_error(f.ret) do c.refusing[f] = body.refusing
	finish_lets()
}

// What checking a body adds to, so it can be checked again once a `var` in it turns out wider than first taken.
Body_Mark :: struct {
	literals: int,
	diagnostics, int_literals, rule_uses, channel_uses, bound_uses, key_uses, locals, rewrites, pattern_rewrites, widened_uses, next_binding, open_paths: int,
	boxes, interface_values: int, // the first of the function being checked: see `note_interface_value`
	made: int, // and of what it makes an interface's value: see `note_made_value`
}

Said :: struct {
	offset:  int,
	message: string,
}

mark_body :: proc() -> Body_Mark {
	return Body_Mark {
		len(c.literals),
		len(c.file.diagnostics),
		len(c.int_literals),
		len(c.rule_uses),
		len(c.channel_uses),
		len(c.bound_uses),
		len(c.key_uses),
		len(c.locals),
		len(c.rewrites),
		len(c.pattern_rewrites),
		len(c.widened_uses),
		c.next_binding,
		len(c.open_paths),
		c.in_fn != nil ? len(c.in_fn.boxes) : 0,
		len(c.interface_values),
		c.made_into != nil ? len(c.made_into) : 0,
	}
}

// Undoes what checking the source between `from` and `to` did since `m`, so it can be checked again, and notes what it reported. What was
// checked elsewhere meanwhile stays, such as a function it called whose return type had to be worked out.
forget_body :: proc(m: Body_Mark, from, to: int, said: ^map[Said]bool, undo := true) {
	inside :: proc(at, from, to: int) -> bool {return at >= from && at < to}
	keep :: proc(list: ^[dynamic]$T, since, from, to: int, at: proc(x: T) -> int) {
		kept := since
		for i in since ..< len(list) {
			if inside(at(list[i]), from, to) do continue
			list[kept] = list[i]
			kept += 1
		}
		resize(list, kept)
	}
	for d in c.file.diagnostics[m.diagnostics:] {
		if inside(d.pos.offset, from, to) do said[Said{d.pos.offset, d.message}] = true
	}
	// What a template's body reports about how it's written stays, as checking it again would only repeat it. See comptime.odin.
	keep(&c.file.diagnostics, m.diagnostics, from, to, proc(d: Diagnostic) -> int {return Said{d.pos.offset, d.message} in c.comptime.kept ? -1 : d.pos.offset})
	// What a library's function left, checked in its own file while this was, isn't in this file at all, whatever its offset: see `fn_return`.
	keep(&c.int_literals, m.int_literals, from, to, proc(u: Int_Literal_Use) -> int {return u.expr != nil && u.expr not_in c.reached_by ? u.expr.pos.offset : -1})
	keep(&c.literals, m.literals, from, to, proc(u: Literal_Use) -> int {return u.slot.pos.offset})
	keep(&c.rule_uses, m.rule_uses, from, to, proc(u: Rule_Use) -> int {return u.expr != nil && u.expr not_in c.reached_by ? u.expr.pos.offset : -1})
	keep(&c.channel_uses, m.channel_uses, from, to, proc(e: ^Expr) -> int {return e != nil && e not_in c.reached_by ? e.pos.offset : -1})
	keep(&c.bound_uses, m.bound_uses, from, to, proc(u: Bound_Use) -> int {return u.e != nil && u.e not_in c.reached_by ? u.e.pos.offset : -1})
	keep(&c.key_uses, m.key_uses, from, to, proc(e: ^Expr) -> int {return e != nil && e not_in c.reached_by ? e.pos.offset : -1})
	keep(&c.locals, m.locals, from, to, proc(b: ^Binding) -> int {return b != nil && b not_in c.reached_by ? b.pos.offset : -1})
	keep(&c.widened_uses, m.widened_uses, from, to, proc(e: ^Expr) -> int {return e.pos.offset})
	keep(&c.open_paths, m.open_paths, from, to, proc(e: ^Expr) -> int {return e.pos.offset})
	if c.in_fn != nil do keep(&c.in_fn.boxes, min(m.boxes, len(c.in_fn.boxes)), from, to, proc(u: Box_Use) -> int {return u.at.pos.offset})
	keep(&c.interface_values, m.interface_values, from, to, proc(u: Box_Use) -> int {return u.at.pos.offset})
	if c.made_into != nil do keep(c.made_into, min(m.made, len(c.made_into)), from, to, proc(u: Box_Use) -> int {return u.at.pos.offset})
	// An `inline for`'s body as written keeps its rewrites: it isn't checked again, and is only there for the editor to read. See comptime.odin.
	if !undo do return
	// Rewrites are undone last first, as one can be inside another.
	for i := len(c.rewrites) - 1; i >= m.rewrites; i -= 1 {
		r := c.rewrites[i]
		if inside(r.at.pos.offset, from, to) do r.at^ = r.was
	}
	for i := len(c.pattern_rewrites) - 1; i >= m.pattern_rewrites; i -= 1 {
		r := c.pattern_rewrites[i]
		if inside(r.at.pos.offset, from, to) do r.at^ = r.was
	}
	keep(&c.rewrites, m.rewrites, from, to, proc(r: Rewrite) -> int {return r.at.pos.offset})
	keep(&c.pattern_rewrites, m.pattern_rewrites, from, to, proc(r: Pattern_Rewrite) -> int {return r.at.pos.offset})
	c.next_binding = m.next_binding
}

// A use that was fine while the `var` was narrower and isn't now: what's new since the first pass says which assignment widened it.
@(private = "file")
explain_widenings :: proc(m: Body_Mark, from, to: int, said: map[Said]bool) {
	if len(said) == 0 && len(c.widened_uses) == m.widened_uses do return
	for &d in c.file.diagnostics[m.diagnostics:] {
		if d.pos.offset < from || d.pos.offset >= to || (Said{d.pos.offset, d.message} in said) do continue
		for e in c.widened_uses[m.widened_uses:] {
			if e.pos.offset < d.pos.offset || e.end > d.end do continue
			b := e.res.(Res_Local).binding
			why := fmt.tprintf("`%s` is `%s` everywhere, since it's assigned `%s`.", b.name, type_name(b.widened.type), b.widened.given)
			d.help = d.help == "" ? why : fmt.tprintf("%s %s", d.help, why)
			relate(&d, b.widened.at, b.widened.end, "assigned here")
			break
		}
	}
}

// A `test type` is only for tests, and so is everything on it.
is_test_type :: proc(info: ^Named_Info) -> bool {
	return info != nil && info.type_decl != nil && info.type_decl.is_test
}

is_test_fn :: proc(f: ^Fn_Info) -> bool {
	return f != nil && (f.decl != nil && f.decl.is_test || is_test_type(f.owner))
}

// Code that isn't `test` mustn't use what is, so a program built without its tests has everything it needs. The checker has already resolved
// every name, so this only reads what it left on each expression: what's called, what constant is read, and each value's type. That also
// covers a named type, as nothing can have a value of it without making one.
@(private = "file")
Test_Walk :: struct {
	who:  string, // `fn helper`, for the help if it's only for tests too
	said: map[string]bool, // one error for each thing, however often it's used
}

// The walk below finds something only where a `test` function, constant or type is used by what isn't only for tests, and a type can only get
// into a value by being made (`named_type`) or by what names it. `note_test_use` hears of each of those while checking, so a program that has
// never done one has nothing for the walk to find, and every node it would read is long out of the cache.
note_test_use :: proc() {
	in_tests := c.body != nil ? c.body.only_tests : c.declaring_test
	if !in_tests do c.test_unsure = true
}

@(private = "file")
check_test_only :: proc(ast: ^File_AST) {
	if !c.test_unsure do return
	for d in ast.fns {
		if d.is_generated do continue
		f := find_fn(d)
		if f == nil || is_test_fn(f) do continue
		w := Test_Walk{who = fmt.tprintf("`fn %s%s`", d.owner != "" ? fmt.tprintf("%s.", d.owner) : "", d.name)}
		for p in f.params {
			pos, end := d.pos, d.end
			for a in d.args do if a.name == p.name && a.type != nil do pos, end = a.type.pos, a.type.end
			test_type_used(&w, p.type, pos, end)
		}
		if d.ret != nil do test_type_used(&w, f.ret, d.ret.pos, d.ret.end)
		else do test_type_used(&w, f.ret, d.pos, d.end)
		for a in d.args do test_walk_expr(&w, a.default)
		if d.body != nil do test_walk_block(&w, d.body)
	}
	for d in ast.types {
		if d.is_test || d.is_generated || d.kind == .Alias do continue
		info, ok := c.pkg.types[d.name]
		if !ok || info.type_decl != d do continue
		w := Test_Walk{who = fmt.tprintf("`type %s`", d.name)}
		for f in info.fields {
			pos, end := d.pos, d.end
			for written in d.fields do if written.name == f.name && written.type != nil do pos, end = written.type.pos, written.type.end
			test_type_used(&w, f.type, pos, end)
		}
		for v in info.variants {
			for f in v.fields do test_type_used(&w, f.type, d.pos, d.end)
			for t in v.payload do test_type_used(&w, t, d.pos, d.end)
		}
		test_type_used(&w, info.base, d.pos, d.end)
		test_walk_expr(&w, d.rule)
	}
	for d in ast.consts {
		if d.is_test do continue
		w := Test_Walk{who = fmt.tprintf("`let %s`", d.name)}
		test_walk_expr(&w, d.value)
	}
}

@(private = "file")
test_only_used :: proc(w: ^Test_Walk, name: string, pos: Pos, end: int) {
	if name in w.said do return
	w.said[name] = true
	help := "Use it only in `test` blocks and `test` declarations. A program is built without it."
	if w.who != "`fn main`" do help = fmt.tprintf("If %s is only for tests too, write `test` before it. A program is built without what's declared `test`.", w.who)
	error(pos, end, fmt.tprintf("`%s` is only for tests", name), help)
}

@(private = "file")
test_type_used :: proc(w: ^Test_Walk, t: ^Type, pos: Pos, end: int) {
	if info := test_type_in(t); info != nil do test_only_used(w, info.name, pos, end)
}

// A `test type` that's part of `t`, or nil.
@(private = "file")
test_type_in :: proc(t: ^Type) -> ^Named_Info {
	p := prune(t)
	if p == nil do return nil
	#partial switch p.kind {
	case .Named, .Variant:
		if is_test_type(p.info) do return p.info
		for arg in p.args do if info := test_type_in(arg); info != nil do return info
	case .Set:
		for m in type_members(p) do if info := test_type_in(m); info != nil do return info
	case .Fn:
		for param in p.params do if info := test_type_in(param); info != nil do return info
		return test_type_in(p.ret)
	}
	return nil
}

@(private = "file")
test_walk_block :: proc(w: ^Test_Walk, b: ^Block) {
	if b == nil do return
	for s in b.stmts do test_walk_stmt(w, s)
}

@(private = "file")
test_walk_stmt :: proc(w: ^Test_Walk, s: ^Stmt) {
	switch v in s.v {
	case Let_Stmt:
		test_walk_expr(w, v.value)
		test_walk_block(w, v.otherwise)
	case Assign_Stmt:
		test_walk_expr(w, v.target)
		test_walk_expr(w, v.value)
	case Expr_Stmt:
		test_walk_expr(w, v.expr)
	case Return_Stmt:
		test_walk_expr(w, v.value)
	case Jump_Stmt:
	case While_Stmt:
		test_walk_expr(w, v.cond)
		test_walk_block(w, v.body)
	case For_Stmt:
		test_walk_expr(w, v.iterable)
		test_walk_block(w, v.body)
	case Defer_Stmt:
		test_walk_expr(w, v.expr)
	case Assert_Stmt:
		test_walk_expr(w, v.cond)
	case Scope_Stmt:
		test_walk_block(w, v.body)
	}
}

@(private = "file")
test_walk_expr :: proc(w: ^Test_Walk, e: ^Expr) {
	if e == nil do return
	// Reported once, at the outermost use, and not again for what's inside it.
	#partial switch res in e.res {
	case Res_Call:
		if is_test_fn(res.f) {
			test_only_used(w, test_fn_name(res.f), e.pos, e.end)
			return
		}
	case Res_Fn:
		if is_test_fn(res.f) {
			test_only_used(w, test_fn_name(res.f), e.pos, e.end)
			return
		}
	case Res_Const:
		if res.binding.is_test {
			test_only_used(w, res.binding.name, e.pos, e.end)
			return
		}
	}
	if info := test_type_in(e.type); info != nil {
		test_only_used(w, info.name, e.pos, e.end)
		return
	}
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name, Ident:
	case String_Lit:
		for part in v.parts do test_walk_expr(w, part)
	case List_Lit:
		for item in v.items do test_walk_expr(w, item)
	case Field_Expr:
		test_walk_expr(w, v.base)
	case Call:
		test_walk_expr(w, v.callee)
		for arg in v.args do test_walk_expr(w, arg.value)
		test_walk_expr(w, call_trailing(v))
	case Record_Lit:
		for field in v.fields do if !field.from_default do test_walk_expr(w, field.value)
	case With_Expr:
		test_walk_expr(w, v.base)
		for field in v.fields do test_walk_expr(w, field.value)
	case Into_Expr:
		test_walk_expr(w, v.base)
		test_walk_expr(w, v.literal)
	case Lambda:
		test_walk_expr(w, v.body)
	case Binary:
		test_walk_expr(w, v.left)
		test_walk_expr(w, v.right)
	case Unary:
		test_walk_expr(w, v.value)
	case Try_Expr:
		test_walk_expr(w, v.value)
	case If_Expr:
		for clause in if_clauses(v) do test_walk_expr(w, clause.value)
		test_walk_expr(w, v.cond)
		test_walk_block(w, v.then)
		test_walk_expr(w, v.otherwise)
	case Match_Expr:
		test_walk_expr(w, v.subject)
		for arm in v.arms {
			test_walk_expr(w, arm.guard)
			test_walk_expr(w, arm.body)
		}
	case Match_Type:
		for arm in v.arms {
			test_walk_expr(w, arm.guard)
			test_walk_expr(w, arm.body)
		}
	case Is_Expr:
		test_walk_expr(w, v.value)
	case Block_Expr:
		test_walk_block(w, v.block)
	case Range_Expr:
		test_walk_expr(w, v.from)
		test_walk_expr(w, v.to)
	case Index_Expr:
		test_walk_expr(w, v.base)
		test_walk_expr(w, v.index)
	case Path_Expr:
		for s in v.steps do test_walk_expr(w, s.index)
	}
}

@(private = "file")
test_fn_name :: proc(f: ^Fn_Info) -> string {
	return f.owner != nil ? fmt.tprintf("%s.%s", f.owner.name, f.name) : f.name
}

@(private = "file")
check_test :: proc(d: ^Test_Decl) {
	saved_test := checking_test
	checking_test = d
	defer checking_test = saved_test
	saved_made := c.made_into
	c.made_into = &d.made
	defer c.made_into = saved_made
	mark := mark_body()
	said: map[Said]bool
	for pass := 0; ; pass += 1 {
		widenings := c.widenings
		c.can_pass_again = pass < 3
		body := Body {
			name    = d.name,
			ret     = t_void,
			in_test = true,
			test_code = true,
			only_tests = true,
		}
		c.body = &body
		c.scope = nil
		c.lambda_depth = 0
		c.lets = make([dynamic]^Binding)
		c.open_paths = make([dynamic]^Expr)
		lambda_frames = nil
		push_scope()
		if d.timeout_value != nil do check_expr(d.timeout_value, nil)
		check_block(d.body, nil, false)
		finish_lets()
		pop_scope()
		c.body = nil
		if c.widenings == widenings || pass == 3 do break
		forget_body(mark, d.body.pos.offset, d.body.end, &said)
	}
	explain_widenings(mark, d.body.pos.offset, d.body.end, said)
	resize(&c.rewrites, mark.rewrites)
	resize(&c.pattern_rewrites, mark.pattern_rewrites)
}

// Anything still unknown at the end of a function gets its default if it has one; otherwise it can't be worked out.
@(private = "file")
finish_lets :: proc() {
	settle_open_paths()
	for b in c.lets {
		if !has_unknown(b.type) do continue
		line_from := strings.last_index_byte(c.file.text[:b.pos.offset], '\n') + 1
		line_to := strings.index_byte(c.file.text[b.pos.offset:], '\n')
		if written_wrong(line_from, line_to < 0 ? len(c.file.text) : b.pos.offset + line_to) do continue
		if b.column {
			error(b.pos, b.end, fmt.tprintf("can't infer what the column `%s` holds, because no cell in it says", b.name), fmt.tprintf("Write its type in the header, as in `%s: int?`.", b.name))
		} else {
			error(b.pos, b.end, fmt.tprintf("can't infer the type of `%s`, because nothing uses it in a way that says", b.name), fmt.tprintf("Write its type: `let %s: ... = ...`.", b.name))
		}
	}
}

// Whether what `type_name` says of a type can be written in its place, as a fix's `: T`: not while some of it is still unknown, which it
// shows as `_`, nor a query's row, which has no name, nor one a mistake left. It asks the type, as a type's own name can have a `_` in it.
can_be_spelled :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil do return true
	#partial switch t.kind {
	case .Poison:
		return false
	case .Var:
		return t.literal != .None
	case .Named, .Variant:
		if t.kind == .Named && is_query_row(t.info) do return false
		for a in t.args do if !can_be_spelled(a) do return false
	case .Fn:
		for a in t.params do if !can_be_spelled(a) do return false
		return can_be_spelled(t.ret)
	case .Set:
		for m in type_members(t) do if !can_be_spelled(m) do return false
	}
	return true
}

// Whether a type is the `time` library's of this name, and not one a program's own package called `time` declares.
@(private = "file")
is_time_type :: proc(t: ^Type, name: string) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.name == name && t.info.pkg != nil && t.info.pkg.lib != nil && t.info.pkg.lib.name == "time"
}

has_unknown :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil do return false
	#partial switch t.kind {
	case .Var:
		return t.literal == .None
	case .Named, .Variant:
		for a, i in t.args {
			a := prune(a)
			if a.kind == .Var && a.literal == .None && len(t.info.defaults) > i && t.info.defaults[i] != nil {
				a.bound = t.info.defaults[i] // `Result<T>`'s error type
				continue
			}
			if has_unknown(a) do return true
		}
	case .Fn:
		for a in t.params {
			if has_unknown(a) do return true
		}
		return has_unknown(t.ret)
	}
	return false
}

// Checks a block in its own scope. If `want_value`, its last expression is its value.
check_block :: proc(b: ^Block, expected: ^Type, want_value: bool) -> ^Type {
	push_scope()
	defer pop_scope()
	result := t_void
	for i := 0; i < len(b.stmts); i += 1 {
		s := b.stmts[i]
		if want_value && i == len(b.stmts) - 1 {
			if e, is_expr := s.v.(Expr_Stmt); is_expr {
				result = lift_branch(e.expr, check_expr(e.expr, expected), expected)
				continue
			}
		}
		check_stmt(s)
		// A `let` of a value for each field is a `let` for each, in its place: see `check_held_let`.
		if c.comptime.put_in_place {
			all := make([dynamic]^Stmt, 0, len(b.stmts) + len(c.comptime.in_place))
			append(&all, ..b.stmts[:i])
			append(&all, ..c.comptime.in_place)
			append(&all, ..b.stmts[i + 1:])
			i += len(c.comptime.in_place) - 1
			b.stmts = all[:]
			c.comptime.in_place, c.comptime.put_in_place = nil, false
		}
	}
	if want_value && block_diverges(b) do return t_never
	return result
}

// Whether control can't reach the end of this block.
@(private = "file")
block_diverges :: proc(b: ^Block) -> bool {
	for s in b.stmts {
		if stmt_diverges(s) do return true
	}
	return false
}

// Where control gets to the end of a block that doesn't diverge, for an error about a missing `return` to point at: the end of the
// branch or the arm that falls through, a loop that can finish, the `break` that leaves a `while true`, or a value on the last line. It's
// the block's own `}` when nothing nearer says it.
@(private = "file")
Falls_Through :: struct {
	pos:  Pos,
	end:  int,
	kind: enum {
		Close, // a block's `}`
		Loop, // the `}` of a loop that can finish
		Break, // a `break` out of a `while true`
		Value, // a value that's missing its `return`
		Arm, // a `match` arm that's neither
		No_Else, // the `}` of an `if` with no `else`
	},
}

@(private = "file")
falls_through_at :: proc(b: ^Block) -> Falls_Through {
	close := Falls_Through{b.close, b.close.offset + 1, .Close}
	if len(b.stmts) == 0 || b.unclosed do return close
	last := b.stmts[len(b.stmts) - 1]
	#partial switch v in last.v {
	case Expr_Stmt:
		if at, ok := expr_falls_through_at(v.expr); ok do return at
	case While_Stmt:
		if lit, is_lit := v.cond.v.(Bool_Lit); is_lit && lit.value && v.first_break != nil do return {v.first_break.pos, v.first_break.end, .Break}
		if !v.body.unclosed do return {v.body.close, v.body.close.offset + 1, .Loop}
	case For_Stmt:
		if !v.body.unclosed do return {v.body.close, v.body.close.offset + 1, .Loop}
	case Scope_Stmt:
		return falls_through_at(v.body)
	}
	return close
}

@(private = "file")
expr_falls_through_at :: proc(e: ^Expr) -> (at: Falls_Through, ok: bool) {
	#partial switch v in e.v {
	case If_Expr:
		if v.then.unclosed do return
		// With no `else`, it goes on past this `}` when the condition is false.
		if v.otherwise == nil && block_diverges(v.then) do return {v.then.close, v.then.close.offset + 1, .No_Else}, true
		then := falls_through_at(v.then)
		if v.otherwise == nil || block_diverges(v.then) && expr_diverges(v.otherwise) do return then, true
		otherwise, ok := expr_falls_through_at(v.otherwise)
		if block_diverges(v.then) do return otherwise, ok
		// Each way a value, as `if a { 1 } else { 2 }`: the whole `if` is the value that's missing its `return`.
		if then.kind == .Value && ok && otherwise.kind == .Value do return {e.pos, line_end_within(e.pos, e.end), .Value}, true
		return then, true
	case Block_Expr:
		if v.block.unclosed do return
		return falls_through_at(v.block), true
	case Match_Expr:
		for arm in v.arms {
			if expr_diverges(arm.body) do continue
			if at, ok := expr_falls_through_at(arm.body); ok do return at, true
			return {arm.body.pos, line_end_within(arm.body.pos, arm.body.end), .Arm}, true
		}
	}
	if e.type != nil && prune(e.type).kind != .Void && prune(e.type).kind != .Poison && prune(e.type).kind != .Never {
		return {e.pos, line_end_within(e.pos, e.end), .Value}, true
	}
	return
}

// `end`, or where the line `pos` is on ends if that's sooner.
line_end_within :: proc(pos: Pos, end: int) -> int {
	text := checked_text()
	if pos.offset > end || end > len(text) do return end
	if newline := strings.index_byte(text[pos.offset:end], '\n'); newline >= 0 do return pos.offset + newline
	return end
}

// Says a function can reach its end without returning, at the place that lets it, with the function's `}` beside that when it's elsewhere.
// `help` is said for a value on its last line, and otherwise what to write where it falls through. `declared` is whether the function
// says what it returns, which could be left out instead.
@(private = "file")
missing_return_at :: proc(body: ^Block, message, help: string, declared: bool) {
	at := falls_through_at(body)
	help := help
	or_leave_out := declared ? ", or leave out the return type if it returns nothing." : "."
	switch {
	case help != "":
	case at.kind == .Loop:
		help = fmt.tprintf("The loop can finish. Add a `return` after it%s", or_leave_out)
	case at.kind == .Break:
		help = fmt.tprintf("This leaves the loop, and nothing after the loop returns. Add a `return` after it%s", or_leave_out)
	case at.kind == .Value:
		help = "This is a value. Write `return` in front of it."
	case at.kind == .No_Else:
		help = "With no `else`, it goes on past this `}`. Add an `else` that returns, or a `return` after the `if`."
	case at.kind == .Arm:
		help = fmt.tprintf("This arm doesn't return. Give it a `return`%s", or_leave_out)
	case declared:
		help = "Add a `return` before this `}`, or leave out the return type if it returns nothing."
	}
	d := error(at.pos, at.end, message, help)
	if at.pos.offset != body.close.offset do relate(d, body.close, body.close.offset + 1, "the end it reaches")
}

@(private = "file")
stmt_diverges :: proc(s: ^Stmt) -> bool {
	#partial switch v in s.v {
	case Return_Stmt, Jump_Stmt:
		return true
	case Expr_Stmt:
		return expr_diverges(v.expr)
	case Let_Stmt:
		return v.value != nil && expr_diverges(v.value)
	case While_Stmt:
		// Only `return`, `try`, a panic or its own `break` can leave it. A `break` in a loop inside it belongs to that loop.
		lit, is_lit := v.cond.v.(Bool_Lit)
		return is_lit && lit.value && !v.has_break
	case Scope_Stmt:
		return block_diverges(v.body)
	}
	return false
}

@(private = "file")
expr_diverges :: proc(e: ^Expr) -> bool {
	if e.type != nil && prune(e.type).kind == .Never do return true
	#partial switch v in e.v {
	case If_Expr:
		return v.otherwise != nil && block_diverges(v.then) && expr_diverges(v.otherwise)
	case Block_Expr:
		return block_diverges(v.block)
	case Match_Expr:
		if len(v.arms) == 0 do return false
		for arm in v.arms {
			if !expr_diverges(arm.body) do return false
		}
		return true
	case Match_Type:
		if len(v.arms) == 0 do return false
		for arm in v.arms {
			if !expr_diverges(arm.body) do return false
		}
		return true
	}
	return false
}

@(private = "file")
check_stmt :: proc(s: ^Stmt) {
	switch v in s.v {
	case Let_Stmt:
		// Lowering can skip a discarded local that stays put. With a type written, that can skip a conversion too.
		if c.in_fn != nil && v.name == "_" && v.type != nil do c.in_fn.check_moves = true
		check_let(s, v)
	case Assign_Stmt:
		check_assign(v)
	case Expr_Stmt:
		if s == c.body.last_stmt && body_returns_a_value(c.body) {
			kind := prune(check_statement_expr(v.expr)).kind
			c.body.last_is_value = kind != .Void && kind != .Poison
		} else {
			check_discarded(v.expr, s.pos.offset)
		}
	case Return_Stmt:
		check_return(s, v)
	case Jump_Stmt:
		if c.body.loop.into != "" && c.body.in_else {
			word := v.is_continue ? "continue" : "break"
			error(s.pos, s.end, fmt.tprintf("a `let`'s `else` can't `%s` in `into`'s braces, which would leave the loop around it partway through making a `%s`", word, c.body.loop.into), "If it's for a field the client sent, give that field the type that checks it, as `email: Email` in the body's type or its view, and decoding it says which field is wrong. If it's the server's own, write the `let ... else` before the `into`, and the name it gives in the braces.")
		} else if c.body.loop.into != "" {
			word := v.is_continue ? "continue" : "break"
			error(s.pos, s.end, fmt.tprintf("`%s` can't go in `into`'s braces to leave the loop around it, partway through making a `%s`", word, c.body.loop.into), fmt.tprintf("Decide before the `into`, and `%s` from there. A loop written in the braces can be left with `%s`.", word, word))
		} else if c.body.loop.inline {
			word := v.is_continue ? "continue" : "break"
			keep_said(error(s.pos, s.end, fmt.tprintf("`%s` can't leave an `inline for`", word), "Use a plain `for` inside it for a loop to leave. An `inline for` is its body copied once for each field, so there's no loop."))
		} else if c.body.loop.stmt == nil {
			error(s.pos, s.end, fmt.tprintf("`%s` has to be in the body of a loop", v.is_continue ? "continue" : "break"), c.body.loop.no_loop)
		} else if w, is_while := &c.body.loop.stmt.v.(While_Stmt); is_while && !v.is_continue {
			w.has_break = true
			if w.first_break == nil do w.first_break = s
		}
	case While_Stmt:
		push_scope()
		saved_loop := c.body.loop
		c.body.loop = {no_loop = "A loop's condition isn't part of its body."}
		if v.pattern != nil {
			check_let_clause(If_Clause{v.pattern, v.cond}, "while let")
		} else if v.let_name != "" {
			t := prune(check_expr(v.cond, nil))
			if pattern := ok_pattern(v.let_name, v.let_pos, t); pattern != nil {
				w := &s.v.(While_Stmt)
				w.pattern, w.let_name = pattern, ""
				check_pattern(pattern, t)
			} else {
				inner := unwrap_option(t, v.cond, "while let")
				c.bindings[s] = declare(v.let_name, inner, false, v.cond.pos, v.cond.end)
			}
		} else {
			t := check_expr(v.cond, t_bool)
			coerce(t, t_bool, v.cond, "a `while` condition")
		}
		c.body.loop = {stmt = s}
		check_block(v.body, nil, false)
		c.body.loop = saved_loop
		pop_scope()
	case For_Stmt:
		check_for(s, v)
	case Defer_Stmt:
		// A loop entirely inside it is fine, but it can't jump out of the scope it's cleaning up.
		saved_loop := c.body.loop
		c.body.loop = {no_loop = "A `defer` runs while its scope is being left, so it can't jump somewhere else."}
		check_discarded(v.expr)
		c.body.loop = saved_loop
	case Assert_Stmt:
		// A failed assertion can call a display method for a value that's still there.
		if c.in_fn != nil do c.in_fn.check_moves = true
		t := check_expr(v.cond, t_bool)
		coerce(t, t_bool, v.cond, "`assert`")
	case Scope_Stmt:
		push_scope()
		b := declare(v.name, named_type(c.prelude.types["Scope"], nil), false, v.name_pos, v.name_pos.offset + len(v.name))
		b.no_move = true // the end of the block still needs it
		c.bindings[s] = b
		check_block(v.body, nil, false)
		pop_scope()
	}
}

@(private = "file")
unwrap_option :: proc(t: ^Type, at: ^Expr, what: string) -> ^Type {
	t := prune(t)
	if t.kind == .Poison do return t_poison
	if t.kind == .Var {
		inner := fresh_var()
		unify(t, option_of(inner))
		return inner
	}
	if t.kind == .Named && t.info == option_info do return t.args[0]
	help := ""
	error(at.pos, at.end, fmt.tprintf("`%s` needs an optional value, but this is `%s`, which is never empty", what, type_name(t)), help)
	return t_poison
}

// `let .Value { text } = x` after an `if` or `while`. A plain name looks inside an optional, as it does on its own.
@(private = "file")
check_let_clause :: proc(clause: If_Clause, what: string) {
	value := prune(check_expr(clause.value, nil))
	narrow_before := len(c.file.diagnostics)
	defer explain_narrow_var(clause.value, narrow_before)
	if value.kind == .Var && value.literal != .None {
		unify(value, value.literal == .Int ? t_int : t_float)
		value = prune(value)
	}
	if _, is_bind := clause.pattern.v.(Pat_Bind); is_bind && !look_inside_result(clause.pattern, value) {
		if inner := unwrap_option(value, clause.value, what); inner == t_poison do value = t_poison
		else do value = prune(value)
	}
	look_inside_optional(clause.pattern, value)
	before := len(c.file.diagnostics)
	check_pattern(clause.pattern, value)
	if len(c.file.diagnostics) > before || value.kind == .Poison do return
	// In an instance, what `if let y = v.of(x)` became asks what `x` is, and a value already of that variant always matches, which isn't a mistake.
	if typed, is_typed := clause.pattern.v.(Pat_Typed); is_typed && typed.resolved != nil do return
	if _, missing := pattern_misses(clause.pattern, value); !missing {
		error(clause.pattern.pos, clause.pattern.end, fmt.tprintf("this pattern always matches, so `%s` has nothing to ask", what), "Write a plain `let`.")
	}
}

// `if let x = result` binds what its `Ok` holds, as `let x = result else { ... }` does, by writing the name `x` as `Ok(x)`.
@(private = "file")
look_inside_result :: proc(p: ^Pattern, subject: ^Type) -> bool {
	subject := prune(subject)
	if subject.kind != .Named || subject.info != result_info do return false
	args := make([]^Pattern, 1)
	args[0] = new_clone(p^)
	parts := make([]string, 1)
	parts[0] = "Ok"
	append(&c.pattern_rewrites, Pattern_Rewrite{p, p^})
	p.v = Pat_Ctor{parts = parts, has_args = true, args = args}
	return true
}

// A `Result` after `if let x =` or `while let x =`, which the parser kept as only the name: the pattern `Ok(x)` it's read as.
@(private = "file")
ok_pattern :: proc(name: string, pos: Pos, value: ^Type) -> ^Pattern {
	value := prune(value)
	if value.kind != .Named || value.info != result_info do return nil
	bind := new(Pattern)
	bind.pos, bind.end, bind.v = pos, pos.offset + len(name), Pat_Bind{name}
	args := make([]^Pattern, 1)
	args[0] = bind
	parts := make([]string, 1)
	parts[0] = "Ok"
	whole := new(Pattern)
	whole.pos, whole.end, whole.v = pos, bind.end, Pat_Ctor{parts = parts, has_args = true, args = args}
	return whole
}

// Makes `if let` and `let ... else` look inside an optional, by writing a pattern `p` as `Some(p)`. `Some(x)` and `None` ask about the optional itself.
@(private = "file")
look_inside_optional :: proc(p: ^Pattern, subject: ^Type) {
	subject := prune(subject)
	if subject.kind != .Named || subject.info != option_info do return
	if ctor, is_ctor := p.v.(Pat_Ctor); is_ctor {
		name := ctor.parts[len(ctor.parts) - 1]
		if name == "Some" || name == "None" do return
	}
	inner := new_clone(p^)
	args := make([]^Pattern, 1)
	args[0] = inner
	parts := make([]string, 1)
	parts[0] = "Some"
	append(&c.pattern_rewrites, Pattern_Rewrite{p, p^})
	p.v = Pat_Ctor{parts = parts, has_args = true, args = args}
}

// `let (a, b) = pair`, or with `else`, a pattern that might not match.
@(private = "file")
check_let_pattern :: proc(s: ^Stmt, v: Let_Stmt) {
	declared: ^Type
	if v.type != nil do declared = resolve_type(v.type, type_params_in_scope())
	value := check_expr(v.value, declared)
	if declared != nil {
		coerce(value, declared, v.value)
		value = declared
	}
	if kind := prune(value).kind; kind == .Void {
		error(v.value.pos, v.value.end, "this doesn't produce a value, so there's nothing to take apart")
		value = t_poison
	}
	c.pattern_types[s] = value
	if v.otherwise != nil {
		look_inside_optional(let_pattern(v), value)
		push_scope()
		saved_else := c.body.in_else
		c.body.in_else = true
		check_block(v.otherwise, nil, false)
		c.body.in_else = saved_else
		pop_scope()
		if !block_diverges(v.otherwise) {
			at, end := else_at(v)
			error(at, end, "the `else` of a `let` has to leave this block, with `return`, `break` or similar", "The names in the pattern wouldn't have values otherwise.")
		}
	}
	before := len(c.file.diagnostics)
	check_pattern(let_pattern(v), value)
	keys := make([dynamic]rawptr, context.temp_allocator)
	pattern_binding_keys(let_pattern(v), &keys)
	for key in keys {
		if b, ok := c.bindings[key]; ok && !errors_within(v.value.pos, v.value.end) do append(&c.lets, b)
	}
	if len(c.file.diagnostics) > before || prune(value).kind == .Poison do return
	witness, missing := pattern_misses(let_pattern(v), value)
	if missing && v.otherwise == nil {
		error(let_pattern(v).pos, let_pattern(v).end, fmt.tprintf("this pattern doesn't match every value: it would miss `%s`", witness), "Add `else { ... }` for the rest, or use `match`.")
	} else if !missing && v.otherwise != nil {
		error(let_pattern(v).pos, let_pattern(v).end, "this pattern always matches, so the `else` can never run", "Remove the `else`.")
	}
}

@(private = "file")
check_let :: proc(s: ^Stmt, v: Let_Stmt) {
	if let_pattern(v) != nil {
		check_let_pattern(s, v)
		return
	}
	if each := each_of(v.value); each != nil && each.held {
		check_held_let(s, v, each)
		return
	}
	declared: ^Type
	if v.type != nil do declared = resolve_type(v.type, type_params_in_scope())
	// A later assignment widened it, so it has the wider type from the start, as if that had been written.
	widened := c.widened[s] if v.is_var && v.type == nil && v.otherwise == nil else nil
	if widened != nil do declared = widened.type

	value: ^Type
	if v.otherwise != nil {
		// The expected type is about what's inside, not the optional around it.
		value = prune(check_expr(v.value, nil))
		inner := t_poison
		err := t_poison
		#partial switch value.kind {
		case .Named:
			switch {
			case value.info == option_info:
				inner = value.args[0]
				if let_err_name(v) != "" {
					d := error(let_err_pos(v), let_err_pos(v).offset + len(let_err_name(v)), fmt.tprintf("this is optional, so there's no error for `%s` to be", let_err_name(v)), "Write `else { ... }`, since only a `Result` has an error to name.")
					fixed(d, let_err_pos(v).offset, v.otherwise.pos.offset, "")
				}
			case value.info == result_info:
				inner = value.args[0]
				err = value.args[1]
			case:
				error(v.value.pos, v.value.end, fmt.tprintf("`let ... else` needs a `T?` or a `Result`, but this is `%s`, which can't be empty", type_name(value)), "Remove the `else`.")
			}
		case .Poison:
		case:
			error(v.value.pos, v.value.end, fmt.tprintf("`let ... else` needs a `T?` or a `Result`, but this is `%s`, which can't be empty", type_name(value)), "Remove the `else`.")
		}
		push_scope()
		if let_err_name(v) != "" do c.bindings[rawptr(uintptr(s) + 1)] = declare(let_err_name(v), err, false, let_err_pos(v), let_err_pos(v).offset + len(let_err_name(v)))
		saved_else := c.body.in_else
		c.body.in_else = true
		check_block(v.otherwise, nil, false)
		c.body.in_else = saved_else
		pop_scope()
		if !block_diverges(v.otherwise) {
			at, end := else_at(v)
			error(at, end, "the `else` of a `let` has to leave this block, with `return`, `break` or similar", fmt.tprintf("`%s` wouldn't have a value otherwise.", v.name))
		}
		value = inner
	} else {
		value = check_expr(v.value, declared)
	}

	// `let _: void = rows` gets one error, that `rows` isn't `void`, and not also that it produces nothing.
	given_void := prune(value).kind == .Void
	if declared != nil {
		// With an `else`, what's checked is what comes out of `v.value`, so that isn't what would get wrapped.
		if !coerce(value, declared, v.value, may_lift = v.otherwise == nil) do refusal_written(value, declared, v)
		value = declared
	}
	pruned := prune(value)
	if pruned.kind == .Void {
		if given_void do error(v.value.pos, v.value.end, fmt.tprintf("this doesn't produce a value, so `%s` would hold nothing", v.name), fmt.tprintf("Write `%s` on its own line, without the `let`.", written(v.value, "it")))
		value = t_poison
	}
	// `let draft = Order.Draft { ... }` stays exactly a Draft, so `pay(draft)` works, and so does a `var` until something else is assigned to it.
	b := declare(v.name, value, v.is_var, v.name_pos, v.name_end)
	if v.is_var && v.type == nil && v.otherwise == nil do b.widens_from = s
	b.widened = widened
	b.from_query = is_query_value(v.value)
	c.bindings[s] = b
	// What's made by something with an error in it can't be worked out, and that's no news.
	if !errors_within(v.value.pos, v.value.end) do append(&c.lets, b)
}

// What a value given to a `var` with no type written is checked against: its type, with a variant inside an optional, a tuple or a `Result`
// taken as its union, so another variant there is checked as one, and the `var` then covers both, as it does for one alone.
@(private = "file")
widened_inside :: proc(t: ^Type, depth := 0) -> ^Type {
	t := prune(t)
	if t.kind != .Named || depth > 8 || !(t.info.is_tuple || t.info == option_info || t.info == result_info) do return t
	args := make([]^Type, len(t.args))
	changed := false
	for a, i in t.args {
		p := prune(a)
		args[i] = p.kind == .Variant ? named_type(p.info, p.args) : widened_inside(p, depth + 1)
		changed = changed || args[i] != p
	}
	return changed ? named_type(t.info, args) : t
}

@(private = "file")
check_assign :: proc(v: Assign_Stmt) {
	target_type := t_poison
	#partial switch target in v.target.v {
	case Ident:
		b := lookup(target.name)
		if b == nil {
			if _, is_const := const_in_scope(target.name, v.target.pos, v.target.end, true); is_const {
				error(v.target.pos, v.target.end, fmt.tprintf("`%s` is a constant, so it can't be assigned to", target.name))
			} else {
				unknown_name(v.target, target.name)
			}
		} else {
			target_type = b.type
			b.assigned = true
			v.target.res = Res_Local{b}
			note_capture(b, true, v.target)
			if !b.is_var {
				error(v.target.pos, v.target.end, fmt.tprintf("`%s` can't be reassigned, because it isn't a `var`", target.name), fmt.tprintf("Declare it with `var %s = ...` if it needs to change.", target.name))
			}
		}
	case Field_Expr:
		base := prune(check_expr(target.base, nil))
		if base.kind != .Poison {
			field, found := find_field(base, target.name)
			if !found {
				missing_field(v.target, base, target.name, target.name_pos, target.name_end)
			} else {
				check_field_is_visible(base, target.name, target.name_pos, target.name_end)
				target_type = field.type
				if !field.is_var {
					help := "Use `value with { field: ... }` to make an updated copy."
					if (base.kind == .Named || base.kind == .Variant) && base.info.is_mutable do help = fmt.tprintf("Declare it as `var %s` in the `mutable type`.", target.name)
					if base.kind == .Named && base.info.is_prelude && base.info.name == "MutBytes" do help = "It's how many bytes it holds, which `push` and `pushAll` add to."
					error(target.name_pos, target.name_end, fmt.tprintf("the field `%s` of `%s` can't change", target.name, type_name(base)), help)
				}
			}
		}
	case Index_Expr:
		// `parts[i] = x`, where `var parts = (inline for ...)` is a local for each field, and this is the one for the pass's field.
		if held := held_binding_of(target.base); held != nil {
			target_type = held_value(v.target, target, held)
			if !held.each_held.is_var {
				keep_said(error(v.target.pos, v.target.end, fmt.tprintf("`%s` can't change, because it isn't a `var`", held.name), fmt.tprintf("Declare it with `var %s = (inline for ...)` if a pass is to change it.", held.name)))
			} else if local, is_local := v.target.res.(Res_Local); is_local && local.binding != held {
				local.binding.assigned = true
				note_capture(local.binding, true, v.target)
			}
			break
		}
		base := prune(check_expr(target.base, nil))
		index := check_expr(target.index, t_int)
		if indexed_by_number(base) do coerce(index, t_int, target.index, "an index")
		if base.kind == .Named && base.info == list_info {
			error(v.target.pos, v.target.end, "a `List` can't change, so this can't be assigned to", "Use a `MutList` if it has to change in place: `.toMut()` makes one from a `List`.")
		} else if positions(base) > 0 {
			error(v.target.pos, v.target.end, fmt.tprintf("the parts of `%s` can't change", type_name(base)), "Make another with the part that's different, as in `pair = (x, pair[1])`.")
		} else {
			target_type = indexed_item(base, target.base)
			v.target.type = target_type
		}
	case:
		error(v.target.pos, v.target.end, "this can't be assigned to", "Only variables, `var` fields and items of a `MutList` can.")
	}
	note_written_capture(v.target)
	if v.op == .Shl || v.op == .Shr {
		check_shift_count(v.value)
	} else {
		// A `var` with no type written that was refused a value is checked again, as a widened one is, with what's inside taken as wide as it can be.
		local, is_local := v.target.res.(Res_Local)
		widens := is_local && v.op == .Set && local.binding.widens_from != nil
		expected := target_type
		if widens && v.value in c.loosened do expected = widened_inside(target_type)
		said_before := len(c.file.diagnostics)
		t := check_expr(v.value, expected)
		if widens && v.value not_in c.loosened && c.can_pass_again && len(c.file.diagnostics) > said_before && widened_inside(target_type) != prune(target_type) {
			c.loosened[v.value] = true
			c.widenings += 1
		}
		if _, _, exact := exact_divisor(v.value); v.op == .Div && !exact do note_division(prune(target_type), v.target)
		scaled := false
		// `price *= qty` and `price /= 4` on `Money`, as `price * qty` and `price / 4` are.
		if decimal_amount(target_type) && (v.op == .Mul || v.op == .Div) {
			_, scaled = check_decimal_arithmetic(v.value, Binary{op = v.op == .Mul ? .Mul : .Div, left = v.target, right = v.value}, target_type, t)
		}
		// `qty *= 2`, as `qty * 2` is.
		if !scaled do scaled = (v.op == .Mul || v.op == .Div) && scales(target_type, t)
		// `total *= qty`, `total += qty` and `total /= 4`, as `total * qty`, `total + qty` and `total / 4` are.
		if !scaled && is_decimal(target_type) && (v.op == .Mul || v.op == .Div || v.op == .Add || v.op == .Sub) {
			op: Binary_Op = v.op == .Mul ? .Mul : v.op == .Div ? .Div : v.op == .Add ? .Add : .Sub
			_, scaled = check_decimal_arithmetic(v.value, Binary{op = op, left = v.target, right = v.value}, target_type, t)
		}
		if !scaled && !widen_var(v, t) do coerce(t, target_type, v.value)
	}
	if v.op != .Set {
		p := prune(target_type)
		if p.kind == .Param && !is_arithmetic(p) {
			unbounded(v.target.pos, v.target.end, p, fmt.tprintf("`%s` isn't known to be a number here, so this operator can't be used on it", p.name), "Arithmetic")
		} else if !is_numeric(p) && !is_arithmetic(p) && p.kind != .Poison && p.kind != .Var {
			help := ""
			if p == t_string && v.op == .Add {
				text := fmt.tprintf("%s = \"%s%s\"", written(v.target), as_text_part(v.target), as_text_part(v.value))
				if len(text) <= 60 && !strings.contains(text, "\n") do help = fmt.tprintf("Build text with interpolation: `%s`.", text)
			}
			error(v.target.pos, v.target.end, fmt.tprintf("this operator needs a number, but this is `%s`", type_name(p)), help)
		} else if v.op > .Rem && !is_integer(p) && p.kind != .Poison && (p.kind != .Var || p.literal != .None) {
			error(v.target.pos, v.target.end, fmt.tprintf("this operator works on integers, and this is `%s`", type_name(p)))
		}
	}
}

// A `var s = Shape.Dot` that's only ever given a `Dot` is a `Dot`, so asking whether it's a `Circle` is an error (it used to be the whole union
// straight away). Writing the union is the only answer, so it's offered as a fix on the first error a pattern reports about it.
@(private = "file")
explain_narrow_var :: proc(subject: ^Expr, before: int) {
	res, is_local := subject.res.(Res_Local)
	if !is_local || res.binding.widens_from == nil || res.binding.widened != nil do return
	b := res.binding
	t := prune(b.type)
	if t.kind != .Variant do return
	union_name := type_name(named_type(t.info, t.args))
	for &d in c.file.diagnostics[before:] {
		if d.fix.has || !(strings.contains(d.message, "can't be `") || strings.contains(d.message, "can never run")) do continue
		why := fmt.tprintf("`%s` is only ever given a `%s`, so that's all it is. If it's to hold any `%s`, write `var %s: %s`.", b.name, type_name(t), union_name, b.name, union_name)
		d.help = d.help == "" ? why : fmt.tprintf("%s %s", d.help, why)
		if can_be_spelled(named_type(t.info, t.args)) do fixed(&d, b.end, b.end, fmt.tprintf(": %s", union_name))
		return
	}
}

// `var s = Shape.Circle(2.0)` and then `s = Shape.Dot`: a `var` with no type written is the narrowest type covering all it's given, so
// variants join to their union, and `T` with `None` to `T?`. What was checked as the narrower type has to be checked again.
@(private = "file")
widen_var :: proc(v: Assign_Stmt, t: ^Type) -> bool {
	if v.op != .Set do return false
	b, is_local := v.target.res.(Res_Local)
	if !is_local || b.binding.widens_from == nil do return false
	was := prune(b.binding.type)
	given := prune(t)
	if assignable(given, was) || given.kind == .Poison || was.kind == .Poison do return false
	// What becomes `Some(...)` of what it already holds needs no more room, and `Shape.Circle` given to a `Shape.Dot?` does.
	if lifts_into_option(given, was) && assignable(given, was.args[0]) do return false
	// A wider error set is laid out differently, and that's not what this is for. A wider value is the same, as a variant is its union.
	if was.kind == .Named && given.kind == .Named && was.info == result_info && given.info == result_info && !types_equal(was.args[1], given.args[1]) do return false
	joined, ok := join_wrapping(was, given)
	if !ok do return false
	b.binding.type = joined
	w := c.widened[b.binding.widens_from]
	if w == nil {
		w = new(Widening)
		c.widened[b.binding.widens_from] = w
	}
	w^ = Widening{joined, written(v.value, "this"), v.value.pos, v.value.end}
	c.widenings += 1
	return true
}

@(private = "file")
check_return :: proc(s: ^Stmt, v: Return_Stmt) {
	body := c.body
	if v.is_skip {
		t := check_expr(v.value, t_string)
		if prune(t) != t_string && prune(t).kind != .Poison do error(v.value.pos, v.value.end, fmt.tprintf("`skip` says why with a `string`, and this is `%s`", type_name(t)))
		if !(body.in_test || body.in_fixture) || c.lambda_depth > 0 do error(s.pos, s.pos.offset + len("skip"), "`skip` only goes directly in a `test` or a `fixture`, as it ends the test", "Have the helper return whether to skip, and write `skip` in the test.")
		return
	}
	if body.bare_call != "" {
		error(s.pos, s.pos.offset + len("return"), "a block after a call is a closure, so `return` here would leave only the block, and not the function it's in", bare_block_help("return", body.bare_call))
		if v.value != nil do check_expr(v.value, nil)
		return
	}
	if body.into != "" && body.in_else {
		error(s.pos, s.pos.offset + len("return"), fmt.tprintf("a `let`'s `else` can't `return` in `into`'s braces, where it would leave the function partway through making a `%s`", body.into), "If it's for a field the client sent, give that field the type that checks it, as `email: Email` in the body's type or its view, and decoding it says which field is wrong. If it's the server's own, write the `let ... else` before the `into`, and the name it gives in the braces.")
		if v.value != nil do check_expr(v.value, nil)
		return
	}
	if body.into != "" {
		error(s.pos, s.pos.offset + len("return"), fmt.tprintf("`return` can't go in `into`'s braces, where it would leave the function partway through making a `%s`", body.into), "If it's for a field the client sent, give that field the type that checks it, as `email: Email` in the body's type or its view, and decoding it says which field is wrong. If it's the server's own, decide before the `into`, as `let id = newId() else { return ... }`, and write `id` in the braces. A closure in the braces can `return`, as that leaves only the closure.")
		if v.value != nil do check_expr(v.value, nil)
		return
	}
	if body.started_let != "" {
		error(s.pos, s.pos.offset + len("return"), fmt.tprintf("`%s` isn't a function, so there's nothing for `return` to leave", body.started_let), "Leave out `return`, as a block's last line is its value.")
		if v.value != nil do check_expr(v.value, nil)
		return
	}
	if v.value == nil {
		if body.inferring {
			if body.value_ret == nil do body.value_ret = t_void
			if body.is_result do error(s.pos, s.end, "this function returns a `Result` on other paths, so this needs a value too", "Write `return Ok()`.")
			return
		}
		ret := prune(body.ret)
		if ret.kind != .Void && ret.kind != .Poison {
			owner := strings.has_prefix(body.name, "this ") ? body.name : fmt.tprintf("`%s`", body.name)
			error(s.pos, s.end, fmt.tprintf("%s should return `%s`, but this returns nothing", owner, type_name(ret)))
		}
		return
	}
	if !body.inferring {
		t := check_expr(v.value, body.ret)
		if prune(body.ret).kind == .Void && prune(t).kind != .Void && prune(t).kind != .Poison {
			switch {
			case body.in_test && c.lambda_depth == 0:
				error(v.value.pos, v.value.end, "a test can't return a value", "To fail it, use `assert`, `try` or `panic(\"why\")`.")
			case strings.has_prefix(body.name, "this "):
				error(v.value.pos, v.value.end, fmt.tprintf("%s is expected to return nothing, so it can't return `%s`", body.name, type_name(t)), "`return` here leaves only the closure, not the function it's in. A `for` loop there can return from that function.")
			case:
				error(v.value.pos, v.value.end, fmt.tprintf("`%s` doesn't declare a return type, so it can't return `%s`", body.name, type_name(t)))
			}
			return
		}
		if refusal_for_error(t, body.ret) && !has_poison(t) && !errors_within(v.value.pos, v.value.end) {
			owner := strings.has_prefix(body.name, "this ") ? body.name : fmt.tprintf("`%s`", body.name)
			said_refusal(body, error(written_start(v.value), v.value.end, fmt.tprintf("this return: expected `%s`, but this is `%s`", type_name(body.ret), type_name(t)), refusal_help(v.value, body.ret, owner, false)))
			return
		}
		note_failing(body, t, v.value)
		coerce(t, body.ret, v.value, "this return")
		return
	}

	t := prune(check_expr(v.value, nil))
	if t.kind == .Named && t.info == result_info {
		note_result(body, t, v.value)
		return
	}
	if body.is_result {
		error(v.value.pos, v.value.end, fmt.tprintf("this function returns a `Result` on other paths, but this is `%s`", type_name(t)), "Wrap it in `Ok(...)`.")
		return
	}
	append(&body.returned, Returned{v.value, t})
	if body.value_ret == nil {
		body.value_ret = t
		return
	}
	joined, ok := join_wrapping(body.value_ret, t)
	if !ok && float_from_written(body.value_ret, t, returns_written(body.returned[:len(body.returned) - 1]), written_number(v.value)) do joined, ok = join_wrapping(body.value_ret, t)
	if !ok {
		help := "Write the function's return type if a wider type is what you meant."
		if strings.has_prefix(body.name, "this ") {
			if shared := shared_interface_help(body.value_ret, t, "(...): %s => ..."); shared != "" do help = shared
		} else if shared := shared_interface_help(body.value_ret, t, fmt.tprintf("fn %s(...): %%s", body.name)); shared != "" {
			help = shared
		}
		d := error(v.value.pos, v.value.end, fmt.tprintf("this returns `%s`, but an earlier `return` returned `%s`", type_name(t), type_name(body.value_ret)), help)
		if first := body.returned[0]; len(body.returned) > 1 && first.value != nil {
			from, to := giving_part(first.value)
			relate(d, from, to, fmt.tprintf("this returns `%s`", type_name(first.type)))
		}
		return
	}
	body.value_ret = joined
}

// Whether `e` can only be a written-out `Err(...)`, through blocks and branches.
@(private = "file")
written_err :: proc(e: ^Expr) -> bool {
	if e.type != nil && prune(e.type).kind == .Never do return true
	#partial switch v in e.v {
	case Block_Expr:
		return block_written_err(v.block)
	case If_Expr:
		return v.otherwise != nil && block_written_err(v.then) && written_err(v.otherwise)
	case Match_Expr:
		for arm in v.arms do if !written_err(arm.body) do return false
		return true
	case Match_Type:
		for arm in v.arms do if !written_err(arm.body) do return false
		return true
	case Call:
		if res, is_variant := e.res.(Res_Variant_Call); is_variant do return res.info == result_info && res.info.variants[res.index].name == "Err"
	}
	return false
}

@(private = "file")
block_written_err :: proc(b: ^Block) -> bool {
	if len(b.stmts) == 0 do return false
	last, is_expr := b.stmts[len(b.stmts) - 1].v.(Expr_Stmt)
	return is_expr && written_err(last.expr)
}

// A function or closure whose every way out is an `Err(...)` can't succeed, so its success type is `never`, rather than an unknown nothing
// could ever settle: `let r = check()` has a type, and `try check()` ends what it's in.
// The expected type comes first: `both(() => Err(...), 7)` succeeds with the `int` its `T` already is.
@(private = "file")
never_succeeds :: proc(body: ^Body, expected: ^Type = nil) {
	if body.succeeds do return
	ok_is_never(body.ok_ret, expected)
}

@(private = "file")
ok_is_never :: proc(ok, expected: ^Type) {
	if x := prune(expected) if expected != nil else nil; x != nil && x.kind == .Named && x.info == result_info do unify(ok, x.args[0])
	if o := prune(ok); o.kind == .Var && o.literal == .None do unify(o, t_never)
}

@(private = "file")
returns_written :: proc(returned: []Returned) -> bool {
	for r in returned do if !written_number(r.value) do return false
	return true
}

// `return 1` and `return None` are an `int?`, so the `1` is a `Some`.
@(private = "file")
lift_returns :: proc(body: ^Body, ret: ^Type) {
	for r in body.returned do lift(r.value, r.type, ret)
}

// Nothing marks `Stack(gap: 8) { ... }` as a closure, so what leaves one is written where `=>` says it is.
@(private = "file")
bare_block_help :: proc(word, call: string) -> string {
	return fmt.tprintf("Pass it inside the brackets as `() => {{ ... }}`, where `%s` leaves it: `%s`.", word, call)
}

@(private = "file")
note_result :: proc(body: ^Body, t: ^Type, at: ^Expr) {
	if !body.is_result {
		body.is_result = true
		body.ok_ret = fresh_var()
	}
	if !written_err(at) do body.succeeds = true
	if !unify(body.ok_ret, t.args[0]) {
		error(at.pos, at.end, fmt.tprintf("this returns `%s`, but an earlier `return` returned `%s`", type_name(t), type_name(result_of(body.ok_ret, t.args[1]))))
	}
	// A number hasn't settled on a type yet, but it's still what comes back. What's truly unknown adds nothing.
	settle_literals(t.args[1])
	e := prune(t.args[1])
	if e.kind != .Var do append(&body.errors, e)
}

@(private = "file")
check_for :: proc(s: ^Stmt, v: For_Stmt) {
	if for_is_inline(v) {
		check_inline_for(s, v)
		return
	}
	check_for_over(s, v, false)
}

// A loop over a value. `unrollable` is an `inline for` that's the loop it reads as here, whose body can't say `break` or `continue`, so
// that it means the same once a build has unrolled it.
check_for_over :: proc(s: ^Stmt, v: For_Stmt, unrollable: bool) {
	t := prune(for_table(v) != nil ? check_cases(v) : check_expr(v.iterable, nil))
	item := t_poison
	switch {
	case t.kind == .Poison:
	// What reading it went wrong at, as `for i, 5 in`, is what to put right first.
	case errors_within(v.iterable.pos, v.iterable.end):
	case t.kind == .Named && (t.info.name == "List" || t.info.name == "MutList" || t.info.name == "Set" || t.info.name == "MutSet") && t.info.is_prelude:
		item = t.args[0]
	case t.kind == .Named && t.info == range_info:
		item = t_int
	case t.kind == .Named && t.info == chars_info:
		item = t_char
	case t.kind == .Named && t.info == graphemes_info:
		item = t_string
	case t.kind == .Named && t.info.is_prelude && (t.info.name == "Bytes" || t.info.name == "MutBytes"):
		item = t_int
	case:
		help := ""
		if t.kind == .Named && t.info.is_prelude && (t.info.name == "Map" || t.info.name == "MutMap") do help = "Use `.entries()` to loop over a map."
		if t.kind == .Named && t.info == option_info do help = "This might be empty. Handle that first, with `let x = value else { ... }`."
		if t.kind == .Prim && t.prim == .String do help = "Use `.chars()` for its characters, or `.lines()` or `.words()`."
		if is_query_value(v.iterable) do help = query_shape_help(t)
		error(v.iterable.pos, v.iterable.end, fmt.tprintf("`%s` can't be looped over", type_name(t)), help)
	}
	push_scope()
	if for_index_name(v) != "" {
		if t.kind == .Named && t.info == range_info do error(v.iterable.pos, v.iterable.end, "a range is already its own indexes, so it can't have a second loop variable", "Write `for i in 0..n`.")
		c.bindings[rawptr(uintptr(s) + 2)] = declare(for_index_name(v), t_int, false, for_index_pos(v), for_index_pos(v).offset + len(for_index_name(v)))
	}
	c.bindings[s] = declare(v.name, item, false, v.name_pos, v.name_pos.offset + len(v.name))
	saved_loop := c.body.loop
	c.body.loop = {stmt = s}
	if unrollable do c.body.loop = {inline = true}
	check_block(v.body, nil, false)
	c.body.loop = saved_loop
	pop_scope()
	if for_table(v) == nil do return
	// The names are the loop's own or its pattern's, and an error about one that's unused or unknown is about a column.
	if len(for_table(v).columns) == 1 {
		c.bindings[s].column = true
		append(&c.lets, c.bindings[s])
		return
	}
	for field in let_pattern(v.body.stmts[0].v.(Let_Stmt)).v.(Pat_Ctor).fields {
		if b, ok := c.bindings[field.pattern]; ok do b.column = true
	}
}

// The rows of a `cases` table, as the list its loop goes over. Each column is checked top to bottom as a list of its cells would be (so `41`
// and `None` make an `int?`), or against the type its header gives. A cell that doesn't fit is reported at that cell. A row is then a tuple of
// the columns' types, which a written-out list of tuples can't be: there, a `41` and a `None` in two rows don't agree.
@(private = "file")
check_cases :: proc(v: For_Stmt) -> ^Type {
	table := for_table(v)
	types := make([]^Type, len(table.columns))
	for column, at in table.columns {
		cells := make([]^Expr, len(table.rows), context.temp_allocator)
		for row, i in table.rows do cells[i] = row[at]
		types[at] = check_column(column, cells)
	}
	item := types[0]
	if len(types) > 1 {
		info := c.prelude.types[tuple_name(len(types))]
		item = named_type(info, types)
		for row in v.iterable.v.(List_Lit).items {
			row.res = new_res(Res_Record_Data{info, -1, types})
			row.type = item
		}
	}
	v.iterable.type = named_type(list_info, slice.clone([]^Type{item}))
	return v.iterable.type
}

@(private = "file")
check_column :: proc(column: Case_Column, cells: []^Expr) -> ^Type {
	// Its rows had mistakes in them, which have been said.
	if len(cells) == 0 do return t_poison
	if column.type != nil {
		declared := resolve_type(column.type, type_params_in_scope())
		for cell in cells do coerce(check_expr(cell, declared), declared, cell, column.name, label_format = "the column `%s`")
		return declared
	}
	item: ^Type
	set_by := cells[0] // the cell that made the column what it is so far
	types := make([]^Type, len(cells), context.temp_allocator)
	for cell, i in cells {
		t := check_expr(cell, earlier_says(item) if item != nil else nil)
		if item == nil {
			item, types[i] = t, t
			continue
		}
		joined, ok := join_wrapping(item, t)
		if !ok {
			earlier := true
			for before in cells[:i] do earlier = earlier && written_number(before)
			if float_from_written(item, t, earlier, written_number(cell)) do joined, ok = join_wrapping(item, t)
		}
		if !ok {
			d := error(cell.pos, cell.end, fmt.tprintf("the column `%s` holds `%s`, but this is `%s`", column.name, type_name(item), type_name(t)), fmt.tprintf("For a column that takes both, write its type in the header, as in `%s: Type`.", column.name))
			relate(d, set_by.pos, set_by.end, fmt.tprintf("this row made it `%s`", type_name(item)))
			continue
		}
		types[i] = t
		if type_name(joined) != type_name(item) do set_by = cell
		item = joined
	}
	for cell, i in cells {
		if types[i] != nil do lift(cell, types[i], item)
	}
	if pruned := prune(item); pruned.kind == .Variant do item = named_type(pruned.info, pruned.args)
	return item
}

// Whether falling off the end of this body will be reported, which is the only error to give for a value left on its last line.
@(private = "file")
body_returns_a_value :: proc(body: ^Body) -> bool {
	if body.is_result do return true
	want := body.inferring ? body.value_ret : body.ret
	if want == nil do return false
	kind := prune(want).kind
	return kind != .Void && kind != .Poison
}

// An expression whose value nothing is going to use.
check_discarded :: proc(e: ^Expr, from := -1) {
	report_dropped(e, check_statement_expr(e), from)
}

// What can be left unused silently: what a removal took out, and how many rows a statement touched, where the action is the point and the
// answer is there for whoever wants it, with or without a `.context(...)` saying what it was doing. A query that asks for data asked for
// something, however small: `select count(*)`, `returning id`.
is_droppable :: proc(e: ^Expr) -> bool {
	if attempt, is_try := e.v.(Try_Expr); is_try {
		value := attempt.value
		if said, is_said := value.res.(Res_Call); is_said && said.f.owner != nil && said.f.owner.name == "Result" && said.f.name == "context" {
			if call, is_call := value.v.(Call); is_call {
				if field, is_field := call.callee.v.(Field_Expr); is_field do value = field.base
			}
		}
		query, is_query := value.res.(Res_Call)
		return is_query && query.f.pkg != nil && query.f.name in query.f.pkg.row_count_queries
	}
	call, is_call := e.res.(Res_Call)
	if !is_call || call.f.owner == nil do return false // and nothing else can have a name from the prelude
	switch fmt.tprintf("%s.%s", call.f.owner.name, call.f.name) {
	case "MutList.pop", "MutList.remove", "MutMap.remove", "MutSet.remove":
		return true
	}
	return false
}

// A dropped value was either forgotten or never did anything: `s.trim()` leaves `s` as it was, and `xs.add(1)` looks the same as the
// call on a `MutList` that really adds. Dropping one on purpose is one `let _ =` away.
@(private = "file")
report_dropped :: proc(e: ^Expr, t: ^Type, from := -1) {
	t := prune(t)
	// `s.parallel(() => reindex())` has nothing to wait for but its finishing, and its scope sees to that.
	if t.kind == .Named && t.info.is_prelude && t.info.name == "Task" && prune(t.args[0]).kind == .Void do return
	#partial switch t.kind {
	case .Void, .Never, .Poison:
		return
	}
	if is_droppable(e) do return
	// What has an error in it is likely unused because of that error, so this gives way to one, even one said later.
	// `from` is where its statement starts, which can be before it, as `await` is before `f()`.
	start := e.pos
	if from >= 0 && from < start.offset do start.offset = from
	if has_poison(t) || errors_within(start, e.end) do return
	call, is_call := e.res.(Res_Call)
	at, end := call_place(e)
	d: ^Diagnostic
	switch {
	case is_call && call.f.decl.is_component:
		d = error(at, end, fmt.tprintf("`%s` returns `%s`, and ignoring it would ignore what the user did", call.f.name, type_name(t)), "Use it, as in `if Button(...) { ... }`, or write `let _ = ...` to ignore it on purpose.")
	case t.kind == .Named && t.info == result_info:
		in_void_closure := c.lambda_depth > 0 && !c.body.inferring && c.body.ret != nil && prune(c.body.ret).kind == .Void
		d = error(at, end, "this returns a `Result`, and ignoring it would ignore a possible error", in_void_closure ? "What this closure is given to expects nothing back, so handle the error here with `match`, or write `let _ = ...` to ignore it on purpose." : "Use `try` to pass the error on, `match` to handle it, or `let _ = ...` to ignore it on purpose.")
	case is_call && call.receiver != nil && is_new_copy(call.receiver.type, t):
		d = error(at, end, fmt.tprintf("`%s` doesn't change what it's called on: it returns a new `%s`, and nothing uses it", call.f.name, type_name(t)), "Assign it to something, or use a mutable type if this should change in place.")
	case c.lambda_depth > 0 && !c.body.inferring && c.body.ret != nil && prune(c.body.ret).kind == .Void:
		// A closure given to something that expects nothing back, as `s.spawn` does, can't give it back.
		d = error(at, end, fmt.tprintf("this is `%s`, and nothing uses it", type_name(t)), "What this closure is given to expects nothing back. Use the value here, or write `let _ = ...` to ignore it on purpose.")
	case:
		d = error(at, end, fmt.tprintf("this is `%s`, and nothing uses it", type_name(t)), "Use it, return it and give the function a return type, or write `let _ = ...` to ignore it on purpose.")
	}
	if d != nil do d.yields_to = {start.offset, max(e.end, e.pos.offset + 1)}
}

@(private = "file")
is_new_copy :: proc(receiver, result: ^Type) -> bool {
	receiver, result := prune(receiver), prune(result)
	if receiver == nil || receiver.kind != result.kind do return false
	if receiver.kind == .Prim do return receiver.prim == result.prim
	return receiver.kind == .Named && receiver.info == result.info && !receiver.info.is_mutable
}

// `if` and `match` used as statements don't need their branches to agree.
@(private = "file")
check_statement_expr :: proc(e: ^Expr) -> ^Type {
	#partial switch v in e.v {
	case If_Expr:
		if chosen := decided_if(e, v); chosen != nil {
			e^ = chosen^
			return check_statement_expr(e)
		}
		check_if(e, v, nil, false)
		e.type = expr_diverges(e) ? t_never : t_void
		return e.type
	case Match_Expr:
		check_match(e, v, nil, false)
		e.type = expr_diverges(e) ? t_never : t_void
		return e.type
	case Match_Type:
		// An instance's is the arm that takes its type, from here on.
		if chosen, _, took := check_match_type(e, v, nil, false); chosen != nil {
			e^ = chosen^
			if took.iface != nil do append(&c.asked_as, took)
			defer if took.iface != nil do pop(&c.asked_as)
			return check_statement_expr(e)
		}
		e.type = expr_diverges(e) ? t_never : t_void
		return e.type
	case Block_Expr:
		check_block(v.block, nil, false)
		e.type = block_diverges(v.block) ? t_never : t_void
		return e.type
	}
	return check_expr(e, nil)
}

@(private = "file")
is_numeric :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t.kind == .Var do return t.literal != .None
	return t.kind == .Prim && (is_int_prim(t.prim) || is_float_prim(t.prim) || t.prim == .Decimal)
}

@(private = "file")
is_integer :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t.kind == .Var do return t.literal == .Int
	return t.kind == .Prim && is_int_prim(t.prim)
}

// One type for two branches, where they're the same or are variants of the same union.
@(private = "file")
join :: proc(a, b: ^Type) -> (^Type, bool) {
	a, b := prune(a), prune(b)
	if a.kind == .Never do return b, true
	if b.kind == .Never do return a, true
	if a.kind == .Variant && b.kind == .Variant && a.info == b.info {
		if a.variant == b.variant && unify_args(a.args, b.args) do return a, true
		if unify_args(a.args, b.args) do return named_type(a.info, a.args), true
		return nil, false
	}
	if a.kind == .Variant && b.kind == .Named && a.info == b.info && unify_args(a.args, b.args) do return b, true
	if b.kind == .Variant && a.kind == .Named && a.info == b.info && unify_args(a.args, b.args) do return a, true
	if a.kind == .Named && b.kind == .Named && a.info == result_info && b.info == result_info {
		// What each holds when it works joins as two branches would, so `Ok(Shape.Dot)` and `Ok(Shape.Circle(1.0))` hold a `Shape`.
		ok, joined := join(a.args[0], b.args[0])
		if !joined do return nil, false
		// An `Ok(0)` says nothing about how it fails, so it takes the other branch's error type rather than adding an unknown to the union.
		ea, eb := prune(a.args[1]), prune(b.args[1])
		if ea.kind == .Var || eb.kind == .Var {
			if !unify(ea, eb) do return nil, false
			return result_of(ok, eb), true
		}
		return result_of(ok, make_set({ea, eb})), true
	}
	// `("a", Shape.A)` and `("b", Shape.B)` are a `(string, Shape)`, as the variants alone are a `Shape`. Only for what can't change, since
	// a `MutList<Shape.A>` that went in as a `MutList<Shape>` could be given a `Shape.B`.
	if a.kind == .Named && b.kind == .Named && a.info == b.info && (a.info.is_tuple || a.info == option_info) {
		args := make([]^Type, len(a.args))
		for _, i in a.args {
			joined, ok := join(a.args[i], b.args[i])
			if !ok do return nil, false
			args[i] = joined
		}
		return named_type(a.info, args), true
	}
	if unify(a, b) do return a, true
	return nil, false
}

// Like `join`, but a `T` with a `T?` is the `T?`, as `return 1` and `return None` are an `int?`: a branch that can be empty makes the rest
// optional. Never `T??`, which is only ever written out. The caller wraps what was the `T` in `Some` with `lift`, so this is only at the
// top level: inside a tuple or an optional, nothing would wrap it.
@(private = "file")
join_wrapping :: proc(a, b: ^Type) -> (^Type, bool) {
	if joined, ok := join(a, b); ok do return joined, true
	pa, pb := prune(a), prune(b)
	opt, other := pa, pb
	if !lifts_into_option(other, opt) do opt, other = pb, pa
	if !lifts_into_option(other, opt) do return nil, false
	inner, ok := join(opt.args[0], other)
	if !ok do return nil, false
	return option_of(inner), true
}

// The type an earlier arm or item gives a later one, where it has a union in it, so a later `.Time` means the same union's: the first
// arm's `Kind.Date` makes a later `.Time` a `Kind.Time`. It's the whole union, since the next can be another variant. Only where there's
// a union, as that's all a short form needs; anything more would let the first arm decide what a literal in the next one is.
@(private = "file")
earlier_says :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if t.kind != .Named && t.kind != .Variant do return nil
	// An optional's inside counts, and so does a tuple's, where it has a union. A `Result` already has its own rules for joining what its
	// arms fail with.
	if t.info.is_tuple || t.info == option_info {
		args := make([]^Type, len(t.args))
		says := false
		for a, i in t.args {
			args[i] = earlier_says(a)
			says = says || args[i] != nil
			if args[i] == nil do args[i] = fresh_var()
		}
		return named_type(t.info, args) if says else nil
	}
	if t.info.kind == .Union && t.info != result_info do return named_type(t.info, t.args)
	return nil
}

check_expr :: proc(e: ^Expr, expected: ^Type) -> ^Type {
	was_made := c.made_here
	c.made_here = e.made
	defer c.made_here = was_made
	// A union's member, then what's inside an optional, as often as that takes: `.Empty` where an `Option<M | int>` goes is an `M`.
	x := expected
	for _ in 0 ..< 4 {
		narrower := expected_of_literal(e, member_written(e, x))
		if narrower == x do break
		x = narrower
	}
	t := check_expr_inner(e, x)
	e.type = t
	if call, is_call := e.res.(Res_Call); is_call do note_error_use(e, call)
	return t
}

@(private = "file")
check_expr_inner :: proc(e: ^Expr, expected: ^Type) -> ^Type {
	switch v in e.v {
	case Int_Lit:
		t := int_literal_type(expected)
		append(&c.int_literals, Int_Literal_Use{e, v.text, false, t})
		return t
	case Float_Lit:
		t := fresh_var(.Float)
		// Only a `Decimal` has limits to check it against.
		append(&c.int_literals, Int_Literal_Use{e, v.text, false, t})
		return t
	case Char_Lit:
		return t_char
	case Bool_Lit:
		return t_bool
	case String_Lit:
		if v.name != nil do return check_constraint_name(v.name)
		parts := v.parts
		// `"${f.name}"` in an `inline for` is that field's name, spliced into the text around it.
		if c.in_fn != nil && c.in_fn.specialization != nil do parts = splice_field_names(e, v).parts
		for part in parts {
			t := prune(check_expr(part, nil))
			note_implicit_use(part)
			if t.kind == .Void {
				error(part.pos, part.end, "this doesn't produce a value, so there's nothing to put in the string")
			}
			if t.kind == .Named && t.info == option_info {
				error(part.pos, part.end, fmt.tprintf("this is `%s`, so it might be empty, and the text would say so with `Some(...)` or `None`", type_name(t)), "Handle it first with `??` or `if let`, or use `debug(x)` to show it as it is.")
			}
			if t.kind == .Named && t.info == result_info {
				error(part.pos, part.end, fmt.tprintf("this is `%s`, so it might have failed, and the text would say so with `Ok(...)` or `Err(...)`", type_name(t)), "Handle it first with `??` or `match`, or use `debug(x)` to show it as it is.")
			}
			// Interpolating a value calls its `toString`, so this one would never finish.
			if id, is_id := part.v.(Ident); is_id && id.name == "self" && t.kind == .Named && c.body != nil && c.body.name == "toString" {
				if m, ok := t.info.methods["toString"]; ok && (len(m.params) == 0 || m.params[0].has_default) {
					error(part.pos, part.end, "`${self}` calls `toString`, so this would call itself forever", "Interpolate its fields instead.")
				}
			}
		}
		return t_string
	case List_Lit:
		return check_list(e, v, expected)
	case Ident:
		return check_ident(e, v, expected)
	case Field_Expr:
		return check_field(e, v, expected)
	case Dot_Name:
		return check_dot_name(e, v, expected, nil)
	case Call:
		return check_call(e, v, expected)
	case Record_Lit:
		t := check_record(e, v, expected)
		// What an `@` path with a root that leaves out what it holds became, checked again.
		if record_path(v) != nil {
			if root, _, is_place := place_of(t); is_place && has_unknown(root) do append(&c.open_paths, e)
		}
		return t
	case Path_Expr:
		return check_path(e, v, expected)
	case With_Expr:
		return check_with(e, v, expected)
	case Into_Expr:
		return check_into(e, v, expected)
	case Lambda:
		return check_lambda(e, v, expected)
	case Binary:
		return check_binary(e, v, expected)
	case Unary:
		return check_unary(e, v, expected)
	case Try_Expr:
		return check_try(e, v, expected)
	case If_Expr:
		// An instance's `if i == 0` is the branch it takes, from here on.
		if chosen := decided_if(e, v); chosen != nil {
			e^ = chosen^
			return check_expr(e, expected)
		}
		return check_if(e, v, expected, true)
	case Match_Expr:
		return check_match(e, v, expected, true)
	case Match_Type:
		// An instance's is the arm that takes its type, from here on, and checked as that.
		chosen, t, took := check_match_type(e, v, expected, true)
		if chosen == nil do return t
		e^ = chosen^
		if took.iface != nil do append(&c.asked_as, took)
		defer if took.iface != nil do pop(&c.asked_as)
		return check_expr(e, expected)
	case Is_Expr:
		subject := check_expr(v.value, nil)
		narrow_before := len(c.file.diagnostics)
		defer explain_narrow_var(v.value, narrow_before)
		push_scope()
		check_pattern(v.pattern, subject)
		pop_scope()
		if pattern_binds(v.pattern) {
			error(v.pattern.pos, v.pattern.end, "`is` only asks what something is, so it can't bind a name", "Use `if let`, as in `if let .Item(x) = value`.")
		}
		return t_bool
	case Block_Expr:
		return check_block(v.block, expected, true)
	case Range_Expr:
		from := check_expr(v.from, t_int)
		to := check_expr(v.to, t_int)
		coerce(from, t_int, v.from, "a range")
		coerce(to, t_int, v.to, "a range")
		return named_type(range_info, nil)
	case Index_Expr:
		if b := held_binding_of(v.base); b != nil do return held_value(e, v, b)
		base := prune(check_expr(v.base, nil))
		inner := base
		if base.kind == .Named && base.info == option_info && (v.optional || chain_is_optional(v.base)) do inner = prune(base.args[0])
		if inner != base && !v.optional && indexed_by_number(inner) {
			// `n?.tags[0]`: the index is part of the chain, as a field or a method after `?.` is. It's read as a call of the list's own
			// indexing, so an empty `n` gives `None` and nothing is indexed.
			append(&c.rewrites, Rewrite{e, e^})
			callee := new_expr_at(v.base.pos, v.index.end, Field_Expr{base = v.base, name = "$item", name_pos = v.index.pos, name_end = v.index.end})
			e.v = Call{callee = callee, args = slice.clone([]Call_Arg{{value = v.index}})}
			return check_expr(e, expected)
		}
		if v.optional || positions(inner) > 0 do return check_position(e, v, base)
		index := check_expr(v.index, t_int)
		if indexed_by_number(base) do coerce(index, t_int, v.index, "an index")
		return indexed_item(base, v.base)
	}
	return t_poison
}

// A number literal where a float belongs is that float, just as `200` where a `u8` belongs is a `u8`. The literal is that type; it isn't
// a conversion, so a variable holding an `int` still needs `float(n)`.
@(private = "file")
int_literal_type :: proc(expected: ^Type) -> ^Type {
	if expected != nil {
		x := prune(expected)
		if (x.kind == .Prim && takes_float_literal(x.prim)) || (x.kind == .Var && x.literal == .Float) do return x
	}
	return fresh_var(.Int)
}

// `2 * x`: the literal on the left can only learn its type from the right.
@(private = "file")
is_literal_arithmetic :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Int_Lit:
		return true
	case Unary:
		return v.op == .Neg && is_literal_arithmetic(v.value)
	case Binary:
		#partial switch v.op {
		case .Add, .Sub, .Mul, .Div, .Rem:
			return is_literal_arithmetic(v.left) && is_literal_arithmetic(v.right)
		}
	}
	return false
}

// Whether `e` gives only number literals, through blocks and branches: `if c { 1 } else { 2 }` does, and `n` doesn't.
@(private = "file")
written_number :: proc(e: ^Expr) -> bool {
	if e.type != nil && prune(e.type).kind == .Never do return true
	#partial switch v in e.v {
	case Block_Expr:
		return block_written_number(v.block)
	case If_Expr:
		return v.otherwise != nil && block_written_number(v.then) && written_number(v.otherwise)
	case Match_Expr:
		for arm in v.arms do if !written_number(arm.body) do return false
		return true
	case Match_Type:
		for arm in v.arms do if !written_number(arm.body) do return false
		return true
	}
	return is_literal_arithmetic(e)
}

@(private = "file")
block_written_number :: proc(b: ^Block) -> bool {
	if len(b.stmts) == 0 do return false
	last, is_expr := b.stmts[len(b.stmts) - 1].v.(Expr_Stmt)
	return is_expr && written_number(last.expr)
}

// `[1, 2.5]` and `if c { 1 } else { 2.5 }`: a whole number written out beside a float is a float, as in `2.5 * 2`. Only when written out:
// otherwise `let n = 3` and then `[n / 2, 0.5]` would make `n / 2` divide as floats where nothing says so. `a_written` and `b_written` say whether
// everything that gave each side its type was written out.
@(private = "file")
float_from_written :: proc(a, b: ^Type, a_written, b_written: bool) -> bool {
	is_float :: proc(t: ^Type) -> bool {return t.kind == .Var && t.literal == .Float || t.kind == .Prim && takes_float_literal(t.prim)}
	pa, pb := prune(a), prune(b)
	if pa.kind == .Var && pa.literal == .Int && a_written && is_float(pb) {
		pa.bound = pb
		return true
	}
	if pb.kind == .Var && pb.literal == .Int && b_written && is_float(pa) {
		pb.bound = pa
		return true
	}
	return false
}

// Whether `e` is what a query gives, as `try db.sql { ... }` or a `let` that holds that is, which lowering made a call of a `$sql_` function.
@(private = "file")
is_query_value :: proc(e: ^Expr) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case Try_Expr:
		return is_query_value(v.value)
	case Ident:
		b := lookup(v.name)
		return b != nil && b.from_query
	case Call:
		#partial switch callee in v.callee.v {
		case Ident: return strings.has_prefix(callee.name, "$sql_")
		case Field_Expr: return strings.has_prefix(callee.name, "$sql_")
		}
	}
	return false
}

// Why a query gives what isn't a list, for a mistake that took it for one. The rows a query can give are worked out from it.
@(private = "file")
query_shape_help :: proc(t: ^Type) -> string {
	t := prune(t)
	if t.kind == .Named && t.info == option_info {
		return "Handle the `None` with `let row = ... else { ... }`. This query finds at most one row, by a unique key or `limit 1`, so it returns that row or `None`, not a list."
	}
	if t.kind == .Named && t.info.kind == .Record && !t.info.is_tuple {
		return "Use it as one row. An aggregate with no `group by`, or an `insert` of one row, returns that row and not a list."
	}
	return "Use it as one value. A query of one column that returns one row, as an aggregate with no `group by` does, returns that value and not a list."
}

// Whether `xs[i]` takes a number, as a list's does. What can't be indexed at all is told that, and not what its index should be.
@(private = "file")
indexed_by_number :: proc(base: ^Type) -> bool {
	base := prune(base)
	return base.kind == .Named && base.info.is_prelude && (base.info.name == "List" || base.info.name == "MutList")
}

// The type of `xs[i]`. Only a list is indexed: a missing key or a character's position are other questions, with other ways to ask them.
@(private = "file")
indexed_item :: proc(base: ^Type, at: ^Expr) -> ^Type {
	base := prune(base)
	switch {
	case base.kind == .Poison:
	case base.kind == .Named && base.info.is_prelude && (base.info.name == "List" || base.info.name == "MutList"):
		return base.args[0]
	case base.kind == .Named && base.info == option_info:
		error(at.pos, at.end, fmt.tprintf("`%s` might be empty, so it can't be indexed directly", type_name(base)), is_query_value(at) ? query_shape_help(base) : "Use `??` or `match`, or `let x = value else { ... }`.")
	case base.kind == .Named && base.info.is_prelude && (base.info.name == "Map" || base.info.name == "MutMap"):
		error(at.pos, at.end, fmt.tprintf("`%s` can't be indexed, because a key might not be there", type_name(base)), "Use `.get(key)`, which says whether it is.")
	case base.kind == .Prim && base.prim == .String:
		error(at.pos, at.end, "a `string` can't be indexed", "Use `.chars()` for its characters, `.charAt(at)` or `.byteAt(at)` for one at a byte offset, or `.slice(from, to: end)` for a piece of it.")
	case base.kind == .Named && base.info.is_prelude && (base.info.name == "Bytes" || base.info.name == "MutBytes"):
		error(at.pos, at.end, fmt.tprintf("`%s` can't be indexed", type_name(base)), "Use `.at(i)` for the byte at `i`, which panics out of range, or `.get(i)`, which gives `None` there.")
	case base.kind == .Var:
		error(at.pos, at.end, "the type here isn't known yet, so it can't be indexed", "Write the type where this value is declared.")
	case:
		error(at.pos, at.end, fmt.tprintf("`%s` can't be indexed", type_name(base)), is_query_value(at) ? query_shape_help(base) : "")
	}
	return t_poison
}

@(private = "file")
check_list :: proc(e: ^Expr, v: List_Lit, expected: ^Type) -> ^Type {
	item_expected: ^Type
	if expected != nil {
		x := prune(expected)
		// An unknown says nothing yet, and mustn't be settled by the first item alone: `items.concat([Shape.A, Shape.B])`.
		if x.kind == .Named && x.info == list_info {
			known := prune(x.args[0])
			if known.kind != .Var || known.literal != .None do item_expected = known
		}
		// A list where a mistake already said what's wrong: its items aren't asked what they are.
		if x.kind == .Poison {
			for value in v.items do check_expr(value, t_poison)
			return t_poison
		}
	}
	item: ^Type = item_expected
	item_types := make([]^Type, len(v.items), context.temp_allocator)
	for value, value_index in v.items {
		t := check_expr(value, item_expected if item_expected != nil else earlier_says(item) if item != nil else nil)
		if item_expected != nil {
			coerce(t, item_expected, value, "a list item")
			continue
		}
		item_types[value_index] = t
		if item == nil {
			item = t
			continue
		}
		joined, ok := join_wrapping(item, t)
		if !ok {
			earlier := true
			for before in v.items[:value_index] do earlier = earlier && written_number(before)
			if float_from_written(item, t, earlier, written_number(value)) do joined, ok = join_wrapping(item, t)
		}
		if !ok {
			error(value.pos, value.end, fmt.tprintf("the items of a list have to agree, but this is `%s` and the first was `%s`", type_name(t), type_name(item)), shared_interface_help(item, t, "let items: List<%s> = [...]"))
			continue
		}
		item = joined
	}
	for value, i in v.items {
		if item_types[i] != nil do lift(value, item_types[i], item)
	}
	if item == nil {
		item = fresh_var()
		item.widens = true
	}
	// `[Shape.A]` holds `Shape`s, as `MutList.empty()` does after pushing one. Only an annotation makes it narrower.
	if pruned := prune(item); item_expected == nil && pruned.kind == .Variant do item = named_type(pruned.info, pruned.args)
	args := make([]^Type, 1)
	args[0] = item
	return named_type(list_info, args)
}

// The function being declared, if a `T` in its signature is most likely a type parameter it didn't declare: one capital letter, maybe
// followed by digits, as in `T`, `K` and `V2`. A longer name is more likely a misspelt or unimported type.
@(private = "file")
undeclared_type_param :: proc(name: string) -> ^Fn_Decl {
	d := c.signature_of
	if d == nil || len(name) == 0 || name[0] < 'A' || name[0] > 'Z' do return nil
	for ch in name[1:] {
		if ch < '0' || ch > '9' do return nil
	}
	return d
}

// Where the `>` that ends a function's type parameters is, or -1.
@(private = "file")
type_params_end :: proc(d: ^Fn_Decl) -> int {
	text := checked_text()
	depth := 0
	for i := d.params[len(d.params) - 1].pos.offset; i < len(text); i += 1 {
		switch text[i] {
		case '<': depth += 1
		case '>':
			if depth == 0 do return i
			depth -= 1
		case '(', '\n': return -1
		}
	}
	return -1
}

@(private = "file")
unknown_name :: proc(e: ^Expr, name: string) {
	if name == "<error>" do return
	// A query whose lowering stopped at a mistake said already, as a view that couldn't be worked out, has no function made for it.
	if strings.has_prefix(name, "$sql_") && program_has_errors(c.file) do return
	// `Thing::make` or `println!("x")`: what's said of what comes right after the name is the mistake to put right first.
	if errors_within(Pos{offset = e.end}, e.end + 1) do return
	if is_completing(name) {
		complete_names(e.pos)
		return
	}
	if f := c.defaults_of; f != nil {
		used := f.has_self && name == "self"
		for p in f.params do used = used || p.name == name
		if used {
			error(e.pos, e.end, fmt.tprintf("a default can't use `%s`, because defaults are evaluated where the function is called", name), "Take an optional instead, and set it in the body.")
			return
		}
	}
	switch name {
	case "fieldsOf":
		keep_said(error(e.pos, e.end, "`fieldsOf` only goes in the header of an `inline for`, or before `.length`", "Write `inline for f in fieldsOf<T>() { ... }`, where `f.name` is each field's name and `f.get(x)` reads it from `x`."))
		return
	case "variantsOf":
		keep_said(error(e.pos, e.end, "`variantsOf` only goes in the header of an `inline for`, or before `.length`", "Write `inline for v in variantsOf<T>() { ... }`, where `v.name` is each variant's name and `v.of(x)` is `x` as that variant, or `None`."))
		return
	case "typeArgsOf":
		keep_said(error(e.pos, e.end, "`typeArgsOf` only goes in the header of an `inline for`, or before `.length`", "Write `inline for a in typeArgsOf<T>() { ... }`, where `a.Type` is each type argument, as `int` in `List<int>`."))
		return
	case "unionOf":
		keep_said(error(e.pos, e.end, "`unionOf` only goes in the header of an `inline for`, or before `.length`", "Write `inline for u in unionOf<T>() { ... }`, where `u.Type` is the union a variant's type is one of, as `Refusal` for `Refusal.Banned`."))
		return
	case "self":
		error(e.pos, e.end, "there's no `self` here", "Only a method has one, when it's declared as `fn Type.name(self)`.")
		return
	case "it":
		error(e.pos, e.end, "there's nothing called `it` here", "Closures name their parameters, as in `x => x + 1`.")
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	for s := c.scope; s != nil; s = s.parent {
		for n in s.bindings do append(&names, n.name)
	}
	names_in_scope(&names, .Fn, e.pos.offset)
	names_in_scope(&names, .Const, e.pos.offset)
	// A value's name isn't a typo for a type's, which starts with a different case.
	upper :: proc(s: string) -> bool {return len(s) > 0 && 'A' <= s[0] && s[0] <= 'Z'}
	types := make([dynamic]string, context.temp_allocator)
	names_in_scope(&types, .Type, e.pos.offset)
	for n in types {
		if upper(n) == upper(name) do append(&names, n)
	}
	if from_failed_import(name, e.pos.offset) do return
	help := member_habit(name, checked_text(), e.end)
	if help == "" do help = import_hint(name, e.pos.offset)
	if help != "" && already_hinted(name, e.pos.offset) do return
	if help == "" do help = variant_hint(name)
	if help == "" do help = name_habit(name)
	if close := closest_name(name, names[:]); close != "" && help == "" do help = fmt.tprintf("Did you mean `%s`?", close)
	if help == "" do help = NOTHING_BY_THAT_NAME
	d := error(e.pos, e.end, fmt.tprintf("there's nothing called `%s` here", name), help)
	if answer := one_word_answer(name); answer != "" && (answer != "self" || lookup("self") != nil) do fixed(d, e.pos.offset, e.end, answer)
	import_fix(d, name, e.pos.offset)
	if owner := variant_owner(name); owner != "" && help == variant_hint(name) do fixed(d, e.pos.offset, e.end, fmt.tprintf("%s.%s", owner, name))
}

// The union that has a variant of this name, when it's in this package or the prelude.
@(private = "file")
variant_owner :: proc(name: string) -> string {
	find :: proc(pkg: ^Package, name: string) -> string {
		for type_name, info in pkg.types {
			// A prelude type only a library's import names, as `shape`'s `Limit`, isn't one a file can write by its name alone.
			if is_internal_name(type_name) || pkg == c.prelude && needs_import(info) do continue
			for variant in info.variants {
				if variant.name == name do return type_name
			}
		}
		return ""
	}
	if owner := find(c.pkg, name); owner != "" do return owner
	return c.prelude != c.pkg ? find(c.prelude, name) : ""
}

@(private = "file")
variant_hint :: proc(name: string) -> string {
	owner := variant_owner(name)
	return owner != "" ? fmt.tprintf("Write `%s.%s`, or `.%s` where the type is known.", owner, name, name) : ""
}

// How an expression was written, for saying exactly what to write. Generated code has no text of its own, and text spread over lines doesn't read well in a sentence.
written :: proc(e: ^Expr, otherwise := "x") -> string {
	if e.pos.offset < 0 || e.end > len(checked_text()) || e.pos.offset >= e.end do return otherwise
	text := checked_text()[e.pos.offset:e.end]
	return strings.contains_rune(text, '\n') ? otherwise : text
}

// How a value reads inside a string: `a` from "a", `a${b}` from "a${b}", and `${x}` from `x`. A raw or multi-line string is wrapped,
// as its text means something else between ordinary quotes.
@(private = "file")
as_text_part :: proc(e: ^Expr) -> string {
	text := written(e)
	if _, is_text := e.v.(String_Lit); is_text && len(text) >= 2 && text[0] == '"' && text[len(text) - 1] == '"' && !strings.has_prefix(text, "\"\"\"") do return text[1:len(text) - 1]
	return fmt.tprintf("${{%s}}", text)
}

// Records that the lambdas being checked use a binding from outside, which decides whether they can be shared. `at` is the use.
@(private = "file")
note_capture :: proc(b: ^Binding, assigned: bool, at: ^Expr) {
	if b.lambda_depth >= c.lambda_depth do return
	mutable := b.is_var || assigned || !is_shareable(b.type)
	if b.is_var do b.boxed = true
	for &frame in lambda_frames {
		if b.lambda_depth >= frame.depth do continue
		found := false
		for existing in frame.captures do found = found || existing == b
		if !found {
			append(&frame.captures, b)
			append(&frame.captured_at, Captured_At{at.pos, at.end})
		}
		if mutable && frame.fn_type != nil {
			frame.fn_type.mutable = true
			if type_captured(frame.fn_type) == "" do type_extra_mut(frame.fn_type).captured = b.name
		}
	}
}

// A closure that writes to what it captures, or to a field or item of it, names that in an error about capturing it, as the help for it
// differs from the help for one it only reads.
@(private = "file")
note_written_capture :: proc(target: ^Expr) {
	root := target
	for {
		if f, is_field := root.v.(Field_Expr); is_field {
			root = f.base
		} else if ix, is_index := root.v.(Index_Expr); is_index {
			root = ix.base
		} else {
			break
		}
	}
	local, is_local := root.res.(Res_Local)
	if !is_local || local.binding.lambda_depth >= c.lambda_depth do return
	if !local.binding.is_var && is_shareable(local.binding.type) do return
	for &frame in lambda_frames {
		if local.binding.lambda_depth >= frame.depth || frame.fn_type == nil || !frame.fn_type.mutable || frame.fn_type.captured_written do continue
		type_extra_mut(frame.fn_type).captured, frame.fn_type.captured_written = local.binding.name, true
	}
}

Lambda_Frame :: struct {
	depth:       int,
	fn_type:     ^Type,
	captures:    [dynamic]^Binding,
	captured_at: [dynamic]Captured_At,
}

// Where a closure first uses what it captures by this name, which is where an error about capturing it goes, or nothing when `closure`
// isn't a closure written there.
captured_place :: proc(closure: ^Expr, name: string) -> (at: Captured_At, ok: bool) {
	lambda, is_lambda := closure.res.(Res_Lambda)
	if !is_lambda do return
	for b, i in lambda.captures {
		if b.name == name && i < len(lambda.captured_at) do return lambda.captured_at[i], true
	}
	return
}

lambda_frames: [dynamic]Lambda_Frame

// The variants that can be written without qualification: `Some`, `None`, `Ok` and `Err`.
@(private = "file")
global_variant :: proc(name: string) -> (^Named_Info, int, bool) {
	for info in ([]^Named_Info{option_info, result_info}) {
		if info == nil do continue
		for variant, i in info.variants {
			if variant.name == name do return info, i, true
		}
	}
	return nil, 0, false
}

@(private = "file")
check_ident :: proc(e: ^Expr, v: Ident, expected: ^Type) -> ^Type {
	if v.name == "<error>" do return t_poison
	if b := lookup(v.name); b != nil {
		if b.comptime != nil do return comptime_ident(e, b, expected)
		if b.each_held != nil do return held_alone(e, b)
		if is_template(b.type) && (c.template_read != e || b.lambda_depth < c.lambda_depth) {
			info := prune(b.type).info
			name, help := "a `StringTemplate`", "Call `.text()` or `.render()` on it, or pass it straight on to another `StringTemplate` parameter."
			if info == html_template_info {
				name, help = "an `HtmlTemplate`", "Call `.text()` on it, or pass it straight on to another `HtmlTemplate` parameter, as `html.fragment` has."
			} else if is_lazy_literal(info) {
				name, help = "a `build.Lazy`", "Call `.render()` on it, or pass it straight on to another `build.Lazy` parameter."
			}
			error(e.pos, e.end, fmt.tprintf("`%s` is %s, which only lasts as long as the call it was passed to, so it can't be kept, captured or passed around", v.name, name), help)
		}
		note_capture(b, false, e)
		if b.type.kind == .Fn && b.fn_use != .Other {
			b.fn_use = c.invoking == e && b.lambda_depth == c.lambda_depth ? .Invoked : .Other
		}
		b.used = true
		e.res = Res_Local{b}
		if b.widened != nil do append(&c.widened_uses, e)
		if b.held && c.held_read != e {
			// In the rule of a type of one value, `self` is what it holds, which is what the rule is about. Only `self.value` (or its name)
			// and the type's own methods are asked of the type itself: see `own_in_rule`.
			if t := prune(b.type); t.kind == .Named && t.info.base != nil do return t.info.base
		}
		return b.type
	}
	if b, ok := const_in_scope(v.name, e.pos, e.end); ok {
		e.res = Res_Const{b}
		if b.is_test do note_test_use()
		return const_type(b, e)
	}
	if f, ok := fn_in_scope(v.name, e.pos, e.end); ok do return fn_value(f, e)
	if info, index, ok := global_variant(v.name); ok {
		variant := info.variants[index]
		if len(variant.payload) > 0 || len(variant.fields) > 0 {
			error(e.pos, e.end, fmt.tprintf("`%s` needs a value: `%s(...)`", v.name, v.name))
			return t_poison
		}
		args := fresh_vars(len(info.params))
		e.res = new_res(Res_Unit_Data{info, index, args})
		return named_type(info, args)
	}
	if _, is_type := type_in_scope(v.name, e.pos, e.end); is_type || v.name in c.prims {
		error(e.pos, e.end, fmt.tprintf("`%s` is a type, not a value", v.name), fmt.tprintf("A value of it looks like `%s {{ ... }}` or `%s.something`.", v.name, v.name))
		return t_poison
	}
	if package_named_by(e, true) != nil {
		error(e.pos, e.end, fmt.tprintf("`%s` is a package, not a value", v.name), fmt.tprintf("What's in it looks like `%s.something`.", v.name))
		return t_poison
	}
	unknown_name(e, v.name)
	return t_poison
}

@(private = "file")
fn_value :: proc(f: ^Fn_Info, at: ^Expr) -> ^Type {
	if is_layout_of(f) {
		error(at.pos, at.end, "`layout.of` needs a type argument at the call", "Pass a closure such as `() => layout.of<int>()`.")
	}
	if f.pkg == c.prelude && f.owner != nil && f.owner.name == "Weak" && f.name == "new" do c.uses_weak = true
	// A drop function called by hand closes a handle once and leaves it empty, which needs the handle itself, not what C is given.
	if f.decl.is_extern && len(f.params) == 1 {
		if p := prune(f.params[0].type); p.kind == .Named && p.info.drops == f {
			error(at.pos, at.end, fmt.tprintf("`%s` is what drops a `%s`, so it can only be called", f.name, p.info.name), fmt.tprintf("Write `(x) => %s(x)`.", f.name))
		}
	}
	// What these say is about the call they're in, and a function value isn't one.
	if f.pkg == c.prelude && f.owner == nil && f.decl.body == nil && (f.name == "callerName" || f.name == "panicAtCaller" || f.name == "callerPlace") {
		if f.name == "callerName" do caller_name_misplaced(at.pos, at.end)
		else do error(at.pos, at.end, fmt.tprintf("`%s` is about the call to the function it's in, so it can only be called, not passed", f.name), fmt.tprintf("Write `%s(...)` where it's needed.", f.name))
	}
	t := new(Type)
	t.kind = .Fn
	fresh := fresh_vars(len(f.tparams))
	from, to := f.tparams, fresh
	// A template that's a function of a generic type, as `Box.tag<R>`, is made for its type's arguments too, which come first, as at a call. One
	// the value doesn't settle is what a call that doesn't is given.
	if f.decl.reads_types && made_with_owner(f) {
		owner := fresh_vars(len(own_params(f)))
		for o, j in own_params(f) {
			if at, refines := slice.linear_search(f.tparams, o); refines do owner[j] = fresh[at]
			else do owner[j].widens = true
		}
		from = slice.concatenate([][]^Type{own_params(f), f.tparams})
		to = slice.concatenate([][]^Type{owner, fresh})
	}
	t.params = make([]^Type, len(f.params))
	for p, i in f.params do t.params[i] = subst(p.type, from, to)
	t.ret = subst(fn_return(f, at.pos, at.end), from, to)
	// A function value is a call that's still to come, and a variant handed to it is its union in what asks, as at a call. The code generator
	// widens it, as what it's given is only settled by where the value goes.
	asks: u64
	if asks_what_type(f) do for _, i in fresh do if at := len(to) - len(fresh) + i; at < 64 do asks |= 1 << u64(at)
	at.res = new_res(Res_Fn_Data{f, from, to, asks})
	if declares_error_fn(f) do note_use_of(f, at)
	note_generic_use(at, to)
	if is_test_fn(f) do note_test_use()
	for p, i in f.tparams {
		for b in type_constraints(p) do append(&c.bound_uses, Bound_Use{e = at, label = f.name, param = p.name, type = fresh[i], bound = subst(b, f.tparams, fresh), in_fn = c.in_fn, callee = f, index = i, tparam = p})
	}
	return t
}

// The type whose rule `e` is the `self` of, if it's a type of one value, where `self` alone is what it holds.
rule_self :: proc(e: ^Expr) -> ^Named_Info {
	name, is_name := e.v.(Ident)
	if !is_name do return nil
	b := lookup(name.name)
	if b == nil || !b.held do return nil
	t := prune(b.type)
	return t.kind == .Named ? t.info : nil
}

// `self.name` in such a rule is the type's own `name` if it has one: what it holds (as `self.value` or by its name), or a method it declares.
// Anything else is asked of what it holds, as `self.contains("@")` asks a string.
own_in_rule :: proc(base: ^Expr, name: string) -> bool {
	info := rule_self(base)
	if info == nil do return false
	if is_held_name(info.type_decl, name) do return true
	m, has := info.methods[name]
	return has && m.has_self
}

// Fields a value has: a record's, a variant's, or those every variant of a union shares.
find_field :: proc(t: ^Type, name: string) -> (Field, bool) {
	t := prune(t)
	#partial switch t.kind {
	case .Prim:
		for f in t.info.fields {
			if f.name == name do return f, true
		}
	case .Named:
		if t.info.kind == .Record {
			for f in t.info.fields {
				if f.name == name do return Field{f.name, subst(f.type, t.info.params, t.args), f.is_var, nil}, true
			}
		}
		if t.info.is_prelude && (t.info.name == "Bytes" || t.info.name == "MutBytes" || t.info.name == "Range") && name == "length" do return Field{"length", t_int, false, nil}, true
		// `id.value`, or `age.years` of a `type Age(years: int)`: what a type of one value holds.
		if reads_held(t, name) do return Field{name, subst(t.info.base, t.info.params, t.args), false, nil}, true
		if t.info.kind == .Union && len(t.info.variants) > 0 {
			shared: Field
			for variant, i in t.info.variants {
				found := false
				for f in variant.fields {
					if f.name != name do continue
					type := subst(f.type, t.info.params, t.args)
					if i > 0 && !types_equal(shared.type, type) do return {}, false
					shared = Field{f.name, type, f.is_var, nil}
					found = true
				}
				if !found do return {}, false
			}
			return shared, true
		}
	case .Variant:
		variant := t.info.variants[t.variant]
		for f in variant.fields {
			if f.name == name do return Field{f.name, subst(f.type, t.info.params, t.args), f.is_var, nil}, true
		}
		// `square[0]`: what a variant that holds values by position holds there, once it's known to be that variant.
		if at, is_number := strconv.parse_int(name, 10); is_number && at >= 0 && at < len(variant.payload) && name == fmt.tprintf("%d", at) {
			return Field{name, subst(variant.payload[at], t.info.params, t.args), false, nil}, true
		}
	case .Set:
		shared: Field
		for m, i in type_members(t) {
			f, found := find_field(m, name)
			if !found do return {}, false
			if i > 0 && !types_equal(shared.type, f.type) do return {}, false
			shared = f
		}
		return shared, len(type_members(t)) > 0
	}
	return {}, false
}

// An `opaque` record shows other packages the fields marked `pub`, and nothing else, a standard library's as any other's.
@(private = "file")
field_is_hidden :: proc(info: ^Named_Info, name: string) -> bool {
	if !info.is_opaque || info.kind != .Record || info.pkg == c.pkg || info.type_decl == nil do return false
	for f in info.type_decl.fields {
		if f.name == name do return !f.is_pub
	}
	return false
}

check_field_is_visible :: proc(t: ^Type, name: string, pos: Pos, end: int) {
	t := prune(t)
	if (t.kind == .Named || t.kind == .Variant) && (t.info.is_prelude || t.info.pkg != nil && (t.info.pkg.lib != nil || is_sql_pkg(t.info.pkg))) && names_internal(name) {
		error(pos, end, fmt.tprintf("`%s` has no field or method called `%s`", qualified_name(t.info), name), NOTHING_BY_THAT_NAME)
		return
	}
	#partial switch t.kind {
	case .Named, .Variant:
		if !field_is_hidden(t.info, name) do return
		// A method of the same name is how the type shows it, as `Ticket.code()` does in tests/err/packages.
		help := name in t.info.methods ? fmt.tprintf("Call `.%s()`, which `%s` has for it.", name, qualified_name(t.info)) : "An `opaque` type only shows the fields marked `pub`."
		error(pos, end, fmt.tprintf("the field `%s` of `%s` is private to `%s`", name, qualified_name(t.info), t.info.pkg.path), help)
	case .Set:
		for m in type_members(t) {
			if prune(m).kind != .Named && prune(m).kind != .Variant do continue
			if !field_is_hidden(prune(m).info, name) do continue
			check_field_is_visible(m, name, pos, end)
			return
		}
	}
}

field_names :: proc(t: ^Type) -> []string {
	t := prune(t)
	names := make([dynamic]string, context.temp_allocator)
	#partial switch t.kind {
	case .Prim, .Named:
		for f in t.info.fields {
			if t.kind != .Named || !field_is_hidden(t.info, f.name) do append(&names, f.name)
		}
		if t.kind == .Named && t.info.is_prelude && (t.info.name == "Bytes" || t.info.name == "MutBytes" || t.info.name == "Range") do append(&names, "length")
		// The name a type of one value gives what it holds, where that can be read.
		if is_one_value(t) && t.info.type_decl != nil && t.info.type_decl.held_name != "" && !held_hidden(t.info) do append(&names, t.info.type_decl.held_name)
		for m in t.info.methods do append(&names, m)
	case .Variant:
		for f in t.info.variants[t.variant].fields do append(&names, f.name)
		for m in t.info.methods do append(&names, m)
	}
	return names[:]
}

@(private = "file")
missing_field :: proc(e: ^Expr, t: ^Type, name: string, pos: Pos, end: int) {
	t := prune(t)
	if t.kind == .Poison do return
	if is_completing(name) {
		// After `self.` in the rule of a type of one value: the type's own members, then those of what it holds.
		field := e
		if call, is_call := e.v.(Call); is_call do field = call.callee
		if v, is_field := field.v.(Field_Expr); is_field {
			if info := rule_self(v.base); info != nil {
				complete_members(named_type(info, nil))
				complete_members(t, 2)
				return
			}
		}
		complete_members(t)
		return
	}
	if t.kind == .Param && t.is_self {
		not_through_interface(t, name, pos, end)
		return
	}
	help := ""
	// In the rule of a type of one value, `self.name` was asked of the type and then of what it holds, so the error says neither has it.
	nothing := fmt.tprintf("`%s` has no field or method called `%s`", type_name(t), name)
	base := e
	if call, is_call := e.v.(Call); is_call do base = call.callee
	if field, is_field := base.v.(Field_Expr); is_field {
		if info := rule_self(field.base); info != nil && !own_in_rule(field.base, name) {
			nothing = fmt.tprintf("`%s` has no field or method called `%s`, and neither does the `%s` it holds", info.name, name, type_name(t))
		}
	}
	if t.kind == .Named && t.info == option_info {
		help = "Use `?.`, `??` or `match`, or `let x = value else { ... }`."
		// `nested?.age` on an `Option<U?>`, where `?.` opened only the outer one.
		if field, is_field := base.v.(Field_Expr); is_field && field_optional(field) {
			text := written(field.base)
			help = fmt.tprintf("`%s` is an optional inside another, and `?.` opens only the outer one. `(%s ?? None)?.%s` opens both.", text, text, name)
		}
		error(pos, end, fmt.tprintf("`%s` might be empty, so `%s` can't be read directly", type_name(t), name), help)
		return
	}
	if t.kind == .Named && t.info == result_info {
		message := fmt.tprintf("this is a `Result`, which might be an error, so `%s` can't be read directly", name)
		// `try f().g()` is `try (f().g())`, as `try f().context("...")` needs, so chaining on what `try` gives takes brackets.
		base: ^Expr
		if field, is_field := e.v.(Field_Expr); is_field do base = field.base
		if call, is_call := e.v.(Call); is_call {
			if field, is_field := call.callee.v.(Field_Expr); is_field do base = field.base
		}
		if base != nil && try_operand.start == base.pos.offset && slice.contains(field_names(t.args[0]), name) {
			tried := new_expr_at(try_operand.at, base.end, Ident{})
			after := written(new_expr_at(Pos{offset = base.end}, e.end, Ident{}), fmt.tprintf(".%s", name))
			if text := written(tried, ""); text != "" {
				d := error(pos, end, message, fmt.tprintf("`try` goes on all of what follows it, so `.%s` is on the `Result`. Write `(%s)%s`.", name, text, after))
				fixed(d, try_operand.at.offset, base.end, fmt.tprintf("(%s)", text))
				return
			}
		}
		// What an optional has, asked of what was one before it could say why: `Bytes.fromHex`, for one.
		if name == "isSome" || name == "isNone" {
			error(pos, end, message, fmt.tprintf("Use `%s` on a `Result`, or `.ok()` to make it optional.", name == "isSome" ? ".isOk()" : ".isErr()"))
			return
		}
		// `binary.Reader`'s reads, for one, which had to be given an error before they could say why.
		if name == "orErr" {
			error(pos, end, message, "Use `try` to pass its error on, `.mapErr(e => ...)` to change it, or `.context(\"what\")` to add words in front.")
			return
		}
		error(pos, end, message, "Use `try` to get the value and pass any error on, or `match` to handle it.")
		return
	}
	if t.kind == .Var && t.literal != .None {
		// `1.second`, where the number hasn't settled on being an `int` yet.
		number := "1"
		if field, is_field := e.v.(Field_Expr); is_field do number = written(field.base, "1")
		if call, is_call := e.v.(Call); is_call {
			if field, is_field := call.callee.v.(Field_Expr); is_field do number = written(field.base, "1")
		}
		kind := t.literal == .Int ? t_int : t_float
		habit := number_unit_habit(name, number)
		if habit == "" do habit = only_through_interface(kind, name)
		error(pos, end, fmt.tprintf("`%s` has no field or method called `%s`", type_name(kind), name), habit)
		return
	}
	if t.kind == .Var {
		error(pos, end, fmt.tprintf("the type here isn't known yet, so `%s` can't be looked up", name), "Write the type where this value is declared.")
		return
	}
	if t.kind == .Prim || t.kind == .Named || t.kind == .Variant {
		if m, has_method := t.info.methods[name]; has_method && m.has_self {
			base := ".."
			if field, is_field := e.v.(Field_Expr); is_field do base = written(field.base, "value")
			last := len(m.params) > 0 ? prune(m.params[len(m.params) - 1].type) : nil
			switch {
			case len(m.params) == 0:
				help = fmt.tprintf("Write `%s.%s()`.", base, name)
			case last.kind == .Fn:
				help = fmt.tprintf("Write `%s.%s(...)`, where a closure can also go in a block after the parentheses: `.%s() {{ x => ... }}`.", base, name, name)
			case:
				help = fmt.tprintf("Write `%s.%s(...)`.", base, name)
			}
			d := error(pos, end, fmt.tprintf("`%s` is a method, so it has to be called: `.%s(...)`", name, name), help)
			if len(m.params) == 0 do fixed(d, end, end, "()")
			return
		}
	}
	if path_has_no_such(t, name, pos, end) do return
	if through := only_through_interface(t, name); through != "" {
		error(pos, end, nothing, through)
		return
	}
	if habit := regex_replace_habit(t, name, e); habit != "" {
		error(pos, end, nothing, habit)
		return
	}
	// `fn describe(system: string)`, then `system.hostname()`: a local hides the package of that name in the whole function.
	if field, is_field := base.v.(Field_Expr); is_field {
		if ident, is_ident := field.base.v.(Ident); is_ident && lookup(ident.name) != nil {
			if pkg := qualifier_in_scope(ident.name, field.base.pos, field.base.end, true); pkg != nil && (name in pkg.fns || name in pkg.consts || name in pkg.types) {
				error(pos, end, nothing, fmt.tprintf("This `%s` is a parameter or a local, which hides `import %s` in the whole function. Rename the local, or write `import %s as ...`.", ident.name, import_path(pkg), import_path(pkg)))
				return
			}
		}
	}
	// Only what's on a value: `Map.empty()` exists, but it's no answer to `xs.isEmpty()`.
	on_value := make([dynamic]string, context.temp_allocator)
	for other in field_names(t) {
		if t.kind == .Prim || t.kind == .Named || t.kind == .Variant {
			if m, is_method := t.info.methods[other]; is_method && !m.has_self do continue
		}
		append(&on_value, other)
	}
	// `id.valeu`: what a type of one value holds is on it too, by `value` where it gives no name.
	if is_one_value(t) && t.info.type_decl != nil && t.info.type_decl.held_name == "" && !held_hidden(t.info) do append(&on_value, "value")
	names := on_value[:]
	if name == "isEmpty" && slice.contains(names, "length") {
		error(pos, end, nothing, "Write `.length == 0`.")
		return
	}
	// What the standard library called it before: `text.removePrefix(p)`, `shape.write(value)`.
	if t.kind == .Prim || t.kind == .Named || t.kind == .Variant {
		if now := renamed_member(t.info, name); now != "" && slice.contains(names, now) {
			fixed(error(pos, end, nothing, fmt.tprintf("It's `.%s` now.", now)), pos.offset, end, now)
			return
		}
	}
	if other := same_meaning(name, names); other != "" {
		call, is_call := e.v.(Call)
		problem: ^Diagnostic
		m, is_method := t.info.methods[other]
		message := nothing
		switch {
		case !is_method:
			problem = error(pos, end, message, fmt.tprintf("Write `.%s`, a field.", other))
			fixed(problem, pos.offset, is_call && len(call.args) == 0 ? e.end : end, other)
		case other == "add" || other == "put":
			// They don't do what `push` and `set` would be expected to, so this only says so, with no fix.
			ret := prune(m.ret)
			changes_it := ret.kind != .Named || ret.info != t.info || t.info.is_mutable
			help = changes_it ? fmt.tprintf("Write `.%s(...)`.", other) : fmt.tprintf("Write `.%s(...)`, which returns a new `%s`, or use `Mut%s` for one that changes in place.", other, t.info.name, t.info.name)
			problem = error(pos, end, message, help)
		case:
			required := 0
			for p in m.params do if !p.has_default do required += 1
			problem = error(pos, end, message, fmt.tprintf(required == 0 ? "Write `.%s()`." : "Write `.%s(...)`.", other))
			if is_call && len(call.args) >= required && len(call.args) <= len(m.params) && call_trailing(call) == nil do fixed(problem, pos.offset, end, other)
		}
		return
	} else if close := closest_name(name, names); close != "" {
		help = fmt.tprintf("Did you mean `%s`?", close)
	} else if is_one_value(t) && !held_hidden(t.info) {
		help = fmt.tprintf("`%s` reads what it holds with `.%s`.", qualified_name(t.info), held_name(t.info.type_decl))
	} else if t.kind == .Prim || t.kind == .Named || t.kind == .Variant {
		help = what_is_there(doc_name(t.info), names)
	}
	if t.kind == .Named && t.info.kind == .Union {
		help = "Not every variant has it. Use `match` to find out which variant this is."
	}
	error(pos, end, nothing, help)
}

// `fs.delete(p)` or `grpc.Status.of(n)`, which the standard library had before: what it's called now, said and written over the old name.
@(private = "file")
report_renamed_static :: proc(info: ^Named_Info, name: string, pos: Pos, end: int) -> bool {
	now := renamed_member(info, name)
	if now == "" do return false
	_, there := info.methods[now]
	for variant in info.variants do if variant.name == now do there = true
	if !there do return false
	d := error(pos, end, fmt.tprintf("`%s` has no variant or function called `%s`", info.name, name), fmt.tprintf("It's `%s.%s` now.", qualified_name(info), now))
	fixed(d, pos.offset, end, now)
	return true
}

// What to say about `Map.of`, `Channel.new` or `Foo.bar`, which don't exist.
@(private = "file")
no_static_help :: proc(info: ^Named_Info, name: string) -> string {
	names := make([dynamic]string, context.temp_allocator)
	statics := make([dynamic]string, context.temp_allocator)
	for n, m in info.methods {
		append(&names, n)
		if !m.has_self && (m.decl.is_pub || m.pkg == c.pkg || m.pkg == c.prelude) do append(&statics, n)
	}
	for variant in info.variants {
		append(&names, variant.name)
		append(&statics, variant.name)
	}
	if info == list_info && (name == "of" || name == "new") do return "Write the items in brackets: `[1, 2]`, or `List.empty()` for none."
	// `Instant.now()`, as most languages have it: the clock is one thing, `time.Now`, so a test can tell where a program reads it.
	if name == "now" && info.pkg != nil && info.pkg.lib != nil && info.pkg.lib.name == "time" {
		for way in ([][2]string{{"Instant", "instant"}, {"ZonedDateTime", "zoned"}, {"PlainDateTime", "plainDateTime"}, {"PlainDate", "plainDate"}, {"PlainTime", "plainTime"}}) {
			if way[0] == info.name do return fmt.tprintf("The clock is `time.Now`: write `time.Now.%s()`.", way[1])
		}
	}
	if name == "of" && (info.kind == .Record || info.kind == .Distinct) && !info.is_prelude {
		ruled := rule_of(info) != nil ? ", which is a `Result` when its rule can't be asked in the build" : ""
		if info.kind == .Record do return fmt.tprintf("A record's fields go in braces: `%s {{ ... }}`%s.", info.name, ruled)
		return fmt.tprintf("Write `%s(...)`%s.", info.name, ruled)
	}
	if (name == "parse" || name == "from" || name == "of") && (info.name == "int" || info.name == "float") do return fmt.tprintf("Write `text.%s()`, which gives a `%s?`.", info.name == "int" ? "toInt" : "toFloat", info.name)
	if other := same_meaning(name, statics[:]); other != "" do return fmt.tprintf("Write `%s.%s(...)`.", info.name, other)
	// `Error.message` for a function that reads what each holds: that's read from a value, as `e.message`.
	if info.kind == .Distinct && info.type_decl != nil && is_held_name(info.type_decl, name) && !held_hidden(info) do return fmt.tprintf("`%s.%s` isn't a function, as `.%s` reads what one holds: write `x => x.%s` for a function that reads it.", info.name, name, name, name)
	if close := closest_name(name, names[:]); close != "" do return fmt.tprintf("Did you mean `%s`?", close)
	return what_is_there(info.name, statics[:])
}

// `List<int>.empty()`, which parsing read as `List.empty()`. What a type is given is worked out where it's used, or written after a
// function's own name.
@(private = "file")
args_before_dot :: proc(v: Field_Expr, is_call := false) -> bool {
	text := checked_text()
	from, to := v.base.end, v.name_pos.offset
	if to > len(text) do return false
	for from < to && text[from] == ' ' do from += 1
	if from >= to || text[from] != '<' do return false
	for to > from && text[to - 1] != '>' do to -= 1
	name := text[v.base.pos.offset:v.base.end]
	help := fmt.tprintf("Write `%s.%s`. Its type arguments are inferred from where it's used.", name, v.name)
	if is_call do help = fmt.tprintf("Write them after the function's name, as in `%s.%s%s(...)`, or leave them out where what it's used with says them.", name, v.name, text[from:to])
	at := v.base.pos
	at.col += i32(from - at.offset)
	at.offset = from
	error(at, to, "a type's arguments can't be written in front of a `.`", help)
	return true
}

// Makes what's still unknown in a type poison, once it's been said to be wrong, so nothing says so again.
poison_unknowns :: proc(t: ^Type) {
	t := prune(t)
	if t.kind == .Var && t.literal == .None do bind_var(t, t_poison)
	if t.kind == .Named || t.kind == .Variant do for a in t.args do poison_unknowns(a)
}

chain_is_optional :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Field_Expr:
		return field_optional(v) || chain_is_optional(v.base)
	case Call:
		return chain_is_optional(v.callee)
	}
	return false
}

// `fs.Kind` as an expression: a type under a prelude namespace, unless something in the program is called `fs`. See `namespaced_type`.
namespaced_by :: proc(e: ^Expr) -> ^Named_Info {
	v, is_field := e.v.(Field_Expr)
	if !is_field do return nil
	ident, is_ident := v.base.v.(Ident)
	if !is_ident || lookup(ident.name) != nil do return nil
	return namespaced_type(ident.name, v.name, v.base.pos)
}

@(private = "file")
type_named_by :: proc(e: ^Expr) -> (^Named_Info, bool) {
	#partial switch v in e.v {
	case Ident:
		if lookup(v.name) != nil do return nil, false
		if info, ok := type_in_scope(v.name, e.pos, e.end); ok do return info, true
		if t, ok := c.prims[v.name]; ok do return t.info, true
	case Field_Expr:
		// `time.Weekday`
		if pkg := package_named_by(v.base, true); pkg != nil {
			if info, ok := pkg.types[v.name]; ok && info.is_pub do return info, true
		}
		if info := namespaced_by(e); info != nil do return info, true
	}
	return nil, false
}

// `Db.sql { unique users (email) }`: a string, once its receiver is the type of the database lowering named it on. Lowering went by the
// receiver's words, so this is where `let Db = 5` before it, or a `Db` that isn't the database's, is found out.
@(private = "file")
check_constraint_name :: proc(n: ^Sql_Name) -> ^Type {
	r := n.receiver
	written := ""
	#partial switch v in r.v {
	case Ident:
		written = v.name
	case Field_Expr:
		if base, ok := v.base.v.(Ident); ok do written = fmt.tprintf("%s.%s", base.name, v.name)
	}
	// The databases this file can name a constraint of, as it would write each.
	names := make([dynamic]string, context.temp_allocator)
	for name in c.pkg.sql_catalogs do append(&names, fmt.tprintf("`%s.sql {{ ... }}`", name))
	slice.sort(names[:])
	part := 0
	if c.pkg.file != nil do for each, i in c.pkg.file.parts do if each.start <= n.pos.offset do part = i
	if part < len(c.pkg.imports) {
		for q in c.pkg.imports[part].qualified do for name in q.pkg.sql_public do append(&names, fmt.tprintf("`%s.%s.sql {{ ... }}`", q.name, name))
	}
	FORM :: "A constraint is named on the type of the database whose `schema` makes it, as `Db.sql { unique users (email) }`."
	form := len(names) > 0 ? fmt.tprintf("A constraint is named on the type of the database whose `schema` makes it: here, %s.", strings.join(names[:], " or ")) : FORM
	info, is_type := type_named_by(r)
	if !is_type {
		if id, is_ident := r.v.(Ident); is_ident && lookup(id.name) != nil {
			if _, shadowed := type_in_scope(id.name, r.pos, r.end, true); shadowed {
				error(r.pos, r.end, fmt.tprintf("`%s` here is a value, not a database's type, so it has no constraints to name", id.name), fmt.tprintf("Give the value another name, so `%s` is the type again.", id.name))
			} else {
				error(r.pos, r.end, fmt.tprintf("`%s` is a value, not a database's type, so it has no constraints to name", id.name), form)
			}
		} else {
			help := form
			if id, is_ident := r.v.(Ident); is_ident do if hint := import_hint(id.name, r.pos.offset, true); hint != "" do help = hint
			error(r.pos, r.end, written != "" ? fmt.tprintf("`%s` isn't a type here, so it has no constraints to name", written) : "what's before `.sql` here isn't a database's type", help)
		}
		return t_poison
	}
	info = through_alias(info)
	is_db := info.name == "Db" && is_sql_pkg(info.pkg)
	if !n.resolved {
		switch {
		case is_db || info.database != nil && info.pkg == c.pkg:
			error(r.pos, r.end, fmt.tprintf("`%s` has no `schema` in this package, so it has no constraints to name here", written), "Name it in the package whose `schema` makes it. Another package's is named on the type of its `pub schema`, as `shop.Orders.sql { ... }`.")
		case info.database != nil && !slice.contains(info.pkg.sql_public[:], info.name):
			error(r.pos, r.end, fmt.tprintf("`%s`'s `schema` isn't `pub`, so its constraints can't be named outside its package", written), fmt.tprintf("Make it `pub schema %s` in its package, or name the constraint there.", info.name))
		case info.database != nil:
			// As this file's import names the package, which can be another name than its own.
			as_named := info.pkg.name
			if part < len(c.pkg.imports) do for q in c.pkg.imports[part].qualified do if q.pkg == info.pkg do as_named = q.name
			error(r.pos, r.end, fmt.tprintf("`%s` is another package's database, named here as no import of its package does", written), fmt.tprintf("Write it as the import names it: `%s.%s.sql {{ ... }}`, or list `%s` in the import.", as_named, info.name, info.name))
		case:
			error(r.pos, r.end, fmt.tprintf("`%s` isn't a database, so it has no constraints to name", written), form)
		}
		return t_poison
	}
	if n.failed do return t_poison
	same := n.from == nil && n.database == "Db" ? is_db : info.name == n.database && info.pkg == (n.from != nil ? n.from : c.pkg)
	if !same {
		meant := n.from != nil ? fmt.tprintf("`%s.%s`", n.from.name, n.database) : fmt.tprintf("`%s`", n.database)
		error(r.pos, r.end, fmt.tprintf("`%s` here is `%s`, not the database %s, whose constraint this was checked against", written, qualified_name(info), meant), "Write the database's type as this file names it.")
		return t_poison
	}
	return t_string
}

// `time.now`: what a package shows, as a value.
@(private = "file")
check_package_member :: proc(e: ^Expr, v: Field_Expr, pkg: ^Package) -> ^Type {
	if hidden_member(pkg, v.name, v.name_pos, v.name_end) {
		report_no_member(pkg, v.name, v.name_pos, v.name_end)
		return t_poison
	}
	if b, ok := pkg.consts[v.name]; ok && b.is_pub {
		e.res = Res_Const{b}
		if b.is_test do note_test_use()
		return const_type(b, e)
	}
	if f, ok := pkg.fns[v.name]; ok && f.decl.is_pub do return fn_value(f, e)
	if info, ok := pkg.types[v.name]; ok && info.is_pub {
		error(v.name_pos, v.name_end, fmt.tprintf("`%s.%s` is a type, not a value", pkg.name, v.name), fmt.tprintf("A value of it looks like `%s.%s {{ ... }}` or `%s.%s.something`.", pkg.name, v.name, pkg.name, v.name))
		return t_poison
	}
	report_no_member(pkg, v.name, v.name_pos, v.name_end)
	return t_poison
}

// Whether `pkg.name` is something internal of a standard library, which the program's own code can't name: see `names_internal`.
hidden_member :: proc(pkg: ^Package, name: string, pos: Pos, end: int) -> bool {
	return pkg.project == nil && names_internal(name)
}

// Checks that what's being checked may use this method or static function of `on` from another package, or this function.
@(private = "file")
check_fn_is_visible :: proc(f: ^Fn_Info, pos: Pos, end: int, on: ^Named_Info = nil) {
	if names_internal(f.name) && !users_own_fn(f) {
		owner := f.owner != nil ? qualified_name(f.owner) : ""
		error(pos, end, owner != "" ? fmt.tprintf("`%s` has no field or method called `%s`", owner, f.name) : fmt.tprintf("there's nothing called `%s` here", f.name), NOTHING_BY_THAT_NAME)
		return
	}
	if may_call(f, on) do return
	label := f.owner != nil ? fmt.tprintf("%s.%s", f.owner.name, f.name) : f.name
	help := "Only what's declared with `pub` can be used outside its package."
	// What it gives is what `${value}` shows, from any package.
	if f.name == "toString" && f.has_self && len(f.params) == 0 do help = strings.concatenate({help, " `\"${value}\"` shows it with its own `toString`, from any package."}, context.temp_allocator)
	error(pos, end, fmt.tprintf("`%s` is private to `%s`", label, f.pkg.path), help)
}

// Whether the code being checked may call this method or static function of `on`, or this function: what's `pub`, its own package's, the
// prelude's, an interface's, and what it reaches through an interface it asked `on` to be (`reached_through`). A `has` arm asks it too.
may_call :: proc(f: ^Fn_Info, on: ^Named_Info = nil) -> bool {
	if f.decl == nil || f.decl.is_pub || f.pkg == c.pkg || f.pkg == c.prelude do return true
	if is_sql_pkg(f.pkg) && package_has_sql() do return true // what generated code calls
	// Through an interface, a bound's or a value's: a public type's method that fulfils a public interface is `pub` (`check_fulfilling_is_pub`).
	if f.owner != nil && f.owner.kind == .Interface do return true
	return on != nil && reached_through(f, on)
}

// Whether an instance of a template reaches `f`, a method of `on`, through an interface it asked for `on` as: the bound of the `T` it's made
// for, or a `match type` arm it's inside, as `Marshal<string> => value.marshal()` is. That's calling the interface's method, as a value of the
// interface would, which reaches a private type's: it got to the template from its package. A `has` arm asks for no interface, so it reaches
// only what's `pub`.
@(private = "file")
reached_through :: proc(f: ^Fn_Info, on: ^Named_Info) -> bool {
	if f.owner != on || on.methods[f.name] != f do return false
	asks :: proc(iface, t: ^Type, on: ^Named_Info, name: string) -> bool {
		t := prune(t)
		return (t.kind == .Named || t.kind == .Variant) && t.info == on && slice.contains(fulfilling_names(iface), name)
	}
	for took in c.asked_as do if asks(took.iface, took.type, on, f.name) do return true
	if c.in_fn == nil || c.in_fn.specialization == nil do return false
	for p in c.in_fn.tparams do for b in type_constraints(p) do if asks(b, p, on, f.name) do return true
	for p in c.in_fn.owner_params do for b in type_constraints(p) do if asks(b, p, on, f.name) do return true
	return false
}

// Only its package may read what an opaque type of one value holds, as only its package may read an opaque record's fields, unless it's marked `pub`:
// see `held_hidden`. That's the one rule, whatever it holds, a primitive too. `Bytes` and `MutBytes` are refused by it as any other is; their
// branches below only choose what's said, as what they hold might not be text, or changes in place.
@(private = "file")
check_may_read :: proc(info: ^Named_Info, pos: Pos, end: int) {
	if !held_hidden(info) || c.in_prelude do return
	if info == bytes_info {
		error(pos, end, "`Bytes` might not be text, so they can't just become a `string`", "Use `.toText()`, which says whether they are, or `.toTextLossy()`, which replaces what isn't.")
		return
	}
	// What a `MutBytes` holds changes in place, which a `string` mustn't.
	if info.is_prelude && info.name == "MutBytes" {
		error(pos, end, "`MutBytes` is opaque, so what it holds is only the prelude's to see", "`.freeze()` gives `Bytes` of it, and `.toText()` of those is text.")
		return
	}
	if info.is_prelude {
		error(pos, end, fmt.tprintf("`%s` is opaque, so what it holds is only the prelude's to see", info.name), held_help(info, fmt.tprintf("`sloppy doc %s` shows what there is for it.", info.name)))
		return
	}
	error(pos, end, fmt.tprintf("`%s` is opaque, so only `%s` can see what it holds", qualified_name(info), info.pkg.path), held_help(info, "Look for something in that package that gives you what you need from it."))
}

// Whether what a type of one value holds is hidden here: it's `opaque`, another package's, and doesn't mark what it holds `pub`.
held_hidden :: proc(info: ^Named_Info) -> bool {
	return info.is_opaque && info.pkg != c.pkg && !(info.type_decl != nil && info.type_decl.held_pub)
}

// What an `opaque` type that hides what it holds offers instead: its methods that give what it holds, as an opaque record's private field is
// shown by a method of the same name, or else `otherwise`. One whose body is `return self.value` gives it, and when there's one, only those are
// named. Failing that, one of no arguments that returns the type of what it holds might, though not for a primitive: a `Duration`'s
// `.nanosOfSecond()` is an `int` too, and isn't what it holds. One named with a `$`, as a `Uuid`'s `$toColumn`, is the compiler's to call.
@(private = "file")
held_help :: proc(info: ^Named_Info, otherwise: string) -> string {
	gives := make([dynamic]string, context.temp_allocator)
	typed := make([dynamic]string, context.temp_allocator)
	for name, m in info.methods {
		if !m.has_self || len(m.params) > 0 || m.ret == nil || m.decl == nil || !(m.decl.is_pub || info.is_prelude) || names_internal(name) || strings.has_prefix(name, "$") do continue
		if info.base == nil || !types_equal(m.ret, info.base) do continue
		append(returns_held(m.decl, info.type_decl) ? &gives : &typed, fmt.tprintf("`.%s()`", name))
	}
	names := gives
	if len(names) == 0 && info.base != nil && prune(info.base).kind != .Prim do names = typed
	if len(names) == 0 do return otherwise
	slice.sort(names[:])
	listed := len(names) == 1 ? names[0] : fmt.tprintf("%s or %s", strings.join(names[:len(names) - 1], ", ", context.temp_allocator), names[len(names) - 1])
	return fmt.tprintf("Call %s, which `%s` has for it.", listed, qualified_name(info))
}

// Whether a method's whole body is `return self.value`, or `self.` what it holds by its name: it gives what its type holds, as it is.
@(private = "file")
returns_held :: proc(f: ^Fn_Decl, d: ^Type_Decl) -> bool {
	if f.body == nil || len(f.body.stmts) != 1 || d == nil do return false
	ret, is_return := f.body.stmts[0].v.(Return_Stmt)
	if !is_return || ret.value == nil || ret.is_skip || ret.is_provide do return false
	read, is_field := ret.value.v.(Field_Expr)
	if !is_field || !is_held_name(d, read.name) || read.base == nil do return false
	self, is_name := read.base.v.(Ident)
	return is_name && self.name == "self"
}

// Only an `opaque` type's own package can make one, so whatever it promises about them stays true.
check_may_create :: proc(info: ^Named_Info, pos: Pos, end: int) {
	if info.literal_checker != nil {
		error(pos, end, fmt.tprintf("only a checked literal can make `%s`", qualified_name(info)))
		return
	}
	// A `MutBytes` has room after what it holds, which only the prelude's C makes.
	if info.is_opaque && info.is_prelude && info.name == "MutBytes" && !c.in_prelude {
		error(pos, end, "`MutBytes` is opaque, so only the prelude can make one", "Write `MutBytes.empty()`, or `.toMut()` of some `Bytes`.")
		return
	}
	if !info.is_opaque || info.is_prelude || info.pkg == c.pkg do return
	error(pos, end, fmt.tprintf("`%s` is opaque, so only `%s` can make one", qualified_name(info), info.pkg.path), makers_help(info, "Look for something in that package that gives you one."))
}

// What another package gives to make one of its `opaque` types, said as help: its public functions and methods without `self` that return one,
// as `format.problemAt(...)` for a `format.ProblemIn`, in the order they're declared. `otherwise` if there are none.
@(private = "file")
makers_help :: proc(info: ^Named_Info, otherwise: string) -> string {
	if info.pkg == nil do return otherwise
	makers := make([dynamic]^Fn_Info, context.temp_allocator)
	gives :: proc(f: ^Fn_Info, info: ^Named_Info) -> bool {
		if f == nil || f.decl == nil || !f.decl.is_pub || f.has_self || f.ret == nil do return false
		ret := prune(f.ret)
		return (ret.kind == .Named || ret.kind == .Variant) && ret.info == info
	}
	for _, f in info.pkg.fns do if gives(f, info) do append(&makers, f)
	for _, f in info.methods do if gives(f, info) do append(&makers, f)
	if len(makers) == 0 do return otherwise
	slice.sort_by(makers[:], proc(a, b: ^Fn_Info) -> bool {return a.decl.pos.offset < b.decl.pos.offset})
	type_name := qualified_name(info)
	qualifier := strings.trim_suffix(type_name, info.name)
	names := make([dynamic]string, context.temp_allocator)
	for f in makers[:min(len(makers), 3)] do append(&names, fmt.tprintf("`%s%s(...)`", f.owner != nil ? fmt.tprintf("%s.", type_name) : qualifier, f.name))
	listed := len(names) == 1 ? names[0] : fmt.tprintf("%s or %s", strings.join(names[:len(names) - 1], ", ", context.temp_allocator), names[len(names) - 1])
	return fmt.tprintf("Make one with %s. `sloppy doc %s` shows what else there is for it.", listed, doc_name(info))
}

check_field :: proc(e: ^Expr, v: Field_Expr, expected: ^Type) -> ^Type {
	if field_row(v) != nil do return check_row_column(e, v, expected)
	if b := comptime_binding_of(v.base); b != nil do return comptime_field(e, v, b)
	if written, over := comptime_header(v.base); written != nil && v.name == "length" do return comptime_length(e, written, over, expected)
	if pkg := package_named_by(v.base); pkg != nil do return check_package_member(e, v, pkg)
	// `Order.Cancelled`, a variant with nothing in it.
	if info, is_type := type_named_by(v.base); is_type {
		info := through_alias(info)
		_ = args_before_dot(v)
		for variant, i in info.variants {
			if variant.name != v.name do continue
			check_may_create(info, v.name_pos, v.name_end)
			if len(variant.payload) > 0 {
				error(v.name_pos, v.name_end, fmt.tprintf("`%s.%s` needs a value: `%s.%s(...)`", info.name, v.name, info.name, v.name))
				return t_poison
			}
			if len(variant.fields) > 0 {
				error(v.name_pos, v.name_end, fmt.tprintf("`%s.%s` needs its fields: `%s.%s {{ ... }}`", info.name, v.name, info.name, v.name))
				return t_poison
			}
			args := fresh_vars(len(info.params))
			e.res = new_res(Res_Unit_Data{info, i, args})
			if len(args) > 0 do return named_type(info, args)
			return variant_type(info, args, i)
		}
		if m, ok := info.methods[v.name]; ok && !m.has_self {
			check_fn_is_visible(m, v.name_pos, v.name_end, info)
			return fn_value(m, e)
		}
		if b, ok := info.consts[v.name]; ok {
			if !b.is_pub && b.pkg != c.pkg && b.pkg != c.prelude {
				error(v.name_pos, v.name_end, fmt.tprintf("`%s.%s` is private to `%s`", info.name, v.name, b.pkg.path), "Only what's declared with `pub` can be used outside its package.")
			}
			e.res = Res_Const{b}
			if b.is_test do note_test_use()
			return const_type(b, e)
		}
		if is_completing(v.name) {
			complete_statics(info)
			return t_poison
		}
		if !report_renamed_static(info, v.name, v.name_pos, v.name_end) do error(v.name_pos, v.name_end, fmt.tprintf("`%s` has no variant or function called `%s`", info.name, v.name), no_static_help(info, v.name))
		return t_poison
	}

	saved_held := c.held_read
	if own_in_rule(v.base, v.name) do c.held_read = v.base
	base := prune(check_expr(v.base, nil))
	c.held_read = saved_held
	if base.kind == .Poison do return t_poison
	unwrapped := base
	optional := field_optional(v)
	if base.kind == .Named && base.info == option_info && (field_optional(v) || chain_is_optional(v.base)) {
		unwrapped = prune(base.args[0])
		optional = true
	} else if field_optional(v) {
		error(v.name_pos, v.name_end, fmt.tprintf("`?.` is for optional values, but `%s` is never empty", type_name(base)), base.kind == .Named && base.info == result_info ? "Write `.ok()?.` here, as `.ok()` makes a `Result` optional." : "Use `.` here.")
	}
	f, found := find_field(unwrapped, v.name)
	if !found {
		// `status.code`, what a union's variants each have, is its `$value_code()`.
		if (unwrapped.kind == .Named || unwrapped.kind == .Variant) && unwrapped.info.type_decl != nil {
			for value in unwrapped.info.type_decl.values {
				if value.name != v.name do continue
				// Not made when what the variants have is wrong, which is said where it's written.
				if fmt.tprintf("$value_%s", v.name) not_in unwrapped.info.methods do return t_poison
				append(&c.rewrites, Rewrite{e, e^})
				read := v
				read.name = fmt.tprintf("$value_%s", v.name)
				callee := new_clone(e^)
				callee.v, callee.res = read, nil
				e.v, e.res = Call{callee = callee}, nil
				return check_expr(e, expected)
			}
		}
		if v.name == "value" && named_what_it_holds(v, unwrapped) do return t_poison
		missing_field(e, unwrapped, v.name, v.name_pos, v.name_end)
		return t_poison
	}
	check_field_is_visible(unwrapped, v.name, v.name_pos, v.name_end)
	if reads_held(unwrapped, v.name) do check_may_read(unwrapped.info, v.name_pos, v.name_end)
	for reading in c.into_reading do if into_source_is(v.base, reading.source) && !slice.contains(reading.read[:], v.name) do append(&reading.read, v.name)
	if optional {
		inner := prune(f.type)
		if inner.kind == .Named && inner.info == option_info do return inner
		return option_of(f.type)
	}
	return f.type
}

// How many values a tuple or a variant holds by position, which `x[0]` reads. 0 for anything else.
positions :: proc(t: ^Type) -> int {
	t := prune(t)
	if t.kind == .Named && t.info.kind == .Record && t.info.is_tuple do return len(t.info.fields)
	if t.kind == .Variant do return len(t.info.variants[t.variant].payload)
	return 0
}

// `age.value` of a `type Age(years: int)`, which reads what it holds only as `years`, in its rule too.
@(private = "file")
named_what_it_holds :: proc(v: Field_Expr, t: ^Type) -> bool {
	info := rule_self(v.base)
	if info == nil && is_one_value(t) do info = t.info
	if info == nil || info.type_decl == nil || info.type_decl.held_name == "" do return false
	name := info.type_decl.held_name
	d := error(v.name_pos, v.name_end, fmt.tprintf("`%s` calls what it holds `%s`, and that's what reads it", qualified_name(info), name), fmt.tprintf("Write `%s.%s`.", written(v.base), name))
	fixed(d, v.name_pos.offset, v.name_end, name)
	return true
}

// `pair[0]`: a tuple's part, or what a variant holds there once a value is known to be that variant. Each part has its own type, so the
// index has to be a number literal. It's then the underlying field, so it costs the same as reading a field, and `pair?.[0]` reads one of
// a tuple that might be empty, as `?.` does a field.
@(private = "file")
check_position :: proc(e: ^Expr, v: Index_Expr, base: ^Type) -> ^Type {
	unwrapped := base
	if base.kind == .Named && base.info == option_info && (v.optional || chain_is_optional(v.base)) {
		unwrapped = prune(base.args[0])
	} else if v.optional {
		d := error(e.pos, e.end, fmt.tprintf("`?.[` is for what might be empty, but `%s` is never empty", type_name(base)), "Write `[` here.")
		open := v.index.pos.offset - 3
		if open >= 0 && v.index.pos.offset <= len(checked_text()) && checked_text()[open:v.index.pos.offset] == "?.[" do fixed(d, open, v.index.pos.offset, "[")
	}
	count := positions(unwrapped)
	check_expr(v.index, t_int)
	if count == 0 {
		if unwrapped.kind != .Poison do error(e.pos, e.end, fmt.tprintf("`?.[` reads a part of a tuple, and this is `%s`", type_name(base)), "Handle what might be empty first, with `??`, `if let` or `match`.")
		return t_poison
	}
	digits := ""
	if lit, is_lit := v.index.v.(Int_Lit); is_lit do digits = lit.text
	at, is_number := strconv.parse_int(digits, 10)
	if !is_number || digits != fmt.tprintf("%d", at) {
		what := unwrapped.kind == .Variant ? "what this variant holds" : fmt.tprintf("the parts of `%s`", type_name(unwrapped))
		error(v.index.pos, v.index.end, fmt.tprintf("each of %s has a type of its own, so which one is read has to be a number written here", what), "Take it apart instead, as in `let (a, b) = pair`.")
		return t_poison
	}
	if at >= count {
		error(v.index.pos, v.index.end, fmt.tprintf("`%s` holds %d, so there's no `[%d]`", type_name(unwrapped), count, at), count == 1 ? "Write `[0]`, the only one there is." : fmt.tprintf("They're `[0]` to `[%d]`.", count - 1))
		return t_poison
	}
	append(&c.rewrites, Rewrite{e, e^})
	read := Field_Expr{base = v.base, name = fmt.aprintf("%d", at), name_pos = v.index.pos, name_end = v.index.end}
	if v.optional do field_extra_mut(&read).optional = true
	e.v = read
	f, _ := find_field(unwrapped, read.name)
	if unwrapped != base {
		inner := prune(f.type)
		if inner.kind == .Named && inner.info == option_info do return inner
		return option_of(f.type)
	}
	return f.type
}

// One column of `values ${rows}`, taken from each row: a tuple's value at its position, or a record's field named for the column, as a
// row's fields are, with every field going somewhere. For a single column, the list can be the values themselves, which is all `in (${list})`
// is. Errors about the rows as a whole are reported once, on the first column.
@(private = "file")
check_row_column :: proc(e: ^Expr, v: Field_Expr, expected: ^Type) -> ^Type {
	row := field_row(v)
	base := prune(check_expr(v.base, nil))
	// If it isn't a list, what it holds isn't known, and that's been reported.
	if base.kind == .Poison || base.kind == .Var && base.literal == .None do return t_poison
	width := max(len(row.columns), 1)
	column := len(row.columns) > 0 ? row.columns[row.index] : ""
	first := row.index == 0
	is_tuple := base.kind == .Named && base.info.kind == .Record && base.info.is_tuple
	is_record := base.kind == .Named && base.info.kind == .Record && !base.info.is_tuple
	listed := make([dynamic]string, context.temp_allocator)
	for each in row.columns do append(&listed, fmt.tprintf("`%s`", each))
	columns := strings.join(listed[:], ", ", context.temp_allocator)

	read := v
	if read.extra != nil {
		copied := new(Field_Extra)
		copied^ = read.extra^
		read.extra = copied
		read.extra.row = nil
	}
	from := ""
	switch {
	case width == 1 && (column == "" || !is_record || expected == nil || assignable(base, expected)):
		append(&c.rewrites, Rewrite{e, e^})
		e^ = v.base^
		if expected != nil && !fits_column(base, expected, e, column != "" ? fmt.tprintf("the column `%s`, from each value in the list", column) : "each value in the list") do return t_poison
		return expected != nil ? expected : base
	case is_tuple:
		if len(base.info.fields) != width {
			if first do error(e.pos, e.end, fmt.tprintf("each row here is a tuple of %d, for %d columns: %s", len(base.info.fields), width, columns), "Give each row a value for each column, in order.")
			return t_poison
		}
		read.name = fmt.aprintf("%d", row.index)
		from = fmt.tprintf("each row's `[%d]`", row.index)
	case is_record:
		read.name = camel_case(column)
		from = fmt.tprintf("each row's `.%s`", read.name)
		if first {
			for f in base.info.fields {
				found := false
				for each in row.columns do found = found || camel_case(each) == f.name
				if !found do error(e.pos, e.end, fmt.tprintf("`%s.%s` has no column here, so it would be left out", type_name(base), f.name), fmt.tprintf("Name its column too, or give the rows as tuples of only what goes in: `.map(row => (...))`, with a value for each of %s.", columns))
			}
		}
		if _, found := find_field(base, read.name); !found {
			help := len(base.info.fields) > 0 ? "A column's field is its name in camelCase, so `trial_ends` is `trialEnds`." : ""
			error(e.pos, e.end, fmt.tprintf("`%s` has no field `%s`, for the column `%s`", type_name(base), read.name, column), help)
			return t_poison
		}
		check_field_is_visible(base, read.name, e.pos, e.end)
	case:
		if first do error(e.pos, e.end, fmt.tprintf("a list of rows for %d columns holds tuples, or records with a field for each column, but each one here is `%s`", width, type_name(base)), fmt.tprintf("Write `.map(row => (...))`, with a value for each of %s, in order.", columns))
		return t_poison
	}
	append(&c.rewrites, Rewrite{e, e^})
	e.v = read
	t := check_field(e, read, nil)
	if prune(t).kind == .Poison || expected == nil do return t
	// Said here, as a `string` for a column that can be NULL is wrapped where it is, and what's wrapped has to know what it was.
	e.type = t
	if !fits_column(t, expected, e, fmt.tprintf("the column `%s`, from %s", column, from)) do return t_poison
	return expected
}

// A number or a `bool` given where a SQLite query takes text, which is where a parameter goes when nothing in the query says its type. A text
// column's own would be the same, so the help says what to do when it isn't one.
@(private = "file")
untyped_on_sqlite :: proc(given, want: ^Type) -> bool {
	g := prune(given)
	if prune(want) != t_string || c.sql_engines["sqlite"] == nil do return false
	if g.kind == .Var do return g.literal == .Int || g.literal == .Float
	return g.kind == .Prim && (is_int_prim(g.prim) || is_float_prim(g.prim) || g == t_bool)
}

// Whether `t` fits what a column takes, as `coerce` checks, but with only its message: `coerce`'s help is for a value written here, which this isn't.
@(private = "file")
fits_column :: proc(t, want: ^Type, at: ^Expr, what: string) -> bool {
	if lift(at, t, want) || assignable(t, want) do return true
	// `in (${ids})` of a list of optionals: the NULL in `x in (1, NULL)` is never matched.
	help := ""
	if g := prune(t); what == "each value in the list" && g.kind == .Named && g.info == option_info && types_equal(g.args[0], want) {
		help = "Leave them out with `.filterMap(x => x)`. A `None` here would match nothing, as `x in (1, NULL)` never matches the NULL."
	} else if untyped_on_sqlite(t, want) {
		help = "If this column holds numbers, say so where it's used, with `cast(... as integer)`. SQLite binds a parameter as text when the query doesn't say its type."
	}
	error(at.pos, at.end, fmt.tprintf("%s: expected `%s`, but this is `%s`", what, type_name(prune(want)), type_name(prune(t))), help)
	return false
}

@(private = "file")
check_dot_name :: proc(e: ^Expr, v: Dot_Name, expected: ^Type, call: ^Call) -> ^Type {
	x := prune(expected) if expected != nil else nil
	if (x == nil || x.kind == .Var) && v.known != nil do x = prune(v.known)
	if x != nil && x.kind == .Poison do return t_poison
	if x == nil || x.kind == .Var {
		help := variant_hint(v.name)
		d := error(e.pos, e.end, fmt.tprintf("`.%s` needs a known type here", v.name), help != "" ? help : "Write the type too, as in `Order.Draft`.")
		if owner := variant_owner(v.name); owner != "" do fixed(d, e.pos.offset, e.pos.offset, owner)
		return t_poison
	}
	if x.kind != .Named && x.kind != .Variant {
		error(e.pos, e.end, fmt.tprintf("`.%s` needs a union here, but `%s` is expected", v.name, type_name(x)))
		return t_poison
	}
	for variant, i in x.info.variants {
		if variant.name != v.name do continue
		if len(variant.payload) > 0 || len(variant.fields) > 0 {
			error(e.pos, e.end, fmt.tprintf("`.%s` needs a value", v.name))
		}
		check_may_create(x.info, e.pos, e.end)
		e.res = new_res(Res_Unit_Data{x.info, i, x.args})
		return variant_or_named(x.info, x.args, i)
	}
	report_no_variant(e.pos, e.end, x.info, v.name)
	return t_poison
}

@(private = "file")
report_no_variant :: proc(pos: Pos, end: int, info: ^Named_Info, name: string) {
	if is_completing(name) {
		complete_variants(info)
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	for variant in info.variants do append(&names, variant.name)
	if now := renamed_member(info, name); now != "" && slice.contains(names[:], now) {
		fixed(error(pos, end, fmt.tprintf("`%s` has no variant called `%s`", info.name, name), fmt.tprintf("It's `.%s` now.", now)), end - len(name), end, now)
		return
	}
	help := ""
	if close := closest_name(name, names[:]); close != "" {
		help = fmt.tprintf("Did you mean `%s`?", close)
	} else {
		help = what_is_there(info.name, names[:])
	}
	error(pos, end, fmt.tprintf("`%s` has no variant called `%s`", info.name, name), help)
}

@(private = "file")
variant_or_named :: proc(info: ^Named_Info, args: []^Type, index: int) -> ^Type {
	// Generic unions like Result are used as a whole. Others keep their variant, so `pay` can return exactly `Order.Paid`.
	if len(args) > 0 do return named_type(info, args)
	return variant_type(info, args, index)
}

@(private = "file")
is_scope :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == c.prelude.types["Scope"]
}

// The parameter that's a `Scope` with no default, if the argument at its place can't be one, and what's given fits the parameters after it. That's a
// call from before the function took a scope, which works out the same with the scope put in.
@(private = "file")
left_out_scope :: proc(v: Call, params: []Param_Info, block_at: int) -> int {
	at := -1
	for p, i in params {
		if is_scope(p.type) && !p.has_default {
			at = i
			break
		}
	}
	if at < 0 do return -1
	given := 0
	for arg in v.args {
		if arg.name == params[at].name do return -1
		if arg.name == "" do given += 1
	}
	room := len(params) - 1 - (block_at >= 0 ? 1 : 0)
	if given > room do return -1
	// The argument that would go there, by position.
	position := 0
	for arg in v.args {
		if arg.name != "" do break
		if position == block_at do position += 1
		if position == at do return can_be_scope(arg.value) ? -1 : at
		position += 1
	}
	return -1
}

// Whether what's written could be a `Scope`, before it's checked: a name of one, or anything whose type can't be told yet. A function, a literal or a variant
// can't.
@(private = "file")
can_be_scope :: proc(e: ^Expr) -> bool {
	fn_named :: proc(name: string, e: ^Expr) -> bool {
		_, found := fn_in_scope(name, e.pos, e.end, quiet = true)
		return found
	}
	#partial switch x in e.v {
	case Ident:
		b := lookup(x.name)
		// A function by its name isn't one.
		if b == nil do return !fn_named(x.name, e)
		return b.type == nil || is_scope(b.type)
	case Call:
		// A call of a function whose return type is written, which says what it is.
		name, is_name := x.callee.v.(Ident)
		if !is_name || lookup(name.name) != nil do return true
		f, found := fn_in_scope(name.name, x.callee.pos, x.callee.end, quiet = true)
		return !found || f.ret == nil || is_scope(f.ret) || prune(f.ret).kind == .Var
	case Lambda, Int_Lit, Char_Lit, Float_Lit, String_Lit, Bool_Lit, List_Lit, Record_Lit, Dot_Name, Range_Expr:
		return false
	}
	return true
}

// The innermost scope in view where a call is: a `scope s { ... }` around it, or a parameter that's a `Scope`.
@(private = "file")
scope_in_view :: proc() -> (name: string, binding: ^Binding) {
	for s := c.scope; s != nil; s = s.parent {
		#reverse for named in s.bindings {
			if named.binding != nil && is_scope(named.binding.type) do return named.name, named.binding
		}
	}
	return "", nil
}

// What's said of a call that leaves out its `Scope`: where to get one, and, inside `scope s { ... }`, the fix that passes `s`.
@(private = "file")
scope_missing :: proc(e: ^Expr, v: Call, params: []Param_Info, at: int, label: string) {
	message := fmt.tprintf("`%s` needs a value for `%s`, the scope that what it starts runs in", label, params[at].name)
	held, binding := scope_in_view()
	if held == "" {
		error(e.pos, e.end, message, fmt.tprintf("Call it inside `scope s {{ ... }}` and pass `s`, and what it starts ends when that scope does, or pass a `Scope` the caller gives. %s", params_help(label, params)))
		return
	}
	// Whether the closure this is in goes to another core isn't known yet, and if it does, the error that comes of passing the scope says it can't go.
	across := ""
	if binding.lambda_depth < c.lambda_depth do across = fmt.tprintf(" If the closure it's in goes to another core, as `s.parallel`'s does, `%s` can't go with it, as a `Scope` stays on its thread: start `scope inner {{ ... }}` inside the closure and pass `inner`.", held)
	d := error(e.pos, e.end, message, fmt.tprintf("Pass `%s`, the scope this is in, and what it starts ends when that scope does.%s %s", held, across, params_help(label, params)))
	// Where it goes: before what's given after its place, or after what's given before it, or alone in the brackets.
	text := checked_text()
	position := 0
	for arg in v.args {
		if arg.name != "" || position >= at {
			start := arg.name != "" ? arg.pos.offset : arg.value.pos.offset
			fixed(d, start, start, fmt.tprintf("%s, ", held))
			return
		}
		position += 1
	}
	if len(v.args) > 0 {
		last := v.args[len(v.args) - 1]
		end := last.end > 0 ? last.end : last.value.end
		fixed(d, end, end, fmt.tprintf(", %s", held))
		return
	}
	// No arguments: just inside the brackets, which are the first after the function's name and any type arguments.
	open := strings.index_byte(text[v.callee.end:min(len(text), e.end)], '(')
	if open < 0 do return
	if close := strings.index_byte(text[v.callee.end + open:min(len(text), e.end)], ')'); close < 0 || strings.trim_space(text[v.callee.end + open + 1:v.callee.end + open + close]) != "" do return
	fixed(d, v.callee.end + open + 1, v.callee.end + open + 1, held)
}

// The same call with its positional arguments first.
@(private = "file")
reordered_call :: proc(v: Call, label: string, params: []Param_Info) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	// Moved to the front, the positional ones would fill the first parameters. When one of those is named already, as `flag` in
	// `pick(flag: true, 5)`, each positional one is named instead, with the parameters nothing names, in order.
	named := make(map[string]bool, context.temp_allocator)
	positional := 0
	for arg in v.args {
		if arg.name != "" do named[arg.name] = true
		if arg.name == "" do positional += 1
	}
	clashes := false
	for p, i in params do if i < positional && named[p.name] do clashes = true
	if clashes {
		next := 0
		for arg in v.args {
			if arg.name != "" {
				append(&parts, fmt.tprintf("%s: %s", arg.name, written(arg.value, "...")))
				continue
			}
			for next < len(params) && named[params[next].name] do next += 1
			if next >= len(params) || strings.contains(params[next].name, " ") {
				clashes = false
				break
			}
			append(&parts, fmt.tprintf("%s: %s", params[next].name, written(arg.value, "...")))
			next += 1
		}
		if clashes do return fmt.tprintf("Write `%s(%s)`.", label, strings.join(parts[:], ", ", context.temp_allocator))
		clear(&parts)
	}
	for arg in v.args do if arg.name == "" do append(&parts, written(arg.value, "..."))
	for arg in v.args do if arg.name != "" do append(&parts, fmt.tprintf("%s: %s", arg.name, written(arg.value, "...")))
	return fmt.tprintf("Write `%s(%s)`.", label, strings.join(parts[:], ", ", context.temp_allocator))
}

// What a function takes, as its signature would say.
@(private = "file")
params_help :: proc(label: string, params: []Param_Info) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for p in params do append(&parts, fmt.tprintf("%s: %s%s", p.name, type_name(p.type), p.has_default ? " = ..." : ""))
	return fmt.tprintf("It's `%s(%s)`.", label, strings.join(parts[:], ", ", context.temp_allocator))
}

// A call's type arguments that have defaults and weren't written. A default is for what the arguments don't say, so one is taken only once
// it's clear they don't. See `defaults_before_arguments`.
@(private = "file")
Pending_Defaults :: struct {
	f:     ^Fn_Info,
	fresh: []^Type,
	given: []bool,
}

// Before the arguments are checked, the defaults of what none of them can say, as a lambda needs to know its parameters' types: in
// `route<Path = P>("b", req => ...)`, `Body` is only in what `req` is, and has its default. One an argument can say waits for it, as in
// `pick("a")` for `fn pick<T = int>(x: T)`, where `T` is a `string`. A lambda says what it returns, and what a parameter is only if it's written.
@(private = "file")
defaults_before_arguments :: proc(pending: ^Pending_Defaults, params: []Param_Info, slots: []^Expr) {
	f := pending.f
	said_by :: proc(v: ^Type, param: ^Type, slot: ^Expr) -> bool {
		lambda, is_lambda := slot.v.(Lambda)
		t := prune(param)
		if t.kind == .Named && t.info == option_info && len(t.args) == 1 do t = prune(t.args[0])
		if !is_lambda || t.kind != .Fn do return occurs(v, param)
		if occurs(v, t.ret) do return true
		for p, i in lambda.params {
			if p.type != nil && i < len(t.params) && occurs(v, t.params[i]) do return true
		}
		return false
	}
	for d, i in f.tdefaults {
		if d == nil || pending.given[i] do continue
		v := prune(pending.fresh[i])
		if v.kind != .Var || v.literal != .None do continue
		said := false
		for p, j in params {
			if j < len(slots) && slots[j] != nil && said_by(v, p.type, slots[j]) do said = true
		}
		if !said do unify(v, subst(d, f.tparams, pending.fresh))
	}
}

// After them, the defaults of what they left unsaid, as a parameter with a default value that's left out.
@(private = "file")
defaults_after_arguments :: proc(pending: ^Pending_Defaults) {
	f := pending.f
	for d, i in f.tdefaults {
		if d == nil || pending.given[i] do continue
		v := prune(pending.fresh[i])
		if v.kind != .Var do continue
		want := prune(subst(d, f.tparams, pending.fresh))
		// A whole number where the default is a float is that float, as it is wherever a float goes.
		if v.literal == .Int && want.kind == .Prim && is_float_prim(want.prim) {
			v.bound = want
			continue
		}
		unify(v, want)
	}
}

@(private = "file")
bind_arguments :: proc(e: ^Expr, v: Call, params: []Param_Info, label: string, f: ^Fn_Info = nil, defaults: ^Pending_Defaults = nil) -> []^Expr {
	// By position, then by name. A trailing block goes to the last parameter that's a function, wherever that is, so
	// `db.transaction(isolation: .Serializable) { ... }` gives it the work and not `lockTimeout`.
	slots := make([]^Expr, len(params))
	if v.literal_block && (len(params) == 0 || !is_template(params[0].type) && !takes_literal(params[0].type)) {
		block := v.args[0].value
		if len(params) > 0 && prune(params[0].type) == t_string {
			error(block.pos, block.pos.offset + 1, fmt.tprintf("`%s` takes a string, not a literal block", label), fmt.tprintf("Write `%s(\"...\")`.", label))
		} else {
			error(block.pos, block.pos.offset + 1, fmt.tprintf("`%s` needs parentheses before a block", label), fmt.tprintf("Write `%s() {{ ... }}`. Only a template parameter takes a literal block.", label))
		}
		return slots
	}
	block_at := -1
	went_nowhere := false // a block or a named argument with no parameter to go to, which was likely meant for one that's left out
	if call_trailing(v) != nil {
		// An optional function counts too, so a `View?` after a `View` still gets the block, as it always did.
		for p, i in params {
			t := prune(p.type)
			if t.kind == .Named && t.info == option_info && len(t.args) == 1 do t = prune(t.args[0])
			if t.kind == .Fn do block_at = i
		}
		if block_at < 0 {
			help := len(params) == 0 ? fmt.tprintf("`%s` takes nothing.", label) : fmt.tprintf("A block goes to a parameter that's a function, and `%s` has none. %s", label, params_help(label, params))
			error(call_trailing(v).pos, call_trailing(v).pos.offset + 1, fmt.tprintf("`%s` doesn't take a block", label), help)
			check_expr(call_trailing(v), nil)
			went_nowhere = true
		} else {
			slots[block_at] = call_trailing(v)
			// What `return` in it would need: the block inside the brackets, by name, as it goes after any named argument.
			if lambda := &call_trailing(v).v.(Lambda); lambda.bare {
				written := lambda_bare_call(lambda^)
				if strings.has_suffix(written, ")") do written = written[:len(written) - 1]
				if strings.has_suffix(written, "...") do written = written[:len(written) - 3]
				gap := strings.has_suffix(written, "(") ? "" : ", "
				// A function value's parameters have no names, and its arguments only go by position.
				name := params[block_at].name
				named := strings.contains(name, " ") ? "" : fmt.tprintf("%s: ", name)
				lambda_set_instead(lambda, fmt.aprintf("%s%s%s() => {{ ... }})", written, gap, named))
			}
		}
	}
	positional := 0
	seen_named, misplaced, overflow := false, false, false
	// A `Scope` left out, as in a call written before the function took one: what's given goes to the parameters after it, so the one error is that it's missing.
	scope_left := left_out_scope(v, params, block_at)
	// Which argument went to which parameter by position, to check what has to be passed by name.
	placed := make([dynamic][2]int, context.temp_allocator)
	if len(v.args) > 0 do reserve(&placed, len(v.args))
	for arg, at in v.args {
		if arg.name == "" {
			if seen_named {
				if !misplaced do error(arg.value.pos, arg.value.end, "positional arguments have to come before named ones", reordered_call(v, label, params))
				misplaced = true
				continue
			}
			// The trailing block already holds its parameter, so positions go past it.
			if positional == block_at do positional += 1
			if positional == scope_left do positional += 1
			if positional == block_at do positional += 1
			if positional >= len(params) {
				given := call_trailing(v) != nil ? len(v.args) + 1 : len(v.args)
				error(arg.value.pos, arg.value.end, fmt.tprintf("`%s` takes %d argument%s, but this call has %d", label, len(params), len(params) == 1 ? "" : "s", given), params_help(label, params))
				check_expr(arg.value, nil)
				overflow = true
				continue
			}
			slots[positional] = arg.value
			append(&placed, [2]int{at, positional})
			positional += 1
			continue
		}
		seen_named = true
		found := false
		for p, i in params {
			if p.name != arg.name do continue
			found = true
			// `f(b = 1)`. If `b` is a variable here, it might have meant `b == 1`.
			if arg.eq_end > 0 {
				name_end := arg.pos.offset + len(arg.name)
				value := written(arg.value, "...")
				if lookup(arg.name) != nil {
					error(arg.pos, arg.eq_end, fmt.tprintf("a named argument is written `%s: %s`, and `=` isn't a comparison", arg.name, value), fmt.tprintf("Write `%s: %s` to pass it as `%s`, or `%s == %s` to compare.", arg.name, value, arg.name, arg.name, value))
				} else {
					fixed(error(arg.pos, arg.eq_end, fmt.tprintf("a named argument is written `%s: %s`", arg.name, value), fmt.tprintf("Write `%s: %s`, with a `:`.", arg.name, value)), name_end, arg.eq_end, ":")
				}
			}
			if slots[i] != nil && i == block_at {
				error(arg.pos, arg.value.end, fmt.tprintf("`%s` is passed twice, since the block after the call is `%s` too", arg.name, arg.name), "Pass one or the other.")
			} else if slots[i] != nil {
				error(arg.pos, arg.value.end, fmt.tprintf("`%s` is passed twice", arg.name))
			}
			slots[i] = arg.value
		}
		if !found {
			names := make([dynamic]string, context.temp_allocator)
			for p in params do append(&names, p.name)
			help := ""
			if close := closest_name(arg.name, names[:]); close != "" do help = fmt.tprintf("Did you mean `%s`?", close)
			// A parameter the standard library named another way before, by its type: `mode:` for a `RoundingMode` is `rounding:`.
			renamed := ""
			taken: ^Type
			for p in params {
				held := prune(p.type)
				if held.kind == .Named && renamed_member(held.info, arg.name) == p.name do renamed, taken = p.name, p.type
			}
			if renamed != "" do help = fmt.tprintf("It's `%s:` now.", renamed)
			d := error(arg.pos, arg.pos.offset + len(arg.name), fmt.tprintf("`%s` has no parameter called `%s`", label, arg.name), help)
			if renamed != "" do fixed(d, arg.pos.offset, arg.pos.offset + len(arg.name), renamed)
			// Its value is checked as the parameter's, so `.HalfEven` after it isn't a second error.
			check_expr(arg.value, taken)
			went_nowhere = true
		}
	}
	for p, i in params {
		if slots[i] == nil && !p.has_default && !misplaced && !went_nowhere {
			if is_scope(p.type) {
				scope_missing(e, v, params, i, label)
				continue
			}
			error(e.pos, e.end, fmt.tprintf("`%s` needs a value for `%s`", label, p.name), params_help(label, params))
		}
	}
	if f != nil && !misplaced && !overflow && !strings.has_prefix(f.name, "$") do by_name_only(v, params, f, placed[:])
	if f != nil && !misplaced && !overflow && !went_nowhere do default_written_out(e, f, params, slots)
	if defaults != nil do defaults_before_arguments(defaults, params, slots)
	// Lambdas go last: `fold(0, (sum, n) => ...)` learns `sum`'s type from the `0`.
	for pass in 0 ..< 2 {
		for slot, i in slots {
			if slot == nil do continue
			if is_template(params[i].type) do make_lazy(slot, prune(params[i].type))
			_, is_lambda := slot.v.(Lambda)
			if is_lambda != (pass == 1) do continue
			if takes_literal(params[i].type) {
				check_literal_argument(slot, prune(params[i].type))
				continue
			}
			if params[i].comptime && written_for(slot, params[i].type, fmt.tprintf("the argument `%s`", params[i].name)) do continue
			t := check_expr(slot, params[i].type)
			// One thing to say about a value that isn't written out: making it the right type wouldn't make it one that can be passed.
			if params[i].comptime && !has_to_be_written_out(slot, params[i].name, label, f, params[i].type) do continue
			// A query's parameters have names only the generated code knows.
			// What the function is made for is what it's given, and then that's held to what the column takes.
			if strings.has_prefix(label, "$sql_") && f != nil && i < len(f.params) && is_query_items(f.params[i].type) && items_stub(f) != nil {
				given := prune(t)
				if given.kind == .Named && given.info == option_info && len(given.args) == 1 do given = prune(given.args[0])
				is_list := given.kind == .Named && given.info == list_info
				// What isn't a list at all is said against the column's own type.
				if !is_list {
					if !hold_items(f, params[i].name, f.params[i].type, t, slot) do coerce(t, params[i].type, slot, "this query parameter")
				} else if coerce(t, params[i].type, slot, "this query parameter") {
					hold_items(f, params[i].name, f.params[i].type, t, slot)
				}
				continue
			}
			if strings.has_prefix(label, "$sql_") && params[i].name != "fetch" {
				coerce(t, params[i].type, slot, "this query parameter")
			} else {
				coerce(t, params[i].type, slot, params[i].name, label_format = "the argument `%s`")
			}
		}
	}
	return slots
}

// A parameter with a default is only passed by name, and so is a literal `true` or `false` for a `bool` unless it's the only parameter, as in
// `w.setVisible(true)`. The fix names every positional argument after it too, as no positional argument can follow a named one. A trailing block
// isn't positional, so it fills its parameter whatever its default.
@(private = "file")
by_name_only :: proc(v: Call, params: []Param_Info, f: ^Fn_Info, placed: [][2]int) {
	for at, k in placed {
		arg := v.args[at[0]]
		p := params[at[1]]
		message := ""
		if p.has_default {
			message = fmt.tprintf("`%s` has a default, so it's passed by name", p.name)
		} else if literal, is_bool := arg.value.v.(Bool_Lit); is_bool && len(f.params) > 1 && prune(f.params[at[1]].type) == t_bool {
			message = fmt.tprintf("a `%v` by position doesn't say what it's for, so `%s` is passed by name", literal.value, p.name)
		}
		if message == "" do continue
		named := strings.builder_make(context.temp_allocator)
		cursor := arg.pos.offset
		for later in placed[k:] {
			start := v.args[later[0]].pos.offset
			strings.write_string(&named, checked_text()[cursor:start])
			fmt.sbprintf(&named, "%s: ", params[later[1]].name)
			cursor = start
		}
		final := v.args[placed[len(placed) - 1][0]]
		last := max(final.end, final.value.end)
		strings.write_string(&named, checked_text()[cursor:last])
		text := strings.to_string(named)
		help := strings.contains_rune(text, '\n') ? fmt.tprintf("Write `%s: %s`.", p.name, written(arg.value, "...")) : fmt.tprintf("Write `%s`.", text)
		d := error(arg.pos, max(arg.end, arg.value.end), message, help)
		fixed(d, arg.pos.offset, last, text)
		// The fix names every one after it too, so that's all there is to say.
		return
	}
}

// A generic function's call of another, or use of one as a value, kept for the code generator to ask, once their types are settled, which hand on a
// type parameter as it is (see `sees` in instances.odin). Only a generic's: a function with none has nothing to hand on.
@(private = "file")
note_generic_use :: proc(e: ^Expr, to: []^Type) {
	f := c.in_fn
	if f == nil || len(to) == 0 || f.specialization != nil do return
	if len(f.tparams) == 0 && (f.owner == nil || len(f.owner.params) == 0) do return
	uses := c.generic_uses[f]
	append(&uses, e)
	c.generic_uses[f] = uses
}

// A value shown in a string or put in order, which calls its type's `toString` or `compare` without a call written: what `sees`
// asks about as it does a call, when the type is a generic one holding a type parameter, as `Box<T>`.
@(private = "file")
note_implicit_use :: proc(e: ^Expr) {
	f := c.in_fn
	if f == nil || f.specialization != nil do return
	if len(f.tparams) == 0 && (f.owner == nil || len(f.owner.params) == 0) do return
	uses := c.implicit_uses[f]
	append(&uses, e)
	c.implicit_uses[f] = uses
}

// Whether a type written as a type argument is one of the function's own type parameters, which only passes on what it is: a `Param` as
// written, or what it's bound to in an instance of a template.
@(private = "file")
names_type_parameter :: proc(t: ^Type) -> bool {
	if t == nil do return false
	if t.kind == .Param do return true
	if t.kind == .Var && c.in_fn != nil {
		for p in c.in_fn.tparams do if p == t do return true
	}
	return false
}

// A function that asks what a type is: with a `match type` or a `variantsOf`, or a built-in that writes out the type's name or compares it.
// A variant handed to one is its union there.
asks_what_type :: proc(f: ^Fn_Info) -> bool {
	if f.decl == nil do return false
	if f.decl.asks_kind do return true
	if f.decl.body != nil || f.library != "prelude" || f.owner != nil do return false
	switch f.name {
	case "$isType", "$asSame", "$variantNames", "nameOfValue": return true
	}
	return false
}

// `json.encode(Way.Key { ... })` means the union, which is what has a form on the wire, and `Way.Key` is one of its variants. A function that
// asks what a type is sees the union too, but not of a variant that's meant, as one matched out or written out (see `taken_apart`), which is
// what `keep_taken_apart` says. Where the type is still a type parameter, the code generator does the same (`widen_handed`).
@(private = "file")
widen_variant :: proc(t: ^Type, keep_taken_apart := false) {
	last := t
	for last.kind == .Var && last.bound != nil && last.bound.kind == .Var do last = last.bound
	if last.kind != .Var || last.bound == nil || last.bound.kind != .Variant do return
	if keep_taken_apart && last.bound.taken_apart do return
	last.bound = named_type(last.bound.info, last.bound.args)
}

@(private = "file")
type_param_named :: proc(f: ^Fn_Info, name: string) -> int {
	for p, i in f.decl.params {
		if p.name == name do return i
	}
	return -1
}

@(private = "file")
type_params_help :: proc(label: string, f: ^Fn_Info) -> string {
	if len(f.decl.params) == 0 do return fmt.tprintf("`%s` has none.", label)
	parts := make([dynamic]string, context.temp_allocator)
	for p in f.decl.params do append(&parts, p.name)
	return fmt.tprintf("It has `%s`.", strings.join(parts[:], "`, `", context.temp_allocator))
}

is_lazy_literal :: proc(info: ^Named_Info) -> bool {
	return info != nil && info.name == "Lazy" && info.pkg != nil && info.pkg.lib != nil && info.pkg.lib.name == "build"
}

is_template :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t.kind == .Named && (t.info == template_info || t.info == html_template_info || is_lazy_literal(t.info))
}

// What's written for a `StringTemplate` parameter isn't run by the caller. Before it's checked, it's rewritten here into what makes one, so the rest of
// the compiler sees an ordinary record holding an ordinary closure: `"a ${x.y}"` becomes
//
//     StringTemplate { $render: ($want) => {
//       let $p0 = x.y
//       RenderedTemplate { text: "a ${$p0}", parts: if $want { [$part("x.y", $p0)] } else { [] } }
//     } }
//
// Each part runs once, however the text and the parts use it. Only the code generator knows the two are on the stack. For an `HtmlTemplate`, each part's text is a call that
// `check_html_part` chooses once it knows the part's type and where it sits in the markup. What isn't written as a literal is one part, as it's a string from who knows where.
@(private = "file")
make_lazy :: proc(slot: ^Expr, target: ^Type) {
	if id, is_id := slot.v.(Ident); is_id {
		if b := lookup(id.name); b != nil && is_template(b.type) {
			c.template_read = slot
			return
		}
	}
	if record, is_record := slot.v.(Record_Lit); is_record && record.on_stack do return

	pos, end := slot.pos, slot.end
	node :: proc(pos: Pos, end: int, v: Expr_Variant) -> ^Expr {
		e := new(Expr)
		e.pos, e.end, e.v = pos, end, v
		return e
	}
	block :: proc(pos: Pos, end: int, stmts: []^Stmt) -> ^Block {
		b := new(Block)
		b.pos, b.end, b.close, b.stmts = pos, end, pos, stmts
		return b
	}
	statement :: proc(pos: Pos, end: int, v: Stmt_Variant) -> ^Stmt {
		s := new(Stmt)
		s.pos, s.end, s.v = pos, end, v
		return s
	}

	as_written := new(Expr)
	as_written^ = slot^
	if is_lazy_literal(target.info) {
		// Check the original expression inside the closure, so its locals
		// are captured there and even a computed string stays lazy.
		if !takes_literal(target.args[0]) {
			error(pos, end, "`build.Lazy` needs a checked literal type")
			return
		}
		closure := node(pos, end, Lambda{body = as_written, on_stack = true})
		fields := make([]Record_Field, 1)
		fields[0] = Record_Field{name = "evaluate", pos = pos, end = end, value = closure}
		slot.v = Record_Lit{target = node(pos, end, Ident{"Lazy"}), fields = fields, known = target.info, on_stack = true}
		return
	}
	html := target.info == html_template_info
	text := as_written
	stmts := make([dynamic]^Stmt)
	items := make([dynamic]^Expr)
	// The text of one part, with nothing around it.
	alone :: proc(pos: Pos, end: int, part: ^Expr) -> ^Expr {
		return node(pos, end, String_Lit{segments = slice.clone([]string{"", ""}), parts = slice.clone([]^Expr{part})})
	}
	if _, is_literal := as_written.v.(String_Lit); html && !is_literal do as_written = alone(pos, end, as_written)
	places: []Html_Place
	attrs: []string
	unfinished: string
	if literal, is_literal := as_written.v.(String_Lit); html && is_literal do places, attrs, unfinished = html_places(literal.segments)
	if literal, is_literal := as_written.v.(String_Lit); is_literal && len(literal.parts) > 0 {
		parts := make([]^Expr, len(literal.parts))
		for part, i in literal.parts {
			name := fmt.aprintf("$p%d", i)
			append(&stmts, statement(part.pos, part.end, Let_Stmt{name = name, name_pos = part.pos, name_end = part.end, value = part}))
			parts[i] = node(part.pos, part.end, Ident{name})
			if html {
				args := make([]Call_Arg, 1)
				args[0] = Call_Arg{value = parts[i]}
				parts[i] = node(part.pos, part.end, Call{callee = node(part.pos, part.end, Ident{"$htmlEscape"}), args = args, html_place = places[i], extra = call_extra(html_in = attrs[i])})
				continue
			}
			shown := make([]string, 1)
			shown[0] = strings.clone(strings.trim_space(checked_text()[part.pos.offset:part.end]))
			args := make([]Call_Arg, 2)
			args[0] = Call_Arg{value = node(part.pos, part.end, String_Lit{segments = shown})}
			args[1] = Call_Arg{value = node(part.pos, part.end, Ident{name})}
			append(&items, node(part.pos, part.end, Call{callee = node(part.pos, part.end, Ident{"$part"}), args = args}))
		}
		text = node(pos, end, String_Lit{segments = literal.segments, parts = parts})
	}
	// Reported where it's checked, like the parts, so it's reported again if the body is checked again.
	if unfinished != "" {
		args := make([]Call_Arg, 1)
		args[0] = Call_Arg{value = text}
		text = node(pos, end, Call{callee = node(pos, end, Ident{"$htmlEscape"}), args = args, html_place = .Unfinished, extra = call_extra(html_in = unfinished)})
	}
	empty := node(pos, end, List_Lit{})
	list := empty
	if len(items) > 0 {
		wanted := make([]^Stmt, 1)
		wanted[0] = statement(pos, end, Expr_Stmt{node(pos, end, List_Lit{items = items[:]})})
		unwanted := make([]^Stmt, 1)
		unwanted[0] = statement(pos, end, Expr_Stmt{empty})
		list = node(pos, end, If_Expr{cond = node(pos, end, Ident{"$want"}), then = block(pos, end, wanted), otherwise = node(pos, end, Block_Expr{block(pos, end, unwanted)})})
	}
	fields := make([]Record_Field, html ? 1 : 2)
	fields[0] = Record_Field{name = "text", pos = pos, end = end, value = text}
	if !html do fields[1] = Record_Field{name = "parts", pos = pos, end = end, value = list}
	rendered := node(pos, end, Record_Lit{target = node(pos, end, Ident{html ? "$HtmlText" : "RenderedTemplate"}), fields = fields, known = html ? c.prelude.types["$HtmlText"] : rendered_info})
	append(&stmts, statement(pos, end, Expr_Stmt{rendered}))
	params := make([]Lambda_Param, 1)
	params[0] = Lambda_Param{name = "$want", pos = pos}
	closure := node(pos, end, Lambda{params = params, body = node(pos, end, Block_Expr{block(pos, end, stmts[:])}), on_stack = true})
	made := make([]Record_Field, 1)
	made[0] = Record_Field{name = "$render", pos = pos, end = end, value = closure}
	slot.v = Record_Lit{target = node(pos, end, Ident{html ? "HtmlTemplate" : "StringTemplate"}), fields = made, known = html ? html_template_info : template_info, on_stack = true}
}

// Where each `${...}` of a page or a fragment sits, going by the markup between them, and what the markup is still inside at its end, if anything. It reads tags as a browser does, as far
// as that changes what a part could become: a tag's name, an attribute's name and its value with or without quotes, a comment, and `<script>` and `<style>`, whose text isn't HTML. The start of a
// link is `Url` until the markup has written something that settles its scheme: a `/`, `?`, `#` or `:`.
@(private = "file")
html_places :: proc(segments: []string) -> (places: []Html_Place, attrs: []string, unfinished: string) {
	Reading :: enum {
		Text,
		Tag_Name,
		In_Tag,
		Attr_Name,
		After_Name,
		Before_Value,
		Quoted,
		Bare,
		Comment,
		Raw,
	}
	// The same list as `isUrlAttribute` in lib/html.slop, which `sanitize` checks.
	is_url :: proc(attr: string) -> bool {
		switch attr {
		case "href", "src", "action", "formaction", "cite", "poster", "background", "longdesc", "xlink:href", "codebase", "data", "manifest", "srcset", "ping",
		     "dynsrc", "lowsrc", "usemap", "icon", "profile", "classid", "archive":
			return true
		}
		return false
	}
	places = make([]Html_Place, len(segments) - 1)
	attrs = make([]string, len(segments) - 1)
	state := Reading.Text
	tag := strings.builder_make(context.temp_allocator)
	attr := strings.builder_make(context.temp_allocator)
	closing, settled, begun := false, false, false
	quote: u8
	raw := ""
	for text, n in segments {
		for i := 0; i < len(text); i += 1 {
			ch := text[i]
			space := ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '\f'
			lower := ch >= 'A' && ch <= 'Z' ? ch + 32 : ch
			ended := false
			switch state {
			case .Text:
				if ch != '<' do break
				rest := text[i + 1:]
				switch {
				case strings.has_prefix(rest, "!--"):
					state = .Comment
					i += 3
				// A `<` that a part follows is a tag whose name is the part.
				case rest == "" || rest[0] == '/' || rest[0] == '!' || rest[0] == '?' || (rest[0] | 32 >= 'a' && rest[0] | 32 <= 'z'):
					state, closing = .Tag_Name, rest != "" && rest[0] == '/'
					strings.builder_reset(&tag)
					if closing do i += 1
				}
			case .Tag_Name:
				switch {
				case space || ch == '/': state = .In_Tag
				case ch == '>': ended = true
				case: strings.write_byte(&tag, lower)
				}
			case .In_Tag, .After_Name:
				switch {
				case space || ch == '/':
				case ch == '>': ended = true
				case ch == '=' && state == .After_Name: state = .Before_Value
				case:
					state = .Attr_Name
					strings.builder_reset(&attr)
					strings.write_byte(&attr, lower)
				}
			case .Attr_Name:
				switch {
				case space: state = .After_Name
				case ch == '/': state = .In_Tag
				case ch == '=': state = .Before_Value
				case ch == '>': ended = true
				case: strings.write_byte(&attr, lower)
				}
			case .Before_Value:
				switch {
				case space:
				case ch == '"' || ch == '\'': state, quote, settled, begun = .Quoted, ch, false, false
				case ch == '>': ended = true
				case: state = .Bare
				}
			case .Quoted:
				switch {
				case ch == quote: state = .In_Tag
				// `srcset` is links with sizes between commas, and each starts a link of its own.
				case ch == ',' && strings.to_string(attr) == "srcset": settled, begun = false, false
				case ch == '/' || ch == '?' || ch == '#' || ch == ':': settled = true
				case !space: begun = true
				}
			case .Bare:
				if space do state = .In_Tag
				else if ch == '>' do ended = true
			case .Comment:
				if strings.has_prefix(text[i:], "-->") {
					state = .Text
					i += 2
				}
			case .Raw:
				if ch == '<' && len(text) - i >= 2 + len(raw) && text[i + 1] == '/' && strings.equal_fold(text[i + 2:i + 2 + len(raw)], raw) {
					state, closing = .Tag_Name, true
					strings.builder_reset(&tag)
					i += 1
				}
			}
			if ended {
				state = .Text
				if !closing && (strings.to_string(tag) == "script" || strings.to_string(tag) == "style") {
					raw = strings.to_string(tag) == "script" ? "script" : "style"
					state = .Raw
				}
				closing = false
			}
		}
		if n == len(segments) - 1 do break
		name := strings.clone(strings.to_string(attr))
		attrs[n] = name
		switch state {
		case .Text, .Comment: places[n] = .Text
		case .Tag_Name: places[n] = .Tag_Name
		case .In_Tag, .Attr_Name, .After_Name: places[n] = .Attr_Name
		case .Before_Value, .Bare:
			places[n] = .Unquoted
			state = .Bare
		case .Raw: places[n] = raw == "script" ? .Script : .Style
		case .Quoted:
			switch {
			case strings.has_prefix(name, "on") || strings.has_prefix(name, "hx-on"): places[n] = .Handler
			case name == "srcdoc": places[n] = .Srcdoc
			case name == "style": places[n] = .Css
			case is_url(name) && !settled: places[n] = begun ? .Url_Rest : .Url
			case: places[n] = .Text
			}
			begun = true
		}
	}
	switch state {
	case .Text:
	case .Comment: unfinished = "a comment"
	case .Raw: unfinished = fmt.aprintf("`<%s>`", raw)
	case .Tag_Name, .In_Tag, .Attr_Name, .After_Name, .Before_Value, .Quoted, .Bare: unfinished = "a tag"
	}
	return
}

// A `${...}` of a page or a fragment, now that its type is known. What's already HTML goes in as it is, anywhere, since nothing's done to it. Anything else is shown as it would be anywhere
// and escaped. That's only enough between tags and inside quotes, so it's refused anywhere else.
@(private = "file")
check_html_part :: proc(e: ^Expr, v: Call) -> ^Type {
	html_in := call_html_in(v)
	value := v.args[0].value
	// What's refused is still left checked, for whatever reads the tree after this.
	if v.html_place == .Unfinished {
		error(e.pos, e.end, fmt.tprintf("this HTML ends inside %s, so whatever it's put in would be read as part of that", html_in), "Close it here, as a page or a fragment is whole elements. Write a `<` that's only text as `&lt;`.")
		append(&c.rewrites, Rewrite{e, e^})
		e^ = value^
		return check_expr(e, nil)
	}
	refused :: proc(e: ^Expr, message, help: string) -> ^Type {
		if message != "" do error(e.pos, e.end, message, help) // or it's already been reported, for the part itself
		append(&c.rewrites, Rewrite{e, e^})
		e.v = String_Lit{segments = slice.clone([]string{""})}
		return t_string
	}
	is_html :: proc(t: ^Type) -> bool {
		t := prune(t)
		return t.kind == .Named && t.info == html_info
	}
	t := prune(check_expr(value, nil))
	// Both `${x}` in a string and in a block must choose again for T = Html.
	// Only these three shapes can change which HTML helper is needed.
	if t.kind == .Param || t.kind == .Named && (t.info == list_info || t.info == option_info) && prune(t.args[0]).kind == .Param {
		if f := c.in_fn; f != nil && f.specialization == nil && (made_with_owner(f) || len(f.tparams) > 0) {
			if f.decl.has_query do return refused(e, "a generic HTML hole can't be checked again in a function with a SQL query yet", "Put the query in a function of its own.")
			f.decl.reads_types = true
			// The unspecialized body isn't emitted. The instance checks
			// placement and whether a list's item really is Html.
			return refused(e, "", "")
		}
	}
	helper := ""
	switch {
	case t.kind == .Poison: return refused(e, "", "")
	case is_html(t): helper = "$htmlText"
	case t.kind == .Named && t.info == option_info && is_html(t.args[0]): helper = "$htmlMaybe"
	case t.kind == .Named && t.info == list_info && is_html(t.args[0]): helper = "$htmlAll"
	case t.kind == .Named && t.info == list_info:
		return refused(e, fmt.tprintf("this is `%s`, which would show as a list, brackets and all", type_name(t)), "Make each item a piece of HTML, as in `${items.map(item => html.fragment(\"<li>${item}</li>\"))}`, or one text with `.join(\", \")`.")
	}
	shown := value
	if helper == "" {
		message, help: string
		raw := "`html.raw(text)` puts text in as it is, if it's been made safe for there already."
		switch v.html_place {
		case .None, .Text, .Url, .Unfinished:
		case .Script:
			message = "a `${...}` inside `<script>` would be read as code, and escaping it for HTML doesn't make it safe there"
			help = fmt.tprintf("Put it in an attribute for the script to read, as `data-total=\"${{total}}\"`, or replace this `<script>` with `${{html.jsonScript(\"order\", order)}}`. %s", raw)
		case .Style:
			message = "a `${...}` inside `<style>` would be read as CSS, and escaping it for HTML doesn't make it safe there"
			help = fmt.tprintf("Use a class the CSS names instead, as `<tr class=\"${{status}}\">` with `tr.late {{ ... }}` in the `<style>`. %s", raw)
		case .Css:
			// Escaped text can't leave the attribute, but it can still be any CSS: a `url(...)` that's loaded, or a box over the whole page.
			if !is_numeric(t) {
				message = fmt.tprintf("`style` holds CSS, and a `%s` there could be any of it, so only a number goes in", type_name(t))
				help = fmt.tprintf("Use a class the CSS names instead, as `<tr class=\"${{status}}\">`. A number is allowed, as in `style=\"width: ${{percent}}%%\"`. %s", raw)
			}
		case .Handler:
			message = fmt.tprintf("`%s` holds code, and escaping a `${{...}}` for HTML doesn't make it safe there", html_in)
			help = fmt.tprintf("Put it in an attribute for the code to read, as in `<button data-id=\"${{id}}\" %s=\"remove(this.dataset.id)\">`. %s", html_in, raw)
		case .Srcdoc:
			message = "`srcdoc` holds a page of its own, where what's been escaped once is markup again"
			help = fmt.tprintf("Serve that page from a route of its own, and name it with `src`. %s", raw)
		case .Unquoted:
			message = "a `${...}` that's an attribute's value needs quotes around it, as a space in it would start another attribute"
			help = fmt.tprintf("Write `%s=\"${{...}}\"`.", html_in)
		case .Tag_Name:
			message = "a `${...}` can't be a tag's name, as escaping it wouldn't keep it from being any tag at all"
			help = fmt.tprintf("Write the tag out for each one it can be, in the arms of an `if` or a `match`, each an `html.fragment(...)`. %s", raw)
		case .Attr_Name:
			message = "a `${...}` can't be an attribute or its name, as escaping it wouldn't keep it from being any attribute at all"
			help = "For one that's only sometimes there, write `${if on { html.raw(\"checked\") } else { None }}`, and for a value, `name=\"${...}\"`."
		case .Url_Rest:
			message = fmt.tprintf("the link in `%s` has started before this `${{...}}` without saying where it goes, so what the two make together can't be checked", html_in)
			help = "Make the whole link first and put it in as one `${...}`, or write its start out, as in `href=\"/orders/${id}\"`."
		}
		if message != "" do return refused(e, message, help)
		helper = v.html_place == .Url ? "$htmlUrl" : "$htmlEscape"
		shown = new(Expr)
		shown.pos, shown.end = e.pos, e.end
		shown.v = String_Lit{segments = slice.clone([]string{"", ""}), parts = slice.clone([]^Expr{value})}
	}
	append(&c.rewrites, Rewrite{e, e^})
	args := make([]Call_Arg, 1)
	args[0] = Call_Arg{value = shown}
	callee := new(Expr)
	callee.pos, callee.end, callee.v = e.pos, e.end, Ident{helper}
	call := Call{callee = callee, args = args}
	e.v = call
	return check_call(e, call, nil)
}

check_fn_call :: proc(e: ^Expr, v: Call, f: ^Fn_Info, owner_args: []^Type, expected: ^Type, label: string) -> ^Type {
	at, end := call_place(e)
	f := f
	// A whole-run fixture's own name is the function holding its body, where a declaration should be found. What's called is the one that asks for it.
	if f.decl.fixture_host {
		if asks, ok := f.pkg.fns[fmt.tprintf("$fixture_use_%s", f.name)]; ok do f = asks
	}
	if f.decl.is_fixture && !v.fixture_use do error(at, end, fmt.tprintf("`%s` is a fixture, so it's reached with `use`", label), fmt.tprintf("Write `try use(%s)`, in a test or another fixture.", label))
	if v.fixture_use && !f.decl.is_fixture do error(at, end, fmt.tprintf("`%s` isn't a fixture", label), "`use` is for what's declared with `fixture`.")
	if v.fixture_use && f.decl.is_fixture && c.body.run_fixture && !f.decl.fixture_run do error(at, end, fmt.tprintf("a fixture for the whole run can't use `%s`, which is only for one test", label), "Make that one `lifetime: .Run` too, or have tests use both.")
	if v.fixture_use && f.decl.fixture_run && !slice.contains(c.run_fixtures[:], f) do append(&c.run_fixtures, f)
	// Components draw into the current frame, so they're called from other components and from the closures that make up a UI.
	if f.decl.is_component && !c.in_component && c.lambda_depth == 0 {
		error(at, end, fmt.tprintf("`%s` is a component, so it can only be called from another component or a closure", label), "Make this a `component`, or pass a closure to something like `gooey.run`. A plain function runs outside any frame.")
	}
	if f.pkg == c.prelude && f.owner == nil && f.decl.body == nil {
		switch f.name {
		case "callerName", "panicAtCaller", "callerPlace":
			check_about_caller(e, f.name, at, end)
		case "$marked":
			if c.in_fn != nil do c.in_fn.asks_mark = true
		}
	}
	// Explicit type arguments belong to the function, or else to its type, as in `MutMap.empty<string, int>()`.
	if is_layout_of(f) && len(v.type_args) == 0 {
		error(at, end, "`layout.of` needs a type argument at the call", "Write the type to measure, as in `layout.of<int>()`.")
	}
	fresh := fresh_vars(len(f.tparams))
	owner_args := owner_args
	given := make([]bool, len(fresh), context.temp_allocator)
	passed_on := make([]bool, len(fresh), context.temp_allocator) // given as a type parameter of the caller's own
	if len(v.type_args) > 0 {
		in_scope := type_params_in_scope()
		target := fresh if len(fresh) > 0 else owner_args
		by_position := 0
		type_arg_names := call_type_arg_names(v)
		for written in type_arg_names {
			if written.name == "" do by_position += 1
		}
		if by_position > len(target) {
			error(at, end, fmt.tprintf("`%s` takes %d type argument%s, but this has %d", label, len(target), len(target) == 1 ? "" : "s", by_position))
		}
		for te, i in v.type_args {
			at := i
			if name := i < len(type_arg_names) ? type_arg_names[i].name : ""; name != "" {
				at = type_param_named(f, name)
				if at < 0 {
					written := type_arg_names[i].pos
					error(written, written.offset + len(name), fmt.tprintf("`%s` has no type parameter called `%s`", label, name), type_params_help(label, f))
					continue
				}
			}
			if at >= len(target) do continue
			written := resolve_type(te, in_scope)
			if at < len(given) {
				if given[at] do error(te.pos, te.end, fmt.tprintf("`%s` is given twice", f.decl.params[at].name), "Say it once.")
				given[at] = true
				// `asks<E>(x)` in a generic only passes on what `E` is, so a variant handed to that is its union here too.
				passed_on[at] = names_type_parameter(written)
			}
			unify(target[at], written)
		}
	}
	// A variant there is its union, as it was when the default came first: `T = Shape` with `f(Shape.Dot)` is a `Shape`.
	for d, i in f.tdefaults {
		if d != nil && !given[i] && prune(d).kind == .Named && prune(d).info.kind == .Union do fresh[i].widens = true
	}
	defaults := Pending_Defaults{f, fresh, given}

	from: []^Type
	to: []^Type
	if f.owner != nil && len(f.owner.params) > 0 {
		from = slice.concatenate([][]^Type{own_params(f), f.tparams})
		to = slice.concatenate([][]^Type{owner_args, fresh})
		// A `T` the method names again is its type's, which the value the call is on settles.
		for p, i in f.tparams {
			for o, j in own_params(f) {
				if o == p && j < len(owner_args) do unify(fresh[i], owner_args[j])
			}
		}
	} else {
		from, to = f.tparams, fresh
	}

	params := make([]Param_Info, len(f.params), context.temp_allocator)
	for p, i in f.params {
		params[i] = p
		params[i].type = subst(p.type, from, to)
	}

	// `fn_return` first, since an inferred function has to be checked to know what it returns.
	ret := subst(fn_return(f, e.pos, e.end), from, to)

	// What's expected can settle type arguments up front, so lambdas know their parameters: `Ok(None)` in a `Result<User?>`.
	if expected != nil && len(from) > 0 do hint(ret, expected)
	// What's expected says what `T` is, as `let c: Result<Shape.Circle> = texts()`, and isn't a variant handed to it.
	settled_before := make([]bool, len(fresh), context.temp_allocator)
	for t, i in fresh do settled_before[i] = prune(t).kind != .Var
	slots := bind_arguments(e, v, params, label, f, &defaults)
	defaults_after_arguments(&defaults)
	e.res = res_call_with(f, from, to, slots, nil, 0)
	note_generic_use(e, to)
	if is_test_fn(f) do note_test_use()
	// A top-level `let`'s has been given its files before this: see embedded.odin. Anywhere else there's nothing to read them for.
	if f.name == "files" && f.owner == nil && f.pkg != nil && f.pkg.lib != nil && f.pkg.lib.name == "build" {
		if call_made(v) != nil do check_expr(call_made(v), ret)
		else do error(e.pos, e.end, "`build.files` has to be all of a top-level `let`", "Write it as a top-level `let` of its own, as `let page = build.files(\"web/dist\")`. The files are read when the program is built.")
	}
	check_set_parameters(f, slots)
	if f.decl != nil && f.decl.written_at != nil && f.pkg != nil && len(f.pkg.sql_deferred) > 0 {
		if set, deferred := f.pkg.sql_deferred[f.name]; deferred do ret = pick_set_change(e, f, set, to, slots, ret)
	}
	// A type parameter mentioned only by a default that's left out, as `E` in `cause: E? = None`, has nothing to settle it and doesn't matter.
	for unknown in fresh {
		if prune(unknown).kind != .Var || occurs(unknown, ret) do continue
		left_out, given := false, false
		for p, i in params {
			if !occurs(unknown, p.type) do continue
			if slots[i] == nil do left_out = true
			else do given = true
		}
		if left_out && !given do unify(unknown, t_never)
	}
	asks: u64
	for p, i in f.tparams {
		if is_marshal(p) do widen_variant(fresh[i])
		// `kind(Shape.Dot)` asks about a `Shape`, as a variant is one of its union's values. Written out, as `kind<Shape.Dot>()`, it's the variant.
		// A function that only reads fields, with `fieldsOf<T>()`, keeps the variant, as a union has none to read. What's still a type
		// parameter here is widened the same way where the code generator knows it (`asks`), so a generic between changes nothing.
		else if asks_what_type(f) && (!given[i] || passed_on[i]) && (!settled_before[i] || passed_on[i]) {
			widen_variant(fresh[i], keep_taken_apart = true)
			if at := len(to) - len(fresh) + i; at < 64 do asks |= 1 << u64(at)
		}
		// A bound that names another of its type parameters, as `S: Source<T>`, is of what that one is at this call.
		for b in type_constraints(p) do append(&c.bound_uses, Bound_Use{e = e, label = label, param = p.name, type = fresh[i], bound = subst(b, from, to), in_fn = c.in_fn, callee = f, index = i, tparam = p})
	}
	if res, is_call := e.res.(Res_Call); is_call && res.f == f do res.asks = asks
	// For a method called on a value, its type's bounds were asked where the value was made.
	if f.owner != nil && !f.has_self do ask_type_bounds(e, f.owner, owner_args)
	if f.owner != nil && f.owner.is_prelude && f.name == "empty" && slice.contains([]string{"Map", "MutMap", "Set", "MutSet", "SharedMap"}, f.owner.name) do append(&c.key_uses, e)
	if f.owner == nil && f.pkg == c.prelude && f.name == "hashOf" do append(&c.key_uses, e)
	if f.owner != nil && f.owner.is_prelude && ((f.owner.name == "Channel" && f.name == "bounded") || ((f.owner.name == "Atom" || f.owner.name == "Weak") && f.name == "new") || (f.owner.name == "Atom" && f.name == "leaf")) do append(&c.channel_uses, e)
	if f.owner != nil && f.owner.name == "Pool" && f.name == "new" && is_sql_pkg(f.owner.pkg) do append(&c.channel_uses, e)
	if goes_to_another_core(f, slots) do append(&c.channel_uses, e)
	if f.owner != nil && f.owner.is_prelude && f.owner.name == "SharedMap" && f.name == "empty" do append(&c.channel_uses, e)
	if is_library_cache(f.owner) && f.name == "new" do append(&c.channel_uses, e)
	if f.pkg == c.prelude && f.name == "any" && (f.owner == nil || f.owner.name == "Choices") do check_any_call(e, f, fresh)
	note_comptime_use(e, f, slots)
	return ret
}

// `callerName()` is the caller's name only as a parameter's whole default, which is made where the call is.
@(private = "file")
caller_name_misplaced :: proc(at: Pos, end: int) {
	error(at, end, "`callerName()` is only a parameter's default, where it's the name of the function the call is in", "Write `name: string = callerName()`: a call that leaves `name` out gives the name of the function it's written in.")
}

// `panicAtCaller` and `callerPlace` mark the function they're written in as about its caller: each call to it says where it is first, as for a
// built-in function that can panic (see `builtin_panics` in call_facts.odin). Where nothing calls that function, or where what runs isn't the
// function itself, there's no caller to name.
@(private = "file")
check_about_caller :: proc(e: ^Expr, name: string, at: Pos, end: int) {
	if name == "callerName" {
		if c.default_expr != e do caller_name_misplaced(at, end)
		return
	}
	switch {
	case c.defaults_of != nil:
		error(at, end, fmt.tprintf("a default is worked out where the call is, so `%s()` in one would be about the caller's caller", name), fmt.tprintf("Call `%s()` in the body of `%s`.", name, c.defaults_of.name))
	case c.lambda_depth > 0:
		error(at, end, fmt.tprintf("a closure isn't run where it's written, so `%s()` in one has no caller to name", name), "Write `let at = callerPlace()` outside the closure, and `panic(why, at: at)` in it.")
	case c.body != nil && c.body.in_test:
		error(at, end, fmt.tprintf("a test isn't called by the program, so `%s()` in one has no caller to name", name), "Use `panic`, which names the line it's on, or call a function that calls this.")
	case c.in_fn == nil:
		error(at, end, fmt.tprintf("`%s()` names where the function it's in was called, and this isn't in a function", name), "Use `panic`, which names the line it's on.")
	case c.in_fn.owner == nil && c.in_fn.name == "main" && c.in_fn.pkg == c.root:
		error(at, end, fmt.tprintf("`main` isn't called by the program, so `%s()` in it has no caller to name", name), "Use `panic`, which names the line it's on.")
	case:
		c.in_fn.about_caller = true
	}
}

// A call whose `comptime` arguments are all written out, to a function with a loop a build can work out from them.
Comptime_Use :: struct {
	e:      ^Expr,
	f:      ^Fn_Info,
	leaves: []string, // each `comptime` argument as `rule_leaf` sends it, in the order they're declared
	file:   ^Source_File, // where the call is
}

comptime_uses: [dynamic]Comptime_Use

@(private = "file")
note_comptime_use :: proc(e: ^Expr, f: ^Fn_Info, slots: []^Expr) {
	if f == nil || f.decl == nil || len(f.decl.value_loops) == 0 || f.specialization != nil || !rules_run_in_a_build() do return
	asked := false
	for loop in f.decl.value_loops do asked = asked || loop.eval != ""
	if !asked || len(slots) != len(f.params) || len(f.decl.args) != len(f.params) do return
	leaves := make([dynamic]string)
	for p, i in f.params {
		if !p.comptime do continue
		if slots[i] == nil do return // a default, which the function made for everyone has
		leaf, written := rule_leaf(f.decl.args[i].type, slots[i])
		if !written do return // passed on from the caller's own parameter, which only the caller's caller wrote out
		append(&leaves, leaf)
	}
	append(&comptime_uses, Comptime_Use{e, f, leaves[:], c.file})
}

// A literal default of a `comptime` parameter whose type is of the function's own type parameters, put in a call that leaves it out as if it was
// written there. So its rule is asked in the build for the type it is at that call, as `xml.Format<F>`'s is for each field's `F`. The declaration's
// own copy can't be asked, as no `F` is known there, and would be asked when the program runs, at every call.
@(private = "file")
default_written_out :: proc(e: ^Expr, f: ^Fn_Info, params: []Param_Info, slots: []^Expr) {
	if f.decl == nil || len(f.tparams) == 0 || len(f.decl.args) != len(params) || len(f.params) != len(params) do return
	mentions_param :: proc(t: ^Type) -> bool {
		t := prune(t)
		if t == nil do return false
		if t.kind == .Param do return true
		for a in t.args do if mentions_param(a) do return true
		return false
	}
	for p, i in params {
		if !p.comptime || slots[i] != nil || !mentions_param(f.params[i].type) do continue
		d := f.decl.args[i].default
		if d == nil do continue
		// The declaration's copy may have been made its type's value already, around the literal.
		if call, is_call := d.v.(Call); is_call && len(call.args) == 1 {
			if _, is_conversion := d.res.(Res_Conversion); is_conversion do d = call.args[0].value
		}
		#partial switch v in d.v {
		case String_Lit:
			if len(v.parts) != 0 do continue
		case Int_Lit, Float_Lit, Bool_Lit:
		case:
			continue
		}
		written := new_clone(d^)
		written.pos, written.end = e.pos, e.end
		slots[i] = written
	}
}

no_order_message :: proc(t: ^Type) -> string {
	return fmt.tprintf("`sortedBy` needs a key that has an order, and `%s` doesn't", type_name(t))
}

// The method that orders a type, if it has one of the right shape.
order_method :: proc(t: ^Type) -> ^Fn_Info {
	t := prune(t)
	if t.kind != .Named && t.kind != .Variant do return nil
	f, ok := t.info.methods["compare"]
	if !ok || !f.has_self || len(f.params) != 1 do return nil
	// `fn Boxed.compare<T: Ord>` asks more of its type's `T` for this method alone, so a `Boxed<int>` has an order and a `Boxed<bool>` doesn't, as a tuple
	// has one when what's in it does. A parameter that's the method's own is another thing, which nothing here could say what it is.
	for p in f.tparams {
		at, refines := slice.linear_search(f.owner_params, p)
		if !refines do return nil
		if at >= len(t.args) || at >= len(t.info.params) do continue
		for b in type_constraints(p) {
			if satisfies(t.args[at], subst(b, f.owner_params, t.args)) != "" do return nil
		}
	}
	other := prune(f.params[0].type)
	ret := prune(fn_return(f, f.decl.pos, f.decl.end))
	if other.kind != .Named || other.info != t.info || ret == nil || ret.kind != .Prim || ret.prim != .Int do return nil
	return f
}

// Whether `<` and `sortedBy` make sense for a type: what `Ord` is. A `T` has one if it's bound by `Ord` or `Arithmetic`.
has_order :: proc(t: ^Type) -> bool {
	t := prune(t)
	#partial switch t.kind {
	case .Poison, .Var:
		return true
	case .Param:
		return bound_of(t, ord_info) != nil || bound_of(t, arithmetic_info) != nil
	case .Prim:
		return t.prim != .Bool
	case .Named, .Variant:
		if t.info.is_tuple {
			for a in t.args {
				if !has_order(a) do return false
			}
			return true
		}
		if order_method(t) != nil do return true
		return t.info.kind == .Distinct && t.info.base != nil && has_order(subst(t.info.base, t.info.params, t.args))
	}
	return false
}

// Without ownership, a mutable object can't be safely handed to another task, so messages have to be immutable.
@(private = "file")
check_channel_message :: proc(e: ^Expr) {
	at, end := call_place(e)
	res := e.res.(Res_Call)
	if goes_to_another_core(res.f, res.slots) {
		// A `T` is checked again where it's known, in the code generator.
		for problem in crossing_problems(e, res.to, res.f.name) do report_crossing(c.file, problem)
		return
	}
	if res.f.owner.name == "SharedMap" || res.f.owner.name == "Atom" || res.f.owner.name == "Channel" {
		for t in res.to {
			if !holds_connection(t) do continue
			text, help := connection_problem(res.f.owner.name, t)
			error(at, end, text, help)
			return
		}
	}
	if res.f.owner.name == "SharedMap" {
		for t in res.to {
			if !is_shareable(t) do error(at, end, fmt.tprintf("a `SharedMap` can't hold `%s`, because it can change", type_name(t)), "Hold the immutable kind, as `Map` for `MutMap`, or `.freeze()` it. Its keys and values are shared, so they can't change.")
		}
		return
	}
	if is_library_cache(res.f.owner) {
		// Its key, its value and what its loads fail with, in that order.
		for t, i in res.to {
			if holds_connection(t) {
				text, help := connection_problem("Cache", t)
				error(at, end, text, help)
			} else if !is_shareable(t) && i == 2 {
				error(at, end, fmt.tprintf("a `Cache`'s loads can't fail with `%s`, because it can change", type_name(t)), "Use an error type that can't change. A load's error goes to every task that waited for it, on any core.")
			} else if !is_shareable(t) {
				error(at, end, fmt.tprintf("a `Cache` can't hold `%s`, because it can change", type_name(t)), "Hold the immutable kind, as `List` for `MutList`, or `.freeze()` it. Every task and core shares its keys and values, so they can't change.")
			}
		}
		return
	}
	if res.f.owner.name == "Weak" {
		c.uses_weak = true
		for t in res.to {
			if !is_object(t) do error(at, end, fmt.tprintf("a `Weak` can only refer to an object, and `%s` isn't one", type_name(t)), "Hold the value itself. A `Weak` refers to a record, a union with fields, a list, a map, a set, a string or a closure.")
		}
		return
	}
	if res.f.owner.name == "Pool" {
		// A pool lends only what `sl_sql.c` can close and check. A `T` is left until it's known.
		t := prune(res.to[0])
		if t.kind == .Named && (t.info.name == "Db" && is_sql_pkg(t.info.pkg) || t.info.database != nil) || t.kind == .Param || t.kind == .Poison do return
		error(at, end, fmt.tprintf("a `Pool` lends a database's connections, so its `open` has to make a `Db`, and this one makes `%s`", type_name(t)), "Give it what connects, as in `Pool.new(s, () => Db.connect(url))`, or `Db.open(path)` for SQLite.")
		return
	}
	for t in res.to {
		if is_shareable(t) do continue
		if res.f.owner.name == "Atom" {
			error(at, end, fmt.tprintf("an `Atom` can't hold `%s`, because it can change", type_name(t)), "Hold the immutable kind, as `Map` for `MutMap`, or `.freeze()` it. What it holds is shared and replaced whole, so it can't change.")
			continue
		}
		error(at, end, fmt.tprintf("a `Channel` can't carry `%s`, because it can change", type_name(t)), "Send a copy that can't change, such as `.freeze()` of a mutable collection. Messages cross between tasks.")
	}
}

// `import std/cache`'s `Cache`, whose keys and values are checked where one is made, as a `SharedMap`'s are: it holds them in one, and the error would otherwise
// be at a line of the library's.
@(private = "file")
is_library_cache :: proc(info: ^Named_Info) -> bool {
	return info != nil && info.name == "Cache" && info.pkg != nil && info.pkg.lib != nil && info.pkg.path == "cache"
}

// What's made once and held by reference, which a `Weak` can refer to. A type parameter is checked where it's known: see `check_instance`.
is_object :: proc(t: ^Type) -> bool {
	t := prune(t)
	#partial switch t.kind {
	case .Prim:
		return t.prim == .String
	case .Fn, .Param, .Poison:
		return true
	case .Named, .Variant:
		#partial switch t.info.kind {
		case .Distinct:
			return t.info.base != nil && is_object(subst(t.info.base, t.info.params, t.args))
		case .Record:
			return true
		case .Union:
			return t.info != option_info && t.info != result_info
		}
	}
	return false
}

// Takes what it can from the expected type, where they're the same generic type, without insisting.
hint :: proc(t, expected: ^Type) {
	t, x := prune(t), prune(expected)
	if t.kind == .Var && x.kind != .Var {
		if t.literal == .None do bind_var(t, x)
		return
	}
	if t.kind == .Named && x.kind == .Named && t.info == x.info && len(t.args) == len(x.args) {
		for a, i in t.args do hint(a, x.args[i])
	}
	// A `FieldPath` is the `Located` it's given as, so `f.under(@.items[i])` passed for a `Located<Page<Job>, T>` knows where `@.` starts.
	if t.kind == .Named && x.kind == .Named && t.info.is_prelude && x.info.is_prelude && t.info.name == "FieldPath" && x.info.name == "Located" && len(t.args) == 2 && len(x.args) == 2 {
		for a, i in t.args do hint(a, x.args[i])
	}
}

// What a call of a generic type's variant or conversion writes of its type's arguments, as `Id<int>(1)`, by position or by name, unified
// with `args`. Which were written, by position.
@(private = "file")
settle_type_args :: proc(v: Call, info: ^Named_Info, args: []^Type) -> (written: u64) {
	if len(v.type_args) == 0 do return
	in_scope := type_params_in_scope()
	type_arg_names := call_type_arg_names(v)
	for te, i in v.type_args {
		at := i
		if name := i < len(type_arg_names) ? type_arg_names[i].name : ""; name != "" {
			at = -1
			for p, j in info.params do if p.name == name do at = j
			if at < 0 {
				named := type_arg_names[i].pos
				error(named, named.offset + len(name), fmt.tprintf("`%s` has no type parameter called `%s`", info.name, name))
				continue
			}
		}
		if at >= len(args) {
			error(te.pos, te.end, fmt.tprintf("`%s` takes %d type argument%s, but this has %d", info.name, len(args), len(args) == 1 ? "" : "s", len(v.type_args)))
			break
		}
		unify(args[at], resolve_type(te, in_scope))
		if at < 64 do written |= 1 << u64(at)
	}
	return
}

@(private = "file")
check_variant_call :: proc(e: ^Expr, v: Call, info: ^Named_Info, index: int, expected: ^Type) -> ^Type {
	check_may_create(info, e.pos, e.end)
	variant := info.variants[index]
	args := fresh_vars(len(info.params))
	declared_error := false
	// `Result.Ok<Shape, Error>(...)`: what's written settles its type's arguments, by position or by name, as a function's does.
	if written := settle_type_args(v, info, args); info == result_info && written & 2 != 0 do declared_error = true
	if expected != nil {
		x := prune(expected)
		if (x.kind == .Named || x.kind == .Variant) && x.info == info {
			unify_args(args, x.args)
			// A written type has its error type as written; one worked out, such as a generic's `E` from another argument, holds it in an unknown.
			declared_error = declared_error || info == result_info && len(x.args) == 2 && x.args[1].kind != .Var
		}
	}
	// `Ok()` is a `Result<void>`.
	if info == result_info && len(variant.payload) == 1 && len(v.args) == 0 && variant.name == "Ok" {
		unify(args[0], t_void)
		e.res = new_res(Res_Variant_Call_Data{info, index, args, nil})
		return named_type(info, args)
	}
	if len(variant.fields) > 0 {
		error(e.pos, e.end, fmt.tprintf("`%s` has named fields, so it's written `%s {{ ... }}`", variant.name, variant.name))
		return t_poison
	}
	if len(variant.payload) == 0 {
		error(e.pos, e.end, fmt.tprintf("`%s` doesn't take a value", variant.name))
		return variant_or_named(info, args, index)
	}
	// `Ok(Port(raw))`, where `Port(raw)` is made of what's only known when the program runs, so it asks its rule and is the `Result` already.
	if info == result_info && variant.name == "Ok" && len(v.args) == 1 && v.args[0].name == "" && call_trailing(v) == nil {
		value := v.args[0].value
		got := check_expr(value, args[0])
		g, want := prune(got), prune(args[0])
		if asks_its_rule(value) && g.kind == .Named && g.info == result_info && want.kind == .Named && want.info != result_info {
			// Where an `Error` is wanted, leaving it out isn't all: its `Refusal` is declared, or made an `Error`, and which is the writer's to say.
			if refusal_for_error(got, named_type(result_info, args)) {
				text := written(value, "this")
				error(e.pos, e.end, fmt.tprintf("`%s` is a `Result` already, as its rule is checked when the program runs", text), fmt.tprintf("Leave out the `Ok(...)`. It fails with a `Refusal`: declare `Result<%s, Refusal>` to pass it on, or write `%s.context(\"doing what\")` to make an `Error` of it.", type_name(args[0]), text))
				return got
			}
			d := error(e.pos, e.end, fmt.tprintf("`%s` is a `Result` already, as its rule is checked when the program runs", written(value, "this")), "Leave out the `Ok(...)`.")
			if value.end <= len(checked_text()) do fixed(d, e.pos.offset, e.end, checked_text()[value.pos.offset:value.end])
			return got
		}
		coerce(got, args[0], value, "the argument `value`")
		slots := make([]^Expr, 1)
		slots[0] = value
		e.res = new_res(Res_Variant_Call_Data{info, index, args, slots})
		ask_type_bounds(e, info, args)
		return variant_or_named(info, args, index)
	}
	// `return Err(Denied { ... })` where only `NotFound` is declared is reported as a `try` would be, not as a mismatched argument called `value`.
	if info == result_info && variant.name == "Err" && len(v.args) == 1 && v.args[0].name == "" && call_trailing(v) == nil && prune(args[1]).kind != .Var {
		value := v.args[0].value
		want := args[1]
		got := check_expr(value, want)
		if !lift(value, got, want) && !assignable(got, want) && !wrap_named_fn(value, got, want) && prune(got).kind != .Poison {
			if declared_error {
				ok := prune(args[0])
				wider := error_set_text(want, got)
				help := ok.kind == .Var ? fmt.tprintf("Widen the error type to `%s`.", wider) : fmt.tprintf("Widen the error type to `Result<%s, %s>`.", type_name(ok), wider)
				if w := prune(want); w.kind == .Named && w.info == error_info do help = "Make it an `Error` that says what went wrong: `Err(Error(\"...\"))`, or widen the error type."
				error(value.pos, value.end, fmt.tprintf("this `Err` holds `%s`, but only `%s` is declared here", type_name(got), type_name(want)), help)
			} else {
				help := fmt.tprintf("Convert one with `.mapErr(...)`, or write the error type both should have. `%s` was inferred from what came before.", type_name(want))
				error(value.pos, value.end, fmt.tprintf("this `Err` holds `%s`, but `%s` is expected here", type_name(got), type_name(want)), help)
			}
		}
		slots := make([]^Expr, 1)
		slots[0] = value
		e.res = new_res(Res_Variant_Call_Data{info, index, args, slots})
		ask_type_bounds(e, info, args)
		return variant_or_named(info, args, index)
	}
	params := make([]Param_Info, len(variant.payload), context.temp_allocator)
	for p, i in variant.payload {
		params[i] = Param_Info {
			name = "value",
			type = subst(p, info.params, args),
		}
	}
	slots := bind_arguments(e, v, params, variant.name)
	e.res = new_res(Res_Variant_Call_Data{info, index, args, slots})
	ask_type_bounds(e, info, args)
	return variant_or_named(info, args, index)
}

// `x.value`, or `x.years` for a type that names what it holds, with brackets if `x` needs them to read as one value.
@(private = "file")
held_text :: proc(e: ^Expr, info: ^Named_Info) -> string {
	name := held_name(info.type_decl)
	#partial switch _ in e.v {
	case Ident, Field_Expr, Call, Index_Expr, Dot_Name, String_Lit, List_Lit:
		return fmt.tprintf("%s.%s", written(e), name)
	}
	return fmt.tprintf("(%s).%s", written(e), name)
}

// `Email(raw)` and `OrderId(1)` make a type of one value, and `i32(x)` converts a number.
@(private = "file")
check_conversion :: proc(e: ^Expr, v: Call, info: ^Named_Info) -> ^Type {
	// An alias is called as its target, so `Owner(1)` makes the `UserId` it's another name for.
	if info.type_decl != nil && info.type_decl.kind == .Alias {
		if info.resolving do return t_poison
		info.resolving = true
		saved_pkg, saved_file := enter_package(info.pkg)
		target := prune(resolve_type(info.type_decl.target, info.params, true))
		c.pkg, c.file = saved_pkg, saved_file
		info.resolving = false
		if (target.kind == .Named || target.kind == .Prim) && target.info != nil do return check_conversion(e, v, target.info)
		if target.kind != .Poison do error(e.pos, e.end, fmt.tprintf("`%s` is another name for `%s`, which isn't made by calling it", info.name, type_name(target)))
		check_args_alone(v)
		return t_poison
	}
	if info.is_prelude && info.name == "Duration" && !c.in_prelude {
		// It holds nanoseconds, which `Duration(5)` doesn't say.
		d := error(e.pos, e.end, "`Duration(...)` doesn't say which unit it's in", "Write `Duration.nanos(...)`, or `Duration.millis`, `seconds`, `minutes` or `hours`.")
		fixed(d, v.callee.pos.offset, v.callee.end, "Duration.nanos")
		for arg in v.args do check_expr(arg.value, t_int)
		return named_type(info, nil)
	}
	if call_trailing(v) != nil {
		error(call_trailing(v).pos, call_trailing(v).pos.offset + 1, fmt.tprintf("`%s(...)` is a conversion, so it doesn't take a block", info.name))
		return t_poison
	}
	if len(v.args) != 1 {
		error(e.pos, e.end, fmt.tprintf("`%s(...)` takes one value", info.name))
		return t_poison
	}
	value := v.args[0].value
	if info.kind == .Prim {
		target := info.self_type
		is_number :: proc(t: ^Type) -> bool {return t.kind == .Prim && (is_int_prim(t.prim) || is_float_prim(t.prim))}
		// A literal written here takes the target's type if it can, as in `i8(100)`. A variable has its own type,
		// which a conversion mustn't change: in `u8(big)`, `big` stays an `int` and the conversion checks it fits.
		_, is_literal := value.v.(Int_Lit)
		if !is_literal {
			_, is_literal = value.v.(Float_Lit)
		}
		t := prune(check_expr(value, is_literal ? target : nil))
		if t.kind == .Poison do return target
		if t.kind == .Var && t.literal != .None && !(is_literal && unify(t, target)) {
			unify(t, t.literal == .Int ? t_int : t_float)
		} else if t.kind == .Var {
			unify(t, target)
		}
		pruned := prune(t)
		switch {
		// `Decimal(n)` of an integer is exact, and `Decimal(12.50)` is the number written out. `int(d)` drops the fraction, as `int(2.7)` does.
		case is_decimal(target) && (pruned.kind == .Prim && is_int_prim(pruned.prim) || is_literal && is_decimal(pruned)):
		case is_decimal(pruned) && is_number(target):
		case is_decimal(target) && is_float_prim_type(pruned):
			error(e.pos, e.end, fmt.tprintf("a `float` isn't exact, so `%s(...)` doesn't take one", decimal_name_here()), fmt.tprintf("Use `%s.fromFloat(x)`, which gives the shortest number that reads back as the float, or `None` for NaN and the infinities.", decimal_name_here()))
		case is_number(pruned) && is_number(target):
		case types_equal(pruned, target):
			// Only numbers convert, and this is already what it would be.
			diagnostic := error(e.pos, e.end, fmt.tprintf("this is a `%s` already, so `%s(...)` has nothing to do", info.name, info.name), fmt.tprintf("Write `%s`.", written(value, "it")))
			if written(value, "") != "" do fixed(diagnostic, e.pos.offset, e.end, written(value))
		case pruned.kind == .Named && pruned.info == bytes_info && !c.in_prelude:
			error(value.pos, value.end, "`Bytes` might not be text, so they can't just become a `string`", "Use `.toText()`, which says whether they are, or `.toTextLossy()`, which replaces what isn't.")
		case pruned.kind == .Named && pruned.info.kind == .Distinct && pruned.info.base != nil && is_number(target) && is_number(prune(subst(pruned.info.base, pruned.info.params, pruned.args))):
			error(value.pos, value.end, fmt.tprintf("`%s` isn't a number, so it can't be converted to `%s`", type_name(pruned), info.name), fmt.tprintf("Write `%s(%s)`, which converts what it holds.", info.name, held_text(value, pruned.info)))
		case pruned.kind == .Prim && pruned.prim == .Char:
			error(value.pos, value.end, fmt.tprintf("`Char` can't be converted to `%s`", info.name), "Use `.code()` for its number, or `\"${c}\"` for text.")
		case target.prim == .Char:
			error(value.pos, value.end, fmt.tprintf("`%s` can't be converted to `Char`", type_name(t)), "Use `Char.fromCode(n)`, which says whether that's a character, or `.charAt(at)` to take one from a string.")
		case:
			error(value.pos, value.end, fmt.tprintf("`%s` can't be converted to `%s`", type_name(t), info.name))
		}
		e.res = new_res(Res_Conversion_Data{info, nil})
		return target
	}
	if info.kind != .Distinct {
		help := info.kind == .Record ? fmt.tprintf("Write `%s {{ ... }}`.", info.name) : ""
		if _, made := info.methods["new"]; made do help = fmt.tprintf("Write `%s.new(...)`.", info.name)
		error(e.pos, e.end, fmt.tprintf("`%s` isn't made by calling it", info.name), help)
		return t_poison
	}
	check_may_create(info, e.pos, e.end)
	if arg := v.args[0]; arg.name != "" {
		// What it holds may have a name to read it by, but it's still made from the value alone, as there's only one.
		d := error(arg.pos, arg.pos.offset + len(arg.name), fmt.tprintf("`%s(...)` takes what it holds without a name", info.name), fmt.tprintf("Write `%s(%s)`.", info.name, written(value, "...")))
		fixed(d, arg.pos.offset, value.pos.offset, "")
	}
	args := fresh_vars(len(info.params))
	settle_type_args(v, info, args)
	base := subst(info.base, info.params, args)
	t := check_expr(value, base)
	coerce(t, base, value, info.name, label_format = "`%s(...)`")
	e.res = new_res(Res_Conversion_Data{info, args})
	ask_type_bounds(e, info, args)
	if !v.unchecked && rule_of(info) != nil && !rule_skipped() {
		if !rule_inputs_written(info, value, nil) {
			(&e.v.(Call)).asks = true
			return asked(named_type(info, args))
		}
		append(&c.rule_uses, Rule_Use{e, info, c.in_constant})
	}
	return named_type(info, args)
}

// `Age(n)`, `Span { ... }` or `span with { ... }` that asks its rule when the program runs, and gives a `Result`.
asks_its_rule :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Call:
		return v.asks
	case Record_Lit:
		return v.asks
	case With_Expr:
		return v.asks
	}
	return false
}

// A generated decoder, or a change's `applyTo`, asks a rule itself, where it can say whose fault breaking it is, and so makes the value as it is.
rule_skipped :: proc() -> bool {
	return c.in_fn != nil && c.in_fn.decl != nil && c.in_fn.decl.is_generated && asks_rules_itself(c.in_fn.decl.name)
}

// The generated functions that make a value and then ask its rule themselves, to report what's wrong rather than panic or give a `Result`,
// and a view's `$into`, which makes again what a reader made of the view and has already asked about.
asks_rules_itself :: proc(name: string) -> bool {
	switch name {
	case "$unmarshal", "$readJson", "$readJsonSpelled", "$unmarshalInto", "$readJsonInto", "$readJsonSpelledInto", "$applyTo", "$build", "$into":
		return true
	}
	// What a build asks a rule with makes the value first, and the rule is what it's about to ask.
	return strings.has_prefix(name, "$ruleRun_")
}

// Whether all a value's rule reads of it is written out, so that the rule can be asked in a build and what's made is the type itself. Otherwise
// it's asked when the program runs, and what's made is a `Result`. This goes by what's written, not by what the rule says, so a value's type
// never depends on the order the checker reaches things in. A record's rule that only reads some of its fields needs only those.
rule_inputs_written :: proc(info: ^Named_Info, self: ^Expr, fields: []Record_Field) -> bool {
	d := info.type_decl
	if self != nil {
		_, ok := rule_leaf(d.target, self)
		return ok || written_out(self)
	}
	reads, simple := rule_reads(d)
	for declared in d.fields {
		if simple && !slice.contains(reads, declared.name) do continue
		value: ^Expr
		for f in fields do if f.name == declared.name do value = f.value
		if value == nil do return false
		if _, ok := rule_leaf(declared.type, value); !ok && !written_out(value) do return false
	}
	return true
}

// Whether a value is written out in the program: literals, a variant, a constant, a `comptime` parameter, and what's made of only those.
written_out :: proc(e: ^Expr, depth := 0) -> bool {
	if e == nil || depth > 32 do return false
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit, Dot_Name:
		return true
	case String_Lit:
		return len(v.parts) == 0
	case Unary:
		return written_out(v.value, depth + 1)
	case Binary:
		return written_out(v.left, depth + 1) && written_out(v.right, depth + 1)
	case Ident, Field_Expr:
		#partial switch res in e.res {
		case Res_Unit:
			return true
		case Res_Const:
			return res.binding.const_value != nil && written_out(res.binding.const_value, depth + 1)
		case Res_Local:
			return res.binding.written_out
		}
	case Call:
		#partial switch res in e.res {
		case Res_Variant_Call:
			for arg in v.args do if !written_out(arg.value, depth + 1) do return false
			return true
		case Res_Conversion:
			return !v.asks && len(v.args) == 1 && written_out(v.args[0].value, depth + 1)
		}
	case Record_Lit:
		if v.asks do return false
		for f in v.fields do if !written_out(f.value, depth + 1) do return false
		return true
	case List_Lit:
		for item in v.items do if !written_out(item, depth + 1) do return false
		return true
	}
	return false
}

type_params_in_scope :: proc() -> []^Type {
	return c.type_params
}

@(private = "file")
check_call :: proc(e: ^Expr, v: Call, expected: ^Type) -> ^Type {
	if v.html_place != .None do return check_html_part(e, v)
	if callee, is_field := v.callee.v.(Field_Expr); is_field {
		if b := comptime_binding_of(callee.base); b != nil do return comptime_call(e, v, callee, b, expected)
	}
	#partial switch callee in v.callee.v {
	case Ident:
		// `use(db)` is a call of `db`, and goes by that name even after a `let db` has been made from it.
		if v.fixture_use {
			if f, ok := fn_in_scope(callee.name, v.callee.pos, v.callee.end); ok do return check_fn_call(e, v, f, nil, expected, callee.name)
		}
		if callee.name == "use" && lookup("use") == nil && c.body.test_code && len(v.args) == 1 {
			if _, is_function := fn_in_scope("use", v.callee.pos, v.callee.end); !is_function {
				c.fixtures_used = true
				call := v
				call.callee = v.args[0].value
				call.args = nil
				call.fixture_use = true
				e.v = call
				return check_call(e, call, expected)
			}
		}
		if lookup(callee.name) == nil {
			if f, ok := fn_in_scope(callee.name, v.callee.pos, v.callee.end); ok {
				return check_fn_call(e, v, f, nil, expected, callee.name)
			}
			if info, index, ok := global_variant(callee.name); ok {
				return check_variant_call(e, v, info, index, expected)
			}
			if info, ok := type_named_by(v.callee); ok {
				return check_conversion(e, v, info)
			}
		}
	case Dot_Name:
		x := prune(expected) if expected != nil else nil
		if x != nil && x.kind == .Poison {
			for arg in v.args do check_expr(arg.value, nil)
			return t_poison
		}
		if x == nil || (x.kind != .Named && x.kind != .Variant) {
			error(v.callee.pos, v.callee.end, fmt.tprintf("`.%s(...)` needs a known type here", callee.name), fmt.tprintf("Write the type too, as in `%s.%s(...)`.", variant_owner(callee.name) != "" ? variant_owner(callee.name) : "Shape", callee.name))
			return t_poison
		}
		for variant, i in x.info.variants {
			if variant.name == callee.name do return check_variant_call(e, v, x.info, i, expected)
		}
		report_no_variant(v.callee.pos, v.callee.end, x.info, callee.name)
		return t_poison
	case Field_Expr:
		if pkg := package_named_by(callee.base); pkg != nil {
			if !hidden_member(pkg, callee.name, callee.name_pos, callee.name_end) {
				if f, ok := pkg.fns[callee.name]; ok && f.decl.is_pub do return check_fn_call(e, v, f, nil, expected, fmt.tprintf("%s.%s", pkg.name, callee.name))
				if info, ok := pkg.types[callee.name]; ok && info.is_pub do return check_conversion(e, v, info)
			}
			report_no_member(pkg, callee.name, callee.name_pos, callee.name_end)
			check_args_alone(v)
			return t_poison
		}
		if info, is_type := type_named_by(callee.base); is_type {
			_ = args_before_dot(callee, is_call = true)
			return check_static_call(e, v, through_alias(info), callee, expected)
		}
		// `T.make(...)` in what a template was made into, as in a `has make` arm, is the function of the type `T` turned out to be.
		if t := param_made_into(callee.base); t != nil {
			return check_static_call(e, v, t.info, callee, expected, t.args, through_param = true)
		}
		return check_method_call(e, v, callee, expected)
	}

	// Calling a value.
	previous := c.invoking
	c.invoking = v.callee
	t := prune(check_expr(v.callee, nil))
	c.invoking = previous
	if t.kind == .Poison {
		check_args_alone(v)
		return t_poison
	}
	if t.kind != .Fn {
		error(v.callee.pos, v.callee.end, fmt.tprintf("`%s` can't be called", type_name(t)))
		return t_poison
	}
	params := make([]Param_Info, len(t.params), context.temp_allocator)
	for p, i in t.params {
		params[i] = Param_Info {
			name = fmt.tprintf("argument %d", i + 1),
			type = p,
		}
	}
	// A function's type has no parameter names, so a name says nothing, and the call is read on by position.
	call := v
	for arg in v.args {
		if arg.name == "" do continue
		parts := make([dynamic]string, context.temp_allocator)
		for a in v.args do append(&parts, written(a.value, "..."))
		error(arg.pos, arg.eq_end > 0 ? arg.eq_end : arg.pos.offset + len(arg.name), fmt.tprintf("`%s` is a function value, which takes its arguments by position, as a function's type has no parameter names", written(v.callee, "this")), fmt.tprintf("Write `%s(%s)`, in the order of `%s`.", written(v.callee, "f"), strings.join(parts[:], ", ", context.temp_allocator), type_name(t)))
		args := slice.clone(v.args, context.temp_allocator)
		for &a in args do a.name = ""
		call.args = args
		break
	}
	label := written(v.callee, "")
	if label == "" do label = type_name(t) // a function value has no name of its own, so it's named as written, or by its type
	slots := bind_arguments(e, call, params, label)
	e.res = new_res(Res_Value_Call_Data{slots})
	return t.ret
}

@(private = "file")
check_static_call :: proc(e: ^Expr, v: Call, info: ^Named_Info, callee: Field_Expr, expected: ^Type, given_args: []^Type = nil, through_param := false) -> ^Type {
	for variant, i in info.variants {
		if variant.name == callee.name do return check_variant_call(e, v, info, i, expected)
	}
	m, ok := info.methods[callee.name]
	if !ok {
		if is_completing(callee.name) {
			complete_statics(info)
			return t_poison
		}
		if !report_renamed_static(info, callee.name, callee.name_pos, callee.name_end) do error(callee.name_pos, callee.name_end, fmt.tprintf("`%s` has no variant or function called `%s`", info.name, callee.name), no_static_help(info, callee.name))
		check_args_alone(v)
		return t_poison
	}
	if m.has_self {
		error(callee.name_pos, callee.name_end, fmt.tprintf("`%s` is a method, so it's called on a value of `%s`", callee.name, info.name), fmt.tprintf("Write `value.%s(...)`, where `value` is a `%s`.", callee.name, info.name))
		return t_poison
	}
	check_fn_is_visible(m, callee.name_pos, callee.name_end, info)
	owner_args := given_args
	if !through_param || len(owner_args) != len(info.params) {
		owner_args = fresh_vars(len(info.params))
		for a in owner_args do a.widens = true
	}
	return check_fn_call(e, v, m, owner_args, expected, fmt.tprintf("%s.%s", info.name, callee.name))
}

// The named type a template's parameter, written where a value's name goes, stands for in one of its instances: `T` in `T.make(...)`.
@(private = "file")
param_made_into :: proc(e: ^Expr) -> ^Type {
	name, is_ident := e.v.(Ident)
	if !is_ident || lookup(name.name) != nil || c.in_fn == nil || c.in_fn.specialization == nil do return nil
	for p in c.type_params {
		if p.name != name.name do continue
		t := prune(p)
		return t if t.kind == .Named || t.kind == .Prim && t.info != nil else nil
	}
	return nil
}

@(private = "file")
check_method_call :: proc(e: ^Expr, v: Call, callee: Field_Expr, expected: ^Type) -> ^Type {
	c.template_read = callee.base
	saved_held := c.held_read
	if own_in_rule(callee.base, callee.name) do c.held_read = callee.base
	base := prune(check_expr(callee.base, nil))
	c.held_read = saved_held
	if base.kind == .Poison {
		check_args_alone(v)
		return t_poison
	}
	// A literal with nothing to say otherwise is an `int` or a `float`.
	if base.kind == .Var && base.literal != .None {
		unify(base, base.literal == .Int ? t_int : t_float)
		base = prune(base)
	}

	receiver := base
	optional := field_optional(callee)
	if base.kind == .Named && base.info == option_info && (field_optional(callee) || chain_is_optional(callee.base)) {
		receiver = prune(base.args[0])
		optional = true
		if receiver.kind == .Var && receiver.literal != .None {
			unify(receiver, receiver.literal == .Int ? t_int : t_float)
			receiver = prune(receiver)
		}
	} else if field_optional(callee) {
		error(callee.name_pos, callee.name_end, fmt.tprintf("`?.` is for optional values, but `%s` is never empty", type_name(base)), base.kind == .Named && base.info == result_info ? "Write `.ok()?.` here, as `.ok()` makes a `Result` optional." : "Use `.` here.")
	}

	// Anything `${value}` can show has a `toString`, which is that interpolation. Reaching into a `T?` or a `Result` needs saying what to do without a value.
	if callee.name == "toString" && len(v.args) == 0 && call_trailing(v) == nil && !optional && shows_itself(receiver) {
		segments := make([]string, 2)
		parts := make([]^Expr, 1)
		parts[0] = callee.base
		append(&c.rewrites, Rewrite{e, e^})
		e.v = String_Lit{segments = segments, parts = parts}
		return t_string
	}

	// `a?.toString()` is the same when there's a value, and `None` when there isn't.
	if callee.name == "toString" && len(v.args) == 0 && call_trailing(v) == nil && optional && shows_itself(receiver) {
		shown := check_fn_call(e, v, option_info.methods["showInside"], base.args, nil, callee.name)
		if call, is_call := e.res.(Res_Call); is_call do call.receiver = callee.base
		return shown
	}

	result: ^Type
	#partial switch receiver.kind {
	case .Var:
		error(callee.name_pos, callee.name_end, fmt.tprintf("the type here isn't known yet, so `%s` can't be looked up", callee.name), "Write the type where this value is declared.")
		return t_poison
	case .Prim, .Named, .Variant:
		m, ok := receiver.info.methods[callee.name]
		if !ok && receiver.kind == .Named do m, ok = database_method(receiver.info, callee.name)
		if !ok && strings.has_prefix(callee.name, "$sql_") {
			query_not_on(callee.base, receiver, callee.name)
			check_args_alone(v)
			return t_poison
		}
		if ok && m.has_self {
			check_fn_is_visible(m, callee.name_pos, callee.name_end, receiver.info)
			args := receiver.args
			if receiver.kind == .Prim do args = nil
			result = check_fn_call(e, v, m, args, optional ? nil : expected, callee.name)
			if call, is_call := e.res.(Res_Call); is_call do call.receiver = callee.base
		} else if f, has_field := find_field(receiver, callee.name); has_field && prune(f.type).kind == .Fn {
			check_field_is_visible(receiver, callee.name, callee.name_pos, callee.name_end)
			fn_type := prune(f.type)
			v.callee.type = fn_type // the code generator calls through it
			params := make([]Param_Info, len(fn_type.params), context.temp_allocator)
			for p, i in fn_type.params {
				params[i] = Param_Info {
					name = fmt.tprintf("argument %d", i + 1),
					type = p,
				}
			}
			slots := bind_arguments(e, v, params, callee.name)
			e.res = new_res(Res_Value_Call_Data{slots})
			result = fn_type.ret
		} else if ok {
			error(callee.name_pos, callee.name_end, fmt.tprintf("`%s` is a function of `%s`, so it's called as `%s.%s(...)`", callee.name, receiver.info.name, receiver.info.name, callee.name))
			return t_poison
		} else if _, is_field := find_field(receiver, callee.name); is_field {
			// `s.length()`
			// Found by its type, so `sloppy fix` moves a program onto a method that became a field, as `Error.message`, and leaves another type's be.
			bare := len(v.args) == 0 && call_trailing(v) == nil
			d := error(callee.name_pos, callee.name_end, fmt.tprintf("`%s` is a field, so it has no parentheses", callee.name), fmt.tprintf("Write `%s%s%s`.%s", written(callee.base, "value"), field_optional(callee) ? "?." : ".", callee.name, bare ? " `sloppy fix` takes them off every one." : ""))
			if bare do fixed(d, callee.name_end, e.end, "")
			check_args_alone(v)
			return t_poison
		} else if optional && !field_optional(callee) && (callee.name == "isSome" || callee.name == "isNone") && len(v.args) == 0 && call_trailing(v) == nil {
			// `a?.b.isSome()`: `?.` carries on to the end of the chain, so this asks what's inside `b`, not whether `a?.b` is there.
			chain := written(callee.base, "")
			compare := callee.name == "isSome" ? "!=" : "=="
			d := error(callee.name_pos, callee.name_end, fmt.tprintf("`?.` carries on to the end of the chain, so `.%s()` here asks the `%s` inside, not whether `%s` is there", callee.name, type_name(receiver), chain != "" ? chain : "the chain"), chain != "" ? fmt.tprintf("Write `%s %s None`.", chain, compare) : fmt.tprintf("Compare the chain with `None`: `%s None`.", compare))
			if chain != "" do fixed(d, e.pos.offset, e.end, fmt.tprintf("(%s %s None)", chain, compare))
			return t_poison
		} else {
			missing_field(e, receiver, callee.name, callee.name_pos, callee.name_end)
			check_args_alone(v)
			return t_poison
		}
	case .Param:
		// A `T`'s methods are its bounds', and each instance calls its own type's directly. Two bounds with a method of the same name agree
		// on it, or were already reported where written as unable to go together, so the first that has it will do.
		bound: ^Type
		m: ^Fn_Info
		for b in type_constraints(receiver) {
			b := prune(b)
			if b.kind != .Named do continue
			if found, ok := b.info.methods[callee.name]; ok && found.has_self {
				bound, m = b, found
				break
			}
		}
		if m == nil && receiver.is_self {
			check_args_alone(v)
			not_through_interface(receiver, callee.name, callee.name_pos, callee.name_end, true)
			return t_poison
		}
		if m == nil {
			check_args_alone(v)
			message := fmt.tprintf("`%s` has no method `%s` here", receiver.name, callee.name)
			iface := interface_with(callee.name)
			if iface != nil && iface.kind == .Interface && bound_of(receiver, iface) == nil {
				unbounded(callee.name_pos, callee.name_end, receiver, message, iface.name)
			} else if len(type_constraints(receiver)) == 1 {
				only := type_constraints(receiver)[0]
				error(callee.name_pos, callee.name_end, message, fmt.tprintf("A `%s` has what `%s` gives, and `%s` has no `%s`.", receiver.name, bound_name(only), bound_name(only), callee.name))
			} else if len(type_constraints(receiver)) > 1 {
				error(callee.name_pos, callee.name_end, message, fmt.tprintf("A `%s` has what `%s` give, and none of them has `%s`.", receiver.name, bounds_name(receiver), callee.name))
			} else {
				error(callee.name_pos, callee.name_end, message, fmt.tprintf("Give `%s` a bound that has the method: `interface Named {{ fn %s(self) }}` and `<%s: Named>`.", receiver.name, callee.name, receiver.name))
			}
			return t_poison
		}
		result = check_fn_call(e, v, m, bound.args, optional ? nil : expected, callee.name)
		if call, is_call := e.res.(Res_Call); is_call do call.receiver = callee.base
	case:
		missing_field(e, receiver, callee.name, callee.name_pos, callee.name_end)
		check_args_alone(v)
		return t_poison
	}

	if optional {
		inner := prune(result)
		if inner.kind == .Named && inner.info == option_info do return inner
		if inner.kind == .Void do return t_void
		return option_of(result)
	}
	return result
}

@(private = "file")
shows_itself :: proc(t: ^Type) -> bool {
	#partial switch t.kind {
	case .Prim, .Param, .Set:
		return t.kind != .Prim || "toString" not_in t.info.methods
	case .Named, .Variant:
		return t.info != option_info && t.info != result_info && "toString" not_in t.info.methods
	}
	return false
}

@(private = "file")
Record_Target :: struct {
	name:     string,
	fields:   []Field,
	info:     ^Named_Info,
	args:     []^Type,
	variant:  int, // -1 for a plain record
	asks:     bool, // its rule is asked when the program runs, so what's made is a `Result`
}

@(private = "file")
record_target :: proc(e: ^Expr, target: ^Expr, expected: ^Type) -> (Record_Target, bool) {
	out := Record_Target {
		variant = -1,
	}
	switch_variant :: proc(out: ^Record_Target, info: ^Named_Info, args: []^Type, name: string) -> bool {
		for variant, i in info.variants {
			if variant.name == name {
				out.info, out.args, out.variant, out.name = info, args, i, fmt.tprintf("%s.%s", info.name, name)
				out.fields = variant.fields
				return true
			}
		}
		return false
	}

	#partial switch v in target.v {
	case Dot_Name:
		x := prune(expected) if expected != nil else nil
		if x == nil || (x.kind != .Named && x.kind != .Variant) {
			// What it's given to has a type that was wrong, which has been said.
			if x != nil && x.kind == .Poison do return out, false
			name := v.name == "" ? "{ ... }" : v.name
			error(target.pos, target.end, fmt.tprintf("`.%s` needs a known type here", name), "Write the type too, as in `Order.Draft { ... }`.")
			return out, false
		}
		if v.name == "" {
			if x.info.kind != .Record {
				error(target.pos, target.end, fmt.tprintf("`.{{ ... }}` makes a record, but `%s` is expected", type_name(x)))
				return out, false
			}
			out.info, out.args, out.name, out.fields = x.info, x.args, x.info.name, x.info.fields
			return out, true
		}
		check_may_create(x.info, target.pos, target.end)
		if switch_variant(&out, x.info, x.args, v.name) do return out, true
		report_no_variant(target.pos, target.end, x.info, v.name)
		return out, false
	case Ident:
		info, ok := type_in_scope(v.name, target.pos, target.end)
		if !ok {
			if _, is_fn := fn_in_scope(v.name, target.pos, target.end, true); is_fn {
				error(target.pos, target.end, fmt.tprintf("`%s` is a function, so its block goes after parentheses", v.name), fmt.tprintf("Write `%s() {{ ... }}`.", v.name))
				return out, false
			}
			if from_failed_import(v.name, target.pos.offset) do return out, false
			names := make([dynamic]string, context.temp_allocator)
			names_in_scope(&names, .Type, target.pos.offset)
			help := engine_hint(v.name)
			if help == "" do help = import_hint(v.name, target.pos.offset, types_only = true)
			if close := closest_name(v.name, names[:]); close != "" && help == "" do help = fmt.tprintf("Did you mean `%s`?", close)
			import_fix(error(target.pos, target.end, fmt.tprintf("there's no type called `%s`", v.name), help), v.name, target.pos.offset, types_only = true)
			return out, false
		}
		return plain_record_target(target, info, v.name, &out)
	case Field_Expr:
		// `ui.Point { ... }`
		if pkg := package_named_by(v.base); pkg != nil {
			info, ok := pkg.types[v.name]
			if !ok || !info.is_pub || hidden_member(pkg, v.name, v.name_pos, v.name_end) {
				report_no_member(pkg, v.name, v.name_pos, v.name_end)
				return out, false
			}
			return plain_record_target(target, info, fmt.tprintf("%s.%s", pkg.name, v.name), &out)
		}
		if info := namespaced_by(target); info != nil do return plain_record_target(target, info, info.name, &out)
		info, ok := type_named_by(v.base)
		if !ok {
			if base, is_ident := v.base.v.(Ident); is_ident {
				error(v.base.pos, v.base.end, fmt.tprintf("there's no type called `%s`", base.name))
			} else {
				error(target.pos, target.end, "this isn't a type")
			}
			return out, false
		}
		args := fresh_vars(len(info.params))
		if t := alias_target(info); t != nil && t.kind == .Named do info, args = t.info, t.args
		check_may_create(info, target.pos, target.end)
		if switch_variant(&out, info, args, v.name) do return out, true
		report_no_variant(v.name_pos, v.name_end, info, v.name)
		return out, false
	}
	error(target.pos, target.end, "this isn't a type")
	return out, false
}

// An alias's target, as the type of a literal written with the alias's name, with the alias's own type parameters left to be inferred from the
// fields: `alias Pair<T> = Duo<T, T>` makes `Pair { a: 1, b: 2 }` a `Duo<int, int>`. Nil if it isn't an alias.
@(private = "file")
alias_target :: proc(info: ^Named_Info) -> ^Type {
	if info.type_decl == nil || info.type_decl.kind != .Alias do return nil
	if same := prelude_alias(info.type_decl); same != nil do return named_type(same, fresh_vars(len(same.params)))
	if info.resolving do return nil
	return prune(subst(resolve_named_quietly(info), info.params, fresh_vars(len(info.params))))
}

@(private = "file")
plain_record_target :: proc(target: ^Expr, info: ^Named_Info, written: string, out: ^Record_Target) -> (Record_Target, bool) {
	info := info
	args := fresh_vars(len(info.params))
	if t := alias_target(info); t != nil {
		#partial switch t.kind {
		case .Named:
			info, args = t.info, t.args
		case .Variant:
			// `alias Draft = Order.Draft`
			check_may_create(t.info, target.pos, target.end)
			variant := t.info.variants[t.variant]
			out.info, out.args, out.variant, out.name, out.fields = t.info, t.args, t.variant, fmt.tprintf("%s.%s", t.info.name, variant.name), variant.fields
			return out^, true
		case .Poison:
			return out^, false
		case:
			error(target.pos, target.end, fmt.tprintf("`%s` is another name for `%s`, which isn't a record, so it can't be written with `{{ ... }}`", written, type_name(t)))
			return out^, false
		}
	}
	out.info, out.name = info, info.name
	out.args = args
	out.fields = info.fields
	#partial switch info.kind {
	case .Record:
	case .Union:
		error(target.pos, target.end, fmt.tprintf("`%s` is a union, so a value of it has to be one of its variants", written), fmt.tprintf("Write `%s.Variant {{ ... }}`.", written))
		return out^, false
	case:
		error(target.pos, target.end, fmt.tprintf("`%s` isn't a record, so it can't be written with `{{ ... }}`", written), info.kind == .Distinct ? fmt.tprintf("Write `%s(...)`.", written) : "")
		return out^, false
	}
	// What `shape` says about a type is plain data, which any program can make, as one that describes a type by hand does.
	is_fact := info.name == "Rule" || info.name == "Literal"
	if info.is_prelude && !c.in_prelude && info.name != "MapEntry" && info.name != "TaskLocal" && !info.is_tuple && !is_fact {
		help: string
		switch {
		case info == redacted_info: help = "Use `Redacted.new(value)`."
		case info.name == "Atom": help = "Use `Atom.new(value)`."
		case info.name == "Range": help = "Write `from..to`, which stops before `to`, or `from..=to`, as in `1..=3`."
		case info.name == "List": help = "Write a list literal, as `[1, 2]`, or `List.empty()`."
		case "empty" in info.methods: help = fmt.tprintf("Use `%s.empty()`.", written)
		case "of" in info.methods: help = fmt.tprintf("Use `%s.of(...)`. `sloppy doc %s` shows what it takes.", written, info.name)
		case: help = fmt.tprintf("`sloppy doc %s` shows how one is made.", info.name)
		}
		error(target.pos, target.end, fmt.tprintf("%s `%s` can't be written out directly", info.name == "Atom" ? "an" : "a", written), help)
		return out^, false
	}
	check_may_create(info, target.pos, target.end)
	return out^, true
}

@(private = "file")
check_record_fields :: proc(e: ^Expr, fields: []Record_Field, target: Record_Target, require_all: bool, can_change: []bool = nil) -> []Record_Field {
	seen := make(map[string]bool, context.temp_allocator)
	names: [dynamic]string
	changed, unknown := false, false
	types := make([]^Type, len(fields), context.temp_allocator)
	for field, i in fields {
		if field.name in seen {
			error(field.pos, field.end, fmt.tprintf("`%s` is set twice", field.name))
		}
		seen[field.name] = true
		if field.from_default do continue
		// A library's field that's its own, as a problem's `$at`, can't be set by a program any more than it can be read: see `check_field_is_visible`.
		if info := target.info; info != nil && is_library_type(info) && names_internal(field.name) {
			error(field.pos, field.pos.offset + len(field.name), fmt.tprintf("`%s` has no field called `%s`", target.name, field.name), NOTHING_BY_THAT_NAME)
			check_expr(field.value, nil)
			unknown = true
			continue
		}
		declared: ^Type
		for f in target.fields {
			if f.name == field.name do declared = subst(f.type, target.info.params, target.args)
		}
		if declared == nil {
			if is_completing(field.name) {
				complete_fields(target.fields, fields)
				continue
			}
			if len(names) == 0 {
				names = make([dynamic]string, 0, len(target.fields), context.temp_allocator)
				for f in target.fields do append(&names, f.name)
			}
			help := what_is_there(target.name, names[:])
			if close := closest_name(field.name, names[:]); close != "" do help = fmt.tprintf("Did you mean `%s`?", close)
			error(field.pos, field.pos.offset + len(field.name), fmt.tprintf("`%s` has no field called `%s`", target.name, field.name), help)
			check_expr(field.value, nil)
			unknown = true
			continue
		}
		t := check_expr(field.value, declared)
		types[i] = t
		// What's given doesn't fit the old `T`, and every field holding that `T` is being replaced, so it's a new `T`.
		if can_change != nil && !fits_as_is(t, declared) {
			for f in target.fields {
				if f.name != field.name do continue
				for param, at in target.info.params {
					if can_change[at] && occurs(param, f.type) {
						target.args[at] = fresh_var()
						changed = true
					}
				}
				declared = subst(f.type, target.info.params, target.args)
			}
		}
		coerce(t, declared, field.value, field.name, label_format = "the field `%s`")
	}
	// A field checked earlier against the old `T` may not fit the new one.
	if changed {
		for field, i in fields {
			for f in target.fields {
				if f.name == field.name && types[i] != nil do coerce(types[i], subst(f.type, target.info.params, target.args), field.value, field.name, false, "the field `%s`")
			}
		}
	}
	if !require_all do return nil
	missing := make([dynamic]string, context.temp_allocator)
	filled := make([dynamic]Record_Field)
	for f in target.fields {
		if f.name in seen do continue
		if f.default == nil {
			append(&missing, f.name)
			continue
		}
		if !check_field_default(f, target.info.params) {
			error(e.pos, e.end, fmt.tprintf("this leaves out `%s`, whose default is being evaluated here", f.name), "Give the field in this literal, or make it optional and default it to `None`.")
			continue
		}
		append(&filled, Record_Field{name = f.name, pos = f.default.pos, end = f.default.end, value = f.default, from_default = true})
	}
	// A field that isn't there was most likely meant for one that's missing, so that's said once it's put right.
	if len(missing) > 0 && !unknown {
		list := strings.join(missing[:], "`, `", context.temp_allocator)
		error(e.pos, e.end, fmt.tprintf("`%s` is missing `%s`", target.name, list), "Set them here, or give those fields defaults in the type.")
	}
	return filled[:]
}

@(private = "file")
check_record :: proc(e: ^Expr, v: Record_Lit, expected: ^Type) -> ^Type {
	if each := each_of(e); each != nil do return check_each(e, v, each)
	// A literal leaves out a field with a default without saying so, so it has no rest to say.
	if v.rest do error(record_rest_pos(v), record_rest_pos(v).offset + 2, "`..` is for `into`'s braces, where it gives the fields nothing gives their defaults", "A literal leaves out a field that has a default without saying so. Take the `..` out.")
	target: Record_Target
	ok := true
	if v.undotted {
		x := prune(expected) if expected != nil else nil
		first := len(v.fields) > 0 ? v.fields[0].name : "name"
		if x == nil || (x.kind != .Named && x.kind != .Variant) || x.info.kind != .Record {
			// The help's type has the first field as it's written here, where that's plain to see.
			held := "int"
			if len(v.fields) > 0 && v.fields[0].value != nil {
				#partial switch _ in v.fields[0].value.v {
				case String_Lit: held = "string"
				case Float_Lit: held = "float"
				case Bool_Lit: held = "bool"
				}
			}
			error(e.pos, e.pos.offset + 1, "a record has to say what type it is", fmt.tprintf("Declare `type T = {{ %s: %s }}` and write `T {{ %s: value }}`. A map is `Map.empty().put(key, value)`, with `import std/collections {{ Map }}`.", first, held, first))
			return t_poison
		}
		fixed(error(e.pos, e.pos.offset + 1, "a record has to say what type it is", fmt.tprintf("This is a `%s`: write `.{{ %s: ... }}`, or `%s {{ %s: ... }}` to name the type.", x.info.name, first, x.info.name, first)), e.pos.offset, e.pos.offset, ".")
	}
	said := len(c.file.diagnostics)
	if v.known != nil {
		target = Record_Target{name = v.known.name, fields = v.known.fields, info = v.known, variant = -1, args = fresh_vars(len(v.known.params))}
	} else {
		target, ok = record_target(e, v.target, expected)
	}
	// One it can't make, as an opaque type of another package, isn't told which fields it's missing.
	refused := len(c.file.diagnostics) > said
	if !ok {
		// What each field would be isn't known, which is one mistake, said already: a `.Keep` in it isn't another.
		for f in v.fields do check_expr(f.value, t_poison)
		return t_poison
	}
	if type_args := record_type_args(v); len(type_args) > 0 {
		// `Page<Job> { ... }`: what's written is what it is, before anything else has a say.
		if len(type_args) != len(target.args) {
			error(v.target.pos, type_args[len(type_args) - 1].end + 1, fmt.tprintf("`%s` takes %d type argument%s, and this has %d", target.name, len(target.args), len(target.args) == 1 ? "" : "s", len(type_args)))
		} else {
			for arg, i in type_args do unify(target.args[i], resolve_type(arg, type_params_in_scope()))
		}
	}
	if expected != nil {
		x := prune(expected)
		if (x.kind == .Named || x.kind == .Variant) && x.info == target.info do unify_args(target.args, x.args)
	}
	if filled := check_record_fields(e, v.fields, target, !refused); len(filled) > 0 {
		written := v
		all := make([dynamic]Record_Field, 0, len(v.fields) + len(filled))
		append(&all, ..v.fields)
		append(&all, ..filled)
		written.fields = all[:]
		e.v = written
	}
	e.res = new_res(Res_Record_Data{target.info, target.variant, target.args})
	ask_type_bounds(e, target.info, target.args)
	made := target.variant >= 0 ? variant_or_named(target.info, target.args, target.variant) : named_type(target.info, target.args)
	ruled := target.variant < 0 && rule_of(target.info) != nil && !rule_skipped() && !rule_inputs_written(target.info, nil, e.v.(Record_Lit).fields)
	if !target.asks && ruled {
		target.asks = true
		if x := prune(expected) if expected != nil else nil; x != nil && x.kind == .Named && x.info == result_info {
			if y := prune(x.args[0]); y.kind == .Named && y.info == target.info do unify_args(target.args, y.args)
		}
	}
	if target.asks {
		(&e.v.(Record_Lit)).asks = true
		return asked(made)
	}
	if target.variant < 0 && rule_of(target.info) != nil && !rule_skipped() do append(&c.rule_uses, Rule_Use{e, target.info, c.in_constant})
	return made
}

// What a value with a rule gives when its rule is asked as the program runs, as `Age(n)` and `Span { ... }` are when what the rule reads
// isn't written out: the value, or the `Refusal` its rule's `else` says, which the code generator lays out once for the type.
asked :: proc(t: ^Type) -> ^Type {
	return result_of(t, named_type(refusal_info, nil))
}

// A `Result<T, Refusal>` where a `Result<U, Error>` is wanted, as a value made with a rule is in a function written before it failed with one.
refusal_for_error :: proc(got, want: ^Type) -> bool {
	g, w := prune(got), prune(want)
	if g == nil || w == nil || g.kind != .Named || w.kind != .Named || g.info != result_info || w.info != result_info do return false
	ge, we := prune(g.args[1]), prune(w.args[1])
	return ge.kind == .Named && ge.info == refusal_info && we.kind == .Named && we.info == error_info
}

// A `Result` whose error can be a `Refusal`, so what passes one on to it can be one.
@(private = "file")
takes_refusal :: proc(t: ^Type) -> bool {
	r := prune(t)
	return r != nil && r.kind == .Named && r.info == result_info && assignable(named_type(refusal_info, nil), r.args[1])
}

// `Result<T>` or `Result<T, Error>`.
declares_error :: proc(t: ^Type) -> bool {
	r := prune(t)
	if r == nil || r.kind != .Named || r.info != result_info do return false
	e := prune(r.args[1])
	return e.kind == .Named && e.info == error_info
}

// A function of the program's own that's declared to return `Result<T>` or `Result<T, Error>`, which `sloppy fix` could declare `Refusal`.
declares_error_fn :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.library == "" && f.decl != nil && f.decl.ret != nil && !f.decl.is_generated && f.ret != nil && declares_error(f.ret)
}

// What a value made with a rule is, as `Slug` for `Slug(raw)`, which fails with its rule's `Refusal`.
ruled_make :: proc(e: ^Expr) -> (string, bool) {
	if !asks_its_rule(e) || e.type == nil do return "", false
	r := prune(e.type)
	if r.kind != .Named || r.info != result_info do return "", false
	return type_name(r.args[0]), true
}

// What to do where a `Refusal` meets a declared `Error`: declare it, which passes its code and message on, or `.context(...)`, which makes it
// the function's own error.
refusal_help :: proc(value: ^Expr, ret: ^Type, owner: string, is_try: bool) -> string {
	declared := fmt.tprintf("Result<%s, Refusal>", type_name(prune(ret).args[0]))
	text := written(value, "")
	contexted := "`.context(\"doing what\")` after it"
	if text != "" do contexted = fmt.tprintf("`%s%s.context(\"doing what\")`", is_try ? "try " : "", text)
	if _, ruled := ruled_make(value); ruled {
		return fmt.tprintf("A value made with a rule fails with a `Refusal`, the rule's code and message. Declare `%s` to pass them on, as a decoder and `format.located` take them, or write %s to make it %s's own `Error`.", declared, contexted, owner)
	}
	return fmt.tprintf("Declare `%s` to pass its code and message on, as a decoder and `format.located` take them, or write %s to make it %s's own `Error`.", declared, contexted, owner)
}

// `let p: Result<Pattern<PlainDate>> = Pattern(text)`, written before a value made with a rule failed with a `Refusal`: the type written says
// so, which is the one fix, as nothing else knows `p`'s type.
@(private = "file")
refusal_written :: proc(got, want: ^Type, v: Let_Stmt) {
	if !refusal_for_error(got, want) || !asks_its_rule(v.value) || v.type == nil || len(c.file.diagnostics) == 0 do return
	d := &c.file.diagnostics[len(c.file.diagnostics) - 1]
	if d.pos.offset != written_start(v.value).offset do return
	te := v.type
	name, is_name := te.v.(Type_Name)
	if !is_name || te.made || len(name.parts) != 1 || name.parts[0] != "Result" || te.end > len(c.file.text) do return
	switch len(name.args) {
	case 1:
		if te.end >= 1 && c.file.text[te.end - 1] == '>' do fixed(d, te.end - 1, te.end - 1, ", Refusal")
	case 2:
		if e, is_error := name.args[1].v.(Type_Name); is_error && len(e.parts) == 1 && e.parts[0] == "Error" && len(e.args) == 0 do fixed(d, name.args[1].pos.offset, name.args[1].end, "Refusal")
	}
}

// An error for a `Refusal` where a function declares `Error`, which `sloppy fix` may declare `Refusal`: see `offer_refusal_fixes`.
@(private = "file")
said_refusal :: proc(body: ^Body, d: ^Diagnostic) {
	if d == nil || body.fn == nil || len(c.file.diagnostics) == 0 || d != &c.file.diagnostics[len(c.file.diagnostics) - 1] do return
	body.refusing.file = c.file
	append(&body.refusing.said, len(c.file.diagnostics) - 1)
}

// How a function that declares `Error` fails at a `try` or `return` that's no `Refusal`: by passing on what a call of another such function
// gives, which can be declared `Refusal` with it, or some other way, which only `.context(...)` can join to a `Refusal`. A written `Ok(...)`
// doesn't fail, and a closure's own `return` isn't its function's.
@(private = "file")
note_failing :: proc(body: ^Body, t: ^Type, value: ^Expr) {
	if body.fn == nil do return
	r := prune(t)
	if r == nil || r.kind != .Named || r.info != result_info do return
	#partial switch res in value.res {
	case Res_Variant_Call:
		if res.info == result_info && res.info.variants[res.index].name == "Ok" do return
	case Res_Call:
		if declares_error_fn(res.f) {
			append(&body.refusing.passes_on, res.f)
			c.passed_on[value] = body.fn
			return
		}
	}
	body.refusing.other = true
}

@(private = "file")
note_use_of :: proc(f: ^Fn_Info, e: ^Expr) {
	uses := c.calls_of[f]
	append(&uses, Use_In{e, c.file})
	c.calls_of[f] = uses
}

// A call of a function that declares `Error`, and a method of `Result` on one that doesn't read the error, as `.expect(...)` and `.context(...)`
// work on any: what `offer_refusal_fixes` asks of each use.
@(private = "file")
note_error_use :: proc(e: ^Expr, call: Res_Call) {
	if call.f == nil do return
	if declares_error_fn(call.f) || call.f.library == "" && call.f.decl != nil && call.f.decl.ret == nil do note_use_of(call.f, e)
	// Given where a function takes any `T`, as `debug(x)` does, it's only held, whatever its error is.
	for p, i in call.f.params {
		if i >= len(call.slots) || call.slots[i] == nil do continue
		if t := prune(p.type); t != nil && t.kind == .Param && len(type_constraints(t)) == 0 {
			if _, is_call := call.slots[i].res.(Res_Call); is_call do c.passed_on[call.slots[i]] = nil
		}
	}
	if call.f.owner != result_info || call.receiver == nil do return
	switch call.f.name {
	case "expect", "ok", "isOk", "isErr", "context", "unwrapOr":
		if _, is_call := call.receiver.res.(Res_Call); is_call do c.passed_on[call.receiver] = nil
	}
}

// `sloppy fix` declares `Result<T, Refusal>` where a function that declares `Result<T>` or `Result<T, Error>` fails only with a `Refusal`, as
// one that returns or `try`s a value made with a rule does, so the rule's code and message go on to whoever reads them. A function whose error
// it passes on with `try` or `return` is declared so with it if it fails no other way, and so is each it passes on. It's offered only where no
// other use of any of them reads the error, as `.expect(...)` and `.context(...)` don't, and each is in the same package: otherwise the change
// would break what compiles, so it's left, and the error says why. A method that's how its type is an interface keeps the interface's type.
@(private = "file")
offer_refusal_fixes :: proc() {
	if len(c.refusing) == 0 do return
	can := make(map[^Fn_Info]bool, context.temp_allocator)
	why := make(map[^Fn_Info]string, context.temp_allocator)
	where_read := make(map[^Fn_Info]Use_In, context.temp_allocator)
	for f, r in c.refusing {
		if len(r.said) == 0 && len(r.passes_on) == 0 do continue
		if r.other {
			why[f] = fmt.tprintf("`%s` fails with an `Error` of its own too", f.name)
			continue
		}
		if said := may_declare_refusal(f); said != "" {
			why[f] = said
			continue
		}
		can[f] = true
	}
	for changed := true; changed; {
		changed = false
		now := make([dynamic]^Fn_Info, context.temp_allocator)
		for f in can do append(&now, f)
		for f in now {
			r := c.refusing[f]
			for g in r.passes_on do if !can[g] {
				why[f] = fmt.tprintf("`%s` passes on what `%s` gives, which stays an `Error`", f.name, g.name)
				break
			}
			// Each lookup is copied out first, as a loop over one that isn't there reads nothing.
			uses := c.calls_of[f]
			if _, stays := why[f]; !stays do for use in uses {
				by, settled := c.passed_on[use.e]
				if settled && by == nil do continue
				if settled && by.decl.ret == nil && error_unread(by) do continue
				if settled && takes_refusal(by.ret) do continue
				if settled && can[by] && c.refusing[by].file == r.file do continue
				why[f] = fmt.tprintf("what `%s` gives is used where its error stays an `Error`", f.name)
				where_read[f] = use
				break
			}
			if _, stays := why[f]; stays {
				delete_key(&can, f)
				changed = true
			}
		}
	}
	// What can be declared `Refusal` goes together: a function, each it passes on, and each that passes it on.
	callers := make(map[^Fn_Info][dynamic]^Fn_Info, context.temp_allocator)
	for f in can {
		uses := c.calls_of[f]
		for use in uses {
			if by := c.passed_on[use.e]; by != nil && can[by] {
				list := callers[f]
				append(&list, by)
				callers[f] = list
			}
		}
	}
	for f, r in c.refusing {
		if len(r.said) == 0 do continue
		if !can[f] {
			reason := why[f] or_else fmt.tprintf("`%s` can't be declared otherwise", f.name)
			for i in r.said {
				if i >= len(r.file.diagnostics) do continue
				d := &r.file.diagnostics[i]
				d.help = fmt.aprintf("%s `sloppy fix` leaves it, as %s.", d.help, reason)
				if use, read := where_read[f]; read do relate(d, use.e.pos, use.e.end, "read here", use.file != r.file ? use.file : nil)
			}
			continue
		}
		together := make([dynamic]^Fn_Info, context.temp_allocator)
		seen := make(map[^Fn_Info]bool, context.temp_allocator)
		append(&together, f)
		seen[f] = true
		for k := 0; k < len(together); k += 1 {
			at := together[k]
			below := c.refusing[at]
			above := callers[at]
			for g in below.passes_on do if can[g] && !seen[g] {
				seen[g] = true
				append(&together, g)
			}
			for g in above do if !seen[g] {
				seen[g] = true
				append(&together, g)
			}
		}
		own, has_own := refusal_declared(f, r.file)
		if !has_own do continue
		also := make([dynamic]Fix)
		for g in together[1:] {
			if fix, ok := refusal_declared(g, r.file); ok do append(&also, fix)
		}
		for i in r.said {
			if i >= len(r.file.diagnostics) do continue
			d := &r.file.diagnostics[i]
			if d.moved_to.line != 0 do continue
			d.fix = own
			d.also = also[:]
		}
	}
}

// A function whose return type is worked out from its body, which a `Refusal` passed on in it changes: `main`, which nothing calls, or one
// whose every use doesn't read its error.
@(private = "file")
error_unread :: proc(f: ^Fn_Info) -> bool {
	if f.name == "main" && f.owner == nil && f.pkg == c.root do return true
	uses := c.calls_of[f]
	for use in uses {
		by, settled := c.passed_on[use.e]
		if !settled || by != nil do return false
	}
	return true
}

// Why `sloppy fix` can't declare a function `Refusal` whatever its uses are, or "".
@(private = "file")
may_declare_refusal :: proc(f: ^Fn_Info) -> string {
	if f.default_of != nil || f.taken != nil do return fmt.tprintf("`%s` is an interface's", f.name)
	if f.owner != nil do for said in f.owner.conforms {
		iface := prune(said)
		if iface.kind != .Named || iface.info == nil || iface.info.iface_decl == nil do continue
		for m in iface.info.iface_decl.methods do if m.name == f.name do return fmt.tprintf("`%s.%s` is how `%s` is `%s`, which says what it returns", f.owner.name, f.name, f.owner.name, iface.info.name)
	}
	if _, ok := refusal_declared(f, c.refusing[f].file); !ok do return fmt.tprintf("`%s`'s return type isn't written `Result<T>` or `Result<T, Error>`", f.name)
	// A package checked on its own, which other packages import: what they do with what a public function gives isn't seen here. Its program,
	// checked from its `main`, sees them.
	if f.decl.is_pub && f.pkg == c.root && "main" not_in c.root.fns do return fmt.tprintf("`%s` is public, and what the packages that import this one do with what it gives is only seen with them: run `sloppy fix` on the program", f.name)
	return ""
}

// `Result<T>` or `Result<T, Error>`, as a function's declaration writes it, made `Result<T, Refusal>`.
@(private = "file")
refusal_declared :: proc(f: ^Fn_Info, file: ^Source_File) -> (Fix, bool) {
	te := f.decl.ret
	if te == nil || te.made || te.text != "" || file == nil || te.end > len(file.text) do return {}, false
	name, is_name := te.v.(Type_Name)
	if !is_name || len(name.parts) != 1 || name.parts[0] != "Result" do return {}, false
	switch len(name.args) {
	case 1:
		if te.end < 1 || file.text[te.end - 1] != '>' do return {}, false
		return Fix{te.end - 1, te.end - 1, ", Refusal", true}, true
	case 2:
		e, is_error := name.args[1].v.(Type_Name)
		if !is_error || len(e.parts) != 1 || e.parts[0] != "Error" || len(e.args) > 0 do return {}, false
		return Fix{name.args[1].pos.offset, name.args[1].end, "Refusal", true}, true
	}
	return {}, false
}

// Whether a value goes where this is wanted, without settling anything to make it so unless it does.
@(private = "file")
fits_as_is :: proc(got, want: ^Type) -> bool {
	g, w := prune(got), prune(want)
	if w.kind == .Named && w.info == option_info && (g.kind != .Named || g.info != option_info) do return fits_as_is(got, w.args[0]) // it's lifted
	return assignable(g, w)
}

// `self with { value }` can change a `T` if every field holding that `T` is given, as what's left of the old one couldn't be anything else. The expected type says which it is, which
// lets a closure work out what it has. Otherwise it's whatever the field's new value turned out to be, if that isn't what it held.
@(private = "file")
with_can_change :: proc(v: With_Expr, info: ^Named_Info, args: []^Type, expected: ^Type) -> []bool {
	if len(info.params) == 0 do return nil
	out := make([]bool, len(info.params))
	any_can := false
	for param, i in info.params {
		held, all_given := false, true
		for f in info.fields {
			if !occurs(param, f.type) do continue
			held = true
			given := false
			for field in v.fields do given = given || field.name == f.name
			all_given = all_given && given
		}
		if !held || !all_given do continue
		x := expected != nil ? prune(expected) : nil
		if x != nil && x.kind == .Named && x.info == info {
			args[i] = x.args[i]
		} else {
			out[i] = true
			any_can = true
		}
	}
	return any_can ? out : nil
}

@(private = "file")
check_with :: proc(e: ^Expr, v: With_Expr, expected: ^Type) -> ^Type {
	base := prune(check_expr(v.base, nil))
	if base.kind == .Poison {
		for f in v.fields do check_expr(f.value, nil)
		return t_poison
	}
	target := Record_Target {
		variant = -1,
		name    = type_name(base),
	}
	// An `opaque` type is made by what its package gives for it, which keeps what it promises, as `Refusal.of` keeps a `Refusal`'s text literal
	// and `format.problemAt` a `ProblemIn`'s. `with` would make one of anything, so outside its package it can't make one.
	if takes_literal(base) {
		error(e.pos, e.end, fmt.tprintf("`with` can't change a checked `%s`", type_name(base)))
		return t_poison
	}
	if (base.kind == .Named || base.kind == .Variant) && base.info.is_opaque && (base.info.is_prelude ? !c.in_prelude : base.info.pkg != c.pkg) {
		info := base.info
		name := qualified_name(info)
		help: string
		if info.is_prelude {
			help = "of" in info.methods ? fmt.tprintf("Make another with `%s.of(...)`. `sloppy doc %s` shows what else there is for it.", name, doc_name(info)) : fmt.tprintf("`sloppy doc %s` shows how one is made.", doc_name(info))
		} else {
			help = makers_help(info, "Look for something in that package that gives you one.")
		}
		error(v.base.pos, v.base.end, fmt.tprintf("`%s` is opaque, so only %s can make one, which `with` would do", name, info.is_prelude ? "the prelude" : fmt.tprintf("`%s`", info.pkg.path)), help)
		for f in v.fields do check_expr(f.value, nil)
		return t_poison
	}
	can_change: []bool
	#partial switch base.kind {
	case .Named:
		if base.info.kind != .Record {
			msg := base.info.kind == .Union ? fmt.tprintf("`with` needs to know which variant this is, and `%s` could be any of them", type_name(base)) : fmt.tprintf("`with` is for records, and `%s` isn't one", type_name(base))
			help := ""
			if base.info.kind == .Union {
				// An arm that names the variant's type gives a value known to be that variant: `r: Shape.Rect => r with { ... }`.
				example := "Rect"
				for variant in base.info.variants do if len(variant.fields) > 0 {
					example = variant.name
					break
				}
				help = fmt.tprintf("Ask which it is with `match %s {{ v: %s.%s => v with {{ ... }} ... }}`, where `v` is known to be that variant.", written(v.base), base.info.name, example)
			}
			error(v.base.pos, v.base.end, msg, help)
			return t_poison
		}
		target.info, target.args, target.fields = base.info, slice.clone(base.args), base.info.fields
		can_change = with_can_change(v, base.info, target.args, expected)
	case .Variant:
		target.info, target.args, target.fields = base.info, base.args, base.info.variants[base.variant].fields
	case:
		error(v.base.pos, v.base.end, fmt.tprintf("`with` is for records, and `%s` isn't one", type_name(base)))
		return t_poison
	}
	if base.info.is_mutable {
		error(e.pos, e.end, fmt.tprintf("`%s` is a `mutable type`, so `with` wouldn't be a real copy", type_name(base)), "Change its `var` fields directly.")
	}
	check_record_fields(e, v.fields, target, false, can_change)
	made := base
	if base.kind == .Named && !slice.equal(target.args, base.args) do made = named_type(base.info, target.args)
	// The value it starts from held to the rule, so only a change to what the rule reads can break it.
	if base.kind == .Named && rule_of(base.info) != nil && !rule_skipped() && changes_what_rule_reads(base.info, v.fields) {
		(&e.v.(With_Expr)).asks = true
		return asked(made)
	}
	return made
}

// An `into` whose braces are being checked: what's before it, checked, and the fields of it that the braces read. A read is `body.email`, as
// in `body.email.trim()` or `f(body.email)`, wherever it is in them, where `body` is the name `into` was given, and not another `body` the
// braces declared. See `check_field`, which notes each.
Into_Reading :: struct {
	source: ^Expr,
	read:   [dynamic]string,
}

// Whether `e`, checked, is `source`: the same name, meaning the same thing, or the same field of it.
into_source_is :: proc(e, source: ^Expr) -> bool {
	if e == nil || source == nil do return false
	#partial switch x in e.v {
	case Ident:
		s, ok := source.v.(Ident)
		if !ok || s.name != x.name do return false
		#partial switch r in e.res {
		case Res_Local:
			o, same := source.res.(Res_Local)
			return same && o.binding == r.binding
		case Res_Const:
			o, same := source.res.(Res_Const)
			return same && o.binding == r.binding
		}
	case Field_Expr:
		s, ok := source.v.(Field_Expr)
		return ok && s.name == x.name && !field_optional(x) && into_source_is(x.base, s.base)
	}
	return false
}

// Where a field of `into`'s source goes in what's made: the field of the same name, or, where the source is a view of what's made (or a view of
// one), the field the view says it's of, so `x = a` goes into `a`. A method the view lists was worked out from what it's of, so it's left out,
// as reading the view back leaves it out.
@(private = "file")
into_field_of :: proc(from: ^Type_Decl, name: string, made: ^Type_Decl) -> (to: string, method: bool) {
	at, d, called := name, from, false
	for d != nil && d.derived != nil && !d.derived.changes && d != made {
		if view_calls(d, at) do called = true
		found := false
		for item in d.derived.items do if item.name == at {
			at, found = item.from != "" ? item.from : item.name, true
			break
		}
		if !found do break
		d = d.derived.target
	}
	if made != nil && d == made && d != from do return at, called
	return name, false
}

// `body into User { id: newId() }`: the literal `User { givenName: body.givenName, ..., id: newId() }`, which it becomes before it's checked, so it
// types as that literal does, a `Result` where `User` has a rule, and its C is the literal's.
//
// - Every field of `body` is either copied, into the field of `User` it goes to, or read in the braces, as `email: Email.lower(body.email)`, so
//   nothing is dropped. A field the braces give is the braces', so with `id` in them, `body.id` has to be read there.
// - A field is copied only as the type it is.
// - A field of `User` that neither gives is an error, unless it has a default and the braces end with `..`, so nothing takes a default
//   unless it's asked for. `..` that takes none is an error too.
// - What's before `into` is a name or a field of one, so it's the same value each time it's read. What's copied is read first, before anything in
//   the braces runs, and the braces' fields then run as a literal's do.
@(private = "file")
check_into :: proc(e: ^Expr, v: Into_Expr, expected: ^Type) -> ^Type {
	lit, is_lit := v.literal.v.(Record_Lit)
	base := prune(check_expr(v.base, nil))
	from := written(v.base, "this")
	// Nothing in the braces leaves the function: a `try` there will have a job of its own, and a field's failure isn't for one to say alone.
	// A closure written in them is a body of its own, and a loop written in them can be left.
	body := c.body
	saved_into: string
	saved_loop: Loop_Target
	saved_else: bool
	if body != nil && is_lit {
		saved_into, saved_loop, saved_else = body.into, body.loop, body.in_else
		body.into, body.in_else = written(lit.target, "Type"), false
		if body.loop.stmt != nil || body.loop.inline do body.loop = {into = body.into}
	}
	defer if body != nil && is_lit do body.into, body.loop, body.in_else = saved_into, saved_loop, saved_else
	// When it can't be made, what the braces give is still checked, against what each field is where that's known.
	target: Record_Target
	known := false
	give_up :: proc(lit: Record_Lit, is_lit: bool, target: Record_Target, known: bool, reading: ^Into_Reading = nil) -> ^Type {
		if !is_lit do return t_poison
		if reading != nil do append(&c.into_reading, reading)
		for f in lit.fields do if f.value != nil {
			declared: ^Type
			if known do for tf in target.fields do if tf.name == f.name do declared = subst(tf.type, target.info.params, target.args)
			check_expr(f.value, declared)
		}
		if reading != nil do pop(&c.into_reading)
		return t_poison
	}
	if !is_lit || base.kind == .Poison do return give_up(lit, is_lit, target, known)
	if !((base.kind == .Named && base.info.kind == .Record) || (base.kind == .Variant && len(base.info.variants[base.variant].fields) > 0)) {
		made := written(lit.target, "Type")
		help := fmt.tprintf("Write `%s {{ ... }}` out by hand.", made)
		if base.kind == .Named && base.info.kind == .Union {
			help = fmt.tprintf("`%s` could be any of its variants. Find out which with `match`, as `match %s {{ v: %s.Variant => v into %s {{ ... }} }}`, where `v` is known to be that variant.", type_name(base), from, base.info.name, made)
		}
		error(v.base.pos, v.base.end, fmt.tprintf("`into` copies the fields of a record, and `%s` isn't one", type_name(base)), help)
		return give_up(lit, is_lit, target, known)
	}
	if base.info.is_opaque && base.info.pkg != c.pkg {
		owner := base.info.is_prelude ? "the prelude's" : fmt.tprintf("`%s`'s", base.info.pkg.path)
		error(v.base.pos, v.base.end, fmt.tprintf("`%s` is `opaque`, so its fields are %s own", type_name(base), owner), fmt.tprintf("`into` copies fields that only `%s` can read. Use its methods or the fields it marks `pub`, and write `%s {{ ... }}` out by hand.", base.info.is_prelude ? "the prelude" : base.info.pkg.path, written(lit.target, "Type")))
		return give_up(lit, is_lit, target, known)
	}
	// A name or a field of one, so each field read from it is from the same value, and nothing's run twice or run that the literal wouldn't run.
	plain :: proc(e: ^Expr) -> bool {
		#partial switch x in e.v {
		case Ident: return true
		case Field_Expr: return !field_optional(x) && field_row(x) == nil && plain(x.base)
		}
		return false
	}
	if !plain(v.base) {
		error(v.base.pos, v.base.end, "`into` reads each field from what's before it, so that has to be a name, or a field of one", fmt.tprintf("Give it a name first: `let body = %s`, then `body into ...`.", written(v.base, "...")))
		return give_up(lit, is_lit, target, known)
	}
	target, known = record_target(v.literal, lit.target, expected)
	if !known do return give_up(lit, is_lit, target, known)
	// `Page<int> { ... }`, and what it's given to, say what a generic target's parameters are, as they do for the literal.
	if type_args := record_type_args(lit); len(type_args) > 0 && len(type_args) == len(target.args) {
		for arg, i in type_args do unify(target.args[i], resolve_type(arg, type_params_in_scope()))
	}
	if expected != nil {
		x := prune(expected)
		if (x.kind == .Named || x.kind == .Variant) && x.info == target.info do unify_args(target.args, x.args)
	}
	base_fields := base.kind == .Named ? base.info.fields : base.info.variants[base.variant].fields
	from_type := type_name(base)
	said := len(c.file.diagnostics)

	// Each field of the source and the field of the target it goes to, if there's one.
	Source :: struct {
		name, to: string,
		type:     ^Type,
	}
	made_decl := target.variant < 0 ? target.info.type_decl : nil
	sources := make([dynamic]Source, context.temp_allocator)
	for f in base_fields {
		if library_own_field(base.info, f.name) do continue
		to, method := into_field_of(base.kind == .Named ? base.info.type_decl : nil, f.name, made_decl)
		if method do continue
		append(&sources, Source{name = f.name, to = to, type = subst(f.type, base.info.params, base.args)})
	}
	declared_of :: proc(target: Record_Target, name: string) -> ^Type {
		for tf in target.fields do if tf.name == name do return subst(tf.type, target.info.params, target.args)
		return nil
	}
	given := make(map[string]int, context.temp_allocator)
	for f, i in lit.fields do given[f.name] = i
	copied := make(map[string]string, context.temp_allocator) // the target's field, and the source's it's copied from
	mistyped := false // a field said to be the wrong type, which a `..` may have been meant to give its default instead
	for s in sources {
		declared := declared_of(target, s.to)
		if declared == nil || s.to in given do continue
		copied[s.to] = s.name
		// Exactly the type it is: `string` isn't copied into a `string?`, nor `Email` into `string`. A generic target's parameter is what the
		// first field holding it says, as in the literal.
		if !unifiable(s.type, declared) {
			mistyped = true
			error(v.base.pos, v.base.end, fmt.tprintf("`%s.%s` is `%s`, and `%s.%s` is `%s`", from_type, s.name, type_name(s.type), target.name, s.to, type_name(declared)), fmt.tprintf("`into` copies a field only as the type it is. Give `%s: ...` in the braces, made from `%s.%s`, or make the two the same type.", s.to, from, s.name))
		} else {
			unify(s.type, declared)
		}
	}
	missing := make([dynamic]string, context.temp_allocator)
	defaulted := make([dynamic]string, context.temp_allocator)
	for tf in target.fields {
		if tf.name in given || tf.name in copied do continue
		if library_own_field(target.info, tf.name) do continue
		if tf.default == nil do append(&missing, tf.name)
		else do append(&defaulted, tf.name)
	}
	if len(missing) > 0 {
		list := strings.join(missing[:], "`, `", context.temp_allocator)
		error(v.literal.pos, v.literal.end, fmt.tprintf("`%s` is missing `%s`, which `%s` doesn't have", target.name, list, from_type), fmt.tprintf("Give %s in the braces, as `%s into %s {{ %s: ... }}`.", len(missing) == 1 ? "it" : "them", from, written(lit.target, target.name), missing[0]))
	} else if len(defaulted) > 0 && !lit.rest {
		named := make([dynamic]string, context.temp_allocator)
		for name in defaulted do append(&named, fmt.tprintf("`%s.%s`", target.name, name))
		list := strings.join(named[:len(named) - 1], ", ", context.temp_allocator)
		list = len(named) == 1 ? named[0] : fmt.tprintf("%s or %s", list, named[len(named) - 1])
		error(v.literal.pos, v.literal.end, fmt.tprintf("nothing here gives %s, which %s", list, len(defaulted) == 1 ? "has a default" : "have defaults"), fmt.tprintf("Give `%s: ...` in the braces, or end them with `..`, which gives each field nothing gives its default, as a new `%s` wants. Changing a stored `%s` isn't this: `..` would put %s back to %s, where a `changes` type's `applyTo` keeps what the client didn't send.", defaulted[0], target.name, target.name, len(defaulted) == 1 ? fmt.tprintf("`%s`", defaulted[0]) : "them", len(defaulted) == 1 ? "its default" : "their defaults"))
	} else if len(defaulted) == 0 && lit.rest && !mistyped {
		error(record_rest_pos(lit), record_rest_pos(lit).offset + 2, "nothing here takes a default, so this `..` does nothing", fmt.tprintf("Every field of `%s` is given in the braces or copied from `%s`. Take the `..` out.", target.name, from))
	}

	// What the braces read of the source is known once they're checked, as a name in them can be another `body` they declared.
	reading := new(Into_Reading, context.temp_allocator)
	reading.source = v.base
	reading.read = make([dynamic]string, context.temp_allocator)
	unread :: proc(v: Into_Expr, lit: Record_Lit, target: Record_Target, sources: []Source, copied: map[string]string, given: map[string]int, read: []string, from, from_type: string) {
		for s in sources {
			if copied[s.to] == s.name || slice.contains(read, s.name) do continue
			if at, is_given := given[s.to]; is_given && declared_of(target, s.to) != nil {
				field := lit.fields[at]
				error(field.pos, field.pos.offset + len(field.name), fmt.tprintf("`%s.%s` is neither copied nor read", from, s.name), fmt.tprintf("The braces give `%s`, so `%s.%s` isn't copied into it, and nothing in them reads it. Read it there, as `%s: f(%s.%s)`, or take `%s` out of `%s`.", s.to, from, s.name, s.to, from, s.name, s.name, from_type))
			} else {
				error(v.base.pos, v.base.end, fmt.tprintf("`%s.%s` has no place in `%s`, and nothing in the braces reads it", from_type, s.name, target.name), fmt.tprintf("`into` copies or reads every field of `%s`, so nothing is dropped. Read it in the braces, as `x: f(%s.%s)`, or take it out of `%s`.", from_type, from, s.name, from_type))
			}
		}
	}
	if len(c.file.diagnostics) > said {
		before := len(c.file.diagnostics)
		give_up(lit, is_lit, target, known, reading)
		if len(c.file.diagnostics) == before do unread(v, lit, target, sources[:], copied, given, reading.read[:], from, from_type)
		return t_poison
	}

	// The literal: what's copied first, in the target's order, read before anything in the braces runs, then the braces' fields as written.
	fresh :: proc(e: ^Expr) -> ^Expr {
		out := new(Expr)
		out.pos, out.end = e.pos, e.end
		#partial switch x in e.v {
		case Ident: out.v = Ident{x.name}
		case Field_Expr: out.v = Field_Expr{base = fresh(x.base), name = x.name, name_pos = x.name_pos, name_end = x.name_end}
		}
		return out
	}
	fields := make([dynamic]Record_Field, 0, len(lit.fields) + len(copied))
	for tf in target.fields {
		name, is_copied := copied[tf.name]
		if !is_copied do continue
		read := new(Expr)
		read.pos, read.end = v.base.pos, v.base.end
		read.v = Field_Expr{base = fresh(v.base), name = name, name_pos = v.base.pos, name_end = v.base.end}
		append(&fields, Record_Field{name = tf.name, pos = v.word, end = v.word.offset + len("into"), value = read, copied = true})
	}
	append(&fields, ..lit.fields)
	append(&c.rewrites, Rewrite{e, e^})
	lowered := lit
	lowered.fields = fields[:]
	lowered.rest = false
	extra := new(Record_Lit_Extra)
	if lowered.extra != nil do extra^ = lowered.extra^
	extra.from = v.base
	lowered.extra = extra
	e.v = lowered
	before := len(c.file.diagnostics)
	append(&c.into_reading, reading)
	t := check_expr(e, expected)
	pop(&c.into_reading)
	if len(c.file.diagnostics) == before do unread(v, lit, target, sources[:], copied, given, reading.read[:], from, from_type)
	return t
}

@(private = "file")
changes_what_rule_reads :: proc(info: ^Named_Info, fields: []Record_Field) -> bool {
	reads, simple := rule_reads(info.type_decl)
	if !simple do return true
	for f in fields do if slice.contains(reads, f.name) do return true
	return false
}

@(private = "file")
check_lambda :: proc(e: ^Expr, v: Lambda, expected: ^Type) -> ^Type {
	x := prune(expected) if expected != nil else nil
	x_fn := x if x != nil && x.kind == .Fn else nil
	// Once that's said, its parameters' types and what it is aren't worth saying anything about.
	miscounted := false
	if x_fn != nil && len(x_fn.params) != len(v.params) {
		error(e.pos, within_line(e.pos, e.end, closure_head(e)), fmt.tprintf("this takes %d parameter%s, but `%s` is expected", len(v.params), len(v.params) == 1 ? "" : "s", type_name(x_fn)))
		x_fn = nil
		miscounted = true
	}

	t := new(Type)
	t.kind = .Fn
	t.params = make([]^Type, len(v.params))
	t.mutable = false

	saved_body := c.body
	c.lambda_depth += 1
	append(&lambda_frames, Lambda_Frame{depth = c.lambda_depth, fn_type = t})
	push_scope()
	param_bindings := make([]^Binding, len(v.params))
	defer {
		frame := pop(&lambda_frames)
		e.res = new_res(Res_Lambda_Data{frame.captures[:], param_bindings, frame.captured_at[:]})
		pop_scope()
		c.lambda_depth -= 1
		c.body = saved_body
	}

	for p, i in v.params {
		param_type: ^Type
		switch {
		case p.type != nil:
			param_type = resolve_type(p.type, type_params_in_scope())
			if x_fn != nil do unify(param_type, x_fn.params[i])
		case x_fn != nil:
			param_type = x_fn.params[i]
		case miscounted || params_unknown || (x != nil && x.kind == .Poison):
			param_type = t_poison
		case:
			if !written_wrong(e.pos.offset, e.end) do error(p.pos, p.pos.offset + len(p.name), fmt.tprintf("can't infer the type of the parameter `%s`", p.name), fmt.tprintf("Write it: `(%s: T) => ...`.", p.name))
			param_type = t_poison
		}
		t.params[i] = param_type
		param_bindings[i] = declare(p.name, param_type, false, p.pos, p.pos.offset + len(p.name))
		param_bindings[i].used = true
	}

	expected_ret: ^Type
	if x_fn != nil do expected_ret = x_fn.ret
	// `(x: int): int => x` declares what it returns and is held to that; where it goes says whether that fits.
	if v.ret != nil {
		declared := resolve_type(v.ret, type_params_in_scope())
		if expected_ret != nil do unify(declared, expected_ret)
		expected_ret = declared
	}
	x_ret := prune(expected_ret) if expected_ret != nil else nil
	// `Result<T, E>` with `E` still to work out, as `db.transaction` asks for. Its errors are collected as a function's are, since two `try`s can fail differently.
	open_error: ^Type
	if x_ret != nil && x_ret.kind == .Named && x_ret.info == result_info && prune(x_ret.args[1]).kind == .Var do open_error = x_ret.args[1]

	body := Body {
		name      = "this closure",
		ret       = expected_ret,
		inferring = expected_ret == nil || x_ret.kind == .Var || open_error != nil,
		in_template = v.on_stack,
		bare_call = lambda_instead(v) if v.bare else "",
		only_tests = saved_body != nil && saved_body.only_tests,
	}
	if body.inferring do body.ret = nil
	if saved_body != nil && saved_body.loop.stmt != nil do body.loop.no_loop = "Use `return` to end this call of the closure. A closure isn't part of the loop around it."
	c.body = &body

	block_expr, is_block := v.body.v.(Block_Expr)
	// Its last value is one more of those errors, not what decides them.
	value_expected := expected_ret if open_error == nil else nil
	value: ^Type
	if v.on_stack && takes_literal(x_ret) {
		check_literal_argument(v.body, x_ret)
		value = x_ret
	} else if is_block {
		value = check_block(block_expr.block, value_expected, true)
		v.body.type = value
	} else {
		value = check_expr(v.body, value_expected)
	}

	// `() => Err(...)` can't succeed either, whether or not the expected type says what a success would be.
	if pv := prune(value); !body.is_result && pv.kind == .Named && pv.info == result_info && written_err(v.body) do ok_is_never(pv.args[0], x_ret)
	switch {
	case body.is_result:
		// With no errors at all, it can't fail, and that's what a union its `E` is part of should hear.
		err := len(body.errors) > 0 ? make_set(body.errors[:]) : (open_error != nil ? t_never : t_poison)
		pv := prune(value)
		if pv.kind == .Named && pv.info == result_info {
			note_result(&body, pv, v.body)
			err = len(body.errors) > 0 ? make_set(body.errors[:]) : err
		}
		// What it ends with was the last way out, or it ended at a `return`.
		if pv.kind == .Never || pv.kind == .Named && pv.info == result_info do never_succeeds(&body, x_ret)
		t.ret = result_of(body.ok_ret, err)
	case body.value_ret != nil:
		if prune(value).kind != .Void && prune(value).kind != .Never {
			joined, ok := join_wrapping(body.value_ret, value)
			if !ok && float_from_written(body.value_ret, value, returns_written(body.returned[:]), written_number(v.body)) do joined, ok = join_wrapping(body.value_ret, value)
			if ok {
				t.ret = joined
				lift_value(v.body, value, joined)
			} else {
				d := error(v.body.pos, v.body.end, fmt.tprintf("this closure returns `%s` here, but `%s` earlier", type_name(value), type_name(body.value_ret)), shared_interface_help(body.value_ret, value, "(...): %s => ..."))
				if len(body.returned) > 0 && body.returned[0].value != nil {
					from, to := giving_part(body.returned[0].value)
					relate(d, from, to, fmt.tprintf("this returns `%s`", type_name(body.returned[0].type)))
				}
			}
		}
		if t.ret == nil do t.ret = body.value_ret
		lift_returns(&body, t.ret)
	case body.inferring:
		t.ret = value
	case:
		t.ret = expected_ret
		if x_ret.kind != .Void {
			coerce(value, expected_ret, v.body, "this closure's result")
		} else {
			at := v.body
			if is_block && len(block_expr.block.stmts) > 0 {
				if last, is_expr := block_expr.block.stmts[len(block_expr.block.stmts) - 1].v.(Expr_Stmt); is_expr do at = last.expr
			}
			report_dropped(at, value)
		}
	}
	if x_ret != nil && x_ret.kind == .Var do unify(x_ret, settled_as(t.ret, x_ret))
	if open_error != nil {
		// A `try` then falling off the end has returned nothing, which a `Result` can't be, and ending with another value, as `try n()` that gives
		// an `int` does, hasn't returned one either: what it ends with is held to the `Result`, as it is where the `Result` is known.
		pv := prune(value)
		falls_off := body.is_result && !(is_block && block_diverges(block_expr.block)) && pv.kind != .Never && pv.kind != .Poison &&
		             !(pv.kind == .Named && pv.info == result_info) && (is_block || pv.kind != .Void)
		if !coerce(falls_off ? value : t.ret, expected_ret, v.body, "this closure's result") {
			t.ret = expected_ret
			for arg in x_ret.args {
				if unknown := prune(arg); unknown.kind == .Var do unknown.bound = t_poison
			}
		}
		if prune(open_error).kind == .Var do unify(open_error, t_never)
		// One that never reaches its end still takes the expected type.
		if prune(t.ret).kind == .Never do t.ret = expected_ret
	}
	if miscounted do return t_poison
	return t
}

@(private = "file")
OP_TEXT := [Binary_Op]string {
	.Add      = "+",
	.Sub      = "-",
	.Mul      = "*",
	.Div      = "/",
	.Rem      = "%",
	.Add_Wrap = "+%",
	.Sub_Wrap = "-%",
	.Mul_Wrap = "*%",
	.Bit_And  = "&",
	.Bit_Or   = "|",
	.Bit_Xor  = "^",
	.Shl      = "<<",
	.Shr      = ">>",
	.Eq       = "==",
	.Ne       = "!=",
	.Lt       = "<",
	.Gt       = ">",
	.Le       = "<=",
	.Ge       = ">=",
	.And      = "&&",
	.Or       = "||",
	.Coalesce = "??",
}

// A type with a method for what an operator does and not the operator, as `money.Money` has `add` and no `+`: the call to write instead, or
// nothing. It goes by the method's name, so any type that has one gets it.
@(private = "file")
operator_method_help :: proc(v: Binary, left, right: ^Type) -> string {
	l := prune(left)
	if l.kind != .Named && l.kind != .Variant do return ""
	names: []string
	#partial switch v.op {
	case .Add: names = {"add"}
	case .Sub: names = {"subtract"}
	case .Mul: names = {"times", "multiply"}
	case .Div: names = {"divide"}
	case .Lt: names = {"isLessThan", "isBefore"}
	case .Gt: names = {"isMoreThan", "isAfter"}
	case .Le, .Ge:
		// Neither is the whole of it, so they're named and not written out.
		has := make([dynamic]string, context.temp_allocator)
		for name in ([]string{"isLessThan", "isMoreThan"}) {
			if f, ok := l.info.methods[name]; ok && f.has_self && (f.decl.is_pub || f.pkg == c.pkg) do append(&has, fmt.tprintf("`%s`", name))
		}
		if len(has) == 0 do return ""
		return fmt.tprintf("Use its %s %s instead.", len(has) == 1 ? "method" : "methods", strings.join(has[:], " and ", context.temp_allocator))
	}
	takes :: proc(p, r: ^Type) -> bool {
		p, r := prune(p), prune(r)
		switch {
		case p == r: return true
		case p.kind == .Named && r.kind == .Named: return p.info == r.info
		case p.kind == .Prim && r.kind == .Prim: return p.prim == r.prim
		case r.kind == .Var && r.literal == .Int: return is_integer(p)
		}
		return false
	}
	for name in names {
		f, has := l.info.methods[name]
		if !has || !f.has_self || len(f.params) == 0 || !takes(f.params[0].type, right) do continue
		if !f.decl.is_pub && f.pkg != c.pkg do continue
		needed := 0
		for p in f.params do if !p.has_default do needed += 1
		if needed != 1 do continue
		receiver, argument := written(v.left, ""), written(v.right, "")
		if receiver == "" || argument == "" || len(receiver) + len(argument) > 60 do return fmt.tprintf("Use its method `%s` instead.", name)
		if _, is_binary := v.left.v.(Binary); is_binary do receiver = fmt.tprintf("(%s)", receiver)
		if _, is_unary := v.left.v.(Unary); is_unary do receiver = fmt.tprintf("(%s)", receiver)
		return fmt.tprintf("Use its method instead: `%s.%s(%s)`.", receiver, name, argument)
	}
	return ""
}

@(private = "file")
check_binary :: proc(e: ^Expr, v: Binary, expected: ^Type) -> ^Type {
	op := OP_TEXT[v.op]
	switch v.op {
	case .And, .Or:
		left := check_expr(v.left, t_bool)
		right := check_expr(v.right, t_bool)
		coerce(left, t_bool, v.left, op, label_format = "`%s`")
		coerce(right, t_bool, v.right, op, label_format = "`%s`")
		return t_bool

	case .Coalesce:
		left := prune(check_expr(v.left, nil))
		if left.kind == .Poison {
			check_expr(v.right, expected)
			return expected if expected != nil else t_poison
		}
		inner: ^Type
		if left.kind == .Var {
			inner = fresh_var()
			unify(left, option_of(inner))
		} else if left.kind == .Named && (left.info == option_info || left.info == result_info) {
			inner = left.args[0]
		} else {
			at, end := operator_at(v, "??")
			error(at, end, fmt.tprintf("`??` is for optional values and `Result`s, but `%s` is neither", type_name(left)), "Remove the `??`.")
			check_expr(v.right, left)
			return left
		}
		right := prune(check_expr(v.right, inner))
		// `a ?? b` where `b` might be empty too gives the first that has a value, so it might still be empty.
		wanted := prune(inner)
		if left.kind == .Named && left.info == option_info && right.kind == .Named && right.info == option_info && !(wanted.kind == .Named && wanted.info == option_info) {
			if unify(right.args[0], inner) do return left
		}
		coerce(right, inner, v.right, "`??`")
		if _, is_call := v.left.res.(Res_Call); is_call do c.passed_on[v.left] = nil
		return inner

	case .Eq, .Ne:
		left, right := check_sides(v, nil)
		if compare_types(e, v, left, right) {
			seen := make(map[^Named_Info]bool, context.temp_allocator)
			if whole := keeps_c_whole(left, &seen); whole != nil {
				holds := types_equal(whole, prune(left)) ? "" : fmt.tprintf(" holds a `%s`, which", type_name(whole))
				error(e.pos, e.end, fmt.tprintf("`%s`%s keeps the rest of C's struct, which `%s` can't see, so two can't be compared", type_name(left), holds, op), fmt.tprintf("Compare the fields it names, as `a.x %s b.x`, or what the library's own functions say of each. Two that have the same fields may differ in the rest.", op))
			}
		}
		return t_bool

	case .Lt, .Gt, .Le, .Ge:
		left, right := check_sides(v, nil)
		note_implicit_use(v.left)
		if !compare_types(e, v, left, right) do return t_bool
		l := prune(left)
		ordered := is_ordered(l)
		if !ordered && l.kind == .Param {
			unbounded(e.pos, e.end, l, fmt.tprintf("`%s` has no order here, so it can't be compared with `%s`", l.name, op), "Ord")
		} else if !ordered && default_order_ask(e, l) {
			// What holds a default's `self`, as `(self, 1) < (self, 2)`, has an order if the type that takes the default has.
		} else if !ordered {
			help := operator_method_help(v, l, right)
			if help == "" && (l.kind == .Named || l.kind == .Variant) do help = "Give it a `compare(self, other): int` method to order it."
			error(e.pos, e.end, fmt.tprintf("`%s` has no order, so it can't be compared with `%s`", type_name(l), op), help)
		}
		return t_bool

	case .Shl, .Shr:
		left := check_expr(v.left, expected)
		check_shift_count(v.right)
		if l := prune(left); l.kind != .Poison && !is_integer(l) {
			error(e.pos, e.end, fmt.tprintf("`%s` works on integers, and this is `%s`", op, type_name(l)))
			return t_poison
		}
		return left

	case .Add, .Sub, .Mul, .Div, .Rem, .Add_Wrap, .Sub_Wrap, .Mul_Wrap, .Bit_And, .Bit_Or, .Bit_Xor:
		left, right := check_sides(v, expected)
		l, r := prune(left), prune(right)
		if l.kind == .Poison || r.kind == .Poison do return t_poison
		// A `T` that's divided can't be a `Decimal`, unless it's by a number written out of 2s and 5s: see `Division`.
		if _, _, exact := exact_divisor(v.right); v.op == .Div && !exact do note_division(l.kind == .Param ? l : r, e)
		// `Money`'s `/` is a `Decimal`'s, and `price * qty` is too, before its scaling by what it holds.
		if (decimal_amount(l) || decimal_amount(r)) && (v.op == .Mul || v.op == .Div) {
			if t, done := check_decimal_arithmetic(e, v, l, r); done do return t
		}
		// `qty * 2`, `2 * qty` and `qty / 2`: a type of one value that says it's `Arithmetic` is scaled by what it holds, and stays itself.
		if v.op == .Mul || v.op == .Div {
			if scales(l, r) do return l
			if v.op == .Mul && scales(r, l) do return r
		}
		if is_decimal(l) || is_decimal(r) {
			if t, done := check_decimal_arithmetic(e, v, l, r); done do return t
		}
		if !unify(l, r) {
			help := ""
			if (l.kind == .Named && l.info == option_info) || (r.kind == .Named && r.info == option_info) do help = "One side might be empty. Use `??` to give it a default."
			on_text := (l == t_string || r == t_string) && v.op == .Add
			as_text := fmt.tprintf("\"%s%s\"", as_text_part(v.left), as_text_part(v.right))
			if help == "" && on_text && len(as_text) <= 60 && !strings.contains(as_text, "\n") do help = fmt.tprintf("Build text with interpolation: `%s`.", as_text)
			if help == "" && on_text do help = "Build text with interpolation, as in `\"${a} and ${b}\"`."
			if help == "" && (is_decimal(l) || is_decimal(r)) && (is_float_prim_type(l) || is_float_prim_type(r)) do help = fmt.tprintf("A `float` isn't exact. Use `%s.fromFloat(x)`, or `float(d)` to work in floats.", decimal_name_here())
			if help == "" && l.kind == .Prim && r.kind == .Prim do help = "Sloppy has no implicit conversions. Convert one side, as in `float(x)`."
			// `qty + 1` would be short for `qty + Quantity(1)`, which isn't allowed, as `1` might not be a quantity.
			made: ^Expr
			one: ^Type
			switch {
			case makes_one(l, r) && says_arithmetic(l.info): made, one = v.right, l
			case makes_one(r, l) && says_arithmetic(r.info): made, one = v.left, r
			}
			wrapped := made != nil && written(made, "") != "" ? fmt.tprintf("%s(%s)", type_written_at(one.info, made.pos.offset), written(made)) : ""
			if help == "" && wrapped != "" do help = fmt.tprintf("Write `%s`.", wrapped)
			if help == "" do help = operator_method_help(v, l, r)
			// In a chain, as `a + b + c`, it's the last part that doesn't fit what came before, so that's where it goes.
			at, end := e.pos, e.end
			if inner, chained := v.left.v.(Binary); chained && inner.op == v.op do at, _ = operator_at(v, op)
			d := error(at, end, fmt.tprintf("`%s` needs both sides to match, but these are `%s` and `%s`", op, type_name(l), type_name(r)), help)
			if on_text && l.kind == .Prim && r.kind == .Prim do fixed(d, e.pos.offset, e.end, fmt.tprintf("\"%s%s\"", as_text_part(v.left), as_text_part(v.right)))
			if wrapped != "" && help == fmt.tprintf("Write `%s`.", wrapped) do fixed(d, made.pos.offset, made.end, wrapped)
			return t_poison
		}
		pruned := prune(l)
		if pruned.kind == .Var && pruned.literal == .None {
			// Unknown so far; it only makes sense as a number, and an integer is most likely.
			unify(pruned, fresh_var(.Int))
			pruned = prune(l)
		}
		if pruned.kind == .Param && !is_arithmetic(pruned) {
			unbounded(e.pos, e.end, pruned, fmt.tprintf("`%s` isn't known to be a number here, so it can't be used with `%s`", pruned.name, op), "Arithmetic")
			return t_poison
		}
		if !is_numeric(pruned) && !is_arithmetic(pruned) {
			help := ""
			if pruned.kind == .Prim && pruned.prim == .String {
				as_text := fmt.tprintf("\"%s%s\"", as_text_part(v.left), as_text_part(v.right))
				help = len(as_text) <= 60 && !strings.contains(as_text, "\n") ? fmt.tprintf("Build text with interpolation: `%s`.", as_text) : "Build text with interpolation, as in `\"${a} and ${b}\"`."
			}
			if pruned.kind == .Named && pruned.info == option_info do help = "This might be empty. Use `??` to give it a default."
			if help == "" do help = operator_method_help(v, pruned, r)
			if help == "" && pruned.kind == .Named && pruned.info.kind == .Distinct && pruned.info.base != nil && is_numeric(pruned.info.base) do help =fmt.tprintf("If it's an amount, write `type %s(%s): Arithmetic` to give it arithmetic. A type that names something, as an ID does, shouldn't have it.", pruned.info.name, type_name(pruned.info.base))
			d := error(e.pos, e.end, fmt.tprintf("`%s` needs numbers, but this is `%s`", op, type_name(pruned)), help)
			if pruned.kind == .Prim && pruned.prim == .String && v.op == .Add do fixed(d, e.pos.offset, e.end, fmt.tprintf("\"%s%s\"", as_text_part(v.left), as_text_part(v.right)))
			return t_poison
		}
		if (v.op == .Add_Wrap || v.op == .Sub_Wrap || v.op == .Mul_Wrap) && !is_integer(pruned) {
			error(e.pos, e.end, fmt.tprintf("`%s` wraps integers, and `%s` isn't an integer", op, type_name(pruned)))
		}
		if (v.op == .Bit_And || v.op == .Bit_Or || v.op == .Bit_Xor) && !is_integer(pruned) {
			error(e.pos, e.end, fmt.tprintf("`%s` works on integers, and this is `%s`", op, type_name(pruned)))
		}
		return pruned
	}
	return t_poison
}

// Whether `q * x` scales `q`: `q` is a type of one value that says it's `Arithmetic`, and `x` has the type it holds, or is a number literal for it.
@(private = "file")
scales :: proc(q, x: ^Type) -> bool {
	q, x := prune(q), prune(x)
	if q.kind != .Named || !says_arithmetic(q.info) || q.info.base == nil do return false
	base := prune(q.info.base)
	if x.kind == .Var && x.literal != .None {
		if base.kind != .Prim do return false
		// A whole-number literal where a float or a `Decimal` goes is one, as everywhere else.
		if x.literal == .Int && takes_float_literal(base.prim) do x.literal = .Float
		return unify(x, base)
	}
	return types_equal(x, base)
}

is_float_prim_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t.kind == .Prim && is_float_prim(t.prim)
}

// `Decimal` arithmetic with something else on one side: an integer multiplies one exactly, and other mixes say how to convert. `/` is exact
// only by a number written out whose only factors are 2 and 5, which becomes a multiplication by `1 / x`. An amount over a `Decimal`, as
// `Money`, has the same `/`, and `price * qty` by an `int`. `done` is false for what the usual rules settle.
@(private = "file")
check_decimal_arithmetic :: proc(e: ^Expr, v: Binary, l, r: ^Type) -> (t: ^Type, done: bool) {
	whole :: proc(t: ^Type) -> bool {
		t := prune(t)
		return t.kind == .Prim && is_int_prim(t.prim) || t.kind == .Var && t.literal == .Int
	}
	#partial switch v.op {
	case .Mul, .Add, .Sub:
		// An `int` is exact as a `Decimal`, so `price * qty`, `price + 1` and `1 - price` need no conversion.
		for pair in ([2][2]^Type{{l, r}, {r, l}}) {
			if is_decimal(pair[0]) && whole(pair[1]) {
				if prune(pair[1]).kind == .Var do unify(pair[1], t_int)
				return pair[0], true
			}
			// `price * qty` gives `Money`, as `Money(price.value * qty)` would. A number written out is scaled by what it holds, and `price + 1`
			// stays `price + Money(1)`, as `1` might not be money.
			if v.op == .Mul && decimal_amount(pair[0]) && prune(pair[1]).kind == .Prim && is_int_prim(prune(pair[1]).prim) do return pair[0], true
		}
	case .Div:
		if !is_decimal(l) && !decimal_amount(l) || decimal_amount(r) {
			decimal_division_error(e, v, l, r)
			return t_poison, true
		}
		// What the divisor has to be: `Money(10.00) / 4` divides what it holds.
		held := is_decimal(l) ? l : t_decimal
		if x := prune(r); x.kind == .Var && x.literal == .Int && !is_decimal(l) do x.literal = .Float
		divisor := v.right
		if neg, is_neg := divisor.v.(Unary); is_neg && neg.op == .Neg do divisor = neg.value
		text := ""
		#partial switch lit in divisor.v {
		case Int_Lit: text = lit.text
		case Float_Lit:
			// Checked again without being undone: it's `1 / x` already.
			if lit.reciprocal && unify(r, held) do return l, true
			text = lit.text
		}
		if text == "" || !unify(r, held) {
			decimal_division_error(e, v, l, r)
			return t_poison, true
		}
		if coef, _, _, big := decimal_literal(text); coef == 0 && !big {
			error(v.right.pos, v.right.end, "division by zero")
			return t_poison, true
		}
		reciprocal, exact := decimal_reciprocal(text)
		if !exact {
			decimal_division_error(e, v, l, r)
			return t_poison, true
		}
		// The code generator multiplies a `Decimal` by what's on the right of its `/`, which is now `1 / x`.
		append(&c.rewrites, Rewrite{divisor, divisor^})
		divisor.v = Float_Lit{reciprocal, true}
		divisor.type = held
		return l, true
	case .Rem:
		for pair, i in ([2][2]^Type{{l, r}, {r, l}}) {
			if !is_decimal(pair[0]) || !whole(pair[1]) do continue
			other := i == 0 ? v.right : v.left
			name := decimal_name_here()
			d := error(e.pos, e.end, fmt.tprintf("`%%` needs both sides to match, but these are `%s` and `%s`", type_name(l), type_name(r)), fmt.tprintf("Write `%s(%s)`, which is exact.", name, written(other)))
			if written(other, "") != "" do fixed(d, other.pos.offset, other.end, fmt.tprintf("%s(%s)", name, written(other)))
			return t_poison, true
		}
	}
	return nil, false
}

// How this file names `Decimal`: `Decimal` where `import std/decimal { Decimal }` says so, and `decimal.Decimal` anywhere else.
decimal_name_here :: proc() -> string {
	if info, found := type_in_scope("Decimal", Pos{}, 0, true); found && info == t_decimal.info do return "Decimal"
	return "decimal.Decimal"
}

@(private = "file")
decimal_division_error :: proc(e: ^Expr, v: Binary, l, r: ^Type) {
	left := written(v.left, "a")
	right := written(v.right, "b")
	#partial switch _ in v.left.v {
	case Ident, Field_Expr, Call, Index_Expr:
	case Int_Lit, Float_Lit:
		left = fmt.tprintf("%s(%s)", decimal_name_here(), left)
	case:
		left = "a"
	}
	if len(left) > 30 || strings.contains(left, "\n") do left = "a"
	if len(right) > 30 || strings.contains(right, "\n") do right = "b"
	// `total /= 3` is checked with what it divides by, and is a statement.
	assigned := e == v.right ? fmt.tprintf("%s = ", left) : ""
	// An amount over a `Decimal` divides what it holds, and is made again: `Money(price.value.divide(3, ...))`.
	amount := decimal_amount(l) ? prune(l) : nil
	if decimal_amount(r) do right = fmt.tprintf("%s.value", right)
	divided := fmt.tprintf("%s.divide(%s, scale: 2, rounding: .HalfEven)", left, right)
	if amount != nil do divided = fmt.tprintf("%s(%s.value.divide(%s, scale: 2, rounding: .HalfEven))", type_written_at(amount.info, e.pos.offset), left, right)
	what := amount != nil ? fmt.tprintf("a `%s`, which holds a `Decimal`,", amount.info.name) : "a `Decimal`"
	error(e.pos, e.end, fmt.tprintf("`/` on %s has no exact answer in general, as 1/3 never ends", what), fmt.tprintf("Say where to stop and which way to round: `%s%s`. Only a number written out of 2s and 5s, as in `/ 4` or `/ 100`, divides exactly.", assigned, divided))
}

// The shift count needn't be the type of what's shifted, as long as it's an integer.
@(private = "file")
check_shift_count :: proc(count: ^Expr) {
	t := prune(check_expr(count, nil))
	if t.kind == .Var && t.literal == .Int do unify(t, t_int)
	if t = prune(t); t.kind != .Poison && !is_integer(t) {
		error(count.pos, count.end, fmt.tprintf("how far to shift has to be an integer, and this is `%s`", type_name(t)))
	}
}

// Each side tells the other its type, usually left to right.
@(private = "file")
check_sides :: proc(v: Binary, expected: ^Type) -> (left, right: ^Type) {
	_, char_left := v.left.v.(Char_Lit)
	_, char_right := v.right.v.(Char_Lit)
	// `'+' == b` and `b == '+'`, where `b` is a byte: see `char_as_byte`.
	if (v.op == .Eq || v.op == .Ne || v.op == .Lt || v.op == .Gt || v.op == .Le || v.op == .Ge) && char_left != char_right {
		if char_left {
			right = check_expr(v.right, nil)
			char_as_byte(v.left, right, v.right)
			left = check_expr(v.left, right)
		} else {
			left = check_expr(v.left, nil)
			char_as_byte(v.right, left, v.left)
			right = check_expr(v.right, left)
		}
		return
	}
	if is_literal_arithmetic(v.left) {
		right = check_expr(v.right, expected)
		left = check_expr(v.left, right)
		return
	}
	left = check_expr(v.left, expected)
	right = check_expr(v.right, left)
	return
}

@(private = "file")
compare_types :: proc(e: ^Expr, v: Binary, left, right: ^Type) -> bool {
	if unify(left, right) do return true
	if _, ok := join(left, right); ok do return true
	// `env.get("X") == "1"`: a value goes where an optional is expected here too.
	if lift(v.right, right, left) || lift(v.left, left, right) do return true
	help := ""
	if char_and_string(left, right) || char_and_string(right, left) do help = "Write a `Char` in single quotes, as `'a'`. Text in double quotes is a `string`."
	// `id == 1` is `id == UserId(1)` written short.
	made: ^Expr
	one: ^Type
	switch {
	case makes_one(prune(left), prune(right)): made, one = v.right, prune(left)
	case makes_one(prune(right), prune(left)): made, one = v.left, prune(right)
	}
	// `age > Age(65)` only helps if `Age` has an order, or the fix would make an error of its own.
	if made != nil && v.op != .Eq && v.op != .Ne && !is_ordered(one) do made = nil
	wrapped := made != nil && written(made, "") != "" ? fmt.tprintf("%s(%s)", type_written_at(one.info, made.pos.offset), written(made)) : ""
	if wrapped != "" do help = fmt.tprintf("Write `%s` to compare it with one.", wrapped)
	d := error(e.pos, e.end, fmt.tprintf("these can't be compared, because they're `%s` and `%s`", type_name(left), type_name(right)), help)
	if wrapped != "" do fixed(d, made.pos.offset, made.end, wrapped)
	return false
}

// Whether `<` and the rest work on it. A new type doesn't get its base's operators unless it asks for them with `compare` or says it's `Arithmetic`.
@(private = "file")
is_ordered :: proc(t: ^Type) -> bool {
	l := prune(t)
	return has_order(l) && (l.kind != .Named || l.info.kind != .Distinct || order_method(l) != nil || says_arithmetic(l.info))
}

@(private = "file")
char_and_string :: proc(a, b: ^Type) -> bool {
	a, b := prune(a), prune(b)
	return a.kind == .Prim && a.prim == .Char && b.kind == .Prim && b.prim == .String
}

// An integer literal has to fit the type it's going to be. The limits are in decimal, so very long literals still compare.
@(private = "file")
check_int_range :: proc(e: ^Expr, text: string, negative: bool, expected: ^Type) {
	if is_decimal(expected) {
		if _, _, why, _ := decimal_literal(text); why != "" do error(e.pos, e.end, fmt.tprintf("%s %s", text, why))
		return
	}
	if _, is_float := e.v.(Float_Lit); is_float {
		// Here and not in the lexer, as `1e999` is a fine `Decimal`.
		plain, _ := strings.remove_all(text, "_", context.temp_allocator)
		if value, _ := strconv.parse_f64(plain); value > 1.7976931348623157e308 || value < -1.7976931348623157e308 {
			error(e.pos, e.end, fmt.tprintf("%s doesn't fit in `float`", text), "The largest `float` is about 1.8e308.")
		}
		return
	}
	x := prune(expected) if expected != nil else t_int
	if x.kind != .Prim || !is_int_prim(x.prim) do x = t_int
	digits, _ := strings.remove_all(text, "_", context.temp_allocator)
	// Hex is compared in decimal too, so it has the same limits as any other literal.
	if strings.has_prefix(digits, "0x") {
		if len(digits) == 2 {
			error(e.pos, e.end, "`0x` needs at least one digit")
			return
		}
		hex := strings.trim_left(digits[2:], "0")
		if len(hex) > 16 {
			digits = "99999999999999999999999"
		} else {
			value, _ := strconv.parse_u64_of_base(hex == "" ? "0" : hex, 16)
			digits = fmt.tprintf("%d", value)
		}
	}
	digits = strings.trim_left(digits, "0")
	if digits == "" do return
	max_text: string
	switch x.prim {
	case .I8: max_text = negative ? "128" : "127"
	case .I16: max_text = negative ? "32768" : "32767"
	case .I32: max_text = negative ? "2147483648" : "2147483647"
	case .Int, .I64: max_text = negative ? "9223372036854775808" : "9223372036854775807"
	case .U8: max_text = "255"
	case .U16: max_text = "65535"
	case .U32: max_text = "4294967295"
	case .U64: max_text = "18446744073709551615"
	case .Float, .F32, .Bool, .String, .Char, .Decimal: return
	}
	unsigned :=x.prim == .U8 || x.prim == .U16 || x.prim == .U32 || x.prim == .U64
	too_big := len(digits) > len(max_text) || (len(digits) == len(max_text) && digits > max_text)
	if too_big || (negative && unsigned) {
		written := prune(expected)
		help := written != nil && (written.kind == .Prim && is_float_prim(written.prim) || written.kind == .Var && written.literal == .Float) ? fmt.tprintf("A number this long has to be written as a float, like `%s.0`.", text) : ""
		error(e.pos, e.end, fmt.tprintf("%s%s doesn't fit in `%s`", negative ? "-" : "", text, x.info.name), help)
	}
}

@(private = "file")
check_unary :: proc(e: ^Expr, v: Unary, expected: ^Type) -> ^Type {
	if lit, is_int := v.value.v.(Int_Lit); is_int && v.op == .Neg {
		t := int_literal_type(expected)
		append(&c.int_literals, Int_Literal_Use{e, lit.text, true, t})
		v.value.type = t
		return t
	}
	switch v.op {
	case .Not:
		t := check_expr(v.value, t_bool)
		coerce(t, t_bool, v.value, "`!`")
		return t_bool
	case .Bit_Not:
		t := prune(check_expr(v.value, expected))
		if t.kind != .Poison && !is_integer(t) {
			error(e.pos, e.end, fmt.tprintf("`~` works on integers, and this is `%s`", type_name(t)))
			return t_poison
		}
		return t
	case .Neg:
		t := prune(check_expr(v.value, expected))
		if t.kind == .Poison do return t
		if t.kind == .Param && !is_arithmetic(t) {
			unbounded(e.pos, e.end, t, fmt.tprintf("`%s` isn't known to be a number here, so it can't be negated", t.name), "Arithmetic")
			return t_poison
		}
		if !is_numeric(t) && !is_arithmetic(t) && t.kind != .Var {
			error(e.pos, e.end, fmt.tprintf("`-` needs a number, but this is `%s`", type_name(t)))
			return t_poison
		}
		return t
	}
	return t_poison
}

// Where the `try` being checked is, and where its operand starts, so a chain on the wrong side of it can be reported.
@(private = "file")
try_operand: struct {
	at:    Pos,
	start: int,
}

// Where an underline from `pos` ends: at `end` when that's on the same line, and otherwise at `short`, which is.
within_line :: proc(pos: Pos, end, short: int, text := "") -> int {
	text := text if text != "" else checked_text()
	if pos.offset > end || end > len(text) || !strings.contains(text[pos.offset:end], "\n") do return end
	return short
}

@(private = "file")
check_try :: proc(e: ^Expr, v: Try_Expr, expected: ^Type) -> ^Type {
	// An error about the `try` itself covers it and what it's of, or, when that goes on past its line, the keyword.
	end := within_line(e.pos, e.end, e.pos.offset + len("try"))
	outer := try_operand
	try_operand = {e.pos, v.value.pos.offset}
	checked := check_expr(v.value, nil)
	try_operand = outer
	t := prune(checked)
	if t.kind == .Poison do return t_poison
	if t.kind == .Named && t.info == option_info {
		error(e.pos, end, "`try` is for `Result`s, and this is optional", "Use `let x = value else { return ... }` for an empty value, or `.orErr(...)` to make it a `Result`.")
		return t_poison
	}
	if t.kind != .Named || t.info != result_info {
		error(e.pos, end, fmt.tprintf("`try` is for `Result`s, and `%s` can't fail", type_name(t)), "Remove the `try`.")
		return t_poison
	}
	body := c.body
	if body.bare_call != "" {
		error(e.pos, e.pos.offset + len("try"), "a block after a call is a closure, so `try` here would leave only the block, and not the function it's in", bare_block_help("try", body.bare_call))
		return prune(t.args[0])
	}
	if body.into != "" {
		error(e.pos, e.pos.offset + len("try"), fmt.tprintf("`try` can't go in `into`'s braces, where it would leave the function partway through making a `%s`", body.into), "If it's a field the client sent, give it the type that checks it, as `email: Email` in the body's type or its view, and decoding it says which field is wrong. If the failure is the server's own, make the value first, as `let id = try newId()`, and write `id` in the braces.")
		return prune(t.args[0])
	}
	if body.in_template {
		error(e.pos, end, "`try` can't be used in a `StringTemplate`, as it runs later, inside the function it's passed to", "Do this first, with `let value = try ...`, and use `value` here.")
		return prune(t.args[0])
	}
	if body.started_let != "" {
		error(e.pos, e.pos.offset + len("try"), fmt.tprintf("`%s` is evaluated before `main`, so `try` would have nowhere to return to", body.started_let), "Write `.expect(\"why\")` to stop the program with a panic if it fails, or `?? default` to use something else.")
		return prune(t.args[0])
	}
	switch {
	case body.in_test, body.in_fixture:
		// A test's `try` takes any error, so what it's of can change.
		if _, is_call := v.value.res.(Res_Call); is_call do c.passed_on[v.value] = nil
	case body.inferring:
		// Only the error side: a `try` says nothing about what this function succeeds with.
		if !body.is_result {
			if body.value_ret != nil && prune(body.value_ret).kind != .Void {
				error(e.pos, end, fmt.tprintf("`try` returns a `Result` on failure, but this function returns `%s` elsewhere", type_name(body.value_ret)))
			}
			body.is_result = true
			body.ok_ret = fresh_var()
		}
		if body.first_try == nil do body.first_try = e
		if _, is_call := v.value.res.(Res_Call); is_call && body.fn != nil do c.passed_on[v.value] = body.fn
		err := prune(t.args[1])
		if err.kind != .Var do append(&body.errors, err)
	case:
		ret := prune(body.ret)
		if ret.kind == .Poison do break
		if ret.kind != .Named || ret.info != result_info {
			if strings.has_prefix(body.name, "this ") {
				// What it's given to decides what it returns, as `s.spawn` takes a `fn()`.
				error(e.pos, end, fmt.tprintf("`try` needs to return an error on failure, but %s is expected to return %s", body.name, ret.kind == .Void ? "nothing" : fmt.tprintf("`%s`", type_name(ret))), "Handle the error here, with `match` or `if let Err(e) = ...`.")
			} else {
				error(e.pos, end, fmt.tprintf("`try` needs to return an error on failure, but `%s` returns `%s`", body.name, ret.kind == .Void ? "nothing" : type_name(ret)), "Return a `Result`, or use `match` to handle the error here.")
			}
			break
		}
		if refusal_for_error(t, ret) {
			owner := strings.has_prefix(body.name, "this ") ? body.name : fmt.tprintf("`%s`", body.name)
			message := fmt.tprintf("this `try` can return `Refusal`, but %s only declares `Error`", owner)
			if made, ruled := ruled_make(v.value); ruled do message = fmt.tprintf("this `try` can return the `Refusal` that `%s`'s rule fails with, but %s only declares `Error`", made, owner)
			said_refusal(body, error(e.pos, end, message, refusal_help(v.value, ret, owner, true)))
			break
		}
		note_failing(body, t, v.value)
		if !assignable(t.args[1], ret.args[1]) {
			declared := ret.args[1]
			owner := strings.has_prefix(body.name, "this ") ? body.name : fmt.tprintf("`%s`", body.name)
			help: string
			switch {
			case prune(declared).kind == .Named && prune(declared).info == error_info:
				// What the repo does nearly every time, and a message saying what was going on beats the type alone.
				help = fmt.tprintf("Say what was being done, which makes it an `Error`: `try %s.context(\"doing what\")`.", written(v.value, "f()"))
			case strings.has_prefix(body.name, "this "):
				help = "Convert it with `.mapErr(...)`, or give the closure a return type that includes it."
			case:
				help = fmt.tprintf("Add it to the return type: `Result<%s, %s>`, or use `.mapErr(...)` to convert it.", type_name(ret.args[0]), error_set_text(declared, t.args[1]))
			}
			error(e.pos, end, fmt.tprintf("this `try` can return `%s`, but %s only declares `%s`", type_name(t.args[1]), owner, type_name(declared)), help)
		}
	}
	return t.args[0]
}

// `A | B | C` from two sides that may share some, each named once.
@(private = "file")
error_set_text :: proc(a, b: ^Type) -> string {
	names := make([dynamic]string, context.temp_allocator)
	add_union_names(&names, a)
	add_union_names(&names, b)
	return strings.join(names[:], " | ", context.temp_allocator)
}

// `if r is .Draft { ... }` makes `r` a `Draft` in the block, as if it had been declared as one. Only a name that can't change can be
// narrowed this way, and `Option` and `Result` are looked inside by other means.
@(private = "file")
narrowed_by :: proc(cond: ^Expr) -> (b: ^Binding, narrow: ^Type) {
	is_expr, is_is := cond.v.(Is_Expr)
	if !is_is do return nil, nil
	res, is_local := is_expr.value.res.(Res_Local)
	ctor, is_ctor := is_expr.pattern.v.(Pat_Ctor)
	if !is_local || !is_ctor || res.binding.is_var do return nil, nil
	t := prune(res.binding.type)
	if t.kind != .Named || t.info.kind != .Union || t.info == option_info || t.info == result_info do return nil, nil
	for variant, i in t.info.variants {
		if variant.name == ctor.parts[len(ctor.parts) - 1] do return res.binding, taken_apart(variant_type(t.info, t.args, i))
	}
	return nil, nil
}

@(private = "file")
check_if :: proc(e: ^Expr, v: If_Expr, expected: ^Type, want_value: bool) -> ^Type {
	push_scope()
	narrowed: ^Binding
	whole: ^Type
	if len(if_clauses(v)) > 0 {
		for clause in if_clauses(v) {
			if clause.pattern != nil {
				check_let_clause(clause, "if let")
			} else {
				t := check_expr(clause.value, t_bool)
				coerce(t, t_bool, clause.value, "an `if` condition")
			}
		}
	} else if v.let_name != "" {
		t := check_expr(v.cond, nil)
		if pattern := ok_pattern(v.let_name, if_let_pos(v), t); pattern != nil {
			clauses := make([]If_Clause, 1)
			clauses[0] = If_Clause{pattern, v.cond}
			written := &e.v.(If_Expr)
			if_set_clauses(written, clauses)
			written.let_name, written.cond = "", nil
			check_pattern(pattern, prune(t))
		} else {
			inner := unwrap_option(t, v.cond, "if let")
			c.bindings[e] = declare(v.let_name, inner, false, if_let_pos(v), if_let_pos(v).offset + len(v.let_name))
		}
	} else {
		t := check_expr(v.cond, t_bool)
		coerce(t, t_bool, v.cond, "an `if` condition")
		narrow: ^Type
		narrowed, narrow = narrowed_by(v.cond)
		if narrowed != nil {
			whole = narrowed.type
			narrowed.type = narrow
		}
	}
	then := check_block(v.then, expected, want_value && v.otherwise != nil)
	if narrowed != nil do narrowed.type = whole
	pop_scope()
	if v.otherwise == nil do return t_void
	if !want_value {
		check_statement_expr(v.otherwise)
		return t_void
	}
	otherwise := check_expr(v.otherwise, expected if expected != nil else earlier_says(then))
	joined, ok := join_wrapping(then, otherwise)
	if !ok && float_from_written(then, otherwise, block_written_number(v.then), written_number(v.otherwise)) do joined, ok = join_wrapping(then, otherwise)
	if !ok {
		// Each is what's wanted here, as a member of its union, or as something implementing its interface.
		if expected != nil && assignable(then, expected) && assignable(otherwise, expected) do return expected
		// What's wanted is an interface, and a branch isn't one: why it isn't is what to say, as a `return` of it would.
		if want := prune(expected); want != nil && want.kind == .Named && want.info.kind == .Interface {
			said := false
			if !assignable(then, expected) && len(v.then.stmts) > 0 {
				if last, is_expr := v.then.stmts[len(v.then.stmts) - 1].v.(Expr_Stmt); is_expr {
					coerce(then, expected, last.expr)
					said = true
				}
			}
			if !assignable(otherwise, expected) {
				at := v.otherwise
				if block, is_block := at.v.(Block_Expr); is_block && len(block.block.stmts) > 0 {
					if last, is_expr := block.block.stmts[len(block.block.stmts) - 1].v.(Expr_Stmt); is_expr do at = last.expr
				}
				coerce(otherwise, expected, at)
				said = true
			}
			if said do return t_poison
		}
		error(e.pos, e.end, fmt.tprintf("the branches of this `if` have to agree, but they're `%s` and `%s`", type_name(then), type_name(otherwise)), shared_interface_help(then, otherwise, "let x: %s = if ..."))
		return t_poison
	}
	lift_last(v.then, then, joined)
	lift_value(v.otherwise, otherwise, joined)
	return joined
}

@(private = "file")
check_match :: proc(e: ^Expr, v: Match_Expr, expected: ^Type, want_value: bool) -> ^Type {
	subject := prune(check_expr(v.subject, nil))
	narrow_before := len(c.file.diagnostics)
	defer explain_narrow_var(v.subject, narrow_before)
	if subject.kind == .Var && subject.literal != .None {
		unify(subject, subject.literal == .Int ? t_int : t_float)
		subject = prune(subject)
	}
	result: ^Type
	bad_pattern := false
	arm_types := make([]^Type, len(v.arms), context.temp_allocator)
	for arm, arm_index in v.arms {
		push_scope()
		before_pattern, spelt_before := len(c.file.diagnostics), c.spelling_errors
		check_pattern(arm.pattern, subject)
		// A variant with no dot, or a field left unsaid, is still that pattern, so what the match misses is still said.
		bad_pattern = bad_pattern || len(c.file.diagnostics) - (c.spelling_errors - spelt_before) > before_pattern
		if arm.guard != nil {
			t := check_expr(arm.guard, t_bool)
			coerce(t, t_bool, arm.guard, "a guard")
		}
		if want_value {
			t := lift_branch(arm.body, check_expr(arm.body, expected if expected != nil || result == nil else earlier_says(result)), expected)
			arm_types[arm_index] = t
			if result == nil {
				result = t
			} else {
				joined, ok := join_wrapping(result, t)
				if !ok {
					earlier := true
					for before in v.arms[:arm_index] do earlier = earlier && written_number(before.body)
					if float_from_written(result, t, earlier, written_number(arm.body)) do joined, ok = join_wrapping(result, t)
				}
				if !ok {
					// Each is what's wanted here, as a member of its union, or as something implementing its interface.
					if expected != nil && assignable(result, expected) && assignable(t, expected) {
						result = expected
					} else {
						d := error(arm.body.pos, arm.body.end, fmt.tprintf("the arms of this `match` have to agree, but this is `%s` and an earlier one was `%s`", type_name(t), type_name(result)), shared_interface_help(result, t, "let x: %s = match ..."))
						if arm_index > 0 && arm_types[0] != nil {
							from, to := giving_part(v.arms[0].body)
							relate(d, from, to, fmt.tprintf("this arm is `%s`", type_name(arm_types[0])))
						}
					}
				} else {
					result = joined
				}
			}
		} else {
			check_discarded(arm.body)
		}
		pop_scope()
	}
	// A pattern that's already wrong can't be counted on to cover anything, so reporting what's missing would only add noise.
	if !bad_pattern {
		check_exhaustive(e, v, subject)
		check_reachable(v, subject)
	}
	if result == nil do return t_void if !want_value else t_poison
	for arm, i in v.arms {
		if arm_types[i] != nil do lift_value(arm.body, arm_types[i], result)
	}
	return result
}

// The fields a constructor pattern can see, in order, with their types.
@(private = "file")
Ctor_Shape :: struct {
	label:     string,
	info:      ^Named_Info, // what it's part of, if that's a record or a union
	types:     []^Type,
	names:     []string, // named fields; empty for a payload
	member:    ^Type, // which member of a set this came from, or else the type it's of, which an interface's arm asks whether it implements
}

@(private = "file")
variant_shape :: proc(info: ^Named_Info, args: []^Type, index: int) -> Ctor_Shape {
	variant := info.variants[index]
	shape := Ctor_Shape {
		label = variant.name,
		info  = info,
	}
	if len(variant.payload) > 0 {
		shape.types = make([]^Type, len(variant.payload))
		for p, i in variant.payload do shape.types[i] = subst(p, info.params, args)
		return shape
	}
	shape.types = make([]^Type, len(variant.fields))
	shape.names = make([]string, len(variant.fields))
	for f, i in variant.fields {
		shape.types[i] = subst(f.type, info.params, args)
		shape.names[i] = f.name
	}
	return shape
}

@(private = "file")
record_shape :: proc(t: ^Type) -> Ctor_Shape {
	shape := Ctor_Shape {
		label = t.info.name,
		info  = t.info,
	}
	shape.types = make([]^Type, len(t.info.fields))
	shape.names = make([]string, len(t.info.fields))
	for f, i in t.info.fields {
		shape.types[i] = subst(f.type, t.info.params, t.args)
		shape.names[i] = f.name
	}
	return shape
}

// `UserId(n)`, which unpacks a type of one value.
@(private = "file")
held_shape :: proc(t: ^Type) -> Ctor_Shape {
	types := make([]^Type, 1)
	types[0] = subst(t.info.base, t.info.params, t.args)
	return Ctor_Shape{label = t.info.name, info = t.info, types = types}
}

is_one_value :: #force_inline proc(t: ^Type) -> bool {
	return t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil
}

// Whether `value.name` reads what a type of one value holds, which is `value` itself in memory and on the wire.
reads_held :: proc(t: ^Type, name: string) -> bool {
	return is_one_value(t) && is_held_name(t.info.type_decl, name)
}

// The possible constructors of a type, or false if there are too many to list, such as every string.
constructors :: proc(t: ^Type) -> ([]Ctor_Shape, bool) {
	t := prune(t)
	out := make([dynamic]Ctor_Shape, context.temp_allocator)
	#partial switch t.kind {
	case .Prim:
		if t.prim == .Bool {
			append(&out, Ctor_Shape{label = "true"})
			append(&out, Ctor_Shape{label = "false"})
			return out[:], true
		}
		return nil, false
	case .Named:
		if t.info.kind == .Union {
			for _, i in t.info.variants {
				shape := variant_shape(t.info, t.args, i)
				shape.member = t
				append(&out, shape)
			}
			return out[:], true
		}
		if t.info.kind == .Record {
			shape := record_shape(t)
			shape.member = t
			append(&out, shape)
			return out[:], true
		}
		if is_one_value(t) {
			shape := held_shape(t)
			shape.member = t
			append(&out, shape)
			return out[:], true
		}
		return nil, false
	case .Variant:
		shape := variant_shape(t.info, t.args, t.variant)
		shape.member = t
		append(&out, shape)
		return out[:], true
	case .Set:
		for m in type_members(t) {
			member := prune(m)
			// A union in a set contributes each of its variants.
			#partial switch member.kind {
			case .Named:
				if member.info.kind == .Union {
					for _, i in member.info.variants {
						shape := variant_shape(member.info, member.args, i)
						shape.member = member
						append(&out, shape)
					}
				} else if member.info.kind == .Record {
					shape := record_shape(member)
					shape.member = member
					append(&out, shape)
				} else if is_one_value(member) {
					shape := held_shape(member)
					shape.member = member
					append(&out, shape)
				} else {
					append(&out, Ctor_Shape{label = member.info.name, member = member})
				}
			case .Variant:
				shape := variant_shape(member.info, member.args, member.variant)
				shape.member = member
				append(&out, shape)
			case:
				append(&out, Ctor_Shape{label = type_name(member), member = member})
			}
		}
		return out[:], true
	}
	return nil, false
}

@(private = "file")
check_pattern :: proc(p: ^Pattern, subject: ^Type) {
	subject := prune(subject)
	switch v in p.v {
	case Pat_Wild:
	case Pat_Bind:
		c.bindings[p] = declare(v.name, subject, false, p.pos, p.end)
	case Pat_Lit:
		char_as_byte(v.value, subject)
		t := check_expr(v.value, subject)
		coerce(t, subject, v.value, "this pattern", may_lift = false)
	case Pat_Typed:
		t := v.resolved if v.resolved != nil else resolve_type(v.type, type_params_in_scope())
		// A member that has an interface's methods and doesn't say it's one is most likely meant to be one, and the arm would pass it by. One held as
		// an interface is asked what it holds, whatever methods the interface has.
		if pt := prune(t); pt.kind == .Named && pt.info.kind == .Interface {
			members := subject.kind == .Set ? type_members(subject) : []^Type{subject}
			for m in members {
				if held_as_interface(m) do continue
				if said, fix := undeclared(m, pt); said != "" {
					error(p.pos, p.end, said, fix)
					break
				}
			}
		}
		if subject.kind != .Poison && !pattern_type_fits(t, subject) && !pattern_asks(t, subject) && !errors_within(p.pos, p.end) {
			if held_as_interface(subject) && implements(t, subject) == "" {
				// What it holds may well be that type, but a value held as an interface is asked for another interface only.
				error(p.pos, p.end, fmt.tprintf("a value held as `%s` can be asked for another interface, not for the type `%s`", type_name(subject), type_name(t)), fmt.tprintf("Hold it as `%s | ...` to tell its types apart, or give `%s` a method that says.", type_name(t), type_name(subject)))
			} else {
				error(p.pos, p.end, fmt.tprintf("this value is `%s`, so it can never be `%s`", type_name(subject), type_name(t)))
			}
		}
		c.pattern_types[p] = t
		// A variant matched out is meant, and stays one wherever it's handed. One written is already (`resolve_type_name`), but not one `v.of` made.
		c.bindings[p] = declare(v.name, taken_apart(t), false, p.pos, p.pos.offset + len(v.name))
	case Pat_Alt:
		check_alt_pattern(v, subject)
	case Pat_Ctor:
		if constant := constant_in_pattern(p, v, subject); constant != nil {
			p.v = Pat_Lit{constant}
			check_pattern(p, subject)
			return
		}
		check_ctor_pattern(p, v, subject)
	case Pat_Range:
		char_as_byte(v.from, subject)
		char_as_byte(v.to, subject)
		from := check_expr(v.from, subject)
		to := check_expr(v.to, subject)
		if coerce(from, subject, v.from, "this pattern", may_lift = false) do coerce(to, subject, v.to, "this pattern", may_lift = false)
		if f := prune(from); f.kind == .Prim && is_float_prim(f.prim) {
			error(p.pos, p.end, "a range in a pattern has to be of whole numbers or characters", "Compare in a guard: `x if x >= 0.5 && x <= 1.0 =>`.")
		} else if low, high, is_char, spanned := pattern_span(p); spanned && low > high {
			if is_char {
				error(p.pos, p.end, "this range is empty, because its first character comes after its last", fmt.tprintf("Write `'%c'..='%c'`.", rune(high), rune(low)))
			} else {
				error(p.pos, p.end, "this range is empty, because it starts after it ends", fmt.tprintf("Write `%d..=%d`.", high, low))
			}
		}
	}
}

// A character in a pattern on a whole number, or compared with one, is its byte, as in `match text.byteAt(at) { '+' => ... }` and
// `b == ' '`, which is how protocol and parser code reads. Only an ASCII one is a byte: any other takes more than one in UTF-8. It's the number
// from here on, as if `43` had been written, and nowhere else does a `Char` become one.
@(private = "file")
char_as_byte :: proc(e: ^Expr, want: ^Type, other: ^Expr = nil) {
	if e == nil || want == nil do return
	v, is_char := e.v.(Char_Lit)
	w := prune(want)
	if !is_char || w.kind != .Prim || !is_int_prim(w.prim) do return
	append(&c.rewrites, Rewrite{e, e^})
	if v.value >= 0x80 {
		bytes, _ := utf8.encode_rune(v.value)
		size := utf8.rune_size(v.value)
		listed := make([dynamic]string, context.temp_allocator)
		for b in bytes[:size] do append(&listed, fmt.tprintf("0x%02X", b))
		help := fmt.tprintf("Read a whole character with `.charAt(at)` or `.peek(at)`, which give a `Char` to compare with it, or compare its bytes one at a time: %s.", strings.join(listed[:], ", ", context.temp_allocator))
		// `c.code() == 'é'`: a character's code is its number in Unicode, not a byte.
		if other != nil {
			if call, is_call := other.v.(Call); is_call && len(call.args) == 0 {
				if field, is_field := call.callee.v.(Field_Expr); is_field && field.name == "code" && field.base.type != nil && prune(field.base.type).kind == .Prim && prune(field.base.type).prim == .Char {
					help = fmt.tprintf("`%s` is a number in Unicode, so compare the characters, `%s == %s`, or with its number, `0x%X`.", written(other), written(field.base), written(e), v.value)
				}
			}
		}
		error(e.pos, e.end, fmt.tprintf("`%s` takes %d bytes in UTF-8, so it can't stand for one byte here", written(e, "this character"), size), help)
		e.v = Ident{"<error>"}
		return
	}
	e.v = Int_Lit{fmt.aprintf("%d", int(v.value))}
}


// Whether a bare name is a constant's too, which has been said where the pattern was read as one or the other.
@(private = "file")
names_a_constant :: proc(name: string, pos: Pos, end: int) -> bool {
	if lookup(name) != nil do return false
	binding, _ := const_in_scope(name, pos, end, true)
	return binding != nil
}

// `LIMIT =>`, `Tally.START =>` or `limits.MAX =>`: an uppercase name that's a constant compares with `==`, so this returns the constant as an
// expression, for the pattern to treat as a literal. Nil for the usual pattern, a variant or a record.
@(private = "file")
constant_in_pattern :: proc(p: ^Pattern, v: Pat_Ctor, subject: ^Type) -> ^Expr {
	if v.dotted || v.has_args || v.has_fields || len(v.parts) == 0 || len(v.parts) > 3 do return nil
	parts := v.parts
	name := parts[len(parts) - 1]
	end := p.pos.offset + len(parts[0])
	for part in parts[1:] do end += 1 + len(part)
	binding: ^Binding
	switch len(parts) {
	case 1:
		if lookup(name) != nil do return nil
		binding, _ = const_in_scope(name, p.pos, end, true)
	case 2:
		if info, is_type := type_in_scope(parts[0], p.pos, end, true); is_type {
			binding = info.consts[name]
		} else if pkg := qualifier_in_scope(parts[0], p.pos, end, true); pkg != nil {
			binding = pkg.consts[name]
		}
	case 3:
		if pkg := qualifier_in_scope(parts[0], p.pos, end, true); pkg != nil {
			if info, ok := pkg.types[parts[1]]; ok do binding = info.consts[name]
		}
	}
	if binding == nil do return nil
	shown := strings.join(parts, ".", context.temp_allocator)
	if _, is_variant := resolve_ctor(v, subject, p.pos); is_variant {
		error(p.pos, end, fmt.tprintf("`%s` could be the constant or the variant of `%s`", shown, type_name(subject)), fmt.tprintf("Write `.%s` for the variant, or `x if x == %s =>` for the constant.", name, shown))
		return nil
	}
	// The name and the fields after it, as they'd be written in an expression.
	at := p.pos
	e := new_expr_at(at, at.offset + len(parts[0]), Ident{parts[0]})
	offset := at.offset + len(parts[0])
	for part in parts[1:] {
		name_pos := Pos{offset + 1, at.line, at.col + i32(offset + 1 - at.offset)}
		e = new_expr_at(at, name_pos.offset + len(part), Field_Expr{e, part, name_pos, name_pos.offset + len(part), nil})
		offset = name_pos.offset + len(part)
	}
	return e
}

new_expr_at :: proc(pos: Pos, end: int, v: Expr_Variant) -> ^Expr {
	e := new(Expr)
	e.pos, e.end, e.v = pos, end, v
	return e
}

// The span of characters or whole numbers a literal or range pattern covers.
@(private = "file")
pattern_span :: proc(p: ^Pattern) -> (low, high: i64, is_char, ok: bool) {
	value_of :: proc(e: ^Expr) -> (value: i64, is_char, ok: bool) {
		#partial switch v in e.v {
		case Char_Lit:
			return i64(v.value), true, true
		case Int_Lit:
			digits, _ := strings.remove_all(v.text, "_", context.temp_allocator)
			n, parsed := strconv.parse_i64(digits)
			return n, false, parsed
		case Unary:
			if v.op != .Neg do return 0, false, false
			n, _, parsed := value_of(v.value)
			if _, is_int := v.value.v.(Int_Lit); !is_int do return 0, false, false
			return -n, false, parsed
		}
		return 0, false, false
	}
	#partial switch v in p.v {
	case Pat_Lit:
		value, char, found := value_of(v.value)
		return value, value, char, found
	case Pat_Range:
		from, from_char, from_ok := value_of(v.from)
		to, to_char, to_ok := value_of(v.to)
		if from_ok && to_ok && from_char == to_char do return from, to, from_char, true
	}
	return 0, 0, false, false
}

// `A(x) | B(x)`: whichever option matches, `x` is one variable, so every option has to bind the same names to the same types.
@(private = "file")
check_alt_pattern :: proc(v: Pat_Alt, subject: ^Type) {
	first: ^Scope
	for option, i in v.options {
		// Keep the first option's names to compare with every later option.
		scope := new(Scope)
		scope.parent = c.scope
		c.scope = scope
		check_pattern(option, subject)
		c.scope = scope.parent
		if i == 0 {
			first = scope
			continue
		}
		for n in first.bindings {
			if _, bound := scope_get(scope, n.name); !bound {
				error(option.pos, option.end, fmt.tprintf("every option of a `|` has to bind the same names, but this one doesn't bind `%s`", n.name))
			}
		}
		keys := make([dynamic]rawptr, context.temp_allocator)
		pattern_binding_keys(option, &keys)
		for key in keys {
			b, bound := c.bindings[key]
			if !bound do continue
			same, shared := scope_get(first, b.name)
			if !shared {
				error(b.pos, b.end, fmt.tprintf("every option of a `|` has to bind the same names, but `%s` isn't in the first one", b.name))
			} else if !unify(same.type, b.type) {
				error(b.pos, b.end, fmt.tprintf("`%s` is `%s` here, but `%s` in the first option of this `|`", b.name, type_name(b.type), type_name(same.type)))
			} else {
				c.bindings[key] = same
				b.used = true // it's the first option's name that gets used
			}
		}
	}
	if first == nil do return
	for n in first.bindings {
		if existing, taken := scope_get(c.scope, n.name); taken && existing != nil {
			relate(error(n.binding.pos, n.binding.end, fmt.tprintf("`%s` is already declared in this block", n.name)), existing.pos, existing.end, "first declared here")
		}
		scope_put(c.scope, n.name, n.binding)
	}
}

@(private = "file")
pattern_type_fits :: proc(t, subject: ^Type) -> bool {
	t, subject := prune(t), prune(subject)
	if t.kind == .Poison do return true
	if subject.kind == .Set {
		for m in type_members(subject) {
			if pattern_type_fits(t, m) do return true
		}
		return false
	}
	if t.kind == .Variant && subject.kind == .Named && t.info == subject.info do return true
	return types_equal(t, subject)
}

// An arm that asks rather than states: what a `T` turns out to be, unknown until it's generated, or whether a value implements an interface. For a `T` it
// covers nothing, so a `match` needs an arm for the rest. For a union, it covers the members that implement it, so adding one that doesn't stops the `match` compiling.
// A value held as one interface can be asked for another, and that covers nothing either: see `held_as_interface`.
pattern_asks :: proc(t, subject: ^Type) -> bool {
	t, subject := prune(t), prune(subject)
	if subject.kind == .Param do return true
	asks_interface := t.kind == .Named && t.info.kind == .Interface
	if subject.kind == .Set {
		for m in type_members(subject) {
			m := prune(m)
			if m.kind == .Param do return true
			if asks_interface && (implements(m, t) == "" || held_as_interface(m)) do return true
		}
		return false
	}
	return asks_interface && (implements(subject, t) == "" || held_as_interface(subject))
}

// A value of an interface holds a value of a type that says it, which can say another too: a `format.SaysWhere` can be asked whether it's an
// `http.HttpError`. Which types it can be is the whole program's to say, so an arm that asks is never refused, and
// one no type can take costs nothing.
held_as_interface :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t.kind == .Named && t.info.kind == .Interface && !is_bound_only(t.info)
}

// Where the checker kept each binding a pattern makes, for whatever goes through them later.
pattern_binding_keys :: proc(p: ^Pattern, out: ^[dynamic]rawptr) {
	switch v in p.v {
	case Pat_Wild, Pat_Lit, Pat_Range:
	case Pat_Bind, Pat_Typed:
		append(out, rawptr(p))
	case Pat_Alt:
		for option in v.options do pattern_binding_keys(option, out)
	case Pat_Ctor:
		for a in v.args do pattern_binding_keys(a, out)
		for &f in v.fields {
			if f.pattern == nil {
				append(out, rawptr(&f))
			} else {
				pattern_binding_keys(f.pattern, out)
			}
		}
	}
}

pattern_binds :: proc(p: ^Pattern) -> bool {
	switch v in p.v {
	case Pat_Wild, Pat_Lit, Pat_Range:
		return false
	case Pat_Bind, Pat_Typed:
		return true
	case Pat_Alt:
		for o in v.options {
			if pattern_binds(o) do return true
		}
		return false
	case Pat_Ctor:
		for a in v.args {
			if pattern_binds(a) do return true
		}
		for f in v.fields {
			if f.pattern == nil || pattern_binds(f.pattern) do return true
		}
		return false
	}
	return false
}

// Which constructor a pattern means for this subject. Names resolve against the subject's type, so `Draft` is enough.
@(private = "file")
resolve_ctor :: proc(v: Pat_Ctor, subject: ^Type, pos: Pos) -> (shape: Ctor_Shape, found: bool) {
	subject := prune(subject)
	parts := v.parts
	name := parts[len(parts) - 1]
	// `time.Weekday.Monday` or `ui.Point { x, y }`, which have to be that package's.
	if len(parts) >= 2 {
		if pkg, is_package := ctor_package(v, pos); is_package && subject.kind != .Set {
			// `json.Value.Text(s)`: a prelude type that a library's import names is that package's too.
			if (subject.kind != .Named && subject.kind != .Variant) || subject.info.pkg != pkg && (pkg.types[subject.info.name] or_else nil) != subject.info do return {}, false
			parts = parts[1:]
		}
	}
	owner := parts[0] if len(parts) >= 2 else ""
	// `fs.Kind.Dir`, or `fs.Info { ... }`: a type under a prelude namespace is known by both parts.
	if len(parts) >= 2 && lookup(parts[0]) == nil {
		if under := namespaced_type(parts[0], parts[1]); under != nil {
			if len(parts) == 2 do name = under.name
			owner = under.name if len(parts) >= 3 else ""
		}
	}
	// An alias is another name for its type, in a pattern as anywhere: `S.Dot` after `alias S = Shape`, or `IntBox { v }` after `alias IntBox = Box<int>`.
	owner = seen_through(owner, pos)
	#partial switch subject.kind {
	case .Named:
		if subject.info.kind == .Union {
			if owner != "" && owner != subject.info.name do return {}, false
			for variant, i in subject.info.variants {
				if variant.name == name do return variant_shape(subject.info, subject.args, i), true
			}
			// `Round { radius }` after `alias Round = Shape.Circle`.
			if t := aliased(name, pos); owner == "" && !v.dotted && t != nil && t.kind == .Variant && t.info == subject.info do return variant_shape(subject.info, subject.args, t.variant), true
			return {}, false
		}
		if subject.info.kind == .Record && seen_through(name, pos) == subject.info.name do return record_shape(subject), true
		if is_one_value(subject) && seen_through(name, pos) == subject.info.name && owner == "" do return held_shape(subject), true
	case .Variant:
		if owner != "" && owner != subject.info.name do return {}, false
		if subject.info.variants[subject.variant].name == name do return variant_shape(subject.info, subject.args, subject.variant), true
	case .Set:
		for m in type_members(subject) {
			if shape, ok := resolve_ctor(v, m, pos); ok do return shape, true
		}
	}
	return {}, false
}

// The name of the type an alias in a pattern stands for, or the name as written when it isn't one.
@(private = "file")
seen_through :: proc(name: string, pos: Pos) -> string {
	if t := aliased(name, pos); t != nil && t.kind == .Named do return t.info.name
	return name
}

// What an alias in a pattern stands for, or nil when the name isn't one.
@(private = "file")
aliased :: proc(name: string, pos: Pos) -> ^Type {
	if name == "" || lookup(name) != nil do return nil
	info, found := type_in_scope(name, pos, pos.offset + len(name), true)
	if !found || !is_alias(info) || info.resolving do return nil
	return prune(resolve_named_quietly(info))
}

@(private = "file")
ctor_package :: proc(v: Pat_Ctor, pos: Pos) -> (^Package, bool) {
	if len(v.parts) < 2 do return nil, false
	pkg := qualifier_in_scope(v.parts[0], pos, pos.offset, true)
	return pkg, pkg != nil
}

// `Widget { ... }` on an `a.Widget | b.Widget`: taking the first would then complain about the fields of the wrong one.
@(private = "file")
report_ambiguous_ctor :: proc(v: Pat_Ctor, subject: ^Type, p: ^Pattern, name: string) -> bool {
	if subject.kind != .Set || len(v.parts) != 1 do return false
	shown :: proc(shape: Ctor_Shape) -> string {
		if shape.label == shape.info.name do return qualified_name(shape.info)
		return fmt.tprintf("%s.%s", qualified_name(shape.info), shape.label)
	}
	first: Ctor_Shape
	seen := false
	for m in type_members(subject) {
		shape, ok := resolve_ctor(v, m, p.pos)
		if !ok do continue
		if seen && shape.info != first.info {
			error(p.pos, p.pos.offset + len(name), fmt.tprintf("`%s` could be `%s` or `%s`", name, shown(first), shown(shape)), fmt.tprintf("Say which one, as in `%s`.", shown(first)))
			return true
		}
		first, seen = shape, true
	}
	return false
}

// Reports nothing, but still declares what a pattern binds, so later uses don't report errors too.
@(private = "file")
declare_poisoned :: proc(v: Pat_Ctor) {
	for a in v.args do check_pattern(a, t_poison)
	for f in v.fields {
		if f.pattern != nil {
			check_pattern(f.pattern, t_poison)
		} else {
			declare(f.name, t_poison, false, f.pos, f.end)
		}
	}
}

@(private = "file")
check_ctor_pattern :: proc(p: ^Pattern, v: Pat_Ctor, subject: ^Type) {
	if subject.kind == .Poison {
		declare_poisoned(v)
		return
	}
	if pkg, is_package := ctor_package(v, p.pos); is_package && pkg.failed {
		declare_poisoned(v)
		return
	}
	name := v.parts[len(v.parts) - 1]
	// A map's entry is a named pair, so `for (k, v) in map.entries()` reads it as a `key` and a `value`.
	if strings.has_prefix(name, "$Tuple") && len(v.fields) == 2 && subject.kind == .Named && subject.info == c.prelude.types["MapEntry"] {
		v.parts[len(v.parts) - 1] = "MapEntry"
		v.fields[0].name, v.fields[1].name = "key", "value"
		check_ctor_pattern(p, v, subject)
		return
	}
	if strings.has_prefix(name, "$Tuple") && subject.kind != .Set {
		if subject.kind != .Named || !subject.info.is_tuple {
			error(p.pos, p.end, fmt.tprintf("this pattern takes a tuple apart, but the value is `%s`", type_name(subject)))
			declare_poisoned(v)
			return
		}
		if len(subject.args) != len(v.fields) {
			error(p.pos, p.end, fmt.tprintf("this tuple holds %d values, but the pattern has %d", len(subject.args), len(v.fields)))
			declare_poisoned(v)
			return
		}
	}
	if report_ambiguous_ctor(v, subject, p, name) {
		declare_poisoned(v)
		return
	}
	shape, found := resolve_ctor(v, subject, p.pos)
	if found do (&p.v.(Pat_Ctor)).info = shape.info
	// Where the name ends as written: `.Draft`, `Draft` or `Order.Draft`.
	name_end := p.pos.offset + (v.dotted ? 1 + len(name) : len(strings.join(v.parts, ".", context.temp_allocator)))
	if found && shape.info != nil && !shape.info.is_pub && !shape.info.is_prelude && shape.info.pkg != c.pkg {
		error(p.pos, name_end, fmt.tprintf("`%s` is private to `%s`", shape.info.name, shape.info.pkg.path), "Only what's declared with `pub` can be used outside its package.")
	}
	if !found {
		if is_completing(name) {
			complete_patterns(subject)
			declare_poisoned(v)
			return
		}
		ctors, listed := constructors(subject)
		names := make([dynamic]string, context.temp_allocator)
		if listed {
			for ctor in ctors do append(&names, ctor.label)
		}
		help := ""
		if close := closest_name(name, names[:]); close != "" {
			help = fmt.tprintf("Did you mean `%s`?", close)
		} else if len(names) > 0 {
			help = fmt.tprintf("It can be `%s`.", strings.join(names[:], "`, `", context.temp_allocator))
		}
		error(p.pos, name_end, fmt.tprintf("`%s` can't be `%s`", type_name(subject), name), help)
		declare_poisoned(v)
		return
	}
	// An alias's name is its type's from here on, which is what code is generated from.
	if shape.label != name && aliased(name, p.pos) != nil {
		append(&c.pattern_rewrites, Pattern_Rewrite{p, p^})
		parts := slice.clone(v.parts)
		parts[len(parts) - 1] = shape.label
		(&p.v.(Pat_Ctor)).parts = parts
		(&p.v.(Pat_Ctor)).written = name
	}

	// `Draft =>` reads as a constant would, and isn't a value anywhere else: a variant is `.Draft` or `Order.Draft`. `Some`, `None`,
	// `Ok` and `Err` are the bare ones.
	if !v.dotted && len(v.parts) == 1 && shape.info != nil && shape.info.kind == .Union && shape.label == name && shape.info != option_info && shape.info != result_info && !names_a_constant(name, p.pos, name_end) {
		c.spelling_errors += 1
		fixed(error(p.pos, name_end, fmt.tprintf("a variant in a pattern is written `.%s`, or `%s.%s`", name, shape.info.name, name), "A bare name with a capital is a constant to compare with."), p.pos.offset, p.pos.offset, ".")
	}
	if v.has_args && shape.info != nil && shape.info.kind == .Distinct do check_may_read(shape.info, p.pos, p.end)
	if v.has_args {
		if len(shape.names) > 0 {
			error(p.pos, p.end, fmt.tprintf("`%s` has named fields, so its pattern is written `%s {{ ... }}`", name, name))
			for a in v.args do check_pattern(a, t_poison)
		} else if len(v.args) != len(shape.types) {
			error(p.pos, p.end, fmt.tprintf("`%s` holds %d value%s, but this pattern has %d", name, len(shape.types), len(shape.types) == 1 ? "" : "s", len(v.args)))
			for a in v.args do check_pattern(a, t_poison)
		} else {
			for a, i in v.args do check_pattern(a, shape.types[i])
		}
	}
	if v.has_fields {
		refused := false // a field it can't have, which is said, and leaves nothing to say of the ones it doesn't name
		for &f in v.fields {
			field_type: ^Type
			for n, i in shape.names {
				if n == f.name do field_type = shape.types[i]
			}
			if field_type == nil && is_completing(f.name) {
				complete_pattern_fields(shape.names, shape.types)
				field_type = t_poison
			} else if field_type == nil {
				help := ""
				if close := closest_name(f.name, shape.names); close != "" do help = fmt.tprintf("Did you mean `%s`?", close)
				error(f.pos, f.end, fmt.tprintf("`%s` has no field called `%s`", name, f.name), help)
				field_type = t_poison
				refused = true
			} else if shape.info != nil && is_library_type(shape.info) && names_internal(f.name) {
				// A library's own field, which a pattern can't read any more than `.` can: see `check_field_is_visible`.
				error(f.pos, f.end, fmt.tprintf("`%s` has no field called `%s`", name, f.name), NOTHING_BY_THAT_NAME)
				field_type = t_poison
				refused = true
			} else if shape.info != nil && field_is_hidden(shape.info, f.name) {
				// A pattern reads what `.` would, so a method of the same name is how to have it, as `p.code()` for a `format.ProblemIn`.
				help := f.name in shape.info.methods ? fmt.tprintf("A pattern can't read it, as `.%s` can't. Name the whole value, as `p => ...`, and call `p.%s()`, which `%s` has for it.", f.name, f.name, qualified_name(shape.info)) : "An `opaque` type only shows the fields marked `pub`."
				error(f.pos, f.end, fmt.tprintf("the field `%s` of `%s` is private to `%s`", f.name, qualified_name(shape.info), shape.info.pkg.path), help)
				field_type = t_poison
				refused = true
			}
			if f.pattern != nil {
				check_pattern(f.pattern, field_type)
			} else {
				c.bindings[&f] = declare(f.name, field_type, false, f.pos, f.end)
			}
		}
		// Every field is named, or `..` says the rest are left out: a field added later is then noticed here.
		if !v.rest && !refused && !strings.has_prefix(name, "$Tuple") && name != "MapEntry" {
			left := make([dynamic]string, context.temp_allocator)
			for n in shape.names {
				named := false
				for f in v.fields do named = named || f.name == n
				if !named && !(shape.info != nil && (field_is_hidden(shape.info, n) || library_own_field(shape.info, n))) do append(&left, n)
			}
			if len(left) > 0 {
				c.spelling_errors += 1
				said := error(p.pos, p.end, fmt.tprintf("this pattern says nothing of `%s`", strings.join(left[:], "`, `", context.temp_allocator)), fmt.tprintf("Name %s, as in `%s: _`, or end the pattern with `..` for the fields it leaves out.", len(left) == 1 ? "it" : "each", left[0]))
				if len(v.fields) > 0 {
					last := v.fields[len(v.fields) - 1]
					at := last.pattern != nil ? last.pattern.end : last.end
					fixed(said, at, at, ", ..")
				} else if text := checked_text(); p.end > 0 && p.end <= len(text) && text[p.end - 1] == '}' {
					fixed(said, p.end - 1, p.end - 1, "..")
				}
			}
		}
	}
}

@(private = "file")
check_exhaustive :: proc(e: ^Expr, v: Match_Expr, subject: ^Type) {
	if prune(subject).kind == .Poison do return
	if written_wrong(e.pos.offset, e.end) do return
	if prune(subject).kind == .Var do return
	rows := make([dynamic][]^Pattern, context.temp_allocator)
	for arm in v.arms {
		if arm.guard != nil do continue // a guard might not hold, so it can't make a match complete
		row := make([]^Pattern, 1, context.temp_allocator)
		row[0] = arm.pattern
		append(&rows, row)
	}
	types := make([]^Type, 1, context.temp_allocator)
	types[0] = subject
	witness, missing := find_missing(rows[:], types)
	if missing {
		error(e.pos, e.pos.offset + 5, fmt.tprintf("this `match` doesn't handle `%s`", witness), "Add an arm for it, or `_ => ...` if the rest really don't matter.")
	}
}

// An arm that can never run is always a mistake, usually a lowercase name meant as a variant: `mon =>` binds a new variable,
// matches everything, and quietly takes every value meant for the arms after it.
@(private = "file")
check_reachable :: proc(v: Match_Expr, subject: ^Type) {
	if kind := prune(subject).kind; kind == .Poison || kind == .Var do return
	// `v.of(x)` is made into a match whose `_` can't run once `x` is known to be that variant, which is right for that instance and no mistake of anyone's.
	if len(v.arms) > 0 {
		if typed, is_typed := v.arms[0].pattern.v.(Pat_Typed); is_typed && typed.name == "$of" do return
	}
	// A pattern that couldn't be read has been reported, and could have been anything.
	for arm in v.arms {
		if wild, is_wild := arm.pattern.v.(Pat_Wild); is_wild && wild.failed do return
	}
	types := make([]^Type, 1, context.temp_allocator)
	types[0] = subject
	rows := make([dynamic][]^Pattern, context.temp_allocator)
	for arm, i in v.arms {
		if arm.guard == nil && i < len(v.arms) - 1 && is_catch_all(arm.pattern) {
			report_catch_all(arm.pattern, subject)
			return
		}
		options := pattern_row(arm.pattern)
		if alt, is_alt := arm.pattern.v.(Pat_Alt); is_alt do options = alt.options
		seen := make([dynamic][]^Pattern, context.temp_allocator)
		append(&seen, ..rows[:])
		for option in options {
			row := pattern_row(option)
			if !useful(seen[:], row, types) do report_unreachable(option, len(options) > 1, v.arms[:i], types)
			append(&seen, row)
		}
		if arm.guard == nil do append(&rows, pattern_row(arm.pattern))
	}
}

// A value this one pattern wouldn't match, if there is one.
@(private = "file")
pattern_misses :: proc(p: ^Pattern, subject: ^Type) -> (string, bool) {
	types := make([]^Type, 1, context.temp_allocator)
	types[0] = subject
	rows := make([][]^Pattern, 1, context.temp_allocator)
	rows[0] = pattern_row(p)
	return find_missing(rows, types)
}

@(private = "file")
pattern_row :: proc(p: ^Pattern) -> []^Pattern {
	row := make([]^Pattern, 1, context.temp_allocator)
	row[0] = p
	return row
}

@(private = "file")
report_catch_all :: proc(p: ^Pattern, subject: ^Type) {
	bind, is_bind := p.v.(Pat_Bind)
	if !is_bind {
		error(p.pos, p.end, "`_` matches everything, so the arms after it can never run", "Move it to the end.")
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	if ctors, listed := constructors(subject); listed {
		for ctor in ctors do append(&names, ctor.label)
	}
	help := fmt.tprintf("A lowercase name in a pattern makes a new variable. To compare with one that already exists, use a guard: `x if x == %s => ...`.", bind.name)
	if close := closest_name(bind.name, names[:]); close != "" do help = fmt.tprintf("A lowercase name in a pattern makes a new variable. Did you mean `%s`?", close)
	error(p.pos, p.end, fmt.tprintf("`%s` matches everything, so the arms after it can never run", bind.name), help)
}

@(private = "file")
report_unreachable :: proc(p: ^Pattern, is_option: bool, earlier: []Match_Arm, types: []^Type) {
	what := is_option ? "this option" : "this arm"
	for arm in earlier {
		if arm.guard != nil do continue
		rows := make([][]^Pattern, 1, context.temp_allocator)
		rows[0] = pattern_row(arm.pattern)
		if !useful(rows, pattern_row(p), types) {
			d := error(p.pos, p.end, fmt.tprintf("%s can never run, because an earlier arm already handles everything it matches", what), "Take it out, or put it before that arm.")
			relate(d, arm.pattern.pos, arm.pattern.end, "this arm handles it")
			return
		}
	}
	error(p.pos, p.end, fmt.tprintf("%s can never run, because what comes before it already handles everything it matches", what))
}

// A key that's equal for two literal patterns of the same value. Empty for one that isn't known until the program runs.
@(private = "file")
literal_key :: proc(e: ^Expr, negative := false) -> string {
	#partial switch v in e.v {
	case Int_Lit:
		digits, _ := strings.remove_all(v.text, "_", context.temp_allocator)
		value, ok := strconv.parse_u64(digits)
		if !ok do return ""
		if t := prune(e.type); t != nil && t.kind == .Prim && is_float_prim(t.prim) do return fmt.tprintf("%v", negative ? -f64(value) : f64(value))
		return fmt.tprintf("%s%d", negative && value != 0 ? "-" : "", value)
	case Float_Lit:
		digits, _ := strings.remove_all(v.text, "_", context.temp_allocator)
		value, ok := strconv.parse_f64(digits)
		if !ok do return ""
		return fmt.tprintf("%v", negative && value != 0 ? -value : value)
	case String_Lit:
		return len(v.parts) == 0 ? fmt.tprintf("\"%s", v.segments[0]) : ""
	case Unary:
		if v.op == .Neg do return literal_key(v.value, !negative)
	}
	return ""
}

// Whether some value gets past `rows` and matches `q`. The other half of Maranget's algorithm, and when in doubt the answer is yes:
// wrongly calling an arm unreachable would reject a good program.
@(private = "file")
useful :: proc(rows: [][]^Pattern, q: []^Pattern, types: []^Type) -> bool {
	if len(types) == 0 do return len(rows) == 0
	if len(rows) == 0 do return true
	if alt, is_alt := q[0].v.(Pat_Alt); is_alt {
		for option in alt.options {
			row := make([]^Pattern, len(q), context.temp_allocator)
			copy(row, q)
			row[0] = option
			if useful(rows, row, types) do return true
		}
		return false
	}
	rows := expand_alts(rows)
	rest_q, rest_types := q[1:], types[1:]

	// Covered only if one arm holds all of it. Several that cover it only between them count as not covering it, which is the safe way round.
	if low, high, is_char, spanned := pattern_span(q[0]); spanned {
		matching := make([dynamic][]^Pattern, context.temp_allocator)
		for row in rows {
			row_low, row_high, row_char, row_spanned := pattern_span(row[0])
			if is_catch_all(row[0]) || (row_spanned && row_char == is_char && row_low <= low && high <= row_high) do append(&matching, row[1:])
		}
		return useful(matching[:], rest_q, rest_types)
	}

	if lit, is_lit := q[0].v.(Pat_Lit); is_lit {
		if _, is_bool := lit.value.v.(Bool_Lit); !is_bool {
			key := literal_key(lit.value)
			matching := make([dynamic][]^Pattern, context.temp_allocator)
			for row in rows {
				other, row_is_lit := row[0].v.(Pat_Lit)
				if is_catch_all(row[0]) || (row_is_lit && key != "" && literal_key(other.value) == key) do append(&matching, row[1:])
			}
			return useful(matching[:], rest_q, rest_types)
		}
	}

	ctors, listed := constructors(types[0])
	all_catch_all := is_catch_all(q[0])
	for row in rows do all_catch_all = all_catch_all && is_catch_all(row[0])
	if !listed || len(ctors) == 0 || all_catch_all {
		default_rows := make([dynamic][]^Pattern, context.temp_allocator)
		for row in rows {
			if is_catch_all(row[0]) do append(&default_rows, row[1:])
			else if _, is_typed := row[0].v.(Pat_Typed); is_typed && pattern_type_fits(c.pattern_types[row[0]], types[0]) do append(&default_rows, row[1:])
		}
		return useful(default_rows[:], rest_q, rest_types)
	}

	matched_any := false
	for ctor in ctors {
		fields, accepted := pattern_matches_ctor(q[0], ctor)
		if !accepted do continue
		matched_any = true
		specialized := make([dynamic][]^Pattern, context.temp_allocator)
		for row in rows {
			inner, ok := pattern_matches_ctor(row[0], ctor)
			if !ok do continue
			combined := make([]^Pattern, len(inner) + len(row) - 1, context.temp_allocator)
			copy(combined, inner)
			copy(combined[len(inner):], row[1:])
			append(&specialized, combined)
		}
		combined_q := make([]^Pattern, len(fields) + len(rest_q), context.temp_allocator)
		copy(combined_q, fields)
		copy(combined_q[len(fields):], rest_q)
		inner_types := make([]^Type, len(ctor.types) + len(rest_types), context.temp_allocator)
		copy(inner_types, ctor.types)
		copy(inner_types[len(ctor.types):], rest_types)
		if useful(specialized[:], combined_q, inner_types) do return true
	}
	return !matched_any
}

@(private = "file")
expand_alts :: proc(rows: [][]^Pattern) -> [][]^Pattern {
	out := make([dynamic][]^Pattern, context.temp_allocator)
	for row in rows {
		if len(row) == 0 {
			append(&out, row)
			continue
		}
		if alt, is_alt := row[0].v.(Pat_Alt); is_alt {
			expanded := make([dynamic][]^Pattern, context.temp_allocator)
			for option in alt.options {
				copy_row := make([]^Pattern, len(row), context.temp_allocator)
				copy(copy_row, row)
				copy_row[0] = option
				append(&expanded, copy_row)
			}
			for r in expand_alts(expanded[:]) do append(&out, r)
			continue
		}
		append(&out, row)
	}
	return out[:]
}

@(private = "file")
is_catch_all :: proc(p: ^Pattern) -> bool {
	#partial switch _ in p.v {
	case Pat_Wild, Pat_Bind:
		return true
	}
	return false
}

// Whether this pattern accepts this constructor. Also returns what to match its fields against.
@(private = "file")
pattern_matches_ctor :: proc(p: ^Pattern, ctor: Ctor_Shape) -> ([]^Pattern, bool) {
	wild := new(Pattern, context.temp_allocator)
	wild.v = Pat_Wild{}
	fill := make([]^Pattern, len(ctor.types), context.temp_allocator)
	for i in 0 ..< len(fill) do fill[i] = wild

	#partial switch v in p.v {
	case Pat_Wild, Pat_Bind:
		return fill, true
	case Pat_Typed:
		// `e: DbError` covers everything of that type.
		t := prune(c.pattern_types[p])
		if t.kind == .Named && t.info.kind == .Interface && ctor.member != nil && implements(ctor.member, t) == "" do return fill, true
		if t.kind == .Param && t.name == ctor.label do return fill, true
		if (t.kind == .Named || t.kind == .Variant) && t.info.name == ctor.label && (ctor.info == nil || ctor.info == t.info) do return fill, true
		if t.kind == .Named && t.info.kind == .Union {
			for variant in t.info.variants {
				if variant.name == ctor.label do return fill, true
			}
		}
		if t.kind == .Variant && t.info.variants[t.variant].name == ctor.label do return fill, true
		if t.kind == .Prim && t.info.name == ctor.label do return fill, true
		return nil, false
	case Pat_Lit:
		if b, is_bool := v.value.v.(Bool_Lit); is_bool {
			return fill, (b.value ? "true" : "false") == ctor.label
		}
		return nil, false
	case Pat_Ctor:
		if v.parts[len(v.parts) - 1] != ctor.label do return nil, false
		// `a.Widget` and `b.Widget` are different things, even if they're both called that.
		if v.info != nil && ctor.info != nil && v.info != ctor.info do return nil, false
		if v.has_args && len(v.args) == len(fill) {
			for a, i in v.args do fill[i] = a
		}
		if v.has_fields {
			for f in v.fields {
				for n, i in ctor.names {
					if n == f.name && f.pattern != nil do fill[i] = f.pattern
				}
			}
		}
		return fill, true
	}
	return nil, false
}

// Whether the numbers and ranges of the last column cover every value of a whole number type no wider than 32 bits, as `0..=127` and `128..=255`
// do a `u8`. Wider ones are left to a `_`.
@(private = "file")
spans_cover :: proc(rows: [][]^Pattern, t: ^Type) -> bool {
	t := prune(t)
	if t.kind != .Prim do return false
	lowest, highest: i64
	#partial switch t.prim {
	case .I8: lowest, highest = -128, 127
	case .I16: lowest, highest = -32768, 32767
	case .I32: lowest, highest = -2147483648, 2147483647
	case .U8: lowest, highest = 0, 255
	case .U16: lowest, highest = 0, 65535
	case .U32: lowest, highest = 0, 4294967295
	case: return false
	}
	spans := make([dynamic][2]i64, context.temp_allocator)
	for row in rows {
		low, high, is_char, ok := pattern_span(row[0])
		if ok && !is_char && low <= high do append(&spans, [2]i64{low, high})
	}
	slice.sort_by(spans[:], proc(a, b: [2]i64) -> bool {return a[0] < b[0]})
	next := lowest
	for s in spans {
		if s[0] > next do return false
		next = max(next, s[1] + 1)
		if next > highest do return true
	}
	return false
}

// Maranget's algorithm: finds a value no row matches, if there is one, and describes it.
@(private = "file")
find_missing :: proc(rows: [][]^Pattern, types: []^Type) -> (string, bool) {
	if len(types) == 0 {
		return "", len(rows) == 0
	}
	// No rows left, so anything at all is missing. Stopping here matters: a recursive type has no bottom to reach.
	if len(rows) == 0 {
		parts := make([dynamic]string, context.temp_allocator)
		for _ in types do append(&parts, "_")
		return strings.join(parts[:], ", ", context.temp_allocator), true
	}
	rows := expand_alts(rows)
	ctors, listed := constructors(types[0])
	rest_types := types[1:]

	// If every row accepts anything here, what's inside doesn't matter, however recursive it is.
	all_catch_all := true
	for row in rows do all_catch_all = all_catch_all && is_catch_all(row[0])

	if !listed || len(ctors) == 0 || all_catch_all {
		// Too many values to list: only a catch-all can cover them, so literals alone are never enough.
		default_rows := make([dynamic][]^Pattern, context.temp_allocator)
		for row in rows {
			if is_catch_all(row[0]) do append(&default_rows, row[1:])
			else if typed, is_typed := row[0].v.(Pat_Typed); is_typed && pattern_type_fits(typed.resolved if typed.resolved != nil else resolve_type(typed.type, nil, true), types[0]) do append(&default_rows, row[1:])
		}
		if len(default_rows) == 0 && len(rest_types) == 0 && spans_cover(rows, types[0]) do return "", false
		witness, missing := find_missing(default_rows[:], rest_types)
		if !missing do return "", false
		return join_witness("_", witness), true
	}

	for ctor in ctors {
		specialized := make([dynamic][]^Pattern, context.temp_allocator)
		for row in rows {
			fields, ok := pattern_matches_ctor(row[0], ctor)
			if !ok do continue
			combined := make([]^Pattern, len(fields) + len(row) - 1, context.temp_allocator)
			copy(combined, fields)
			copy(combined[len(fields):], row[1:])
			append(&specialized, combined)
		}
		inner_types := make([]^Type, len(ctor.types) + len(rest_types), context.temp_allocator)
		copy(inner_types, ctor.types)
		copy(inner_types[len(ctor.types):], rest_types)
		witness, missing := find_missing(specialized[:], inner_types)
		if missing {
			return describe_witness(ctor, witness), true
		}
	}
	return "", false
}

@(private = "file")
join_witness :: proc(first, rest: string) -> string {
	return first if rest == "" else fmt.tprintf("%s, %s", first, rest)
}

// Puts a constructor's name around what's missing inside it: `Err(_)`, `Ok(None)`.
@(private = "file")
describe_witness :: proc(ctor: Ctor_Shape, inner: string) -> string {
	// `a.Widget`, where another package's record is missing. `label` stays as it is for comparing with patterns.
	label := ctor.label
	if ctor.info != nil && ctor.info.kind == .Record && !ctor.info.is_tuple do label = qualified_name(ctor.info)
	if len(ctor.types) == 0 do return join_witness(label, inner)
	parts := strings.split(inner, ", ", context.temp_allocator)
	count := len(ctor.types)
	mine := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< count {
		append(&mine, parts[i] if i < len(parts) && parts[i] != "" else "_")
	}
	rest := ""
	if len(parts) > count do rest = strings.join(parts[count:], ", ", context.temp_allocator)
	all_wild := true
	for m in mine do all_wild = all_wild && m == "_"
	text: string
	if strings.has_prefix(ctor.label, "$Tuple") {
		text = fmt.tprintf("(%s)", strings.join(mine[:], ", ", context.temp_allocator))
	} else if len(ctor.names) > 0 {
		text = label
		if !all_wild {
			fields := make([dynamic]string, context.temp_allocator)
			for m, i in mine {
				if m != "_" do append(&fields, fmt.tprintf("%s: %s", ctor.names[i], m))
			}
			text = fmt.tprintf("%s {{ %s }}", label, strings.join(fields[:], ", ", context.temp_allocator))
		}
	} else {
		text = fmt.tprintf("%s(%s)", label, strings.join(mine[:], ", ", context.temp_allocator))
	}
	return join_witness(text, rest)
}

// A value nothing uses is an error, and a name is how to keep one out of sight of that rule. This waits until nothing else is wrong, as a broken
// line may be the only one using a name, and half-typed code shouldn't also hear about everything it hasn't reached yet.
@(private = "file")
check_unused_locals :: proc() {
	defer clear(&c.locals)
	if len(c.file.diagnostics) > 0 do return
	for b in c.locals {
		if b.used do continue
		what := b.assigned ? fmt.tprintf("`%s` is assigned to, but its value is never read", b.name) : fmt.tprintf("`%s` is never used", b.name)
		at := enter_written(b)
		// A sample in a comment shows how something is made, and often ends there.
		shown := false
		for sample in c.file.samples do if b.pos.offset >= sample[0] && b.pos.offset < sample[1] do shown = true
		if shown && !b.column {
			leave_written(at)
			continue
		}
		error(b.pos, b.end, what, b.column ? "Remove it, and its cell from each row, if it isn't needed. A column is there for the test to use." : "Remove it if it isn't needed. `_` in its place says that's on purpose, as in `let _ = ...`.")
		leave_written(at)
	}
}

// The function holding a type's rule, if it has one.
rule_of :: proc(info: ^Named_Info) -> ^Fn_Info {
	if info == nil || info.type_decl == nil || info.type_decl.rule == nil || info.pkg == nil do return nil
	return info.pkg.fns[rule_fn_name(info.name)]
}

// A value the rule can be worked out for at compile time, or nil if it would take running the program.
Rule_Value :: union {
	i64,
	f64,
	bool,
	string,
}

// As with `u8(300)`, a written-out value that breaks the rule doesn't compile. Anything else is asked when it's made, which a top-level value
// can't wait for. Rules can call functions, which don't run in a build, so a rule that needs one can only be checked at run time.
@(private = "file")
check_rule_use :: proc(use: Rule_Use) {
	self: ^Expr
	fields: []Record_Field
	#partial switch v in use.expr.v {
	case Call:
		self = v.args[0].value
	case Record_Lit:
		fields = v.fields
	}
	rule := use.info.type_decl
	switch answer in rule_eval(rule.rule, self, fields, true, rule) {
	case bool:
		if answer {
			use.expr.rule_proved = true
		} else {
			message, help := rule_broken(use.info.name, rule)
			if d := error(use.expr.pos, use.expr.end, message, help); d != nil do d.broken_rule = true
		}
		return
	case i64, f64, string:
	}
	// What the checker can't work out, the rule itself can be asked once everything's checked, if the value is written out in full.
	if rules_run_in_a_build() && use.info.pkg.fns[rule_run_name(use.info.name)] != nil {
		if leaves, written_out := rule_leaves(rule, self, fields); written_out {
			append(&pending_rules, Pending_Rule{use.expr, use.info, c.file, leaves, use.constant, nil})
			return
		}
	}
	rule_has_to_be_known(c.file, use.expr, use.info, use.constant)
}

// A written-out value whose rule calls a function, which `run_pending_rules` asks the rule about.
Pending_Rule :: struct {
	expr:     ^Expr,
	info:     ^Named_Info,
	file:     ^Source_File,
	leaves:   []string, // its parts as text, in the order the type declares them
	constant: bool,
	made_in:  ^Specialization, // the template's instance it's in, whose types are known, or nil
}

pending_rules: [dynamic]Pending_Rule

// What a build says of a value written out that breaks its type's rule. With an `else`, it's the author's text, which is what the program says of
// one when it runs, and the rule is the help, so whoever wrote the value still sees what was asked.
rule_broken :: proc(name: string, d: ^Type_Decl) -> (message, help: string) {
	if d.rule_message == "" do return fmt.tprintf("this isn't a valid `%s`, which has to satisfy `%s`", name, d.rule_text), ""
	return fmt.tprintf("this isn't a valid `%s`: %s", name, d.rule_message), fmt.tprintf("Its rule is `%s`.", d.rule_text)
}

rule_has_to_be_known :: proc(file: ^Source_File, e: ^Expr, info: ^Named_Info, constant: bool) {
	if constant {
		report(file, e.pos, e.end, fmt.tprintf("a top-level `%s` has to be known to satisfy `%s` at compile time, and this isn't", info.name, info.type_decl.rule_text), "Write the value out in full, or make it a function so the rule is checked when the program runs.")
	}
}

// One part of a value, or one `comptime` argument, as the text `rule_part_source` reads: as it is for a number, text or a boolean, and as
// JSON for anything else. Not one that isn't written out.
rule_leaf :: proc(type: ^Type_Expr, e: ^Expr) -> (string, bool) {
	if rule_plain_part(type) == "" {
		b := strings.builder_make()
		if !written_as_json(&b, e) do return "", false
		return strings.to_string(b), true
	}
	switch v in rule_eval(e, nil, nil, false, nil) {
	case i64:
		return fmt.aprintf("%d", v), true
	case f64:
		buffer: [400]u8
		text := strconv.write_float(buffer[:], v, 'f', -1, 64)
		return strings.clone(strings.trim_prefix(text, "+")), true
	case bool:
		return v ? "true" : "false", true
	case string:
		return v, true
	}
	return "", false
}

// The parts of a value being made, each as the text `rule_run_source` reads, if every one is known here.
@(private = "file")
rule_leaves :: proc(rule: ^Type_Decl, self: ^Expr, fields: []Record_Field) -> (leaves: []string, ok: bool) {
	if self != nil {
		text := rule_leaf(rule.target, self) or_return
		return slice.clone([]string{text}), true
	}
	out := make([]string, len(rule.fields))
	for declared, i in rule.fields {
		found := false
		for field in fields {
			if field.name != declared.name do continue
			out[i] = rule_leaf(declared.type, field.value) or_return
			found = true
		}
		if !found do return nil, false
	}
	return out, len(out) > 0
}

// A written-out value as the JSON its type is read from: a record as its fields, a tuple as the array it is on the wire, a list as its items, a type
// of one value as what it holds, a variant of a union of names as its name, and `None` as null. Not a variant with fields, and nothing that isn't
// written out. A union that reads its names some other way makes the program that asks say it can't, and the rule waits for when the program runs.
@(private = "file")
written_as_json :: proc(b: ^strings.Builder, e: ^Expr) -> bool {
	if unit, is_unit := e.res.(Res_Unit); is_unit {
		names := true
		for v in unit.info.variants do names = names && len(v.fields) == 0 && len(v.payload) == 0
		if names {
			fmt.sbprintf(b, "\"%s\"", unit.info.variants[unit.index].name)
			return true
		}
	}
	// A `Decimal` as the text it's written with, as a float would lose its places: `12.50` has two, and `0.1` is exact. An exponent is written out.
	if is_decimal(e.type) {
		negative := false
		lit := e
		if neg, is_neg := e.v.(Unary); is_neg && neg.op == .Neg {
			negative = true
			lit = neg.value
		}
		if float, is_float := lit.v.(Float_Lit); is_float && !float.reciprocal {
			text, _ := strings.remove_all(float.text, "_", context.temp_allocator)
			fmt.sbprintf(b, "\"%s%s\"", negative ? "-" : "", decimal_literal_written(text))
			return true
		}
	}
	switch v in rule_eval(e, nil, nil, false, nil) {
	case i64:
		fmt.sbprintf(b, "%d", v)
		return true
	case f64:
		buffer: [400]u8
		strings.write_string(b, strings.trim_prefix(strconv.write_float(buffer[:], v, 'f', -1, 64), "+"))
		return true
	case bool:
		strings.write_string(b, v ? "true" : "false")
		return true
	case string:
		strings.write_byte(b, '"')
		for i in 0 ..< len(v) {
			switch ch := v[i]; ch {
			case '"', '\\':
				strings.write_byte(b, '\\')
				strings.write_byte(b, ch)
			case 0 ..< 0x20:
				fmt.sbprintf(b, "\\u%04x", ch)
			case:
				strings.write_byte(b, ch)
			}
		}
		strings.write_byte(b, '"')
		return true
	}
	#partial switch v in e.v {
	case Ident:
		if v.name == "None" {
			strings.write_string(b, "null")
			return true
		}
	case Call:
		if len(v.args) != 1 do return false
		if res, is_conversion := e.res.(Res_Conversion); is_conversion && res.info.kind != .Prim do return written_as_json(b, v.args[0].value)
		if callee, is_name := v.callee.v.(Ident); is_name && callee.name == "Some" do return written_as_json(b, v.args[0].value)
	case Record_Lit:
		// A tuple's parts, by position, as the array a tuple is on the wire and `$ruleJson` reads it back from.
		if name, is_name := v.target.v.(Ident); is_name && strings.has_prefix(name.name, "$Tuple") {
			strings.write_byte(b, '[')
			for field, i in v.fields {
				if i > 0 do strings.write_byte(b, ',')
				written_as_json(b, field.value) or_return
			}
			strings.write_byte(b, ']')
			return true
		}
		if res, is_record := e.res.(Res_Record); !is_record || res.variant >= 0 || v.asks do return false
		strings.write_byte(b, '{')
		for field, i in v.fields {
			fmt.sbprintf(b, "%s\"%s\":", i > 0 ? "," : "", field.name)
			written_as_json(b, field.value) or_return
		}
		strings.write_byte(b, '}')
		return true
	case List_Lit:
		strings.write_byte(b, '[')
		for item, i in v.items {
			if i > 0 do strings.write_byte(b, ',')
			written_as_json(b, item) or_return
		}
		strings.write_byte(b, ']')
		return true
	}
	return false
}

// What a type's rule says of a value of one part, as the checker works it out for one written out: whether it holds, and whether that's known.
// For `column_witness`, which asks it about values it makes up.
rule_holds_for :: proc(rule: ^Type_Decl, self: ^Expr) -> (holds: bool, known: bool) {
	if rule == nil || rule.rule == nil do return false, false
	return rule_eval(rule.rule, self, nil, true, rule).(bool)
}

// Whether working out a part of a rule can't fail or do anything else: names, fields, literals, and comparisons and `&&`, `||` and `!` of those.
// Arithmetic can overflow or divide by 0, and a call can do anything.
@(private = "file")
rule_cannot_fail :: proc(e: ^Expr) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case Ident, Int_Lit, Float_Lit, Bool_Lit: return true
	case String_Lit: return len(v.parts) == 0
	case Field_Expr: return rule_cannot_fail(v.base)
	case Unary: return v.op == .Not && rule_cannot_fail(v.value)
	case Binary:
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge, .And, .Or: return rule_cannot_fail(v.left) && rule_cannot_fail(v.right)
		}
	}
	return false
}

@(private = "file")
rule_eval :: proc(e: ^Expr, self: ^Expr, fields: []Record_Field, in_rule: bool, rule: ^Type_Decl) -> Rule_Value {
	outside :: proc(e: ^Expr) -> Rule_Value {return rule_eval(e, nil, nil, false, nil)}
	#partial switch v in e.v {
	case Int_Lit:
		value, ok := strconv.parse_i64(v.text)
		return ok ? value : nil
	case Float_Lit:
		value, ok := strconv.parse_f64(v.text)
		return ok ? value : nil
	case Bool_Lit:
		return v.value
	case String_Lit:
		return len(v.parts) == 0 && len(v.segments) == 1 ? v.segments[0] : nil
	case Ident:
		if in_rule && v.name == "self" do return self != nil ? outside(self) : nil
		if res, is_const := e.res.(Res_Const); is_const && res.binding.const_value != nil do return outside(res.binding.const_value)
	case Field_Expr:
		// What it holds, or a field, by name first: in `type Zoom(scale: Decimal)`, `self.scale` is the number, and not how many places it has.
		base, is_ident := v.base.v.(Ident)
		on_self := in_rule && is_ident && base.name == "self"
		if on_self {
			if is_held_name(rule, v.name) do return self != nil ? outside(self) : nil
			for field in fields {
				if field.name == v.name do return outside(field.value)
			}
		}
		// `self.length >= 8` on a string: its length in bytes, as `.length` is everywhere. A record's own `length` field isn't a string here.
		if v.name == "length" {
			if text, is_text := rule_eval(v.base, self, fields, in_rule, rule).(string); is_text do return i64(len(text))
		}
		// `self.scale <= 2` on a `Decimal`: the places it's written with, which a float can't say, as `12.50` has two.
		if v.name == "scale" {
			if scale, known := decimal_literal_scale(rule_literal(v.base, self, fields, in_rule, rule)); known do return scale
		}
		if on_self do return nil
		if res, is_const := e.res.(Res_Const); is_const && res.binding.const_value != nil do return outside(res.binding.const_value)
	case Unary:
		value := rule_eval(v.value, self, fields, in_rule, rule)
		#partial switch x in value {
		case i64:
			if v.op == .Neg && x != min(i64) && rule_int_fits(e.type, -x) do return -x
		case f64:
			if v.op == .Neg do return -x
		case bool:
			if v.op == .Not do return !x
		}
	case Binary:
		left := rule_eval(v.left, self, fields, in_rule, rule)
		#partial switch v.op {
		case .And, .Or:
			// In the order the program works it out: a left side that settles it is the answer, so `self.month <= 12 && self.day <= daysIn(...)`
			// can still catch month 13. With the left not known, the program works it out first, and it can fail, as `100 / self > 3 || self == 0`
			// does for 0. A right side that's false still settles `&&`: the left either fails or leads to false, and neither lets the value by.
			// One that's true settles `||` only after a left that can't fail, as a comparison of what's held can't.
			settles := v.op == .Or
			a, known_a := left.(bool)
			if known_a && a == settles do return settles
			b, known_b := rule_eval(v.right, self, fields, in_rule, rule).(bool)
			if known_a do return known_b ? b : nil
			if known_b && !b && v.op == .And do return false
			if known_b && b && v.op == .Or && rule_cannot_fail(v.left) do return true
			return nil
		}
		result := rule_binary(v.op, left, rule_eval(v.right, self, fields, in_rule, rule))
		// Arithmetic on a narrower type than `int` that leaves it fails in the program, so it's no answer here.
		if x, is_int := result.(i64); is_int && !rule_int_fits(e.type, x) do return nil
		return result
	case Call:
		// A conversion doesn't change the number unless it has to narrow it, which is for run time to judge.
		if res, is_conversion := e.res.(Res_Conversion); is_conversion {
			value := rule_eval(v.args[0].value, self, fields, in_rule, rule)
			if res.info.kind != .Prim do return value
			#partial switch res.info.self_type.prim {
			case .Int, .I64:
				if _, is_int := value.(i64); is_int do return value
			case .Float:
				if x, is_int := value.(i64); is_int do return f64(x)
				if _, is_float := value.(f64); is_float do return value
			}
		}
	}
	return nil
}

// Whether a whole number worked out in a rule fits the type it's worked out in: an `i32`'s `self * 100000` can leave it, where the evaluator's
// 64 bits don't. A type not known yet, or an `int`, holds whatever the evaluator does.
@(private = "file")
rule_int_fits :: proc(t: ^Type, x: i64) -> bool {
	p := prune(t)
	if p == nil || p.kind != .Prim do return true
	#partial switch p.prim {
	case .I8: return x >= -128 && x <= 127
	case .I16: return x >= -32768 && x <= 32767
	case .I32: return x >= -2147483648 && x <= 2147483647
	case .U8: return x >= 0 && x <= 255
	case .U16: return x >= 0 && x <= 65535
	case .U32: return x >= 0 && x <= 4294967295
	case .U64: return x >= 0
	}
	return true
}

// The literal a rule's `self`, `self.field` or constant is, as `rule_eval` finds it, or what's given if it's none of those.
@(private = "file")
rule_literal :: proc(e: ^Expr, self: ^Expr, fields: []Record_Field, in_rule: bool, rule: ^Type_Decl) -> ^Expr {
	if e == nil do return nil
	outside :: proc(e: ^Expr) -> ^Expr {return rule_literal(e, nil, nil, false, nil)}
	#partial switch v in e.v {
	case Ident:
		if in_rule && v.name == "self" do return self != nil ? outside(self) : nil
		if res, is_const := e.res.(Res_Const); is_const && res.binding.const_value != nil do return outside(res.binding.const_value)
	case Field_Expr:
		if base, is_ident := v.base.v.(Ident); in_rule && is_ident && base.name == "self" {
			if is_held_name(rule, v.name) do return self != nil ? outside(self) : nil
			for field in fields do if field.name == v.name do return outside(field.value)
			return nil
		}
		if res, is_const := e.res.(Res_Const); is_const && res.binding.const_value != nil do return outside(res.binding.const_value)
	}
	return e
}

// The places a `Decimal` written out has, by its text: `12.50` has 2, `1.5e-3` 4 and `1.50e1` 1.
@(private = "file")
decimal_literal_scale :: proc(e: ^Expr) -> (scale: i64, known: bool) {
	if e == nil || !is_decimal(e.type) do return 0, false
	lit := e
	if neg, is_neg := e.v.(Unary); is_neg && neg.op == .Neg do lit = neg.value
	#partial switch v in lit.v {
	case Int_Lit:
		return 0, true
	case Float_Lit:
		if v.reciprocal do return 0, false
		text, _ := strings.remove_all(v.text, "_", context.temp_allocator)
		exponent: i64 = 0
		if at := strings.index_any(text, "eE"); at >= 0 {
			parsed, ok := strconv.parse_i64(text[at + 1:])
			if !ok do return 0, false
			exponent, text = parsed, text[:at]
		}
		places: i64 = 0
		if dot := strings.index_byte(text, '.'); dot >= 0 do places = i64(len(text) - dot - 1)
		return max(places - exponent, 0), true
	}
	return 0, false
}

rule_binary :: proc(op: Binary_Op, left, right: Rule_Value) -> Rule_Value {
	compare :: proc(op: Binary_Op, a, b: $T) -> Rule_Value {
		#partial switch op {
		case .Eq: return a == b
		case .Ne: return a != b
		case .Lt: return a < b
		case .Gt: return a > b
		case .Le: return a <= b
		case .Ge: return a >= b
		}
		return nil
	}
	if a, is_int := left.(i64); is_int {
		if b, both := right.(i64); both {
			wide: i128
			#partial switch op {
			case .Add: wide = i128(a) + i128(b)
			case .Sub: wide = i128(a) - i128(b)
			case .Mul: wide = i128(a) * i128(b)
			case .Div:
				if b == 0 do return nil
				wide = i128(a) / i128(b)
			case .Rem:
				if b == 0 do return nil
				wide = i128(a) % i128(b)
			case:
				return compare(op, a, b)
			}
			if wide < i128(min(i64)) || wide > i128(max(i64)) do return nil
			return i64(wide)
		}
	}
	// A whole number next to a float is that float, if a float holds it: past 2^53 it would be rounded, and `999999999 * 1000000001` taken
	// for 1e18.
	as_float :: proc(v: Rule_Value) -> (f64, bool) {
		#partial switch x in v {
		case f64: return x, true
		case i64: if x >= -(i64(1) << 53) && x <= i64(1) << 53 do return f64(x), true
		}
		return 0, false
	}
	if a, is_number := as_float(left); is_number {
		if b, both := as_float(right); both {
			#partial switch op {
			case .Eq, .Ne, .Lt, .Gt, .Le, .Ge: return compare(op, a, b)
			}
		}
		return nil
	}
	if a, is_string := left.(string); is_string {
		if b, both := right.(string); both && (op == .Eq || op == .Ne) do return compare(op, a, b)
	}
	if a, is_bool := left.(bool); is_bool {
		if b, both := right.(bool); both {
			#partial switch op {
			case .Eq: return a == b
			case .Ne: return a != b
			}
		}
	}
	return nil
}

// Where an error about a call goes. A call on what another call gave, as `.sorted()` at the end of a chain, is underlined from its own
// name, since the chain before it isn't what's wrong. A call on a plain name, as `json.encode(x)` or `xs.sorted()`, is underlined whole.
// If the call goes on past its line, as with a closure, only its name and type arguments are.
call_place :: proc(e: ^Expr) -> (Pos, int) {
	call, is_call := e.v.(Call)
	if !is_call do return e.pos, e.end
	callee, is_field := call.callee.v.(Field_Expr)
	if !is_field do return e.pos, e.end
	base := callee.base
	for {
		inner, is_inner := base.v.(Field_Expr)
		if !is_inner do break
		base = inner.base
	}
	if _, is_name := base.v.(Ident); is_name && base.pos.line == callee.name_pos.line do return e.pos, e.end
	text := checked_text()
	if callee.name_pos.offset > e.end || e.end > len(text) do return e.pos, e.end
	if !strings.contains(text[callee.name_pos.offset:e.end], "\n") do return callee.name_pos, e.end
	end := callee.name_end
	if n := len(call.type_args); n > 0 {
		last := call.type_args[n - 1].end
		if close := strings.index_byte(text[last:e.end], '>'); close >= 0 && !strings.contains(text[end:last + close], "\n") do end = last + close + 1
	}
	return callee.name_pos, end
}

// What was given to a bounded type parameter, checked once its type is settled.
Bound_Use :: struct {
	e:     ^Expr, // the call, which is where an error goes
	label: string, // what was called, as `json.encode`
	param: string, // which of its type parameters, as `T`
	type:  ^Type, // what that turned out to be
	bound: ^Type, // what it has to satisfy
	in_fn: ^Fn_Info, // the function the call is in, whose own `T` a fix can bound
	why:   string, // what asked, when it isn't a call's bound, for a later `match type` to report
	callee: ^Fn_Info, // what was called, and which of its type parameters this is, for a call's and not a type's
	index:  int,
	tparam: ^Type, // that type parameter, or the type's, whose `Division` a `Decimal` is refused by
	ways:   Wire_Ways, // for what's asked of `Marshal` with no call, as SQL's JSON is: the ways it goes, or none to work them out
}

// Where a generic function divides its `T`, which a `Decimal` can't be given to, as its `/` needs a scale: the first `/` on the `T`, or the
// call that passes it on to a function that divides its own (`through`). Asked at each call by `check_division_use`.
Division :: struct {
	at:      ^Expr,
	file:    ^Source_File,
	through: string,
	method:  string, // the method of a generic type that divides the type's own `T`, as `Stats.ratio`
}

// A `T: A + B` as written, with what each bound turned out to be, or nil where an error has said why it can't be one.
Bound_Decl :: struct {
	param:   string,
	written: []^Type_Expr,
	bounds:  []^Type,
}

// What a type parameter is bound by, in written order. Whether the bounds can go together is asked once every interface's methods are
// known, in `check_bound_decl`.
@(private = "file")
resolve_bounds :: proc(decl: Type_Param_Decl, param: ^Type, params: []^Type) {
	bounds := make([]^Type, len(decl.bounds))
	found := make([dynamic]^Type)
	for te, i in decl.bounds {
		bounds[i] = resolve_bound(te, params)
		if bounds[i] != nil do append(&found, bounds[i])
	}
	type_extra_mut(param).constraints = found[:]
	if len(decl.bounds) > 1 do append(&c.bound_decls, Bound_Decl{decl.name, decl.bounds, bounds})
}

// Checks that bounds can go together and each adds something. Two with a method of the same name are fine if it's the same method, as one
// method of a type can then be both. If they differ, no type could have both, as a type has one method per name, so it's reported here, where
// it's written, rather than at each call, where it would look like the type's fault. A bound that another already gives is reported too.
@(private = "file")
check_bound_decl :: proc(b: Bound_Decl) {
	for x, i in b.bounds {
		if x == nil do continue
		for y, j in b.bounds[:i] {
			if y == nil do continue
			later, earlier := prune(x), prune(y)
			extra := -1
			message: string
			switch {
			case later.info == earlier.info && types_equal(later, earlier):
				extra, message = i, fmt.tprintf("`%s` is bound by `%s` twice", b.param, bound_name(later))
			case later.info == ord_info && earlier.info == arithmetic_info:
				extra, message = i, fmt.tprintf("`%s: Arithmetic` has an order already, so `Ord` adds nothing", b.param)
			case later.info == arithmetic_info && earlier.info == ord_info:
				extra, message = j, fmt.tprintf("`%s: Arithmetic` has an order already, so `Ord` adds nothing", b.param)
			}
			if extra >= 0 {
				d := error(b.written[extra].pos, b.written[extra].end, message, "Leave it out.")
				if extra > 0 {
					fixed(d, b.written[extra - 1].end, b.written[extra].end, "")
				} else {
					fixed(d, b.written[0].pos.offset, b.written[1].pos.offset, "")
				}
				continue
			}
			// One interface twice with different arguments is judged by its methods too: `Holds<int> + Holds<string>` can't be, as `get` differs,
			// but one with no methods can, as `type P: Tag<int>, Tag<string>` says. A bound doesn't ask what a `Marshal`'s argument is.
			names := make([dynamic]string, context.temp_allocator)
			for name in earlier.info.methods {
				if name in later.info.methods do append(&names, name)
			}
			slice.sort(names[:])
			for name in names {
				first, second := earlier.info.methods[name], later.info.methods[name]
				one, other := method_shape(first, earlier), method_shape(second, later, first.tparams)
				if one != nil && other != nil && first.has_self == second.has_self && types_equal(one, other) do continue
				written := b.written[0]
				help := fmt.tprintf("`%s.%s` is `%s`%s, and `%s.%s` is `%s`%s.", earlier.info.name, name, method_text(first, one), declared_at(first), later.info.name, name, method_text(second, other), declared_at(second))
				if first == second do help = fmt.tprintf("`%s.%s` is `%s` for `%s` and `%s` for `%s`%s.", later.info.name, name, method_text(first, one), type_name(earlier), method_text(second, other), type_name(later), declared_at(first))
				d := error(written.pos, slice.last(b.written).end, fmt.tprintf("`%s` can't be both `%s` and `%s`, as their `%s` methods differ, and a type has only one method called `%s`", b.param, type_name(earlier), type_name(later), name, name), help)
				relate_method(d, first, fmt.tprintf("`%s.%s` is declared here", earlier.info.name, name))
				if first != second do relate_method(d, second, fmt.tprintf("`%s.%s` is declared here", later.info.name, name))
				break
			}
		}
	}
}

// An interface's method as a function type, with the interface's parameters as `bound` gives them and its own as `tparams` names them, so
// two can be compared. Nil if they have different numbers of their own.
@(private = "file")
method_shape :: proc(m: ^Fn_Info, bound: ^Type, tparams: []^Type = nil) -> ^Type {
	from := slice.concatenate([][]^Type{bound.info.params, m.tparams}, context.temp_allocator)
	to := slice.concatenate([][]^Type{bound.args, tparams if tparams != nil else m.tparams}, context.temp_allocator)
	if len(from) != len(to) do return nil
	t := new(Type)
	t.kind = .Fn
	t.params = make([]^Type, len(m.params) + (m.has_self ? 1 : 0))
	if m.has_self do t.params[0] = t_void // `self`, which is whatever has the method
	for p, i in m.params do t.params[i + (m.has_self ? 1 : 0)] = subst(p.type, from, to)
	t.ret = subst(m.ret if m.ret != nil else t_void, from, to)
	return t
}

// How a method of an interface is written, without its parameters' names: `fn(self, int): string`.
@(private = "file")
method_text :: proc(m: ^Fn_Info, shape: ^Type) -> string {
	if shape == nil do return fmt.tprintf("fn<%d type parameters>", len(m.tparams))
	parts := make([dynamic]string, context.temp_allocator)
	for p, i in shape.params do append(&parts, i == 0 && m.has_self ? "self" : type_name(p))
	ret := prune(shape.ret)
	if ret.kind == .Void do return fmt.tprintf("fn(%s)", strings.join(parts[:], ", ", context.temp_allocator))
	return fmt.tprintf("fn(%s): %s", strings.join(parts[:], ", ", context.temp_allocator), type_name(ret))
}

// `, in the prelude` for a function there, which has no file to point at, and nothing for any other.
@(private = "file")
declared_at :: proc(f: ^Fn_Info) -> string {
	return f.pkg != nil && f.pkg == c.prelude ? ", in the prelude" : ""
}

// Points at where a function was declared, in whichever package's file it is.
@(private = "file")
relate_method :: proc(d: ^Diagnostic, f: ^Fn_Info, label: string) {
	if f.decl == nil || f.pkg == nil || f.pkg == c.prelude do return
	relate(d, f.decl.pos, f.decl.end, label, f.pkg.file == c.file ? nil : f.pkg.file)
}

// Where to point at what an expression gives: a block at what it ends with, so the marker stays on one line.
@(private = "file")
giving_part :: proc(e: ^Expr) -> (Pos, int) {
	if b, is_block := e.v.(Block_Expr); is_block && b.block != nil && len(b.block.stmts) > 0 {
		if last, is_expr := slice.last(b.block.stmts).v.(Expr_Stmt); is_expr && last.expr != nil do return giving_part(last.expr)
	}
	return e.pos, e.end
}

// A bound as written: one interface, or nil once an error has said why not.
@(private = "file")
resolve_bound :: proc(te: ^Type_Expr, params: []^Type) -> ^Type {
	resolving_bound = true
	t := prune(resolve_type(te, params))
	resolving_bound = false
	if t.kind == .Poison do return nil
	if t.kind == .Set {
		error(te.pos, te.end, "a type parameter can't be asked for one thing or another", "Write `+` for one that's both, as in `T: Ord + Shown`. What a `T` can do has to be known for every type it's given.")
		return nil
	}
	if t.kind != .Named || t.info.kind != .Interface {
		error(te.pos, te.end, fmt.tprintf("`%s` isn't an interface, so it can't bound a type parameter", type_name(t)), "Use an interface, as in `<T: Ord>`.")
		return nil
	}
	// What a type is on the wire is its own business, stated where it's declared. Nothing needs to ask it of a `T`, so a bound can't.
	if t.info == marshal_info && len(t.args) > 0 && prune(t.args[0]).kind != .Void {
		fixed(error(te.pos, te.end, "a bound can't ask how a type is encoded, only that it can be", "Write `Marshal`. A `T: Marshal` can be encoded, whatever its encoded form."), te.pos.offset, te.end, "Marshal")
		return marker(marshal_info)
	}
	return t
}

// A `match type` arm's type, which can be a bound such as `Arithmetic`, as after `T:`. See comptime.odin.
resolve_arm_type :: proc(te: ^Type_Expr, params: []^Type) -> ^Type {
	resolving_bound = true
	defer resolving_bound = false
	return prune(resolve_type(te, params))
}

// What a `match type` arm's type is taken to be at the template, where its arm is checked as it would be for an instance: the arm's type,
// or any instance of a generic type's, as `List<?>` for `List`. Nil for one that mentions `t` itself, or is wrong. See comptime.odin.
arm_type_as :: proc(t: ^Type, any_of: ^Named_Info, exact: ^Type) -> ^Type {
	as := exact
	if any_of != nil {
		args := make([]^Type, len(any_of.params))
		for &a in args do a = fresh_var()
		as = named_type(any_of, args)
	}
	if as == nil || prune(as).kind == .Poison || occurs(t, as) do return nil
	return as
}

// One of the prelude's bounds as a type, with its parameters left at their defaults.
@(private = "file")
marker :: proc(info: ^Named_Info) -> ^Type {
	args := make([]^Type, len(info.params))
	for &a in args do a = t_void
	return named_type(info, args)
}

// A method's view of its type's parameters. See `Fn_Info.owner_params`.
own_params :: proc(f: ^Fn_Info) -> []^Type {
	if f.owner_params != nil || f.owner == nil do return f.owner_params
	return f.owner.params
}

// Whether `have` is `want` once a number literal in it is taken to be what `want` has there, as `Gen { t: 1 }` is a `Gen<int>` where a
// `Src<int>` is wanted. It's taken to be that.
literal_settles :: proc(have, want: ^Type) -> bool {
	holds_literal :: proc(t: ^Type, depth: int) -> bool {
		t := prune(t)
		if t == nil || depth > 32 do return false
		if t.kind == .Var do return t.literal != .None
		for a in t.args do if holds_literal(a, depth + 1) do return true
		return false
	}
	return holds_literal(have, 0) && unifiable(have, want) && unify(have, want)
}

// A method's type parameters that are its own, and not its type's named again, as `fn Bag.size<T: Ord>(self)` names `Bag`'s `T`. An interface's
// method and a type's that implements it have the same number, which go together in order.
own_tparams :: proc(f: ^Fn_Info) -> []^Type {
	if len(f.tparams) == 0 do return nil
	if len(f.owner_params) == 0 do return f.tparams
	mine := make([dynamic]^Type, context.temp_allocator)
	for p in f.tparams do if !slice.contains(f.owner_params, p) do append(&mine, p)
	return mine[:]
}

// How a bound is written, which for `Marshal` leaves out what it is on the wire.
bound_name :: proc(bound: ^Type) -> string {
	b := prune(bound)
	return b.info.name if b.kind == .Named && b.info == marshal_info else type_name(b)
}

// Whether a `T` is bound by what's asked for, or by something that includes it: a `T: Arithmetic` has an order too.
asks :: proc(t: ^Type, bound: ^Type) -> bool {
	t, bound := prune(t), prune(bound)
	if t.kind != .Param || bound.kind != .Named do return false
	for have in type_constraints(t) {
		have := prune(have)
		if have.kind != .Named do continue
		if bound.info == ord_info && have.info == arithmetic_info do return true
		if bound.info == marshal_info && have.info.asks_marshal do return true // `T: HttpError`, whose types are all `Marshal`
		if have.info == bound.info && (len(bound.args) == 0 || bound.info == marshal_info || types_equal(have, bound)) do return true
		// A call's own `T` in it, as `Source<T>` is for `S: Source<T>`, is what the bound that's there says, as it would be from a type's method.
		if have.info == bound.info && has_open_var(bound) && unifiable(have, bound) do return unify(have, bound)
	}
	return false
}

// The bound of a `T` that's this interface, or nil.
bound_of :: proc(t: ^Type, info: ^Named_Info) -> ^Type {
	t := prune(t)
	if t.kind != .Param do return nil
	for have in type_constraints(t) {
		if p := prune(have); p.kind == .Named && p.info == info do return p
	}
	return nil
}

// A `T`'s bounds as they'd be written: `Ord + Shown`.
bounds_name :: proc(t: ^Type) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for b in type_constraints(t) do append(&parts, bound_name(b))
	return strings.join(parts[:], " + ", context.temp_allocator)
}

// What `Arithmetic` is: the numbers, and a type of one value that says it's one. A `Decimal` is one but for `/`, which a function that
// divides its `T` refuses at the call: see `Division`.
is_arithmetic :: proc(t: ^Type) -> bool {
	t := prune(t)
	#partial switch t.kind {
	case .Var: return t.literal != .None
	case .Prim: return is_int_prim(t.prim) || is_float_prim(t.prim) || t.prim == .Decimal
	case .Param: return bound_of(t, arithmetic_info) != nil
	case .Named: return says_arithmetic(t.info)
	}
	return false
}

// A `Decimal`, or a type of one value that says it's `Arithmetic` and holds one, as `type Money(Decimal): Arithmetic`.
holds_decimal :: proc(t: ^Type) -> bool {
	t := prune(t)
	for t.kind == .Named && says_arithmetic(t.info) && t.info.base != nil do t = prune(t.info.base)
	return is_decimal(t)
}

// An amount over a `Decimal`, as `Money`, which takes a `Decimal`'s rules for `*` and `/` rather than its base's scaling.
@(private = "file")
decimal_amount :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t.kind == .Named && holds_decimal(t)
}

// `type Quantity(int): Arithmetic`, which gets its base's arithmetic and order.
says_arithmetic :: proc(info: ^Named_Info) -> bool {
	if info == nil || info.kind != .Distinct do return false
	for target in info.conforms {
		if p := prune(target); p.kind == .Named && p.info == arithmetic_info do return true
	}
	return false
}

// Why `t` doesn't satisfy `bound`, or "" if it does: the one question a bound asks of a type. It reports nothing and changes nothing, so a
// later `match type` arm can ask it too. `ways` is what's asked of a `Marshal`; an arm asks for writing, since it's for showing a value.
satisfies :: proc(t, bound: ^Type, ways := Wire_Ways{.Write}) -> string {
	t, bound := prune(t), prune(bound)
	if bound == nil || bound.kind != .Named do return ""
	#partial switch t.kind {
	case .Poison, .Never, .Var:
		return ""
	case .Param:
		if asks(t, bound) do return ""
		return fmt.tprintf("`%s` isn't declared `%s: %s`", t.name, t.name, bound_name(bound))
	}
	switch bound.info {
	case marshal_info:
		seen := make(map[^Named_Info]bool, context.temp_allocator)
		return marshal_reason(t, &seen, ways)
	case ord_info:
		return "" if has_order(t) else fmt.tprintf("`%s` has no order", type_name(t))
	case arithmetic_info:
		return "" if is_arithmetic(t) else fmt.tprintf("`%s` isn't a number", type_name(t))
	}
	if reason := implements(t, bound); reason != "" do return fmt.tprintf("`%s` doesn't implement `%s`: %s", type_name(t), type_name(bound), reason)
	return ""
}

// The ways a type was asked to go, when it is, or holds, one that SQL reads from JSON without its saying `Marshal`, or none: see
// `Sql_Wire_Ask`.
@(private = "file")
sql_asked_ways :: proc(t: ^Type) -> Wire_Ways {
	t := prune(t)
	if t == nil || t.kind != .Named do return {}
	ways: Wire_Ways
	if t.info != nil && t.info.pkg != nil {
		for ask in t.info.pkg.sql_wire_asks do if ask.type == t.info.name do ways += ask.written ? WIRE_BOTH : {.Read}
	}
	if ways != {} do return ways
	for arg in t.args do if held := sql_asked_ways(arg); held != {} do return held
	return {}
}

ORDER_HELP :: "Give it a `compare(self, other): int` method. Numbers, strings and tuples of those have an order already."

// A `/` on a `T`, which then can't be a `Decimal`. A template's own check doesn't count, as its arms are checked again for each type.
@(private = "file")
note_division :: proc(t: ^Type, at: ^Expr) {
	if t.kind != .Param || bound_of(t, arithmetic_info) == nil do return
	// A default that divides the interface's own `T`: a type that says the interface of a `Decimal` and takes this default is refused where
	// it's declared, as saying so is no call for `check_division_use` to see. Each default says for itself, as a type may write one and take another.
	if f := c.in_fn; f != nil && f.default_self != nil && slice.contains(f.tparams[1:min(len(f.tparams), 1 + len(f.default_of.params))], t) {
		noted := false
		for ask in f.default_asks do noted = noted || ask.divides && ask.type == t
		if !noted do append(&f.default_asks, Default_Ask{type = t, bound = marker(arithmetic_info), label = strings.clone(written(at, "/")), pos = at.pos, end = at.end, file = c.file, index = -1, divides = true})
	}
	if t in c.divisions do return
	if c.in_fn != nil && c.in_fn.decl != nil && c.in_fn.decl.reads_types do return
	method := ""
	if f := c.in_fn; f != nil && f.owner != nil && slice.contains(f.owner.params, t) do method = fmt.tprintf("%s.%s", f.owner.name, f.name)
	c.divisions[t] = Division{at, c.file, "", method}
}

// A `T` passed on to a function that divides its own is divided too, so a `Decimal` is refused at the first call that names it.
@(private = "file")
spread_divisions :: proc() {
	if len(c.divisions) == 0 do return
	for changed := true; changed; {
		changed = false
		for use in c.bound_uses {
			if use.tparam == nil || use.tparam not_in c.divisions do continue
			t, bound := prune(use.type), prune(use.bound)
			if bound.kind != .Named || bound.info != arithmetic_info || t.kind != .Param || t in c.divisions || bound_of(t, arithmetic_info) == nil do continue
			saved := enter_written(use.e)
			method := ""
			if f := use.in_fn; f != nil && f.owner != nil && slice.contains(f.owner.params, t) do method = fmt.tprintf("%s.%s", f.owner.name, f.name)
			c.divisions[t] = Division{use.e, c.file, use.label, method}
			leave_written(saved)
			changed = true
		}
	}
}

// A `Decimal` given to a `T: Arithmetic` that's divided, which `satisfies` can't see, as it asks of the type alone.
@(private = "file")
check_division_use :: proc(use: Bound_Use) {
	bound := prune(use.bound)
	if use.tparam == nil || bound.kind != .Named || bound.info != arithmetic_info || !holds_decimal(use.type) do return
	division, divided := c.divisions[use.tparam]
	if !divided do return
	t := prune(use.type)
	what := is_decimal(t) ? "a `Decimal`" : fmt.tprintf("a `%s`, which holds a `Decimal`,", type_name(t))
	at, end := call_place(use.e)
	who := fmt.tprintf("`%s` divides its `%s`", use.label, use.param)
	if use.callee == nil && division.method != "" do who = fmt.tprintf("`%s` divides the `%s` of `%s`", division.method, use.param, use.label)
	d := error(at, end, fmt.tprintf("%s, and dividing %s needs a scale", who, what), "Say where to stop and which way to round, as `a.divide(b, scale: 2, rounding: .HalfEven)` does, in code that knows it has a `Decimal`.")
	label := division.through == "" ? "it divides here" : fmt.tprintf("it passes it on to `%s` here, which divides it", division.through)
	relate(d, division.at.pos, division.at.end, label, division.file != c.file ? division.file : nil)
}

@(private = "file")
check_bound_use :: proc(use: Bound_Use) {
	if note_default_ask(use) do return
	ways := wire_ways_for(use)
	reason := satisfies(use.type, use.bound, ways)
	if reason == "" {
		// `T: Sent`, where `interface Sent: Marshal`, is asked what `T: Marshal` would be: a `Sent` itself can be written and not read.
		if b := prune(use.bound); b.kind == .Named && b.info != marshal_info && means_marshal(b) {
			as_marshal := use
			as_marshal.bound = named_type(marshal_info, nil)
			as_marshal.ways = ways
			check_bound_use(as_marshal)
			return
		}
		check_division_use(use)
		check_toml_use(use)
		return
	}
	// What's passed has said this already, as a record made with a type it can't hold.
	if errors_within(use.e.pos, use.e.end) do return
	t, bound := prune(use.type), prune(use.bound)
	// What SQL reads from JSON is asked where the program names it, so the code made for its queries doesn't say it again. What a query of
	// another package writes wasn't asked there, so it's said at the query.
	query_writes := false
	if bound.info == marshal_info && use.in_fn != nil && use.in_fn.decl != nil && use.in_fn.decl.written_at != nil {
		if asked := sql_asked_ways(t); asked != {} {
			if ways <= asked do return
			query_writes = true
		}
	}
	at, end := call_place(use.e)
	// A whole response, which a typed route doesn't take: what its handler gives goes out as JSON.
	if bound.info == marshal_info && use.param == "R" && t.kind == .Named && t.info.name == "Response" && t.info.pkg != nil && t.info.pkg.lib != nil && t.info.pkg.lib.name == "http" {
		method := "GET"
		switch use.label {
		case "post", "put", "patch", "delete": method = strings.to_upper(use.label, context.temp_allocator)
		}
		error(at, end, "a typed route's handler returns a value to send as JSON, and this one returns an `http.Response`", fmt.tprintf("Add the route with `.plain(\"%s\", pattern, req => ...)`, whose handler returns a `Response`. For a page, return `Html`, which a typed route takes.", method))
		return
	}
	if bound.info == marshal_info && t.kind != .Param {
		seen := make(map[^Named_Info]bool, context.temp_allocator)
		problem := wire_problem(t, ways, &seen)
		label := use.label
		if use.callee != nil && len(use.callee.tparams) == 1 {
			label = fmt.tprintf("%s<%s>", use.label, type_name(t))
		} else if use.callee != nil {
			label = fmt.tprintf("%s<%s = %s>", use.label, use.param, type_name(t))
		}
		// A fixture for the whole run is written as calls to `json.encode` and `json.decode` (see `split_run_fixture`), which the person didn't write.
		if use.in_fn != nil && strings.has_prefix(use.in_fn.name, "$fixture_encode_") do label = "what a fixture for the whole run provides is encoded, to reach the tests"
		if use.in_fn != nil && strings.has_prefix(use.in_fn.name, "$fixture_use_") do label = "what a fixture for the whole run provides is decoded in each test"
		if query_writes {
			label = fmt.tprintf("this query writes `%s` as JSON", type_name(t))
			at, end = use.in_fn.decl.written_at^, use.in_fn.decl.written_at.offset + 1
		}
		said := wire_said(problem)
		cannot := ways == {.Write} ? "can't be encoded" : ways == {.Read} ? "can't be decoded" : "can't be encoded or decoded"
		ending := problem.reading ? fmt.tprintf(", so `%s` can be encoded but not decoded", type_name(t)) : fmt.tprintf(", so `%s` %s", type_name(t), cannot)
		if problem.path == "" && strings.has_prefix(said, fmt.tprintf("`%s` ", type_name(t))) do ending = "" // the message already says it of the whole
		error(at, end, fmt.tprintf("%s: %s%s", label, said, ending), problem.help)
		return
	}
	name := bound_name(bound)
	if t.kind == .Param && bound.info != marshal_info {
		message: string
		switch bound.info {
		case ord_info: message = fmt.tprintf("`%s` has no order here, and `%s` needs its `%s` to have one", t.name, use.label, use.param)
		case arithmetic_info: message = fmt.tprintf("`%s` isn't known to be a number here, and `%s` needs its `%s` to be one", t.name, use.label, use.param)
		case: message = fmt.tprintf("`%s` isn't known to implement `%s` here, and `%s` needs its `%s` to", t.name, name, use.label, use.param)
		}
		ask_for_bound(error(at, end, message), t, name, use.in_fn)
		return
	}
	switch {
	case bound.info == marshal_info:
		ask_for_bound(error(at, end, fmt.tprintf("`%s` needs its `%s` to be `Marshal`, but %s", use.label, use.param, reason)), t, name, use.in_fn)
	case bound.info == ord_info && use.label == "sortedBy":
		error(at, end, no_order_message(t), ORDER_HELP)
	case bound.info == ord_info:
		error(at, end, fmt.tprintf("`%s` needs its `%s` to have an order, and `%s` doesn't", use.label, use.param, type_name(t)), ORDER_HELP)
	case bound.info == arithmetic_info:
		help := ""
		if t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil && is_arithmetic(t.info.base) do help = fmt.tprintf("Write `type %s(%s): Arithmetic` to make it a number.", t.info.name, type_name(t.info.base))
		error(at, end, fmt.tprintf("`%s` needs its `%s` to be a number, and `%s` isn't", use.label, use.param, type_name(t)), help)
	case:
		if said, fix := undeclared(t, bound); said != "" {
			error(at, end, fmt.tprintf("`%s` needs its `%s` to implement `%s`, and %s", use.label, use.param, name, said), fix)
			return
		}
		error(at, end, fmt.tprintf("`%s` needs its `%s` to implement `%s`, and `%s` doesn't: %s", use.label, use.param, name, type_name(t), implements(t, bound)))
	}
}

// Asks a type's own parameters' bounds where a value is made, as in `Best { items: [...] }` or `Best.empty()`.
ask_type_bounds :: proc(e: ^Expr, info: ^Named_Info, args: []^Type) {
	if info.type_decl == nil || len(info.type_decl.params) != len(info.params) do return
	for p, j in info.params {
		if j >= len(args) do continue
		// Only the written bounds, which come first: a `T` only taken to be `Marshal` is asked where it goes on the wire.
		for b in type_constraints(p)[:min(len(type_constraints(p)), len(info.type_decl.params[j].bounds))] {
			append(&c.bound_uses, Bound_Use{e = e, label = info.name, param = p.name, type = args[j], bound = subst(b, info.params, args), in_fn = c.in_fn, index = -1, tparam = p})
		}
	}
}

// Says how to give a `T` the bound it needs, with the fix: `: Ord` after it, or `+ Ord` after its bounds, where the function that needs it
// declares it; or `<T: Ord>` on a method of the type that declares it, which asks it of that method alone. A `T: Ord` that needs `Arithmetic` gets
// it in place of `Ord`, as `Arithmetic` has an order too.
@(private = "file")
ask_for_bound :: proc(d: ^Diagnostic, t: ^Type, bound: string, f: ^Fn_Info) {
	if d == nil do return
	ours := f != nil && f.pkg == c.pkg && !f.decl.is_generated
	if bound == "Arithmetic" && bound_of(t, ord_info) != nil {
		d.help = len(type_constraints(t)) == 1 ? fmt.tprintf("Write `<%s: Arithmetic>`, which has an order too.", t.name) : fmt.tprintf("Write `Arithmetic` in place of `Ord`, as `%s: Arithmetic` has an order too.", t.name)
		if !ours do return
		in_scope := slice.concatenate([][]^Type{own_params(f), f.tparams}, context.temp_allocator)
		for p, i in f.tparams {
			if p != t do continue
			written, of_interface := written_type_param(f, i)
			if written == nil do break
			if of_interface do d.help = fmt.tprintf("Write `Arithmetic` in place of `Ord` where `%s` declares `%s`, as `%s: Arithmetic` has an order too.", f.default_of.name, t.name, t.name)
			for te in written.bounds {
				if r := prune(resolve_type(te, in_scope, true)); r.kind == .Named && r.info == ord_info {
					fixed(d, te.pos.offset, te.end, "Arithmetic")
					return
				}
			}
		}
		// The type asks for `Ord`, and the method can ask for more.
	}
	d.help = fmt.tprintf("Write `<%s: %s>`.", t.name, bound)
	if len(type_constraints(t)) > 0 do d.help = fmt.tprintf("Write `<%s: %s + %s>`.", t.name, bounds_name(t), bound)
	if !ours do return
	decl := f.decl
	for p, i in f.tparams {
		if p != t do continue
		param, of_interface := written_type_param(f, i)
		if param == nil do return
		// The interface's own, in a default: what's asked of it there is asked of every type that says the interface.
		if of_interface {
			d.help = fmt.tprintf("Write `%s<%s>`, which asks it of every type that says it's a `%s`, or leave the default out and write `%s` on each type.", f.default_of.name, strings.trim_suffix(strings.trim_prefix(d.help, "Write `<"), ">`."), f.default_of.name, f.name)
		}
		if written := param.bounds; len(written) > 0 {
			after := slice.last(written).end
			fixed(d, after, after, fmt.tprintf(" + %s", bound))
		} else {
			after := param.pos.offset + len(p.name)
			fixed(d, after, after, fmt.tprintf(": %s", bound))
		}
		return
	}
	if f.owner == nil do return
	for p in own_params(f) {
		if p != t do continue
		// What the type asks of it, it keeps.
		d.help = fmt.tprintf("Write `<%s: %s>` on this method, which asks it for this method alone.", t.name, bound)
		if len(decl.params) == 0 {
			fixed(d, decl.end, decl.end, fmt.tprintf("<%s: %s>", t.name, bound))
		} else if at := type_params_end(decl); at >= 0 {
			fixed(d, at, at, fmt.tprintf(", %s: %s", t.name, bound))
		}
		return
	}
}

// Where a function's type parameter is written. A default's are its `self`'s type, which is written nowhere, then the interface's own, then
// the method's, and only the method's are in its declaration.
@(private = "file")
written_type_param :: proc(f: ^Fn_Info, i: int) -> (param: ^Type_Param_Decl, of_interface: bool) {
	if f.default_self == nil do return i >= 0 && i < len(f.decl.params) ? &f.decl.params[i] : nil, false
	of := f.default_of
	if i <= 0 || of == nil || of.iface_decl == nil do return nil, false
	if i <= len(of.params) do return i - 1 < len(of.iface_decl.params) ? &of.iface_decl.params[i - 1] : nil, true
	own := i - 1 - len(of.params)
	return own < len(f.decl.params) ? &f.decl.params[own] : nil, false
}

// A `T` used for what it isn't bound by: reports it, with how to ask for the bound.
@(private = "file")
unbounded :: proc(pos: Pos, end: int, t: ^Type, message: string, bound: string) {
	// A default's `self`, which is whatever type takes it. An order is asked of each type that does, as what it's given to a function for is.
	// Arithmetic isn't yet, as a `Decimal` that's divided would have to be refused there too.
	if t.is_self && c.in_fn != nil && c.in_fn.default_self == t {
		if bound == "Ord" {
			for ask in c.in_fn.default_asks do if ask.pos.offset == pos.offset && ask.param == "" do return
			append(&c.in_fn.default_asks, Default_Ask{type = t, bound = marker(ord_info), label = strings.clone(checked_text()[pos.offset:min(end, len(checked_text()))]), pos = pos, end = end, file = c.file, index = -1})
			return
		}
		iface := self_seen_through(t)
		error(pos, end, fmt.tprintf("a default sees `self` only through `%s`'s methods, so it can't be used as a number", iface), fmt.tprintf("Declare a method for it in `%s`, or leave the default out and write `%s` on each type.", iface, c.in_fn.name))
		return
	}
	ask_for_bound(error(pos, end, message), t, bound, c.in_fn)
}

SELF_HAS_NO_NAME :: "A default's `self` is whichever type took the default, which has no name here. It's seen only through the interface's methods."

// The name of the interface a default's `self` is seen through.
@(private = "file")
self_seen_through :: proc(t: ^Type) -> string {
	if len(type_constraints(t)) == 0 do return "the interface"
	return prune(type_constraints(t)[0]).info.name
}

// A default's `self` asked for a field, or a method the interface doesn't declare, which differ from one type that takes it to the next.
@(private = "file")
not_through_interface :: proc(t: ^Type, name: string, pos: Pos, end: int, called := false) {
	iface := self_seen_through(t)
	// One the interface has, read without calling it.
	if !called {
		for b in type_constraints(t) {
			if of := prune(b); of.kind == .Named && of.info.kind == .Interface && name in of.info.methods {
				fixed(error(pos, end, fmt.tprintf("`%s` is a method, so it has to be called: `.%s(...)`", name, name), fmt.tprintf("Write `self.%s(...)`, with what `%s` says it takes.", name, iface)), end, end, "()")
				return
			}
		}
	}
	error(pos, end, fmt.tprintf("a default sees `self` only through `%s`'s methods, and `%s` has no `%s`", iface, iface, name), fmt.tprintf("Declare it in `%s`, or leave the default out and write the method on each type.", iface))
}

// The one interface of this package with a method of this name: what a `T` that calls it would be bound by.
@(private = "file")
interface_with :: proc(method: string) -> ^Named_Info {
	found: ^Named_Info
	for _, info in c.pkg.types {
		if info.kind != .Interface || method not_in info.methods do continue
		if found != nil do return nil
		found = info
	}
	return found
}

// A map's keys and a set's items are hashed and compared, which can't be done meaningfully for a function.
@(private = "file")
check_key :: proc(e: ^Expr) {
	res, is_call := e.res.(Res_Call)
	if !is_call || len(res.to) == 0 do return
	key := res.to[0]
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	whole_seen := make(map[^Named_Info]bool, context.temp_allocator)
	// `hashOf(value)` hashes what a map would, so it's refused what a map's keys are.
	whose := res.f.owner == nil ? "`hashOf`'s value" : fmt.tprintf("a `%s`'s %s", res.f.owner.name, "keys" if res.f.owner.name != "Set" && res.f.owner.name != "MutSet" else "items")
	if whole := keeps_c_whole(key, &whole_seen); whole != nil {
		holds := types_equal(whole, prune(key)) ? "it" : fmt.tprintf("it holds `%s`, which", type_name(whole))
		error(e.pos, e.end, fmt.tprintf("%s can't be `%s`, as %s keeps the rest of C's struct, which has no equality to hash", whose, type_name(key), holds), "Key it by the fields it names, or by something of the program's own.")
		return
	}
	if inside := holds_fn(key, &seen); inside != nil {
		help := res.f.owner == nil ? "Hash something that names the function, as a string or a union." : "Key it by something that names the function, as a string or a union."
		if types_equal(inside, key) {
			error(e.pos, e.end, fmt.tprintf("%s can't be `%s`, as a function has no equality to hash", whose, type_name(key)), help)
		} else {
			error(e.pos, e.end, fmt.tprintf("%s can't be `%s`, as it holds `%s`, and a function has no equality to hash", whose, type_name(key), type_name(inside)), help)
		}
		return
	}
}

// The first function type in `t`, through what it's made of, or nil. A `T` is left to whoever knows what it is.
@(private = "file")
holds_fn :: proc(t: ^Type, seen: ^map[^Named_Info]bool) -> ^Type {
	t := prune(t)
	#partial switch t.kind {
	case .Fn:
		return t
	case .Set:
		for m in type_members(t) {
			if inside := holds_fn(m, seen); inside != nil do return inside
		}
	case .Named, .Variant:
		for a in t.args {
			if inside := holds_fn(a, seen); inside != nil do return inside
		}
		// What's mutable or an interface is hashed by its address, and what's opaque by what it holds, which is its own package's business.
		info := t.info
		if info.is_mutable || info.kind == .Interface || info.kind == .Foreign || info in seen do return nil
		seen[info] = true
		for f in info.fields {
			if inside := holds_fn(subst(f.type, info.params, t.args), seen); inside != nil do return inside
		}
		for v in info.variants {
			for f in v.fields {
				if inside := holds_fn(subst(f.type, info.params, t.args), seen); inside != nil do return inside
			}
			for p in v.payload {
				if inside := holds_fn(subst(p, info.params, t.args), seen); inside != nil do return inside
			}
		}
		if info.kind == .Distinct && info.base != nil do return holds_fn(subst(info.base, info.params, t.args), seen)
	}
	return nil
}

// Where a function passes its own `T: Marshal` on: to which function, and which of that function's type parameters it becomes.
Wire_Edge :: struct {
	callee: ^Fn_Info,
	index:  int,
}

// What a call asks of a `T: Marshal`, from what the function does with it, through whatever it passes it on to: writing, as the prelude's
// `$marshal`, `$writeJson` and `$writeJsonSpelled` do, or reading, as `$unmarshal`, `$readJson` and `$readJsonSpelled` do.
// So `json.encode` and a route's answer ask that a type can be written, and `json.decode` and a route's body that it can be read, with no
// name for either in a library's signatures. A function that passes it nowhere asks both, as that's what `Marshal` says, except a
// template's, which is asked again for each type it's made for. A type's own bound asks both.
wire_ways_for :: proc(use: Bound_Use) -> Wire_Ways {
	b := prune(use.bound)
	if use.ways != {} do return use.ways
	if use.callee == nil || use.index < 0 || !means_marshal(b) do return WIRE_BOTH
	seen := make(map[^Type]bool, context.temp_allocator)
	ways := wire_ways_of(use.callee, use.index, &seen)
	if ways == {} && !use.callee.decl.reads_types do return WIRE_BOTH
	return ways
}

@(private = "file")
wire_ways_of :: proc(f: ^Fn_Info, index: int, seen: ^map[^Type]bool) -> Wire_Ways {
	if f.library == "prelude" && f.decl.body == nil {
		switch f.name {
		case "$marshal", "$writeJson", "$writeJsonSpelled": return {.Write}
		case "$unmarshal", "$readJson", "$readJsonSpelled": return {.Read}
		}
	}
	if index < 0 || index >= len(f.tparams) do return {}
	p := f.tparams[index]
	if p in seen do return {}
	seen[p] = true
	ways: Wire_Ways
	edges := c.wire_edges[p] or_else nil
	for e in edges do ways += wire_ways_of(e.callee, e.index, seen)
	return ways
}

// A bound that's `Marshal`, or an interface that says each of its types is, as `T: http.HttpError`: a call that gives one is asked what
// `Marshal` would ask, by what the function does with it, as for `T: Marshal`.
means_marshal :: proc(b: ^Type) -> bool {
	return b.kind == .Named && b.info != nil && (b.info == marshal_info || b.info.kind == .Interface && b.info.asks_marshal)
}

// Notes where a function passes its own `T: Marshal` on, as itself or inside something such as `List<T>`, before what's been given is asked.
@(private = "file")
note_wire_edge :: proc(use: Bound_Use) {
	if use.callee == nil || use.in_fn == nil || use.index < 0 || len(use.in_fn.tparams) == 0 do return
	if !means_marshal(prune(use.bound)) do return
	note :: proc(t: ^Type, use: Bound_Use, depth: int) {
		t := prune(t)
		if depth > 16 do return
		#partial switch t.kind {
		case .Param:
			if !slice.contains(use.in_fn.tparams, t) do return
			if t not_in c.wire_edges do c.wire_edges[t] = make([dynamic]Wire_Edge)
			append(&c.wire_edges[t], Wire_Edge{use.callee, use.index})
		case .Named, .Variant:
			for a in t.args do note(a, use, depth + 1)
		case .Set:
			for m in type_members(t) do note(m, use, depth + 1)
		}
	}
	note(use.type, use, 0)
}

// Makes the wire methods of a type that doesn't say `: Marshal`, the first time code generation needs them, in the type's package, and declares
// them as its methods. Their bodies wait for `ready_wire_method`, as anything generated for the wire does.
make_wire_methods :: proc(info: ^Named_Info) {
	if info == nil || info.is_prelude || info.type_decl == nil || info.pkg == nil || info.pkg.ast == nil || info in c.wire_made do return
	d := info.type_decl
	if !on_the_wire_unasked(d) do return
	// The door before anything's written: a function lowered ahead stops here, with nothing half made (`lab_abandon`).
	lab_door(.Checker)
	defer lab_door_close()
	c.wire_made[info] = true
	saved_pkg, saved_file, saved_prelude := c.pkg, c.file, c.in_prelude
	defer c.pkg, c.file, c.in_prelude = saved_pkg, saved_file, saved_prelude
	c.pkg, c.file, c.in_prelude = info.pkg, info.pkg.file, false
	ast := info.pkg.ast
	text := wire_source(info.pkg.file, ast, d)
	if text == "" do return
	for decl in parse_wire_methods(info.pkg.file, text, d, ast) {
		if decl.owner == d.name && decl.name not_in info.methods do info.methods[decl.name] = declare_fn(decl, info, info.params)
	}
}

// Makes a type's `$rule` and `$literals`, what `ruleOf<T>()` and `literalsOf<T>()` call, the first time code generation asks for either, in the
// type's package. They're read from its declaration, as `fact_source` says, and their bodies wait as a wire method's do.
make_fact_methods :: proc(info: ^Named_Info) {
	// `json.Value` and `json.Numeral` are the prelude's, with their methods in `json`'s file.
	library := prelude_qualifier(info)
	if info == nil || info.is_prelude && library == "" || info.type_decl == nil || info.pkg == nil || info.pkg.ast == nil || info in c.facts_made do return
	// As `make_wire_methods`.
	lab_door(.Checker)
	defer lab_door_close()
	c.facts_made[info] = true
	d := info.type_decl
	saved_pkg, saved_file, saved_prelude := c.pkg, c.file, c.in_prelude
	defer c.pkg, c.file, c.in_prelude = saved_pkg, saved_file, saved_prelude
	c.pkg, c.file, c.in_prelude = info.pkg, info.pkg.file, info.is_prelude
	ast := info.pkg.ast
	methods: ^File_AST
	if library != "" {
		for pkg in c.packages do if pkg.lib != nil && pkg.lib.name == library do methods = pkg.ast
	}
	text := fact_source(info.pkg.file, ast, d, methods)
	if text == "" do return
	before := len(ast.fns)
	parse_generated(info.pkg.file, text, d.pos, d.end, ast)
	for decl in ast.fns[before:] {
		if decl.owner == d.name && decl.name not_in info.methods do info.methods[decl.name] = declare_fn(decl, info, info.params)
	}
}

// A type's generated `$marshal` and the rest are checked the first time code generation reaches one, in the type's package: most types are
// never written or read, and by then whatever is reached has been asked whether it can be. A generic type that doesn't say `: Marshal` has its
// `T`s taken to be `Marshal` while these are checked, as what each turned out to be was asked where it was written or read.
// Off for a test that wants every body of the prelude checked, whatever a program reaches.
lazy_bodies := true

// A function of the prelude that nothing has called yet is checked when code generation first reaches it, in the prelude.
ready_body :: proc(f: ^Fn_Info) {
	if f == nil || f.state != .Unchecked || f.decl == nil || f.decl.body == nil do return
	lab_door(.Checker)
	defer lab_door_close()
	if f.decl.is_generated && f.owner != nil && is_wire_method(f.name) {
		ready_wire_method(f)
		return
	}
	if f.pkg == nil || f.pkg != c.prelude && f.pkg.lib == nil do return
	saved_pkg, saved_file, saved_prelude, saved_binding := c.pkg, c.file, c.in_prelude, c.next_binding
	defer c.pkg, c.file, c.in_prelude, c.next_binding = saved_pkg, saved_file, saved_prelude, saved_binding
	c.pkg, c.file, c.in_prelude = f.pkg, f.pkg.file, f.pkg == c.prelude
	phase := enter_phase(.Check)
	defer enter_phase(phase)
	check_fn_body(f)
	settle_uses()
}

ready_wire_method :: proc(f: ^Fn_Info) {
	if f == nil || f.state != .Unchecked || f.decl.body == nil || !f.decl.is_generated || f.owner == nil || !is_wire_method(f.name) do return
	saved_pkg, saved_file, saved_prelude, saved_binding := c.pkg, c.file, c.in_prelude, c.next_binding
	defer c.pkg, c.file, c.in_prelude, c.next_binding = saved_pkg, saved_file, saved_prelude, saved_binding
	c.pkg, c.file, c.in_prelude = f.pkg, f.pkg.file, f.library == "prelude"
	owner := f.owner
	kept := make([][]^Type, len(owner.params), context.temp_allocator)
	for p, i in owner.params {
		kept[i] = type_constraints(p)
		if !is_marshal(p) do type_extra_mut(p).constraints = slice.concatenate([][]^Type{type_constraints(p), {marker(marshal_info)}})
	}
	defer for p, i in owner.params do type_extra_mut(p).constraints = kept[i]
	phase := enter_phase(.Check)
	defer enter_phase(phase)
	check_fn_body(f)
	settle_uses()
}

// What `Marshal<string>` says goes on the wire, or nil for a type that goes field by field.
marshal_wire_type :: proc(info: ^Named_Info) -> ^Type {
	for target in info.conforms {
		t := prune(target)
		if t.kind == .Named && t.info == c.prelude.types["Marshal"] && prune(t.args[0]).kind != .Void do return t.args[0]
	}
	return nil
}

// A `T: Marshal`, or a `T` of a type that's `Marshal`.
is_marshal :: proc(t: ^Type) -> bool {
	if bound_of(t, marshal_info) != nil do return true
	// Or bound by an interface that says its types are, as `T: HttpError` is.
	p := prune(t)
	if p.kind != .Param do return false
	for have in type_constraints(p) {
		if b := prune(have); b.kind == .Named && b.info != nil && b.info.asks_marshal do return true
	}
	return false
}

// The ways a value goes over the wire: written out, and read back in. `json.encode` and a route's answer ask that a type can be written;
// `json.decode` and a route's body ask that it can be read. There's one bound, `Marshal`, and which ways a call asks of it is worked out
// from what the function does with it: see `wire_ways_of`.
Wire_Way :: enum {
	Write,
	Read,
}

Wire_Ways :: bit_set[Wire_Way]

WIRE_BOTH :: Wire_Ways{.Write, .Read}

// Why something can't go on the wire, and where in what was asked: `path` is the fields leading there, such as `steps.onDone`, and empty for
// the whole value. `alone` says it of the thing itself, as in "`fn(): int` is a function", and `at` follows a path, as in "is a function".
Wire_Problem :: struct {
	path:    string,
	alone:   string,
	at:      string,
	reading: bool, // it can be written, and this is why it can't be read
	help:    string,
}

// The message for a problem, from the top of what was asked.
wire_said :: proc(p: Wire_Problem) -> string {
	if p.alone == "" do return ""
	return p.path == "" ? p.alone : fmt.tprintf("`%s` %s", p.path, p.at)
}

@(private = "file")
wire_under :: proc(step: string, p: Wire_Problem) -> Wire_Problem {
	if p.alone == "" do return p
	out := p
	out.path = p.path == "" ? step : fmt.tprintf("%s.%s", step, p.path)
	return out
}

@(private = "file")
wire_leaf :: proc(t: ^Type, alone, at: string, help := "") -> Wire_Problem {
	return Wire_Problem{alone = fmt.tprintf("`%s` %s", type_name(t), alone), at = at, help = help}
}

// What's been worked out about a type declared by its fields, once per type and way. A generic one is worked out with its `T`s left as
// they are; those are asked of what it's given each time.
Wire_Known :: struct {
	info: ^Named_Info,
	way:  Wire_Way,
}

// Whether something on the way was taken as fine because it was still being worked out, as a type that holds itself is, so what was
// found can't be kept for later.
@(private = "file")
wire_took_on_trust: bool

// Why this can't go on the wire, or "" if it can.
marshal_reason :: proc(t: ^Type, seen: ^map[^Named_Info]bool, ways := WIRE_BOTH) -> string {
	return wire_said(wire_problem(t, ways, seen))
}

// What's wrong with putting `t` on the wire the ways asked. `inside` is set while a declaration's own fields are read, where its `T`s stand
// for whatever it's given, which is asked of that each time.
wire_problem :: proc(t: ^Type, ways: Wire_Ways, seen: ^map[^Named_Info]bool, inside := false) -> Wire_Problem {
	if ways == {} do return {}
	t := prune(t)
	#partial switch t.kind {
	case .Prim:
		return {}
	case .Poison, .Var, .Never, .Void:
		return {}
	case .Fn:
		// A view that leaves a field out can only be written, so it's no help to what reads.
		help := .Read in ways ? "Change the type to hold data in its place." : "Leave it out with a view, or change the type to hold something that can be encoded."
		return wire_leaf(t, "is a function", "is a function", help)
	case .Param:
		if inside || is_marshal(t) do return {}
		return Wire_Problem{alone = fmt.tprintf("`%s` isn't declared `%s: Marshal`", t.name, t.name), at = fmt.tprintf("is a `%s`, which isn't declared `%s: Marshal`", t.name, t.name)}
	case .Set:
		for m in type_members(t) {
			if p := wire_problem(m, ways, seen, inside); p.alone != "" do return p
		}
		if reason := union_overlap(t); reason != "" do return Wire_Problem{alone = reason, at = fmt.tprintf("is `%s`, which %s", type_name(t), strings.trim_prefix(reason, fmt.tprintf("`%s` ", type_name(t))))}
		return {}
	case .Variant:
		return wire_leaf(t, "is one variant of a union, which can't be encoded on its own", fmt.tprintf("is `%s`, one variant of a union, which can't be encoded on its own", type_name(t)), "Use its union's type instead.")
	case .Named:
		info := t.info
		if info.is_prelude && (info.name == "Value" || info.name == "$Any") do return {} // already the tree, which is what a log record's fields are
		if info == redacted_info do return wire_problem(t.args[0], ways, seen, inside)
		// A change to a field is that field's value, or absent.
		if info.is_prelude && (info.name == "FieldChange" || info.name == "NestedChange") do return wire_problem(t.args[0], ways, seen, inside)
		if info == option_info {
			inner := prune(t.args[0])
			if inner.kind == .Named && inner.info == option_info do return wire_leaf(t, "would encode `None` and `Some(None)` the same way", fmt.tprintf("is `%s`, which would encode `None` and `Some(None)` the same way", type_name(t)))
			return wire_problem(inner, ways, seen, inside)
		}
		// A set is a list on the wire, and a tuple a list of exactly its length, so each goes as what it holds.
		if info == list_info || info.is_prelude && info.name == "Set" do return wire_problem(t.args[0], ways, seen, inside)
		if info.is_tuple {
			for a in t.args {
				if p := wire_problem(a, ways, seen, inside); p.alone != "" do return p
			}
			return {}
		}
		if info.is_prelude && info.name == "Map" {
			if !marshals_to_text(t.args[0]) do return Wire_Problem{alone = fmt.tprintf("the keys of `%s` aren't text, which is all an object's can be", type_name(t)), at = fmt.tprintf("is `%s`, whose keys aren't text, which is all an object's can be", type_name(t))}
			return wire_problem(t.args[1], ways, seen, inside)
		}
		return wire_named(t, ways, seen, inside)
	}
	return wire_leaf(t, "can't be encoded", fmt.tprintf("is `%s`, which can't be encoded", type_name(t)))
}

// A type that's declared: what it says it is, or what it's made of.
@(private = "file")
wire_named :: proc(t: ^Type, ways: Wire_Ways, seen: ^map[^Named_Info]bool, inside: bool) -> Wire_Problem {
	info := t.info
	d := info.type_decl
	name := type_name(t)
	switch {
	case info.kind == .Interface && info.asks_marshal:
		// Written as what it holds, through its table. Nothing that's read says which of its types to make.
		if .Read not_in ways do return {}
		return Wire_Problem{alone = fmt.tprintf("`%s` is an interface: a value held as one is encoded as the type it holds, but it can't be decoded, as nothing that's read says which of its types to make", name), at = fmt.tprintf("is `%s`, an interface, which can be encoded but not decoded, as nothing that's read says which of its types to make", name), reading = true, help = fmt.tprintf("Decode one of the types that says `%s`, and hold that as `%s`.", name, name)}
	case info.kind == .Interface:
		return wire_leaf(t, "is an interface, which could hold anything", fmt.tprintf("is `%s`, an interface, which could hold anything", name))
	case info.kind == .Foreign:
		return wire_leaf(t, "is a handle for C, which has no encoded form", fmt.tprintf("is `%s`, a handle for C, which has no encoded form", name))
	case c_struct_of(t) != nil && c_struct_of(t).rest:
		return wire_leaf(t, "keeps the rest of C's struct, which has no encoded form", fmt.tprintf("is `%s`, which keeps the rest of C's struct, and that has no encoded form", name), "Encode a record of the program's own, made of the fields it reads from this one.")
	case d == nil || info.is_prelude && says_marshal(d) == nil && prelude_qualifier(info) == "": // `json.Numeral` is asked as a library's type is
		return wire_leaf(t, "has no encoded form", fmt.tprintf("is `%s`, which has no encoded form", name))
	}
	says := says_marshal(d)
	if says == nil {
		switch {
		case info.is_mutable:
			return wire_leaf(t, "is a `mutable type`, which can't be encoded yet", fmt.tprintf("is `%s`, a `mutable type`, which can't be encoded yet", name), "Use a type that can't change. Decoding makes values to be shared.")
		case info.is_opaque:
			return wire_leaf(t, "is opaque, and doesn't declare how it's encoded", fmt.tprintf("is `%s`, which is opaque, and doesn't declare how it's encoded", name), "Declare how it's encoded, as `: Marshal<string>`, and write `marshal` and `unmarshal`. Encoding it field by field would bypass what makes one.")
		case !on_the_wire_unasked(d) || info.database != nil:
			return wire_leaf(t, "has no encoded form", fmt.tprintf("is `%s`, which has no encoded form", name))
		case "marshal" in info.methods || "unmarshal" in info.methods:
			return wire_leaf(t, "has a `marshal` or an `unmarshal` of its own, but doesn't declare `Marshal<...>`", fmt.tprintf("is `%s`, which has a `marshal` or an `unmarshal` of its own, but doesn't declare `Marshal<...>`", name), "Declare it, as `: Marshal<string>`, so they're used.")
		}
	} else if wire := marshal_wire_type(info); wire != nil {
		// On the wire as a view of itself, which is read back through the view, so it can be read if the view can be.
		if is_own_view(info, wire) {
			if .Read not_in ways do return {}
			p := wire_problem(wire, {.Read}, seen, inside)
			if p.alone == "" do return {}
			return Wire_Problem{alone = fmt.tprintf("`%s` is encoded as `%s`, and %s", name, type_name(wire), wire_said(p)), at = fmt.tprintf("is `%s`, which is encoded as `%s`, and that can't be decoded", name, type_name(wire)), reading = true, help = p.help}
		}
		// Its wire form was checked where it says so, except for what its type arguments make of it. Two that are each on the wire as the other
		// would ask that forever, so one already being asked about is taken on trust, as a field that leads back is.
		if len(t.args) == 0 do return {}
		if info in seen {
			wire_took_on_trust = true
			return {}
		}
		seen[info] = true
		defer delete_key(seen, info)
		return wire_problem(subst(wire, info.params, t.args), ways, seen, inside)
	}
	// Field by field: a type that says it's `Marshal` was checked for writing where it says so, but not with what it's given. What it's made
	// of is asked here, once per type and way.
	for way in ways {
		if says != nil && way == .Write do continue
		p := wire_own(info, way, seen)
		if p.alone != "" && (says == nil || p.reading) do return p
	}
	for a in t.args {
		if p := wire_problem(a, ways, seen, inside); p.alone != "" do return p
	}
	return {}
}

// What a type's own fields and variants are, one way, with its `T`s left as they are.
@(private = "file")
wire_own :: proc(info: ^Named_Info, way: Wire_Way, seen: ^map[^Named_Info]bool) -> Wire_Problem {
	key := Wire_Known{info, way}
	if known, ok := c.wire_known[key]; ok do return known
	if info in seen {
		wire_took_on_trust = true
		return {}
	}
	seen[info] = true
	defer delete_key(seen, info)
	trusted := wire_took_on_trust
	wire_took_on_trust = false
	found := wire_fields_of(info, Wire_Ways{way}, seen)
	if !wire_took_on_trust do c.wire_known[key] = found
	wire_took_on_trust = wire_took_on_trust || trusted
	return found
}

@(private = "file")
wire_fields_of :: proc(info: ^Named_Info, ways: Wire_Ways, seen: ^map[^Named_Info]bool) -> Wire_Problem {
	d := info.type_decl
	// A view is read back into what it's a view of, so one that leaves out a field of that can only be written. What its methods gave is ignored.
	view := d.derived != nil && !d.derived.changes
	if .Read in ways && view {
		of := d.derived.target != nil ? d.derived.target.name : "what it's of"
		// One that ends with `..` is read as itself, so a client can't send what a method works out.
		if d.derived.rest && len(d.derived.called) > 0 {
			method := d.derived.called[0].name
			return Wire_Problem{alone = fmt.tprintf("`%s` ends with `..` and lists `%s`, a method, so it can't be decoded", info.name, method), at = fmt.tprintf("is `%s`, which ends with `..` and lists a method, and can't be decoded", info.name), reading = true, help = fmt.tprintf("A view that ends with `..` is read as itself, and a client can't send what a method works out. Take `%s` out of it, or declare another view to write.", method)}
		}
		if left := view_left_out(d); left != "" && !view_reads_as_itself(d) {
			return Wire_Problem{alone = fmt.tprintf("`%s` leaves out `%s.%s`, so it can't be decoded", info.name, of, left), at = fmt.tprintf("is `%s`, which leaves out `%s.%s` and can't be decoded", info.name, of, left), reading = true, help = fmt.tprintf("A view is decoded into `%s`, so it has to list every field of it. Or end its list with `..` to read it as a record of its own, with only fields and no methods, and make `%s` from it with `into`.", of, of)}
		}
		// Read into what it's of, it reads each field through its own view into what that's of, which one read as itself can't make.
		if !view_reads_as_itself(d) && d.derived.target != nil {
			itself :: proc(t: ^Type) -> ^Named_Info {
				p := prune(t)
				if p == nil || p.kind != .Named do return nil
				if view_reads_as_itself(p.info.type_decl) do return p.info
				for a in p.args do if found := itself(a); found != nil do return found
				return nil
			}
			for f in info.fields {
				if view_calls(d, f.name) do continue
				inner := itself(f.type)
				if inner == nil do continue
				return Wire_Problem{alone = fmt.tprintf("`%s.%s` goes through `%s`, which is read as itself and can't make what `%s` is of", info.name, f.name, inner.name, inner.name), at = fmt.tprintf("is `%s`, whose `%s` is read as itself and can't make what `%s` is of", info.name, f.name, info.name), reading = true, help = fmt.tprintf("`%s` ends with `..`, so it can't make what it's of. End `%s`'s list with `..` too, to read it as itself, or decode it through views that list every field.", inner.name, info.name)}
			}
		}
	}
	#partial switch info.kind {
	case .Record:
		for f in info.fields {
			if view && ways == {.Read} && view_calls(d, f.name) do continue
			if p := wire_problem(f.type, ways, seen, true); p.alone != "" do return wire_under(f.name, p)
		}
	case .Union:
		for v, i in info.variants {
			if i < len(d.variants) && len(d.variants[i].payload) > 1 {
				return Wire_Problem{path = v.name, alone = "-", at = "holds more than one value without naming them, so it has no encoded form", help = "Give them names: `Pair { a: int, b: int }`."}
			}
			for f in v.fields {
				if f.name == "type" do return Wire_Problem{path = fmt.tprintf("%s.type", v.name), alone = "-", at = "has the name the encoding uses for the variant", help = fmt.tprintf("Give the field another name. Encoded, `type` names the variant, as in `{{\"type\": \"%s\", ...}}`.", v.name)}
				if p := wire_problem(f.type, ways, seen, true); p.alone != "" do return wire_under(v.name, wire_under(f.name, p))
			}
			for p in v.payload {
				if found := wire_problem(p, ways, seen, true); found.alone != "" do return wire_under(v.name, found)
			}
		}
	case .Distinct:
		if info.base != nil do return wire_problem(info.base, ways, seen, true)
	}
	return {}
}

// What `toml.encode` and `toml.decode` are given, which TOML can say less of than JSON: it has no null, so a `None` in a list and a change
// that clears a field have nothing to be written as. What's given is known at each call, so that's where it's refused, in place of a panic or
// a clear that's silently dropped.
@(private = "file")
check_toml_use :: proc(use: Bound_Use) {
	if use.callee == nil || use.callee.library != "toml" || use.callee.name != "encode" && use.callee.name != "decode" do return
	b, t := prune(use.bound), prune(use.type)
	if b.kind != .Named || b.info != marshal_info || t.kind == .Param do return
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	p := toml_problem(t, &seen)
	if p.alone == "" do return
	at, end := call_place(use.e)
	error(at, end, fmt.tprintf("%s<%s>: %s", use.label, type_name(t), wire_said(p)), p.help)
}

@(private = "file")
toml_problem :: proc(t: ^Type, seen: ^map[^Named_Info]bool) -> Wire_Problem {
	t := prune(t)
	if t.kind == .Set {
		for m in type_members(t) {
			if p := toml_problem(m, seen); p.alone != "" do return p
		}
		return {}
	}
	if t.kind != .Named do return {}
	info := t.info
	name := type_name(t)
	if info.is_prelude && info.name == "FieldChange" {
		if inner := prune(t.args[0]); inner.kind == .Named && inner.info == option_info {
			return wire_leaf(t, "can clear a field with `Set(None)`, which TOML has no null to say", fmt.tprintf("is `%s`, which can clear it with `Set(None)`, and TOML has no null to say that", name), "TOML can't clear a field. Read and write a change like this as JSON or YAML.")
		}
		return toml_problem(t.args[0], seen)
	}
	if info.is_prelude && info.name == "NestedChange" {
		return wire_leaf(t, "can `Clear` a record, which TOML has no null to say", fmt.tprintf("is `%s`, which can `Clear` it, and TOML has no null to say that", name), "TOML can't clear a field. Read and write a change like this as JSON or YAML.")
	}
	if info == list_info || info.is_prelude && info.name == "Set" || info.is_tuple {
		for a in t.args {
			if inner := prune(a); inner.kind == .Named && inner.info == option_info {
				return wire_leaf(t, "can hold a `None`, which a list in TOML can't, as it has no null", fmt.tprintf("is `%s`, which can hold a `None`, and a list in TOML can't, as it has no null", name), "Make what the list holds not optional, or read and write this as JSON or YAML.")
			}
			if p := toml_problem(a, seen); p.alone != "" do return p
		}
		return {}
	}
	if info == option_info || info == redacted_info do return toml_problem(t.args[0], seen)
	if info.is_prelude && info.name == "Map" do return toml_problem(t.args[1], seen)
	if info.is_prelude || info.type_decl == nil || info in seen do return {}
	seen[info] = true
	if wire := marshal_wire_type(info); wire != nil do return toml_problem(subst(wire, info.params, t.args), seen)
	#partial switch info.kind {
	case .Record:
		for f in info.fields {
			if p := toml_problem(subst(f.type, info.params, t.args), seen); p.alone != "" do return wire_under(f.name, p)
		}
	case .Union:
		for v in info.variants {
			for f in v.fields {
				if p := toml_problem(subst(f.type, info.params, t.args), seen); p.alone != "" do return wire_under(v.name, wire_under(f.name, p))
			}
			for each in v.payload {
				if p := toml_problem(subst(each, info.params, t.args), seen); p.alone != "" do return wire_under(v.name, p)
			}
		}
	case .Distinct:
		if info.base != nil do return toml_problem(subst(info.base, info.params, t.args), seen)
	}
	return {}
}

// What can be seen of a value on the wire before reading it, in the order of `$Wire`'s variants, and so of the prelude's `$wireKind`.
Wire_Kind :: enum {
	Absent,
	Null,
	Flag,
	Number,
	Text,
	Items,
	Fields,
}

// Which of those a type can be read from. An unnamed union is told apart by these alone, so this must be right for everything that gets past `union_overlap`: it may list more than there are, never fewer.
wire_kinds :: proc(t: ^Type, seen: ^map[^Named_Info]bool) -> bit_set[Wire_Kind] {
	t := prune(t)
	ALL :: bit_set[Wire_Kind]{.Absent, .Null, .Flag, .Number, .Text, .Items, .Fields}
	#partial switch t.kind {
	case .Prim:
		if t.prim == .String || t.prim == .Char do return {.Text}
		if t.prim == .Decimal do return {.Text, .Number}
		return t.prim == .Bool ? {.Flag} : {.Number}
	case .Set:
		out: bit_set[Wire_Kind]
		for m in type_members(t) do out += wire_kinds(m, seen)
		return out
	case .Named:
		info := t.info
		switch {
		case info == redacted_info: return wire_kinds(t.args[0], seen) + {.Text} // it's written as `***`, whatever it is
		case info == option_info: return wire_kinds(t.args[0], seen) + {.Absent, .Null}
		case info.is_prelude && info.name == "FieldChange": return wire_kinds(t.args[0], seen) + {.Absent}
		case info.is_prelude && info.name == "NestedChange": return wire_kinds(t.args[0], seen) + {.Absent, .Null}
		case info == list_info || info.is_tuple || info.is_prelude && info.name == "Set": return {.Items}
		case info.is_prelude && info.name == "Map": return {.Fields}
		case info.is_prelude && (info.name == "Value" || info.name == "$Any"): return ALL
		case info in seen: return ALL
		}
		seen[info] = true
		defer delete_key(seen, info)
		if wire := marshal_wire_type(info); wire != nil do return wire_kinds(len(info.params) > 0 ? subst(wire, info.params, t.args) : wire, seen)
		#partial switch info.kind {
		case .Record: return {.Fields}
		case .Distinct: return info.base != nil ? wire_kinds(len(info.params) > 0 ? subst(info.base, info.params, t.args) : info.base, seen) : ALL
		case .Union:
			for v in info.variants {
				if len(v.fields) > 0 || len(v.payload) > 0 do return {.Fields}
			}
			return {.Text}
		}
	}
	return ALL
}

// Why an unnamed union can't be told apart on the wire, or "" if it can, meaning no two of its members can be read from the same kind of thing.
@(private = "file")
union_overlap :: proc(t: ^Type) -> string {
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	for a, i in type_members(t) {
		if prune(a).kind == .Param do return fmt.tprintf("`%s` can't be told apart once encoded, since `%s` could be any of its members", type_name(t), type_name(a))
		for b in type_members(t)[i + 1:] {
			if prune(b).kind == .Param do continue // the outer loop reports it on its own turn
			if wire_kinds(a, &seen) & wire_kinds(b, &seen) != {} do return fmt.tprintf("`%s` can't be told apart once encoded, as `%s` and `%s` can look the same", type_name(t), type_name(a), type_name(b))
		}
	}
	return ""
}

// A map's keys. `string`, or something that says it's one.
@(private = "file")
marshals_to_text :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t.kind == .Param do return false
	if t.kind == .Prim do return t.prim == .String || t.prim == .Decimal
	if t.kind != .Named || t.info.kind != .Distinct do return false
	if wire := marshal_wire_type(t.info); wire != nil do return marshals_to_text(wire)
	return !t.info.is_opaque && t.info.base != nil && marshals_to_text(t.info.base)
}

check_marshal_conformance :: proc(info: ^Named_Info, target: ^Type) {
	d := info.type_decl
	if d == nil do return
	failed := false
	complain :: proc(failed: ^bool, pos: Pos, end: int, message: string, help := "") {
		failed^ = true
		error(pos, end, message, help)
	}
	// What a type says it is has to be writable. Whether it can be read too is asked where it's read.
	field_reason :: proc(type: ^Type) -> string {
		seen := make(map[^Named_Info]bool, context.temp_allocator)
		return marshal_reason(type, &seen, {.Write})
	}
	check_fields :: proc(failed: ^bool, owner: string, decls: []Field_Decl, fields: []Field) {
		for f, i in fields {
			if i >= len(decls) do break
			if prune(f.type).kind == .Poison do failed^ = true
			reason := field_reason(f.type)
			if reason != "" do complain(failed, decls[i].pos, decls[i].end, fmt.tprintf("`%s` conforms to `Marshal`, but its field `%s` can't be encoded: %s", owner, f.name, reason))
		}
	}

	wire := marshal_wire_type(info)
	switch {
	case info.is_mutable:
		complain(&failed, info.pos, info.end, fmt.tprintf("`%s` is a `mutable type`, so it can't be `Marshal` yet", info.name), "Use a type that can't change. Decoding makes values to be shared.")
	case wire != nil:
		check_custom_marshal(&failed, info, wire)
	case info.is_opaque:
		complain(&failed, info.pos, info.end, fmt.tprintf("`%s` is opaque, so encoding it field by field would bypass what makes one", info.name), "Declare how it's encoded, as `: Marshal<string>`, and write `marshal` and `unmarshal`.")
	case info.kind == .Record:
		check_fields(&failed, info.name, d.fields, info.fields)
	case info.kind == .Union:
		for v, i in info.variants {
			decl := d.variants[i]
			if len(decl.payload) > 1 {
				complain(&failed, decl.pos, decl.end, fmt.tprintf("`%s` holds more than one value without naming them, so it has no encoded form", v.name), "Give them names: `Pair { a: int, b: int }`.")
			}
			for f, j in v.fields {
				if f.name == "type" do complain(&failed, decl.fields[j].pos, decl.fields[j].end, fmt.tprintf("`%s` has a field called `type`, which the encoding uses to name the variant", v.name))
			}
			check_fields(&failed, info.name, decl.fields, v.fields)
			for p in v.payload {
				if prune(p).kind == .Poison do failed = true
				reason := field_reason(p)
				if reason != "" do complain(&failed, decl.pos, decl.end, fmt.tprintf("`%s` conforms to `Marshal`, but `%s` can't be encoded: %s", info.name, v.name, reason))
			}
		}
	case info.kind == .Distinct && info.base != nil:
		reason := field_reason(info.base)
		if reason != "" do complain(&failed, info.pos, info.end, fmt.tprintf("`%s` conforms to `Marshal`, but what it's made of can't be encoded: %s", info.name, reason))
	}
	if !failed do return
	// Its generated methods would only report the same thing again, from code nobody wrote.
	for name in ([]string{"$marshal", "$unmarshal", "$writeJson", "$readJson", "$writeJsonSpelled", "$readJsonSpelled"}) {
		if f, ok := info.methods[name]; ok && f.decl.is_generated do f.decl.body = nil
	}
}

// Whether a type's declared wire form is a view of itself, as with `type OrderLine: Marshal<OrderLineOut>` and `OrderLineOut = view OrderLine { ... }`.
// That needs no `marshal` or `unmarshal`, as it's made with `from` and read back by the view.
is_own_view :: proc(info: ^Named_Info, wire: ^Type) -> bool {
	w := prune(wire)
	if w.kind != .Named || w.info.type_decl == nil || info.type_decl == nil do return false
	derived := w.info.type_decl.derived
	return derived != nil && !derived.changes && derived.target == info.type_decl
}

@(private = "file")
check_custom_marshal :: proc(failed: ^bool, info: ^Named_Info, wire: ^Type) {
	complain :: proc(failed: ^bool, info: ^Named_Info, message: string, help := "") {
		failed^ = true
		error(info.pos, info.end, message, help)
	}
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	if reason := marshal_reason(wire, &seen, {.Write}); reason != "" {
		complain(failed, info, fmt.tprintf("`%s` declares how it's encoded, but that type can't be encoded: %s", info.name, reason))
	}
	if is_own_view(info, wire) {
		// Read as itself, it isn't made into what it's of, so it can't be how that's read.
		if view := prune(wire).info.type_decl; view_reads_as_itself(view) {
			complain(failed, info, fmt.tprintf("`%s` is encoded as `%s`, which ends with `..`, so it's read as itself and can't make a `%s`", info.name, view.name, info.name), fmt.tprintf("Take the `..` out of `%s` and list every field of `%s`, or encode `%s` as itself, and decode `%s` where one is sent, making `%s` from it with `into`.", view.name, info.name, info.name, view.name, info.name))
		}
		return
	}
	name := type_name(wire)
	out, has_out := info.methods["marshal"]
	switch {
	case !has_out || !out.has_self || len(out.params) != 0:
		complain(failed, info, fmt.tprintf("`%s` conforms to `Marshal<%s>`, so it needs `fn %s.marshal(self): %s`", info.name, name, info.name, name))
	case !assignable(fn_return(out, info.pos, info.end), wire):
		complain(failed, info, fmt.tprintf("`%s.marshal` has to return `%s`, as `Marshal<%s>` says", info.name, name, name))
	}
	if !has_out do return // one thing to fix at a time, as it's probably missing both
	back, has_back := info.methods["unmarshal"]
	if !has_back || back.has_self || len(back.params) != 1 {
		complain(failed, info, fmt.tprintf("`%s` conforms to `Marshal<%s>`, so it needs `fn %s.unmarshal(raw: %s): Result<%s, E>`", info.name, name, info.name, name, info.name))
		return
	}
	if !types_equal(back.params[0].type, wire) {
		complain(failed, info, fmt.tprintf("`%s.unmarshal` has to take `%s`, as `Marshal<%s>` says", info.name, name, name))
	}
	ret := prune(fn_return(back, info.pos, info.end))
	if ret.kind != .Poison && (ret.kind != .Named || ret.info != result_info || prune(ret.args[0]).kind != .Named || prune(ret.args[0]).info != info) {
		complain(failed, info, fmt.tprintf("`%s.unmarshal` has to return a `Result` of `%s`, so that a value can be refused, and it returns `%s`", info.name, info.name, type_name(ret)))
	}
	if failed^ do return
	// Each form it's written as has to come to one that's written by its fields or is built in. One that comes back to itself never does,
	// and writing it would call `marshal` for ever.
	chain := make([dynamic]string, context.temp_allocator)
	at := prune(wire)
	for _ in 0 ..< 64 {
		if at.kind != .Named do return
		append(&chain, fmt.tprintf("`%s`", type_name(at)))
		if at.info == info {
			said := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&said, "`%s` is encoded as %s", info.name, chain[0])
			for step in chain[1:] do fmt.sbprintf(&said, ", which is encoded as %s", step)
			complain(failed, info, fmt.tprintf("%s, so it never reaches a form that can be encoded", strings.to_string(said)), "Encode it as a type that doesn't lead back to it, as `Marshal<string>`, or write `Marshal` alone to encode its fields.")
			return
		}
		next := marshal_wire_type(at.info)
		if next == nil || is_own_view(at.info, next) do return
		at = prune(next)
	}
}

