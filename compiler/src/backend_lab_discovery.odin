package sloppy

// Numeric locals cannot move, lend, or request a layout. Arithmetic
// locations live in the IR itself. Avoid allocating C position strings
// and discovery maps for bodies consisting entirely of those operations.
// Calls still use lab_lower's checks and its ordered discovery list.
lab_scalar_block :: proc(block: ^Block) -> bool {
	for s in block.stmts {
		#partial switch v in s.v {
		case Return_Stmt:
			if v.is_skip || v.is_provide || !lab_scalar_expr(v.value) do return false
		case Let_Stmt:
			b := c.bindings[s]
			if b == nil || b.boxed || let_pattern(v) != nil || v.otherwise != nil ||
			   !lab_scalar_type(b.type) || !lab_scalar_expr(v.value) {return false}
		case Assign_Stmt:
			r, ok := v.target.res.(Res_Local)
			if !ok || r.binding.boxed || !lab_scalar_type(r.binding.type) || !lab_scalar_expr(v.value) do return false
		case Expr_Stmt:
			test, ok := v.expr.v.(If_Expr)
			if !ok || len(if_clauses(test)) != 0 || test.let_name != "" || test.otherwise != nil ||
			   !lab_scalar_expr(test.cond) || !lab_scalar_block(test.then) {return false}
		case: return false
		}
	}
	return true
}

lab_scalar_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && (t.kind == .Prim && (t.prim == .Int || t.prim == .Bool) || t.kind == .Var && t.literal == .Int)
}

lab_scalar_expr :: proc(e: ^Expr) -> bool {
	if e == nil || !lab_scalar_type(e.type) do return false
	#partial switch v in e.v {
	case Int_Lit, Bool_Lit: return true
	case Ident:
		r, ok := e.res.(Res_Local)
		return ok && !r.binding.boxed && lab_scalar_type(r.binding.type)
	case Binary: return lab_scalar_expr(v.left) && lab_scalar_expr(v.right)
	case Call:
		r, ok := e.res.(Res_Call)
		if !ok || r.receiver != nil || r.f == nil || !lab_plain_fn(r.f) || len(r.slots) != len(r.f.params) ||
		   !lab_scalar_type(r.f.ret) || call_made(v) != nil || v.asks {return false}
		for arg, i in r.slots do if !lab_scalar_type(r.f.params[i].type) || !lab_scalar_expr(arg) do return false
		return true
	}
	return false
}

// The small part of the checked tree whose discovery is independent of
// C temporaries. Keep the requests in generation order, including reads
// through places, which need a layout but don't move the local. Ownership,
// unwind paths and ABI decisions stay in the ordinary concrete IR lowering.
Lab_Plan :: [dynamic]struct {
	op: enum {Read, Borrow, At, Place, Literal, Layout, Clone, Move, Lend, Equal, Unit, Constant, Call},
	expr: ^Expr,
}

