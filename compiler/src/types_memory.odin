package sloppy

// What a type's objects can hold: whether they can be on a cycle and how the collector traces them, and how they're marked as shared with
// another thread. Apart from codegen.odin so they outlive the C generator.

import "core:slice"
import "core:strings"

/*
Cycles. An immutable value can only hold what was made before it, so a cycle has to go through something changed after it was made: a `mutable` object, or a
captured `var`'s box, which only a closure can reach. The runtime's collector never looks at a type whose objects can't be on a cycle, and it costs nothing. One that
can gets a `trace_` beside its `drop_`, and an entry in a table the runtime looks them up in by `drop`. The table is only written out if there's a root: a mutable
type, or a box, that could be on a cycle. Roots are registered while alive, as where trial deletion starts.
*/

// What a value of this type holds, directly. What a closure, an interface or an erased value holds is only known at run time.
@(private = "file")
held_types :: proc(t: ^Type) -> []^Type {
	out := make([dynamic]^Type, context.temp_allocator)
	#partial switch t.kind {
	case .Set:
		append(&out, ..type_members(t))
	case .Named:
		info := t.info
		switch {
		case info.is_prelude && (info.name == "Channel" || info.name == "Scope" || info.name == "Weak"):
		// What's queued in a channel isn't traced, so it counts as held from outside, which can only keep something alive. A `Weak` keeps nothing alive.
		case info.kind == .Distinct:
			if info.base != nil do append(&out, subst(info.base, info.params, t.args))
		case info.is_prelude && info.name == "Atom":
			// It holds its cell as an erased value, which is an `$AtomCell<T>`.
			cell := new(Type)
			cell.kind, cell.info, cell.args = .Named, info.pkg.types["$AtomCell"], t.args
			append(&out, cell)
		case is_list(info) || is_table(info):
			append(&out, ..t.args)
		case info.kind == .Record:
			for f in info.fields do append(&out, subst(f.type, info.params, t.args))
		case info.kind == .Union:
			for v in info.variants {
				for f in v.fields do append(&out, subst(f.type, info.params, t.args))
				for p in v.payload do append(&out, subst(p, info.params, t.args))
			}
		}
	}
	return out[:]
}

@(private = "file")
holds_anything :: proc(t: ^Type) -> bool {
	return t.kind == .Fn || t.kind == .Named && (t.info.kind == .Interface || t.info.is_prelude && t.info.name == "$Erased")
}

@(private = "file")
reachable :: proc(t: ^Type) -> map[string]^Type {
	key := type_key(t)
	if known, ok := g.reachable[key]; ok do return known
	key = strings.clone(key)
	seen := make(map[string]^Type)
	defer if lab_ir_keeps() do g.reachable[key] = seen
	stack := make([dynamic]^Type, context.temp_allocator)
	append(&stack, ..held_types(t))
	for len(stack) > 0 {
		u := canon(pop(&stack))
		if u.kind == .Variant do u = parent_of(u)
		key := type_key(u)
		if key in seen do continue
		seen[strings.clone(key)] = u
		if grows_without_end(u) do continue
		append(&stack, ..held_types(u))
	}
	return seen
}

// Whether what a value of this type holds could lead to a closure, an interface or an erased value, which could hold anything.
reaches_anything :: proc(t: ^Type) -> bool {
	t := canon(t)
	if holds_anything(t) do return true
	for _, u in reachable(t) {
		if holds_anything(u) do return true
	}
	return false
}

// Whether a value of this type could be on a cycle, or hold something that could be: whether it can reach itself through a mutable type, or reach anything at all.
on_cycle :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	if holds_anything(t) do return true
	key := type_key(t)
	if known, ok := g.on_cycle[key]; ok do return known
	key = strings.clone(key)
	reach := reachable(t)
	answer := false
	for _, u in reach {
		if holds_anything(u) do answer = true
	}
	if !answer && key in reach {
		answer = t.kind == .Named && t.info.is_mutable
		for _, u in reach {
			if !answer && u.kind == .Named && u.info.is_mutable && key in reachable(u) do answer = true
		}
	}
	if lab_ir_keeps() do g.on_cycle[key] = answer
	return answer
}

