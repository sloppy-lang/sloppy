package sloppy

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// A record, a union or a type of one value has one obvious way to be taken apart and rebuilt, so that's written out here as Sloppy, the way a
// person would. Each type gets `__marshal` and `__unmarshal`, checked like any other function, so a rule or a user's `of` runs because the code
// calls it. A record's and a union's plain writers and readers, and the tree they're written as, are templates in the prelude, which the code
// generator goes to directly: what's left here for them is a format's writer and reader, and a view's and a change's readers. A type gets them whether or not it says `: Marshal`, since being on the wire is automatic, like equality: where a value is written or
// read, the checker says whether what it's made of can be. A type that says so, and a type of one primitive, gets them here; the rest get them the
// first time code generation needs them, since making them for every record of every library was most of lowering's time. Either way a body is
// only checked once code generation reaches it, so a type that's never written or read costs nothing past its declarations. See
// `make_wire_methods` and `ready_wire_method`. An opaque type doesn't get them, since its package decides what can be seen of it and has to say
// what it is with `Marshal<string>`. A mutable one isn't on the wire yet.
lower_marshal :: proc(file: ^Source_File, ast: ^File_AST) {
	before := enter_phase(.Lower)
	defer enter_phase(before)
	// Nothing will be generated from this, and what was parsed may not hang together.
	if len(file.diagnostics) > 0 {
		if c.pkg != nil do c.pkg.unwired = true
		return
	}
	for d in ast.types {
		if d.is_generated && says_marshal(d) == nil do continue // a query's rows aren't for the wire, and a schema's enum, which says it is, goes as any union of names does
		if d.rule_message != "" && takes_what_is_on_the_wire(file, ast, d) {
			report(file, d.pos, d.end, fmt.tprintf("`%s` has an `else` and an `of` of its own, which both say what a client is told", d.name), "Say it in one of them. Its `of` is what decoding would ask.")
			continue
		}
		text := marshal_source(file, ast, d)
		if text != "" do parse_generated(file, strings.concatenate({text, describe_source(file, ast, d)}, context.temp_allocator), d.pos, d.end, ast)
	}
}

// What the type is on the wire, for callers that must say so with no value to look at. Generated beside the others, since it comes from the same place. Nothing calls it
// unless a program asks, and only what's reached gets as far as C.
@(private = "file")
describe_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) -> string {
	b := strings.builder_make(context.temp_allocator)
	self := self_source(d)
	fmt.sbprintf(&b, "fn %s.__describe(__t: __Types): __Shape {{\nlet __name = __nameOf<%s>()\nif __t.begin(__name) {{\n__t.define(__name, %s, ", d.name, self, quoted(comment_at(file.text, d.pos.offset)))
	says := says_marshal(d)
	wire: ^Type_Expr
	if says != nil {
		if name := says.v.(Type_Name); len(name.args) > 0 do wire = name.args[0]
	}
	switch {
	case wire != nil:
		fmt.sbprintf(&b, "__describe<%s>(__t)", source_of(file, wire))
	case d.kind == .Distinct:
		fmt.sbprintf(&b, "__describe<%s>(__t)", source_of(file, d.target))
	case d.kind == .Record:
		strings.write_string(&b, "__Shape.Record(")
		write_shape_fields(&b, file, d.fields, d.derived != nil && !d.derived.changes ? d : nil)
		strings.write_string(&b, ")")
	case:
		write_union_shape(&b, file, d)
	}
	strings.write_string(&b, ", [")
	write_rule_limits(&b, ast, d, d.rule)
	fmt.sbprintf(&b, "], %s, %s, [", quoted(d.rule_code), quoted(d.rule_message))
	// What its methods say (as a status) is only for a type that says what it is on the wire. Whether it's an `http.HttpError`, which `openapi`
	// goes by for an error as `http` does, depends only on what its declaration names. That's said as `http.HttpError`, a name no method can have.
	declared := says != nil || names_http_error(d) || d.kind == .Distinct && !d.is_opaque && d.target != nil && is_primitive_name(d.target)
	if declared do write_says(&b, ast, d)
	if names_http_error(d) do strings.write_string(&b, "__said(\"http.HttpError\", \"\", None), ")
	strings.write_string(&b, "])\n}\nreturn __Shape.Named(__name)\n}\n")
	return strings.to_string(b)
}

// A field's or variant's own comment, if it's on a line of its own: on a shared line, the comment is about the type or the one before.
@(private = "file")
own_comment :: proc(file: ^Source_File, at: Pos) -> string {
	start := at.offset
	for start > 0 && file.text[start - 1] != '\n' do start -= 1
	before := strings.trim_space(file.text[start:at.offset])
	return before == "" || before == "|" ? comment_at(file.text, at.offset) : ""
}

// `view` is given only for a view's fields: what one of its methods gave is `readOnly`, so a client is given it and isn't asked for it, and a
// field with no comment of its own in the view gets its record's.
@(private = "file")
write_shape_fields :: proc(b: ^strings.Builder, file: ^Source_File, fields: []Field_Decl, view: ^Type_Decl = nil) {
	strings.write_string(b, "[")
	for f, i in fields {
		doc := own_comment(file, f.pos)
		called := false
		if view != nil {
			called = view_calls(view, f.name)
			if doc == "" do doc = record_comment(file, view, f.name, called)
		}
		// A default that's written as a value is said with the field, for a document to give. Any other is only known to be there.
		given := ""
		if f.default != nil && is_written_value(f.default) do given = fmt.tprintf(", default: __marshal<%s>(%s)", source_of(file, f.type), default_source(file, f))
		fmt.sbprintf(b, "%s__shapeField(%s, %s, __describe<%s>(__t)%s%s%s)", i > 0 ? ", " : "", quoted(key_of(f)), quoted(doc), source_of(file, f.type), f.default != nil ? ", hasDefault: true" : "", given, called ? ", readOnly: true" : "")
	}
	strings.write_string(b, "]")
}

// Whether an expression is a number, text, true or false, a variant's name, or a list of those: what it is without running anything.
@(private = "file")
is_written_value :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Dot_Name: return true
	case String_Lit: return len(v.parts) == 0
	case Unary: return v.op == .Neg && is_written_value(v.value)
	case List_Lit:
		for item in v.items do if !is_written_value(item) do return false
		return true
	}
	return false
}

// What the record a view is of says about a view field's source: that field's own comment, or the method's.
@(private = "file")
record_comment :: proc(file: ^Source_File, view: ^Type_Decl, name: string, called: bool) -> string {
	target := view.derived.target
	if target == nil do return ""
	from := name
	for item in view.derived.items do if item.name == name do from = item.from
	// Another package's record is in that package's text.
	source := file
	if info := view.derived.target_info; info != nil && info.pkg != nil && info.pkg.file != nil do source = info.pkg.file
	if !called {
		for f in target.fields do if f.name == from do return own_comment(source, f.pos)
		return ""
	}
	if info := view.derived.target_info; info != nil {
		if m, ok := info.methods[from]; ok && m.decl != nil do return comment_at(source.text, m.decl.pos.offset)
		return ""
	}
	for p in c.pkg.ast.fns do if p.owner == target.name && p.name == from && !p.is_generated do return comment_at(source.text, p.pos.offset)
	return ""
}

@(private = "file")
write_union_shape :: proc(b: ^strings.Builder, file: ^Source_File, d: ^Type_Decl) {
	only_names := true
	for v in d.variants do only_names = only_names && len(v.fields) == 0 && len(v.payload) == 0
	if only_names {
		strings.write_string(b, "__Shape.Names([")
		for v, i in d.variants do fmt.sbprintf(b, "%s%s", i > 0 ? ", " : "", quoted(v.name))
		strings.write_string(b, "])")
		return
	}
	strings.write_string(b, "__Shape.Variants([")
	for v, i in d.variants {
		fmt.sbprintf(b, "%s__shapeVariant(%s, %s, ", i > 0 ? ", " : "", quoted(v.name), quoted(own_comment(file, v.pos)))
		if len(v.payload) > 0 {
			fmt.sbprintf(b, "[__shapeField(\"value\", \"\", __describe<%s>(__t))])", source_of(file, v.payload[0]))
		} else {
			write_shape_fields(b, file, v.fields)
			strings.write_string(b, ")")
		}
	}
	strings.write_string(b, "])")
}

// One thing read from a rule: JSON Schema's word for it, and the Sloppy that makes its value.
@(private = "file")
Rule_Limit :: struct {
	word:  string,
	value: string,
}

