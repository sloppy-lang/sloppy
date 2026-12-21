package sloppy

import "core:encoding/json"
import "core:fmt"
import "core:reflect"
import "core:strings"

// Only the final attempt counts. A failed speculative early walk can
// still succeed after discovery. The first rejection explains this walk,
// not all the features that would be needed to replace the body.
lab_gaps: bool

Lab_Gap :: struct {
	reason, detail: string,
	param: ^Type,
	pos: Pos,
	end: int, // where what `pos` starts ends, when it's an expression or a statement, for a warning to underline it: see `note_not_built`
}

lab_gap_expr :: proc(gap: ^Lab_Gap, e: ^Expr) {
	if gap.reason != "" do return
	gap.pos, gap.end = e.pos, e.end
	// What has no strict layout at all is said by its type, wherever it's first met: in what failed, or in a part of it, as a number's
	// lowering doesn't say where it stopped.
	found: ^Type
	visit := Tree_Visit{data = &found, expr = proc(v: ^Tree_Visit, e: ^Expr) {
		if found := (^^Type)(v.data); found^ == nil && lab_f32_wrapper(e.type) do found^ = prune(e.type)
	}}
	tree_visit_expr(&visit, e)
	if found != nil {
		gap.reason, gap.detail = "type", aprintf("`%s`: a one-value type over `f32`, which strict lowering doesn't take yet", type_name(found))
		return
	}
	if call, ok := e.res.(Res_Call); ok && call.f != nil {
		gap.reason, gap.detail = "call", call.f.name
		if call.f.owner != nil do gap.detail = aprintf("%s.%s", call.f.owner.name, call.f.name)
		return
	}
	gap.reason, gap.detail = "expression", aprintf("%v: %s", reflect.union_variant_typeid(e.v), type_name(e.type))
}

lab_gap_stmt :: proc(gap: ^Lab_Gap, s: ^Stmt) {
	if gap.reason != "" do return
	if v, ok := s.v.(Expr_Stmt); ok {
		lab_gap_expr(gap, v.expr)
		return
	}
	gap.pos, gap.end, gap.reason, gap.detail = s.pos, s.end, "statement", aprintf("%v", reflect.union_variant_typeid(s.v))
	// What it gives, takes or goes over, as a refusal of a part of it that has no walk of its own doesn't say.
	value: ^Expr
	#partial switch v in s.v {
	case Return_Stmt: value = v.value
	case Let_Stmt: value = v.value
	case For_Stmt: value = v.iterable
	}
	if value != nil {
		what: ^Fn_Info
		if call, ok := value.res.(Res_Call); ok do what = call.f
		gap.detail = what != nil ? aprintf("%s of `%s`", gap.detail, what.owner != nil ? aprintf("%s.%s", what.owner.name, what.name) : what.name) :
		             aprintf("%s of %v", gap.detail, reflect.union_variant_typeid(value.v))
	}
}

Lab_Fallback :: struct {
	symbol, file: string,
	line, bytes: int,
	reason, detail: string,
}

lab_fallback :: proc(file: ^Source_File, inst: ^Instance, size: int, gap: Lab_Gap) -> Lab_Fallback {
	gap := gap
	if gap.param != nil do gap.reason, gap.detail = "parameter", type_name(gap.param)
	if gap.reason == "" do gap.reason = "fallthrough"
	if gap.detail == "" {
		gap.detail = inst.f.name
		for t in inst.to do gap.detail = tprintf("%s <%s>", gap.detail, type_name(t))
	}
	if gap.pos.line == 0 do gap.pos = inst.f.decl.pos
	// type_name can point into the temporary allocator.
	return {inst.name, path_at(file, gap.pos.offset), int(gap.pos.line), size, gap.reason, strings.clone(gap.detail)}
}

lab_report_gap :: proc(row: Lab_Fallback) {
	data, err := json.marshal(row)
	if err != nil do fmt.panicf("backend gap: %v", err)
	fmt.eprintfln("backend gap: %s", string(data))
}

// A one-value type over `f32`, as `type Band(f32)`, with a rule or not. Strict lowering takes `f32` itself and one-value types over `float`
// (`lab_float_word`), not these.
lab_f32_wrapper :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || !is_one_value(t) || t.info.is_prelude do return false
	return lab_f32_type(lab_wrapper_leaf(t))
}
