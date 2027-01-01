package opt

// Goes over a whole program: every function after those it calls, so that what's put in the place of a call is done, and is as good and as small as it gets.
//
// The functions that come to each other, by calling or by taking an address, are a group. A group is done after all it comes to, and what a function finds of
// another is there only once that one's group is done.
//
// A function can come to another by data as well, as what captures nothing is the address of one in an object that never changes. Whether it's called from there
// only shows once it's known which object that is. So the function is done first if it can be, and it's no reason for a group.
//
// Groups that don't come to each other in any way are done at the same time. Those that do by data are a unit, which one thread does in order. All that a
// function can turn out to call is in its own unit or in one that this waits for, so what's made of it doesn't depend on the threads.

// How many threads a pass may use on the program's functions.
threads_of :: proc(program: ^Program) -> int {
	return max(len(program.arenas), 1)
}

// One that works on a function on a thread takes it first, so that what's made for it is in memory that no other thread uses.
take_function :: proc(program: ^Program, f: ^Function, thread: int) {
	if program.arenas != nil do f.arena = &program.arenas[thread]
}

// What changes an object's count, which stays a call until `lower`. As one it's plain to see for whoever looks for a count that needn't be changed.
COUNTING :: [2]string{"lab_retain", "lab_release"}

// The function by this name, or NO_FUNCTION.
find_function :: proc(program: ^Program, name: string) -> u32 {
	i, there := program.by_name[name]
	return there && program.functions[i] != nil ? i : NO_FUNCTION
}

// Has each call of one of the program's own functions say which, where it fits. It's asked once they're all read: a pass that makes a call says it too.
find_calls :: proc(program: ^Program) -> Problem {
	return each(len(program.functions), threads_of(program), program, proc(program: ^Program, i, thread: int) -> Problem {
		f := program.functions[i]
		if f == nil do return nil
		for &inst in f.insts.items {
			if inst.op != .Call do continue
			call := get_call(f, &inst)
			to := find_function(program, string(call.sig.name))
			if to != NO_FUNCTION && misfit(call, &program.functions[to].sig) == "" do call.to = to
		}
		return nil
	})
}

// Puts small functions where they're called: a pass.
inline_calls :: proc(program: ^Program) -> Problem {
	w := Whole{program = program}
	find_graph(&w) or_return
	w.bodies = make([]Body, len(program.functions))
	each_after(w.graph.order, threads_of(program), &w, do_unit) or_return
	return remove_unused(program)
}

// Takes out the functions that nothing which is kept comes to.
remove_unused :: proc(program: ^Program) -> Problem {
	reach :: proc(reached: []bool, left: ^[dynamic]u32, i: u32) {
		if reached[i] do return
		reached[i] = true
		append(left, i)
	}
	unwound := find_function(program, "lab_unwound")
	all := find_refers(program) or_return
	reached := make([]bool, len(program.functions))
	left := make([dynamic]u32)
	for f, i in program.functions do if f != nil && f.kept do reach(reached, &left, u32(i))
	for len(left) > 0 {
		is := &all[pop(&left)]
		for to in is.called.items do reach(reached, &left, to)
		for to in is.taken.items do reach(reached, &left, to)
		// Where it's asked whether something is being unwound, what's written is a GUARD, which names no function and means this one.
		if is.asks && unwound != NO_FUNCTION do reach(reached, &left, unwound)
	}
	for &f, i in program.functions do if !reached[i] do f = nil
	return nil
}

// Which functions each comes to, and the groups of those that come to each other. The nodes are the functions, and after them data that never changes.
@(private = "file")
Graph :: struct {
	first, sure, to: [dynamic]u32, // node i comes to to[first[i]] up to to[first[i + 1]], each once. What's from to[sure[i]] on is data
	start, members:  [dynamic]u32, // the functions of group g: members[start[g]] up to members[start[g + 1]]
	units:           [dynamic]u32, // the groups of unit u, in the order that they're to be done in: units[u] up to units[u + 1]
	order:           Order, // of the units
}

// First come the groups that data makes too, which are the units. Then what's in them is gone over again without the data. That goes from one unit to the next,
// and as a unit comes after all that it comes to, it finds nothing of a later one there.
@(private = "file")
find_units :: proc(g: ^Graph) {
	nodes := make([]u32, len(g.first) - 1)
	for &node, i in nodes do node = u32(i)
	find_groups(g, nodes, true)
	count := len(g.start) - 1
	unit := make([]u32, len(nodes)) // of a node
	functions := make([dynamic]u32, 0, len(g.sure))
	for u in 0 ..< count {
		for node in g.members[g.start[u]:g.start[u + 1]] {
			unit[node] = u32(u)
			if int(node) < len(g.sure) do append(&functions, node)
		}
	}
	find_groups(g, functions[:], false)
	groups := len(g.start) - 1
	for group in 0 ..< groups {
		for len(g.units) <= int(unit[g.members[g.start[group]]]) do append(&g.units, u32(group))
	}
	for len(g.units) <= count do append(&g.units, u32(groups))
	find_order(g, unit, count)
}

