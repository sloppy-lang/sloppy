package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"

// What people coming from another language write first, and exactly what to write here instead. Every entry fires on one exact word that has already
// failed to mean anything, so it can't turn a right program into a wrong one, and a wrong guess only costs a sentence. `tests/habits` holds the programs.
// Syntax habits are in the parser, next to where each would be read.

// When a name isn't close to anything: where to look, rather than guessing at another.
NOTHING_BY_THAT_NAME :: "`sloppy doc` lists what's always there and in the standard libraries, and `sloppy doc NAME` shows one."

// For a name that isn't there: `null`, `spawn`, `println`.
name_habit :: proc(name: string) -> string {
	switch name {
	case "null", "nil", "undefined", "NULL", "Null", "Nil", "none":
		return "Write `None`, in a type written `T?`."
	case "True":
		return "Write `true`."
	case "False":
		return "Write `false`."
	case "this":
		return "Write `self`, in a method declared as `fn Type.name(self)`."
	case "println", "printf", "puts", "echo", "console", "log", "System", "fmt":
		return "Write `print(\"text\")`, which ends the line. `stdout.write` doesn't, and `stderr.print` is for errors: both come with `import std/io`."
	case "len", "length", "size", "count":
		return "It's a field of the value: `x.length`, on strings, lists, maps and sets."
	case "str", "String", "toString":
		return "Text from a value is `\"${x}\"`."
	case "parseInt", "atoi", "Number", "Int":
		return "Write `text.toInt()`, which gives an `int?`."
	case "parseFloat", "atof", "Float":
		return "Write `text.toFloat()`, which gives a `float?`."
	case "spawn", "thread", "Thread", "async", "await", "go", "task", "Task", "tasks", "Tasks", "Future", "Promise", "parallel", "all", "fork", "launch", "join", "wait", "Worker", "Pool", "concurrent", "sync", "Sync", "Group", "Mutex", "Lock":
		return "Tasks run in a scope, which waits for them at its end: `scope s { s.spawn(() => work()) }`. `Channel.bounded(n)` passes values between them."
	case "chan", "channel", "queue", "Queue":
		return "Write `Channel.bounded(10)`, with `.send`, `.recv` and `.close`."
	case "args", "argv", "ARGV":
		return "The command line is a parameter: `fn main(args: List<string>)`."
	case "os", "sys", "process", "std", "io", "Process", "File", "open", "fopen":
		return "Files are `fs`, with `import std/fs`, and the environment is `env`, with `import std/env`. `stdin`, `stdout` and `stderr` come with `import std/io`, and `exit` needs no import. `sloppy doc fs` shows what each has."
	case "readFile", "read_file", "readText", "read_text", "read":
		return "Write `fs.readText(path)`, with `import std/fs`, which gives a `Result<string>`."
	case "writeFile", "write_file", "writeText", "write_text", "write":
		return "Write `fs.writeText(path, text)`, with `import std/fs`, which gives a `Result<void>`."
	case "getenv":
		return "Write `env.get(\"NAME\")`, with `import std/env`, which gives a `string?`."
	case "range":
		return "Write `for i in 0..n { ... }`, which stops before `n`."
	case "HashMap", "Dict", "dict", "map", "Object":
		return "Write `Map.empty().put(key, value)`, or `MutMap.empty()` for one that changes in place. Both come with `import std/collections`."
	case "HashSet", "set":
		return "Write `Set.empty().add(item)`, or `MutSet.empty()` for one that changes in place. Both come with `import std/collections`."
	case "Array", "Vec", "ArrayList", "array", "list", "vec":
		return "Write `[1, 2, 3]`, or `MutList.empty()` for one that changes in place."
	case "switch", "when":
		return "Write `match x { pattern => value, _ => other }`."
	case "throw", "raise":
		return "Errors are values: `return Err(Error(\"why\"))`. For a bug, `panic(\"why\")`."
	case "Exception":
		return "An error is `Error(\"why\")`, returned as `Err(...)`."
	case "typeof", "instanceof":
		return "Ask with a pattern: `x is .Draft`, or take it apart with `match`."
	case "sum":
		return "Write `xs.fold(0, (total, x) => total + x)`."
	case "max", "min":
		return fmt.tprintf("Write `a.%s(b)`.", name)
	case "Naming":
		return NAMING_IS_CASING
	case "withTimeout":
		return "It comes with `import std/resilience { withTimeout }`."
	}
	if now := prelude_renamed(name); now != "" do return renamed_help(now)
	return ""
}