lab_plan_block :: proc(p: ^Lab_Plan, block: ^Block, result: ^Type = nil) -> bool {
	for s, i in block.stmts {
		#partial switch v in s.v {
		case Return_Stmt:
			if v.is_skip || v.is_provide || v.value != nil && !lab_plan_as(p, v.value, lab_plan_ret()) do return false
		case Let_Stmt:
			b := c.bindings[s]
			if b == nil || b.boxed || let_pattern(v) != nil do return false
			if v.otherwise != nil {
				if let_err_name(v) != "" || !lab_plan_expr(p, v.value) || !lab_plan_block(p, v.otherwise) do return false
				continue
			}
			if !lab_plan_as(p, v.value, lab_plan_type(b.type)) do return false
			append(p, {.Layout, v.value})
		case Assign_Stmt:
			// Reassignment may take a field out of the target in place.
			if _, update := v.value.v.(With_Expr); update do return false
			t: ^Type
			if local, ok := v.target.res.(Res_Local); ok {
				if local.binding.boxed do return false
				t = lab_plan_type(local.binding.type)
			} else if field, ok := v.target.v.(Field_Expr); ok {
				t = lab_plan_field_target(v, field)
				if t == nil || !lab_plan_expr(p, field.base, true) do return false
			} else do return false
			if !lab_plan_as(p, v.value, t) do return false
			if v.op != .Set {
				if t.kind != .Prim || t.prim != .Int do return false
				append(p, {.Place, v.target})
			}
		case For_Stmt:
			b := c.bindings[s]
			t := lab_plan_type(v.iterable.type)
			if b == nil || b.boxed || for_is_inline(v) || for_table(v) != nil || t.kind != .Named || t.info != list_info do return false
			start := len(p^)
			append(p, {.Layout, v.iterable})
			if !lab_plan_expr(p, v.iterable) || !lab_plan_block(p, v.body) do return false
			if for_index_name(v) != "" {
				index := c.bindings[rawptr(uintptr(s) + 2)]
				if index == nil || index.boxed do return false
				// An in-range read may not request a bounds diagnostic.
				for step in p^[start:] do if _, read := step.expr.v.(Index_Expr); read do return false
			}
		case While_Stmt:
			if v.pattern != nil || v.let_name != "" || !lab_plan_expr(p, v.cond) || !lab_plan_block(p, v.body) do return false
		case Jump_Stmt:
		case Expr_Stmt:
			// emit_block_value converts only the last expression. Earlier
			// expressions are discarded, including both branches of an if.
			if result != nil && i == len(block.stmts) - 1 do return lab_plan_as(p, v.expr, result)
			if !lab_plan_branch(p, v.expr, nil) do return false
		case: return false
		}
	}
	return true
}

// A block used as a branch writes straight into the enclosing result.
// A nested else-if shares that result too; neither needs its own temporary.
lab_plan_branch :: proc(p: ^Lab_Plan, e: ^Expr, result: ^Type) -> bool {
	if block, ok := e.v.(Block_Expr); ok do return lab_plan_block(p, block.block, result)
	if result != nil do return lab_plan_as(p, e, result)
	if test, ok := e.v.(If_Expr); ok do return lab_plan_if(p, e, test, nil)
	if match, ok := e.v.(Match_Expr); ok do return lab_plan_match(p, e, match, nil)
	return lab_plan_expr(p, e)
}

lab_plan_if :: proc(p: ^Lab_Plan, e: ^Expr, test: If_Expr, result: ^Type) -> bool {
	if len(if_clauses(test)) != 0 do return false
	if test.let_name != "" && (c.bindings[e] == nil || c.bindings[e].boxed) do return false
	if !lab_plan_expr(p, test.cond, test.let_name != "") || !lab_plan_block(p, test.then, result) do return false
	if test.otherwise == nil do return true
	if nested, ok := test.otherwise.v.(If_Expr); ok do return lab_plan_if(p, test.otherwise, nested, result)
	return lab_plan_branch(p, test.otherwise, result)
}

// Flat patterns don't require interface tests, conversions or dispatchers.
lab_plan_match :: proc(p: ^Lab_Plan, e: ^Expr, v: Match_Expr, result: ^Type) -> bool {
	subject := lab_plan_type(v.subject.type)
	if !lab_plan_expr(p, v.subject, true) do return false
	for arm in v.arms {
		#partial switch pat in arm.pattern.v {
		case Pat_Ctor:
			if subject.kind != .Named || subject.info.kind != .Union || pat.has_fields ||
			   pat.info != nil && pat.info != subject.info {return false}
			for arg in pat.args {
				_, bind := arg.v.(Pat_Bind)
				_, wild := arg.v.(Pat_Wild)
				if !wild && !(bind && c.bindings[arg] != nil && !c.bindings[arg].boxed) do return false
			}
		case Pat_Wild:
		case Pat_Lit:
			if subject.kind != .Prim || subject.prim == .Decimal || !lab_plan_expr(p, pat.value) do return false
		case: return false
		}
		if arm.guard != nil && !lab_plan_expr(p, arm.guard) do return false
		if !lab_plan_branch(p, arm.body, result) do return false
	}
	append(p, {.Place, e})
	return true
}