// What can be read from a rule, in JSON Schema's words. Each readable part of an `&&` is said and the rest left out, so what's said can be looser than the rule but never tighter:
// a client is never told to refuse what a server would take. That's why an `||` is all or nothing: leaving out one side would refuse what that side allows.
@(private = "file")
write_rule_limits :: proc(b: ^strings.Builder, ast: ^File_AST, d: ^Type_Decl, rule: ^Expr) {
	if rule == nil || d.kind != .Distinct do return
	limits := make([dynamic]Rule_Limit, context.temp_allocator)
	read_rule(ast, d, rule, false, &limits)
	strings.write_string(b, limits_source(limits[:]))
}

// As list entries. A word can only appear once in an object, so a repeat (a prefix and a suffix are both `pattern`) goes in an `allOf`.
@(private = "file")
limits_source :: proc(limits: []Rule_Limit) -> string {
	b := strings.builder_make(context.temp_allocator)
	again := strings.builder_make(context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for limit in limits {
		if limit.word in seen {
			fmt.sbprintf(&again, "__object([(%s, %s)]), ", quoted(limit.word), limit.value)
			continue
		}
		seen[limit.word] = true
		fmt.sbprintf(&b, "(%s, %s), ", quoted(limit.word), limit.value)
	}
	if strings.builder_len(again) > 0 do fmt.sbprintf(&b, "(\"allOf\", __Wire.Items([%s])), ", strings.to_string(again))
	return strings.to_string(b)
}

// `digits` means another part of the rule says the text is only digits, so a count of bytes is a count of characters.
@(private = "file")
read_rule :: proc(ast: ^File_AST, d: ^Type_Decl, rule: ^Expr, digits: bool, out: ^[dynamic]Rule_Limit) {
	digits := digits || says_digits(ast, d, rule)
	v, is_binary := rule.v.(Binary)
	switch {
	case !is_binary:
		read_string_rule(ast, d, rule, out)
	case v.op == .And:
		read_rule(ast, d, v.left, digits, out)
		read_rule(ast, d, v.right, digits, out)
	case v.op == .Or:
		read_either(ast, d, rule, digits, out)
	case:
		read_comparison(ast, d, v, digits, out)
	}
}

@(private = "file")
read_either :: proc(ast: ^File_AST, d: ^Type_Decl, rule: ^Expr, digits: bool, out: ^[dynamic]Rule_Limit) {
	gather :: proc(e: ^Expr, sides: ^[dynamic]^Expr) {
		if v, is_binary := e.v.(Binary); is_binary && v.op == .Or {
			gather(v.left, sides)
			gather(v.right, sides)
			return
		}
		append(sides, e)
	}
	sides := make([dynamic]^Expr, context.temp_allocator)
	gather(rule, &sides)
	options := strings.builder_make(context.temp_allocator)
	for side in sides {
		limits := make([dynamic]Rule_Limit, context.temp_allocator)
		read_rule(ast, d, side, digits, &limits)
		if len(limits) == 0 do return
		fmt.sbprintf(&options, "__object([%s]), ", limits_source(limits[:]))
	}
	append(out, Rule_Limit{"anyOf", fmt.tprintf("__Wire.Items([%s])", strings.to_string(options))})
}

@(private = "file")
read_comparison :: proc(ast: ^File_AST, d: ^Type_Decl, v: Binary, digits: bool, out: ^[dynamic]Rule_Limit) {
	on_left := true
	literal := rule_number(ast, v.right)
	if literal == "" {
		on_left = false
		literal = rule_number(ast, v.left)
	}
	if literal == "" do return
	side := on_left ? v.left : v.right
	op := v.op
	if !on_left {
		#partial switch op {
		case .Lt: op = .Gt
		case .Le: op = .Ge
		case .Gt: op = .Lt
		case .Ge: op = .Le
		}
	}
	number :: proc(text: string) -> string {return fmt.tprintf("__Wire.Number(%s)", quoted(text))}
	if is_self(d, side) {
		word: string
		#partial switch op {
		case .Gt: word = "exclusiveMinimum"
		case .Ge: word = "minimum"
		case .Lt: word = "exclusiveMaximum"
		case .Le: word = "maximum"
		}
		if word != "" do append(out, Rule_Limit{word, number(literal)})
		return
	}
	if remainder, is_binary := side.v.(Binary); is_binary && remainder.op == .Rem {
		divisor, is_whole := strconv.parse_i64(rule_number(ast, remainder.right))
		if op == .Eq && literal == "0" && is_whole && divisor > 0 && is_self(d, remainder.left) && is_int_target(d) {
			append(out, Rule_Limit{"multipleOf", number(fmt.tprintf("%d", divisor))})
		}
		return
	}
	f, is_field := side.v.(Field_Expr)
	if !is_field || f.name != "length" || !is_self(d, f.base) || !is_string_target(d) do return
	value, is_whole := strconv.parse_i64(literal)
	if !is_whole do return
	// `length` counts bytes and JSON Schema counts characters. At most 10 bytes is at most 10 characters, but at least 8 bytes can be 2 characters, unless they're digits.
	lowest, highest := i64(-1), i64(-1)
	#partial switch op {
	case .Lt: highest = value - 1
	case .Le: highest = value
	case .Eq: lowest, highest = value, value
	case .Gt: lowest = value + 1
	case .Ge: lowest = value
	}
	if digits && lowest >= 0 do append(out, Rule_Limit{"minLength", number(fmt.tprintf("%d", lowest))})
	if highest >= 0 do append(out, Rule_Limit{"maxLength", number(fmt.tprintf("%d", highest))})
}

// A method of what a type of one string holds: called on `self.0`, or on `self`, which is the same unless the type has its own method of that
// name, and then it's that one.
@(private = "file")
held_string_method :: proc(ast: ^File_AST, d: ^Type_Decl, e: ^Expr) -> (name: string, call: Call, ok: bool) {
	call = e.v.(Call) or_return
	f := call.callee.v.(Field_Expr) or_return
	if !is_self(d, f.base) || !is_string_target(d) || call.trailing != nil do return
	if _, bare := f.base.v.(Ident); bare && (is_held_name(d, f.name) || has_own_method(ast, d, f.name)) do return
	return f.name, call, true
}

@(private = "file")
says_digits :: proc(ast: ^File_AST, d: ^Type_Decl, rule: ^Expr) -> bool {
	if v, is_binary := rule.v.(Binary); is_binary && v.op == .And do return says_digits(ast, d, v.left) || says_digits(ast, d, v.right)
	name, call, is_method := held_string_method(ast, d, rule)
	return is_method && name == "isDigits" && len(call.args) == 0
}

@(private = "file")
read_string_rule :: proc(ast: ^File_AST, d: ^Type_Decl, rule: ^Expr, out: ^[dynamic]Rule_Limit) {
	name, call, is_method := held_string_method(ast, d, rule)
	if !is_method do return
	pattern: string
	if name == "isDigits" && len(call.args) == 0 {
		pattern = "^[0-9]+$"
	} else {
		if len(call.args) != 1 do return
		lit, is_text := call.args[0].value.v.(String_Lit)
		if !is_text || len(lit.parts) > 0 do return
		part := escaped_for_pattern(strings.concatenate(lit.segments, context.temp_allocator))
		switch name {
		case "startsWith": pattern = fmt.tprintf("^%s", part)
		case "endsWith": pattern = fmt.tprintf("%s$", part)
		case "contains": pattern = part
		case: return
		}
	}
	append(out, Rule_Limit{"pattern", fmt.tprintf("__Wire.Text(%s)", quoted(pattern))})
}

// Escapes only what's special in a pattern: JSON Schema's are JavaScript's, and with the `u` flag a `\` before anything else is an error.
@(private = "file")
escaped_for_pattern :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(text) {
		if strings.index_byte(`^$\.*+?()[]{}|`, text[i]) >= 0 do strings.write_byte(&b, '\\')
		strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}

// A number, or the name of a constant in this file written as one. A constant in another file is left out, which only makes what's said looser.
@(private = "file")
rule_number :: proc(ast: ^File_AST, e: ^Expr) -> string {
	name, is_name := e.v.(Ident)
	if !is_name do return number_text(e)
	for c in ast.consts {
		if c.owner == "" && c.name == name.name && c.value != nil do return number_text(c.value)
	}
	return ""
}

@(private = "file")
is_int_target :: proc(d: ^Type_Decl) -> bool {
	if d.target == nil do return false
	name, is_name := d.target.v.(Type_Name)
	if !is_name || len(name.parts) != 1 do return false
	switch name.parts[0] {
	case "int", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64":
		return true
	}
	return false
}

