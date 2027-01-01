package opt

import "core:slice"

// Puts what a function does where it's called.
//
// A caller's blocks are gone over once, in order. The first block of a callee goes on where the call was, and its others come after that one, in their own
// order. What came after the call goes on where the callee returns: in the block that does, if there's one, and else in a new one that all of them go to, with a
// Phi for a result they don't agree on.
//
// Folding goes along with the copying. A parameter is what the call gives it, so what's made of constants is one, a branch on one is a jump, and what only the
// other way led to isn't copied at all.
//
// A Room becomes one of the caller's. In a loop that's one place, used again each time round, which nobody can tell: a function finds anything in a new Room,
// and once it has returned nobody may look there any more. For two calls of it to be going on at once it would have to come to itself, and one that's being
// copied is never copied into itself.

// A function that's done, for those that call it.
Body :: struct {
	f:        ^Function, // what a call of it can be replaced by, or nil where it stays a call
	size:     u32, // about how many machine instructions it is
	work:     u32, // and how much of that it does when it's called, where each call in it is more
	raised:   []Raised, // how unwinding is before what ends each block
	only:     bool, // there's one call of it and nothing else refers to it, so it goes once that's replaced
	spare:    u32, // where it isn't cold it may be this much larger than calling it, whatever the rules say
	calls:    u32, // how many calls there are to copy, including in cold blocks
	any_loop: bool, // it may go into a loop however large that is, whatever they say
}

// What to put where it's called, of a function that's done. `raised` is kept in its arena.
body_of :: proc(f: ^Function, only: bool) -> Body {
	_, after := raised_in(f)
	raised := arena_make(f.arena, Raised, len(after))
	copy(raised, after)
	body := Body{f = f, raised = raised, only = only}
	// A cold block counts only for size. A call costs more work than its
	// own instructions: the caller has to save registers too.
	FOR_A_CALL :: 12
	for b in f.order.items {
		block := get_block(f, b)
		size, calls := u32(len(block.params.items)), u32(0)
		for id in block.code.items {
			inst := get(f, id)
			size += size_of_inst(f, inst)
			if inst.op == .Call || inst.op == .Call_Ptr do calls += 1
		}
		body.calls += calls
		body.size += size
		if !block.cold do body.work += size + calls * FOR_A_CALL
	}
	return body
}

// Which calls are worth replacing. The numbers are of machine instructions, more or less, and are where the lab's programs stop getting faster: a program with
// everything in it goes on growing long after that. `usual` and `in_loop` are for what a body does, and the others for how large it is.
Rules :: struct {
	anywhere: u32, // a body that's this much larger than calling it goes anywhere, as that's about as small
	usual:    u32, // where it isn't cold
	small:    u32, // `usual` applies in a caller at most this large before any calls are replaced
	in_loop:  u32, // and in a loop
	loop:     u32, // which isn't larger than this
	only:     u32, // one with a single call. A larger one spends its time in loops of its own, which have fewer registers in a larger function
	grown:    u32, // what a caller isn't to grow past
}
RULES :: Rules{anywhere = 8, usual = 45, small = max(u32), in_loop = 90, loop = max(u32), only = 500, grown = 4000}

// How many of a function's instructions are left when it's machine code, about. What a value costs is where it's made, so a constant is free. Whether a sum fits
// is known once the machine has added it up, so the Add that comes with it is all there is to count.
@(private = "file")
size_of_inst :: #force_inline proc(f: ^Function, inst: ^Inst) -> u32 {
	#partial switch inst.op {
	case .Nothing, .Copy, .Return, .Return_Two, .Second, .Jump: return 0
	case .Add_Over, .Sub_Over, .Mul_Over: return 0
	case .Call, .Call_Ptr: return 2 + u32(get_call(f, inst).sig.count)
	case .Mul, .Fadd, .Fsub, .Fmul, .From_Int, .To_Int, .To_Float: return 2
	case .Div, .Rem, .Udiv, .Urem, .Fdiv: return 6
	case .Swap, .Swap_Add, .Cas: return 6
	}
	return 1
}