@(private = "file")
find_order :: proc(g: ^Graph, unit: []u32, count: int) {
	order := Order{make([]u32, count), make([]u32, count + 1), nil}
	for u, i in unit {
		for to in g.to[g.first[i]:g.first[i + 1]] {
			if unit[to] == u do continue
			order.waits[u] += 1
			order.first[unit[to]] += 1
		}
	}
	for &first, i in order.first do if i > 0 do first += order.first[i - 1] // each one's end, and filling them in from there leaves the start
	order.after = make([]u32, order.first[count])
	for u, i in unit {
		for to in g.to[g.first[i]:g.first[i + 1]] {
			if unit[to] == u do continue
			order.first[unit[to]] -= 1
			order.after[order.first[unit[to]]] = u
		}
	}
	g.order = order
}

// After Tarjan, "Depth-First Search and Linear Graph Algorithms", starting with each of these nodes in turn. A group is numbered once all it comes to have been,
// and in a group a function comes after those it was the way to.
@(private = "file")
find_groups :: proc(g: ^Graph, roots: []u32, data: bool) {
	count := len(g.first) - 1
	number, low, next := scratch(u32, count, NO_PLACE), make([]u32, count), make([]u32, count)
	done := make([]bool, count)
	path, open := make([dynamic]u32), make([dynamic]u32)
	clear(&g.start)
	clear(&g.members)
	append(&g.start, 0)
	numbers: u32
	for root in roots {
		if number[root] != NO_PLACE do continue
		append(&path, root)
		for len(path) > 0 {
			f := path[len(path) - 1]
			if number[f] == NO_PLACE {
				number[f], low[f] = numbers, numbers
				numbers += 1
				next[f] = g.first[f]
				append(&open, f)
			}
			if next[f] < (data ? g.first[f + 1] : g.sure[f]) {
				callee := g.to[next[f]]
				next[f] += 1
				if number[callee] == NO_PLACE do append(&path, callee)
				else if !done[callee] do low[f] = min(low[f], number[callee])
				continue
			}
			pop(&path)
			if len(path) > 0 {
				above := path[len(path) - 1]
				low[above] = min(low[above], low[f])
			}
			if low[f] != number[f] do continue
			for member := NO_PLACE; member != f; {
				member = pop(&open)
				done[member] = true
				append(&g.members, member)
			}
			append(&g.start, u32(len(g.members)))
		}
	}
}

// Finds functions by name. Nearly all that's asked for are a few of the runtime's, time and again, so what was found is remembered by where the name is.
@(private = "file")
Names :: struct {
	program: ^Program,
	known:   []Known_Name,
}

@(private = "file")
Known_Name :: struct {
	name: rawptr,
	to:   u32,
}

@(private = "file")
find_name :: proc(names: ^Names, name: cstring) -> u32 {
	at := uintptr(rawptr(name))
	is := &names.known[(at ~ at >> 10) % uintptr(len(names.known))]
	if is.name != rawptr(name) do is^ = {rawptr(name), find_function(names.program, string(name))}
	return is.to
}

// What a function refers to, as often as it does. The lists are in its arena.
@(private = "file")
Refers :: struct {
	called, taken: List(u32), // the program's functions that it calls, and those that it has the address of
	other:         List(cstring), // what else it has the address of
	asks:          bool, // whether something is being unwound
}

@(private = "file")
refers :: proc(names: ^Names, f: ^Function) -> (is: Refers) {
	note :: proc(names: ^Names, f: ^Function, is: ^Refers, value: Id) {
		id := resolve(f, value)
		if get(f, id).op != .Symbol do return
		name := name_of(f, id)
		if to := find_name(names, name); to != NO_FUNCTION do push(f.arena, &is.taken, to)
		else do push(f.arena, &is.other, name)
	}
	for b in f.order.items {
		block := get_block(f, b)
		for id in block.code.items {
			inst := get(f, id)
			if inst.op == .Call {
				call := get_call(f, inst)
				to := call.to != NO_FUNCTION ? call.to : find_name(names, call.sig.name)
				if to != NO_FUNCTION do push(f.arena, &is.called, to)
			}
			for ids in takes(f, inst) do for taken in ids do if taken != NONE do note(names, f, &is, taken)
		}
		for side in 0 ..< out_count(f, b) do for arg in block.out[side].args do note(names, f, &is, arg)
		is.asks ||= asks_raised(f, b)
	}
	return is
}

