package sloppy

// The syntax tree. Types and expressions carry where they came from, for error messages.

Type_Expr :: struct {
	pos:  Pos,
	end:  int,
	v:    Type_Expr_Variant,
	text: string, // how it's written, for a type the compiler made, which has no text in the file. See derived_lower.odin
	made: bool, // read from text the compiler wrote, as a `changes` type's fields are: see `program_writes`
}

Type_Expr_Variant :: union {
	Type_Name,
	Type_Optional,
	Type_Union,
	Type_Fn,
}

Type_Name :: struct {
	parts: []string, // `Order.Draft` has two
	args:  []^Type_Expr,
}

Type_Optional :: struct {
	inner: ^Type_Expr,
	c_out: bool, // what an `out` in an `extern` block comes back as: `T?` for what C may leave NULL, and `T` itself for a struct
}

Type_Union :: struct {
	members: []^Type_Expr,
}

Type_Fn :: struct {
	params:  []^Type_Expr,
	ret:     ^Type_Expr, // nil for void
	mutable: bool,
}

Field_Decl :: struct {
	name:    string,
	pos:     Pos,
	end:     int,
	type:    ^Type_Expr,
	is_var:  bool,
	is_pub:  bool, // for an `opaque` type's fields: the rest stay in its package
	default: ^Expr, // `port: int = 8080`
	default_text: string, // how the default is written, for one the compiler made, like `Type_Expr.text`
	wire:    string, // what it's called on the wire, for a view's `"user-id" = userId`, whose key can't be a name. It's never respelled by a format.
}

// `type OrderLineOut = view OrderLine { product: ProductCard, quantity, total = amount }` and `type UpdateUser = changes User { name, address { city } }`:
// a type declared from another by listing which of its fields it has. It becomes a record once derived_lower.odin works out its fields.
Derived_Decl :: struct {
	changes: bool, // `changes`, and otherwise `view`
	word:    Pos, // where that word is
	of:      ^Type_Expr, // the type it's made from
	items:   []Derived_Item,
	// A change nested in another, as `address { city }`, is of that field's type in what its parent is of.
	parent:       ^Type_Decl,
	parent_field: string,
	hidden:       []string, // a change's: the fields of its source type that it doesn't list, which a client can't change by sending them
	// A change's: it can't make what it's of from nothing, whatever a client sends, as a required field with no default is one it doesn't list,
	// or a record that's always there is one its own change can't make.
	cannot_make:  bool,
	called:       []Derived_Item, // a view's: the methods it lists, which are written out, and ignored when a view is read back
	// The source type, once found: its declaration, and for another package's type, what checking found.
	target:       ^Type_Decl,
	target_info:  ^Named_Info,
	rest:         bool, // a view's list ends with `..`: it's part of what it's of, and is read as a record of its own, with what it's of made from it elsewhere
	rest_pos:     Pos,
}

Derived_Item :: struct {
	name:      string,
	pos:       Pos,
	end:       int,
	from:      string, // `amount` in `total = amount`, and otherwise the name itself
	from_pos:  Pos,
	type:      ^Type_Expr, // `ProductCard` in `product: ProductCard`: the view or the change it goes through
	nested:    []Derived_Item, // `address { city, street }`
	is_nested: bool,
	key:       string, // `user-id` in a view's `"user-id" = userId`: what the field is on the wire, where it's `userId` to the program, as `name` then says too
}

Variant_Decl :: struct {
	name:      string,
	pos:       Pos,
	end:       int,
	fields:    []Field_Decl, // `Draft { id: OrderId }`
	payload:   []^Type_Expr, // `Db(DbError)`
	values:    []^Expr, // `NotFound(404, "Not Found")`, in a type that says what each variant has: see `Type_Decl.values`
}

Type_Param_Decl :: struct {
	name:    string,
	pos:     Pos,
	default: ^Type_Expr,
	bounds:  []^Type_Expr, // `T: Ord + Shown`: the interfaces it has to implement
}

Type_Decl_Kind :: enum {
	Record,
	Union,
	Alias, // `alias Owner = UserId`
	Distinct, // a type of one value, `type UserId(int)`
	Foreign, // an opaque C type, in an `extern` block
}

Type_Decl :: struct {
	name:       string,
	pos:        Pos,
	end:        int,
	is_pub:     bool,
	is_test:    bool, // `test type`: only `test` blocks and other `test` declarations can use it, and only a test build has it
	is_mutable: bool,
	is_opaque:  bool,
	params:     []Type_Param_Decl,
	conforms:   []^Type_Expr,
	kind:       Type_Decl_Kind,
	fields:     []Field_Decl,
	variants:   []Variant_Decl,
	// `type Status(code: int, title: string) = | NotFound(404, "Not Found") | ...`: what each variant of a union of names has, written out
	// with it, and read as `status.code`.
	values:     []Field_Decl,
	unmarked:   bool, // a union whose first variant has no `|`, as in `type Color = Red | Green`, which checking reports
	target:     ^Type_Expr, // what an alias names, or what a type of one value holds
	held_name:  string, // `years` in `type Age(years: int)`, the name what it holds is read by, or "" for `value`. See held_name
	held_pos:   Pos,
	held_end:   int,
	held_pub:   bool, // `opaque type Error(pub message: string)`: other packages read it, as an `opaque` record's `pub` field. See `held_hidden`
	rule:       ^Expr, // `where ...`
	rule_text:  string, // as written, for the failure message
	rule_code:  string, // `else Invalid("too_small", "...")`, for a client to match on
	rule_message: string, // and what it says, for a client to show. Plain text, so it can't show the value
	is_generated: bool, // for a query's rows: nobody wrote it, and nobody can write its name
	drops:      Token, // `type Conn drops conn_close` in an `extern` block: the C function that closes one, on its last release
	c_spelling: string, // `type Tj = "tjhandle"` in an `extern` block: what the type is called in C, when it isn't `Tj *`
	c_number:   string, // `type Off = int "off_t"` in an `extern` block: a whole number that's an `int` here, and what C calls it
	c_header:   string, // and the header that has it. An opaque type's too, for what it `drops` with
	c_checked:  bool, // an opaque type's block is `checked`, so what it `drops` with is compared with the header where the block doesn't declare it
	c_struct:   ^Extern_Struct, // `type Size = struct { width: f32, height: f32 }` in an `extern` block: a record here, and C's own struct there
	database:   string, // the engine, when this is the type of a database named by its `schema`
	derived:    ^Derived_Decl, // `view T { ... }` or `changes T { ... }`
}

// Whether `.name` reads what a type of one value holds: the name its declaration gave it (`years` in `type Age(years: int)`), or
// `value` if none. Everything asks through this, so nothing can read it another way.
is_held_name :: proc(d: ^Type_Decl, name: string) -> bool {
	return name == held_name(d)
}