// Replaces calls in `f` by the bodies of what they call, where the rules say so, and says how many. `bodies` has one for each of the program's functions. With
// `only`, it's only those calls that it looks at. What it leaves is for `tidy`.
inline_into :: proc(f: ^Function, bodies: []Body, rules: Rules, only: []Id = nil) -> u32 {
	some := false
	for &call in f.calls.items do if call.to != NO_FUNCTION && bodies[call.to].f != nil {
		some = true
		break
	}
	if !some do return 0
	s := Inliner{known = {no_span, not_null}, f = f, bodies = bodies, rules = rules, shape = shape(f)}
	find_sizes(&s)
	find_sites(&s, only)
	if len(s.sites) == 0 do return 0
	s.before, _ = raised_in(f)
	for site in s.sites {
		if !site.tested && !(site.guarded && get(f, site.call).kind != .None) do continue
		find_uses(&s)
		break
	}
	s.reached = scratch(bool, len(f.blocks.items), false)
	s.reached[0] = true
	order := f.order.items
	f.order = {}
	// Growing a list leaves the old one in the arena. Reserve for all
	// sites at once, allowing one jump per block that `size` didn't count.
	blocks, insts, new_calls := 0, 0, 0
	for &site in s.sites {
		body := &bodies[site.to]
		new_calls += int(body.calls)
		blocks += len(body.f.order.items)
		insts += int(body.size) + len(body.f.order.items)
	}
	reserve_list(f.arena, &f.calls, len(f.calls.items) + new_calls)
	reserve_list(f.arena, &f.blocks, len(f.blocks.items) + blocks)
	reserve_list(f.arena, &f.order, len(order) + blocks)
	reserve_list(f.arena, &f.insts, len(f.insts.items) + insts)
	next := 0
	for b in order {
		calls := next < len(s.sites) && s.sites[next].block == b
		for next < len(s.sites) && s.sites[next].block == b do next += 1
		if !s.reached[b] do continue // only a call that never returns was above it
		push(f.arena, &f.order, b)
		if calls do go_over(&s, b)
		else do for side in 0 ..< out_count(f, b) do s.reached[get_block(f, b).out[side].to] = true
	}
	return u32(len(s.sites))
}

// A way out of a block that has no end yet, which gets a Jump. The others are which of its edges it is.
@(private = "file")
JUMP :: 2

// A call that's to be replaced.
@(private = "file")
Site :: struct {
	call, second: Id,
	block:        Block_Id,
	to:           u32,
	guarded:      bool, // what comes after it is an Unwound that's branched on
	tested:       bool, // or a branch on its result, with at most what makes a truth of that before it
	elsewhere:    bool, // and its result is used where both sides of that branch lead, or for a tested one anywhere but in that
	there:        bit_set[0 ..< MOST_THERE], // those of its first arguments that are known not to be null
}
@(private = "file")
MOST_THERE :: 32

// What uses the result of a guarded one on the side where it unwinds: an instruction, or with NONE an edge of a block.
@(private = "file")
Use :: struct {
	site:  u32,
	inst:  Id,
	block: Block_Id,
	edge:  int,
}

// A way to a block of the callee.
@(private = "file")
Way_In :: struct {
	from:   Block_Id, // here
	out:    int, // which of its edges, or JUMP
	of:     Block_Id, // the callee's block that it's from
	given:  int, // where what it gives the block's parameters starts
	before: u32, // the way that was found before it to the same block, or NO_PLACE
}

// Where the callee returns, and what.
@(private = "file")
Exit :: struct {
	from:          Block_Id,
	out:           int,
	first, second: Id,
	raised:        Raised,
}

