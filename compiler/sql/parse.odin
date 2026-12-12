/*
SQL is parsed by PostgreSQL's own grammar, through libpg_query, so there's no second idea of what PostgreSQL
accepts. The tree arrives as JSON, where a node is an object with one key, its type.
*/
package sql

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"

when ODIN_OS == .WASI {
	foreign import pg_query "lib/wasm/pg_query.o" // all of it as one object, which is the only kind Odin links for WASM: see deps.sh
} else {
	foreign import pg_query "lib/libpg_query.a"
}

@(private = "file")
Pg_Error :: struct {
	message:   cstring,
	funcname:  cstring,
	filename:  cstring,
	lineno:    c.int,
	cursorpos: c.int, // 1-based, in characters; 0 if there's no position
	ctx:       cstring,
}

@(private = "file")
Pg_Result :: struct {
	parse_tree:    cstring,
	stderr_buffer: cstring,
	error:         ^Pg_Error,
}

@(private = "file")
Pg_Plpgsql_Result :: struct {
	functions: cstring,
	error:     ^Pg_Error,
}

@(private = "file", default_calling_convention = "c")
foreign pg_query {
	pg_query_parse :: proc(input: cstring) -> Pg_Result ---
	pg_query_parse_opts :: proc(input: cstring, options: c.int) -> Pg_Result ---
	pg_query_free_parse_result :: proc(result: Pg_Result) ---
	pg_query_parse_plpgsql :: proc(input: cstring) -> Pg_Plpgsql_Result ---
	pg_query_free_plpgsql_parse_result :: proc(result: Pg_Plpgsql_Result) ---
}

Error :: struct {
	offset:  int, // bytes into the SQL, -1 if there's no position
	message: string,
	help:    string,
}

// An arena for work whose result is copied out of it, freed when it's done (`scratch_end`): reading code's text, whose trees are large beside
// what's kept of them (see `function_effects`), and working out what the summary keeps (see runs.odin). Its memory is the system's, as a
// run's own allocator, and its temporary one with it, free nothing until the run is over. With `reuse`, it's one of a few each thread keeps,
// whose blocks the next use takes again, up to SCRATCH_KEPT of them: reading a function is quick beside handing its memory back to the system
// and asking for it again, which made `complete_40` a quarter slower. Reading a node and settling a group take one of their own, freed at
// once: a group's can take tens of MB, and kept for the next, it took 43 MB more at the peak of `big_mutual_1600_4_800`.
Scratch :: struct {
	arena: ^mem.Dynamic_Arena,
	slot:  int, // which of the thread's it is, or -1 for one of its own, without `reuse` or when they're all in use
}

@(private = "file")
SCRATCH_SLOTS :: 4

@(private = "file")
SCRATCH_KEPT :: 64 // blocks of 64 KiB

@(private = "file")
Scratch_Slot :: struct {
	arena:      mem.Dynamic_Arena,
	made, busy: bool,
}

@(private = "file", thread_local)
scratch_slots: [SCRATCH_SLOTS]Scratch_Slot

scratch_begin :: proc(reuse := true) -> (Scratch, mem.Allocator) {
	if reuse do for &slot, i in scratch_slots {
		if slot.busy do continue
		if !slot.made do mem.dynamic_arena_init(&slot.arena, runtime.default_allocator(), runtime.default_allocator())
		slot.made, slot.busy = true, true
		return Scratch{&slot.arena, i}, mem.dynamic_arena_allocator(&slot.arena)
	}
	arena := new(mem.Dynamic_Arena, runtime.default_allocator())
	mem.dynamic_arena_init(arena, runtime.default_allocator(), runtime.default_allocator())
	return Scratch{arena, -1}, mem.dynamic_arena_allocator(arena)
}

scratch_end :: proc(s: Scratch) {
	if s.slot < 0 {
		mem.dynamic_arena_destroy(s.arena)
		free(s.arena, runtime.default_allocator())
		return
	}
	if len(s.arena.used_blocks) + len(s.arena.unused_blocks) >= SCRATCH_KEPT do mem.dynamic_arena_free_all(s.arena)
	else do mem.dynamic_arena_reset(s.arena)
	scratch_slots[s.slot].busy = false
}

