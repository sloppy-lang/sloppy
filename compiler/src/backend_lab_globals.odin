package sloppy

// Read the same static the ordinary walk reached. That walk also records
// the startup dependency graph: don't repeat a constructor, or turn a
// reference to another package's let into a new initialization.
lab_global_literal :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding, kind: string) -> (result: int, success: bool) {
	// A C constant is the synthetic extern read of C's name at each use.
	if b.at_start != nil && b.at_start.extern_const != nil {
		if l.early || !types_equal(b.type, lab_body_type(l, e)) || lab_kind(b.type) != kind do return 0, false
		return lab_expr(l, b.at_start.value)
	}
	if !l.early && (b.at_start != nil || kind == "obj" || lab_string_wrapper(b.type)) {
		if !types_equal(b.type, lab_body_type(l, e)) || lab_kind(b.type) != kind do return 0, false
		if b.at_start != nil && b.at_start.extern_const != nil {
			if b.at_start.value == nil do return 0, false
			return lab_expr(l, b.at_start.value)
		}
		name := l.gen.constants[b]
		if b.at_start != nil {
			name = l.gen.lets[b]
		}
		// A constant that names another constant shares its C static.
		if name == "" && b.at_start == nil && b.const_value != nil && b.const_value != e {
			#partial switch _ in b.const_value.v {
			case Ident, Field_Expr:
				return lab_expr(l, b.const_value)
			}
		}
		if name == "" do return 0, false
		call := Lab_Call{instance = aprintf("fn_static_%s_%d", l.gen.fc.name, len(l.fn.calls)), result = kind}
		if kind == "obj" {
			call.records = make([]string, 1)
			call.records[0] = lab_record_key(b.type)
		}
		l.globals[call.instance] = name
		return lab_text_call(l, e, call), true
	}
	value := b.const_value
	if b.at_start != nil || value == nil || lab_kind(b.type) != kind || lab_kind(value.type) != kind do return 0, false
	if kind == "i64" {
		if _, binary := value.v.(Binary); binary do return lab_expr(l, value)
	}
	#partial switch v in value.v {
	case Int_Lit, Bool_Lit:
		return lab_expr(l, value)
	case Unary:
		// Only -<integer>, including min(int), never a computed expression.
		return lab_match_literal(l, value)
	case Binary, Ident, Field_Expr:
		// Scalar constants can be computed from other constants. Lower the
		// original expression so checked arithmetic and its location match.
		if kind == "i64" || kind == "bool" do return lab_expr(l, value)
	case String_Lit:
		// Use the ordinary deferred discovery / late lookup for the string.
		if len(v.parts) == 0 do return lab_expr(l, value)
	}
	return 0, false
}