@(private = "file")
Inliner :: struct {
	known:     Known, // what isn't null where a callee is put and doesn't show it
	f:         ^Function,
	bodies:    []Body,
	rules:     Rules,
	size:      u32, // of the caller, by now
	shape:     Shape,
	sites:     [dynamic]Site,
	uses:      [dynamic]Use,
	reached:   []bool, // of the caller's blocks: something that can run goes there
	before:    []Raised, // how unwinding is where each of them starts
	loop_size: []u32, // of a loop's head: about how many machine instructions are in it
	shown:     []Block_Id, // of each value: the last block that it's been shown in not to be null, or NOWHERE
	objects:   [dynamic]Id, // what took the place of a call that gives a new object, where that doesn't show
	at:        Block_Id, // the block that's written, which has no end yet, or NOWHERE if this can't be reached
	cold:      bool, // the block of the caller is

	// Of the callee that's copied:
	g:         ^Function,
	sig:       ^Lab_Sig, // what the call says it calls
	fits:      Inst, // the checked operation whose sum, difference or product fits where this is, if it's known to
	args:      [dynamic]Id, // what its parameters are
	there:     [dynamic]Id, // and those of them that are known not to be null
	here:      []Id, // what its values are, or NONE if that isn't known yet
	placed:    []Block_Id, // what its blocks are, or NOWHERE
	last_way:  []u32, // the last way that was found to each, or NO_PLACE
	ways:      [dynamic]Way_In,
	given:     [dynamic]Id,
	exits:     [dynamic]Exit,
	sides:     [2][dynamic]Exit, // those that go on along the first way out of the caller's block, and along the second
	unknown:   [dynamic]Exit, // and those where that has to be asked
}

// Says what isn't null where a callee is put and doesn't show it. One is what took the place of a call that gives a new object: the call showed that, and a
// parameter that the callee's ends meet in doesn't. The other is what's given to the callee, once something above the call has shown it.
@(private = "file")
not_null :: proc(known: ^Known, a, b: Id) -> Ways {
	apart :: proc(s: ^Inliner, id, null: Id) -> bool {
		is, constant := constant_of(s.f, null)
		return constant && is == 0 && (slice.contains(s.there[:], id) || slice.contains(s.objects[:], id))
	}
	s := (^Inliner)(known)
	return apart(s, a, b) || apart(s, b, a) ? ANY_WAY - {.Same} : ANY_WAY
}

@(private = "file")
no_span :: proc(known: ^Known, id: Id) -> (is: Span, more: bool) {
	return
}

// Blocks and what's in them.

@(private = "file")
place_block :: proc(s: ^Inliner, cold: bool) -> Block_Id {
	b := new_block(s.f)
	get_block(s.f, b).cold = cold
	push(s.f.arena, &s.f.order, b)
	return b
}

@(private = "file")
new_param :: proc(s: ^Inliner, block: Block_Id, kind: Kind) -> Id {
	id := make_inst(s.f, {op = .Phi, kind = kind, block = block})
	push(s.f.arena, &get_block(s.f, block).params, id)
	return id
}

@(private = "file")
put :: proc(s: ^Inliner, id: Id) {
	push(s.f.arena, &get_block(s.f, s.at).code, id)
	get(s.f, id).block = s.at
}

// Leads one of a block's ways out to another block. A block without an end gets it here.
@(private = "file")
lead :: proc(s: ^Inliner, from: Block_Id, out: int, edge: Edge) {
	if out == JUMP do add_inst(s.f, from, {op = .Jump})
	get_block(s.f, from).out[out == JUMP ? 0 : out] = edge
}

@(private = "file")
folded :: proc(s: ^Inliner, inst: Inst) -> Id {
	inst := inst
	is := fold(s.f, &inst, len(s.objects) == 0 && len(s.there) == 0 ? nil : &s.known)
	return is != NONE ? is : add_inst(s.f, s.at, inst)
}

// What a value is as one of another kind, as `misfit` says that a call and what it calls can differ.
@(private = "file")
as_kind :: proc(s: ^Inliner, id: Id, kind: Kind) -> Id {
	if (get(s.f, id).kind == .Bool) == (kind == .Bool) do return id
	low := folded(s, {op = .Extend, kind = .Word, width = 1, a = id})
	return kind != .Bool ? low : folded(s, {op = .Ne, kind = .Bool, a = low, b = constant(s.f, 0)})
}

// Copying one callee.

@(private = "file")
value :: proc(s: ^Inliner, id: Id) -> Id {
	if id == NONE do return NONE
	if s.here[id] != NONE do return s.here[id]
	inst := get(s.g, id)^
	holds(has(inst.op, {.Floating}))
	is: Id
	#partial switch inst.op {
	case .Param: is = s.args[inst.imm]
	case .Room: is = make_room(s.f, inst.imm)
	case:
		named := inst.op == .Literal || inst.op == .Symbol || inst.op == .Text
		inst.mark, inst.c = 0, NONE
		is = floating(s.f, inst, named ? name_of(s.g, id) : nil)
	}
	s.here[id] = is
	return is
}