// For `console.log(x)`, whose name isn't there: `log` has a `console`, but it's a sink for `log.setup`, so the habit is what was meant.
// `text` is what's being checked, and `end` where the name ends.
member_habit :: proc(name, text: string, end: int) -> string {
	if name != "console" || end >= len(text) || text[end] != '.' do return ""
	member := text[end + 1:]
	for c, i in member {
		if !(c >= 'a' && c <= 'z') {
			member = member[:i]
			break
		}
	}
	switch member {
	case "log", "info", "debug":
		return "Write `print(\"text\")`, which ends the line. `stderr.print`, with `import std/io { stderr }`, is for errors."
	case "error", "warn":
		return "Write `stderr.print(\"text\")`, with `import std/io { stderr }`, which ends the line on standard error. `print` is for standard output."
	}
	return ""
}

// `re.replace(text, "$1")`, as most languages have it. Here a template is checked against its pattern first, so replacing can't go wrong. `e` is the
// call, if it is one, so the help can use what it was given.
regex_replace_habit :: proc(t: ^Type, name: string, e: ^Expr) -> string {
	if name != "replace" && name != "replaceFirst" do return ""
	if t.kind != .Named || t.info.name != "Regex" || t.info.pkg == nil || t.info.pkg.lib == nil || t.info.pkg.path != "regex" do return ""
	re, text, template := "re", "text", "\"$1\""
	literal := true
	if call, is_call := e.v.(Call); is_call {
		if field, is_field := call.callee.v.(Field_Expr); is_field do re = written(field.base, re)
		if len(call.args) == 2 {
			text = written(call.args[0].value, text)
			template = written(call.args[1].value, template)
			lit, is_lit := call.args[1].value.v.(String_Lit)
			literal = is_lit && len(lit.parts) == 0
		}
	}
	help := fmt.tprintf("Make the replacement first: `%s.replacement(%s)` gives a `Result` that says what's wrong with the template, and then `.%s(%s)` on what it holds.", re, template, name, text)
	if !literal do return help
	return fmt.tprintf("%s With the pattern written out too, `regex.rewrite(.{{ pattern: ..., to: %s }})` is checked when the program is built, and has no `Result`.", help, template)
}

// The one word that could have been meant, when there's only one.
one_word_answer :: proc(name: string) -> string {
	switch name {
	case "null", "nil", "undefined", "NULL", "Null", "Nil", "none":
		return "None"
	case "True":
		return "true"
	case "False":
		return "false"
	case "this":
		return "self"
	}
	return prelude_renamed(name)
}

one_type_answer :: proc(name: string) -> string {
	switch name {
	case "Int", "Integer", "long", "Long", "integer":
		return "int"
	case "Int64", "int64":
		return "i64"
	case "double", "Double", "Float", "f64", "Float64", "float64":
		return "float"
	case "boolean", "Boolean", "Bool":
		return "bool"
	case "Entry":
		return "MapEntry"
	case "String", "str":
		return "string"
	case "char", "Character":
		return "Char"
	case "Num":
		return "Arithmetic"
	}
	return prelude_renamed(name)
}