// The name of what a type of one value holds: its declared name if it has one, else `value`.
held_name :: proc(d: ^Type_Decl) -> string {
	return d != nil && d.held_name != "" ? d.held_name : "value"
}

// `inline for piece in piecesOf(pattern)`: a loop over a value. Where what it goes over is made only of the function's `comptime` parameters,
// a build works it out for each call that writes them out, and the function made for that call has the loop's passes one after another.
// Anywhere else it's the loop it reads as. See `unroll_values` in comptime.odin and `value_loop_source` in derived_lower.odin.
Value_Loop :: struct {
	at:       int, // where the statement starts, which is what it's known by in a function parsed again
	from, to: int, // what it goes over, in the file
	eval:     string, // the function a build calls to work that out, or nothing if it can't be worked out then
}

// What a build worked out for one call's `comptime` arguments: the list each of the function's loops goes over, as Sloppy source.
Comptime_Values :: struct {
	key:   string, // what its loops go over, which with the function is what a function made for them is known by
	lists: map[int]string, // by `Value_Loop.at`
}

Param_Decl :: struct {
	name:    string,
	pos:     Pos,
	end:     int,
	type:    ^Type_Expr, // nil for `self`, or when an interface supplies it
	default: ^Expr,
	comptime: bool, // `comptime pattern: Pattern`: what's passed has to be written out, so it's known when the program is built
}

Fn_Decl :: struct {
	name:     string,
	owner:    string, // `Tally` in `fn Tally.add`; empty for a plain function
	pos:      Pos,
	end:      int,
	is_pub:   bool,
	is_fixture: bool, // `fixture`, which is a `test fn` that returns a `Result` and is reached by `use`
	fixture_run: bool, // and it's one for the whole run, so this is the generated function that asks its host for it. See split_run_fixture
	fixture_host: bool, // what holds the body of a fixture for the whole run, in a process of its own
	fixture_key: string, // `/abs/path/file.slop#name`: names a whole-run fixture across every program of a run
	fixture_provides: ^Type_Expr, // what a host's fixture provides, as it returns nothing itself
	is_test:  bool, // `test fn`, which only tests can call. A `test type`'s methods are test functions implicitly: see is_test_fn
	params:   []Type_Param_Decl,
	has_self: bool,
	args:     []Param_Decl,
	ret:      ^Type_Expr, // nil if it's inferred
	body:     ^Block, // nil in the prelude and `extern` blocks
	is_extern: bool,
	is_blocking: bool, // `blocking fn` in an `extern` block: C that can wait, which a program with tasks calls on the blocking pool
	is_component: bool,
	is_generated: bool, // the compiler wrote it, as a type's `of`: errors about what it mentions are reported at the type, not in it
	holds_one:    bool, // the rule of a type of one value, whose `self` is what it holds
	rule_of:      ^Type_Decl, // the type this is the rule of, as `$where_T`, or as `$why_T`, which gives what the rule gives
	format_of:    ^Type_Decl, // the type this writes or reads in a format, until its body is written: see `write_format_body`
	written_at:   ^Pos, // for what's generated from a query: where the query is, since its own positions are in text nobody can see
	returns_value: bool, // it says `return x`, so what it returns depends on what's in it
	previous_calls: []^Expr, // its `previous(...)` calls; a library's `with` makes `previous` the function this one replaced. See keep_last_of_each
	asks_kind: bool, // it has a `match type` or a `variantsOf`, so it asks what a type is, and a variant it's handed is its union there
	reads_types: bool, // a template: checked once as written, and again for each set of types it's called with. See comptime.odin
	has_query: bool, // SQL lowering can't yet be replayed for a specialization
	value_loops: []Value_Loop, // each `inline for` over a value and not a type's fields, in the order they're written
	not_asked:   bool, // what a build would call for a `Value_Loop`, which didn't check: whatever's wrong is said at the loop itself
	c_name:   string, // an `extern`'s name in C, if it has since been renamed here
	c_header: string, // an `extern`'s header, as its block names it
	c_sig:    ^Extern_Sig, // what an `extern` is in C, when its declaration says more than its own parameters and result do
	shown_as: string, // what a message calls it, when its name is one nobody wrote, as a step's is
	drops_only: bool, // `type T drops free`, where no block declares `free`: C's own function of that name, which is all that's known of it. Nothing can call it
	// `fn describe(self): string { ... }` in an interface is two of these. The interface's method is the one in `Interface_Decl.methods`, with no
	// body, as a method with no default is, and `default` is its body: a function of the file's `fns`, so whatever walks bodies comes to it, whose
	// `owner` is the interface's name and whose `default_of` is the interface. A type that says the interface and doesn't write the method takes it.
	default:    ^Fn_Decl,
	default_of: ^Interface_Decl,
	self_pos:   Pos, // where `self` is written, which is where a default's `self` is declared, as its method's name is where the method is
}

// A struct of C's that's a record here, copied a field at a time each way. `Type_Decl.fields` has the fields as the program sees them,
// and this has what each is in C, in the same order.
Extern_Struct :: struct {
	c_name:  string, // what C calls it: its own name, or what the declaration says, as `struct timespec`
	fields:  []Extern_Field,
	checked: bool, // its block is `checked`, so the C compiler compares each field with the header
	header:  string,
	rest:    bool, // `{ x: f32, .. }`: C's own struct is kept whole in the record, beside the fields it names, so what it doesn't name comes back as C left it
	rest_pos: Pos,
	lengths: []Extern_Length, // `len: csize = lengthOf ptr`: fields of C's that the record doesn't have, each filled with how long a lent buffer is
}

Extern_Field :: struct {
	c_type: string, // `long` for a `clong`, or nothing for a type that's the same in both
	count:  int, // `m: f32[16]`: how many it's an array of, which is a list here. 0 for a field that isn't one
	count_pos: Pos,
	count_end: int,
	pointer: bool, // `ptr: pointer MutBytes`: a buffer of the program's, lent for the call. C's field is the address of its bytes
}

// A field of a C struct that's the length of a buffer lent in another of its fields. It's C's alone: the program doesn't set or read it.
Extern_Length :: struct {
	name:      string,
	pos:       Pos,
	end:       int,
	type:      ^Type_Expr, // as written, which has to be a number
	c_type:    string,
	length_of: Token,
	// Filled in by the checker.
	source:    int, // which of the record's fields it's the length of, or -1
	resolved:  ^Type,
}

// How a parameter of a C function is passed, when it isn't simply passed.
Extern_Param_Kind :: enum {
	Plain,
	Out, // `width: out cint`: room on the stack that C fills, which comes back in the result
	Inout, // `size: inout culong`: passed, and what C left there comes back
	Length, // `size: csize = lengthOf data`: the length of another parameter, which the caller doesn't pass
}