@(private = "file")
copy_inst :: proc(s: ^Inliner, inst: ^Inst) -> Id {
	made := inst^
	made.mark = 0
	if inst.op == .Call || inst.op == .Call_Ptr {
		call := get_call(s.g, inst)^
		from := call.args[:call.sig.count]
		args := arena_some(s.f.arena, Id, len(from))
		for id, i in from do args[i] = value(s, id)
		call.args = raw_data(args)
		made.a = value(s, inst.a)
		push(s.f.arena, &s.f.calls, call)
		made.c = Id(len(s.f.calls.items) - 1)
		return add_inst(s.f, s.at, made)
	}
	count := OP_INFOS[inst.op].takes
	if count > 0 do made.a = value(s, inst.a)
	if count > 1 do made.b = value(s, inst.b)
	if count > 2 do made.c = value(s, inst.c)
	folds := has(inst.op, {.Pure}) || inst.op == .Load || inst.op == .Store
	return folds && !is_sum(s, inst) ? folded(s, made) : add_inst(s.f, s.at, made)
}

// Whether it's what the checked operation before the block makes where it fits. `write` finds it by what both take, so it's left as it is.
@(private = "file")
is_sum :: proc(s: ^Inliner, inst: ^Inst) -> bool {
	#partial switch s.fits.op {
	case .Add_Over: if inst.op != .Add do return false
	case .Sub_Over: if inst.op != .Sub do return false
	case .Mul_Over: if inst.op != .Mul do return false
	case: return false
	}
	return inst.a == s.fits.a && inst.b == s.fits.b
}

// A way out of the block that's written, to one of the callee's.
@(private = "file")
go :: proc(s: ^Inliner, out: int, of: Block_Id, edge: Edge) {
	start := len(s.given)
	for id in edge.args do append(&s.given, value(s, id))
	to := s.placed[edge.to]
	if to == NOWHERE {
		append(&s.ways, Way_In{s.at, out, of, start, s.last_way[edge.to]})
		s.last_way[edge.to] = u32(len(s.ways) - 1)
		return
	}
	// Back to a loop's head, which has all of its parameters.
	args := arena_some(s.f.arena, Id, len(edge.args))
	copy(args, s.given[start:])
	shorten(&s.given, start)
	lead(s, s.at, out, {to, args})
}

// Where a block of the callee is here: false if nothing goes to it. All ways there are known by now, but for the jumps back to a loop's head.
@(private = "file")
enter :: proc(s: ^Inliner, block: Block_Id) -> bool {
	last_way := s.last_way[block]
	s.fits = {}
	if last_way == NO_PLACE do return false
	is := get_block(s.g, block)
	params := is.params.items
	only := s.ways[last_way]
	one := !is.head && only.before == NO_PLACE
	if one && only.out == 1 do s.fits = get(s.g, end_of(s.g, only.of).a)^
	if one && only.out == JUMP {
		s.at = only.from
		for param, i in params do s.here[param] = s.given[only.given + i]
		return true
	}
	made := place_block(s, s.cold || is.cold)
	// A parameter that every way gives the same is that. What a jump back gives isn't known yet.
	count := 0
	for param, i in params {
		same := is.head ? NONE : s.given[only.given + i]
		for w := only.before; w != NO_PLACE && same != NONE; w = s.ways[w].before {
			if s.given[s.ways[w].given + i] != same do same = NONE
		}
		s.here[param] = same
		if same == NONE do count += 1
	}
	for w := last_way; w != NO_PLACE; w = s.ways[w].before {
		args := arena_some(s.f.arena, Id, count)
		given := 0
		for param, i in params {
			if s.here[param] != NONE do continue
			args[given] = s.given[s.ways[w].given + i]
			given += 1
		}
		lead(s, s.ways[w].from, s.ways[w].out, {made, args})
	}
	for param in params do if s.here[param] == NONE do s.here[param] = new_param(s, made, get(s.g, param).kind)
	s.at = made
	return true
}

