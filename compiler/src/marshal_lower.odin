package sloppy

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// A record, a union or a type of one value has one obvious way to be taken apart and rebuilt, so that's written out here as Sloppy, the way a
// person would. Each type gets `$marshal` and `$unmarshal`, checked like any other function, so a rule or a user's `of` runs because the code
// calls it. A record's and a union's plain writers and readers, and the tree they're written as, are templates in the prelude, which the code
// generator goes to directly: what's left here for them is a format's writer and reader, and a view's and a change's readers. A type gets them whether or not it says `: Marshal`, since being on the wire is automatic, like equality: where a value is written or
// read, the checker says whether what it's made of can be. A type that says so, and a type of one primitive, gets them here; the rest get them the
// first time code generation needs them, since making them for every record of every library was most of lowering's time. Either way a body is
// only checked once code generation reaches it, so a type that's never written or read costs nothing past its declarations. See
// `make_wire_methods` and `ready_wire_method`. A format's writer and reader of a record or a union would be most of what's written here, and few are
// ever reached, so their bodies aren't written until then either: see `write_format_body`. An opaque type doesn't get any of them, since its package
// decides what can be seen of it and has to say what it is with `Marshal<string>`. A mutable one isn't on the wire yet.
lower_marshal :: proc(file: ^Source_File, ast: ^File_AST) {
	before := enter_phase(.Lower)
	defer enter_phase(before)
	// Nothing will be generated from this, and what was parsed may not hang together.
	if len(file.diagnostics) > 0 do return
	for d in ast.types {
		if d.is_generated && says_marshal(d) == nil do continue // a query's rows aren't for the wire, and a schema's enum, which says it is, goes as any union of names does
		if d.rule_message != "" && takes_what_is_on_the_wire(file, ast, d) {
			report(file, d.pos, d.end, fmt.tprintf("`%s` has an `else` and an `of` of its own, which both say what a client is told", d.name), "Say it in one of them. Its `of` is what decoding would ask.")
			continue
		}
		text := marshal_source(file, ast, d)
		if text != "" do parse_wire_methods(file, text, d, ast)
	}
}

// Reads what was written of a type's wire methods, and gives them. One with nothing in it was only declared: see `declare_format`.
parse_wire_methods :: proc(file: ^Source_File, text: string, d: ^Type_Decl, ast: ^File_AST) -> []^Fn_Decl {
	before := len(ast.fns)
	parse_generated(file, text, d.pos, d.end, ast)
	for f in ast.fns[before:] do if f.body != nil && len(f.body.stmts) == 0 do f.format_of = d
	return ast.fns[before:]
}

// A format's writer and reader of a record or a union, whose bodies `write_format_body` writes.
@(private = "file")
declare_format :: proc(b: ^strings.Builder, d: ^Type_Decl) {
	fmt.sbprintf(b, "fn %s.$writeJsonSpelled(self, $o: $JsonOut) {{\n}}\n", d.name)
	fmt.sbprintf(b, "fn %s.$readJsonSpelled($r: $JsonIn): %s? {{\n}}\n", d.name, self_source(d))
}

// Writes the body of a format's writer or reader that was only declared, as it's about to be checked.
write_format_body :: proc(f: ^Fn_Info) {
	// As `make_wire_methods`.
	lab_door(.Checker)
	defer lab_door_close()
	before := enter_phase(.Lower)
	defer enter_phase(before)
	d, file := f.decl.format_of, f.pkg.file
	f.decl.format_of = nil
	spelled_pass = true
	defer spelled_pass = false
	b := strings.builder_make(context.temp_allocator)
	if f.name == writer_name() {
		if d.kind == .Record do write_record_writer(&b, d)
		else do write_union_writer(&b, d)
	} else {
		if d.kind == .Record do write_record_reader(&b, file, d)
		else do write_union_reader(&b, file, d)
	}
	made := new(File_AST)
	parse_generated(file, strings.to_string(b), d.pos, d.end, made)
	for m in made.fns do f.decl.body, f.decl.returns_value = m.body, m.returns_value
}

// What a type's declaration says that no field or variant can: what its rule allows, as `ruleOf<T>()` gives it, and what its methods return where
// that's written as a literal, as `literalsOf<T>()` does. Made the first time code generation asks, like the wire methods, so a program that never
// asks has none of it. See `make_fact_methods`.
fact_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl, methods: ^File_AST = nil) -> string { // `methods` is the file its methods are in, where that's another
	b := strings.builder_make(context.temp_allocator)
	if d.rule != nil {
		strings.write_string(&b, "fn ")
		strings.write_string(&b, d.name)
		strings.write_string(&b, ".$rule(): $Rule {\nreturn $Rule { limits: [")
		write_rule_limits(&b, ast, d, d.rule)
		fmt.sbprintf(&b, "], code: %s, message: %s }\n}\n", quoted(d.rule_code), quoted(d.rule_message))
	}
	said := strings.builder_make(context.temp_allocator)
	write_says(&said, methods != nil ? methods : ast, d)
	if strings.builder_len(said) > 0 do fmt.sbprintf(&b, "fn %s.$literals(): List<$Literal> {{\nreturn [%s]\n}}\n", d.name, strings.to_string(said))
	return strings.to_string(b)
}

// A field's or variant's own comment, if it's on a line of its own: on a shared line, the comment is about the type or the one before.
own_comment :: proc(file: ^Source_File, at: Pos) -> string {
	start := at.offset
	for start > 0 && file.text[start - 1] != '\n' do start -= 1
	before := strings.trim_space(file.text[start:at.offset])
	return before == "" || before == "|" ? comment_at(file.text, at.offset) : ""
}

