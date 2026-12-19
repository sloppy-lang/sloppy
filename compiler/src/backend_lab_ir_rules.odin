package sloppy

import "core:fmt"
import "core:strconv"
import "core:strings"

// These queries depend only on checked declarations and the caller's
// substitutions. No call or source-language constant runner is needed.
lab_ir_metadata :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	t := res.f.name == "ownPackages" ? t_void : lab_plan_type(res.to[0])
	if !lab_result_closed(t) do return 0, false
	name := res.f.name
	d := t.kind == .Named ? t.info.type_decl : nil
	text := ""
	switch name {
	case "$anyNearest":
		// Which of a union's variants a value can end soonest in, as builtin_body says.
		return lab_add(l, {op = .Const, kind = .I64, value = i64(any_nearest(lab_canon(t)))}), true
	case "$mark":
		lab_ir_mark(res)
		return lab_add(l, {op = .Const, kind = .I64}), true
	case "$marked", "$isType", "$isVoid":
		yes := lab_ir_condition(e) or_return
		return lab_add(l, {op = .Const, kind = .Bool, value = yes ? 1 : 0}), true
	case "ruleOf", "literalsOf":
		f := declaration_fact(lab_canon(t), name)
		ready_body(f)
		if f.state != .Done || f.decl.body == nil || len(f.decl.body.stmts) != 1 do return 0, false
		r, ok := f.decl.body.stmts[0].v.(Return_Stmt)
		if !ok || !resolved_data(r.value) || !types_equal(r.value.type, lab_body_type(l, e)) do return 0, false
		return lab_ir_static(l, e, r.value, r.value.type)
	case "$ruleReads", "interfacesOf", "ownPackages":
		fields: []string
		if name == "interfacesOf" {
			fields = declared_interfaces(lab_canon(t))
		} else if name == "ownPackages" {
			fields = own_packages()
		} else if d != nil && d.rule != nil {
			if names, simple := rule_reads(d); simple do fields = names
		}
		items := make([]^Expr, len(fields))
		for _, i in fields {
			items[i] = new(Expr)
			items[i]^ = {type = t_string, pos = e.pos, v = String_Lit{segments = fields[i:i+1]}}
		}
		return lab_list_literal(l, e, List_Lit{items = items})
	case "$ruleCode", "$ruleMessage":
		if d != nil && d.rule != nil {
			if name == "$ruleCode" do text = d.rule_code != "" ? d.rule_code : "invalid"
			else do text = d.rule_message != "" ? d.rule_message : "this value isn't valid"
		}
	case "$variantNames":
		if t.kind != .Named do return 0, false
		names := make([]string, len(t.info.variants), context.temp_allocator)
		for v, i in t.info.variants do names[i] = v.name
		if len(names) > 12 do text = aprintf("%d names, from %s to %s", len(names), names[0], names[len(names)-1])
		else do text = strings.join(names, ", ")
	case "$ruleWritten": text = strings.clone(rule_written(lab_canon(t)))
	case "nameOf": text = strings.clone(lab_described(t))
	case "docOf": text = strings.clone(type_doc(lab_canon(t)))
	case: return 0, false
	}
	return lab_literal(l, text), true
}

// The predicate on a checked constructor or arithmetic result is an
// ordinary checked function. A failed predicate panics at the operation.
lab_ir_check_value :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, value: int) -> (int, bool) {
	if gf.fc.callers_place do return 0, false
	rule := rule_of(t.info)
	if rule == nil || len(rule.tparams) != len(t.args) do return 0, false
	ready_body(rule)
	gf.at = e
	gf.fc.lab_rules[e] = {instance = lab_ir_instance(rule, rule.tparams, t.args), why = lab_ir_rule_message(t.info)}
	return lab_check_rule(l, e, t, value)
}

lab_ir_rule_message :: proc(info: ^Named_Info) -> string {
	return aprintf("this isn't a valid `%s`, which has to satisfy `%s`", info.name, info.type_decl.rule_text)
}

