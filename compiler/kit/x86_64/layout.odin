package x86_64

import "base:intrinsics"
import "core:mem"
import "core:slice"
import "../../opt"
import "../codegen"

copies :: proc(w: ^Writer, edge: ^opt.Edge) -> bool {
	params := w.blocks[edge.to].params.items
	for id, k in edge.args do if w.values[id].home != w.values[params[k]].home do return true
	return false
}

// Prefer staying inside a loop, then a block that's only reached from
// here over a join. Break ties by the original order.
earlier :: proc(shape: ^opt.Shape, a, b: Block_Id) -> bool {
	if shape.depth[a] != shape.depth[b] do return shape.depth[a] > shape.depth[b]
	x, y := len(opt.preds_of(shape, a)), len(opt.preds_of(shape, b))
	if x != y do return x < y
	return shape.place[a] < shape.place[b]
}

layout :: proc(w: ^Writer) {
	// After coalescing there can be chains of jumps with no moves
	// between them. Follow only forward jumps so that even a loop
	// made of jumps alone keeps its backedge.
	f := w.f
	codegen.fit(&w.target, len(w.blocks))
	#reverse for b, j in f.order.items {
		block := &w.blocks[b]
		way := &block.out[0]
		w.target[b] = b
		if w.opts.layout && b != 0 && len(block.code.items) == 1 && opt.end_of(f, b).op == .Jump &&
		   w.shape.place[way.to] > u32(j) && !copies(w, way) {
			w.target[b] = w.target[way.to]
			if w.opts.check {
				entering(w, b)
				leaving(w, way)
			}
		}
	}
	if w.opts.check do mem.zero_slice(w.state[:])
	clear(&w.order)
	if !w.opts.layout || len(f.order.items) == 1 {
		append(&w.order, ..f.order.items)
		return
	}
	codegen.fit(&w.placed, len(w.blocks))
	mem.zero_slice(w.placed[:])
	for cold in ([2]bool{false, true}) {
		for first in f.order.items {
			if w.target[first] != first || w.placed[first] || (first != 0 && w.blocks[first].cold != cold) do continue
			b := first
			for b != NOWHERE {
				// Put a loop body just before its test when the test
				// is the only way into it. Enter with one jump, then
				// fall through on each turn. With several ways back
				// still take a short step, as past an ordinary byte.
				if w.blocks[b].head {
					tail := w.shape.preds[w.shape.first[b+1]-1].from
					if tail != b && !w.placed[tail] && w.blocks[tail].cold == cold && opt.end_of(f, tail).op == .Jump &&
					   (len(w.blocks[tail].code.items) <= 3 || (len(opt.preds_of(&w.shape, tail)) == 1 && w.shape.above[tail] == b)) {
						append(&w.order, tail)
						w.placed[tail] = true
					}
				}
				append(&w.order, b)
				w.placed[b] = true
				next := NOWHERE
				for way in w.blocks[b].out {
					if way.to == NOWHERE do continue
					to := w.target[way.to]
					if w.placed[to] || w.blocks[to].cold != cold do continue
					if next == NOWHERE || earlier(&w.shape, to, next) do next = to
				}
				b = next
			}
		}
	}
}

// Several ways out of a loop often give a join the same values. A branch
// can go straight to the moves before the join. When both arms go there,
// split chooses which moves to put first, so leave those to it.
fallthroughs :: proc(w: ^Writer) {
	for j in 1 ..< len(w.order) {
		b := w.order[j]
		if len(w.blocks[b].params.items) == 0 do continue
		ways := &w.blocks[w.order[j-1]].out
		if ways[1].to != NOWHERE && w.target[ways[0].to] == w.target[ways[1].to] do continue
		for &way in ways {
			if way.to != b do continue
			w.code[b].fall = &way
			w.code[b].moves = u32(len(w.labels))
			append(&w.labels, 0)
		}
	}
}

// Whether a loop with no other in it starts here, as its blocks are laid out.
starts_loop :: proc(w: ^Writer, at: int) -> bool {
	loop := w.shape.loop[w.order[at]]
	if loop == NOWHERE || w.blocks[loop].cold || w.around[loop] do return false
	return at == 0 || w.shape.loop[w.order[at-1]] != loop
}