// `self` or, in a type of one value, `self.0` or what it holds by name: all of these are what's on the wire.
@(private = "file")
is_self :: proc(d: ^Type_Decl, e: ^Expr) -> bool {
	if held, is_field := e.v.(Field_Expr); is_field && is_held_name(d, held.name) do return is_self(d, held.base)
	name, is_name := e.v.(Ident)
	return is_name && name.name == "self"
}

// Whether the type has its own method of this name. If so, `self.name` in its rule means that, not the held value's method.
@(private = "file")
has_own_method :: proc(ast: ^File_AST, d: ^Type_Decl, name: string) -> bool {
	for f in ast.fns {
		if f.owner == d.name && f.name == name && f.has_self do return true
	}
	return false
}

@(private = "file")
is_string_target :: proc(d: ^Type_Decl) -> bool {
	if d.target == nil do return false
	name, is_name := d.target.v.(Type_Name)
	return is_name && len(name.parts) == 1 && name.parts[0] == "string"
}

// A literal as JSON writes it, which a Sloppy literal needn't be, as in `0xFF` and `1_000`.
@(private = "file")
number_text :: proc(e: ^Expr) -> string {
	#partial switch v in e.v {
	case Int_Lit:
		value, ok := strconv.parse_i64(v.text)
		return ok ? fmt.tprintf("%d", value) : ""
	case Float_Lit:
		value, ok := strconv.parse_f64(v.text)
		return ok ? fmt.tprintf("%v", value) : ""
	case Unary:
		if v.op != .Neg do return ""
		text := number_text(v.value)
		return text == "" ? "" : fmt.tprintf("-%s", text)
	}
	return ""
}

// What each method that takes only `self` returns, if that's a literal or a `match self` of literals.
@(private = "file")
write_says :: proc(b: ^strings.Builder, ast: ^File_AST, d: ^Type_Decl) {
	literal :: proc(e: ^Expr) -> string {
		#partial switch v in e.v {
		case Int_Lit:
			return number_text(e)
		case String_Lit:
			if len(v.parts) == 0 do return strings.concatenate(v.segments, context.temp_allocator)
		case Dot_Name:
			// `.NotFound`, a variant named without its type, as an `http.Status` is.
			return fmt.tprintf(".%s", v.name)
		case Field_Expr:
			// `http.Status.NotFound`, or `Status.NotFound`, said the same way.
			if len(v.name) > 0 && v.name[0] >= 'A' && v.name[0] <= 'Z' do return fmt.tprintf(".%s", v.name)
		case Block_Expr:
			if len(v.block.stmts) == 1 {
				if body, is_expr := v.block.stmts[0].v.(Expr_Stmt); is_expr do return literal(body.expr)
			}
		}
		return ""
	}
	for f in ast.fns {
		if f.owner != d.name || !f.has_self || len(f.args) != 0 || f.is_generated || f.body == nil do continue
		value := ""
		arms: []Match_Arm
		if len(f.body.stmts) == 1 {
			if ret, is_return := f.body.stmts[0].v.(Return_Stmt); is_return && ret.value != nil {
				value = literal(ret.value)
				if m, is_match := ret.value.v.(Match_Expr); is_match && is_self(d, m.subject) do arms = m.arms
			}
		}
		guarded := false // which arm it is depends on the value
		for arm in arms do guarded = guarded || arm.guard != nil
		if guarded do arms = nil
		for arm in arms {
			text := literal(arm.body)
			if _, is_rest := arm.pattern.v.(Pat_Wild); is_rest {
				value = text
			} else if text != "" {
				write_arm(b, f.name, arm.pattern, text)
			}
		}
		// For what no arm covers, which isn't known unless there was a `_` arm.
		fmt.sbprintf(b, "__said(%s, \"\", %s), ", quoted(f.name), value == "" ? "None" : fmt.tprintf("Some(%s)", quoted(value)))
	}
}

// One for each variant an arm is for.
@(private = "file")
write_arm :: proc(b: ^strings.Builder, method: string, p: ^Pattern, value: string) {
	#partial switch v in p.v {
	case Pat_Alt:
		for option in v.options do write_arm(b, method, option, value)
	case Pat_Ctor:
		if len(v.parts) > 0 do fmt.sbprintf(b, "__said(%s, %s, Some(%s)), ", quoted(method), quoted(v.parts[len(v.parts) - 1]), quoted(value))
	}
}

@(private = "file")
marshal_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) -> string {
	says := says_marshal(d)
	if says == nil {
		// A view or a change gets its own here too, since what's made for another can call its methods by name (`__into`). So does a type
		// that names `http.HttpError`, which asks for `__marshal` where the type's declared.
		if d.derived != nil && d.kind == .Record && on_the_wire_unasked(d) do return record_source(file, d)
		if names_http_error(d) && on_the_wire_unasked(d) {
			#partial switch d.kind {
			case .Record: return record_source(file, d)
			case .Union: return union_source(file, d)
			case .Distinct: return new_type_source(file, ast, d)
			}
		}
		is_plain_new_type := d.kind == .Distinct && !d.is_opaque && d.target != nil && is_primitive_name(d.target)
		return is_plain_new_type ? new_type_source(file, ast, d) : ""
	}
	name := says.v.(Type_Name)
	if len(name.args) > 0 do return custom_source(file, ast, d, name.args[0])
	#partial switch d.kind {
	case .Record: return record_source(file, d)
	case .Union: return union_source(file, d)
	case .Distinct: return new_type_source(file, ast, d)
	}
	return ""
}

// What's generated for a type on the wire without saying so. It isn't made while lowering: see `make_wire_methods`. A type of one primitive
// still gets its own while lowering, as it always has.
wire_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) -> string {
	if !on_the_wire_unasked(d) || has_own_form(ast, d) || d.derived != nil || names_http_error(d) || d.kind == .Distinct && is_primitive_name(d.target) do return ""
	text: string
	#partial switch d.kind {
	case .Record: text = record_source(file, d)
	case .Union: text = union_source(file, d)
	case .Distinct: text = new_type_source(file, ast, d)
	}
	return text == "" ? "" : strings.concatenate({text, describe_source(file, ast, d)}, context.temp_allocator)
}

// Whether a type is on the wire without saying so, judged by its declaration before what it's made of is known: a record, union or type of one value
// of the program's own that isn't opaque, mutable or a database. Whether what it's made of can be is the checker's to ask, where one is written or read.
on_the_wire_unasked :: proc(d: ^Type_Decl) -> bool {
	if d.is_generated || d.is_opaque || d.is_mutable || d.database != "" || says_marshal(d) != nil do return false
	#partial switch d.kind {
	case .Record, .Union: return true
	case .Distinct: return d.target != nil
	}
	return false
}

// Whether a declaration names `HttpError` among what it conforms to, as `http.HttpError` or as an import lists it. That's decided before names
// are known, so a program's own interface of that name also gets its methods made here, which only costs what's declared.
names_http_error :: proc(d: ^Type_Decl) -> bool {
	for target in d.conforms {
		if name, is_name := target.v.(Type_Name); is_name && len(name.parts) > 0 && name.parts[len(name.parts) - 1] == "HttpError" do return true
	}
	return false
}

// Whether a type has its own `marshal` or `unmarshal`, meaning it has its own form on the wire, which is what `Marshal<W>` is for.
has_own_form :: proc(ast: ^File_AST, d: ^Type_Decl) -> bool {
	for f in ast.fns {
		if f.owner == d.name && !f.is_generated && (f.name == "marshal" || f.name == "unmarshal") do return true
	}
	return false
}

// The methods generated for every type on the wire. Their bodies are checked when code generation first reaches one.
WIRE_METHODS :: []string{"__marshal", "__unmarshal", "__writeJson", "__readJson", "__writeJsonSpelled", "__readJsonSpelled", "__describe", "__into", "__unmarshalInto", "__readJsonInto", "__readJsonSpelledInto"}

is_wire_method :: proc(name: string) -> bool {
	for m in WIRE_METHODS do if m == name do return true
	return false
}

// What the type says about `Marshal`, if it does.
says_marshal :: proc(d: ^Type_Decl) -> ^Type_Expr {
	for target in d.conforms {
		name, is_name := target.v.(Type_Name)
		if is_name && len(name.parts) == 1 && name.parts[0] == "Marshal" do return target
	}
	return nil
}

@(private = "file")
source_of :: proc(file: ^Source_File, t: ^Type_Expr) -> string {
	return type_text(file, t)
}

