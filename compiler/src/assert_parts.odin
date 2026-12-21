package sloppy

// The parts of an `assert`'s condition that its failure shows. Apart from codegen.odin so they outlive the C generator.

// The pieces of an assert's condition that can be shown, which is what's worked out in its own frame: not what's in a closure, an `if`, a
// `match` or a block. Anything else generated along the way, such as a default argument, is from wherever that was written.
note_written :: proc(e: ^Expr) {
	if e == nil do return
	gf.fc.written[e] = true
	#partial switch v in e.v {
	case String_Lit:
		for part in v.parts do note_written(part)
	case List_Lit:
		for item in v.items do note_written(item)
	case Field_Expr:
		note_written(v.base)
	case Call:
		note_written(v.callee)
		for arg in v.args do note_written(arg.value)
		if res, is_call := e.res.(Res_Call); is_call do note_written(res.receiver)
	case Record_Lit:
		for f in v.fields do note_written(f.value)
	case With_Expr:
		note_written(v.base)
		for f in v.fields do note_written(f.value)
	case Binary:
		note_written(v.left)
		note_written(v.right)
	case Unary:
		note_written(v.value)
	case Try_Expr:
		note_written(v.value)
	case Is_Expr:
		note_written(v.value)
	case Index_Expr:
		note_written(v.base)
		note_written(v.index)
	}
}

// What a reader would want the value of: what's named, called, read or worked out, and not what's written out as it is.
worth_showing :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		#partial switch _ in e.res {
		case Res_Unit, Res_Fn, Res_Const:
			return false
		}
		return true
	case Call:
		#partial switch _ in e.res {
		case Res_Call, Res_Value_Call, Res_Conversion:
			return true
		}
		return false
	case Index_Expr, Is_Expr, Binary:
		return true
	}
	return false
}
