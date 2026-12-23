#+build !wasi
package sloppy

import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
Same_Test :: struct {
	p:       Lab_IR_Program,
	entries: [dynamic]Lab_Function,
}

// A function that calls each of `calls`, with its own argument, and has `word` in it.
@(private = "file")
add :: proc(s: ^Same_Test, name: string, word: int, calls: ..string) {
	b := lab_entry_begin(name, 1, .Void)
	lab_mem_const(&b, word)
	for symbol in calls do lab_entry_call(&b, symbol, {0}, .Void)
	append(&s.entries, lab_entry_end(&b, 0))
}

// What a function of this name is called afterwards.
@(private = "file")
now :: proc(s: ^Same_Test, name: string) -> string {
	d, renamed := s.p.direct[name]
	return renamed ? string(d.symbol) : name
}

@(private = "file")
calls_of :: proc(s: ^Same_Test, name: string) -> (symbols: string, count: int) {
	for f in s.entries do if f.name == now(s, name) {
		count += 1
		for call in f.calls do symbols = strings.concatenate({symbols, " ", call.symbol})
	}
	return
}

@(private = "file")
one :: proc(t: ^testing.T, s: ^Same_Test, a, b: string, kind := "", loc := #caller_location) {
	shared := strings.concatenate({kind, "lab_same_"})
	testing.expectf(t, now(s, a) == now(s, b) && strings.has_prefix(now(s, a), shared), "%s and %s are one: %s, %s", a, b, now(s, a), now(s, b), loc = loc)
	_, count := calls_of(s, a)
	testing.expect_value(t, count, 1, loc = loc)
}

@(private = "file")
apart :: proc(t: ^testing.T, s: ^Same_Test, a, b: string, loc := #caller_location) {
	testing.expectf(t, now(s, a) != now(s, b), "%s and %s stay apart, and both are %s", a, b, now(s, a), loc = loc)
	for name in ([]string{a, b}) {
		_, count := calls_of(s, name)
		testing.expect_value(t, count, 1, loc = loc)
	}
}

// Those with the same instructions that call the same are one, and what calls them calls that one, also where they call each other in a circle.
@(test)
functions_that_come_out_the_same_are_one :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s: Same_Test
	add(&s, "lab_call_fn_some_T1", 8, "lab_retain")
	add(&s, "lab_call_fn_some_T2", 8, "lab_retain")
	add(&s, "lab_call_fn_some_T3", 9, "lab_retain")
	add(&s, "lab_call_fn_some_T4", 8, "lab_release")
	add(&s, "lab_call_fn_first_T1", 0, "lab_call_fn_some_T1", "sl_abort")
	add(&s, "lab_call_fn_first_T2", 0, "lab_call_fn_some_T2", "sl_abort")
	add(&s, "lab_call_fn_first_T3", 0, "lab_call_fn_some_T3", "sl_abort")
	// A table's index and what makes it again call each other. The third's differ in the second of them only.
	for id in ([]string{"1", "2", "3"}) {
		index, rekey := strings.concatenate({"table_index_", id}), strings.concatenate({"table_rekey_", id})
		add(&s, index, 1, rekey)
		add(&s, rekey, id == "3" ? 3 : 2, index)
	}
	// One that calls itself.
	add(&s, "clone_1", 5, "clone_1")
	add(&s, "clone_2", 5, "clone_2")
	lab_ir_same(&s.p, &s.entries)
	one(t, &s, "lab_call_fn_some_T1", "lab_call_fn_some_T2")
	apart(t, &s, "lab_call_fn_some_T1", "lab_call_fn_some_T3")
	apart(t, &s, "lab_call_fn_some_T1", "lab_call_fn_some_T4")
	one(t, &s, "lab_call_fn_first_T1", "lab_call_fn_first_T2")
	apart(t, &s, "lab_call_fn_first_T1", "lab_call_fn_first_T3")
	one(t, &s, "table_index_1", "table_index_2")
	one(t, &s, "table_rekey_1", "table_rekey_2")
	apart(t, &s, "table_index_1", "table_index_3")
	apart(t, &s, "table_rekey_1", "table_rekey_3")
	one(t, &s, "clone_1", "clone_2")
	for f in s.entries do for call in f.calls {
		testing.expectf(t, now(&s, call.symbol) == call.symbol, "%s calls %s, which is gone", f.name, call.symbol)
	}
	symbols, _ := calls_of(&s, "lab_call_fn_first_T2")
	testing.expect_value(t, symbols, strings.concatenate({" ", now(&s, "lab_call_fn_some_T1"), " sl_abort"}))
}