// A field's default as written, or, for a field the compiler made, as it wrote it.
@(private = "file")
default_source :: proc(file: ^Source_File, f: Field_Decl) -> string {
	if f.default == nil do return ""
	return f.default_text != "" ? f.default_text : file.text[f.default.pos.offset:f.default.end]
}

// The fields a record's rule reads, and whether that's all it asks about. See `read_rule_fields`.
rule_reads :: proc(d: ^Type_Decl) -> (names: []string, simple: bool) {
	found := make([dynamic]string, context.temp_allocator)
	simple = d.rule != nil && read_rule_fields(d, d.rule, d.fields, &found)
	return found[:], simple
}

// `Page.method<T>`, as a function of a generic type is called where nothing it takes says what it's given.
@(private = "file")
static_call :: proc(d: ^Type_Decl, method: string) -> string {
	if len(d.params) == 0 do return fmt.tprintf("%s.%s", d.name, method)
	names := make([dynamic]string, context.temp_allocator)
	for p in d.params do append(&names, p.name)
	return fmt.tprintf("%s.%s<%s>", d.name, method, strings.join(names[:], ", ", context.temp_allocator))
}

// `Page<T>`, as a signature says it.
@(private = "file")
self_source :: proc(d: ^Type_Decl) -> string {
	if len(d.params) == 0 do return d.name
	names := make([dynamic]string, context.temp_allocator)
	for p in d.params do append(&names, p.name)
	return fmt.tprintf("%s<%s>", d.name, strings.join(names[:], ", ", context.temp_allocator))
}

// What a client is told about a broken rule, unless the rule's `else` says: where (from the problem's pointer), and that it's broken.
// Its source and the type's name are the program's own.
@(private = "file")
invalid_source :: proc(d: ^Type_Decl, on_the_wire: []Field_Decl) -> string {
	code := d.rule_code != "" ? d.rule_code : "invalid"
	message := d.rule_message != "" ? d.rule_message : "this value isn't valid"
	names := make([dynamic]string, context.temp_allocator)
	if d.rule == nil || !read_rule_fields(d, d.rule, on_the_wire, &names) || len(names) == 0 {
		return fmt.tprintf("__d.problem(%s, %s)\n", quoted(code), quoted(message))
	}
	listed := strings.builder_make(context.temp_allocator)
	for name, i in names do fmt.sbprintf(&listed, "%s%s", i > 0 ? ", " : "", quoted(name))
	return fmt.tprintf("__d.problemAt([%s], %s, %s)\n", strings.to_string(listed), quoted(code), quoted(message))
}

// The fields a rule reads, which is where to point when it's broken: `self.from <= self.to` is about those two. Only the first step of each, as `self.from.year` is about `from`, which
// may be text on the wire. False for a rule that asks anything of the whole value, as `self.days()` does, or that isn't simple enough to be sure of, since it could be about any of it.
@(private = "file")
read_rule_fields :: proc(d: ^Type_Decl, e: ^Expr, on_the_wire: []Field_Decl, names: ^[dynamic]string) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Float_Lit:
		return true
	case String_Lit:
		return len(v.parts) == 0
	case Ident:
		return v.name != "self"
	case Unary:
		return read_rule_fields(d, v.value, on_the_wire, names)
	case Binary:
		return read_rule_fields(d, v.left, on_the_wire, names) && read_rule_fields(d, v.right, on_the_wire, names)
	case Field_Expr:
		if is_self(d, e) do return false // all of what a type of one value holds, by `.0` or its name
		if !is_self(d, v.base) do return read_rule_fields(d, v.base, on_the_wire, names)
		found := false
		for f in on_the_wire do found = found || f.name == v.name
		if !found do return false
		if !slice.contains(names[:], v.name) do append(names, v.name)
		return true
	case Call:
		if v.trailing != nil do return false
		if method, is_method := v.callee.v.(Field_Expr); is_method {
			if is_self(d, method.base) || !read_rule_fields(d, method.base, on_the_wire, names) do return false
		} else if !read_rule_fields(d, v.callee, on_the_wire, names) {
			return false
		}
		for arg in v.args {
			if !read_rule_fields(d, arg.value, on_the_wire, names) do return false
		}
		return true
	}
	return false
}

// What a type of one value has on the wire by name, if what it holds is a plain record in this file. A date is text there, whatever its fields are called, and a record declared
// elsewhere can't be seen from here; that only means pointing at the whole value.
@(private = "file")
held_fields_on_the_wire :: proc(ast: ^File_AST, d: ^Type_Decl) -> []Field_Decl {
	if d.target == nil do return nil
	name, is_name := d.target.v.(Type_Name)
	if !is_name || len(name.parts) != 1 do return nil
	for t in ast.types {
		if t.name != name.parts[0] || t.kind != .Record do continue
		says := says_marshal(t)
		if says == nil && !on_the_wire_unasked(t) || says != nil && len(says.v.(Type_Name).args) > 0 do return nil
		return t.fields
	}
	return nil
}

@(private = "file")
write_header :: proc(b: ^strings.Builder, d: ^Type_Decl) {
	fmt.sbprintf(b, "fn %s.__unmarshal(__wire: __Wire, __d: __Decoding): %s? {{\n", d.name, self_source(d))
}

// Reads every field before giving up on any, since a client wants to hear about all of them at once.
@(private = "file")
write_fields :: proc(b: ^strings.Builder, file: ^Source_File, fields: []Field_Decl) {
	for f, i in fields {
		type := source_of(file, f.type)
		if f.default != nil {
			fmt.sbprintf(b, "let __f%d: Option<%s> = if __has(__fields, %s, __d) {{ __field<%s>(__fields, %s, __d) }} else {{ Some(%s) }}\n", i, type, quoted(key_of(f)), type, quoted(key_of(f)), default_source(file, f))
			continue
		}
		fmt.sbprintf(b, "let __f%d = __field<%s>(__fields, %s, __d)\n", i, type, quoted(key_of(f)))
	}
	for _, i in fields do fmt.sbprintf(b, "let __v%d = __f%d else {{ return None }}\n", i, i)
}

@(private = "file")
write_literal :: proc(b: ^strings.Builder, target: string, fields: []Field_Decl) {
	fmt.sbprintf(b, "%s {{ ", target)
	for f, i in fields do fmt.sbprintf(b, "%s%s: __v%d", i > 0 ? ", " : "", f.name, i)
	strings.write_string(b, " }")
}

// Which of a type's two JSON writers and readers is being written: the one with keys built in, used by `json.encode` and `json.decode`, or the one a `json.Format` uses,
// which asks the `__JsonOut` or `__JsonIn` how to spell each key. Both are generated for every type, and only what a program reaches gets as far as C, so a program that
// never uses a format has none of the second.
@(private = "file")
spelled_pass: bool

@(private = "file")
writer_name :: proc() -> string {return spelled_pass ? "__writeJsonSpelled" : "__writeJson"}

@(private = "file")
reader_name :: proc() -> string {return spelled_pass ? "__readJsonSpelled" : "__readJson"}

// Two fields a format would spell the same, as `userId` and `userID` are both `user_id`, would be one key twice, which can't be read back. So a type with them can't be
// written or read in a format, and says so when that's tried, since nothing tells the compiler whether it will be.
@(private = "file")
spelling_clash :: proc(d: ^Type_Decl) -> string {
	clash :: proc(fields: []Field_Decl) -> string {
		for f, i in fields {
			for g in fields[:i] {
				for casing in 1 ..< len(CASINGS) {
					if spell(key_of(f), casing) == spell(key_of(g), casing) do return fmt.tprintf("`%s` and `%s` are both `%s` in %s, so a format can't write them", key_of(g), key_of(f), spell(key_of(f), casing), CASINGS[casing])
				}
			}
		}
		return ""
	}
	if found := clash(d.fields); found != "" do return found
	for v in d.variants do if found := clash(v.fields); found != "" do return found
	return ""
}

// A format's writer for a type with no keys, which is the plain one, since an `HttpError` has to have both. Its reader is left out: the code generator falls back to the plain one.
@(private = "file")
write_keyless :: proc(b: ^strings.Builder, d: ^Type_Decl) -> bool {
	fmt.sbprintf(b, "fn %s.__writeJsonSpelled(self, __o: __JsonOut) {{\n__writeJson(self, __o)\n}}\n", d.name)
	return true
}