// For a type that isn't there: `number`, `Vec`, `any`.
type_habit :: proc(name: string) -> string {
	switch name {
	case "Int64", "int64":
		return "Write `i64`, or `int`, which is what most things take."
	case "number", "Number", "Int", "Integer", "long", "Long", "usize", "isize", "integer":
		return name == "number" || name == "Number" ? "Write `int` or `float`." : "Write `int`, which is 64 bits."
	case "double", "Double", "Float", "f64", "Float64", "float64", "real":
		return "Write `float`, which is 64 bits."
	case "boolean", "Boolean", "Bool":
		return "Write `bool`."
	case "String", "str", "str_t", "text", "Text", "&str":
		return "Write `string`."
	case "char", "rune", "Rune", "Character":
		return "Write `Char`."
	case "byte", "Byte":
		return "Write `u8`, or `Bytes` for many of them."
	case "Array", "Vec", "ArrayList", "array", "list", "vec", "Sequence", "Seq":
		return "Write `List<T>`, or `MutList<T>` for one that changes in place."
	case "HashMap", "Dict", "dict", "Object", "Record", "map", "Dictionary":
		return "Write `Map<K, V>`, or `MutMap<K, V>` for one that changes in place. Both come with `import std/collections`."
	case "HashSet", "set":
		return "Write `Set<T>`, or `MutSet<T>` for one that changes in place. Both come with `import std/collections`."
	case "Entry":
		return "It's `MapEntry` now, with `import std/collections { MapEntry }`."
	case "Optional", "Maybe", "Nullable", "option":
		return "Write `T?`."
	case "result":
		return "Write `Result<T>`, or `Result<T, E>` to say which error."
	case "Void", "Unit", "unit", "None", "null", "undefined", "nil":
		return "Leave out the return type for a function that returns nothing, or write `Result<void>` for a `Result` with nothing in it."
	case "any", "Any", "unknown", "dynamic", "object", "interface{}":
		return "Write the type, a generic `<T>` on the function, or a union: `type U = A | B`. Sloppy has no type for anything at all."
	case "Exception", "Throwable":
		return "Write `Error`, returned in a `Result<T>`."
	case "Promise", "Future", "Task":
		return "Return the value directly, since any function can block. Start tasks with `scope s { s.spawn(() => work()) }`."
	case "Num":
		return "Write `Arithmetic`, as in `<T: Arithmetic>`."
	case "TimeLimit":
		return "It's `resilience.TimedOut` now, with `import std/resilience`."
	case "Naming":
		return NAMING_IS_CASING
	}
	if now := prelude_renamed(name); now != "" do return renamed_help(now)
	return ""
}

// What the prelude called a type before, and what it's called now, as RENAMED has it for a library.
prelude_renamed :: proc(name: string) -> string {
	switch name {
	case "Template": return "StringTemplate"
	case "FileInfo": return "fs.Info"
	case "FileKind": return "fs.Kind"
	case "CopyProgress": return "fs.Progress"
	case "DiskSpace": return "fs.Space"
	}
	return ""
}

// `Naming` was in the prelude before it went to its own library.
NAMING_IS_CASING :: "How a format spells names is `Casing`, after `import std/format { Casing }`, and a format takes it as `casing:`."

// Words that mean the same thing in some language. A row is only used through a name that really exists on the type at hand, so this only ever points at something real.
@(private = "file")
SAME_MEANING := [][]string {
	{"length", "len", "size", "count", "getLength"},
	{"add", "push", "append", "pushBack", "put"},
	{"has", "contains", "includes", "containsKey", "exists"},
	{"upper", "toUpper", "toUpperCase", "uppercase", "to_uppercase", "upcase"},
	{"lower", "toLower", "toLowerCase", "lowercase", "to_lowercase", "downcase"},
	{"trim", "strip"},
	{"isWhitespace", "isSpace", "is_whitespace", "isspace"},
	{"caseFold", "foldCase", "casefold", "case_fold"},
	{"equalsIgnoringCase", "equalsIgnoreCase", "equalFold"},
	{"graphemes", "graphemeClusters", "grapheme_clusters"},
	{"startsWith", "hasPrefix", "starts_with", "startswith"},
	{"endsWith", "hasSuffix", "ends_with", "endswith"},
	{"stripPrefix", "trimPrefix", "cutPrefix", "removeprefix", "strip_prefix"},
	{"stripSuffix", "trimSuffix", "cutSuffix", "removesuffix", "strip_suffix"},
	{"slice", "substring", "substr", "sub"},
	{"toInt", "parseInt", "parse", "to_i", "to_int", "asInt", "int"},
	{"toFloat", "parseFloat", "to_f", "to_float", "asFloat", "float"},
	{"sortedBy", "sort", "sorted", "sortBy", "sorted_by"},
	{"reverse", "reversed"},
	{"isEmpty", "is_empty", "empty"},
	{"concat", "extend", "addAll", "plus"},
	{"put", "set", "insert", "with", "assoc"},
	{"readText", "read", "readFile", "read_file", "readToString", "read_to_string", "read_text", "readAll", "open"},
	{"writeText", "write", "writeFile", "write_file", "write_text"},
	{"forEach", "each", "for_each"},
	{"filter", "where", "select"},
	{"fold", "reduce", "inject", "foldLeft"},
	{"get", "at", "getOrNull", "elementAt", "lookup"},
	{"entries", "items", "pairs"},
	{"keys", "keySet"},
	{"expect", "unwrap", "getOrThrow"},
	{"fixed", "toFixed"},
	{"recv", "receive", "take"},
	{"send", "offer"},
	{"close", "shutdown"},
	{"spawn", "go", "run", "start", "launch", "task", "fork"},
	{"empty", "new", "create", "make", "init", "of"},
	{"bounded", "new", "make", "create", "open", "of", "unbounded"},
	{"map", "transform", "collect"},
	{"flatMap", "flat_map", "andThen", "bind"},
	{"listen", "serve", "start", "run"},
	{"message", "msg", "what"},
	{"eventStream", "sse", "serverSentEvents", "eventSource"},
	{"webSocket", "ws", "websocket", "socket"},
	{"page", "html", "render"},
}