// That of all the program's functions. It takes a look at every instruction, so it's for all threads.
@(private = "file")
find_refers :: proc(program: ^Program) -> (all: []Refers, problem: Problem) {
	Finding :: struct {
		program: ^Program,
		names:   []Names, // of a thread
		all:     []Refers,
	}
	finding := Finding{program, make([]Names, threads_of(program)), make([]Refers, len(program.functions))}
	for &names in finding.names do names = {program, scratch(Known_Name, 1024, Known_Name{nil, NO_FUNCTION})}
	each(len(finding.all), threads_of(program), &finding, proc(s: ^Finding, i, thread: int) -> Problem {
		f := s.program.functions[i]
		if f == nil do return nil
		take_function(s.program, f, thread)
		s.all[i] = refers(&s.names[thread], f)
		return nil
	}) or_return
	return finding.all, nil
}

// What `inline_calls` works with.
@(private = "file")
Whole :: struct {
	program: ^Program,
	graph:   Graph,
	sites:   []u32, // how many calls there are of each function
	bodies:  []Body,
}

@(private = "file")
find_graph :: proc(w: ^Whole) -> Problem {
	Nodes :: struct {
		graph:     ^Graph,
		functions: u32, // how many there are
		data:      [dynamic]cstring, // what comes after them
		by_name:   map[string]u32, // which node that is
		last:      [dynamic]u32, // of a node: the last one that was found to come to it
	}
	comes_to :: proc(nodes: ^Nodes, from, to: u32) {
		if nodes.last[to] == from do return
		nodes.last[to] = from
		append(&nodes.graph.to, to)
	}
	node_of :: proc(nodes: ^Nodes, symbol: cstring) -> u32 {
		if node, there := nodes.by_name[string(symbol)]; there do return node
		node := nodes.functions + u32(len(nodes.data))
		nodes.by_name[string(symbol)] = node
		append(&nodes.data, symbol)
		append(&nodes.last, NO_PLACE)
		return node
	}

	program, g := w.program, &w.graph
	count := len(program.functions)
	w.sites = make([]u32, count)
	taken := make([]bool, count)
	nodes := Nodes{graph = g, functions = u32(count), last = make([dynamic]u32, count)}
	for &last in nodes.last do last = NO_PLACE
	there: ^Data_At
	all := find_refers(program) or_return
	for &is, at in all {
		i := u32(at)
		append(&g.first, u32(len(g.to)))
		for to in is.called.items {
			w.sites[to] += 1
			comes_to(&nodes, i, to)
		}
		for to in is.taken.items {
			taken[to] = true
			comes_to(&nodes, i, to)
		}
		append(&g.sure, u32(len(g.to)))
		if program.functions[i] == nil || program.functions[i].data == nil do continue
		there = program.functions[i].data
		for symbol in is.other.items do comes_to(&nodes, i, node_of(&nodes, symbol))
	}
	for i := 0; i < len(nodes.data); i += 1 { // which can name other data
		append(&g.first, u32(len(g.to)))
		is := there.ask(there.data, nodes.data[i]) or_continue
		for address in is.addresses {
			to := find_function(program, string(address.to))
			if to != NO_FUNCTION do taken[to] = true
			comes_to(&nodes, u32(count + i), to != NO_FUNCTION ? to : node_of(&nodes, address.to))
		}
	}
	append(&g.first, u32(len(g.to)))
	for f, i in program.functions do if f != nil do f.taken = taken[i]
	find_units(g)
	return nil
}

// The functions of a group, some of which can have been removed.
@(private = "file")
members_of :: proc(w: ^Whole, group: u32) -> []u32 {
	return w.graph.members[w.graph.start[group]:w.graph.start[group + 1]]
}

// The groups of a unit, on one thread. What was worked out for one function is forgotten before the next, as nearly all of a program can be in one unit.
@(private = "file")
do_unit :: proc(w: ^Whole, unit, thread: int) -> Problem {
	functions := w.program.functions[:]
	for group in w.graph.units[unit] ..< w.graph.units[unit + 1] {
		for i in members_of(w, group) {
			if functions[i] == nil do continue
			take_function(w.program, functions[i], thread)
			improve(w, functions[i]) or_return
			free_all(context.allocator)
		}
		find_effects(w, group) or_return
		for i in members_of(w, group) {
			f := functions[i]
			if f == nil || string(f.sig.name) == COUNTING[0] || string(f.sig.name) == COUNTING[1] do continue
			w.bodies[i] = body_of(f, w.sites[i] == 1 && !f.kept && !f.taken)
		}
		free_all(context.allocator)
	}
	return nil
}