// The writer and reader for a format of a type that can't have one, which say why when called.
@(private = "file")
write_clash :: proc(b: ^strings.Builder, d: ^Type_Decl) -> bool {
	why := spelling_clash(d)
	if why == "" do return false
	fmt.sbprintf(b, "fn %s.__writeJsonSpelled(self, __o: __JsonOut) {{\npanic(%s)\n}}\n", d.name, quoted(fmt.tprintf("`%s`: %s", d.name, why)))
	write_read_header(b, d)
	fmt.sbprintf(b, "panic(%s)\n}}\n", quoted(fmt.tprintf("`%s`: %s", d.name, why)))
	return true
}

// A variant's fields as a format could spell them, for checking that none is the format's tag: each field's five spellings, with a `\u{2}` between fields.
@(private = "file")
variant_spellings :: proc(fields: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for name, i in fields {
		if i > 0 do strings.write_string(&b, `\u{2}`)
		literal, differ := spelled(name, "", "")
		strings.write_string(&b, literal[1:len(literal) - 1])
		if !differ do for _ in 1 ..< len(CASINGS) do fmt.sbprintf(&b, `\u{{1}}%s`, literal[1:len(literal) - 1])
	}
	return strings.to_string(b)
}

// What each `format.Casing` is called in a message, by the number `Casing.__number` gives it.
@(private = "file")
CASINGS := [5]string{"as written", "snake_case", "kebab-case", "PascalCase", "camelCase"}