// Whether an expression is a value as it's written, which is what it is without running anything: a number, which can be negative, text with nothing
// put in it, `true` or `false`, a character, a variant that holds nothing, as `.Small` or `Size.Small`, or a list or a tuple of those. A default of an
// optional field is one too, as the `Some` around it is the compiler's.
is_written_value :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit, Dot_Name: return true
	case String_Lit: return len(v.parts) == 0
	case Unary: return v.op == .Neg && is_number_literal(v.value)
	case List_Lit:
		for item in v.items do if !is_written_value(item) do return false
		return true
	case Field_Expr:
		// `Size.Small` or `http.Status.NotFound`: a variant, named by its type.
		return len(v.name) > 0 && v.name[0] >= 'A' && v.name[0] <= 'Z' && is_type_path(v.base)
	case Record_Lit:
		// `(1, "a")`, a tuple, whose items are written values.
		if v.target == nil do return false
		target, is_name := v.target.v.(Ident)
		if !is_name || !strings.has_prefix(target.name, "$Tuple") do return false
		for f in v.fields do if f.value == nil || !is_written_value(f.value) do return false
		return true
	case Call:
		// What the checker made of a default for an optional field, `Some(7)` for `= 7`.
		callee, is_name := v.callee.v.(Ident)
		return is_name && callee.name == "Some" && len(v.args) == 1 && v.args[0].value != nil && is_written_value(v.args[0].value)
	}
	return false
}

@(private = "file")
is_number_literal :: proc(e: ^Expr) -> bool {
	#partial switch _ in e.v {
	case Int_Lit, Float_Lit: return true
	}
	return false
}

// `Size` or `http.Status`: a name and what's before it, each starting with a letter, which a variant's type is written as.
@(private = "file")
is_type_path :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident: return len(v.name) > 0 && v.name[0] >= 'A' && v.name[0] <= 'Z'
	case Field_Expr: return len(v.name) > 0 && v.name[0] >= 'A' && v.name[0] <= 'Z' && (is_type_path(v.base) || is_package_name(v.base))
	}
	return false
}

@(private = "file")
is_package_name :: proc(e: ^Expr) -> bool {
	name, is_name := e.v.(Ident)
	return is_name && len(name.name) > 0 && name.name[0] >= 'a' && name.name[0] <= 'z'
}

// What the record a view is of says about a view field's source: that field's own comment, or the method's. `ast` is the view's package's.
record_comment :: proc(file: ^Source_File, ast: ^File_AST, view: ^Type_Decl, name: string, called: bool) -> string {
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
	for p in ast.fns do if p.owner == target.name && p.name == from && !p.is_generated do return comment_at(source.text, p.pos.offset)
	return ""
}

// One thing read from a rule, as the Sloppy that makes its `Limit`: `.Minimum("1")`.
@(private = "file")
Rule_Limit :: struct {
	value: string,
}

// What can be read from a rule, as `Limit`s. Each readable part of an `&&` is said and the rest left out, so what's said can be looser than the rule but never tighter:
// a client is never told to refuse what a server would take. That's why an `||` is all or nothing: leaving out one side would refuse what that side allows.
@(private = "file")
write_rule_limits :: proc(b: ^strings.Builder, ast: ^File_AST, d: ^Type_Decl, rule: ^Expr) {
	if rule == nil || d.kind != .Distinct do return
	limits := make([dynamic]Rule_Limit, context.temp_allocator)
	read_rule(ast, d, rule, false, &limits)
	strings.write_string(b, limits_source(limits[:]))
}

// As list entries, in the order the rule has them. The same kind twice, as a prefix and a suffix are both a `Pattern`, is both.
@(private = "file")
limits_source :: proc(limits: []Rule_Limit) -> string {
	b := strings.builder_make(context.temp_allocator)
	for limit, i in limits do fmt.sbprintf(&b, "%s%s", i > 0 ? ", " : "", limit.value)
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
		fmt.sbprintf(&options, "%s[%s]", strings.builder_len(options) > 0 ? ", " : "", limits_source(limits[:]))
	}
	append(out, Rule_Limit{fmt.tprintf(".AnyOf([%s])", strings.to_string(options))})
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
	if is_self(d, side) {
		word: string
		#partial switch op {
		case .Gt: word = "ExclusiveMinimum"
		case .Ge: word = "Minimum"
		case .Lt: word = "ExclusiveMaximum"
		case .Le: word = "Maximum"
		}
		if word != "" do append(out, Rule_Limit{fmt.tprintf(".%s(%s)", word, quoted(literal))})
		return
	}
	if remainder, is_binary := side.v.(Binary); is_binary && remainder.op == .Rem {
		divisor, is_whole := strconv.parse_i64(rule_number(ast, remainder.right))
		if op == .Eq && literal == "0" && is_whole && divisor > 0 && is_self(d, remainder.left) && is_int_target(d) {
			append(out, Rule_Limit{fmt.tprintf(".MultipleOf(%d)", divisor)})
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
	if digits && lowest >= 0 do append(out, Rule_Limit{fmt.tprintf(".MinLength(%d)", lowest)})
	if highest >= 0 do append(out, Rule_Limit{fmt.tprintf(".MaxLength(%d)", highest)})
}

// A method of what a type of one string holds: called on `self.0`, or on `self`, which is the same unless the type has its own method of that
// name, and then it's that one.
@(private = "file")
held_string_method :: proc(ast: ^File_AST, d: ^Type_Decl, e: ^Expr) -> (name: string, call: Call, ok: bool) {
	call = e.v.(Call) or_return
	f := call.callee.v.(Field_Expr) or_return
	if !is_self(d, f.base) || !is_string_target(d) || call_trailing(call) != nil do return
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
	append(out, Rule_Limit{fmt.tprintf(".Pattern(%s)", quoted(pattern))})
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
	// The Sloppy that makes its `Constant`, or "" for what isn't a literal.
	literal :: proc(e: ^Expr) -> string {
		#partial switch v in e.v {
		case Int_Lit, Float_Lit, Unary:
			if text := number_text(e); text != "" do return fmt.tprintf("$Constant.Number(%s)", quoted(text))
		case Bool_Lit:
			return fmt.tprintf("$Constant.Flag(%v)", v.value)
		case Char_Lit:
			return fmt.tprintf("$Constant.Char(%s)", char_source(v.value))
		case String_Lit:
			if len(v.parts) == 0 do return fmt.tprintf("$Constant.Text(%s)", quoted(strings.concatenate(v.segments, context.temp_allocator)))
		case Dot_Name:
			// `.NotFound`, a variant named without its type, as an `http.Status` is.
			return fmt.tprintf("$Constant.Variant(%s)", quoted(v.name))
		case Field_Expr:
			// `http.Status.NotFound`, or `Status.NotFound`, said the same way.
			if len(v.name) > 0 && v.name[0] >= 'A' && v.name[0] <= 'Z' do return fmt.tprintf("$Constant.Variant(%s)", quoted(v.name))
		case Block_Expr:
			if len(v.block.stmts) == 1 {
				if body, is_expr := v.block.stmts[0].v.(Expr_Stmt); is_expr do return literal(body.expr)
			}
		}
		return ""
	}
	for f in ast.fns {
		// A method named `__` is a library's own, which isn't what the type says.
		if f.owner != d.name || !f.has_self || len(f.args) != 0 || f.is_generated || f.body == nil || strings.has_prefix(f.name, "$") do continue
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
		fmt.sbprintf(b, "%s$Literal {{ method: %s, variant: \"\", value: %s }}", strings.builder_len(b^) > 0 ? ", " : "", quoted(f.name), value == "" ? "None" : fmt.tprintf("Some(%s)", value))
	}
}