@(private = "file")
copy_body :: proc(s: ^Inliner, body: ^Body, entered: Raised) {
	s.g = body.f
	refill(&s.here, len(s.g.insts.items), NONE)
	refill(&s.placed, len(s.g.blocks.items), NOWHERE)
	refill(&s.last_way, len(s.g.blocks.items), NO_PLACE)
	clear(&s.ways)
	clear(&s.given)
	clear(&s.exits)
	s.fits = {}
	for block, i in s.g.order.items {
		if i > 0 && !enter(s, block) do continue
		s.placed[block] = s.at
		is := body.raised[block]
		copy_code(s, block, .As_Entered in is ? is - {.As_Entered} + entered : is)
	}
}

// As many of these as are asked for, all the same. A callee can have thousands of values, and go into a caller many times, so what's there is used again.
@(private = "file")
refill :: proc(list: ^[]$T, count: int, fill: T) {
	if len(list) < count do list^ = scratch(T, max(count, 2 * len(list)), fill)
	else do for &item in list[:count] do item = fill
}

@(private = "file")
copy_code :: proc(s: ^Inliner, block: Block_Id, raised: Raised) {
	from := get_block(s.g, block)
	for id in from.code.items {
		inst := get(s.g, id)
		#partial switch inst.op {
		case .Jump:
			go(s, JUMP, block, from.out[0])
			return
		case .Branch:
			made := inst^
			made.mark, made.a = 0, value(s, inst.a)
			if truth, known := constant_of(s.f, made.a); known {
				go(s, JUMP, block, from.out[truth != 0 ? 0 : 1])
				return
			}
			add_inst(s.f, s.at, made)
			go(s, 0, block, from.out[0])
			go(s, 1, block, from.out[1])
			return
		case .Return, .Return_Two:
			append(&s.exits, given_back(s, inst, raised))
			return
		case .Trap:
			add_inst(s.f, s.at, inst^)
			return
		case:
			made := copy_inst(s, inst)
			s.here[id] = made
		}
	}
}

// What the callee returns, as the call takes it.
@(private = "file")
given_back :: proc(s: ^Inliner, inst: ^Inst, raised: Raised) -> Exit {
	exit := Exit{from = s.at, out = JUMP, raised = raised}
	exit.first = value(s, inst.a)
	if inst.op == .Return_Two do exit.second = value(s, inst.b)
	// A result in memory is where that is, whatever the function says.
	for kind, i in s.g.sig.params[:s.g.sig.count] do if kind == .Sret do exit.first = s.args[i]
	kind := kind_of(s.sig.result)
	exit.first = kind == .None ? NONE : as_kind(s, exit.first, kind)
	return exit
}

// What the call gives the callee's parameters.
@(private = "file")
give_args :: proc(s: ^Inliner, site: ^Site, call: ^Call, own: ^Lab_Sig) {
	clear(&s.args)
	clear(&s.there)
	texts := 0
	for kind, i in own.params[:own.count] {
		arg := call.args[i]
		if call.sig.params[i] == .Addr {
			arg = floating(s.f, {op = .Text, kind = .Address}, call.text[texts])
			texts += 1
		}
		arg = resolve(s.f, arg)
		given := as_kind(s, arg, kind_of(kind))
		append(&s.args, given)
		// A Bool is made of a word's low byte, which can be 0 where the word isn't.
		if i < MOST_THERE && i in site.there && given == arg do append(&s.there, arg)
	}
}

// Going on after the call.

// Leads all of these to one place, with what each brings: where there's one, that's where it is.
@(private = "file")
meet :: proc(s: ^Inliner, some: []Exit, cold: bool) -> Exit {
	if len(some) == 1 && some[0].out == JUMP do return some[0]
	all := some[0]
	for e in some[1:] {
		if e.first != all.first do all.first = NONE
		if e.second != all.second do all.second = NONE
		all.raised += e.raised
	}
	first_differs, second_differs := some[0].first != NONE && all.first == NONE, some[0].second != NONE && all.second == NONE
	all.from, all.out = place_block(s, cold), JUMP
	for e in some {
		args := arena_some(s.f.arena, Id, int(first_differs) + int(second_differs))
		if first_differs do args[0] = e.first
		if second_differs do args[int(first_differs)] = e.second
		lead(s, e.from, e.out, {all.from, args})
	}
	if first_differs do all.first = new_param(s, all.from, kind_of(s.sig.result))
	if second_differs do all.second = new_param(s, all.from, .Word)
	holds(all.raised != {}) // or what's called next would be taken to be entered when nothing unwinds
	return all
}