Extern_Param :: struct {
	name:      string,
	pos:       Pos,
	end:       int,
	kind:      Extern_Param_Kind,
	type:      ^Type_Expr, // as the program sees it, so `int` for a `cint`
	c_type:    string, // `unsigned long` for a `culong`, or nothing for a type that's the same in both
	pointer:   bool, // `pointer Bytes` or `pointer MutBytes`: the address of the bytes alone
	length_of: Token, // `= lengthOf data`: the parameter it's the length of. An `inout` can start as one too
	arg:       int, // which of the function's own parameters it is, or -1 for one the caller doesn't pass
	frees:     Token, // `message: out string frees sqlite3_free`: the C function that frees the string C left there, once it's copied
	frees_ok:  bool, // the checker found a string there to free, and then what frees it
	frees_fn:  ^Fn_Info,
	// Filled in by the checker.
	resolved:  ^Type,
	source:    int, // which of these `length_of` names
	whole:     bool, // C takes the string or `Bytes` as the program has it, an `SlString *`. The header says so: see lab_ir_c_takes_whole
}

// A C function as its header has it: every parameter C takes, where `Fn_Decl.args` has only what a caller passes, and what comes back
// from C itself, where `Fn_Decl.ret` is a tuple of that and each `out`. A declaration that uses none of this has none.
Extern_Sig :: struct {
	params:   []Extern_Param,
	ret:      ^Type_Expr, // nil for nothing
	ret_c_type: string,
	ret_resolved: ^Type,
	frees:    Token, // `: string frees sqlite3_free`: the C function that frees what came back, once it's copied
	frees_ok: bool,
	frees_fn: ^Fn_Info,
	checked:  bool, // its block is `checked`, so the C compiler compares it with the header
	is_const: bool, // `const NAME: T`: read, not called
	whole:    bool, // what comes back is a string or `Bytes` as the program has it, which is the program's from then on: see lab_ir_c_takes_whole
	header:   string,
	runtime:  bool, // the prelude's, of the runtime, which takes and gives strings as the program has them
}

Interface_Decl :: struct {
	name:       string,
	pos:        Pos,
	end:        int,
	is_pub:     bool,
	is_mutable: bool,
	params:     []Type_Param_Decl,
	asks:       []^Type_Expr, // `interface HttpError: Marshal`: what every type that says it has to say too, which can only be `Marshal`
	listed:     []^Type_Expr, // `interface Shown for int, string`: types this package says are one, which can't say so themselves
	methods:    []^Fn_Decl,
}

Test_Decl :: struct {
	name:         string,
	pos:          Pos,
	body:         ^Block,
	timeout_ms:   i64, // from `(timeout: "30s")`, or 0 if none
	timeout_text: string,
	timeout_value: ^Expr, // `Duration.seconds(30)`, where it's written as one
	is_sim:       bool, // `sim test "name" { }`: run once per seed, on a clock only its own waits move, with its tasks in an order the seed picks
	from_feature: bool, // a scenario of a `.feature` file, each of whose statements is a line of it: see gherkin.odin
	tags:         []string, // a scenario's tags, without `@`, which `--tag` chooses by
	skipped:      string, // why a scenario tagged `@skip` isn't run: it's said as a skip, and it's still checked
	made:         [dynamic]Box_Use, // what its body makes an interface's value: see `note_made_value`
}

// `step "a customer with {n} orders" (n: int) { ... }`, after `import std/gherkin`: a test function that lines of a `.feature` file call.
// Its function is in the file's `fns` too, under a name nobody can write. See gherkin.odin.
Step_Decl :: struct {
	sentence: string, // between the quotes
	pos:      Pos, // the opening quote
	end:      int,
	fn:       ^Fn_Decl,
}

Const_Decl :: struct {
	owner: string,
	name:  string,
	pos:   Pos,
	end:   int,
	is_pub: bool,
	is_test: bool,
	type:  ^Type_Expr,
	value: ^Expr,
	extern_const: ^Fn_Decl, // `const NAME: T` in an `extern` block: C's `NAME`, read where it's used and not kept
	made:  [dynamic]Box_Use, // what its value, worked out at start, makes an interface's value: see `note_made_value`
	literal_facts: string, // the file a package was made from, if its first argument names one
}

Import_Name :: struct {
	name: string,
	pos:  Pos,
	end:  int,
}

Import_Decl :: struct {
	path:  string,
	pos:   Pos,
	end:   int,
	path_end: int, // where the path ends
	stop:  int, // where the whole import ends, after any `as`, `.*` or `{ ... }`
	alias: string, // `as other`, for when two packages end in the same word
	star:  bool, // `.*`
	names: []Import_Name, // `{ A, B }`
}

File_AST :: struct {
	returns_value: bool, // while parsing: the function so far has said `return x`, outside any closure
	previous_calls: [dynamic]^Expr, // while parsing: what the function so far has called as `previous(...)`
	reads_types: bool, // while parsing: the function so far has an `inline for` or a `match type`
	asks_kind: bool, // while parsing: the function so far has a `match type` or a `variantsOf`
	value_loops: [dynamic]Value_Loop, // while parsing: the function's `inline for`s over a value
	imports:    [dynamic]Import_Decl,
	types:      [dynamic]^Type_Decl,
	interfaces: [dynamic]^Interface_Decl,
	fns:        [dynamic]^Fn_Decl,
	tests:      [dynamic]^Test_Decl,
	steps:      [dynamic]^Step_Decl,
	consts:     [dynamic]^Const_Decl,
	includes:   [dynamic]string, // C headers, from `extern` blocks
	links:      [dynamic]Link_Decl, // from `link`
	sql:        Sql_Decls,
}

// `link "x.c"`, or `link "x.c" defines ["A", "B=2"]`: a C file, a library or `pkg:name`. Only a C file or a header can have defines, each a name
// with an optional value, passed as `-D` passes them. A header with defines is compiled as C.
Link_Decl :: struct {
	path:    string,
	defines: []string,
	pos:     Pos,
	end:     int,
}

// A `${...}` in a query, once it has become `$n`.
Sql_Placeholder :: struct {
	sql_offset: int, // in `text`
	length:     int,
	number:     int,
	source:     int, // where it was written, for errors
	source_end: int,
}

// `values ${items}` or `in (${skus})`: a list of rows. Each column is its own parameter, made a function of the row when the query is
// generated, so it can be sent however the engine takes many rows. `text` has it as two rows of VALUES, which types the same.
Sql_Batch :: struct {
	first:      int, // the first of its parameters
	width:      int,
	columns:    []string, // the columns named before `values`, as `(sku, qty)`, which each row fills; empty for `in (${list})`
	rows:       ^Expr, // the list, or what `.map(...)` straight in the query maps
	map_at:     int, // where that `map` is, which has no call of its own, or 0
	same:       []bool, // which columns of that `map`'s tuple are the same for every row: written without its parameter, as a name, a literal or a field of one
	values_at:  int, // where the `values` before it starts in `text`, or -1
	sql_offset: int, // and where it starts
	length:     int,
}