// Ask the checked $why expression on the same primitive leaf the runner
// would receive. Leave the rest for the IR evaluator, including requests
// from unreachable functions.
lab_ir_rules :: proc(file: ^Source_File) {
	if len(pending_rules) == 0 && len(comptime_uses) == 0 do return
	for wrong in files_with_errors(file) do for d in wrong.diagnostics do if !d.broken_rule do return
	kept := 0
	for p in pending_rules {
		if holds, known := lab_rule_holds(p); !known {
			pending_rules[kept] = p
			kept += 1
		} else if holds {
			p.expr.rule_proved = true
		} else {
			message, help := rule_broken(p.info.name, p.info.type_decl)
			rule_said(p, message, help)
		}
	}
	resize(&pending_rules, kept)
	kept = 0
	for use in comptime_uses {
		for loop in use.f.decl.value_loops {
			if loop.eval != "" && !lab_rule_loop(use, loop) {
				comptime_uses[kept] = use
				kept += 1
				break
			}
		}
	}
	resize(&comptime_uses, kept)
}

@(private = "file")
lab_rule_holds :: proc(p: Pending_Rule) -> (holds, known: bool) {
	d := p.info.type_decl
	f := p.info.pkg.fns[rule_why_name(p.info.name)]
	if len(p.leaves) != 1 || len(d.params) != 0 || f == nil || len(f.bindings) != 1 || prune(f.ret) != t_bool {return false, false}
	value: Rule_Value
	switch rule_plain_part(d.target) {
	case "string":
		// The runner reads each leaf with strlen. Don't prove a different
		// predicate on the untruncated text (also true for value loops).
		if strings.index_byte(p.leaves[0], 0) >= 0 do return false, false
		value = p.leaves[0]
	case "int":
		n, ok := strconv.parse_i64(p.leaves[0])
		if !ok do return false, false
		value = n
	case "bool": value = p.leaves[0] == "true"
	case: return false, false
	}
	budget := 128
	return lab_rule_value(d.rule, f.bindings[0], value, &budget).(bool)
}

// Only single-expression helpers on primitive values. In particular an
// unknown left operand must stop evaluation even if the right would settle
// the predicate: the call might panic. Bound recursion and total work.
@(private = "file")
lab_rule_value :: proc(e: ^Expr, param: ^Binding, arg: Rule_Value, budget: ^int) -> Rule_Value {
	if e == nil || budget^ <= 0 do return nil
	budget^ -= 1
	t := prune(e.type)
	if t != t_int && t != t_string && t != t_bool do return nil
	#partial switch v in e.v {
	case Ident:
		if local, ok := e.res.(Res_Local); ok && local.binding == param do return arg
	case Field_Expr:
		if local, ok := v.base.res.(Res_Local); ok && local.binding == param && param.held &&
		   is_held_name(prune(param.type).info.type_decl, v.name) {return arg}
		if v.name == "length" {
			if s, ok := lab_rule_value(v.base, param, arg, budget).(string); ok do return i64(len(s))
		}
	case String_Lit:
		if len(v.parts) == 0 && len(v.segments) == 1 do return v.segments[0]
	case Bool_Lit: return v.value
	case Int_Lit:
		if t == t_int {
			if n, ok := strconv.parse_i64(v.text); ok do return n
		}
	case Unary:
		if v.op == .Not {
			if b, ok := lab_rule_value(v.value, param, arg, budget).(bool); ok do return !b
		}
	case Binary:
		left := lab_rule_value(v.left, param, arg, budget)
		if left == nil do return nil
		if v.op == .And || v.op == .Or {
			b, ok := left.(bool)
			if !ok do return nil
			if b == (v.op == .Or) do return b
			return lab_rule_value(v.right, param, arg, budget)
		}
		return rule_binary(v.op, left, lab_rule_value(v.right, param, arg, budget))
	case Call:
		r, ok := e.res.(Res_Call)
		if !ok || r.f == nil || call_made(v) != nil do return nil
		f := r.f
		if r.receiver == nil {
			if f.owner != nil || f.decl == nil || f.decl.reads_types || len(f.tparams) != 0 || len(f.bindings) != 1 || len(r.slots) != 1 ||
			   f.decl.body == nil || len(f.decl.body.stmts) != 1 || r.slots[0] == nil ||
			   prune(f.params[0].type) != prune(r.slots[0].type) {return nil}
			ret, returns := f.decl.body.stmts[0].v.(Return_Stmt)
			if !returns do return nil
			x := lab_rule_value(r.slots[0], param, arg, budget)
			if x == nil do return nil
			return lab_rule_value(ret.value, f.bindings[0], x, budget)
		}
		if f.pkg != c.prelude || f.owner == nil || f.owner.name != "string" do return nil
		s, text := lab_rule_value(r.receiver, param, arg, budget).(string)
		if !text do return nil
		switch f.name {
		case "isEmpty": return len(s) == 0
		case "isDigits":
			for i in 0 ..< len(s) do if s[i] < '0' || s[i] > '9' do return false
			return len(s) > 0
		case "trim":
			if len(r.slots) != 1 do return nil
			if r.slots[0] != nil {
				ascii, known := lab_rule_value(r.slots[0], param, arg, budget).(bool)
				if !known do return nil
				if ascii do return strings.trim(s, " \t\n\v\f\r")
			}
			return strings.trim_space(s)
		case "contains", "startsWith", "endsWith":
			part, known := lab_rule_value(r.slots[0], param, arg, budget).(string)
			if !known do return nil
			if f.name == "contains" do return strings.contains(s, part)
			if f.name == "startsWith" do return strings.has_prefix(s, part)
			return strings.has_suffix(s, part)
		}
	}
	return nil
}