// Room for the padding. How much of it is needed is known once the jumps
// before it have their final size: see finish.
align :: proc(w: ^Writer, to: int) {
	append(&w.jumps, Jump{at = len(w.o.text), room = to-1})
	extend_bytes(&w.o.text, to-1)
}

jump :: proc(w: ^Writer, #any_int to: u32, cc: u32 = ABSENT) {
	append(&w.jumps, Jump{at = branch(w.o, cc), target = to})
}

go :: proc(w: ^Writer, way: ^opt.Edge, next: Block_Id) {
	if len(way.args) > 0 {
		to := &w.code[way.to]
		if to.fall == way do w.labels[to.moves] = len(w.o.text)
		params := w.blocks[way.to].params.items
		for id, k in way.args do give(w, id, w.values[params[k]].home)
		move_all(w)
	}
	if w.opts.check do leaving(w, way)
	if w.target[way.to] != next do jump(w, w.target[way.to])
}

split :: proc(w: ^Writer, i: ^opt.Inst, next: Block_Id, condition: u32) {
	ways := &w.blocks[i.block].out
	taken := u32(w.target[ways[0].to] == next)
	if w.target[ways[0].to] == w.target[ways[1].to] && !copies(w, &ways[0]) {
		if !copies(w, &ways[1]) {
			if w.opts.check do leaving(w, &ways[0])
			go(w, &ways[1], next)
			return
		}
		taken = 0
	}
	there, here := &ways[taken], &ways[1-taken]
	cc := condition ~ taken
	to := &w.code[there.to]
	if to.fall != nil && slice.equal(there.args, to.fall.args) {
		// Check the inputs here. The fallthrough checks the moves.
		if w.opts.check {
			live_through(w, there)
			for id in there.args do use(w, id, true)
		}
		jump(w, to.moves, cc)
	} else if copies(w, there) {
		// Even if the destinations coincide, the arguments can differ.
		// Give the taken edge a stretch of its own.
		jump(w, len(w.labels), cc ~ 1)
		if w.opts.check {
			codegen.fit(&w.before_edge, len(w.state))
			copy(w.before_edge[:], w.state[:])
		}
		go(w, there, NOWHERE)
		if w.opts.check do w.state, w.before_edge = w.before_edge, w.state
		append(&w.labels, len(w.o.text))
	} else {
		if w.opts.check do leaving(w, there)
		jump(w, w.target[there.to], cc)
	}
	go(w, here, next)
}

// Scanners often compare a byte with several small numbers. If all
// matches take the same edge, test one bit. Check the upper bound first:
// bt wraps the bit number, but a large word mustn't match.
membership :: proc(w: ^Writer, at: ^int) -> bool {
	first := w.order[at^]
	value := w.insts[opt.end_of(w.f, first).a].a
	if w.shape.depth[first] == 0 || w.values[value].uses < 3 do return false
	found := &w.blocks[first].out[0]
	bits: u64
	after := at^
	for ; after < len(w.order) && after-at^ < 8; after += 1 {
		b := w.order[after]
		block := &w.blocks[b]
		end := opt.end_of(w.f, b)
		if after != at^ && (w.blocks[w.order[after-1]].out[1].to != b || len(opt.preds_of(&w.shape, b)) != 1 ||
		   len(block.params.items) != 0 || len(block.code.items) != 2 || end.op != .Branch ||
		   block.out[0].to != found.to || !slice.equal(found.args, block.out[0].args)) {
			break
		}
		test := &w.insts[end.a]
		if test.op != .Eq || test.a != value || !w.values[end.a].folded do break
		n, ok := opt.constant_of(w.f, test.b)
		if !ok || u64(n) >= 64 do break
		bits |= 1 << u64(n)
	}
	if after-at^ < 3 do return false
	last := w.order[after-1]
	miss := &w.blocks[last].out[1]
	if copies(w, miss) do return false
	if w.opts.check do leaving(w, miss)
	word := reg_of(w, value, AX)
	group(w.o, 7, direct(word), 63-i32(intrinsics.count_leading_zeros(bits)))
	jump(w, w.target[miss.to], ABOVE)
	immediate(w.o, R11, i64(bits))
	ins(w.o, 0x0fa3, word, direct(R11))
	at^ = after-1
	split(w, opt.end_of(w.f, last), after < len(w.order) ? w.order[after] : NOWHERE, CARRY)
	return true
}