// A character as Sloppy writes one, with what can't be in its quotes escaped.
@(private = "file")
char_source :: proc(r: rune) -> string {
	switch r {
	case '\'': return "'\\''"
	case '\\': return "'\\\\'"
	case '\n': return "'\\n'"
	case '\t': return "'\\t'"
	case '\r': return "'\\r'"
	}
	return fmt.tprintf("'%c'", r)
}

// One for each variant an arm is for.
@(private = "file")
write_arm :: proc(b: ^strings.Builder, method: string, p: ^Pattern, value: string) {
	#partial switch v in p.v {
	case Pat_Alt:
		for option in v.options do write_arm(b, method, option, value)
	case Pat_Ctor:
		if len(v.parts) > 0 do fmt.sbprintf(b, "%s$Literal {{ method: %s, variant: %s, value: Some(%s) }}", strings.builder_len(b^) > 0 ? ", " : "", quoted(method), quoted(v.parts[len(v.parts) - 1]), value)
	}
}

@(private = "file")
marshal_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) -> string {
	says := says_marshal(d)
	if says == nil {
		// A view or a change gets its own here too, since what's made for another can call its methods by name (`$into`).
		if d.derived != nil && d.kind == .Record && on_the_wire_unasked(d) do return record_source(file, d)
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
	if !on_the_wire_unasked(d) || has_own_form(ast, d) || d.derived != nil || d.kind == .Distinct && is_primitive_name(d.target) do return ""
	text: string
	#partial switch d.kind {
	case .Record: text = record_source(file, d)
	case .Union: text = union_source(file, d)
	case .Distinct: text = new_type_source(file, ast, d)
	}
	return text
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

// Whether a type has its own `marshal` or `unmarshal`, meaning it has its own form on the wire, which is what `Marshal<W>` is for.
has_own_form :: proc(ast: ^File_AST, d: ^Type_Decl) -> bool {
	for f in ast.fns {
		if f.owner == d.name && !f.is_generated && (f.name == "marshal" || f.name == "unmarshal") do return true
	}
	return false
}

// Whether a type with its own form writes or reads JSON itself, with a `$writeJson` or a `$readJson` in its file, as `json.Value` does without
// going through its tree. Only the standard library can spell these, and then nothing is generated in its place.
@(private = "file")
declares_own :: proc(ast: ^File_AST, d: ^Type_Decl, name: string) -> bool {
	for f in ast.fns {
		if f.owner == d.name && !f.is_generated && f.name == name do return true
	}
	return false
}

// The methods generated for every type on the wire. Their bodies are checked when code generation first reaches one.
WIRE_METHODS :: []string{"$marshal", "$unmarshal", "$writeJson", "$readJson", "$writeJsonSpelled", "$readJsonSpelled", "$into", "$unmarshalInto", "$readJsonInto", "$readJsonSpelledInto", "$rule", "$literals"}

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
		return fmt.tprintf("$d.problem(%s, %s)\n", quoted(code), quoted(message))
	}
	listed := strings.builder_make(context.temp_allocator)
	for name, i in names do fmt.sbprintf(&listed, "%s%s", i > 0 ? ", " : "", quoted(name))
	return fmt.tprintf("$d.problemAt([%s], %s, %s)\n", strings.to_string(listed), quoted(code), quoted(message))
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
		if call_trailing(v) != nil do return false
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
	fmt.sbprintf(b, "fn %s.$unmarshal($wire: $Wire, $d: $Decoding): %s? {{\n", d.name, self_source(d))
}