// `__spell` in the prelude, which says why, for the keys a writer has built in. tests/run/json_format.slop holds the two to the same answers.
spell :: proc(name: string, casing: int) -> string {
	if casing == 0 || !key_is_name(name) do return name
	if casing == 1 do return respell(name, '_')
	if casing == 2 do return respell(name, '-')
	runes := utf8.string_to_runes(name, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	if casing == 3 {
		strings.write_rune(&b, unicode.to_upper(runes[0]))
		strings.write_string(&b, name[utf8.rune_size(runes[0]):])
		return strings.to_string(b)
	}
	small := 0
	for small < len(runes) && unicode.is_upper(runes[small]) && !(small > 0 && small + 1 < len(runes) && unicode.is_lower(runes[small + 1])) do small += 1
	for r, i in runes do strings.write_rune(&b, i < small ? unicode.to_lower(r) : r)
	return strings.to_string(b)
}

// `__respell` in the prelude, for snake_case and kebab-case.
respell :: proc(name: string, separator: byte) -> string {
	if !key_is_name(name) do return name
	runes := utf8.string_to_runes(name, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for r, i in runes {
		if r == '_' {
			strings.write_byte(&b, separator)
			continue
		}
		if i > 0 && unicode.is_upper(r) {
			before := runes[i - 1]
			after := i + 1 < len(runes) ? runes[i + 1] : 0
			if unicode.is_lower(before) || unicode.is_digit(before) || (unicode.is_upper(before) && unicode.is_lower(after)) do strings.write_byte(&b, separator)
		}
		strings.write_rune(&b, unicode.to_lower(r))
	}
	return strings.to_string(b)
}

// A format's writer's fields, each key in all five spellings, and the tag as the `__JsonOut` has it. A variant's fields go with its tag, so a field the format would spell as its tag is refused.
@(private = "file")
write_spelled_entries :: proc(b: ^strings.Builder, tag: string, fields: []string, values: []string) {
	pending := "{"
	if tag != "" {
		fmt.sbprintf(b, "__jsonTag(__o, \"{{\", %s, \"%s\")\n", quoted(fmt.tprintf(`"%s"`, tag)), variant_spellings(fields))
		pending = ""
	}
	for name, i in fields {
		comma := i > 0 || tag != "" ? "," : ""
		if spellings, differ := spelled(name, fmt.tprintf("%s%s\"", pending, comma), "\":"); differ {
			fmt.sbprintf(b, "__jsonKey(__o, %s)\n", spellings)
		} else {
			fmt.sbprintf(b, "__jsonRaw(__o, %s)\n", spellings)
		}
		fmt.sbprintf(b, "__writeJsonSpelled(%s, __o)\n", values[i])
		pending = ""
	}
	fmt.sbprintf(b, "__jsonRaw(__o, %s)\n", quoted(fmt.tprintf("%s}}", pending)))
}

// A key as a literal, with `before` and `after` around it: in each of the five spellings, in `CASINGS`' order, separated by `\u{1}`, unless they're all the same.
@(private = "file")
spelled :: proc(name, before, after: string) -> (literal: string, differ: bool) {
	inside :: proc(text: string) -> string {q := quoted(text); return q[1:len(q) - 1]}
	same := true
	for casing in 1 ..< len(CASINGS) do same = same && spell(name, casing) == name
	if same do return quoted(fmt.tprintf("%s%s%s", before, name, after)), false
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	for casing in 0 ..< len(CASINGS) {
		if casing > 0 do strings.write_string(&b, `\u{1}`)
		strings.write_string(&b, inside(fmt.tprintf("%s%s%s", before, spell(name, casing), after)))
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b), true
}

// What a reader asks of a key, for a field called `name`.
@(private = "file")
key_test :: proc(name: string) -> string {
	if !spelled_pass do return fmt.tprintf("__jsonInKeyIs(__r, %s)", quoted(name))
	literal, differ := spelled(name, "", "")
	return fmt.tprintf("%s(__r, %s)", differ ? "__jsonInKeySpelled" : "__jsonInKeyIs", literal)
}

// What a field is called on the wire: its name, unless a view gave it a key that can't be one.
key_of :: proc(f: Field_Decl) -> string {
	return f.wire != "" ? f.wire : f.name
}

// Whether a key could be a field's name: letters of any script, digits and `_`, as `__spellable` has it. One that couldn't, as `user-id`, is a view's own, and a
// format leaves it as it's written: respelling is of names.
key_is_name :: proc(key: string) -> bool {
	if key == "" do return false
	for r in key {
		if !(r == '_' || unicode.is_letter(r) || unicode.is_digit(r)) do return false
	}
	return true
}

Read_Field :: struct {
	name, type, default: string,
}

@(private = "file")
read_fields_of :: proc(file: ^Source_File, fields: []Field_Decl) -> []Read_Field {
	out := make([]Read_Field, len(fields), context.temp_allocator)
	for f, i in fields do out[i] = {key_of(f), source_of(file, f.type), default_source(file, f)} // the name is only the key a reader looks for
	return out
}

@(private = "file")
write_read_header :: proc(b: ^strings.Builder, d: ^Type_Decl) {
	fmt.sbprintf(b, "fn %s.%s(__r: __JsonIn): %s? {{\n", d.name, reader_name(), self_source(d))
}

// Reads one object's fields, in any order, into `__v0` and on; `__jsonInObject` has already been called. Anything wrong just gives up. A key that appears twice makes the
// object invalid, which `__seen` and `__jsonInNote` watch for, or past 60 fields, more than there are bits for, whether the field was read already. This is a
// format's, and the prelude's `__readJsonFields` is the plain one.
@(private = "file")
write_read_fields :: proc(b: ^strings.Builder, fields: []Read_Field, mark := "") { // `mark` is where what's already been noted about this object starts, if something has
	bits := len(fields) <= 60
	read :: proc(bits: bool, i: int, yes: bool) -> string {
		if bits do return fmt.tprintf("__seen & %d %s 0", u64(1) << uint(i), yes ? "!=" : "==")
		return fmt.tprintf("__f%d.%s()", i, yes ? "isSome" : "isNone")
	}
	for f, i in fields do fmt.sbprintf(b, "var __f%d: Option<%s> = None\n", i, f.type)
	if bits do strings.write_string(b, "var __seen = 0\n")
	fmt.sbprintf(b, "let __mark = %s\n", mark != "" ? mark : "__jsonInMark(__r)")
	strings.write_string(b, "while true {\nlet __k = __jsonInKey(__r)\nif __k == 0 { break }\nif __k < 0 { return None }\n")
	for f, i in fields {
		fmt.sbprintf(b, "if %s {{\nif %s {{ return None }}\n", key_test(f.name), read(bits, i, true))
		if bits do fmt.sbprintf(b, "__seen = __seen | %d\n", u64(1) << uint(i))
		fmt.sbprintf(b, "__f%d = %s<%s>(__r)\nif __f%d.isNone() {{ return None }}\ncontinue\n}}\n", i, reader_name(), f.type, i)
	}
	strings.write_string(b, "if !__jsonInNote(__r, __mark) || !__jsonInSkip(__r, __mark) { return None }\n}\n__jsonInLeave(__r, __mark)\n")
	for f, i in fields {
		fmt.sbprintf(b, "if %s {{ ", read(bits, i, false))
		if f.default != "" do fmt.sbprintf(b, "__f%d = Some(%s)", i, f.default)
		else do fmt.sbprintf(b, "__f%d = __jsonAbsent<%s>()", i, f.type)
		strings.write_string(b, " }\n")
	}
	for _, i in fields do fmt.sbprintf(b, "let __v%d = __f%d else {{ return None }}\n", i, i)
}

@(private = "file")
record_source :: proc(file: ^Source_File, d: ^Type_Decl) -> string {
	b := strings.builder_make(context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	values := make([dynamic]string, context.temp_allocator)
	for f in d.fields {
		append(&names, key_of(f))
		append(&values, fmt.tprintf("self.%s", f.name))
	}
	// A change is JSON Merge Patch: a kept field is left out, which the prelude's `__marshalChanges` does. It's written from that tree and
	// read into one, since the readers that go straight from text know nothing of leaving a field out. What it's read from can't name a
	// field of the changed type that the change doesn't list, since the sender expected that to change.
	changes := d.derived != nil && d.derived.changes
	if changes {
		fmt.sbprintf(&b, "fn %s.__marshal(self): __Wire {{\nreturn __marshalChanges(self)\n}}\n", d.name)
		fmt.sbprintf(&b, "fn %s.__writeJson(self, __o: __JsonOut) {{\n__writeJsonVia(self, __o)\n}}\n", d.name)
		write_header(&b, d)
		strings.write_string(&b, "let __fields = __d.fields(__wire) else { return None }\nlet __before = __d.problems.length\n")
		for name in d.derived.hidden do fmt.sbprintf(&b, "__notPatchable(__fields, %s, __d)\n", quoted(name))
		write_fields(&b, file, d.fields)
		strings.write_string(&b, "if __d.problems.length > __before { return None }\n")
		strings.write_string(&b, "return Some(")
		write_literal(&b, d.name, d.fields)
		strings.write_string(&b, ")\n}\n")
		return strings.to_string(b)
	}
	// The tree is the prelude's `__marshalRecord`, which the code generator calls directly; this is what an interface's table holds.
	fmt.sbprintf(&b, "fn %s.__marshal(self): __Wire {{\nreturn __marshalRecord(self)\n}}\n", d.name)
	view := d.derived != nil && !d.derived.changes
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		if spelled && write_clash(&b, d) do continue
		// The plain writer is the prelude's `__writeJsonRecord`, made for each record that's written. A format's writer is still made here.
		if spelled {
			fmt.sbprintf(&b, "fn %s.%s(self, __o: __JsonOut) {{\n", d.name, writer_name())
			write_spelled_entries(&b, "", names[:], values[:])
			strings.write_string(&b, "}\n")
		}
		if view {
			write_view_reader(&b, file, d)
			continue
		}
		// The plain reader is the prelude's `__readJsonRecord`, made for each record that's read. A format's reader is still made here.
		if !spelled do continue

		write_read_header(&b, d)
		strings.write_string(&b, "if !__jsonInObject(__r) { return None }\n")
		write_read_fields(&b, read_fields_of(file, d.fields))
		strings.write_string(&b, "let __made = ")
		write_literal(&b, d.name, d.fields)
		strings.write_string(&b, "\n")
		if d.rule != nil do fmt.sbprintf(&b, "if !%s(__made) {{ return None }}\n", rule_fn_name(d.name))
		strings.write_string(&b, "return Some(__made)\n}\n")
	}

	// The tree reader is the prelude's `__unmarshalRecord`, made for each record that's read.
	if view do write_view_tree_reader(&b, file, d)
	return strings.to_string(b)
}

// A view is read back into what it's of: its fields are read, what its methods gave is ignored, what it's of is made from them and checked
// against its rule, and the view is made from that again, so a client can send back what it was given. Each reader has a twin that stops at
// what it's of, as `__into` does for a view already made, and `Marshal<View>` on what it's of reads with those. A view that leaves out a field
// of what it's of can only be written and has no readers; the checker says so where one would be read.
@(private = "file")
View_Read :: struct {
	fields: []Field_Decl, // what's read: the view's fields that aren't what a method gave
	of:     string, // what it's of, as it's written here, with what a generic one is given
	made:   string, // that, as a literal made from `__v0` and on
}

@(private = "file")
view_read :: proc(file: ^Source_File, d: ^Type_Decl) -> (out: View_Read, ok: bool) {
	if d.derived == nil || d.derived.changes || d.derived.target == nil || view_left_out(d) != "" do return
	read := make([dynamic]Field_Decl, context.temp_allocator)
	at := make(map[string]int, context.temp_allocator)
	for f in d.fields {
		if view_calls(d, f.name) do continue
		at[f.name] = len(read)
		append(&read, f)
	}
	out.of = type_text(file, d.derived.of)
	b := strings.builder_make(context.temp_allocator)
	// A literal names a generic record without what it's given, which is worked out from where it goes.
	literal := out.of
	if name, is_name := d.derived.of.v.(Type_Name); is_name do literal = strings.join(name.parts, ".", context.temp_allocator)
	fmt.sbprintf(&b, "%s {{ ", literal)
	for f, j in d.derived.target.fields {
		for item, i in d.derived.items {
			if item.from != f.name || view_calls(d, item.name) do continue
			value := fmt.tprintf("__v%d", at[item.name])
			// Through a view of its own, which is made back into what that's of; each item of a list and what an optional holds go the same way.
			if item.type != nil do value = d.fields[i].type == item.type ? fmt.tprintf("%s.__into()", value) : fmt.tprintf("%s.map(__e => __e.__into())", value)
			fmt.sbprintf(&b, "%s%s: %s", j > 0 ? ", " : "", f.name, value)
			break
		}
	}
	strings.write_string(&b, " }")
	out.fields, out.made = read[:], strings.to_string(b)
	return out, true
}

@(private = "file")
write_view_reader :: proc(b: ^strings.Builder, file: ^Source_File, d: ^Type_Decl) {
	read, ok := view_read(file, d)
	if !ok do return
	fmt.sbprintf(b, "fn %s.%s(__r: __JsonIn): %s? {{\nlet __t = %s(__r) else {{ return None }}\nreturn Some(%s.from(__t))\n}}\n", d.name, reader_name(), self_source(d), static_call(d, fmt.tprintf("%sInto", reader_name())), d.name)
	fmt.sbprintf(b, "%sfn %s.%sInto(__r: __JsonIn): %s? {{\nif !__jsonInObject(__r) {{ return None }}\n", d.is_pub ? "pub " : "", d.name, reader_name(), read.of)
	write_read_fields(b, read_fields_of(file, read.fields))
	fmt.sbprintf(b, "let __made = %s\n", read.made)
	if d.derived.target.rule != nil do strings.write_string(b, "if !__made.__holds() { return None }\n")
	strings.write_string(b, "return Some(__made)\n}\n")
}

@(private = "file")
write_view_tree_reader :: proc(b: ^strings.Builder, file: ^Source_File, d: ^Type_Decl) {
	read, ok := view_read(file, d)
	if !ok do return
	visible := d.is_pub ? "pub " : ""
	write_header(b, d)
	fmt.sbprintf(b, "let __t = %s(__wire, __d) else {{ return None }}\nreturn Some(%s.from(__t))\n}}\n", static_call(d, "__unmarshalInto"), d.name)
	fmt.sbprintf(b, "%sfn %s.__unmarshalInto(__wire: __Wire, __d: __Decoding): %s? {{\nlet __fields = __d.fields(__wire) else {{ return None }}\n", visible, d.name, read.of)
	write_fields(b, file, read.fields)
	fmt.sbprintf(b, "let __made = %s\n", read.made)
	target := d.derived.target
	if target.rule != nil {
		code := target.rule_code != "" ? target.rule_code : "invalid"
		message := target.rule_message != "" ? target.rule_message : "this value isn't valid"
		// Where the rule reads, as the view calls those fields.
		reads, simple := rule_reads(target)
		named := strings.builder_make(context.temp_allocator)
		for name in reads {
			for item in d.derived.items do if item.from == name && !view_calls(d, item.name) do fmt.sbprintf(&named, "%s%s", strings.builder_len(named) > 0 ? ", " : "", quoted(item.key != "" ? item.key : item.name))
		}
		said := simple && len(reads) > 0 ? fmt.tprintf("__d.problemAt([%s], %s, %s)", strings.to_string(named), quoted(code), quoted(message)) : fmt.tprintf("__d.problem(%s, %s)", quoted(code), quoted(message))
		fmt.sbprintf(b, "if !__made.__holds() {{\n%s\nreturn None\n}}\n", said)
	}
	strings.write_string(b, "return Some(__made)\n}\n")
	fmt.sbprintf(b, "%sfn %s.__into(self): %s {{\n", visible, d.name, read.of)
	for f, i in read.fields do fmt.sbprintf(b, "let __v%d = self.%s\n", i, f.name)
	fmt.sbprintf(b, "return %s\n}}\n", read.made)
}

// A union of names is a string on the wire. One with anything in it is an object saying which it is, with its fields beside that, or
// its one value in `value`.
@(private = "file")
union_source :: proc(file: ^Source_File, d: ^Type_Decl) -> string {
	only_names := true
	for v in d.variants do only_names = only_names && len(v.fields) == 0 && len(v.payload) == 0
	b := strings.builder_make(context.temp_allocator)

	// The tree is the prelude's `__marshalNames` or `__marshalUnion`, as with a record's.
	fmt.sbprintf(&b, "fn %s.__marshal(self): __Wire {{\nreturn %s(self)\n}}\n", d.name, only_names ? "__marshalNames" : "__marshalUnion")

	// A union of names has no keys, so a format writes and reads it with the plain ones, which the code generator falls back to.
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		if spelled && (only_names && write_keyless(&b, d) || write_clash(&b, d)) do continue
		// The plain writer is the prelude's `__writeJsonNames` or `__writeJsonUnion`, made for each union that's written. A format's writer is still made here.
		if spelled {
			fmt.sbprintf(&b, "fn %s.%s(self, __o: __JsonOut) {{\nmatch self {{\n", d.name, writer_name())
			for v in d.variants {
				switch {
				case len(v.fields) > 0:
					fmt.sbprintf(&b, "%s.%s {{ ", d.name, v.name)
					names := make([dynamic]string, context.temp_allocator)
					values := make([dynamic]string, context.temp_allocator)
					for f, i in v.fields {
						fmt.sbprintf(&b, "%s%s: __v%d", i > 0 ? ", " : "", f.name, i)
						append(&names, f.name)
						append(&values, fmt.tprintf("__v%d", i))
					}
					strings.write_string(&b, " } => {\n")
					write_spelled_entries(&b, v.name, names[:], values[:])
					strings.write_string(&b, "}\n")
				case len(v.payload) > 0:
					fmt.sbprintf(&b, "%s.%s(__v0) => {{\n", d.name, v.name)
					write_spelled_entries(&b, v.name, []string{"value"}, []string{"__v0"})
					strings.write_string(&b, "}\n")
				case:
					fmt.sbprintf(&b, "%s.%s => {{\n", d.name, v.name)
					write_spelled_entries(&b, v.name, nil, nil)
					strings.write_string(&b, "}\n")
				}
			}
			strings.write_string(&b, "}\n}\n")
		}
		// The plain reader is the prelude's `__readJsonNames` or `__readJsonUnion`, made for each union that's read. A format's reader is
		// still made here.
		if !spelled do continue

		write_read_header(&b, d)
		if only_names {
			strings.write_string(&b, "let __tag = __jsonInText(__r) else { return None }\n")
			for v in d.variants do fmt.sbprintf(&b, "if __tag == %s {{ return Some(%s.%s) }}\n", quoted(v.name), d.name, v.name)
			strings.write_string(&b, "return None\n}\n")
		} else {
			fmt.sbprintf(&b, "if !__jsonInObject(__r) || __jsonInKey(__r) != 1 || !%s {{ return None }}\nlet __tagMark = __jsonInMark(__r)\nif !__jsonInNote(__r, __tagMark) {{ return None }}\nlet __tag = __jsonInText(__r) else {{ return None }}\n", spelled_pass ? "__jsonInTagIs(__r)" : "__jsonInKeyIs(__r, \"type\")")
			for v in d.variants {
				fmt.sbprintf(&b, "if __tag == %s {{\n", quoted(v.name))
				if spelled_pass {
					own := make([dynamic]string, context.temp_allocator)
					for f in v.fields do append(&own, f.name)
					if len(v.payload) > 0 do append(&own, "value")
					if len(own) > 0 do fmt.sbprintf(&b, "__jsonInTagFree(__r, %s, \"%s\")\n", quoted(v.name), variant_spellings(own[:]))
				}
				switch {
				case len(v.fields) > 0:
					write_read_fields(&b, read_fields_of(file, v.fields), "__tagMark")
					strings.write_string(&b, "return Some(")
					write_literal(&b, fmt.tprintf("%s.%s", d.name, v.name), v.fields)
					strings.write_string(&b, ")\n")
				case len(v.payload) > 0:
					one := []Read_Field{{"value", source_of(file, v.payload[0]), ""}}
					write_read_fields(&b, one, "__tagMark")
					fmt.sbprintf(&b, "return Some(%s.%s(__v0))\n", d.name, v.name)
				case:
					write_read_fields(&b, nil, "__tagMark")
					fmt.sbprintf(&b, "return Some(%s.%s)\n", d.name, v.name)
				}
				strings.write_string(&b, "}\n")
			}
			strings.write_string(&b, "return None\n}\n")
		}
	}

	// The tree reader is the prelude's `__unmarshalNames` or `__unmarshalUnion`, made for each union that's read.
	return strings.to_string(b)
}

// Its base on the wire, so what it holds still has to pass its rule, or whatever `of` the type has written for itself.
@(private = "file")
new_type_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) -> string {
	base := source_of(file, d.target)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "fn %s.__marshal(self): __Wire {{\nreturn __marshal(self.%s)\n}}\n", d.name, held_name(d))
	// A type holding a primitive has no keys, so a format uses the plain writer and reader, which the code generator falls back to.
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		if spelled && is_primitive_name(d.target) && write_keyless(&b, d) do continue
		fmt.sbprintf(&b, "fn %s.%s(self, __o: __JsonOut) {{\n%s(self.%s, __o)\n}}\n", d.name, writer_name(), writer_name(), held_name(d))
		write_read_header(&b, d)
		fmt.sbprintf(&b, "let __raw = %s<%s>(__r) else {{ return None }}\n", reader_name(), base)
		switch {
		case d.rule == nil:
			fmt.sbprintf(&b, "return Some(%s(__raw))\n}}\n", d.name)
		case takes_what_is_on_the_wire(file, ast, d):
			fmt.sbprintf(&b, "return match %s.of(__raw) {{\nOk(__v) => Some(__v)\nErr(_) => None\n}}\n}}\n", d.name)
		case:
			fmt.sbprintf(&b, "let __made = %s(__raw)\nif !%s(__made) {{ return None }}\nreturn Some(__made)\n}}\n", d.name, rule_fn_name(d.name))
		}
	}
	write_header(&b, d)
	fmt.sbprintf(&b, "let __raw = __unmarshal<%s>(__wire, __d) else {{ return None }}\n", base)
	switch {
	case d.rule == nil:
	case takes_what_is_on_the_wire(file, ast, d):
		fmt.sbprintf(&b, "return __passed(%s.of(__raw), __d)\n}}\n", d.name)
		return strings.to_string(b)
	case:
		// A value made in a decoder isn't checked against its rule as it's made, since this checks it and says why a client's value isn't one.
		fmt.sbprintf(&b, "let __made = %s(__raw)\nif !%s(__made) {{\n%sreturn None\n}}\nreturn Some(__made)\n}}\n", d.name, rule_fn_name(d.name), invalid_source(d, held_fields_on_the_wire(ast, d)))
		return strings.to_string(b)
	}
	fmt.sbprintf(&b, "return Some(%s(__raw))\n}}\n", d.name)
	return strings.to_string(b)
}