// What a call gives is this from here on, and the call is gone.
@(private = "file")
settle_result :: proc(s: ^Inliner, site: ^Site, exit: Exit) {
	if exit.first != NONE do replace(s.f, site.call, exit.first)
	else do get(s.f, site.call).op = .Nothing
	if site.second != NONE do replace(s.f, site.second, exit.second)
}

@(private = "file")
clear_sides :: proc(s: ^Inliner) {
	clear(&s.sides[0])
	clear(&s.sides[1])
	clear(&s.unknown)
}

// The branch on Unwound that comes after a call. Where the callee returns having looked itself, that goes straight on to the side it's for, and only what isn't
// known is looked at again.
@(private = "file")
go_on_guarded :: proc(s: ^Inliner, which: u32, unwound, branch: Id, out: [2]Edge) {
	now :: proc(site: ^Site, one: Exit, id: Id) -> Id {
		return id == site.call ? one.first : site.second != NONE && id == site.second ? one.second : id
	}
	site := &s.sites[which]
	clear_sides(s)
	for e in s.exits {
		to := &s.unknown
		if !site.elsewhere && e.raised == {.Rising} do to = &s.sides[0]
		if !site.elsewhere && e.raised == {.Calm} do to = &s.sides[1]
		append(to, e)
	}
	if len(s.unknown) > 0 {
		all := meet(s, s.unknown[:], s.cold)
		s.at = all.from
		put(s, unwound)
		put(s, branch)
		append(&s.sides[0], Exit{s.at, 0, all.first, all.second, {.Rising}})
		append(&s.sides[1], Exit{s.at, 1, all.first, all.second, {.Calm}})
	}
	// The side that unwinds first, whose uses of the result are known. The others are what's left then.
	for &some, side in s.sides {
		if len(some) == 0 do continue
		one := len(some) > 1 ? meet(s, some[:], s.cold || side == 0) : some[0]
		args := arena_some(s.f.arena, Id, len(out[side].args))
		for id, i in out[side].args do args[i] = now(site, one, id)
		lead(s, one.from, one.out, {out[side].to, args})
		s.reached[out[side].to] = true
		if side == 1 do settle_result(s, site, one)
		if side == 1 || site.elsewhere do continue
		for use in s.uses {
			if use.site != which do continue
			if use.inst != NONE {
				for ids in takes(s.f, get(s.f, use.inst)) do for &id in ids do if id != NONE do id = now(site, one, id)
			} else {
				for &id in get_block(s.f, use.block).out[use.edge].args do id = now(site, one, id)
			}
		}
	}
	// One that's only used where it unwinds, or that never comes back without, is used no more.
	s.at = NOWHERE
}

// The branch on a call's result that comes after it. `truth` is what makes a truth of the result, and then comes the branch. Where the callee returns a constant,
// that goes straight on to the side it's for.
@(private = "file")
go_on_tested :: proc(s: ^Inliner, site: ^Site, truth: []Id, branch: Id, out: [2]Edge) {
	clear_sides(s)
	for e in s.exits {
		is := e.first
		for id in truth {
			constant_of(s.f, is) or_break
			inst := get(s.f, id)^
			inst.a = is
			is = fold(s.f, &inst)
		}
		so, known := constant_of(s.f, is)
		append(!known ? &s.unknown : so != 0 ? &s.sides[0] : &s.sides[1], e)
	}
	if len(s.unknown) > 0 {
		all := meet(s, s.unknown[:], s.cold)
		s.at = all.from
		is := all.first
		for id in truth {
			inst := get(s.f, id)^
			inst.a = is
			is = folded(s, inst)
		}
		get(s.f, branch).a = is
		put(s, branch)
		for &side, i in s.sides do append(&side, Exit{s.at, i, all.first, NONE, all.raised})
	}
	for side, i in s.sides {
		for e in side {
			args := arena_some(s.f.arena, Id, len(out[i].args))
			for id, a in out[i].args do args[a] = id == site.call ? e.first : id
			lead(s, e.from, e.out, {out[i].to, args})
			s.reached[out[i].to] = true
		}
	}
	for id in truth do get(s.f, id).op = .Nothing
	get(s.f, site.call).op = .Nothing
	s.at = NOWHERE
}