// Reads every field before giving up on any, since a client wants to hear about all of them at once.
@(private = "file")
write_fields :: proc(b: ^strings.Builder, file: ^Source_File, fields: []Field_Decl) {
	for f, i in fields {
		type := source_of(file, f.type)
		if f.default != nil {
			fmt.sbprintf(b, "let $f%d: Option<%s> = if $has($fields, %s, $d) {{ $field<%s>($fields, %s, $d) }} else {{ Some(%s) }}\n", i, type, quoted(key_of(f)), type, quoted(key_of(f)), default_source(file, f))
			continue
		}
		fmt.sbprintf(b, "let $f%d = $field<%s>($fields, %s, $d)\n", i, type, quoted(key_of(f)))
	}
	for _, i in fields do fmt.sbprintf(b, "let $v%d = $f%d else {{ return None }}\n", i, i)
}

@(private = "file")
write_literal :: proc(b: ^strings.Builder, target: string, fields: []Field_Decl) {
	fmt.sbprintf(b, "%s {{ ", target)
	for f, i in fields do fmt.sbprintf(b, "%s%s: $v%d", i > 0 ? ", " : "", f.name, i)
	strings.write_string(b, " }")
}

// Which of a type's two JSON writers and readers is being written: the one with keys built in, used by `json.encode` and `json.decode`, or the one a `json.Format` uses,
// which asks the `$JsonOut` or `$JsonIn` how to spell each key. Only what a program reaches is lowered, so one that never uses a format has none of the second.
@(private = "file")
spelled_pass: bool

@(private = "file")
writer_name :: proc() -> string {return spelled_pass ? "$writeJsonSpelled" : "$writeJson"}

@(private = "file")
reader_name :: proc() -> string {return spelled_pass ? "$readJsonSpelled" : "$readJson"}

// Two fields a format would spell the same, as `userId` and `userID` are both `user_id`, would be one key twice, which can't be read back. So a type with them can't be
// written or read in a format that spells them, and says so when that's tried, since nothing tells the compiler whether it will be. One that leaves them as
// they're written, as `json.format(noneForm: .LeftOut)`, or an error's problem with no format, writes them as `json.encode` does.
@(private = "file")
spelling_clash :: proc(d: ^Type_Decl) -> string {
	clash :: proc(fields: []Field_Decl) -> string {
		// Each field's spellings, made once rather than for every pair.
		spellings := make([][len(CASINGS)]string, len(fields), context.temp_allocator)
		for f, i in fields do for casing in 1 ..< len(CASINGS) do spellings[i][casing] = spell(key_of(f), casing)
		for f, i in fields {
			for g, j in fields[:i] {
				for casing in 1 ..< len(CASINGS) {
					if spellings[i][casing] == spellings[j][casing] do return fmt.tprintf("`%s` and `%s` are both `%s` in %s, so a format can't write them", key_of(g), key_of(f), spellings[i][casing], CASINGS[casing])
				}
			}
		}
		return ""
	}
	if found := clash(d.fields); found != "" do return found
	for v in d.variants do if found := clash(v.fields); found != "" do return found
	return ""
}

// A format's writer for a type with no keys, which is the plain one, since an interface that asks for a type's wire methods can ask for both. Its reader is left out: the code generator falls back to the plain one.
@(private = "file")
write_keyless :: proc(b: ^strings.Builder, d: ^Type_Decl) -> bool {
	fmt.sbprintf(b, "fn %s.$writeJsonSpelled(self, $o: $JsonOut) {{\n$writeJson(self, $o)\n}}\n", d.name)
	return true
}

// The start of a format's writer for a type with fields a casing would spell the same: it says why, unless the format leaves names as they're written.
@(private = "file")
write_clash_guard :: proc(b: ^strings.Builder, d: ^Type_Decl, why: string) {
	if why != "" do fmt.sbprintf(b, "if $jsonSpells($o) {{\npanic(%s)\n}}\n", quoted(fmt.tprintf("`%s`: %s", d.name, why)))
}

// A format's reader for a type that can't have one, which says why when called.
@(private = "file")
write_clash_reader :: proc(b: ^strings.Builder, d: ^Type_Decl, why: string) {
	write_read_header(b, d)
	fmt.sbprintf(b, "panic(%s)\n}}\n", quoted(fmt.tprintf("`%s`: %s", d.name, why)))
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

// What each `format.Casing` is called in a message, by the number `Casing.$number` gives it.
@(private = "file")
CASINGS := [5]string{"as written", "snake_case", "kebab-case", "PascalCase", "camelCase"}

// `$spell` in the prelude, which says why, for the keys a writer has built in. tests/run/json_format.slop holds the two to the same answers.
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

// `$respell` in the prelude, for snake_case and kebab-case.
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

// A format's writer's fields, each key in all five spellings, and the tag as the `$JsonOut` has it. A variant's fields go with its tag, so a field the format would spell as its tag is refused.
@(private = "file")
write_spelled_entries :: proc(b: ^strings.Builder, tag: string, fields: []string, values: []string) {
	pending := "{"
	if tag != "" {
		fmt.sbprintf(b, "$jsonTag($o, \"{{\", %s, \"%s\")\n", quoted(fmt.tprintf(`"%s"`, tag)), variant_spellings(fields))
		pending = ""
	}
	for name, i in fields {
		comma := i > 0 || tag != "" ? "," : ""
		if spellings, differ := spelled(name, fmt.tprintf("%s%s\"", pending, comma), "\":"); differ {
			fmt.sbprintf(b, "$jsonKey($o, %s)\n", spellings)
		} else {
			fmt.sbprintf(b, "$jsonRaw($o, %s)\n", spellings)
		}
		fmt.sbprintf(b, "$writeJsonSpelled(%s, $o)\n", values[i])
		pending = ""
	}
	fmt.sbprintf(b, "$jsonRaw($o, %s)\n", quoted(fmt.tprintf("%s}}", pending)))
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
	if !spelled_pass do return fmt.tprintf("$jsonInKeyIs($r, %s)", quoted(name))
	literal, differ := spelled(name, "", "")
	return fmt.tprintf("%s($r, %s)", differ ? "$jsonInKeySpelled" : "$jsonInKeyIs", literal)
}

// What a field is called on the wire: its name, unless a view gave it a key that can't be one.
key_of :: proc(f: Field_Decl) -> string {
	return f.wire != "" ? f.wire : f.name
}

// Whether a key could be a field's name: letters of any script, digits and `_`, as `$spellable` has it. One that couldn't, as `user-id`, is a view's own, and a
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
	fmt.sbprintf(b, "fn %s.%s($r: $JsonIn): %s? {{\n", d.name, reader_name(), self_source(d))
}