// `db.sql { ... }` parses as a call to a function generated for that query: its first argument is `db`, and the
// rest are the `${...}` in it. See sql_lower.odin.
Sql_Query :: struct {
	id:           int,
	pos:          Pos,
	end:          int,
	text:         string, // with `${...}` turned into `$n`
	body_offset:  int, // where the text starts in the file
	placeholders: []Sql_Placeholder,
	target:       string, // `User` in `db.sql<User> { ... }`
	param_count:  int,
	batch:        ^Sql_Batch,
	broken:       bool, // its errors were reported while reading it, and the rest isn't worth checking
	call:         ^Expr, // the call this became
	stream:       bool, // `db.sql { ... }.stream()`: rows as they come; how many at a time is an argument after the query's own
	timeout:      bool, // `.timeout(d)`: its milliseconds are the call's last argument
	words:        [dynamic][2]int, // offset and length of `stream`, `fetch`, `timeout` and similar words, which name nothing
	set_expanded: bool, // `set ${patch}` has been expanded into an assignment per field of the change, or found not to be a change
	set_slots:    [dynamic]int, // the parameters that expansion made; a change can leave out their assignments whatever their right side is
	deferred:     int, // the parameter of a `set ${...}` whose change isn't written where it's declared, which checking settles; 0 if none
	set_guards:   [dynamic]Sql_Set_Guard, // what expansion wrote into a record that only a row which has it can take
	notes:        [dynamic]string, // what the code it runs does that its type can't say, as a trigger the compiler can't read: shown in hover
}

// A record `set ${patch}` writes into that it mustn't make where it's missing, as one the change can't make: refused unless the statement's
// own `where` says `column` isn't NULL, which is only known once the statement is analyzed. What's said then is `why` and `help`, at `at`.
Sql_Set_Guard :: struct {
	column:    string,
	at:        Sql_Placeholder,
	why, help: string,
}

Sql_Schema :: struct {
	pos:         Pos,
	end:         int,
	text:        string, // inline DDL, or...
	path:        string, // ...a file or a directory of migrations
	engine:      string, // `sqlite` in `schema sqlite "db"`, and otherwise PostgreSQL
	body_offset: int,
	name:        string, // `Orders` in `schema Orders "db/orders"`, a type of its own, or nothing for `Db`
	name_pos:    Pos,
	is_pub:      bool,
}

// `column users.id: UserId`
Sql_Binding :: struct {
	pos:    Pos,
	end:    int,
	column: string, // `users.id` or `billing.users.id`, or `orders.total` for a pair, which is no column
	type:   string, // `UserId`, or `money.Currency`
	database: string, // `Orders` in `column users.id in Orders: UserId`, or every database here that has the table
	type_pos: Pos,
	type_end: int,
	parts:  []Sql_Binding_Part, // `{ amount: price, currency: price_ccy }`, for a pair whose columns aren't named after its parts
	list:   ^Type_Expr, // `List<string>` on an array column, which says none of its elements is NULL
}

Sql_Binding_Part :: struct {
	name:   string, // the type's part
	column: string,
	pos:    Pos,
	end:    int,
}

Sql_Decls :: struct {
	queries:  [dynamic]^Sql_Query,
	schemas:  [dynamic]Sql_Schema,
	bindings: [dynamic]Sql_Binding,
	names:    [dynamic]^Sql_Name,
}

// `Db.sql { unique users (email) }`: what a violation of that constraint says in its `constraint`, on the engine of the database whose type is
// before `.sql`. It's a `string` constant, a `String_Lit` whose `name` is this. Lowering checks it against the schema as it is after every
// migration and gives the literal that text (see `resolve_names` in sql_names.odin); checking makes sure `receiver` is that database's type
// (see `check_constraint_name`). Nothing is left of it when the program runs but the string.
Sql_Name :: struct {
	pos:      Pos,
	end:      int,
	receiver: ^Expr, // `Db`, `Orders` or `shop.Orders`: resolved as a type when the program is checked, not matched as text
	kind:     Sql_Name_Kind,
	schema:   string, // as written, quotes and all, or ""
	table:    string,
	table_at: int, // offsets in the file, for errors
	columns:  []string, // `(email)`, as written
	named:    string, // or a constraint's or an index's name, as written
	named_at: int,
	value:    ^Expr, // the string it becomes
	// What lowering found: the database its receiver names, as the package it's in (nil for this one's) and its type's name there.
	from:     ^Package,
	database: string,
	resolved: bool, // tried, and an error said if it failed
	failed:   bool,
	// For the editor and `db.migrate()`.
	engine:   string,
	text:     string,
	shown:    string, // the constraint as the program can write it, as `unique users (email)`
	table_found: string, // PostgreSQL: the table as `db.migrate()` looks for it
	table_raw:   string, // and as the catalog has it, for `sloppy sql verify`, with its schema, or "" for the one the table's found in
	schema_raw:  string,
	columns_found: []string, // and its columns, as PostgreSQL has them, in byte order
	columns_compared: bool, // whether those are all of them, which they aren't for a key on an expression or a check on a whole row
	made_path:   string, // the migration that made it, or "" for one in a `schema`
	made_file:   ^Source_File, // and that `schema`'s file, when it's another package's
	made_offset: int, // -1 if it isn't known
	file:        ^Source_File, // where it's written
	// Keys a row that breaks this one can break too, which are or may be checked first, so that a violation says them: for the lint.
	overlaps:    []Sql_Overlap,
}

Sql_Overlap :: struct {
	text:    string, // what its violation says
	form:    string, // as a program names it, or "" if it can't
	certain: bool, // it's checked first for certain, not only maybe
}

Sql_Name_Kind :: enum {
	Primary_Key,
	Unique,
	Foreign_Key,
	Check,
}

Block :: struct {
	pos:   Pos,
	end:   int,
	close: Pos, // the closing `}`, where "this never returns" errors point
	stmts: []^Stmt,
	unclosed: bool, // it never got its `}` (already reported), so what's missing at its end can't be told
}

Stmt :: struct {
	pos: Pos,
	end: int,
	v:   Stmt_Variant,
}

Stmt_Variant :: union {
	Let_Stmt,
	Assign_Stmt,
	Expr_Stmt,
	Return_Stmt,
	Jump_Stmt,
	While_Stmt,
	For_Stmt,
	Defer_Stmt,
	Assert_Stmt,
	Scope_Stmt,
}