// Which calls to replace, and what has to be known for that.

@(private = "file")
is_wanted :: proc(s: ^Inliner, call: ^Call, b: Block_Id) -> bool {
	if call.to == NO_FUNCTION do return false
	body := &s.bodies[call.to]
	if body.f == nil do return false
	calling := 2 + u32(call.sig.count)
	if body.size <= calling + s.rules.anywhere do return true
	if get_block(s.f, b).cold || s.size + body.size > s.rules.grown do return false
	if body.size <= calling + body.spare || body.only && body.size <= s.rules.only do return true
	head := s.shape.loop[b]
	in_loop := head != NOWHERE && (body.any_loop || s.loop_size[head] <= s.rules.loop)
	return body.work <= (in_loop ? s.rules.in_loop : s.rules.usual)
}

// Count the caller and its loops in one pass. At an inner loop's head
// its size is complete, so add it once to the loop around it.
@(private = "file")
find_sizes :: proc(s: ^Inliner) {
	s.loop_size = scratch(u32, len(s.f.blocks.items), 0)
	#reverse for b in s.f.order.items {
		block := get_block(s.f, b)
		is := u32(len(block.params.items))
		for id in block.code.items do is += size_of_inst(s.f, get(s.f, id))
		s.size += is
		head := s.shape.loop[b]
		if head != NOWHERE do s.loop_size[head] += is
		if head == b && s.shape.outer[b] != NOWHERE do s.loop_size[s.shape.outer[b]] += s.loop_size[b]
	}
	if s.size > s.rules.small do s.rules.usual = 0
}

// That a value isn't null holds in what's left of a block once it's been shown there, and in all that are under that. Of the blocks that show it only the last is
// known, or the first of those that are under each other.
@(private = "file")
is_shown :: proc(s: ^Inliner, id: Id, b: Block_Id) -> bool {
	return s.shown[id] != NOWHERE && is_over(&s.shape, s.shown[id], b)
}

@(private = "file")
show :: proc(s: ^Inliner, id: Id, b: Block_Id) {
	if !is_shown(s, id, b) do s.shown[id] = b
}

// A branch above the block shows it, if that's the only way there.
@(private = "file")
show_by_branch :: proc(s: ^Inliner, b: Block_Id) {
	ways := preds_of(&s.shape, b)
	if len(ways) != 1 do return
	end := end_of(s.f, ways[0].from)
	if end.op != .Branch do return
	is := get(s.f, end.a)
	if is.op != (ways[0].edge != 0 ? .Eq : .Ne) do return
	if null, known := constant_of(s.f, is.b); known && null == 0 do show(s, is.a, b)
}

// So does something that's read or written there: a program that did that with null has ended, as there's nothing in the first page of memory.
@(private = "file")
show_by_use :: proc(s: ^Inliner, inst: ^Inst, b: Block_Id) {
	if (inst.op == .Load || inst.op == .Store) && inst.imm >= 0 && inst.imm < 4096 do show(s, inst.a, b)
}

// Whether all that's left of a block is a branch on this value, or on a truth that's made of it.
@(private = "file")
is_tested :: proc(f: ^Function, left: []Id, value: Id) -> bool {
	is := value
	for id in left {
		inst := get(f, id)
		if inst.a != is do return false
		if inst.op == .Branch do return true
		if inst.op != .Extend {
			if inst.op != .Eq && inst.op != .Ne do return false
			constant_of(f, inst.b) or_return
		}
		is = id
	}
	return false
}

