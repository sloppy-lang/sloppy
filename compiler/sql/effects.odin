/*
What code the schema declares does when it runs: a trigger's function, or its statements on SQLite, and any function the schema declares that a
statement, a trigger, a default, a check or a policy calls. Its effects are the writes it makes, the violations it raises itself, the functions
it calls, and, for a `before` row trigger, what it sets in the row and whether it can skip it. analyze.odin works out from them what a statement
can break, against the catalog as it is when the statement is analyzed, as PostgreSQL looks names up when the code runs.

The walk fails closed. What it doesn't recognise, SQL built at run time, a function in another language or one the schema doesn't declare, and a
`raise` whose code isn't written out, make the effects unknown, which can break anything.
*/
package sql

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

Effects :: struct {
	writes:  [dynamic]Effect_Write,
	raises:  [dynamic]Effect_Raise,
	calls:   [dynamic]Effect_Call,
	sets:    [dynamic]Effect_Set, // `new.col := ...` and the like, of a `before` row trigger
	skips:   u8, // the events whose row a `return` can skip: TRIGGER_INSERT and the rest
	unknown: string, // why what it does can't be known, or ""
	refusals: [dynamic]string, // what it raises that isn't a violation, as `P0001: invites are closed`, for hover
	search_path: []string, // PostgreSQL: the function's own `set search_path`, which its table names are looked up in
}

// The violations a handler around it catches, as `exception when unique_violation then ...` does.
Catch :: bit_set[Violation_Kind]

// Whether a value is never NULL: not if `maybe`, and otherwise only if each of `needs`, as `new.email`, is a column that isn't NULL in the row
// an `after` trigger sees.
Nullness :: struct {
	maybe: bool,
	needs: []string,
}

Effect_Write :: struct {
	schema, table: string,
	event:   u8, // TRIGGER_INSERT, TRIGGER_UPDATE, TRIGGER_DELETE or TRIGGER_TRUNCATE
	columns: []string, // an insert's, in order, or an update's `set`; an insert with none writes every column, in order
	values:  []Nullness, // each column's value, in the same order; for an insert from a `select` or several rows, what any can be
	only:    bool, // `only`, which doesn't reach the tables below it
	// `on conflict`: with no target, every key; or the key with these columns, or this name. And `do update`'s `set`, which runs the update's triggers.
	conflict: bool,
	conflict_columns: []string,
	conflict_constraint: string,
	conflict_update: bool,
	conflict_set: []string,
	conflict_values: []Nullness,
	replace: bool, // SQLite: `insert or replace` and `replace into`, which delete what they replace
	cascade: bool, // `truncate ... cascade`
	catch:   Catch,
}

Effect_Raise :: struct {
	kind:  Violation_Kind,
	name:  string, // the `constraint` it gives, or ""
	catch: Catch,
}

Effect_Call :: struct {
	schema, name: string,
	catch: Catch,
}

Effect_Set :: struct {
	column: string, // "" for the whole row, as `new := ...` sets it
	value:  Nullness,
	update_only: bool, // `return old`, which is the row as it was in an update, and NULL in an insert
}

// A violation of class 23's, by its SQLSTATE, as the runtime gives it to a program: 23001 as a foreign key's.
violation_of_state :: proc(state: string) -> (Violation_Kind, bool) {
	switch state {
	case "23505": return .Unique, true
	case "23503", "23001": return .Foreign_Key, true
	case "23514": return .Check, true
	case "23502": return .Not_Null, true
	}
	return {}, false
}

// The functions one node of a tree calls: by name, as `f(x)` and `call p(x)`; and other than by name, where the schema declares them, through
// an operator of its own (`=` too where a simple `case x when y` or a join's `using` or `natural` compares), a cast to a type it has a cast with
// a function to, and attribute notation, `x.f`, `public.s.f` or `(e).f` for `f(x)` where `f` takes one argument. A column of the row's wins over
// the function, as PostgreSQL has it: `x.f` calls `f` of a table's row only where that table has no column `f`; `(e).f` calls `f` unless what it
// takes is a row with a column `f`. Without what `x` and `e` are, a row of another table that has a column `f` counts as a call. What isn't the
// schema's is left to the caller.
node_calls :: proc(cat: ^Catalog, key: string, value: json.Value, out: ^[dynamic]Declared_Call) {
	operator :: proc(cat: ^Catalog, name: string, out: ^[dynamic]Declared_Call) {
		list := cat.operators[name] // ranging over the lookup itself crashes when the key is missing
		append(out, ..list[:])
	}
	switch key {
	case "FuncCall":
		schema, name := last_name(field(value, "funcname"))
		append(out, Declared_Call{schema, name})
	case "CallStmt":
		// Its call is a `FuncCall`'s body, with no node around it.
		schema, name := last_name(field(field(value, "funccall"), "funcname"))
		append(out, Declared_Call{schema, name})
	case "A_Expr":
		if len(cat.operators) == 0 do return
		switch text_of(value, "kind") {
		case "AEXPR_BETWEEN", "AEXPR_NOT_BETWEEN", "AEXPR_BETWEEN_SYM", "AEXPR_NOT_BETWEEN_SYM":
			operator(cat, ">=", out)
			operator(cat, "<=", out)
		case:
			operator(cat, oper_name(field(value, "name")), out)
		}
	case "CaseExpr":
		if len(cat.operators) > 0 && has(value, "arg") do operator(cat, "=", out)
	case "JoinExpr":
		if len(cat.operators) > 0 && (has(value, "usingClause") || flag_of(value, "isNatural")) do operator(cat, "=", out)
	case "SubLink":
		if len(cat.operators) == 0 do return
		if has(value, "operName") do operator(cat, oper_name(field(value, "operName")), out)
		else if text_of(value, "subLinkType") == "ANY_SUBLINK" do operator(cat, "=", out)
	case "TypeCast":
		if len(cat.cast_functions) == 0 do return
		target, _ := type_name(field(value, "typeName"))
		list := cat.cast_functions[target] // ranging over the lookup itself crashes when the key is missing
		for c in list do append(out, c.function)
	case "ColumnRef", "A_Indirection":
		if !cat.declared_funcs do return
		parts := as_list(field(value, key == "ColumnRef" ? "fields" : "indirection"))
		// `x.f`, `s.t.f` with the table's schema, and `d.s.t.f` with the database's too.
		if key == "ColumnRef" && (len(parts) < 2 || len(parts) > 4) || len(parts) == 0 do return
		kind, last := node(parts[len(parts) - 1])
		if kind != "String" do return
		name := text_of(last, "sval")
		list := cat.funcs[name] // ranging over the lookup itself crashes when the key is missing
		for fn in list do if fn.user && len(fn.args) == 1 {
			row := find_relation(cat, "", fn.args[0])
			if row != nil && find_column(row, name) != nil do continue
			if key == "ColumnRef" && row == nil do continue
			append(out, Declared_Call{"", name})
			break
		}
	}
}