Let_Extra :: struct {
	err_name: string, // `else e { ... }`
	err_pos:  Pos,
	pattern:  ^Pattern, // `let (a, b) = ...`, which replaces `name`
}

Let_Stmt :: struct {
	name:      string,
	type:      ^Type_Expr,
	value:     ^Expr,
	otherwise: ^Block, // `else { ... }`
	extra:     ^Let_Extra,
	name_pos:  Pos,
	name_end:  int,
	is_var:    bool,
}

let_err_name :: proc(v: Let_Stmt) -> string { return v.extra != nil ? v.extra.err_name : "" }
let_err_pos :: proc(v: Let_Stmt) -> Pos { return v.extra != nil ? v.extra.err_pos : Pos{} }
let_pattern :: proc(v: Let_Stmt) -> ^Pattern { return v.extra != nil ? v.extra.pattern : nil }
let_extra_mut :: proc(v: ^Let_Stmt) -> ^Let_Extra {
	if v.extra == nil do v.extra = new(Let_Extra)
	return v.extra
}

Assign_Op :: enum {
	Set,
	Add,
	Sub,
	Mul,
	Div,
	Rem,
	Bit_And,
	Bit_Or,
	Bit_Xor,
	Shl,
	Shr,
}

Assign_Stmt :: struct {
	target: ^Expr,
	op:     Assign_Op,
	value:  ^Expr,
}

Expr_Stmt :: struct {
	expr: ^Expr,
}

Return_Stmt :: struct {
	value:   ^Expr,
	is_skip: bool, // `skip "why"` in a test: ends it like `return`, with this as the reason
	is_provide: bool, // `provide x` in a fixture: `return Ok(x)` that first waits for its lifetime to end
}

// `break` or `continue`, of the innermost loop.
Jump_Stmt :: struct {
	is_continue: bool,
}

While_Stmt :: struct {
	let_name:  string, // `while let x = e`
	let_pos:   Pos,
	cond:      ^Expr,
	body:      ^Block,
	has_break: bool, // set by the checker, for whether `while true` can fall through
	first_break: ^Stmt, // and the first `break` that leaves it, which is where an error about falling through points
	pattern:   ^Pattern, // `while let .Item(x) = e`, in place of `let_name`
}

For_Extra :: struct {
	index_name: string, // `for i, x in xs`
	index_pos:  Pos,
	is_inline:  bool, // `inline for f in fieldsOf<T>()`: a copy of the body for each field. See comptime.odin
	table:      ^Case_Table, // a test's `cases { ... }`: this loop over its rows, with the rest of the test as the body
}

For_Stmt :: struct {
	name:     string,
	name_pos: Pos,
	iterable: ^Expr,
	body:     ^Block,
	extra:    ^For_Extra,
}

for_index_name :: proc(v: For_Stmt) -> string { return v.extra != nil ? v.extra.index_name : "" }
for_index_pos :: proc(v: For_Stmt) -> Pos { return v.extra != nil ? v.extra.index_pos : Pos{} }
for_is_inline :: proc(v: For_Stmt) -> bool { return v.extra != nil && v.extra.is_inline }
for_table :: proc(v: For_Stmt) -> ^Case_Table { return v.extra != nil ? v.extra.table : nil }
for_extra_mut :: proc(v: ^For_Stmt) -> ^For_Extra {
	if v.extra == nil do v.extra = new(For_Extra)
	return v.extra
}

// What a `cases` table has that its loop doesn't: a name for each column, with a type if written, and its cells by row, so a column can be
// checked top to bottom. With one column the loop's list holds the cells; with more, a tuple for each row.
Case_Table :: struct {
	columns: []Case_Column,
	rows:    [][]^Expr,
}

Case_Column :: struct {
	name: string,
	pos:  Pos,
	end:  int,
	type: ^Type_Expr, // `want: int?`, or nil to take it from its cells
}

Defer_Stmt :: struct {
	expr: ^Expr,
}

Assert_Stmt :: struct {
	cond: ^Expr,
	from: int, // where its text starts, which the condition doesn't know if it's in parentheses
}

// `scope s { ... }`: the block's tasks can't outlive it.
Scope_Stmt :: struct {
	name:     string,
	name_pos: Pos,
	body:     ^Block,
}

Expr :: struct {
	pos:  Pos,
	end:  int,
	v:     Expr_Variant,
	type:  ^Type, // filled in by the checker
	res:   Resolved, // what the checker worked out, for the code generator
	rule_proved: bool, // written out and known to satisfy its type's `where`, so nothing's left to check at run time
	moves: bool, // the last use of a local, so ownership can move instead of being copied
	made:  bool, // read from text the compiler wrote, as a `changes` type's methods are: see `program_writes`
}

Res_Local :: struct {
	binding: ^Binding,
}

Res_Const :: struct {
	binding: ^Binding,
}

Res_Fn_Data :: struct {
	f:        ^Fn_Info,
	from, to: []^Type,
	asks:     u64, // as `Res_Call.asks`
}

// A variant with nothing in it, used as a value.
Res_Unit_Data :: struct {
	info:  ^Named_Info,
	index: int,
	args:  []^Type,
}

Res_Call_Extra :: struct {
	from, to: []^Type,
}

// One shared, never written extra for calls with no type arguments, so every call has one to read through.
@(rodata)
res_call_no_extra: Res_Call_Extra

Res_Call_Data :: struct {
	f:        ^Fn_Info,
	slots:    []^Expr, // by parameter; nil where a default applies
	receiver: ^Expr, // for a method called on a value
	asks:     u64, // by position in `to`: a variant handed there is its union there, as the function asks what a type is (see `widen_variant`)
	using extra: ^Res_Call_Extra,
}

res_call_with :: proc(f: ^Fn_Info, from, to: []^Type, slots: []^Expr, receiver: ^Expr, asks: u64) -> Res_Call {
	extra: ^Res_Call_Extra = &res_call_no_extra
	if len(from) > 0 || len(to) > 0 {
		x := new(Res_Call_Extra)
		x.from, x.to = from, to
		extra = x
	}
	return new_res(Res_Call_Data{f, slots, receiver, asks, extra})
}

res_call_clone :: proc(v: Res_Call) -> Res_Call {
	x := new(Res_Call_Data)
	x^ = v^
	return x
}

Res_Variant_Call_Data :: struct {
	info:  ^Named_Info,
	index: int,
	args:  []^Type,
	slots: []^Expr,
}

Res_Conversion_Data :: struct {
	info: ^Named_Info,
	args: []^Type,
}

Res_Value_Call_Data :: struct {
	slots: []^Expr,
}

Res_Record_Data :: struct {
	info:    ^Named_Info,
	variant: int, // -1 for a plain record
	args:    []^Type,
}