// Whether a program has written an `of` that decodes one, and so has something of its own to say. An `of` can be for something else,
// as in `fn Port.of(raw: string)`, and then the rule is checked, as it is for a generated one, which quotes the rule.
@(private = "file")
takes_what_is_on_the_wire :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) -> bool {
	if d.target == nil do return false
	for f in ast.fns {
		if f.owner != d.name || f.name != "of" do continue
		if f.is_generated do return false
		if f.has_self || len(f.args) != 1 || f.args[0].type == nil || f.ret == nil do return false
		ret, is_name := f.ret.v.(Type_Name)
		return is_name && ret.parts[0] == "Result" && source_of(file, f.args[0].type) == source_of(file, d.target)
	}
	return false
}

// The view of `d` that `wire` names, if it's one, as in `type OrderLine: Marshal<OrderLineOut>` where `OrderLineOut` is `view OrderLine { ... }`.
view_of_itself :: proc(ast: ^File_AST, d: ^Type_Decl, wire: ^Type_Expr) -> ^Type_Decl {
	name, is_name := wire.v.(Type_Name)
	if !is_name || len(name.parts) != 1 do return nil
	for t in ast.types {
		if t.name == name.parts[0] && t.derived != nil && !t.derived.changes && t.derived.target == d do return t
	}
	return nil
}