// The domains a value of a type is held to: the type, if it's one, and those it's over; an array's element's; and each field's of a composite
// type, a table's row too.
domains_of :: proc(cat: ^Catalog, name: string) -> []^Type_Info {
	walk :: proc(cat: ^Catalog, name: string, out: ^[dynamic]^Type_Info, depth: int) {
		if depth > 16 do return
		current := name
		for _ in 0 ..< 16 {
			t := cat.types[current]
			switch {
			case t == nil:
				return
			case t.kind == 'd':
				if slice.contains(out[:], t) do return
				append(out, t)
				current = t.base
			case t.element != "":
				current = t.element
			case t.kind == 'c':
				for field in t.fields do walk(cat, field.type, out, depth + 1)
				return
			case:
				return
			}
		}
	}
	out := make([dynamic]^Type_Info, context.temp_allocator)
	walk(cat, name, &out, 0)
	return out[:]
}

// What a value cast to a type, given to a PL/pgSQL variable of it, or given to or returned by a function as it, can break: the checks and the
// `not null` of each domain it's held to (see `domains_of`), and what the functions their checks call do.
@(private = "file")
domain_raises :: proc(cat: ^Catalog, e: ^Effects, name: string, catch: Catch) {
	for t in domains_of(cat, name) {
		for check in t.checks do append(&e.raises, Effect_Raise{.Check, check, catch})
		if t.not_null do append(&e.raises, Effect_Raise{.Not_Null, "", catch})
		for call in t.calls do append(&e.calls, Effect_Call{"", call, catch})
	}
}

// PostgreSQL's names for the conditions a `raise` or a handler can name that are violations, or the class of them.
@(private = "file")
state_of_condition :: proc(name: string) -> string {
	switch strings.to_lower(name, context.temp_allocator) {
	case "integrity_constraint_violation": return "23000"
	case "restrict_violation": return "23001"
	case "not_null_violation": return "23502"
	case "foreign_key_violation": return "23503"
	case "unique_violation": return "23505"
	case "check_violation": return "23514"
	case "exclusion_violation": return "23P01"
	}
	if len(name) == 5 do return strings.to_upper(name, context.temp_allocator)
	return "P0001" // another condition, which is no violation
}

// What a handler for this condition catches of the four. `others` catches all but a cancel and a failed `assert`, and the class all four. One for
// 23001 alone doesn't catch a foreign key's 23503, which the program gets as the same kind, so it takes nothing out.
@(private = "file")
caught_by :: proc(condition: string) -> Catch {
	lowered := strings.to_lower(condition, context.temp_allocator)
	if lowered == "others" do return ~Catch{}
	state := state_of_condition(lowered)
	if state == "23000" do return ~Catch{}
	if state == "23001" do return {}
	if kind, ok := violation_of_state(state); ok do return {kind}
	return {}
}

@(private = "file")
set_unknown :: proc(e: ^Effects, why: string) {
	if e.unknown == "" do e.unknown = why
}

// The effects of a function the schema declares, worked out once. One that isn't SQL or PL/pgSQL, or whose body can't be read, is unknown.
// Its text is read in an arena of its own, and what's kept of it copied out (see `keep_effects`), so the trees it's read into are freed: a
// schema's functions hold what they do, not how they're written.
function_effects :: proc(cat: ^Catalog, fn: ^Func) -> ^Effects {
	d := fn.declared
	if d == nil {
		e := new(Effects)
		set_unknown(e, fmt.aprintf("`%s` isn't declared in the schema", fn.name))
		return e
	}
	if d.effects != nil do return d.effects
	cat.effects_made = true
	scratch, allocator := scratch_begin()
	defer scratch_end(scratch)
	d.effects = keep_effects(read_function(cat, fn, allocator))
	d.effects.search_path = d.search_path
	return d.effects
}