Res_Lambda_Data :: struct {
	captures:    []^Binding,
	params:      []^Binding,
	captured_at: []Captured_At, // by capture, where the closure first uses it, which is where an error about capturing it goes
}

Captured_At :: struct {
	pos: Pos,
	end: int,
}

// What the checker worked out for an expression, stored compactly in every Expr.
// Local and const stays inline; the larger variants live behind pointers so Expr is small.
Res_Fn :: ^Res_Fn_Data
Res_Unit :: ^Res_Unit_Data
Res_Call :: ^Res_Call_Data
Res_Variant_Call :: ^Res_Variant_Call_Data
Res_Conversion :: ^Res_Conversion_Data
Res_Value_Call :: ^Res_Value_Call_Data
Res_Lambda :: ^Res_Lambda_Data
Res_Record :: ^Res_Record_Data

new_res :: proc(value: $T) -> ^T {
	p := new(T)
	p^ = value
	return p
}

Resolved :: union {
	Res_Local,
	Res_Const,
	Res_Fn,
	Res_Unit,
	Res_Call,
	Res_Variant_Call,
	Res_Conversion,
	Res_Value_Call,
	Res_Record,
	Res_Lambda,
}

Expr_Variant :: union {
	Int_Lit,
	Char_Lit,
	Float_Lit,
	String_Lit,
	Bool_Lit,
	List_Lit,
	Ident,
	Field_Expr,
	Dot_Name,
	Call,
	Record_Lit,
	With_Expr,
	Into_Expr,
	Lambda,
	Binary,
	Unary,
	Try_Expr,
	If_Expr,
	Match_Expr,
	Match_Type,
	Is_Expr,
	Block_Expr,
	Range_Expr,
	Index_Expr,
	Path_Expr,
}

// `@Order.lines[i].quantity`, or `@.lines[i].quantity` where what's expected says where it starts: a `FieldPath` written out, checked
// against the types it goes through. Checking makes it the `FieldPath` literal it means, marked `constant`, and keeps this in that literal's
// `path` for the editor.
// See paths.odin.
Path_Expr :: struct {
	root:  ^Type_Expr, // nil for `@.`, which takes its root from what's expected
	at:    Pos, // where the `@` is
	steps: []Path_Step,
}

Path_Step :: struct {
	name:  string, // a field's name, or "" for `[index]`
	pos:   Pos,
	end:   int,
	index: ^Expr, // what's in the brackets: a list's position or a map's key
	// What checking found, for the editor: the type the field is in, as the program declares it, which variant if it's a union's (or -1),
	// and the path so far, whose type is what this step leads to.
	owner:   ^Named_Info,
	variant: int,
	so_far:  ^Expr,
}

Int_Lit :: struct {
	text: string,
}

Float_Lit :: struct {
	text:       string,
	reciprocal: bool, // `1 / x` of what a `Decimal` is divided by, which the checker wrote for `/` to multiply by
}

Char_Lit :: struct {
	value: rune,
}

// "a${x}b${y}c" has the segments a, b, c and the parts x, y: always one more segment than parts.
String_Lit :: struct {
	segments: []string, // with escapes decoded, and a multi-line string's indentation removed
	parts:    []^Expr,
	name:     ^Sql_Name, // what `Db.sql { unique users (email) }` was written as, for one that's that
	edits:    []Literal_Edit, // only where the decoded bytes differ from the file
}

Literal_Edit :: struct {
	piece, offset, length: int,
	source, source_end: int,
}

Bool_Lit :: struct {
	value: bool,
}

List_Lit :: struct {
	items: []^Expr,
}

Ident :: struct {
	name: string,
}

Field_Extra :: struct {
	optional: bool, // `?.`
	row:      ^Sql_Row_Column, // a column of a query's list of rows: a position or a field, which isn't known until the row's type is
}

Field_Expr :: struct {
	base:     ^Expr,
	name:     string,
	name_pos: Pos,
	name_end: int,
	extra:    ^Field_Extra,
}

field_optional :: proc(v: Field_Expr) -> bool { return v.extra != nil && v.extra.optional }
field_row :: proc(v: Field_Expr) -> ^Sql_Row_Column { return v.extra != nil ? v.extra.row : nil }
field_extra_mut :: proc(v: ^Field_Expr) -> ^Field_Extra {
	if v.extra == nil do v.extra = new(Field_Extra)
	return v.extra
}

// What's read from each row of `values ${rows}` for one column: a tuple's position, a record's field named like the column, or, with
// one column, the value itself. See `check_row_column`.
Sql_Row_Column :: struct {
	index:   int,
	columns: []string,
}

// `.Draft`, where the expected type says what it belongs to. An empty name is `.{ ... }`.
Dot_Name :: struct {
	name:  string,
	known: ^Type, // the union, when the checker wrote it and knows, so it checks again where nothing says
}

Call_Arg :: struct {
	name:  string,
	pos:   Pos,
	value: ^Expr,
	eq_end: int, // where the `=` of `f(b = 1)` (a mistake for `b: 1`) ends, or 0
	end:    int, // past any brackets around `value`, which `value`'s own end leaves out, or 0
}

// The largest variant sets the size of every Expr. Keep the flags in Call and Record_Lit together.
#assert(size_of(Expr) <= 184 || size_of(int) != 8)

// Rare parts of a call: written type-argument names and the HTML context of a `${...}`. Keeping them beside the call shrinks every expression.
Call_Extra :: struct {
	type_arg_names: []Type_Arg_Name, // beside `type_args`
	html_in:        string, // the attribute it's in, or, for `Unfinished`, what the markup was left inside
	trailing:       ^Expr, // `Stack(gap: 8) { ... }`: a closure for the last parameter that's a function
	made:           ^Expr, // `build.files("dir")`'s files, which are what it is: see embedded.odin
	values:         ^Comptime_Values, // what a build worked out from this call's `comptime` arguments
}

Call :: struct {
	callee:    ^Expr,
	type_args: []^Type_Expr,
	args:      []Call_Arg,
	literal_block: bool, // `html.fragment { ... }`, for a template parameter only
	unchecked: bool, // a generated `T(raw)`, whose `where` has already been checked
	asks:      bool, // `Age(n)` with `n` not known in a build: the rule is asked when it runs, and gives a `Result`
	fixture_use: bool, // `use(db)`, which has become a call of `db`
	html_place: Html_Place, // for a `${...}` in a page or a fragment, which becomes a call once its type is known
	extra:      ^Call_Extra,
}

call_type_arg_names :: proc(v: Call) -> []Type_Arg_Name {
	return v.extra != nil ? v.extra.type_arg_names : nil
}

call_html_in :: proc(v: Call) -> string {
	return v.extra != nil ? v.extra.html_in : ""
}