// Whether a generic record's `Marshal<View<T>>` names a view of every one: the view is of the record given its own parameters, in order, and
// is given the record's. A record that isn't generic has nothing to check.
@(private = "file")
view_of_every :: proc(d: ^Type_Decl, view: ^Type_Decl, wire: ^Type_Expr) -> bool {
	bare :: proc(te: ^Type_Expr, name: string) -> bool {
		given, is_name := te.v.(Type_Name)
		return is_name && len(given.parts) == 1 && len(given.args) == 0 && given.parts[0] == name
	}
	of := view.derived.of.v.(Type_Name) or_else Type_Name{}
	given := wire.v.(Type_Name) or_else Type_Name{}
	if len(of.args) != len(d.params) || len(view.params) != len(d.params) || len(given.args) != len(d.params) do return false
	for p, i in view.params do if !bare(of.args[i], p.name) do return false
	for p, i in d.params do if !bare(given.args[i], p.name) do return false
	return true
}

// `Marshal<OrderLineOut>`, where that's a view of it: it's written as the view `from` makes, and read with the view's readers that stop at what
// it's of, so nothing's made twice. Those exist only if the view can be read back, which the checker asks where one is read.
@(private = "file")
through_view_source :: proc(file: ^Source_File, d: ^Type_Decl, view: string, wire: ^Type_Expr) -> string {
	// What a generic view is given goes after the name of what's called on it, as `View.method<T>`.
	given := ""
	if name := wire.v.(Type_Name); len(name.args) > 0 {
		args := make([dynamic]string, context.temp_allocator)
		for a in name.args do append(&args, source_of(file, a))
		given = fmt.tprintf("<%s>", strings.join(args[:], ", ", context.temp_allocator))
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "fn %s.__marshal(self): __Wire {{\nreturn __marshal(%s.from(self))\n}}\n", d.name, view)
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		fmt.sbprintf(&b, "fn %s.%s(self, __o: __JsonOut) {{\n%s(%s.from(self), __o)\n}}\n", d.name, writer_name(), writer_name(), view)
		write_read_header(&b, d)
		fmt.sbprintf(&b, "return %s.%sInto%s(__r)\n}}\n", view, reader_name(), given)
	}
	write_header(&b, d)
	fmt.sbprintf(&b, "return %s.__unmarshalInto%s(__wire, __d)\n}}\n", view, given)
	return strings.to_string(b)
}

// `Marshal<string>`: what its `marshal` returns goes on the wire, and its `unmarshal` says whether that makes one.
@(private = "file")
custom_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl, wire: ^Type_Expr) -> string {
	if view := view_of_itself(ast, d, wire); view != nil {
		if !view_of_every(d, view, wire) {
			params := make([dynamic]string, context.temp_allocator)
			for p in d.params do append(&params, p.name)
			own := strings.join(params[:], ", ", context.temp_allocator)
			report(file, wire.pos, wire.end, fmt.tprintf("`%s` is written through `%s` whatever it holds, and `%s` is a view of `%s`", self_source(d), source_of(file, wire), view.name, source_of(file, view.derived.of)), fmt.tprintf("A view it's always written through is generic as it is: `type %s<%s> = view %s<%s> {{ ... }}`, and `Marshal<%s<%s>>`.", view.name, own, d.name, own, view.name, own))
			return ""
		}
		return through_view_source(file, d, view.name, wire)
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "fn %s.__marshal(self): __Wire {{\nreturn __marshal(self.marshal())\n}}\n", d.name)
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		if spelled && is_primitive_name(wire) && write_keyless(&b, d) do continue
		fmt.sbprintf(&b, "fn %s.%s(self, __o: __JsonOut) {{\n%s(self.marshal(), __o)\n}}\n", d.name, writer_name(), writer_name())
		write_read_header(&b, d)
		fmt.sbprintf(&b, "let __raw = %s<%s>(__r) else {{ return None }}\nreturn match %s.unmarshal(__raw) {{\nOk(__v) => Some(__v)\nErr(_) => None\n}}\n}}\n", reader_name(), source_of(file, wire), d.name)
	}
	write_header(&b, d)
	fmt.sbprintf(&b, "let __raw = __unmarshal<%s>(__wire, __d) else {{ return None }}\n", source_of(file, wire))
	fmt.sbprintf(&b, "return __passed(%s.unmarshal(__raw), __d)\n}}\n", d.name)
	return strings.to_string(b)
}

// A tuple is a list of exactly its length on the wire, as `[1, "a"]`. There's one tuple type per length and no way to write a function for all of them, so the prelude's
// `__marshal__Tuple2` and the rest are written out here, the same seven for each length. They go after everything else in the prelude, so nothing before them is renumbered.
tuple_marshal_source :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for size in 2 ..= MAX_TUPLE {
		params, bound, built := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
		for i in 0 ..< size {
			fmt.sbprintf(&params, "%sT%d", i > 0 ? ", " : "", i)
			fmt.sbprintf(&bound, "%sT%d: Marshal", i > 0 ? ", " : "", i)
			fmt.sbprintf(&built, "%s__a%d", i > 0 ? ", " : "", i)
		}
		name := tuple_name(size)
		generic, tuple := strings.to_string(bound), strings.to_string(params)
		fmt.sbprintf(&b, "fn __marshal%s<%s>(value: (%s)): __Wire {{\nreturn __Wire.Items([", name, generic, tuple)
		for i in 0 ..< size do fmt.sbprintf(&b, "%s__marshal(value[%d])", i > 0 ? ", " : "", i)
		strings.write_string(&b, "])\n}\n")
		// Every item is read before giving up, so a client hears of each that's wrong.
		fmt.sbprintf(&b, "fn __unmarshal%s<%s>(wire: __Wire, d: __Decoding): (%s)? {{\nlet items = __tupleItems(wire, d, %d) else {{ return None }}\n", name, generic, tuple, size)
		for i in 0 ..< size do fmt.sbprintf(&b, "let __v%d = __tupleItem<T%d>(items, %d, d)\n", i, i, i)
		strings.write_string(&b, "if ")
		for i in 0 ..< size do fmt.sbprintf(&b, "%slet __a%d = __v%d", i > 0 ? ", " : "", i, i)
		fmt.sbprintf(&b, " {{ return Some((%s)) }}\nreturn None\n}}\n", strings.to_string(built))
		for writer in ([]string{"__writeJson", "__writeJsonSpelled"}) {
			fmt.sbprintf(&b, "fn %s%s<%s>(value: (%s), out: __JsonOut) {{\nsl_json_raw(out, \"[\")\n", writer, name, generic, tuple)
			for i in 0 ..< size do fmt.sbprintf(&b, "%s%s(value[%d], out)\n", i > 0 ? "sl_json_raw(out, \",\")\n" : "", writer, i)
			strings.write_string(&b, "sl_json_raw(out, \"]\")\n}\n")
		}
		// Anything but exactly this many items gives up, and the long way says why.
		for reader in ([]string{"__readJson", "__readJsonSpelled"}) {
			fmt.sbprintf(&b, "fn %s%s<%s>(r: __JsonIn): (%s)? {{\nif !sl_json_in_array(r) {{ return None }}\n", reader, name, generic, tuple)
			for i in 0 ..< size do fmt.sbprintf(&b, "if sl_json_in_item(r) <= 0 {{ return None }}\nlet __a%d = %s<T%d>(r) else {{ return None }}\n", i, reader, i)
			fmt.sbprintf(&b, "if sl_json_in_item(r) != 0 {{ return None }}\nreturn Some((%s))\n}}\n", strings.to_string(built))
		}
		fmt.sbprintf(&b, "fn __describe%s<%s>(t: __Types): __Shape {{\nreturn __Shape.Tuple([", name, tuple)
		for i in 0 ..< size do fmt.sbprintf(&b, "%s__describe<T%d>(t)", i > 0 ? ", " : "", i)
		strings.write_string(&b, "])\n}\n")
	}
	return strings.to_string(b)
}