// Reads one object's fields, in any order, into `$v0` and on; `$jsonInObject` has already been called. Anything wrong just gives up. A key that appears twice makes the
// object invalid, which `$seen` and `$jsonInNote` watch for, or past 60 fields, more than there are bits for, whether the field was read already. This is a
// format's, and the prelude's `$readJsonFields` is the plain one.
@(private = "file")
write_read_fields :: proc(b: ^strings.Builder, fields: []Read_Field, mark := "") { // `mark` is where what's already been noted about this object starts, if something has
	bits := len(fields) <= 60
	read :: proc(bits: bool, i: int, yes: bool) -> string {
		if bits do return fmt.tprintf("$seen & %d %s 0", u64(1) << uint(i), yes ? "!=" : "==")
		return fmt.tprintf("$f%d.%s()", i, yes ? "isSome" : "isNone")
	}
	for f, i in fields do fmt.sbprintf(b, "var $f%d: Option<%s> = None\n", i, f.type)
	if bits do strings.write_string(b, "var $seen = 0\n")
	fmt.sbprintf(b, "let $mark = %s\n", mark != "" ? mark : "$jsonInMark($r)")
	strings.write_string(b, "while true {\nlet $k = $jsonInKey($r)\nif $k == 0 { break }\nif $k < 0 { return None }\n")
	for f, i in fields {
		fmt.sbprintf(b, "if %s {{\nif %s {{ return None }}\n", key_test(f.name), read(bits, i, true))
		if bits do fmt.sbprintf(b, "$seen = $seen | %d\n", u64(1) << uint(i))
		fmt.sbprintf(b, "$f%d = %s<%s>($r)\nif $f%d.isNone() {{ return None }}\ncontinue\n}}\n", i, reader_name(), f.type, i)
	}
	strings.write_string(b, "if !$jsonInNote($r, $mark) || !$jsonInSkip($r, $mark) { return None }\n}\n$jsonInLeave($r, $mark)\n")
	for f, i in fields {
		fmt.sbprintf(b, "if %s {{ ", read(bits, i, false))
		if f.default != "" do fmt.sbprintf(b, "$f%d = Some(%s)", i, f.default)
		else do fmt.sbprintf(b, "$f%d = $jsonAbsent<%s>()", i, f.type)
		strings.write_string(b, " }\n")
	}
	for _, i in fields do fmt.sbprintf(b, "let $v%d = $f%d else {{ return None }}\n", i, i)
}

@(private = "file")
record_source :: proc(file: ^Source_File, d: ^Type_Decl) -> string {
	b := strings.builder_make(context.temp_allocator)
	// A change is JSON Merge Patch: a kept field is left out, which the prelude's `$marshalChanges` does. It's written from that tree and
	// read into one, since the readers that go straight from text know nothing of leaving a field out. What it's read from can't name a
	// field of the changed type that the change doesn't list, since the sender expected that to change.
	changes := d.derived != nil && d.derived.changes
	if changes {
		fmt.sbprintf(&b, "fn %s.$marshal(self): $Wire {{\nreturn $marshalChanges(self)\n}}\n", d.name)
		fmt.sbprintf(&b, "fn %s.$writeJson(self, $o: $JsonOut) {{\n$writeJsonVia(self, $o)\n}}\n", d.name)
		write_header(&b, d)
		strings.write_string(&b, "let $fields = $d.fields($wire) else { return None }\nlet $before = $d.problems.length\n")
		for name in d.derived.hidden do fmt.sbprintf(&b, "$notPatchable($fields, %s, $d)\n", quoted(name))
		write_fields(&b, file, d.fields)
		strings.write_string(&b, "if $d.problems.length > $before { return None }\n")
		strings.write_string(&b, "return Some(")
		write_literal(&b, d.name, d.fields)
		strings.write_string(&b, ")\n}\n")
		return strings.to_string(b)
	}
	// The tree is the prelude's `$marshalRecord`, which the code generator calls directly; this is what an interface's table holds.
	fmt.sbprintf(&b, "fn %s.$marshal(self): $Wire {{\nreturn $marshalRecord(self)\n}}\n", d.name)
	// The plain writer and reader are the prelude's `$writeJsonRecord` and `$readJsonRecord`, and the tree reader its `$unmarshalRecord`, made for each
	// record that's written or read. A format's are made here.
	if d.derived == nil {
		declare_format(&b, d)
		return strings.to_string(b)
	}
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		clash := spelled ? spelling_clash(d) : ""
		if spelled do write_record_writer(&b, d)
		if clash != "" do write_clash_reader(&b, d, clash)
		else do write_view_reader(&b, file, d)
	}
	write_view_tree_reader(&b, file, d)
	return strings.to_string(b)
}