// One whose loop calls each of `in_loop`, and that calls each of `after` once the loop has ended.
@(private = "file")
looping :: proc(name: string, in_loop, after: []string) -> Lab_Function {
	b := lab_entry_begin(name, 1, .Void)
	start := len(b.fn.code)
	leave := lab_mem_op(&b, .When, .Void, 0)
	for symbol in in_loop do lab_entry_call(&b, symbol, {0}, .Void)
	again := lab_mem_op(&b, .Jump)
	b.fn.code[again].target = start
	lab_mem_land(&b, leave)
	for symbol in after do lab_entry_call(&b, symbol, {0}, .Void)
	return lab_entry_end(&b, 0)
}

// LLVM can write a small function into the loop that calls it only where they're in the same part of the program, so each type has its own. So has
// each of what such a one calls. What isn't small or isn't in the loop is one, and what only copies that are gone called is gone too.
@(test)
what_a_loop_calls_stays_apart :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s: Same_Test
	for id in ([]string{"1", "2", "3", "4"}) {
		add(&s, strings.concatenate({"lab_call_fn_inner_T", id}), 1, "lab_retain")
		add(&s, strings.concatenate({"lab_call_fn_step_T", id}), 2, strings.concatenate({"lab_call_fn_inner_T", id}))
		add(&s, strings.concatenate({"lab_call_fn_after_T", id}), 3, "lab_retain")
		big := lab_entry_begin(strings.concatenate({"lab_call_fn_big_T", id}), 1, .Void)
		for i in 0 ..< LAB_SAME_SMALL do lab_mem_const(&big, i)
		append(&s.entries, lab_entry_end(&big, 0))
	}
	called :: proc(id: string) -> (in_loop, after: []string) {
		return slice.clone([]string{strings.concatenate({"lab_call_fn_step_T", id}), strings.concatenate({"lab_call_fn_big_T", id})}),
		       slice.clone([]string{strings.concatenate({"lab_call_fn_after_T", id})})
	}
	// Two that someone wrote, and two helpers that are the same, so one of them goes.
	s.p.module.functions = slice.clone([]Lab_Function{looping("lab_fn_1", called("1")), looping("lab_fn_2", called("2"))})
	for id in ([]string{"3", "4"}) do append(&s.entries, looping(strings.concatenate({"lab_call_fn_walk_T", id}), called(id)))
	lab_ir_same(&s.p, &s.entries)
	for name in ([]string{"lab_call_fn_step_T", "lab_call_fn_inner_T"}) {
		for id in ([]string{"1", "2", "3"}) {
			own := strings.concatenate({name, id})
			_, count := calls_of(&s, own)
			testing.expectf(t, now(&s, own) == own && count == 1, "%s is called %s, and there are %d", own, now(&s, own), count)
		}
		_, count := calls_of(&s, strings.concatenate({name, "4"}))
		testing.expectf(t, count == 0, "nothing calls %s4, and there are %d", name, count)
	}
	one(t, &s, "lab_call_fn_walk_T3", "lab_call_fn_walk_T4")
	for name in ([]string{"lab_call_fn_after_T", "lab_call_fn_big_T"}) {
		for id in ([]string{"2", "3", "4"}) do one(t, &s, strings.concatenate({name, "1"}), strings.concatenate({name, id}))
	}
}