// Parses a whole script into its statements.
parse :: proc(text: string) -> (stmts: []json.Value, err: Maybe(Error)) {
	result := pg_query_parse(strings.clone_to_cstring(text))
	defer pg_query_free_parse_result(result)
	if result.error != nil {
		offset := -1
		if result.error.cursorpos > 0 {
			// The parser counts characters, and diagnostics count bytes.
			offset = 0
			for _ in 1 ..< int(result.error.cursorpos) {
				if offset >= len(text) do break
				offset += 1
				for offset < len(text) && text[offset] & 0xC0 == 0x80 do offset += 1
			}
		}
		return nil, misplaced_param(text, Error{offset, strings.clone_from_cstring(result.error.message), ""})
	}
	tree, parse_err := json.parse_string(string(result.parse_tree), parse_integers = true)
	if parse_err != .None do return nil, Error{-1, fmt.aprintf("the SQL parser's output couldn't be read: %v", parse_err), ""}
	list := as_list(field(tree, "stmts"))
	out := make([]json.Value, len(list))
	for raw, i in list do out[i] = field(raw, "stmt")
	return out, nil
}

// A PL/pgSQL expression's text, in the mode its parser gives it: 2 for an expression, 3 to 5 for an assignment, as `new.slug := lower(new.name)`,
// which `parse` can't read, and 0 for a statement.
parse_mode :: proc(text: string, mode: int) -> (stmts: []json.Value, ok: bool) {
	if mode < 0 || mode > 5 do return nil, false
	result := pg_query_parse_opts(strings.clone_to_cstring(text, context.temp_allocator), c.int(mode))
	defer pg_query_free_parse_result(result)
	if result.error != nil do return nil, false
	tree, parse_err := json.parse_string(string(result.parse_tree), parse_integers = true)
	if parse_err != .None do return nil, false
	list := as_list(field(tree, "stmts"))
	out := make([]json.Value, len(list))
	for raw, i in list do out[i] = field(raw, "stmt")
	return out, true
}

// A `create function ... language plpgsql` read by PL/pgSQL's parser, as each function's variables and statements. The parser stops the process,
// with an `assert`, on a function whose body isn't a string, as `begin atomic`'s and `return`'s are, so it's only given what's checked here
// first: one `create function` with a string body in `language plpgsql`, which effects.odin writes for it.
parse_plpgsql :: proc(text: string) -> (functions: json.Value, ok: bool) {
	stmts, err := parse(text)
	if err != nil || len(stmts) != 1 do return nil, false
	kind, body := node(stmts[0])
	if kind != "CreateFunctionStmt" || has(body, "sql_body") do return nil, false
	language, body_text := "", false
	for item in as_list(field(body, "options")) {
		_, option := node(item)
		switch text_of(option, "defname") {
		case "language":
			_, value := node(field(option, "arg"))
			language = text_of(value, "sval")
		case "as":
			list := as_list(field(option, "arg"))
			body_text = len(list) == 1
			for each in list do if k, _ := node(each); k != "String" do body_text = false
		}
	}
	if language != "plpgsql" || !body_text do return nil, false
	result := pg_query_parse_plpgsql(strings.clone_to_cstring(text, context.temp_allocator))
	defer pg_query_free_plpgsql_parse_result(result)
	if result.error != nil || result.functions == nil do return nil, false
	tree, parse_err := json.parse_string(string(result.functions), parse_integers = true)
	if parse_err != .None do return nil, false
	return tree, true
}

