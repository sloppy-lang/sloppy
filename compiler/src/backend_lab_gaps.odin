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
}

lab_gap_expr :: proc(gap: ^Lab_Gap, e: ^Expr) {
	if gap.reason != "" do return
	gap.pos = e.pos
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
	gap.pos, gap.reason, gap.detail = s.pos, "statement", aprintf("%v", reflect.union_variant_typeid(s.v))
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