// value_as can discover an adapter or report a diagnostic. Only admit
// identical concrete types, even for unused lets and discarded call results.
lab_plan_as :: proc(p: ^Lab_Plan, e: ^Expr, want: ^Type) -> bool {
	if e == nil || !lab_plan_same(lab_plan_type(e.type), want) || !lab_plan_expr(p, e) do return false
	append(p, {.At, e})
	return true
}

lab_plan_expr :: proc(p: ^Lab_Plan, e: ^Expr, borrow := false) -> bool {
	if e == nil || e.type == nil do return false
	t := lab_plan_type(e.type)
	if lab_movable_owner(t) do return false
	_, ident := e.v.(Ident)
	_, field := e.v.(Field_Expr)
	append(p, {borrow && (ident || field) ? .Borrow : .Read, e})
	if _, unit := e.res.(Res_Unit); unit {
		if borrow do append(p, {.At, e})
		append(p, {.Unit, e})
		return true
	}
	if res, constant := e.res.(Res_Const); constant {
		if res.binding.at_start != nil || !is_literal_data(res.binding.const_value) do return false
		if borrow do append(p, {.At, e})
		append(p, {.Constant, e})
		return true
	}
	#partial switch v in e.v {
	case Ident:
		local, ok := e.res.(Res_Local)
		if !ok || local.binding.boxed do return false
		if !borrow && e.moves do append(p, {.Move, e})
		return true
	case Field_Expr:
		if e.res != nil || field_optional(v) || v.base.type == nil do return false
		base := lab_plan_type(v.base.type)
		if base.info == range_info || reads_held(base, v.name) do return false
		return lab_plan_expr(p, v.base, true)
	case Index_Expr:
		if v.optional || !lab_plan_expr(p, v.base, true) || !lab_plan_expr(p, v.index) do return false
		append(p, {.Place, e})
		return true
	case Bool_Lit, Char_Lit: return true
	case Int_Lit, Float_Lit: return t.kind == .Prim && t.prim != .Decimal
	case String_Lit:
		if len(v.parts) != 0 || len(v.segments) != 1 do return false
		append(p, {.Literal, e})
		return true
	case Unary: return v.op == .Not && lab_plan_expr(p, v.value)
	case Try_Expr:
		if !lab_plan_try(lab_plan_type(v.value.type)) do return false
		append(p, {.Layout, v.value})
		return lab_plan_expr(p, v.value)
	case Binary:
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			left := lab_plan_type(v.left.type)
			equal := v.op == .Eq || v.op == .Ne
			if !(lab_simple_type(left) || lab_float_word(left) || equal && lab_enum(left)) ||
			   !lab_plan_same(lab_plan_type(v.right.type), left) ||
			   !lab_plan_expr(p, v.left, true) || !lab_plan_expr(p, v.right, true) {return false}
			if equal && (left.prim == .String || lab_enum(left)) do append(p, {.Equal, v.left})
			return true
		case .Coalesce:
			append(p, {.Layout, e})
			return lab_plan_expr(p, v.left, true) && lab_plan_as(p, v.right, t)
		}
		if !lab_simple_type(t) || !lab_plan_expr(p, v.left) || !lab_plan_expr(p, v.right) do return false
		// arithmetic asks for a location even for wrapping operations.
		if v.op != .And && v.op != .Or do append(p, {.Place, e})
		return true
	case List_Lit:
		if t.kind != .Named || t.info != list_info do return false
		append(p, {.Layout, e})
		for item in v.items do if !lab_plan_as(p, item, t.args[0]) do return false
		return true
	case With_Expr:
		// Same-layout immutable updates clone after all operands have
		// been evaluated. No implicit rule, conversion, or in-place take.
		if v.asks || !lab_plan_update(t) do return false
		append(p, {.Layout, e})
		if !lab_plan_as(p, v.base, t) do return false
		for field in v.fields {
			f, found := find_field(t, field.name)
			if !found || field.from_default || !lab_plan_as(p, field.value, lab_plan_type(f.type)) do return false
		}
		append(p, {.Clone, e})
		return true
	case Record_Lit:
		res, ok := e.res.(Res_Record)
		if !ok || v.constant || v.on_stack || v.asks || res.variant >= 0 || t.info != res.info ||
		   t.info.kind != .Record || rule_of(t.info) != nil {return false}
		append(p, {.Layout, e})
		for field in v.fields {
			f, found := find_field(t, field.name)
			if !found || field.from_default || !lab_plan_as(p, field.value, lab_plan_type(f.type)) do return false
		}
		return true
	case Block_Expr:
		append(p, {.Layout, e})
		return lab_plan_block(p, v.block, t)
	case If_Expr:
		append(p, {.Layout, e})
		return lab_plan_if(p, e, v, t)
	case Match_Expr:
		append(p, {.Layout, e})
		return lab_plan_match(p, e, v, t)
	case Call:
		if call_made(v) != nil || v.asks do return false
		#partial switch res in e.res {
		case Res_Variant_Call:
			if res.info != option_info && res.info != result_info || t.info != res.info ||
			   len(res.slots) != 1 || res.index >= len(t.args) {return false}
			append(p, {.Layout, e})
			return lab_plan_as(p, res.slots[0], t.args[res.index])
		case Res_Value_Call:
			local, ok := v.callee.res.(Res_Local)
			if !ok || local.binding.is_var || !lab_plan_expr(p, v.callee, true) do return false
			ft := lab_plan_type(v.callee.type)
			if ft.kind != .Fn || len(ft.params) != len(res.slots) do return false
			for slot, i in res.slots do if !lab_plan_as(p, slot, ft.params[i]) do return false
			return true
		case Res_Call: return lab_plan_call(p, e, v, res)
		}
	}
	return false
}