// What a function does, read with everything it allocates in `scratch`.
@(private = "file")
read_function :: proc(cat: ^Catalog, fn: ^Func, scratch: mem.Allocator) -> ^Effects {
	context.allocator, context.temp_allocator = scratch, scratch
	d := fn.declared
	e := new(Effects)
	// A parameter's default runs where a call leaves it out. A value given to or returned as a parameter, or returned by it, of a domain is
	// held to the domain's checks, where it's called from code and from a program's own statement alike.
	for item in as_list(d.parameters) {
		_, param := node(item)
		if has(param, "defexpr") do walk_tree(cat, e, field(param, "defexpr"), {}, false, 0)
		_, type := last_name(field(field(param, "argType"), "names"))
		domain_raises(cat, e, type, {})
	}
	if !d.trigger {
		_, returned := last_name(field(d.returns, "names"))
		domain_raises(cat, e, returned, {})
	}
	switch strings.to_lower(d.language, context.temp_allocator) {
	case "sql":
		if d.sql_body != nil {
			sql_effects(cat, e, d.sql_body, {}, false)
		} else {
			stmts, err := parse(d.body)
			if err != nil {
				set_unknown(e, fmt.aprintf("the body of `%s` can't be read", fn.name))
				return e
			}
			for stmt in stmts do sql_effects(cat, e, stmt, {}, false)
		}
	case "plpgsql":
		plpgsql_effects(cat, e, fn)
	case:
		set_unknown(e, fmt.aprintf("`%s` is in `%s`, which the compiler doesn't read", fn.name, d.language))
	}
	return e
}

// Effects read in an arena, copied out with the allocator in use: their lists, and their strings, which are the trees' (`search_path` is the
// caller's to set). In the same order, so what follows from them is as it was.
keep_effects :: proc(e: ^Effects) -> ^Effects {
	strings_of :: proc(list: []string) -> []string {
		if list == nil do return nil
		out := make([]string, len(list))
		for each, i in list do out[i] = strings.clone(each)
		return out
	}
	nullness_of :: proc(n: Nullness) -> Nullness {
		return Nullness{n.maybe, strings_of(n.needs)}
	}
	values_of :: proc(list: []Nullness) -> []Nullness {
		if list == nil do return nil
		out := make([]Nullness, len(list))
		for each, i in list do out[i] = nullness_of(each)
		return out
	}
	out := new(Effects)
	out.writes = make([dynamic]Effect_Write, 0, len(e.writes))
	for w in e.writes {
		kept := w
		kept.schema, kept.table = strings.clone(w.schema), strings.clone(w.table)
		kept.columns, kept.values = strings_of(w.columns), values_of(w.values)
		kept.conflict_columns, kept.conflict_constraint = strings_of(w.conflict_columns), strings.clone(w.conflict_constraint)
		kept.conflict_set, kept.conflict_values = strings_of(w.conflict_set), values_of(w.conflict_values)
		append(&out.writes, kept)
	}
	out.raises = make([dynamic]Effect_Raise, 0, len(e.raises))
	for r in e.raises do append(&out.raises, Effect_Raise{r.kind, strings.clone(r.name), r.catch})
	out.calls = make([dynamic]Effect_Call, 0, len(e.calls))
	for c in e.calls do append(&out.calls, Effect_Call{strings.clone(c.schema), strings.clone(c.name), c.catch})
	out.sets = make([dynamic]Effect_Set, 0, len(e.sets))
	for s in e.sets do append(&out.sets, Effect_Set{strings.clone(s.column), nullness_of(s.value), s.update_only})
	out.skips, out.unknown = e.skips, strings.clone(e.unknown)
	out.refusals = make([dynamic]string, 0, len(e.refusals))
	for text in e.refusals do append(&out.refusals, strings.clone(text))
	return out
}

// What a statement does, found anywhere in its tree: each write, a `with`'s too, and each function it calls. `plpgsql` is whether it's in a
// PL/pgSQL function, whose `tg_op` and the like are never NULL. A statement that changes the schema, or copies rows in, is unknown.
sql_effects :: proc(cat: ^Catalog, e: ^Effects, stmt: json.Value, catch: Catch, plpgsql: bool) {
	kind, _ := node(stmt)
	switch kind {
	case "List":
		// `begin atomic`'s statements.
		for item in as_list(stmt) do sql_effects(cat, e, item, catch, plpgsql)
		return
	case "SelectStmt", "InsertStmt", "UpdateStmt", "DeleteStmt", "MergeStmt", "TruncateStmt", "NotifyStmt", "ListenStmt", "UnlistenStmt", "LockStmt", "ReturnStmt", "CallStmt", "VariableSetStmt", "VariableShowStmt", "PLAssignStmt", "":
	case:
		set_unknown(e, fmt.aprintf("it runs `%s`, which the compiler doesn't follow", statement_words(kind)))
	}
	walk_tree(cat, e, stmt, catch, plpgsql, 0)
}

// `CopyStmt` as `copy`: what to call a statement in a message.
@(private = "file")
statement_words :: proc(kind: string) -> string {
	name := strings.trim_suffix(kind, "Stmt")
	out := strings.builder_make(context.temp_allocator)
	for ch, i in name {
		if ch >= 'A' && ch <= 'Z' {
			if i > 0 do strings.write_byte(&out, ' ')
			strings.write_rune(&out, ch + 32)
		} else {
			strings.write_rune(&out, ch)
		}
	}
	return strings.to_string(out)
}

@(private = "file")
walk_tree :: proc(cat: ^Catalog, e: ^Effects, v: json.Value, catch: Catch, plpgsql: bool, depth: int) {
	if depth > 400 {
		set_unknown(e, "a statement is too deep to read")
		return
	}
	#partial switch x in v {
	case json.Array:
		for item in x do walk_tree(cat, e, item, catch, plpgsql, depth + 1)
	case json.Object:
		for key, value in x {
			switch key {
			case "InsertStmt": add_insert(cat, e, value, catch, plpgsql)
			case "UpdateStmt": add_update(cat, e, value, catch, plpgsql)
			case "DeleteStmt": add_delete(e, value, catch)
			case "MergeStmt": add_merge(cat, e, value, catch, plpgsql)
			case "TruncateStmt":
				cascade := text_of(value, "behavior") == "DROP_CASCADE"
				for item in as_list(field(value, "relations")) {
					_, range := node(item)
					append(&e.writes, Effect_Write{schema = text_of(range, "schemaname"), table = text_of(range, "relname"), event = TRIGGER_TRUNCATE, only = !flag_of(range, "inh"), cascade = cascade, catch = catch})
				}
			case "CopyStmt":
				set_unknown(e, "it runs `copy`, which the compiler doesn't follow")
			case "TypeCast":
				// A value cast to a domain is held to its checks.
				_, name := last_name(field(field(value, "typeName"), "names"))
				domain_raises(cat, e, name, catch)
			}
			called := make([dynamic]Declared_Call, context.temp_allocator)
			node_calls(cat, key, value, &called)
			for each in called do append(&e.calls, Effect_Call{each.schema, each.name, catch})
			walk_tree(cat, e, value, catch, plpgsql, depth + 1)
		}
	}
}

