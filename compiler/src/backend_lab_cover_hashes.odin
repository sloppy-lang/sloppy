#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:slice"
import "core:strings"

// What a test program's functions are, for choosing tests and for `--since`: see backend_lab_cover.odin.

// What the call goes to: sl_cover_enter in rt/suite/cover.odin.
lab_con_cover_enter :: proc(g: ^Gen, call: ^Lab_Call) -> ^Lab_Function {
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	lab_con_words(&c, "sl_cover_enter", {0})
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

// What one build lowered, as a graph of what each function and datum names.
@(private = "file")
Cover_Graph :: struct {
	p:       ^Lab_IR_Program,
	nodes:   map[string]^C_Node,
	keyed:   map[string]^Lab_Cover_Fn, // by the lowered function's name
	texts:   map[string]int, // each text's datum, by its symbol
	paths:   map[string]string, // what each source path is from the repository's top
	scratch: strings.Builder,
	refs:    [dynamic]^C_Node,
}

// Once the program is lowered and resolved, and before its data is written: what each byte's function is (`test_cover_hashes`), and in a build for
// `--since`, which function has each byte and what each one is (`since_slot_names`, `since_hashes`, `cover_places`, `since_headers`),
// and in a program with a fixture for the whole run, what its host says it ran by.
lab_cover_finish :: proc(p: ^Lab_IR_Program, entries: []Lab_Function) -> (told: Lab_Cover_Told) {
	g := p.gen
	// A watcher's broker keeps a fixture for the whole run from one run to the next while what its host is made of is the same: see
	// `fixture_hashes`. Each host's is a number for all of it.
	watched := watch_inputs_fd >= 0 && len(g.lab_hosts) > 0
	if !lab_cover_on() && !watched do return
	cg := Cover_Graph{p = p}
	cg.scratch = strings.builder_make()
	for name, &entry in g.lab_cover do if entry.fn != "" do cg.keyed[entry.fn] = &entry
	for d, i in g.lab_data do cg.texts[d.symbol] = i
	for &fn in p.module.functions do cg.nodes[fn.name] = new(C_Node)
	for &fn in entries do if fn.name not_in cg.nodes do cg.nodes[fn.name] = new(C_Node)
	for &d in p.const_data do if d.name not_in cg.nodes do cg.nodes[d.name] = new(C_Node)
	for &fn in p.module.functions do lab_cover_node(&cg, &fn, false)
	for &fn in entries do lab_cover_node(&cg, &fn, true)
	for &d in p.const_data do lab_cover_datum(&cg, &d)
	// A fixture for the whole run is set up in a process of its own, so the function that asks for it counts as everything its host is made of,
	// and that includes the hosts of the fixtures it asks for in turn.
	asks := make(map[^C_Node]^C_Node, context.temp_allocator)
	for f, i in c.run_fixtures {
		asked, ok := g.plain_instances[f]
		if !ok || i >= len(g.lab_hosts) do continue
		host := g.lab_hosts[i] // in the same order: see `lab_ir_test_seed`
		from, to := cg.nodes[fmt.tprintf("lab_%s", asked.name)], cg.nodes[fmt.tprintf("lab_%s", host.name)]
		if from != nil && to != nil do asks[from] = to
	}
	for from, to in asks do from.more = lab_cover_whole(&cg, to, asks)
	if watched {
		told.made_of = make([]string, len(g.lab_hosts))
		for inst, i in g.lab_hosts {
			node := cg.nodes[fmt.tprintf("lab_%s", inst.name)]
			told.made_of[i] = fmt.aprintf("%x", node != nil ? lab_cover_whole(&cg, node, asks) : 0)
		}
	}
	if !lab_cover_on() do return
	asking := 0
	// For choosing tests, every function with a byte is apart from what calls it, and those that share a byte are added up.
	for name, entry in cg.keyed do cg.nodes[name].stop = true
	sums := make([]u64, COVER_SLOTS)
	for name, entry in cg.keyed {
		asking += 1
		sums[entry.slot] += c_graph_hash(cg.nodes[name], asking)
	}
	test_cover_hashes = sums
	if !test_since do return
	// For `--since`, what's made for a function someone wrote is part of it, and has no number of its own.
	since_slot_names = make(map[int]string)
	for slot, key in g.cover_taken do since_slot_names[slot] = key
	since_hashes = make(map[string]u64)
	for name, entry in cg.keyed {
		if !entry.part do continue
		cg.nodes[name].stop = false
	}
	for name, entry in cg.keyed {
		if entry.part do continue
		asking += 1
		since_hashes[entry.key] = c_graph_hash(cg.nodes[name], asking)
		if entry.place.what != "" {
			cover_places[entry.key] = entry.place
			since_headers[entry.key] = entry.header
		}
	}
	if len(c.run_fixtures) == 0 do return
	recorded :: proc(key: string) -> string {return fmt.aprintf("%s:%x", key, since_hashes[key])}
	functions := make([dynamic]Lab_Cover_Function)
	for _, entry in cg.keyed do append(&functions, Lab_Cover_Function{entry.slot, recorded(entry.key)})
	slice.sort_by(functions[:], proc(a, b: Lab_Cover_Function) -> bool {return a.slot < b.slot})
	told.functions = functions[:]
	told.recorded = make([]string, len(g.lab_hosts))
	for inst, i in g.lab_hosts do told.recorded[i] = recorded(lab_cover_of(g, inst).key)
	return
}

// What a name in a body stands for: a function with a byte by what it's recorded as, and anything else the build made by what it is, which the
// graph adds; a text by what it says. What's outside the build, as the runtime is, by its name.
@(private = "file")
lab_cover_name :: proc(cg: ^Cover_Graph, b: ^strings.Builder, name: string) {
	if node, found := cg.nodes[name]; found {
		append(&cg.refs, node)
		if entry, keyed := cg.keyed[name]; keyed do fmt.sbprintf(b, "fn:%s;", entry.key)
		else do strings.write_string(b, "@;")
		return
	}
	if at, found := cg.texts[name]; found {
		lab_cover_data(cg, b, at)
		return
	}
	if d, found := cg.p.direct[name]; found {
		fmt.sbprintf(b, "direct %v %v %d %d %s;", d.kind, d.symbol, d.width, d.value, d.kind == .Read ? "" : name)
		return
	}
	strings.write_string(b, lab_cover_text(cg, name))
	strings.write_byte(b, ';')
}

@(private = "file")
lab_cover_data :: proc(cg: ^Cover_Graph, b: ^strings.Builder, at: int) {
	d := cg.p.gen.lab_data[at]
	fmt.sbprintf(b, "text %s %s;", lab_cover_text(cg, string(d.bytes)), d.record)
}

// A text without where the repository is and the lines it names, which change with an edit above them. A path in it is said from the repository's
// top, as the program at another commit is somewhere else.
@(private = "file")
lab_cover_text :: proc(cg: ^Cover_Graph, text: string) -> string {
	if !strings.contains(text, ".slop") && !strings.contains(text, ".feature") && !strings.contains(text, "/") do return text
	text := since_without_top(text)
	out := strings.builder_make(context.temp_allocator)
	at := 0
	for at < len(text) {
		end := -1
		for suffix in ([]string{".slop", ".feature"}) {
			if i := strings.index(text[at:], suffix); i >= 0 && (end < 0 || at + i + len(suffix) < end) do end = at + i + len(suffix)
		}
		if end < 0 do break
		start := end
		for start > at && !strings.contains_rune(" \t\n\r\"'`(),;[]{}", rune(text[start - 1])) do start -= 1
		strings.write_string(&out, text[at:start])
		strings.write_string(&out, lab_cover_path(cg, text[start:end]))
		at = end
		// `:LINE` and `:LINE:COLUMN`
		for round in 0 ..< 2 {
			if at + 1 >= len(text) || text[at] != ':' || text[at + 1] < '0' || text[at + 1] > '9' do break
			at += 1
			for at < len(text) && text[at] >= '0' && text[at] <= '9' do at += 1
			strings.write_string(&out, ":#")
		}
	}
	strings.write_string(&out, text[at:])
	return strings.to_string(out)
}

@(private = "file")
lab_cover_path :: proc(cg: ^Cover_Graph, path: string) -> string {
	if found, ok := cg.paths[path]; ok do return found
	out := path
	if !strings.has_prefix(path, "<") && path != "" {
		real := real_path(path)
		for top in ([]string{since_top_real, since_top_dir}) {
			if top != "" && strings.has_prefix(real, top) && len(real) > len(top) && real[len(top)] == '/' {
				out = fmt.aprintf("<top>%s", real[len(top):])
				break
			}
		}
		if out == path && strings.has_prefix(real, "/") do out = real
	}
	cg.paths[strings.clone(path)] = out
	return out
}

// A function's own part of what it is, and what it names.
@(private = "file")
lab_cover_node :: proc(cg: ^Cover_Graph, fn: ^Lab_Function, entry: bool) {
	node := cg.nodes[fn.name]
	if node.hash != 0 do return // a name made twice is one function
	b := &cg.scratch
	strings.builder_reset(b)
	clear(&cg.refs)
	fmt.sbprintf(b, "%v %v %v\n", fn.result, fn.params[:], fn.takes[:])
	for r in fn.records do lab_cover_name(cg, b, r)
	strings.write_byte(b, '\n')
	for x in fn.fields {
		fmt.sbprintf(b, "field %s %s %v %v ", x.owner, x.member, x.result, x.mutable)
		lab_cover_name(cg, b, x.record)
		strings.write_byte(b, '\n')
	}
	// Which byte a function has can change with an edit elsewhere, and isn't part of what it is.
	cover := -1
	for call in fn.calls {
		strings.write_string(b, "call ")
		lab_cover_name(cg, b, call.symbol)
		fmt.sbprintf(b, " %v %v %v %v %v %v %v %v ", call.deferred, call.result, call.params, call.takes, call.no_release, call.immortal, call.lent, call.args)
		for r in call.records do lab_cover_name(cg, b, r)
		strings.write_byte(b, '\n')
		if call.instance == LAB_COVER_ENTER && len(call.args) == 1 do cover = call.args[0]
	}
	for op, i in fn.code {
		a, value := op.a, op.value
		if i == cover do value = 0
		if op.op == .Literal {
			lab_cover_data(cg, b, a)
			a = 0
		}
		// A lowered body's lines are where it is in the source. An entry's are how wide what it reads and writes is.
		fmt.sbprintf(b, "%v %v %d %d %d %d %d\n", op.op, op.kind, a, op.b, op.target, value, entry ? op.line : 0)
	}
	for o in fn.outside do lab_cover_name(cg, b, o)
	for w in fn.widens do fmt.sbprintf(b, "widen %d %d\n", w.outside, w.op)
	node.hash = hash.fnv64a(transmute([]u8)strings.to_string(b^)) | 1
	node.refs = make([]^C_Node, len(cg.refs))
	copy(node.refs, cg.refs[:])
}

@(private = "file")
lab_cover_datum :: proc(cg: ^Cover_Graph, d: ^Lab_Datum) {
	node := cg.nodes[d.name]
	if node.hash != 0 do return
	b := &cg.scratch
	strings.builder_reset(b)
	clear(&cg.refs)
	fmt.sbprintf(b, "datum %v %d ", d.fixed, len(d.bytes))
	strings.write_string(b, lab_cover_text(cg, string(d.bytes)))
	for r in d.refs {
		fmt.sbprintf(b, "\nref %d %d ", r.at, r.add)
		lab_cover_name(cg, b, r.name)
	}
	node.hash = hash.fnv64a(transmute([]u8)strings.to_string(b^)) | 1
	node.refs = make([]^C_Node, len(cg.refs))
	copy(node.refs, cg.refs[:])
}

// Everything a node is made of, whether it has a byte or not.
@(private = "file")
lab_cover_whole :: proc(cg: ^Cover_Graph, root: ^C_Node, asks: map[^C_Node]^C_Node) -> u64 {
	seen := make(map[^C_Node]bool, context.temp_allocator)
	todo := make([dynamic]^C_Node, context.temp_allocator)
	seen[root] = true
	append(&todo, root)
	sum: u64
	for len(todo) > 0 {
		node := pop(&todo)
		sum += node.hash
		if host, asking := asks[node]; asking && host not_in seen {
			seen[host] = true
			append(&todo, host)
		}
		for other in node.refs do if other not_in seen {
			seen[other] = true
			append(&todo, other)
		}
	}
	return sum
}

// A definition, as one of a graph of what each mentions, built once for all of them.
C_Node :: struct {
	hash:    u64, // of its text
	refs:    []^C_Node,
	stop:    bool, // left out of another's sum, with everything only it mentions
	more:    u64, // what it adds besides its own text
	visited: int, // the last sum that reached it
}

// A hash that changes if `root` changes, or anything it mentions that isn't a `stop`. `sum` numbers this call, counting from 1, so each node is visited
// only once.
c_graph_hash :: proc(root: ^C_Node, sum: int) -> u64 {
	total: u64 = 0
	todo := make([dynamic]^C_Node, context.temp_allocator)
	root.visited = sum
	append(&todo, root)
	for len(todo) > 0 {
		node := pop(&todo)
		total += node.hash + node.more
		for other in node.refs {
			if other.visited == sum || other.stop do continue
			other.visited = sum
			append(&todo, other)
		}
	}
	return total
}