// What the standard library called something before, and what it's called now: what it's in, the old name and the new. What it's in is a package, as `net`, or a
// type, as `fs`, `string` or `grpc.Status`, for a function, method or variant of it, or a parameter's type, as `RoundingMode`, for a parameter of that type. The
// error for the old name says the new one, and `sloppy fix` writes it. A new name that's somewhere else is written whole, as `bytes.toHex()`: the error says it, and
// `sloppy fix` writes it only when it's a name, as `Bytes.fromHex`, in place of the old name and its package. A new name in another
// library is written with it, as `format.PathForm`: the error says to add that import, and `sloppy fix` writes nothing.
RENAMED :: [][3]string {
	{"net", "Conn", "Connection"},
	{"crypto", "hex", "bytes.toHex()"},
	{"crypto", "base64", "bytes.toBase64()"},
	{"crypto", "base64url", "bytes.toBase64(url: true, padding: false)"},
	{"crypto", "base32", "bytes.toBase32()"},
	{"crypto", "fromHex", "Bytes.fromHex"},
	{"crypto", "fromBase64", "Bytes.fromBase64"},
	{"crypto", "fromBase64url", "Bytes.fromBase64(text, url: true)"},
	{"crypto", "fromBase32", "Bytes.fromBase32"},
	{"crypto", "BadEncoding", "Error"},
	{"crypto.Algorithm", "Es256", "ES256"},
	{"crypto.Algorithm", "Rs256", "RS256"},
	{"crypto.Algorithm", "Ps256", "PS256"},
	{"fs", "delete", "remove"},
	{"fs", "tempDir", "createTempDir"},
	{"fs", "tempFile", "createTempFile"},
	{"string", "removePrefix", "stripPrefix"},
	{"string", "removeSuffix", "stripSuffix"},
	{"RoundingMode", "mode", "rounding"},
	{"grpc.Status", "of", "fromCode"},
	{"grpc.Status", "number", "code"},
	{"fetch", "file", "formFile"},
	{"fetch", "field", "formField"},
	{"fetch", "fileBytes", "formBytes"},
	{"fetch", "Timeout", "TimedOut"},
	{"mail", "Timeout", "TimedOut"},
	{"xml.Shape", "write", "toElement"},
	{"xml.Shape", "read", "fromElement"},
	{"http", "HttpApp", "App"},
	{"http", "HttpLimits", "Limits"},
	{"http", "Http2App", "Http2"},
	{"http", "html", "rawHtml"},
	{"json", "Naming", "format.Casing"},
	{"xml", "Naming", "format.Casing"},
	{"json", "Decimals", "format.DecimalForm"},
	{"json", "Paths", "format.PathForm"},
	{"json", "Problem", "format.Problem"},
	{"json", "Problems", "format.Problems"},
	{"json", "ProblemIn", "format.ProblemIn"},
	{"json", "ProblemsIn", "format.ProblemsIn"},
	{"json", "FoundIn", "format.FoundIn"},
	{"json", "problemAt", "format.problemAt"},
	{"yaml", "Invalid", "format.Invalid"},
	{"yaml", "TooLarge", "format.TooLarge"},
	{"yaml", "Problem", "format.Invalid | format.TooLarge"},
	{"toml", "Invalid", "format.Invalid"},
	{"toml", "TooLarge", "format.TooLarge"},
	{"toml", "Problem", "format.Invalid | format.TooLarge"},
	{"xml", "Invalid", "format.Invalid"},
	{"xml", "TooLarge", "format.TooLarge"},
	{"xml", "Problem", "format.Invalid | format.TooLarge"},
	{"xsd", "Invalid", "Violations"},
	{"gzip", "Problem", "Failure"},
	{"zstd", "Problem", "Failure"},
	{"brotli", "Problem", "Failure"},
	{"archive", "Problem", "Failure"},
	{"collections", "Entry", "MapEntry"},
	{"sql", "Date", "DateText"},
	{"sql", "Time", "TimeText"},
	{"sql", "Timestamp", "TimestampText"},
	{"sql", "Interval", "IntervalText"},
	{"sql", "Json", "JsonText"},
}