// A syntax error at a parameter, which is `$1` to PostgreSQL and `?1` to SQLite, said with `${$1}`, which the message's reader writes as the
// `${...}` the program wrote. The word before it is often why: `in` takes a list in parentheses, and `is` only `null`, `true` or `false`.
misplaced_param :: proc(text: string, err: Error) -> Error {
	at := err.offset
	if at < 0 || at >= len(text) || text[at] != '$' && text[at] != '?' do return err
	end := at + 1
	for end < len(text) && text[end] >= '0' && text[end] <= '9' do end += 1
	if end == at + 1 do return err
	param := fmt.aprintf("${{$%s}}", text[at + 1:end])
	i := at
	for i > 0 && strings.is_space(rune(text[i - 1])) do i -= 1
	j := i
	for j > 0 && (text[j - 1] == '_' || text[j - 1] >= 'a' && text[j - 1] <= 'z' || text[j - 1] >= 'A' && text[j - 1] <= 'Z') do j -= 1
	switch strings.to_lower(text[j:i], context.temp_allocator) {
	case "in":
		return Error{at, fmt.aprintf("`in` takes its values in parentheses: `in (%s)`", param), "`in (${list})` stands for each of a list's values."}
	case "is":
		return Error{at, "`is` takes `null`, `true` or `false`, and not a parameter", fmt.aprintf("Write `is not distinct from %s` to compare with a value that can be NULL, so that NULL matches NULL.", param)}
	}
	return Error{at, fmt.aprintf("a parameter can't go here: %s", param), err.help}
}

// A script's statements, each with where its text starts and ends, in bytes.
parse_spans :: proc(text: string) -> (stmts: []json.Value, spans: [][2]int, ok: bool) {
	result := pg_query_parse(strings.clone_to_cstring(text, context.temp_allocator))
	defer pg_query_free_parse_result(result)
	if result.error != nil do return nil, nil, false
	tree, parse_err := json.parse_string(string(result.parse_tree), parse_integers = true)
	if parse_err != .None do return nil, nil, false
	list := as_list(field(tree, "stmts"))
	stmts, spans = make([]json.Value, len(list)), make([][2]int, len(list))
	for raw, i in list {
		stmts[i] = field(raw, "stmt")
		from := int(int_of(raw, "stmt_location", 0))
		length := int(int_of(raw, "stmt_len", 0))
		spans[i] = {from, length == 0 ? len(text) : min(from + length, len(text))}
	}
	return stmts, spans, true
}

// Where the second statement of a script starts, past the space and comments before it, or -1 if it has one statement or can't be read.
second_statement :: proc(text: string) -> int {
	result := pg_query_parse(strings.clone_to_cstring(text, context.temp_allocator))
	defer pg_query_free_parse_result(result)
	if result.error != nil do return -1
	tree, parse_err := json.parse_string(string(result.parse_tree), parse_integers = true)
	if parse_err != .None do return -1
	list := as_list(field(tree, "stmts"))
	if len(list) < 2 do return -1
	return statement_start(text, int(int_of(list[1], "stmt_location", 0)))
}

// Skips space and comments from `at`, where a statement's text starts, to its first word.
statement_start :: proc(text: string, at: int) -> int {
	i := at
	for i < len(text) {
		switch {
		case text[i] == ' ' || text[i] == '\t' || text[i] == '\n' || text[i] == '\r' || text[i] == ';':
			i += 1
		case strings.has_prefix(text[i:], "--"):
			for i < len(text) && text[i] != '\n' do i += 1
		case strings.has_prefix(text[i:], "/*"):
			end := strings.index(text[i + 2:], "*/")
			if end < 0 do return at
			i += end + 4
		case:
			return i
		}
	}
	return at
}

field :: proc(v: json.Value, key: string) -> json.Value {
	if o, ok := v.(json.Object); ok do return o[key]
	return nil
}

// A list, whether it's plain JSON or wrapped in a `List` node, as `in` and `between` have them.
as_list :: proc(v: json.Value) -> []json.Value {
	#partial switch inner in v {
	case json.Array:
		return inner[:]
	case json.Object:
		if wrapped, ok := inner["List"]; ok do return as_list(field(wrapped, "items"))
	}
	return nil
}

text_of :: proc(v: json.Value, key: string) -> string {
	if s, ok := field(v, key).(json.String); ok do return s
	return ""
}

int_of :: proc(v: json.Value, key: string, missing: i64 = 0) -> i64 {
	if n, ok := field(v, key).(json.Integer); ok do return n
	return missing
}

flag_of :: proc(v: json.Value, key: string) -> bool {
	if b, ok := field(v, key).(json.Boolean); ok do return b
	return false
}

