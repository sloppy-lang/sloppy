/*
Runs the analyzer over queries, for compare.py. Usage: infer SCHEMA.sql [SCHEMA.sql...] < queries
Queries are separated by NUL bytes, and each answer is one line of JSON.
*/
package main

import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:time"

import sql ".."

main :: proc() {
	started := time.tick_now()
	use_sqlite := len(os.args) > 1 && os.args[1] == "--sqlite"
	cat := sql.load_builtin(use_sqlite ? .SQLite : .Postgres)
	engine: ^sql.Sqlite
	if use_sqlite do engine = sql.sqlite_open()
	loaded := time.tick_since(started)
	schema_errors := make([dynamic]string)
	for path in os.args[use_sqlite ? 2 : 1:] {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.eprintfln("can't read %s", path)
			os.exit(2)
		}
		if use_sqlite {
			if e, failed := sql.sqlite_apply(engine, string(data)).?; failed do append(&schema_errors, e.message)
			continue
		}
		for e in sql.apply_schema(cat, string(data)) do append(&schema_errors, e.message)
	}
	if use_sqlite do sql.sqlite_fill_catalog(engine, cat)
	input, read_err := os.read_entire_file(os.stdin, context.allocator)
	if read_err != nil do os.exit(2)

	analyzed := time.tick_now()
	count := 0
	for query in strings.split(string(input), "\x00") {
		if strings.trim_space(query) == "" {
			fmt.println(`{"empty":true}`)
			continue
		}
		result: sql.Analysis
		if use_sqlite {
			// As the compiler does it: SQLite first, and `$1` is `?1` to it.
			if sql.sqlite_is_utility(query) {
				result = sql.Analysis{kind = .Utility, cardinality = .Count}
			} else if _, failed := sql.sqlite_prepare(engine, numbered(query)); failed != nil {
				result = sql.Analysis{errors = []sql.Error{failed.?}}
			} else {
				result = sql.analyze(cat, query)
			}
		} else {
			result = sql.analyze(cat, query)
		}
		count += 1
		out := Output {
			kind        = fmt.aprint(result.kind),
			cardinality = fmt.aprint(result.cardinality),
		}
		for column in result.columns {
			append(&out.columns, Out_Col{column.name, column.type, sql.base_of(cat, column.type), column.nullable, column.origin})
		}
		for param in result.params {
			append(&out.params, Out_Param{param.type, sql.base_of(cat, param.type), param.nullable, param.origin})
		}
		for v in result.violations {
			append(&out.violations, fmt.aprintf("%v:%s", v.kind, v.name))
		}
		for e in result.errors {
			append(&out.errors, Out_Err{e.offset, e.message, e.help})
		}
		bytes, _ := json.marshal(out)
		fmt.println(string(bytes))
	}
	fmt.eprintfln(`{{"catalog_ms":%f,"analyze_ms":%f,"queries":%d,"schema_errors":%d}}`, time.duration_milliseconds(loaded), time.duration_milliseconds(time.tick_since(analyzed)), count, len(schema_errors))
	for e in schema_errors do fmt.eprintln("schema:", e)
}

// `$1` as `?1`, outside strings and comments, without moving anything.
numbered :: proc(query: string) -> string {
	out := transmute([]u8)strings.clone(query)
	i := 0
	for i < len(out) {
		switch {
		case out[i] == '\'':
			i += 1
			for i < len(out) && out[i] != '\'' do i += 1
			i += 1
		case out[i] == '$' && i + 1 < len(out) && out[i + 1] >= '0' && out[i + 1] <= '9':
			out[i] = '?'
			i += 1
		case:
			i += 1
		}
	}
	return string(out)
}

Out_Col :: struct {
	name, type, base: string,
	nullable:         bool,
	origin:           string,
}

Out_Param :: struct {
	type, base: string,
	nullable:   bool,
	origin:     string,
}

Out_Err :: struct {
	offset:        int,
	message, help: string,
}

Output :: struct {
	kind, cardinality: string,
	columns:           [dynamic]Out_Col,
	params:            [dynamic]Out_Param,
	violations:        [dynamic]string,
	errors:            [dynamic]Out_Err,
}