// C that tells the collector about what a value holds that could be on a cycle, or nothing. `label` is C, naming it in a report. This goes by the type
// rather than `ct.rc`, which an `Option` still being defined hasn't worked out yet.
visit_of :: proc(ct: ^C_Type, t: ^Type, value, label: string) -> string {
	if ct == &builder_ct || !on_cycle(t) do return ""
	if ct.heap do return tprintf("visit((SlObj *)%s, %s);", value, label)
	if ct.type.kind == .Named && ct.type.info.kind == .Interface do return tprintf("visit(%s.self, %s);", value, label)
	if !ct.visits {
		ct.visits = true
		sbprintf(&g.trace_protos, "static void trv_%d(%s x, SlVisit visit, const char *label);\n", ct.id, ct.name)
		b := strings.builder_make(context.temp_allocator)
		u := ct.type
		sbprintf(&b, "static void trv_%d(%s x, SlVisit visit, const char *label) {{\n  switch (x.tag) {{\n", ct.id, ct.name)
		if u.kind == .Set {
			for m, i in type_members(u) {
				if v := visit_of(ctype(m), m, tprintf("x.as.sl_m%d", i), "label"); v != "" do sbprintf(&b, "  case %d: %s break;\n", i, v)
			}
		} else {
			for variant, i in u.info.variants {
				for slot in variant_slots(u, i) {
					if v := visit_of(slot.ct, slot.type, tprintf("x.as.%s.%s", c_variant(variant.name), slot.name), "label"); v != "" do sbprintf(&b, "  case %d: %s break;\n", i, v)
				}
			}
		}
		strings.write_string(&b, "  default: break;\n  }\n}\n\n")
		start := strings.builder_len(g.traces)
		strings.write_string(&g.traces, strings.to_string(b))
		append(&g.lab_mem_helpers, [2]int{start, strings.builder_len(g.traces)})
	}
	return tprintf("trv_%d(%s, visit, %s);", ct.id, value, label)
}

// A trace for the objects whose drop is `drop`, and their row in the table, unless there's nothing in them to visit after all.
define_trace :: proc(drop: string, d: Drop_Def) {
	if d.trace == "" do return
	name := strings.concatenate({"trace_", drop[5:]})
	if !debug_lines do name = same_c_name("trace", d.struct_name, d.names, d.layout, d.trace)
	if name not_in g.traces_made {
		g.traces_made[name] = true
		sbprintf(&g.trace_protos, "static void %s(SlObj *o, SlVisit visit);\n", name)
		start := strings.builder_len(g.traces)
		sbprintf(&g.traces, "static void %s(SlObj *o, SlVisit visit) {{\n  %s *x = (%s *)o;\n%s}}\n\n", name, d.struct_name, d.struct_name, d.trace)
		if g.lab_split_size > 0 && !debug_lines && d.shape.kind != .Unknown {
			append(&g.lab_mem_traces, Lab_Mem_Pending{name, strings.clone(d.struct_name), lab_mem_keep(d.shape), {start, strings.builder_len(g.traces)}})
		}
	}
	sbprintf(&g.cycle_types, "  {{%s, %s, %s, %s}},\n", drop, name, d.label, d.root ? "true" : "false")
}

// A shape that outlives the batch it was described in.
lab_mem_keep :: proc(shape: Lab_Mem_Shape) -> Lab_Mem_Shape {
	keep :: proc(slots: []Lab_Mem_Slot) -> []Lab_Mem_Slot {
		out := slice.clone(slots)
		for &slot in out do slot.name, slot.label = strings.clone(slot.name), strings.clone(slot.label)
		return out
	}
	shape := shape
	shape.slots = keep(shape.slots)
	shape.arms = slice.clone(shape.arms)
	for &arm in shape.arms do arm = keep(arm)
	return shape
}

lab_mem_slot_of :: proc(ct: ^C_Type, t: ^Type, name, label: string) -> Lab_Mem_Slot {
	return {ct, t, name, label, ct.rc && ct != &builder_ct, ct != &builder_ct && on_cycle(t) ? .Value : .None}
}

lab_mem_variants :: proc(t: ^Type, slots: [][]Slot, labels: bool) -> [][]Lab_Mem_Slot {
	arms := make([][]Lab_Mem_Slot, len(slots))
	for s, i in slots {
		variant := t.info.variants[i]
		arms[i] = make([]Lab_Mem_Slot, len(s))
		for slot, j in s {
			label := !labels ? "" : j < len(variant.fields) ? variant.fields[j].name : variant.name
			arms[i][j] = {slot.ct, slot.type, aprintf("as.%s.%s", c_variant(variant.name), slot.name), labels ? aprintf(".%s", label) : "", counts(slot.type), .None}
		}
	}
	return arms
}

// What an object holds, for marking it as shared with another thread, is said by a `share_` that its row in `sl_share_types` names. Those are written out only
// at the end, because a program that sends nothing to another core wants none of it.

// The body of a `share_`, between its braces, or nothing if what it's for holds nothing counted and so needs no row. Without `protos`, the helpers it calls
// aren't made, as for comparing it with another.
share_text :: proc(def: Share_Def, protos, bodies: ^strings.Builder) -> string {
	if def.refuse != "" do return ""
	b := strings.builder_make(context.temp_allocator)
	for f in def.fields {
		s := share_of(f.ct, f.value, protos, bodies)
		if s == "" do continue
		if f.when_ != "" do sbprintf(&b, "    if (%s) %s\n", f.when_, s)
		else do sbprintf(&b, "    %s\n", s)
	}
	if strings.builder_len(b) == 0 && !def.forget do return ""
	loop := def.table ? "for (int64_t i = 0; i < x->used; i++) if (!(x->entries[i].hash & SL_ENTRY_DEAD)) " : def.each ? "for (int64_t i = 0; i < x->f_length; i++) " : def.ring ? "for (int64_t i = 0; i < x->count; i++) " : ""
	return tprintf("\n  %s%s *x = (%s *)o;\n  %s{{\n%s  }}\n", def.forget ? "sl_cycle_forget(o);\n  " : "", def.struct_name, def.struct_name, loop, strings.to_string(b))
}