@(private = "file")
range_of :: proc(v: json.Value) -> (schema, table: string, only: bool) {
	return text_of(v, "schemaname"), text_of(v, "relname"), has(v, "inh") && !flag_of(v, "inh")
}

@(private = "file")
add_insert :: proc(cat: ^Catalog, e: ^Effects, body: json.Value, catch: Catch, plpgsql: bool) {
	w := Effect_Write{event = TRIGGER_INSERT, catch = catch}
	w.schema, w.table, _ = range_of(field(body, "relation"))
	columns := make([dynamic]string)
	for item in as_list(field(body, "cols")) {
		_, target := node(item)
		append(&columns, text_of(target, "name"))
	}
	w.columns = columns[:]
	_, source := node(field(body, "selectStmt"))
	values := make([dynamic]Nullness)
	if lists := as_list(field(source, "valuesLists")); lists != nil {
		for row in lists {
			_, list := node(row)
			for item, i in as_list(field(list, "items")) {
				n := nullness(cat, item, plpgsql)
				if kind, _ := node(item); kind == "SetToDefault" do n = Nullness{maybe = true}
				if i < len(values) do values[i] = merge_nullness(values[i], n)
				else do append(&values, n)
			}
		}
	} else if source != nil {
		// `insert ... select`: each of the select's values, or anything for a `union` and the like.
		targets := as_list(field(source, "targetList"))
		for item in targets {
			_, target := node(item)
			append(&values, has(source, "op") && text_of(source, "op") != "SETOP_NONE" ? Nullness{maybe = true} : nullness(cat, field(target, "val"), plpgsql))
		}
		if len(targets) == 0 do w.values = nil
	}
	w.values = values[:]
	if conflict := field(body, "onConflictClause"); conflict != nil {
		w.conflict = true
		infer := field(conflict, "infer")
		names := make([dynamic]string)
		for item in as_list(field(infer, "indexElems")) {
			_, element := node(item)
			append(&names, text_of(element, "name"))
		}
		w.conflict_columns, w.conflict_constraint = names[:], text_of(infer, "conname")
		if text_of(conflict, "action") == "ONCONFLICT_UPDATE" {
			w.conflict_update = true
			w.conflict_set, w.conflict_values = set_list(cat, field(conflict, "targetList"), plpgsql)
		}
	}
	append(&e.writes, w)
}

// An update's `set`: the columns, and what each is given.
@(private = "file")
set_list :: proc(cat: ^Catalog, targets: json.Value, plpgsql: bool) -> ([]string, []Nullness) {
	columns := make([dynamic]string)
	values := make([dynamic]Nullness)
	for item in as_list(targets) {
		_, target := node(item)
		append(&columns, text_of(target, "name"))
		value := field(target, "val")
		n := nullness(cat, value, plpgsql)
		// `set tags[1] = x` and `set (a, b) = (...)`.
		if len(as_list(field(target, "indirection"))) > 0 do n = Nullness{maybe = true}
		if kind, _ := node(value); kind == "MultiAssignRef" || kind == "SetToDefault" do n = Nullness{maybe = true}
		append(&values, n)
	}
	return columns[:], values[:]
}

@(private = "file")
add_update :: proc(cat: ^Catalog, e: ^Effects, body: json.Value, catch: Catch, plpgsql: bool) {
	w := Effect_Write{event = TRIGGER_UPDATE, catch = catch}
	w.schema, w.table, w.only = range_of(field(body, "relation"))
	w.columns, w.values = set_list(cat, field(body, "targetList"), plpgsql)
	append(&e.writes, w)
}

@(private = "file")
add_delete :: proc(e: ^Effects, body: json.Value, catch: Catch) {
	w := Effect_Write{event = TRIGGER_DELETE, catch = catch}
	w.schema, w.table, w.only = range_of(field(body, "relation"))
	append(&e.writes, w)
}

// Each branch of a `merge` is a write of its own.
@(private = "file")
add_merge :: proc(cat: ^Catalog, e: ^Effects, body: json.Value, catch: Catch, plpgsql: bool) {
	schema, table, only := range_of(field(body, "relation"))
	for item in as_list(field(body, "mergeWhenClauses")) {
		_, clause := node(item)
		w := Effect_Write{schema = schema, table = table, only = only, catch = catch}
		switch text_of(clause, "commandType") {
		case "CMD_UPDATE":
			w.event = TRIGGER_UPDATE
			w.columns, w.values = set_list(cat, field(clause, "targetList"), plpgsql)
		case "CMD_DELETE":
			w.event = TRIGGER_DELETE
		case "CMD_INSERT":
			w.event, w.only = TRIGGER_INSERT, false
			columns := make([dynamic]string)
			for target in as_list(field(clause, "targetList")) {
				_, res := node(target)
				append(&columns, text_of(res, "name"))
			}
			values := make([dynamic]Nullness)
			for value in as_list(field(clause, "values")) {
				n := nullness(cat, value, plpgsql)
				if kind, _ := node(value); kind == "SetToDefault" do n = Nullness{maybe = true}
				append(&values, n)
			}
			w.columns, w.values = columns[:], values[:]
		case:
			continue
		}
		append(&e.writes, w)
	}
}