@(private = "file")
find_sites :: proc(s: ^Inliner, only: []Id) {
	f := s.f
	s.shown = scratch(Block_Id, len(f.insts.items), NOWHERE)
	for &inst in f.insts.items do inst.mark = 0
	for b in f.order.items {
		code := get_block(f, b).code.items
		show_by_branch(s, b)
		for id, i in code {
			inst := get(f, id)
			show_by_use(s, inst, b)
			if inst.op != .Call || !is_wanted(s, get_call(f, inst), b) do continue
			if only != nil && !slice.contains(only, id) do continue
			call := get_call(f, inst)
			site := Site{call = id, block = b, to = call.to}
			left := code[i + 1:]
			if get(f, left[0]).op == .Second do site.second, left = left[0], left[1:]
			site.guarded = get(f, left[0]).op == .Unwound
			site.tested = site.second == NONE && is_tested(f, left, id)
			for arg, a in call.args[:min(int(call.sig.count), MOST_THERE)] {
				if arg != NONE && is_shown(s, arg, b) do site.there += {a}
			}
			append(&s.sites, site)
			s.size += s.bodies[site.to].size
			inst.mark = u32(len(s.sites))
			if site.second != NONE do get(f, site.second).mark = inst.mark
			if site.tested do for after in left do get(f, after).mark = inst.mark
		}
	}
}

// Where the results of the guarded ones are used, and whether those of the tested ones are anywhere else.
@(private = "file")
find_uses :: proc(s: ^Inliner) {
	note :: proc(s: ^Inliner, id: Id, b: Block_Id, user: Id, edge: int) {
		// Whether a block is only come to through this side of the branch.
		is_under :: proc(s: ^Inliner, side: Block_Id, b: Block_Id) -> bool {
			return len(preds_of(&s.shape, side)) == 1 && is_over(&s.shape, side, b)
		}
		which := get(s.f, id).mark
		if which == 0 do return
		site := &s.sites[which - 1]
		// The branch can give along what the call does, but not what's made of it, which is another one for each of the callee's returns.
		if site.tested && (site.block != b || user == NONE && id != site.call) do site.elsewhere = true
		if !site.guarded || site.block == b do return // its own branch, whose edges are made again
		out := get_block(s.f, site.block).out
		if is_under(s, out[1].to, b) do return
		if is_under(s, out[0].to, b) do append(&s.uses, Use{which - 1, user, b, edge})
		else do site.elsewhere = true
	}
	for b in s.f.order.items {
		block := get_block(s.f, b)
		for id in block.code.items {
			for ids in takes(s.f, get(s.f, id)) do for used in ids do if used != NONE do note(s, used, b, id, 0)
		}
		for side in 0 ..< out_count(s.f, b) do for id in block.out[side].args do note(s, id, b, NONE, side)
	}
}

// One block of the caller, with what's called in it.
@(private = "file")
go_over :: proc(s: ^Inliner, block: Block_Id) {
	f := s.f
	was := get_block(f, block)
	code, out := was.code.items, was.out
	s.cold, s.at = was.cold, block
	raised := s.before[block]
	was.code = {}
	reserve_list(f.arena, &was.code, len(code))
	for i := 0; i < len(code); i += 1 {
		id := code[i]
		inst := get(f, id)^
		if inst.op != .Call || inst.mark == 0 {
			put(s, id)
			raised = raised_after(f, &inst, raised)
			continue
		}
		site, call := &s.sites[inst.mark - 1], get_call(f, &inst)^
		body := &s.bodies[site.to]
		s.sig = call.sig
		give_args(s, site, &call, &body.f.sig)
		copy_body(s, body, raised)
		if site.second != NONE do i += 1
		if site.guarded {
			go_on_guarded(s, inst.mark - 1, code[i + 1], code[i + 2], out)
			return
		}
		if site.tested && !site.elsewhere {
			go_on_tested(s, site, code[i + 1:len(code) - 1], code[len(code) - 1], out)
			return
		}
		if len(s.exits) == 0 do return // it never returns
		one := meet(s, s.exits[:], s.cold)
		s.at, raised = one.from, one.raised
		settle_result(s, site, one)
		if .Fresh in call.effects && one.first != NONE && !never_null(f, one.first) do append(&s.objects, one.first)
	}
	for side in 0 ..< out_count(f, s.at) {
		get_block(f, s.at).out[side] = out[side]
		s.reached[out[side].to] = true
	}
}