// value_loop_source with one comptime string: let x = $leaves[0];
// return $ctSaid(x.split(...)). Match $source's escaping, including '$'.
@(private = "file")
lab_rule_loop :: proc(use: Comptime_Use, loop: Value_Loop) -> bool {
	f := use.f.pkg.fns[loop.eval]
	if f == nil || f.decl.not_asked || len(f.tparams) != 0 || len(use.leaves) != 1 || len(f.decl.body.stmts) != 2 do return false
	if strings.index_byte(use.leaves[0], 0) >= 0 do return false
	for p in use.f.params do if p.comptime && prune(p.type) != t_string do return false
	body := f.decl.body.stmts
	binding := c.bindings[body[0]]
	ret, returns := body[1].v.(Return_Stmt)
	if binding == nil || !returns || ret.value == nil do return false
	said, ok := ret.value.res.(Res_Call)
	if !ok || said.f.pkg != c.prelude || said.f.name != "$ctSaid" || len(said.slots) != 1 do return false
	split, method := said.slots[0].res.(Res_Call)
	if !method || split.f.pkg != c.prelude || split.f.owner == nil || split.f.owner.name != "string" ||
	   split.f.name != "split" || len(split.slots) != 1 {return false}
	budget := 128
	text, known := lab_rule_value(split.receiver, binding, use.leaves[0], &budget).(string)
	sep, given := lab_rule_value(split.slots[0], binding, use.leaves[0], &budget).(string)
	if !known || !given || len(text) > 65536 do return false
	b := strings.builder_make()
	strings.write_byte(&b, '[')
	for part, i in strings.split(text, sep, context.temp_allocator) {
		if i >= 256 do return false
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_byte(&b, '"')
		for j in 0 ..< len(part) {
			switch ch := part[j]; ch {
			case '"', '\\', '$': fmt.sbprintf(&b, "\\%c", ch)
			case '\n': strings.write_string(&b, "\\n")
			case '\t': strings.write_string(&b, "\\t")
			case '\r': strings.write_string(&b, "\\r")
			case: strings.write_byte(&b, ch)
			}
		}
		strings.write_byte(&b, '"')
	}
	strings.write_byte(&b, ']')
	record_loop_list(use, loop, strings.to_string(b))
	return true
}