@(private = "file")
merge_nullness :: proc(x, y: Nullness) -> Nullness {
	if x.maybe || y.maybe do return Nullness{maybe = true}
	needs := make([dynamic]string)
	append(&needs, ..x.needs)
	for each in y.needs do if !slice.contains(needs[:], each) do append(&needs, each)
	return Nullness{needs = needs[:]}
}

// Whether a value a trigger or a function writes is never NULL, by what it's made of: literals, `new.c` and `old.c` (where `c` isn't NULL, which
// only an `after` trigger can count on, so it's left to `needs`), PL/pgSQL's `tg_op` and the like, the clock, and `||`, `+`, `-`, `*`, casts and
// the functions that keep a NULL out of what isn't. Anything else may be NULL, a value from a `select` among it, `current_schema` where no
// schema on the path is there, and `date(...)` or SQLite's `datetime(...)` of what isn't a time.
nullness :: proc(cat: ^Catalog, v: json.Value, plpgsql: bool) -> Nullness {
	MAYBE :: Nullness{maybe = true}
	KEEP_NULL_OUT :: []string{"lower", "upper", "btrim", "ltrim", "rtrim", "trim", "abs", "length", "char_length", "octet_length", "md5", "concat"}
	CLOCK :: []string{"now", "clock_timestamp", "statement_timestamp", "transaction_timestamp", "datetime", "date", "time", "julianday", "unixepoch"}
	kind, body := node(v)
	switch kind {
	case "A_Const":
		return flag_of(body, "isnull") ? MAYBE : {}
	case "SQLValueFunction":
		return text_of(body, "op") == "SVFOP_CURRENT_SCHEMA" ? MAYBE : {}
	case "ColumnRef":
		names := names_of(field(body, "fields"))
		if len(names) == 2 && (names[0] == "new" || names[0] == "old") do return Nullness{needs = slice.clone([]string{fmt.aprintf("%s.%s", names[0], names[1])})}
		if len(names) == 1 && plpgsql {
			switch names[0] {
			case "tg_op", "tg_table_name", "tg_name", "tg_when", "tg_level", "tg_table_schema", "tg_relname": return {}
			}
		}
		return MAYBE
	case "TypeCast", "CollateClause":
		return nullness(cat, field(body, "arg"), plpgsql)
	case "CoalesceExpr":
		for arg in as_list(field(body, "args")) do if n := nullness(cat, arg, plpgsql); !n.maybe && len(n.needs) == 0 do return {}
		return MAYBE
	case "A_Expr":
		if text_of(body, "kind") != "AEXPR_OP" || !slice.contains([]string{"||", "+", "-", "*"}, oper_name(field(body, "name"))) do return MAYBE
		left := has(body, "lexpr") ? nullness(cat, field(body, "lexpr"), plpgsql) : Nullness{}
		return merge_nullness(left, nullness(cat, field(body, "rexpr"), plpgsql))
	case "FuncCall":
		schema, name := last_name(field(body, "funcname"))
		if schema != "" && schema != "pg_catalog" do return MAYBE
		declared := cat.funcs[name] // ranging over the lookup itself crashes when the key is missing
		for f in declared do if f.user do return MAYBE
		if slice.contains(CLOCK, name) {
			// PostgreSQL's `now()` and SQLite's `datetime()`, with nothing given, and SQLite's `datetime('now')`: the time it is. Given anything
			// else, each is NULL for a NULL or for what isn't a time.
			args := as_list(field(body, "args"))
			if len(args) == 0 do return {}
			if len(args) > 1 || cat.dialect != .SQLite do return MAYBE
			k, constant := node(args[0])
			if k != "A_Const" || text_of(field(constant, "sval"), "sval") != "now" do return MAYBE
			return {}
		}
		if !slice.contains(KEEP_NULL_OUT, name) do return MAYBE
		out: Nullness
		for arg in as_list(field(body, "args")) do out = merge_nullness(out, nullness(cat, arg, plpgsql))
		return out
	}
	return MAYBE
}

// A literal string, as `'23505'` is in `errcode = '23505'`: what an option of a `raise` says, if it's written out.
@(private = "file")
literal_text :: proc(cat: ^Catalog, e: ^Effects, expr: json.Value, catch: Catch) -> (text: string, ok: bool) {
	stmts := expression_statements(cat, e, expr, catch)
	if len(stmts) != 1 do return "", false
	kind, select := node(stmts[0])
	if kind != "SelectStmt" do return "", false
	targets := as_list(field(select, "targetList"))
	if len(targets) != 1 || has(select, "fromClause") do return "", false
	_, target := node(targets[0])
	value := field(target, "val")
	for {
		k, inner := node(value)
		if k != "TypeCast" do break
		value = field(inner, "arg")
	}
	k, constant := node(value)
	if k != "A_Const" || !has(constant, "sval") do return "", false
	return text_of(field(constant, "sval"), "sval"), true
}

// A PL/pgSQL expression's text, parsed in its mode, as libpg_query reads an assignment or a condition, and walked for the functions it calls and
// what it writes. One that can't be read is unknown.
@(private = "file")
expression_statements :: proc(cat: ^Catalog, e: ^Effects, expr: json.Value, catch: Catch) -> []json.Value {
	_, inner := node(expr)
	query := text_of(inner, "query")
	stmts, ok := parse_mode(query, int(int_of(inner, "parseMode", 0)))
	if !ok {
		set_unknown(e, fmt.aprintf("`%s` can't be read", query))
		return nil
	}
	return stmts
}