@(private = "file")
write_record_writer :: proc(b: ^strings.Builder, d: ^Type_Decl) {
	names := make([dynamic]string, context.temp_allocator)
	values := make([dynamic]string, context.temp_allocator)
	for f in d.fields {
		append(&names, key_of(f))
		append(&values, fmt.tprintf("self.%s", f.name))
	}
	fmt.sbprintf(b, "fn %s.%s(self, $o: $JsonOut) {{\n", d.name, writer_name())
	write_clash_guard(b, d, spelling_clash(d))
	write_spelled_entries(b, "", names[:], values[:])
	strings.write_string(b, "}\n")
}

@(private = "file")
write_record_reader :: proc(b: ^strings.Builder, file: ^Source_File, d: ^Type_Decl) {
	if clash := spelling_clash(d); clash != "" {
		write_clash_reader(b, d, clash)
		return
	}
	write_read_header(b, d)
	strings.write_string(b, "if !$jsonInObject($r) { return None }\n")
	write_read_fields(b, read_fields_of(file, d.fields))
	strings.write_string(b, "let $made = ")
	write_literal(b, d.name, d.fields)
	strings.write_string(b, "\n")
	if d.rule != nil do fmt.sbprintf(b, "if !%s($made) {{ return None }}\n", rule_fn_name(d.name))
	strings.write_string(b, "return Some($made)\n}\n")
}

// A view is read back into what it's of: its fields are read, what its methods gave is ignored, what it's of is made from them and checked
// against its rule, and the view is made from that again, so a client can send back what it was given. Each reader has a twin that stops at
// what it's of, as `$into` does for a view already made, and `Marshal<View>` on what it's of reads with those. A view that leaves out a field
// of what it's of can only be written and has no readers; the checker says so where one would be read.
@(private = "file")
View_Read :: struct {
	fields: []Field_Decl, // what's read: the view's fields that aren't what a method gave
	of:     string, // what it's of, as it's written here, with what a generic one is given
	made:   string, // that, as a literal made from `$v0` and on
}

@(private = "file")
view_read :: proc(file: ^Source_File, d: ^Type_Decl) -> (out: View_Read, ok: bool) {
	if d.derived == nil || d.derived.changes || d.derived.target == nil || d.derived.rest || view_left_out(d) != "" do return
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
			value := fmt.tprintf("$v%d", at[item.name])
			// Through a view of its own, which is made back into what that's of; each item of a list and what an optional holds go the same way.
			if item.type != nil do value = d.fields[i].type == item.type ? fmt.tprintf("%s.$into()", value) : fmt.tprintf("%s.map($e => $e.$into())", value)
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
	fmt.sbprintf(b, "fn %s.%s($r: $JsonIn): %s? {{\nlet $t = %s($r) else {{ return None }}\nreturn Some(%s.from($t))\n}}\n", d.name, reader_name(), self_source(d), static_call(d, fmt.tprintf("%sInto", reader_name())), d.name)
	fmt.sbprintf(b, "%sfn %s.%sInto($r: $JsonIn): %s? {{\nif !$jsonInObject($r) {{ return None }}\n", d.is_pub ? "pub " : "", d.name, reader_name(), read.of)
	write_read_fields(b, read_fields_of(file, read.fields))
	fmt.sbprintf(b, "let $made = %s\n", read.made)
	if d.derived.target.rule != nil do strings.write_string(b, "if !$made.$holds() { return None }\n")
	strings.write_string(b, "return Some($made)\n}\n")
}

@(private = "file")
write_view_tree_reader :: proc(b: ^strings.Builder, file: ^Source_File, d: ^Type_Decl) {
	read, ok := view_read(file, d)
	if !ok do return
	visible := d.is_pub ? "pub " : ""
	write_header(b, d)
	fmt.sbprintf(b, "let $t = %s($wire, $d) else {{ return None }}\nreturn Some(%s.from($t))\n}}\n", static_call(d, "$unmarshalInto"), d.name)
	fmt.sbprintf(b, "%sfn %s.$unmarshalInto($wire: $Wire, $d: $Decoding): %s? {{\nlet $fields = $d.fields($wire) else {{ return None }}\n", visible, d.name, read.of)
	write_fields(b, file, read.fields)
	fmt.sbprintf(b, "let $made = %s\n", read.made)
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
		said := simple && len(reads) > 0 ? fmt.tprintf("$d.problemAt([%s], %s, %s)", strings.to_string(named), quoted(code), quoted(message)) : fmt.tprintf("$d.problem(%s, %s)", quoted(code), quoted(message))
		fmt.sbprintf(b, "if !$made.$holds() {{\n%s\nreturn None\n}}\n", said)
	}
	strings.write_string(b, "return Some($made)\n}\n")
	fmt.sbprintf(b, "%sfn %s.$into(self): %s {{\n", visible, d.name, read.of)
	for f, i in read.fields do fmt.sbprintf(b, "let $v%d = self.%s\n", i, f.name)
	fmt.sbprintf(b, "return %s\n}}\n", read.made)
}

// A union of names is a string on the wire. One with anything in it is an object saying which it is, with its fields beside that, or
// its one value in `value`.
@(private = "file")
union_source :: proc(file: ^Source_File, d: ^Type_Decl) -> string {
	only_names := true
	for v in d.variants do only_names = only_names && len(v.fields) == 0 && len(v.payload) == 0
	b := strings.builder_make(context.temp_allocator)

	// The tree is the prelude's `$marshalNames` or `$marshalUnion`, as with a record's.
	fmt.sbprintf(&b, "fn %s.$marshal(self): $Wire {{\nreturn %s(self)\n}}\n", d.name, only_names ? "$marshalNames" : "$marshalUnion")
	// The plain writer and reader are the prelude's `$writeJsonNames` and `$readJsonNames`, or `$writeJsonUnion` and `$readJsonUnion`, and the tree reader
	// its `$unmarshalNames` or `$unmarshalUnion`, made for each union that's written or read. A format's are made here. A union of names has no keys, so a
	// format writes and reads it with the plain ones, which the code generator falls back to.
	if only_names do write_keyless(&b, d)
	else do declare_format(&b, d)
	return strings.to_string(b)
}