has :: proc(v: json.Value, key: string) -> bool {
	if o, ok := v.(json.Object); ok do return key in o
	return false
}

// A node's type, and what's inside it.
node :: proc(v: json.Value) -> (kind: string, body: json.Value) {
	if o, ok := v.(json.Object); ok && len(o) == 1 {
		for key, value in o do return key, value
	}
	return "", nil
}

// `location` from anywhere inside a node, or -1.
location_of :: proc(v: json.Value) -> int {
	kind, body := node(v)
	if kind == "" do return int(int_of(v, "location", -1))
	return int(int_of(body, "location", -1))
}

// A list of `String` nodes, such as a qualified name.
names_of :: proc(v: json.Value) -> []string {
	list := as_list(v)
	out := make([dynamic]string, 0, len(list))
	for item in list {
		if kind, body := node(item); kind == "String" do append(&out, text_of(body, "sval"))
	}
	return out[:]
}

// A qualified name, without the pg_catalog that the grammar adds to some built-ins.
last_name :: proc(v: json.Value) -> (schema, name: string) {
	parts := names_of(v)
	if len(parts) == 0 do return "", ""
	if len(parts) >= 2 do schema = parts[len(parts) - 2]
	return schema, parts[len(parts) - 1]
}

// What a TypeName node names, as the catalog spells it. Serials are the type plus NOT NULL and a default.
type_name :: proc(type_node: json.Value) -> (name: string, serial: bool) {
	_, base := last_name(field(type_node, "names"))
	switch base {
	case "serial", "serial4": base, serial = "int4", true
	case "bigserial", "serial8": base, serial = "int8", true
	case "smallserial", "serial2": base, serial = "int2", true
	case "int": base = "int4"
	case "bigint": base = "int8"
	case "smallint": base = "int2"
	case "boolean": base = "bool"
	case "decimal": base = "numeric"
	case "real": base = "float4"
	}
	if has(type_node, "arrayBounds") do base = array_of(base)
	return base, serial
}

// The n of a `varchar(n)` or `char(n)`, or 0. The grammar gives a `char` with no n a 1, as PostgreSQL holds it to one character, and `bpchar`
// written as it is has none, as it holds any length.
char_length :: proc(type_node: json.Value, type: string) -> int {
	if type != "varchar" && type != "bpchar" do return 0
	mods := as_list(field(type_node, "typmods"))
	if len(mods) != 1 do return 0
	kind, body := node(mods[0])
	if kind != "A_Const" do return 0
	return max(int(int_of(field(body, "ival"), "ival", 0)), 0)
}

// A `numeric(p,s)`'s p and s, or p with a scale of 0 for `numeric(p)`, and 0 and 0 for anything else. A `numeric(p,s)[]` has its items'.
numeric_mods :: proc(type_node: json.Value, type: string) -> (precision, scale: int) {
	if type != "numeric" && type != "_numeric" do return 0, 0
	mods := as_list(field(type_node, "typmods"))
	if len(mods) == 0 || len(mods) > 2 do return 0, 0
	at :: proc(item: json.Value) -> (int, bool) {
		kind, body := node(item)
		if kind != "A_Const" do return 0, false
		return int(int_of(field(body, "ival"), "ival", 0)), true
	}
	ok: bool
	if precision, ok = at(mods[0]); !ok || precision < 1 do return 0, 0
	if len(mods) == 2 {
		if scale, ok = at(mods[1]); !ok do return 0, 0
	}
	return precision, scale
}

// A name as SQL has to write it: as it is if it's lower case and no keyword stands in its way, as `order` does, and in double quotes if not.
ident :: proc(name: string) -> string {
	plain := name != "" && !(name[0] >= '0' && name[0] <= '9')
	for c in transmute([]u8)name do plain &&= c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_'
	if plain {
		_, err := parse(fmt.tprintf("alter table %s.%s alter column %s type text", name, name, name))
		if err == nil do return name
	}
	quoted, _ := strings.replace_all(name, `"`, `""`, context.temp_allocator)
	return fmt.tprintf(`"%s"`, quoted)
}