// A PL/pgSQL function, read with libpg_query's PL/pgSQL parser. It's only given a `create function` the compiler writes, with the function's
// parameters by name, and checked first: the parser stops the process on some other shapes (see `parse_plpgsql`).
@(private = "file")
plpgsql_effects :: proc(cat: ^Catalog, e: ^Effects, fn: ^Func) {
	d := fn.declared
	tree, ok := parse_plpgsql(plpgsql_function_text(fn))
	if !ok {
		set_unknown(e, fmt.aprintf("the body of `%s` can't be read", fn.name))
		return
	}
	functions := as_list(tree)
	if len(functions) != 1 {
		set_unknown(e, fmt.aprintf("the body of `%s` can't be read", fn.name))
		return
	}
	kind, function := node(functions[0])
	if kind != "PLpgSQL_function" {
		set_unknown(e, fmt.aprintf("the body of `%s` can't be read", fn.name))
		return
	}
	w := Plpgsql_Walk{cat = cat, e = e, datums = as_list(field(function, "datums")), new_varno = -1, old_varno = -1, trigger = d.trigger}
	if d.trigger {
		w.new_varno, w.old_varno = int(int_of(function, "new_varno", 0)), int(int_of(function, "old_varno", 0))
	}
	// A variable's default is an expression too, as `declare n int := add_email(new.email)`. One of a domain is held to its checks, when it's
	// given a value and when it starts as NULL.
	for datum in w.datums {
		plpgsql_walk(&w, datum, {}, 0)
		if kind, var := node(datum); kind == "PLpgSQL_var" {
			_, datatype := node(field(var, "datatype"))
			if name := declared_type(text_of(datatype, "typname")); name != "" do domain_raises(cat, e, name, {})
		}
	}
	plpgsql_walk(&w, field(function, "action"), {}, 0)
}

// The type a PL/pgSQL variable is declared with, as `posint`, `public.posint` or `posint[]`, by its name: what the parser keeps is the text.
@(private = "file")
declared_type :: proc(typname: string) -> string {
	if typname == "" do return ""
	stmts, err := parse(fmt.tprintf("select null::%s", typname))
	if err != nil || len(stmts) != 1 do return ""
	_, select := node(stmts[0])
	targets := as_list(field(select, "targetList"))
	if len(targets) != 1 do return ""
	_, target := node(targets[0])
	kind, value := node(field(target, "val"))
	if kind != "TypeCast" do return ""
	_, name := last_name(field(field(value, "typeName"), "names"))
	return name
}

// The `create function` text for the PL/pgSQL parser: the function's name, its parameters by mode and name, as each is a variable in its body, and
// whether it returns a set or a trigger, which the parser asks. Their types don't matter to it.
@(private = "file")
plpgsql_function_text :: proc(fn: ^Func) -> string {
	d := fn.declared
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "create function f(")
	table := make([dynamic]string, context.temp_allocator)
	written := 0
	for item in as_list(d.parameters) {
		_, param := node(item)
		name := text_of(param, "name")
		mode := text_of(param, "mode")
		if mode == "FUNC_PARAM_TABLE" {
			append(&table, name)
			continue
		}
		if written > 0 do strings.write_string(&b, ", ")
		written += 1
		switch mode {
		case "FUNC_PARAM_OUT": strings.write_string(&b, "out ")
		case "FUNC_PARAM_INOUT": strings.write_string(&b, "inout ")
		case "FUNC_PARAM_VARIADIC": strings.write_string(&b, "variadic ")
		}
		if name != "" do fmt.sbprintf(&b, "%s ", ident(name))
		strings.write_string(&b, "text")
	}
	strings.write_string(&b, ") returns ")
	switch {
	case d.trigger: strings.write_string(&b, "trigger")
	case len(table) > 0:
		strings.write_string(&b, "table (")
		for name, i in table do fmt.sbprintf(&b, "%s%s text", i > 0 ? ", " : "", ident(name))
		strings.write_string(&b, ")")
	case flag_of(d.returns, "setof"): strings.write_string(&b, "setof text")
	case: strings.write_string(&b, "text")
	}
	strings.write_string(&b, " language plpgsql as ")
	// A dollar tag that isn't in the body.
	tag := "$sloppy$"
	for n := 0; strings.contains(d.body, tag); n += 1 do tag = fmt.tprintf("$sloppy%d$", n)
	fmt.sbprintf(&b, "%s%s%s", tag, d.body, tag)
	return strings.to_string(b)
}

@(private = "file")
Plpgsql_Walk :: struct {
	cat:       ^Catalog,
	e:         ^Effects,
	datums:    []json.Value,
	new_varno, old_varno: int,
	trigger:   bool,
}

// What a datum is: `new`, `old`, a field of one, as `new.slug`, or something else.
@(private = "file")
datum_column :: proc(w: ^Plpgsql_Walk, varno: int) -> (is_new: bool, column: string) {
	if varno < 0 || varno >= len(w.datums) do return false, ""
	if varno == w.new_varno do return true, ""
	kind, datum := node(w.datums[varno])
	if kind == "PLpgSQL_recfield" && int(int_of(datum, "recparentno", -1)) == w.new_varno && w.new_varno >= 0 do return true, text_of(datum, "fieldname")
	return false, ""
}

// What an `into` sets in `new`: from a select, which can give no row, any of it may be NULL.
@(private = "file")
into_new :: proc(w: ^Plpgsql_Walk, target: json.Value) {
	if !w.trigger || target == nil do return
	kind, body := node(target)
	switch kind {
	case "PLpgSQL_rec":
		if int(int_of(body, "dno", -1)) == w.new_varno do append(&w.e.sets, Effect_Set{column = "", value = {maybe = true}})
	case "PLpgSQL_row":
		for item in as_list(field(body, "fields")) {
			if is_new, column := datum_column(w, int(int_of(item, "varno", 0))); is_new do append(&w.e.sets, Effect_Set{column = column, value = {maybe = true}})
		}
	case "PLpgSQL_recfield", "PLpgSQL_var":
		// One datum alone is given by its number, which the statement doesn't have.
	}
}