call_trailing :: proc(v: Call) -> ^Expr { return v.extra != nil ? v.extra.trailing : nil }
call_made :: proc(v: Call) -> ^Expr { return v.extra != nil ? v.extra.made : nil }
call_values :: proc(v: Call) -> ^Comptime_Values { return v.extra != nil ? v.extra.values : nil }
call_extra_mut :: proc(v: ^Call) -> ^Call_Extra {
	if v.extra == nil do v.extra = new(Call_Extra)
	return v.extra
}
call_set_trailing :: proc(v: ^Call, e: ^Expr) { call_extra_mut(v).trailing = e }
call_set_made :: proc(v: ^Call, e: ^Expr) { call_extra_mut(v).made = e }

// Where in its markup a `${...}` of a page or a fragment sits, which decides whether escaping it is enough.
Html_Place :: enum u8 {
	None,
	Text, // between tags, or in a quoted attribute that's only text
	Url, // the start of a link, where the scheme is still to come
	Url_Rest, // in a link that starts with other parts, so none of them alone says what the scheme is
	Script,
	Style,
	Css, // `style="..."`, where only a number is let in
	Handler, // `onclick="..."` and the like
	Srcdoc,
	Unquoted,
	Tag_Name,
	Attr_Name,
	Unfinished, // not a place: the whole markup, which ends in the middle of something
}

// `<Body = NewUser>`, or an empty name for one that goes by position.
Type_Arg_Name :: struct {
	name: string,
	pos:  Pos,
}

Record_Field :: struct {
	name:  string,
	pos:   Pos,
	end:   int,
	value: ^Expr,
	from_default: bool, // left out of the literal: `value` is the field's default, already checked at the type, and shared by every literal that leaves it out
	each:  ^Each, // `inline for f in fieldsOf<T>() { f: value }`, which is this field for every field of `T`, and the only thing in its literal
	copied: bool, // copied by `into` from its source's field, so nothing names it where it's written: `pos` is the `into`
}

// An `inline for` where values go, which gives one for each field. In a record's literal that's its fields, as
// `T { inline for f in fieldsOf<T>() { f: read(f.name) } }`. In parentheses after a `let` it's a value for each field, kept under the one name and
// read as `parts[i]` in a later `inline for`, which is a literal with no target and one field. See comptime.odin.
Each :: struct {
	pos:        Pos,
	end:        int,
	name:       string,
	name_pos:   Pos,
	index_name: string,
	index_pos:  Pos,
	iterable:   ^Expr,
	held:       bool, // `(inline for ...)`: a value for each field, to keep
	field_pos:  Pos, // `f` in `f: value`
}

Record_Lit_Extra :: struct {
	type_args: []^Type_Expr, // `Page<Job> { ... }`
	path:     ^Path_Expr, // the `@` path this `FieldPath` was written as, which the editor reads its steps from
	from:     ^Expr, // made from `x into T { ... }`: the `x`, as it's written, which the editor reads, as nothing else in the literal is where it's written
	rest_pos: Pos,
}

Record_Lit :: struct {
	target: ^Expr, // an Ident, a Field_Expr or a Dot_Name
	fields: []Record_Field,
	known:  ^Named_Info, // made by the checker, which, unlike a program, can write out an opaque or prelude type
	on_stack: bool, // passed to a `StringTemplate` parameter, so it can't outlive the call
	undotted: bool, // `{ a: 1 }`, which is refused, and read as `.{ a: 1 }` so that what's said about it can depend on whether its type is known
	asks:     bool, // `Span { from: a, to: b }` with what the rule reads not known in a build: the rule is asked when it runs, and gives a `Result`
	constant: bool, // made by the checker for a value that's a constant wherever it's written, as an `@` path is: when every part of it is known when the program is built, it's laid out once, as a top-level `let`'s is
	rest:     bool, // the braces end with `..`, which only `into`'s may: the fields nothing gives take their defaults
	extra:    ^Record_Lit_Extra,
}

record_type_args :: proc(v: Record_Lit) -> []^Type_Expr {
	return v.extra != nil ? v.extra.type_args : nil
}

record_path :: proc(v: Record_Lit) -> ^Path_Expr {
	return v.extra != nil ? v.extra.path : nil
}

record_from :: proc(v: Record_Lit) -> ^Expr {
	return v.extra != nil ? v.extra.from : nil
}
record_rest_pos :: proc(v: Record_Lit) -> Pos { return v.extra != nil ? v.extra.rest_pos : Pos{} }
record_lit_extra_mut :: proc(v: ^Record_Lit) -> ^Record_Lit_Extra {
	if v.extra == nil do v.extra = new(Record_Lit_Extra)
	return v.extra
}
record_set_rest_pos :: proc(v: ^Record_Lit, pos: Pos) { record_lit_extra_mut(v).rest_pos = pos }

record_lit_extra :: proc(type_args: []^Type_Expr = nil, path: ^Path_Expr = nil, from: ^Expr = nil) -> ^Record_Lit_Extra {
	if len(type_args) == 0 && path == nil && from == nil do return nil
	x := new(Record_Lit_Extra)
	x.type_args, x.path, x.from = type_args, path, from
	return x
}

call_extra :: proc(type_arg_names: []Type_Arg_Name = nil, html_in := "") -> ^Call_Extra {
	if len(type_arg_names) == 0 && html_in == "" do return nil
	x := new(Call_Extra)
	x.type_arg_names, x.html_in = type_arg_names, html_in
	return x
}

With_Expr :: struct {
	base:   ^Expr,
	fields: []Record_Field,
	asks:   bool, // it changes what the record's rule reads, so the rule is asked, and it gives a `Result`
}

// `dto into User { id: newId() }`: a literal of `User` with the braces' fields and each of `dto`'s, matched by name. The checker makes it that
// literal before checking it, so nothing after the checker sees this. `into` is a word only here, as `inline` is before `for`.
Into_Expr :: struct {
	base:    ^Expr,
	literal: ^Expr, // the `User { ... }` after `into`, a Record_Lit when it's written right
	word:    Pos, // where `into` is
}

Lambda_Param :: struct {
	name: string,
	pos:  Pos,
	type: ^Type_Expr,
}

Lambda_Extra :: struct {
	// A trailing block with no `=>`, as in `Stack(gap: 8) { ... }`. Nothing says it's a closure, so `return` and `try` can't go directly in
	// it. `bare_call` is the call it follows; the checker makes `instead` from it, with the block inside the brackets.
	bare_call: string,
	instead:   string,
	// Written by lowering for part of a long list literal: `body` is a literal whose items go at the end of the list its one parameter is,
	// which it returns. See `lab_list_part`.
	appends: bool,
}