// A type with the layout of others can come and go without what they share being called something else, which every part that calls it
// would be written again for.
@(test)
what_types_share_is_called_the_same_with_one_more :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	called :: proc(types: ..string) -> string {
		s: Same_Test
		add(&s, "lab_call_fn_other_T9", 1, "sl_abort")
		for type in types {
			add(&s, strings.concatenate({"lab_call_fn_some_", type}), 8, "lab_retain")
			add(&s, strings.concatenate({"lab_call_fn_first_", type}), 0, strings.concatenate({"lab_call_fn_some_", type}))
		}
		lab_ir_same(&s.p, &s.entries)
		return now(&s, "lab_call_fn_first_T1")
	}
	testing.expect_value(t, called("T1", "T2"), called("T0", "T1", "T2", "T3"))
}

// The runtime tells types apart by their drops, so two drops with the same instructions stay two when what's known of their types differs:
// what can't go to another thread, and what the report of a leak calls each.
@(test)
a_drop_is_also_what_its_type_is_known_for :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s: Same_Test
	for id in ([]string{"1", "2", "3", "4", "5", "6"}) {
		add(&s, strings.concatenate({"lab_drop_T", id}), 0, "lab_release")
		add(&s, strings.concatenate({"share_lab_drop_T", id}), 0, "sl_share_add")
	}
	add(&s, "trace_lab_drop_T5", 0, "sl_visit")
	add(&s, "trace_lab_drop_T6", 0, "sl_visit")
	append(&s.p.shares, Lab_Share_Row{"lab_drop_T1", "share_lab_drop_T1", ""}, Lab_Share_Row{"lab_drop_T2", "share_lab_drop_T2", ""},
	       Lab_Share_Row{"lab_drop_T3", "", "`var`"}, Lab_Share_Row{"lab_drop_T4", "", "`Db`"},
	       Lab_Share_Row{"lab_drop_T5", "share_lab_drop_T5", ""}, Lab_Share_Row{"lab_drop_T6", "share_lab_drop_T6", ""})
	append(&s.p.traces, Lab_IR_Trace{"lab_drop_T5", "trace_lab_drop_T5", "Node", true}, Lab_IR_Trace{"lab_drop_T6", "trace_lab_drop_T6", "Knot", true})
	main := lab_entry_begin("main", 1, .Void)
	s.p.trace_count_at = lab_mem_const(&main, len(s.p.traces))
	s.p.share_count_at = lab_mem_const(&main, len(s.p.shares))
	append(&s.entries, lab_entry_end(&main, 0))
	lab_ir_same(&s.p, &s.entries)
	one(t, &s, "lab_drop_T1", "lab_drop_T2")
	names := []string{"lab_drop_T1", "lab_drop_T3", "lab_drop_T4", "lab_drop_T5", "lab_drop_T6"}
	for a, i in names do for b in names[i+1:] do apart(t, &s, a, b)
	one(t, &s, "trace_lab_drop_T5", "trace_lab_drop_T6", "trace_")
	one(t, &s, "share_lab_drop_T1", "share_lab_drop_T6", "share_")
	testing.expect_value(t, len(s.p.shares), 5)
	testing.expect_value(t, len(s.p.traces), 2)
	for f in s.entries do if f.name == "main" {
		testing.expect_value(t, f.code[s.p.share_count_at].value, 5)
		testing.expect_value(t, f.code[s.p.trace_count_at].value, 2)
	}
	for row in s.p.shares do if row.refuse == "" do testing.expect_value(t, row.trace, now(&s, "share_lab_drop_T1"))
}

// Where a lowering has a function's name written out, that's what its copies are called, and what C calls by name stays.
@(test)
a_name_thats_written_out_is_kept :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s: Same_Test
	add(&s, "lab_ref_some_obj", 8, "lab_retain")
	add(&s, "lab_call_fn_some_T1", 8, "lab_retain")
	add(&s, "sl_program_hook", 8, "lab_retain")
	add(&s, "sl_program_end", 8, "lab_retain")
	lab_ir_same(&s.p, &s.entries)
	testing.expect_value(t, now(&s, "lab_call_fn_some_T1"), "lab_ref_some_obj")
	testing.expect_value(t, len(s.entries), 3)
	for name in ([]string{"lab_ref_some_obj", "sl_program_hook", "sl_program_end"}) {
		_, count := calls_of(&s, name)
		testing.expect_value(t, count, 1)
	}
}