renamed_to :: proc(pkg: ^Package, name: string) -> string {
	if pkg.lib == nil do return ""
	for row in RENAMED {
		if row[0] == pkg.path && row[1] == name do return row[2]
	}
	return ""
}

// The same, for something on a type: `fs.delete`, `text.removePrefix(p)`, `.Es256`.
renamed_member :: proc(info: ^Named_Info, name: string) -> string {
	// Only a built-in type's, the prelude's or a standard library's: a program's own `type fs = | remove | keep` isn't `fs`.
	if info == nil || info.pkg != nil && info.pkg.lib == nil && !info.is_prelude do return ""
	owner := info.pkg != nil && info.pkg.lib != nil && !info.is_prelude ? fmt.tprintf("%s.%s", info.pkg.path, info.name) : info.name
	for row in RENAMED {
		if row[0] == owner && row[1] == name do return row[2]
	}
	return ""
}

// What the error for an old name that's gone from its package says: where it is now, and for a method of `Bytes`, how text gets there.
renamed_help :: proc(now: string) -> string {
	if strings.has_prefix(now, "bytes.") do return fmt.tprintf("It's `%s` now, a method of `Bytes`. Text goes through `text.toBytes()` first.", now)
	if strings.has_prefix(now, "format.") do return fmt.tprintf("It's `%s` now, with `import std/format`.", now)
	return fmt.tprintf("It's `%s` now.", now)
}

// Whether a new name can be written in place of the old one: it's a name, perhaps with a type before it, and not a call.
is_plain_name :: proc(text: string) -> bool {
	for c in text do if !(c == '.' || c == '_' || ('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') || ('0' <= c && c <= '9')) do return false
	return text != ""
}

// The name on this type that means what `name` usually means elsewhere, if any.
same_meaning :: proc(name: string, names: []string) -> string {
	for row in SAME_MEANING {
		if !slice.contains(row, name) do continue
		for other in row {
			if other != name && slice.contains(names, other) do return other
		}
	}
	return ""
}

// What's there, for when the name asked for isn't close to anything: enough to go on with, and where to find the rest.
what_is_there :: proc(label: string, names: []string) -> string {
	if len(names) == 0 do return ""
	limit :: 16
	sorted := slice.clone(names, context.temp_allocator)
	slice.sort(sorted)
	shown := make([dynamic]string, context.temp_allocator)
	for name in sorted {
		if len(shown) == limit do break
		if is_internal_name(name) do continue
		if !slice.contains(shown[:], name) do append(&shown, name)
	}
	if len(shown) == 0 do return ""
	listed := strings.join(shown[:], "`, `", context.temp_allocator)
	if len(sorted) > limit do return fmt.tprintf("It has `%s` and more: `sloppy doc %s` lists them all.", listed, label)
	return fmt.tprintf("It has `%s`. `sloppy doc %s` says what they do.", listed, label)
}

// `1.seconds`, `5.minutes`: how to write it instead.
number_unit_habit :: proc(name, number: string) -> string {
	switch name {
	case "second", "seconds", "s", "sec", "secs":
		return fmt.tprintf("Numbers have no units. Write `Duration.seconds(%s)`.", number)
	case "ms", "millis", "millisecond", "milliseconds", "msec":
		return fmt.tprintf("Numbers have no units. Write `Duration.millis(%s)`.", number)
	case "minute", "minutes", "min", "mins":
		return fmt.tprintf("Numbers have no units. Write `Duration.minutes(%s)`.", number)
	case "hour", "hours", "h":
		return fmt.tprintf("Numbers have no units. Write `Duration.hours(%s)`.", number)
	}
	return ""
}