@(private = "file")
write_union_writer :: proc(b: ^strings.Builder, d: ^Type_Decl) {
	fmt.sbprintf(b, "fn %s.%s(self, $o: $JsonOut) {{\n", d.name, writer_name())
	write_clash_guard(b, d, spelling_clash(d))
	strings.write_string(b, "match self {\n")
	for v in d.variants {
		switch {
		case len(v.fields) > 0:
			fmt.sbprintf(b, "%s.%s {{ ", d.name, v.name)
			names := make([dynamic]string, context.temp_allocator)
			values := make([dynamic]string, context.temp_allocator)
			for f, i in v.fields {
				fmt.sbprintf(b, "%s%s: $v%d", i > 0 ? ", " : "", f.name, i)
				append(&names, f.name)
				append(&values, fmt.tprintf("$v%d", i))
			}
			strings.write_string(b, " } => {\n")
			write_spelled_entries(b, v.name, names[:], values[:])
			strings.write_string(b, "}\n")
		case len(v.payload) > 0:
			fmt.sbprintf(b, "%s.%s($v0) => {{\n", d.name, v.name)
			write_spelled_entries(b, v.name, []string{"value"}, []string{"$v0"})
			strings.write_string(b, "}\n")
		case:
			fmt.sbprintf(b, "%s.%s => {{\n", d.name, v.name)
			write_spelled_entries(b, v.name, nil, nil)
			strings.write_string(b, "}\n")
		}
	}
	strings.write_string(b, "}\n}\n")
}

@(private = "file")
write_union_reader :: proc(b: ^strings.Builder, file: ^Source_File, d: ^Type_Decl) {
	if clash := spelling_clash(d); clash != "" {
		write_clash_reader(b, d, clash)
		return
	}
	write_read_header(b, d)
	strings.write_string(b, "if !$jsonInObject($r) || $jsonInKey($r) != 1 || !$jsonInTagIs($r) { return None }\nlet $tagMark = $jsonInMark($r)\nif !$jsonInNote($r, $tagMark) { return None }\nlet $tag = $jsonInText($r) else { return None }\n")
	for v in d.variants {
		fmt.sbprintf(b, "if $tag == %s {{\n", quoted(v.name))
		own := make([dynamic]string, context.temp_allocator)
		for f in v.fields do append(&own, f.name)
		if len(v.payload) > 0 do append(&own, "value")
		if len(own) > 0 do fmt.sbprintf(b, "$jsonInTagFree($r, %s, \"%s\")\n", quoted(v.name), variant_spellings(own[:]))
		switch {
		case len(v.fields) > 0:
			write_read_fields(b, read_fields_of(file, v.fields), "$tagMark")
			strings.write_string(b, "return Some(")
			write_literal(b, fmt.tprintf("%s.%s", d.name, v.name), v.fields)
			strings.write_string(b, ")\n")
		case len(v.payload) > 0:
			one := []Read_Field{{"value", source_of(file, v.payload[0]), ""}}
			write_read_fields(b, one, "$tagMark")
			fmt.sbprintf(b, "return Some(%s.%s($v0))\n", d.name, v.name)
		case:
			write_read_fields(b, nil, "$tagMark")
			fmt.sbprintf(b, "return Some(%s.%s)\n", d.name, v.name)
		}
		strings.write_string(b, "}\n")
	}
	strings.write_string(b, "return None\n}\n")
}