share_refuses :: proc(name: string) -> string {
	return aprintf("`%s`", name)
}

lab_ir_share_refusal :: proc(t: ^Type) -> string {
	if !g.needs_shares || t.info.is_prelude && t.info.name == "$AtomCell" do return ""
	if walk_refuses(t) do return share_refuses(cycle_name(t))
	return ""
}

// C that marks what a value holds, or nothing if it holds nothing counted.
share_of :: proc(ct: ^C_Type, value: string, protos, bodies: ^strings.Builder) -> string {
	if !ct.rc || ct == &builder_ct do return ""
	if ct.heap do return tprintf("sl_share_add((SlObj *)%s);", value)
	if is_decimal_ct(ct) do return tprintf("sl_dec_share(%s);", value)
	if ct.type.kind == .Named && ct.type.info.kind == .Interface do return tprintf("sl_share_add(%s.self);", value)
	if !ct.shares && protos != nil {
		ct.shares = true
		sbprintf(protos, "static void shv_%d(%s x);\n", ct.id, ct.name)
		b := strings.builder_make(context.temp_allocator)
		u := ct.type
		sbprintf(&b, "static void shv_%d(%s x) {{\n  switch (x.tag) {{\n", ct.id, ct.name)
		if u.kind == .Set {
			for m, i in type_members(u) {
				if s := share_of(ctype(m), tprintf("x.as.sl_m%d", i), protos, bodies); s != "" do sbprintf(&b, "  case %d: %s break;\n", i, s)
			}
		} else {
			for variant, i in u.info.variants {
				for slot in variant_slots(u, i) {
					if s := share_of(slot.ct, tprintf("x.as.%s.%s", c_variant(variant.name), slot.name), protos, bodies); s != "" do sbprintf(&b, "  case %d: %s break;\n", i, s)
				}
			}
		}
		strings.write_string(&b, "  default: break;\n  }\n}\n\n")
		strings.write_string(bodies, strings.to_string(b))
	}
	return tprintf("shv_%d(%s);", ct.id, value)
}

// Only for aligned single-word payloads. The tag, not the width of the slot,
// decides whether share_of would add an object. Never inspect an inactive
// payload, a scalar, or anything needing its own sharing operation.
lab_share_tags :: proc(slots: [][]Slot) -> int {
	if len(slots) != 2 do return 0
	tags := 0
	for s, i in slots {
		if len(s) == 0 do continue
		ct := s[0].ct
		if !ct.rc do continue
		if !ct.heap do return 0
		tags |= 1 << uint(i)
	}
	return tags
}

// `MutList<T>` and `List<T>` are the same in memory, as `freeze` and `toMut` hand one over as the other; so are the maps and sets. So both have a root's place if the
// mutable one is a root.
twin_is_root :: proc(t: ^Type) -> bool {
	twin := type_clone(t^)
	switch t.info.name {
	case "List": twin.info = t.info.pkg.types["MutList"]
	case "Map": twin.info = t.info.pkg.types["MutMap"]
	case "Set": twin.info = t.info.pkg.types["MutSet"]
	}
	return twin.info.is_mutable && on_cycle(twin)
}

is_cycle_root :: proc(t: ^Type) -> bool {
	if t.info.is_mutable && on_cycle(t) {
		g.has_roots = true
		return true
	}
	return false
}

// Look through the stored values, including fields a custom marshal omits.
holds_type :: proc(t: ^Type, seen: ^map[^Named_Info]bool, matches: proc(^Type) -> bool) -> bool {
	t := canon(t)
	#partial switch t.kind {
	case .Set:
		for m in type_members(t) do if holds_type(m, seen, matches) do return true
	case .Named, .Variant:
		info := t.info
		if matches(t) do return true
		for a in t.args do if holds_type(a, seen, matches) do return true
		if info in seen do return false
		seen[info] = true
		for f in info.fields do if holds_type(subst(f.type, info.params, t.args), seen, matches) do return true
		for v in info.variants {
			for f in v.fields do if holds_type(subst(f.type, info.params, t.args), seen, matches) do return true
			for p in v.payload do if holds_type(subst(p, info.params, t.args), seen, matches) do return true
		}
		if info.kind == .Distinct && info.base != nil do return holds_type(subst(info.base, info.params, t.args), seen, matches)
	}
	return false
}