@(private = "file")
plpgsql_walk :: proc(w: ^Plpgsql_Walk, v: json.Value, catch: Catch, depth: int) {
	if depth > 400 {
		set_unknown(w.e, "a function is too deep to read")
		return
	}
	#partial switch x in v {
	case json.Array:
		for item in x do plpgsql_walk(w, item, catch, depth + 1)
		return
	case json.Object:
	case:
		return
	}
	kind, body := node(v)
	if kind == "" {
		// A plain object inside a node, as a row's fields are.
		for _, value in v.(json.Object) do plpgsql_walk(w, value, catch, depth + 1)
		return
	}
	switch kind {
	case "PLpgSQL_expr":
		stmts := expression_statements(w.cat, w.e, v, catch)
		for stmt in stmts do sql_effects(w.cat, w.e, stmt, catch, true)
		return
	case "PLpgSQL_var", "PLpgSQL_rec", "PLpgSQL_row", "PLpgSQL_recfield", "PLpgSQL_type", "PLpgSQL_condition", "PLpgSQL_diag_item":
	case "PLpgSQL_stmt_block":
		plpgsql_block(w, body, catch, depth)
		return
	case "PLpgSQL_stmt_assign":
		plpgsql_assign(w, body, catch)
	case "PLpgSQL_stmt_execsql":
		if flag_of(body, "into") do into_new(w, field(body, "target"))
	case "PLpgSQL_stmt_fetch", "PLpgSQL_stmt_fors", "PLpgSQL_stmt_forc", "PLpgSQL_stmt_call":
		into_new(w, field(body, "target"))
		into_new(w, field(body, "var"))
	case "PLpgSQL_stmt_foreach_a", "PLpgSQL_stmt_fori":
		if is_new, column := datum_column(w, int(int_of(body, "varno", 0))); is_new do append(&w.e.sets, Effect_Set{column = column, value = {maybe = true}})
	case "PLpgSQL_stmt_getdiag":
		// `get diagnostics new.slug = pg_context` sets a column of the row.
		for item in as_list(field(body, "diag_items")) {
			_, diag := node(item)
			if !w.trigger do break
			if is_new, column := datum_column(w, int(int_of(diag, "target", -1))); is_new do append(&w.e.sets, Effect_Set{column = column, value = {maybe = true}})
		}
	case "PLpgSQL_stmt_raise":
		plpgsql_raise(w, body, catch)
	case "PLpgSQL_stmt_return":
		if w.trigger do plpgsql_return(w, body, catch)
	case "PLpgSQL_stmt_dynexecute", "PLpgSQL_stmt_dynfors":
		set_unknown(w.e, "it runs `execute`, whose SQL is made when it runs")
	case "PLpgSQL_stmt_open":
		if has(body, "dynquery") do set_unknown(w.e, "it opens a cursor with `execute`, whose SQL is made when it runs")
	case "PLpgSQL_stmt_return_query":
		if has(body, "dynquery") do set_unknown(w.e, "it runs `return query execute`, whose SQL is made when it runs")
	case "PLpgSQL_stmt_if", "PLpgSQL_if_elsif", "PLpgSQL_stmt_case", "PLpgSQL_case_when", "PLpgSQL_stmt_loop", "PLpgSQL_stmt_while", "PLpgSQL_stmt_exit", "PLpgSQL_stmt_return_next", "PLpgSQL_stmt_assert", "PLpgSQL_stmt_perform", "PLpgSQL_stmt_close", "PLpgSQL_stmt_commit", "PLpgSQL_stmt_rollback", "PLpgSQL_raise_option":
	case:
		set_unknown(w.e, fmt.aprintf("it has `%s`, which the compiler doesn't follow", kind))
		return
	}
	for _, value in body.(json.Object) do plpgsql_walk(w, value, catch, depth + 1)
}

// A block's body is walked with what its handlers catch taken out, and the handlers with what's around the block. A handler that re-raises
// with a bare `raise;` takes nothing out, as what it caught goes on as it was.
@(private = "file")
plpgsql_block :: proc(w: ^Plpgsql_Walk, body: json.Value, catch: Catch, depth: int) {
	inner := catch
	handlers := as_list(field(field(field(body, "exceptions"), "PLpgSQL_exception_block"), "exc_list"))
	for item in handlers {
		_, handler := node(item)
		if reraises(field(handler, "action"), 0) do continue
		for condition in as_list(field(handler, "conditions")) {
			_, c := node(condition)
			inner += caught_by(text_of(c, "condname"))
		}
	}
	plpgsql_walk(w, field(body, "body"), inner, depth + 1)
	for item in handlers {
		_, handler := node(item)
		plpgsql_walk(w, field(handler, "action"), catch, depth + 1)
	}
}

// Whether a handler's statements have a bare `raise;`, which re-raises what it caught. One in a block inside it does too, as the block has caught
// nothing in its body; one in that block's own handler re-raises what that caught, which is counted as this one's too.
@(private = "file")
reraises :: proc(v: json.Value, depth: int) -> bool {
	if depth > 400 do return true
	#partial switch x in v {
	case json.Array:
		for item in x do if reraises(item, depth + 1) do return true
	case json.Object:
		kind, body := node(v)
		if kind == "PLpgSQL_stmt_raise" && !has(body, "condname") && !has(body, "message") && !has(body, "options") do return true
		for _, value in x do if reraises(value, depth + 1) do return true
	}
	return false
}