// Its base on the wire, so what it holds still has to pass its rule, or whatever `of` the type has written for itself.
@(private = "file")
new_type_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) -> string {
	base := source_of(file, d.target)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "fn %s.$marshal(self): $Wire {{\nreturn $marshal(self.%s)\n}}\n", d.name, held_name(d))
	// A type holding a primitive has no keys, so a format uses the plain writer and reader, which the code generator falls back to.
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		if spelled && is_primitive_name(d.target) && write_keyless(&b, d) do continue
		fmt.sbprintf(&b, "fn %s.%s(self, $o: $JsonOut) {{\n%s(self.%s, $o)\n}}\n", d.name, writer_name(), writer_name(), held_name(d))
		write_read_header(&b, d)
		fmt.sbprintf(&b, "let $raw = %s<%s>($r) else {{ return None }}\n", reader_name(), base)
		switch {
		case d.rule == nil:
			fmt.sbprintf(&b, "return Some(%s($raw))\n}}\n", d.name)
		case takes_what_is_on_the_wire(file, ast, d):
			fmt.sbprintf(&b, "return match %s.of($raw) {{\nOk($v) => Some($v)\nErr(_) => None\n}}\n}}\n", d.name)
		case:
			fmt.sbprintf(&b, "let $made = %s($raw)\nif !%s($made) {{ return None }}\nreturn Some($made)\n}}\n", d.name, rule_fn_name(d.name))
		}
	}
	write_header(&b, d)
	fmt.sbprintf(&b, "let $raw = $unmarshal<%s>($wire, $d) else {{ return None }}\n", base)
	switch {
	case d.rule == nil:
	case takes_what_is_on_the_wire(file, ast, d):
		fmt.sbprintf(&b, "return $passed(%s.of($raw), $d)\n}}\n", d.name)
		return strings.to_string(b)
	case:
		// A value made in a decoder isn't checked against its rule as it's made, since this checks it and says why a client's value isn't one.
		fmt.sbprintf(&b, "let $made = %s($raw)\nif !%s($made) {{\n%sreturn None\n}}\nreturn Some($made)\n}}\n", d.name, rule_fn_name(d.name), invalid_source(d, held_fields_on_the_wire(ast, d)))
		return strings.to_string(b)
	}
	fmt.sbprintf(&b, "return Some(%s($raw))\n}}\n", d.name)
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
	fmt.sbprintf(&b, "fn %s.$marshal(self): $Wire {{\nreturn $marshal(%s.from(self))\n}}\n", d.name, view)
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		fmt.sbprintf(&b, "fn %s.%s(self, $o: $JsonOut) {{\n%s(%s.from(self), $o)\n}}\n", d.name, writer_name(), writer_name(), view)
		write_read_header(&b, d)
		fmt.sbprintf(&b, "return %s.%sInto%s($r)\n}}\n", view, reader_name(), given)
	}
	write_header(&b, d)
	fmt.sbprintf(&b, "return %s.$unmarshalInto%s($wire, $d)\n}}\n", view, given)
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
	fmt.sbprintf(&b, "fn %s.$marshal(self): $Wire {{\nreturn $marshal(self.marshal())\n}}\n", d.name)
	for spelled in ([]bool{false, true}) {
		spelled_pass = spelled
		defer spelled_pass = false
		if spelled && is_primitive_name(wire) && write_keyless(&b, d) do continue
		if !declares_own(ast, d, writer_name()) do fmt.sbprintf(&b, "fn %s.%s(self, $o: $JsonOut) {{\n%s(self.marshal(), $o)\n}}\n", d.name, writer_name(), writer_name())
		if declares_own(ast, d, reader_name()) do continue
		write_read_header(&b, d)
		fmt.sbprintf(&b, "let $raw = %s<%s>($r) else {{ return None }}\nreturn match %s.unmarshal($raw) {{\nOk($v) => Some($v)\nErr(_) => None\n}}\n}}\n", reader_name(), source_of(file, wire), d.name)
	}
	write_header(&b, d)
	fmt.sbprintf(&b, "let $raw = $unmarshal<%s>($wire, $d) else {{ return None }}\n", source_of(file, wire))
	fmt.sbprintf(&b, "return $passed(%s.unmarshal($raw), $d)\n}}\n", d.name)
	return strings.to_string(b)
}

// A tuple is a list of exactly its length on the wire, as `[1, "a"]`. There's one tuple type per length and no way to write a function for all of them, so the prelude's
// `$marshal$Tuple2` and the rest are written out here, the same seven for each length. They go after everything else in the prelude, so nothing before them is renumbered.
tuple_marshal_source :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for size in 2 ..= MAX_TUPLE {
		params, bound, built := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
		for i in 0 ..< size {
			fmt.sbprintf(&params, "%sT%d", i > 0 ? ", " : "", i)
			fmt.sbprintf(&bound, "%sT%d: Marshal", i > 0 ? ", " : "", i)
			fmt.sbprintf(&built, "%s$a%d", i > 0 ? ", " : "", i)
		}
		name := tuple_name(size)
		generic, tuple := strings.to_string(bound), strings.to_string(params)
		fmt.sbprintf(&b, "fn $marshal%s<%s>(value: (%s)): $Wire {{\nreturn $Wire.Items([", name, generic, tuple)
		for i in 0 ..< size do fmt.sbprintf(&b, "%s$marshal(value[%d])", i > 0 ? ", " : "", i)
		strings.write_string(&b, "])\n}\n")
		// Every item is read before giving up, so a client hears of each that's wrong.
		fmt.sbprintf(&b, "fn $unmarshal%s<%s>(wire: $Wire, d: $Decoding): (%s)? {{\nlet items = $tupleItems(wire, d, %d) else {{ return None }}\n", name, generic, tuple, size)
		for i in 0 ..< size do fmt.sbprintf(&b, "let $v%d = $tupleItem<T%d>(items, %d, d)\n", i, i, i)
		strings.write_string(&b, "if ")
		for i in 0 ..< size do fmt.sbprintf(&b, "%slet $a%d = $v%d", i > 0 ? ", " : "", i, i)
		fmt.sbprintf(&b, " {{ return Some((%s)) }}\nreturn None\n}}\n", strings.to_string(built))
		for writer in ([]string{"$writeJson", "$writeJsonSpelled"}) {
			fmt.sbprintf(&b, "fn %s%s<%s>(value: (%s), out: $JsonOut) {{\nsl_json_raw(out, \"[\")\n", writer, name, generic, tuple)
			for i in 0 ..< size do fmt.sbprintf(&b, "%s%s(value[%d], out)\n", i > 0 ? "sl_json_raw(out, \",\")\n" : "", writer, i)
			strings.write_string(&b, "sl_json_raw(out, \"]\")\n}\n")
		}
		// Anything but exactly this many items gives up, and the long way says why.
		for reader in ([]string{"$readJson", "$readJsonSpelled"}) {
			fmt.sbprintf(&b, "fn %s%s<%s>(r: $JsonIn): (%s)? {{\nif !sl_json_in_array(r) {{ return None }}\n", reader, name, generic, tuple)
			for i in 0 ..< size do fmt.sbprintf(&b, "if sl_json_in_item(r) <= 0 {{ return None }}\nlet $a%d = %s<T%d>(r) else {{ return None }}\n", i, reader, i)
			fmt.sbprintf(&b, "if sl_json_in_item(r) != 0 {{ return None }}\nreturn Some((%s))\n}}\n", strings.to_string(built))
		}
	}
	return strings.to_string(b)
}