lab_plan_call :: proc(p: ^Lab_Plan, e: ^Expr, v: Call, res: Res_Call) -> bool {
	if !lab_plan_named(res) || len(res.slots) > 64 do return false
	offset := res.f.has_self ? 1 : 0
	self_lent := false
	if res.receiver != nil {
		field, _ := v.callee.v.(Field_Expr)
		if field_optional(field) || chain_is_optional(res.receiver) do return false
		self_lent = lends_in_place(v, res, 0)
		if !self_lent && !lab_plan_expr(p, res.receiver) do return false
	}
	append(p, {.Call, e})
	lent: u64
	for slot, i in res.slots {
		if slot == nil do return false
		if lends_in_place(v, res, i + offset) {
			lent |= 1 << uint(i)
		} else {
			if !lab_plan_expr(p, slot) do return false
			append(p, {.At, slot})
		}
	}
	// Like finish_call, read lent places last, then the lent receiver.
	for slot, i in res.slots do if lent & (1 << uint(i)) != 0 && !lab_plan_lent(p, slot) do return false
	return !self_lent || lab_plan_lent(p, res.receiver)
}

lab_plan_lent :: proc(p: ^Lab_Plan, e: ^Expr) -> bool {
	append(p, {.Lend, e})
	if field, ok := e.v.(Field_Expr); ok do return lab_plan_expr(p, field.base, true)
	if index, ok := e.v.(Index_Expr); ok {
		if !lab_plan_expr(p, index.base, true) || !lab_plan_expr(p, index.index) do return false
		append(p, {.Place, e})
		return true
	}
	local, ok := e.res.(Res_Local)
	if !ok || local.binding.boxed || lab_movable_owner(lab_plan_type(e.type)) do return false
	if e.moves do append(p, {.Move, e})
	return true
}