Lambda :: struct {
	params: []Lambda_Param,
	ret:    ^Type_Expr, // `(x: int): int => x`, or nil to infer it
	body:   ^Expr,
	on_stack: bool, // inside a `StringTemplate`, so it can't outlive the call either
	bare:      bool,
	extra:     ^Lambda_Extra,
}

lambda_bare_call :: proc(v: Lambda) -> string { return v.extra != nil ? v.extra.bare_call : "" }
lambda_instead :: proc(v: Lambda) -> string { return v.extra != nil ? v.extra.instead : "" }
lambda_appends :: proc(v: Lambda) -> bool { return v.extra != nil && v.extra.appends }
lambda_extra_mut :: proc(v: ^Lambda) -> ^Lambda_Extra {
	if v.extra == nil do v.extra = new(Lambda_Extra)
	return v.extra
}
lambda_set_bare_call :: proc(v: ^Lambda, text: string) { lambda_extra_mut(v).bare_call = text }
lambda_set_instead :: proc(v: ^Lambda, text: string) { lambda_extra_mut(v).instead = text }

Binary_Op :: enum {
	Add,
	Sub,
	Mul,
	Div,
	Rem,
	Add_Wrap,
	Sub_Wrap,
	Mul_Wrap,
	Bit_And,
	Bit_Or,
	Bit_Xor,
	Shl,
	Shr,
	Eq,
	Ne,
	Lt,
	Gt,
	Le,
	Ge,
	And,
	Or,
	Coalesce,
}

Binary :: struct {
	op:    Binary_Op,
	left:  ^Expr,
	right: ^Expr,
}

Unary_Op :: enum {
	Neg,
	Not,
	Bit_Not,
}

Unary :: struct {
	op:    Unary_Op,
	value: ^Expr,
}

Try_Expr :: struct {
	value: ^Expr,
}

If_Extra :: struct {
	let_pos: Pos,
	clauses: []If_Clause, // `if let .A(x) = y, let z = x, z > 1`, in place of `let_name` and `cond`
}

If_Expr :: struct {
	let_name:  string, // `if let x = e`
	cond:      ^Expr,
	then:      ^Block,
	otherwise: ^Expr, // a Block_Expr or another If_Expr; nil if there's no else
	extra:     ^If_Extra,
}

if_let_pos :: proc(v: If_Expr) -> Pos { return v.extra != nil ? v.extra.let_pos : Pos{} }
if_clauses :: proc(v: If_Expr) -> []If_Clause { return v.extra != nil ? v.extra.clauses : nil }
if_extra_mut :: proc(v: ^If_Expr) -> ^If_Extra {
	if v.extra == nil do v.extra = new(If_Extra)
	return v.extra
}
if_set_let_pos :: proc(v: ^If_Expr, pos: Pos) { if_extra_mut(v).let_pos = pos }
if_set_clauses :: proc(v: ^If_Expr, clauses: []If_Clause) { if_extra_mut(v).clauses = clauses }

If_Clause :: struct {
	pattern: ^Pattern, // nil for a plain condition
	value:   ^Expr,
}

Match_Arm :: struct {
	pattern: ^Pattern,
	guard:   ^Expr,
	body:    ^Expr,
}

Match_Expr :: struct {
	subject: ^Expr,
	arms:    []Match_Arm,
}

// `match type T { int => ... }`. In an instance of its function, it becomes the one arm that takes `T`. See comptime.odin.
Match_Type :: struct {
	subject: ^Type_Expr,
	arms:    []Type_Arm,
}

Type_Arm_Kind :: enum {
	Type, // a type, a generic type's name without arguments, or an interface or a bound
	Has, // `has toWire`: a method of that name
	Record,
	Union,
	Tuple, // `tuple`: any tuple, of any length
	Interface, // `interface`: a value held as an interface, which is whichever of its types it holds
	Rest, // `_`
}

Type_Arm :: struct {
	kind:       Type_Arm_Kind,
	pos:        Pos, // what it tests, as written, before its `=>`
	end:        int,
	type:       ^Type_Expr, // a `.Type` arm's
	name:       string, // the method `has` names, or "" if none
	name_pos:   Pos,
	binder:     string, // `n` in `n: Arithmetic =>`, which is refused, as `T` already names it
	binder_pos: Pos,
	guard:      ^Expr, // refused
	taken:      ^Type, // the `T` tested, at the template, if the arm was checked with something in its place
	taken_as:   ^Type, // what took its place, for an editor to read the arm by
	body:       ^Expr,
}

Is_Expr :: struct {
	value:   ^Expr,
	pattern: ^Pattern,
}

Block_Expr :: struct {
	block: ^Block,
}

Range_Expr :: struct {
	from, to:  ^Expr,
	inclusive: bool, // `0..=n`; `0..n` stops before `n`
}

// `xs[i]`; `pair[0]`, a tuple's part, which checking turns into a `Field_Expr`; or `pair?.[0]` of a tuple that might be empty
Index_Expr :: struct {
	base, index: ^Expr,
	optional:    bool, // `?.[`
}

Pattern :: struct {
	pos: Pos,
	end: int,
	v:   Pattern_Variant,
}

Pattern_Variant :: union {
	Pat_Wild,
	Pat_Bind,
	Pat_Ctor,
	Pat_Lit,
	Pat_Typed,
	Pat_Alt,
	Pat_Range,
}

// `_`, or what a pattern that couldn't be read stands for, which says nothing about which arms can run.
Pat_Wild :: struct {
	failed: bool,
}

// A lowercase name always binds. Comparing with an existing value takes a guard.
Pat_Bind :: struct {
	name: string,
}

Pat_Field :: struct {
	name:    string,
	pos:     Pos,
	end:     int,
	pattern: ^Pattern, // nil means a binding with the field's name
}

Pat_Ctor :: struct {
	parts:     []string, // `Order.Draft`, or `Draft`; empty when `dotted` and only `name` applies
	dotted:    bool, // `.Draft`
	has_args:  bool,
	args:      []^Pattern, // `Db(cause)`
	has_fields: bool,
	fields:    []Pat_Field, // `Draft { lines }`
	rest:      bool, // `Draft { lines, .. }`: the fields it doesn't name are left out on purpose
	info:      ^Named_Info, // what the checker found it means, since two packages can use the same name
	written:   string, // the alias written last, when the checker has put its type's name in `parts`
}

Pat_Lit :: struct {
	value: ^Expr,
}

// `e: DbError`
Pat_Typed :: struct {
	name:     string,
	type:     ^Type_Expr,
	resolved: ^Type, // in place of `type`, for what an instance says about a type it can't name, as `v.of(x)` does: see comptime.odin
}

Pat_Alt :: struct {
	options: []^Pattern,
}

// `'a'..='z'` or `1..=5`, both ends included. A pattern can't say `..` yet.
Pat_Range :: struct {
	from: ^Expr,
	to:   ^Expr,
}