// `new.col := ...`, `new := ...`.
@(private = "file")
plpgsql_assign :: proc(w: ^Plpgsql_Walk, body: json.Value, catch: Catch) {
	if !w.trigger do return
	is_new, column := datum_column(w, int(int_of(body, "varno", 0)))
	if !is_new do return
	stmts := expression_statements(w.cat, w.e, field(body, "expr"), catch)
	value := Nullness{maybe = true}
	if len(stmts) == 1 {
		if kind, assign := node(stmts[0]); kind == "PLAssignStmt" {
			targets := as_list(field(field(assign, "val"), "targetList"))
			if len(targets) == 1 && !has(field(assign, "val"), "fromClause") {
				_, target := node(targets[0])
				value = nullness(w.cat, field(target, "val"), true)
			}
			// `new.slug[1] := ...` sets part of it.
			if column == "" && len(as_list(field(assign, "indirection"))) > 0 do column, value = "", Nullness{maybe = true}
		}
	}
	if column == "" {
		// `new := null` skips the row; `new := row(...)` sets every column.
		append(&w.e.sets, Effect_Set{column = "", value = value})
		if value.maybe do w.e.skips = TRIGGER_INSERT | TRIGGER_UPDATE | TRIGGER_DELETE
		return
	}
	append(&w.e.sets, Effect_Set{column = column, value = value})
}

// A row trigger's `return`: `null` skips the row, `old` an insert's, where it's NULL, and `new` a delete's. Anything else is a row of its own,
// which can be NULL.
@(private = "file")
plpgsql_return :: proc(w: ^Plpgsql_Walk, body: json.Value, catch: Catch) {
	expr := field(body, "expr")
	if expr == nil do return // falling off the end, which is an error in a trigger
	_, inner := node(expr)
	switch strings.to_lower(strings.trim_space(text_of(inner, "query")), context.temp_allocator) {
	case "new":
		w.e.skips |= TRIGGER_DELETE
	case "old":
		w.e.skips |= TRIGGER_INSERT
		append(&w.e.sets, Effect_Set{column = "", value = {maybe = true}, update_only = true})
	case "null":
		w.e.skips = TRIGGER_INSERT | TRIGGER_UPDATE | TRIGGER_DELETE
	case:
		w.e.skips = TRIGGER_INSERT | TRIGGER_UPDATE | TRIGGER_DELETE
		append(&w.e.sets, Effect_Set{column = "", value = {maybe = true}})
	}
}

// A `raise` at the level of an error: its SQLSTATE, from the condition it names or its `errcode`, and its `constraint`. A violation's adds that
// kind with that name; another is a refusal, which a program gets as a `DbError`. One whose code isn't written out is unknown.
@(private = "file")
plpgsql_raise :: proc(w: ^Plpgsql_Walk, body: json.Value, catch: Catch) {
	ERROR :: 21
	if int_of(body, "elog_level", 0) < ERROR do return
	condition := text_of(body, "condname")
	if condition == "" && !has(body, "message") && !has(body, "options") do return // `raise;`, which the handler around it is for
	state := condition != "" ? state_of_condition(condition) : ""
	name, message := "", text_of(body, "message")
	name_known := true
	for item in as_list(field(body, "options")) {
		_, option := node(item)
		ERRCODE :: 0
		MESSAGE :: 1
		CONSTRAINT :: 5
		expr := field(option, "expr")
		switch int_of(option, "opt_type", 0) {
		case ERRCODE:
			text, ok := literal_text(w.cat, w.e, expr, catch)
			if !ok {
				set_unknown(w.e, "it raises an error whose `errcode` is worked out when it runs")
				return
			}
			state = state_of_condition(text)
		case CONSTRAINT:
			text, ok := literal_text(w.cat, w.e, expr, catch)
			if ok do name = text
			else do name_known = false
		case MESSAGE:
			if text, ok := literal_text(w.cat, w.e, expr, catch); ok do message = text
		}
	}
	if state == "" do state = "P0001"
	kind, violation := violation_of_state(state)
	if !violation {
		append(&w.e.refusals, message != "" ? fmt.aprintf("%s: %s", state, message) : state)
		return
	}
	if !name_known do append(&w.e.refusals, fmt.aprintf("%s, with a `constraint` worked out when it runs", state))
	append(&w.e.raises, Effect_Raise{kind, name, catch})
}

// SQLite's `raise(...)` in a trigger's statements: `ignore` skips the row in a `before` trigger, and the rest refuse the statement, which a
// program gets as a `DbError` with state `SQ1811`.
sqlite_raises :: proc(e: ^Effects, v: json.Value, before: bool, depth: int) {
	if depth > 400 do return
	#partial switch x in v {
	case json.Array:
		for item in x do sqlite_raises(e, item, before, depth + 1)
	case json.Object:
		for key, value in x {
			if key == "FuncCall" {
				if _, name := last_name(field(value, "funcname")); name == "raise" {
					args := as_list(field(value, "args"))
					action := ""
					if len(args) > 0 {
						if kind, ref := node(args[0]); kind == "ColumnRef" do action = strings.to_lower(strings.join(names_of(field(ref, "fields")), ".", context.temp_allocator), context.temp_allocator)
					}
					switch action {
					case "ignore":
						if before do e.skips = TRIGGER_INSERT | TRIGGER_UPDATE | TRIGGER_DELETE
					case:
						message := ""
						if len(args) > 1 {
							if kind, c := node(args[1]); kind == "A_Const" do message = text_of(field(c, "sval"), "sval")
						}
						append(&e.refusals, message != "" ? fmt.aprintf("SQ1811: %s", message) : "SQ1811")
					}
				}
			}
			sqlite_raises(e, value, before, depth + 1)
		}
	}
}
