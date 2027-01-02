package opt

// A small `if` that only works something out becomes a Select, which takes both values and a comparison and can't be guessed wrong. What either way
// works out is then made every time, so it has to be little, and nothing that can stop the program.
//
// It's for a writer that has an instruction for a Select. `write` would only make a branch of it again.

@(private = "file")
MOST_MADE :: 3 // instructions of the two ways together

// Where one way goes, if that's to `to` after making a few values, or to it at once.
@(private = "file")
Way :: struct {
	by:   Block_Id, // the block it goes through, or NOWHERE
	edge: Edge, // into where they meet
}

choose :: proc(f: ^Function) -> Problem {
	s := shape(f)
	any := false
	// The inner ones first, so that one in another can become part of that.
	#reverse for b in f.order.items do any |= choose_at(f, &s, b)
	return any ? tidy(f) : nil
}

@(private = "file")
choose_at :: proc(f: ^Function, shape: ^Shape, b: Block_Id) -> bool {
	block := get_block(f, b)
	code := &block.code
	end := code.items[len(code.items) - 1]
	condition := get(f, end).a
	if get(f, end).op != .Branch || block.cold do return false
	ways: [2]Way
	made := 0
	ways[0], made = way_of(f, shape, block.out[0], 0)
	ways[1], made = way_of(f, shape, block.out[1], made)
	// One may go straight to where the other one gets.
	if ways[0].edge.to != ways[1].edge.to {
		if ways[0].edge.to == block.out[1].to do ways[1] = {NOWHERE, block.out[1]}
		else if ways[1].edge.to == block.out[0].to do ways[0] = {NOWHERE, block.out[0]}
		else do return false
		made = 0
		for way in ways do if way.by != NOWHERE do made += len(get_block(f, way.by).code.items) - 1
	}
	to := ways[0].edge.to
	if made > MOST_MADE || to == b || get_block(f, to).cold do return false
	differ := -1
	for id, k in ways[0].edge.args do if id != ways[1].edge.args[k] {
		if differ >= 0 do return false
		differ = k
	}
	if differ < 0 do return false
	yes, no := ways[0].edge.args[differ], ways[1].edge.args[differ]
	kind := get(f, yes).kind
	if kind == .Bool || kind != get(f, no).kind do return false

	// The comparison stays right before the Select, which can use its flags then.
	code.items = code.items[:len(code.items) - 1]
	beside := len(code.items) > 0 && code.items[len(code.items) - 1] == condition && has(get(f, condition).op, {.Compares})
	if beside do for way in ways do if way.by != NOWHERE {
		for id in get_block(f, way.by).code.items do for ids in takes(f, get(f, id)) do for taken in ids do beside &&= taken != condition
	}
	if beside do code.items = code.items[:len(code.items) - 1]
	for way in ways do if way.by != NOWHERE {
		own := get_block(f, way.by).code.items
		for id in own[:len(own) - 1] {
			get(f, id).block = b
			push(f.arena, code, id)
		}
	}
	if beside do push(f.arena, code, condition)
	is := add_inst(f, b, {op = .Select, kind = kind, a = condition, b = yes, c = no})
	args := ways[0].edge.args
	args[differ] = is
	get(f, end).op, get(f, end).a = .Jump, NONE
	push(f.arena, &get_block(f, b).code, end)
	get_block(f, b).out = {{to, args}, NO_EDGE}
	return true
}

// How many are made so far is counted on.
@(private = "file")
way_of :: proc(f: ^Function, shape: ^Shape, edge: Edge, made: int) -> (way: Way, count: int) {
	by := get_block(f, edge.to)
	way, count = {NOWHERE, edge}, made
	if by.cold || by.head || len(by.params.items) != 0 || len(preds_of(shape, edge.to)) != 1 do return
	own := by.code.items
	if len(own) - 1 > MOST_MADE || end_of(f, edge.to).op != .Jump do return
	for id in own[:len(own) - 1] do if !is_cheap(get(f, id)) do return
	return {edge.to, by.out[0]}, made + len(own) - 1
}

@(private = "file")
is_cheap :: proc(inst: ^Inst) -> bool {
	#partial switch inst.op {
	case .Add, .Sub, .Mul, .And, .Or, .Xor, .Shl, .Shr, .Sar, .Extend, .Select: return true
	case: return has(inst.op, {.Compares})
	}
}