// One function, once those it comes to are done. It's simplified here, with what was put in and before it goes into others, so that no pass has to go over all
// of them for that. A call that was copied from one of them isn't looked at again, as that was done there. So one that comes to itself goes into another once.
@(private = "file")
improve :: proc(w: ^Whole, f: ^Function) -> Problem {
	found := make([dynamic]Id) // calls that were through a pointer
	forget_unused(f)
	find_callees(w.program, f, &found)
	tell(w.program, f)
	if inline_into(f, w.bodies, RULES) != 0 do tidy(f) or_return
	for round := 0; ; round += 1 {
		simplify(f) or_return
		tidy(f) or_return
		if round == 3 || !find_callees(w.program, f, &found) || inline_into(f, w.bodies, RULES, found[:]) == 0 do break
		tidy(f) or_return
	}
	return settled(w.program, f)
}

// A call that a pass before this took out of the code is still one of the function's calls. What it called wasn't waited for, so nothing may look there.
@(private = "file")
forget_unused :: proc(f: ^Function) {
	used := make([]bool, len(f.calls.items))
	for b in f.order.items {
		for id in get_block(f, b).code.items {
			inst := get(f, id)
			if inst.op == .Call do used[inst.c] = true
		}
	}
	for &call, c in f.calls.items do if !used[c] do call.to = NO_FUNCTION
}

// Has the calls of the program's own functions say what those may do, as far as that's been found. One that hasn't been gone over may do ANYTHING.
@(private = "file")
tell :: proc(program: ^Program, f: ^Function) {
	for &call in f.calls.items {
		if call.to != NO_FUNCTION && program.functions[call.to] != nil do call.effects = program.functions[call.to].effects
	}
}

// Whether a group's functions may come to themselves. One that's alone in its group calls itself where it took data to find that out.
@(private = "file")
comes_to_itself :: proc(w: ^Whole, group: u32) -> bool {
	members := members_of(w, group)
	if len(members) > 1 do return true
	f := w.program.functions[members[0]]
	if f != nil do for call in f.calls.items do if call.to == members[0] do return true
	return false
}

// What the functions of a group may do, once they're done. If they come to themselves they may never return, and each may do what's in any that it comes to. So
// they start with nothing but that, and are gone over until there's no more to find. What's found before then doesn't hold yet, and nothing goes by it.
@(private = "file")
find_effects :: proc(w: ^Whole, group: u32) -> Problem {
	around := comes_to_itself(w, group)
	functions := w.program.functions[:]
	for i in members_of(w, group) do if functions[i] != nil do functions[i].effects = around ? {.Stays} : {}
	for more := true; more; {
		more = false
		for i in members_of(w, group) {
			f := functions[i]
			if f == nil do continue
			tell(w.program, f)
			known := effects_of(&f.sig) // which is there for what counts, and says more than what's in it
			is := known != ANYTHING ? known : f.effects + effects_in(f)
			more ||= around && is != f.effects
			f.effects = is
		}
	}
	if around do for i in members_of(w, group) do if functions[i] != nil do settled(w.program, functions[i]) or_return
	return nil
}

// Takes out the tests of whether something is being unwound that what the calls may do answers.
@(private = "file")
settled :: proc(program: ^Program, f: ^Function) -> Problem {
	tell(program, f)
	return settle_raised(f) ? tidy(f) : nil
}

// A call through a pointer that turned out to be a function's address is a call of that. Says whether there were any, and has them in `found`.
@(private = "file")
find_callees :: proc(program: ^Program, f: ^Function, found: ^[dynamic]Id) -> bool {
	clear(found)
	for b in f.order.items {
		for id in get_block(f, b).code.items {
			inst := get(f, id)
			if inst.op != .Call_Ptr || get(f, inst.a).op != .Symbol || get(f, inst.a).flags != {} do continue
			name := name_of(f, inst.a)
			to := find_function(program, string(name))
			call := get_call(f, inst)
			if to == NO_FUNCTION || misfit(call, &program.functions[to].sig) != "" do continue
			sig := arena_new(f.arena, Lab_Sig)
			sig^ = call.sig^
			sig.name = name
			call.sig, call.to = sig, to
			inst.op, inst.a = .Call, NONE
			append(found, id)
		}
	}
	return len(found) > 0
}
