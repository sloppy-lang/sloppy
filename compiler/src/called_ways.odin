package sloppy

// The ways a function is called: which parameters a call leaves to their defaults, and which of them it can then let go of early. Apart from
// codegen.odin so they outlive the C generator.

import "core:os"
import "core:strings"

// A prelude built-in that has taken parameters since it was first written: how many it had then, after `self`, and what tells the instance given the
// new ones apart. `debug` took limits, and `Scope.spawn` took `on:`. It's 0 for any other.
grew_params :: proc(f: ^Fn_Info) -> (had: int, apart: string) {
	if is_debug(f) do return 1, " with limits"
	if f != nil && f.owner != nil && f.owner.is_prelude && f.owner.name == "Scope" && f.name == "spawn" do return 1, " on a core"
	return 0, ""
}

// Whether a call gives anything past the first `had` parameters, as `debug(x, depth: 2)` and `s.spawn(task, on: 1)` do.
gives_past :: proc(slots: []^Expr, had: int) -> bool {
	for slot, i in slots do if i >= had && slot != nil do return true
	return false
}

@(private = "file")
drop_facts :: proc(f: ^Fn_Info) -> Drop_Facts {
	if f == nil do return {}
	if known, ok := g.drop_facts[f]; ok do return known
	ready_body(f)
	facts := Drop_Facts{}
	if f.decl == nil || f.decl.body == nil || f.decl.is_extern || f.decl.is_generated || f.decl.reads_types || f.decl.is_fixture || f.decl.fixture_host do return facts
	if f.specialization != nil || f.taken != nil || f.default_of != nil || (f.owner != nil && f.owner.kind == .Interface) do return facts
	if _, made := g.made_without[f]; made do return facts
	for a in f.decl.args do if a.comptime do return facts
	for a, i in f.decl.args {
		if i >= 64 || a.default == nil || i >= len(f.bindings) || i >= len(f.params) do continue
		if name, is_name := a.default.v.(Ident); !is_name || name.name != "None" do continue
		t := prune(f.params[i].type)
		if t == nil || t.kind != .Named || t.info != option_info do continue
		if b := f.bindings[i]; b == nil || b.is_var || b.assigned || b.boxed do continue
		facts.allowed |= 1 << uint(i)
	}
	if facts.allowed == 0 do return facts
	walk := Asks_Walk{of = f.bindings[:]}
	asks_block(&walk, f.decl.body)
	facts.folds, facts.handed = walk.folds, walk.handed[:]
	// Only candidates take part in the fixed point. For everything
	// else droppable_of alone remembers the zero.
	g.drop_facts[f] = facts
	return facts
}

// Which of `f`'s parameters a call can leave out, by their places among those written: see `Without_Key`. Only one leaving out takes
// something away from: one a `let ... else` or an `if let` is on, or that's handed as it is to a function that can leave out what it's
// given. Any other is only read, which the C compiler does as well with `emit_unasked`'s constant, and leaving it out would only change
// how it inlines the function. Functions that hand parameters to each other are worked out together, to what follows from what each
// folds, so the answer is the same whichever of them the program reaches first.
@(private = "file")
droppable_params :: proc(f: ^Fn_Info) -> u64 {
	if f == nil do return 0
	if known, ok := g.droppable_of[f]; ok do return known
	if drop_facts(f).allowed == 0 {
		g.droppable_of[f] = 0
		return 0
	}
	// Each function `f` hands a parameter to, as it is, and each they hand one to, that isn't known yet.
	group := make([dynamic]^Fn_Info, context.temp_allocator)
	worth := make(map[^Fn_Info]u64, context.temp_allocator)
	append(&group, f)
	worth[f] = 0
	for i := 0; i < len(group); i += 1 {
		for h in drop_facts(group[i]).handed {
			if h.to in worth do continue
			if known, ok := g.droppable_of[h.to]; ok {
				worth[h.to] = known
			} else if drop_facts(h.to).allowed != 0 {
				append(&group, h.to)
				worth[h.to] = 0
			} else {
				g.droppable_of[h.to] = 0
			}
		}
	}
	for x in group do worth[x] = drop_facts(x).allowed & drop_facts(x).folds
	for changed := true; changed; {
		changed = false
		for x in group {
			facts := drop_facts(x)
			for h in facts.handed {
				bit := u64(1) << uint(h.index)
				if h.slot >= 64 || facts.allowed & bit == 0 || worth[x] & bit != 0 do continue
				if worth[h.to] & (1 << uint(h.slot)) != 0 {
					worth[x] |= bit
					changed = true
				}
			}
		}
	}
	for x in group do g.droppable_of[x] = worth[x]
	return worth[f]
}

// What's kept, by `ways_key`, from the passes before: see `Called_Ways`.
kept_both_ways: map[string]u64

@(private = "file")
ways_key :: proc(f: ^Fn_Info, to: []^Type) -> string {
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "%d", uint(uintptr(f)))
	for t in to do sbprintf(&b, ",%s", type_key(canon(t)))
	return strings.to_string(b)
}

// Which of `f`'s parameters, made for `to`, a call can leave out in this pass.
leavable :: proc(f: ^Fn_Info, to: []^Type) -> u64 {
	allowed := droppable_params(f)
	if allowed == 0 do return 0
	if passes_ahead() {
		key := ways_key(f, to)
		kept_ahead(f, key)
		return allowed &~ (kept_both_ways[key] or_else 0)
	}
	if len(kept_both_ways) == 0 do return allowed
	return allowed &~ (kept_both_ways[ways_key(f, to)] or_else 0)
}

note_called_ways :: proc(f: ^Fn_Info, to: []^Type) {
	full, left := f, u64(0)
	if key, made := g.made_without[f]; made do full, left = key.f, key.left
	if leavable(full, to) == 0 do return
	key := ways_key(full, to)
	if ways, ok := g.called_ways[key]; ok {
		ways.every &= left
		ways.some |= left
		g.called_ways[key] = ways
		if !g.retry_known && newly_mixed(key, ways) != 0 do g.retry_known = true
	} else {
		g.called_ways[strings.clone(key)] = {every = left, some = left}
	}
}

// Once calls disagree on a parameter they can't agree again in this pass. Only the next pass keeps it.
newly_mixed :: proc(key: string, ways: Called_Ways) -> u64 {
	both := ways.some &~ ways.every
	if both == 0 do return 0
	return both &~ (kept_both_ways[key] or_else 0)
}

// What tells an instance with any of the parameters a call can leave out from the one without them, which has the name the function
// would have if it didn't take them.
given_apart :: proc(f: ^Fn_Info, to: []^Type) -> string {
	full, left := f, u64(0)
	if key, made := g.made_without[f]; made do full, left = key.f, key.left
	given := leavable(full, to) &~ left
	if given == 0 do return ""
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, " given")
	for a, i in full.decl.args do if i < 64 && given & (1 << uint(i)) != 0 do sbprintf(&b, " %s", a.name)
	return strings.to_string(b)
}

// Whether `debug` without limits checks itself against `debug` with none given, for a test: see `debug_with_limits_shows_what_debug_does`.
debug_both :: proc() -> bool {
	return os.get_env("SLOPPY_TEST_DEBUG_BOTH", context.temp_allocator) != ""
}
