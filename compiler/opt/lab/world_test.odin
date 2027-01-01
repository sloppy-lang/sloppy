package lab

import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// How long a test may take, its wait for the others' turns with the world included. One that crashes never lets go of `world_lock`, and this ends the rest.
@(private)
MOST_OF_A_TURN :: 5 * time.Minute

// The memory that a test has to itself, and a thread's.
@(private = "file")
Alone :: struct {
	world:     World,
	thread:    [THREAD_SIZE / 8]u64,
	unwinding: u8,
}

@(private = "file")
alone :: proc(t: ^testing.T, a: ^Alone, seed: u64) -> ^World {
	testing.set_fail_timeout(t, MOST_OF_A_TURN)
	sync.lock(&world_lock)
	testing.expect(t, map_shared(), "the shared memory isn't where it has to be")
	a.world = new_world((^[THREAD_SIZE]u8)(&a.thread), &a.unwinding)
	for i in 0 ..< TABLE_COUNT do put_table(i, u64(0x7E0000000000 + 16 * i))
	world_begin(&a.world, seed)
	return &a.world
}

@(private = "file")
done :: proc() {
	sync.unlock(&world_lock)
}

@(private = "file")
known :: proc(w: ^World, name: string, args: ..u64) -> u64 {
	given: [4]u64
	copy(given[:], args)
	result, _ := world_known(w, name, &given[0])
	return result[0]
}

@(private = "file")
call :: proc(w: ^World, text: string, args: ..u64) -> [2]u64 {
	name, _ := read_name(text)
	given := [5]u64{}
	copy(given[:], args)
	return world_call(w, name, text, &given[0])
}

@(test)
what_a_name_says :: proc(t: ^testing.T) {
	name, is := read_name("out_12_ip_b_uw")
	testing.expect(t, is && name.prefix == .Out && name.number == 12 && name.params == "ip" && name.result == 'b' && name.flags == {.Unwinds, .Writes})
	name, is = read_name("lab_fn_3_0_v")
	testing.expect(t, is && name.prefix == .Own && name.number == 3 && name.params == "" && name.result == 'v' && name.flags == {})
	name, is = read_name("var_0_f_o_rf")
	testing.expect(t, is && name.prefix == .Var && is_quiet(name) && name.flags == {.Only_Reads, .Fresh})
	for text in ([]string{
			"", "lab_fn", "out_", "out_1", "out_1_", "out_1_i", "out_1_i_", "out_x_i_i", "out_1234567890_i_i", "out_1_t_i", "out_1_i_k", "out_1_i_ii", "out_1_i_i_x", "in_1_i_i",
			"out_1_iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii_i",
		}) {
		_, is = read_name(text)
		testing.expectf(t, !is, "`%s` is no such name", text)
	}
}

// What a module of some seed is, and what it's called with, is the same on every machine and in every version, so a case can be had again by its seed alone.
@(test)
a_seed_gives_the_same_as_ever :: proc(t: ^testing.T) {
	mix :: proc(total: ^u64, n: u64) {total^ = mixed(total^ ~ n) + 1}
	total: u64
	rnd := random_from(1)
	for _ in 0 ..< 10000 {
		mix(&total, some_word(&rnd))
		mix(&total, some_float(&rnd))
		mix(&total, u64(some_float4(&rnd)))
	}
	testing.expect_value(t, total, 0xa152b0cc0c268529)

	total = 0
	a: Alone
	w := alone(t, &a, 0)
	defer done()
	for seed in u64(0) ..< 300 {
		world_begin(w, seed)
		mix(&total, world_memory(w))
		for text in ([]string{
				"out_1_iybfk_i", "out_2_puwcq_b_wg", "out_3_soxn_o_u", "out_4_rd_r", "out_5_ip_s_r", "out_6_i_o_n", "out_7_i_o_rf", "out_8_i_t_z", "out_9_f_j", "out_10_0_m",
				"var_11_b_l", "lab_fn_12_o_h", "out_13_o_o_f", "out_14_0_u_zu", "out_15_ex_x", "out_16_y_y", "out_17_w_v_n", "out_18_s_f_uw", "out_19_0_p",
			}) {
			name, _ := read_name(text)
			args: [8]u64
			for letter, i in transmute([]u8)name.params do args[i] = world_input(w, letter, u32(i), SHARED_BASE + 64)
			result := world_call(w, name, text, &args[0])
			mix(&total, w.log)
			if !w.stopped {
				mix(&total, result[0])
				mix(&total, result[1])
			}
			w.stopped = false
		}
		for text in ([]string{"lab_fn_1_0_i", "lab_fn_1_0_b", "lab_fn_1_0_h", "lab_fn_1_0_v"}) {
			name, _ := read_name(text)
			mix(&total, world_seen(w, name, true, {seed, seed}, {}))
		}
	}
	testing.expect_value(t, total, 0x7aa36648b438842d)
}

// What can't be the same in every run that does the same isn't seen, and the rest is.
@(test)
what_is_seen_of_an_argument :: proc(t: ^testing.T) {
	a: Alone
	w := alone(t, &a, 1)
	defer done()
	one, same, other := [4]u64{1, 2, 3, 4}, [4]u64{1, 2, 3, 4}, [4]u64{1, 2, 3, 5}
	texts := [3]cstring{"text", "text", "texts"}
	at :: proc(text: cstring) -> u64 {return u64(uintptr(rawptr(text)))}
	for c in ([]struct {
			name: string,
			a, b: u64,
			same: bool,
		}{
			{"out_1_i_v", 1, 2, false},
			{"out_1_b_v", 1, 0x101, true}, // what the register has above it
			{"out_1_y_v", 1, 0x101, true},
			{"out_1_y_v", 1, 0, false},
			{"out_1_f_v", 0x7ff8000000000000, 0xfff0000000000001, true}, // NaNs
			{"out_1_f_v", 0, 0x8000000000000000, false},
			{"out_1_w_v", address_of(&one), address_of(&same), true}, // a frame can be anywhere
			{"out_1_w_v", address_of(&one), address_of(&other), false},
			{"out_1_w_v_n", address_of(&one), address_of(&other), true}, // it doesn't read
			{"out_1_w_v", SHARED_BASE, SHARED_BASE + 8, false},
			{"out_1_x_v", tables.x[0], tables.x[1], true},
			{"out_1_a_v", at(texts[0]), at(texts[1]), true},
			{"out_1_a_v", at(texts[0]), at(texts[2]), false},
		}) {
		logs: [2]u64
		for arg, i in ([2]u64{c.a, c.b}) {
			world_begin(w, 1)
			name, _ := read_name(c.name)
			given := arg
			result := world_call(w, name, c.name, &given)
			logs[i] = is_quiet(name) ? result[0] : w.log
		}
		testing.expectf(t, (logs[0] == logs[1]) == c.same, "%s with %x and with %x: expected %s", c.name, c.a, c.b, c.same ? "the same" : "another")
	}
}

@(test)
a_quiet_call_gives_the_same_again :: proc(t: ^testing.T) {
	a: Alone
	w := alone(t, &a, 2)
	defer done()
	log := w.log
	first, never := call(w, "out_1_i_i_r", 5), call(w, "out_2_i_i_n", 5)
	testing.expect(t, w.log == log && first != never)
	w.shared.data[3] += 1
	testing.expect(t, call(w, "out_1_i_i_r", 5) != first, "it reads")
	testing.expect(t, call(w, "out_2_i_i_n", 5) == never, "and the other doesn't")
	call(w, "out_3_i_i", 5)
	testing.expect(t, w.log != log, "nobody can tell that this was called")
	testing.expect(t, call(w, "out_2_i_i_n", 5) == never)
}

@(test)
an_object_comes_and_goes :: proc(t: ^testing.T) {
	a: Alone
	w := alone(t, &a, 3)
	defer done()
	made := known(w, "sl_alloc", 40, 0)
	object := (^Counted)(uintptr(made))
	testing.expect(t, object.count == 1 && object.first == 0 && object.second == 0 && w.live == {0} && w.told == {})
	testing.expect(t, !world_gone(w, made, 1) && !world_gone(w, made + BLOCK_SIZE - 8, 8) && world_gone(w, made + BLOCK_SIZE - 4, 8), "it has that many bytes")

	// What nobody was told of isn't seen, or changed.
	before := world_memory(w)
	object.second = 1
	testing.expect_value(t, world_memory(w), before)
	call(w, "out_1_o_v", made)
	testing.expect(t, w.told == {0})
	before = world_memory(w)
	object.second += 1
	testing.expect(t, world_memory(w) != before)

	// What's in one that somebody was told of can be found by them.
	inner := known(w, "sl_alloc", 32, 0)
	object.first = inner
	testing.expect(t, w.told == {0})
	call(w, "out_1_0_v")
	testing.expect(t, w.told == {0, 1})

	known(w, "lab_retain", made)
	known(w, "lab_release", made)
	testing.expect(t, w.live == {0, 1} && object.count == 1 && w.wrong == "")
	known(w, "lab_release", made)
	testing.expect(t, w.live == {1} && w.told == {1} && world_gone(w, made, 1))
	testing.expect_value(t, known(w, "sl_alloc", 16, 0), made) // where the last one was
}

@(test)
objects_run_out :: proc(t: ^testing.T) {
	a: Alone
	w := alone(t, &a, 4)
	defer done()
	last: u64
	for _ in 0 ..< BLOCK_COUNT do last = known(w, "sl_alloc", 32, 0)
	testing.expect(t, !w.stopped && w.free_count == 0 && (^Counted)(uintptr(last)).size_class == 9)
	known(w, "sl_alloc", 32, 0)
	testing.expect(t, w.stopped, "there's memory for more than there's room for")
}

@(test)
what_the_runtimes_functions_give :: proc(t: ^testing.T) {
	a: Alone
	w := alone(t, &a, 5)
	defer done()
	literal :: proc(w: ^World, i: int) -> u64 {return address_of(&w.shared.literals[i])}
	sloppy, floppy, slo, long := literal(w, 2), literal(w, 3), literal(w, 6), literal(w, 7) // "sloppy", "floppy", "slo" and "a sloppy text"
	Case :: struct {
		name: string,
		args: [3]u64,
		low:  u64, // the low byte of what it gives
	}
	for c in ([]Case{
			{"lab_length", {long, 0, 0}, 13},
			{"sl_string_eq", {sloppy, address_of(&w.shared.strings[1]), 0}, 1},
			{"sl_string_eq", {sloppy, floppy, 0}, 0},
			{"sl_string_starts_with", {sloppy, slo, 0}, 1},
			{"sl_string_starts_with", {slo, sloppy, 0}, 0},
			{"sl_string_ends_with", {floppy, sloppy, 0}, 0},
			{"sl_string_ends_with", {address_of(&w.shared.strings[4]), sloppy, 0}, 1}, // "it's sloppy"
			{"lab_byte_at", {0, sloppy, 1}, 'l'},
			{"lab_div", {0, 250, 10}, 25},
			{"lab_rem", {0, 257, max(u64)}, 0},
			{"sl_out_div", {250, 10, 0}, 25},
			{"lab_ref_present", {sloppy, 0, 0}, 1},
			{"lab_ref_present", {0, 0, 0}, 0},
		}) {
		result := known(w, c.name, c.args[0], c.args[1], c.args[2])
		testing.expectf(t, u64(u8(result)) == c.low && w.wrong == "" && a.unwinding == 0, "%s gives %x, and not %x", c.name, result, c.low)
	}

	place := u64(uintptr(rawptr(INPUT_TEXTS[1])))
	testing.expect(t, known(w, "lab_byte_at", place, sloppy, 6) == max(u64) && a.unwinding == 1, "there's no byte after the last")
	a.unwinding = 0
	known(w, "lab_div", place, 0x8000000000000000, max(u64))
	testing.expect(t, a.unwinding == 1, "the least number has no opposite")
	a.unwinding = 0
	known(w, "lab_div", place, 1, 0)
	testing.expect(t, a.unwinding == 1, "a division by 0 fails")
	kept := known(w, "sl_defer_begin")
	testing.expect(t, kept == 1 && a.unwinding == 0)
	known(w, "sl_defer_end", kept, 1)
	testing.expect(t, a.unwinding == 1 && w.deferring == 0 && w.wrong == "")
}

// A literal is never let go of, so what counts it changes nothing.
@(test)
a_literal_isnt_counted :: proc(t: ^testing.T) {
	a: Alone
	w := alone(t, &a, 8)
	defer done()
	before := w.shared.literals
	for &literal in w.shared.literals {
		known(w, "lab_retain", address_of(&literal))
		for _ in 0 ..< 2 do known(w, "lab_release", address_of(&literal))
	}
	testing.expect(t, w.shared.literals == before && w.wrong == "")
}

@(test)
what_a_function_cant_be_given :: proc(t: ^testing.T) {
	a: Alone
	w := alone(t, &a, 6)
	defer done()
	s := w.shared
	gone := known(w, "sl_alloc", 32, 0)
	known(w, "lab_release", gone)
	// A string goes, and somebody counts it after that.
	s.strings[2].count = 1
	known(w, "lab_release", address_of(&s.strings[2]))
	s.strings[2].count = 1
	for c in ([]struct {
			name: string,
			args: [3]u64,
			why:  string,
		}{
			{"lab_length", {0, 0, 0}, "a function is given what's no string, or no object"},
			{"lab_length", {address_of(&s.objects[0]), 0, 0}, "a function is given what's no string, or no object"},
			{"lab_retain", {address_of(&s.objects[0]) + 8, 0, 0}, "a function is given what's no string, or no object"},
			{"lab_retain", {gone, 0, 0}, "a function is given an object that's gone"},
			{"lab_length", {address_of(&s.strings[2]), 0, 0}, "a function is given a string that has lost its text"},
			{"sl_free", {gone, 0, 0}, "a function is given an object that's gone"},
			{"sl_free", {address_of(&s.objects[0]), 0, 0}, "an object goes that's still counted"},
			{"memcmp", {address_of(&s.text), address_of(&s.data), 1}, "bytes are compared that are no text"},
			{"sl_alloc", {8, 0, 0}, "an object is made of a size that none has"},
			{"sl_alloc_more", {32, BLOCK_SIZE, 0}, "an object is made of a size that none has"},
			{"sl_out_div", {1, 0, 0}, "a number is divided by what nobody ruled out"},
			{"sl_defer_end", {0, 1, 0}, "a deferred call ends that isn't the last to have begun"},
			{"lab_retain", {0, 0, 0}, ""},
			{"memcmp", {0, 0, 0}, ""},
		}) {
		w.wrong = ""
		known(w, c.name, c.args[0], c.args[1], c.args[2])
		testing.expectf(t, w.wrong == c.why, "%s: `%s`, and not `%s`", c.name, w.wrong, c.why)
	}
	_, is := world_known(w, "theirs", nil)
	testing.expect(t, !is, "nobody knows that one")
}

// For a person, who reads what a function did to find where two runs part.
@(test)
what_a_call_says :: proc(t: ^testing.T) {
	a: Alone
	w := alone(t, &a, 7)
	defer done()
	said := strings.builder_make(context.temp_allocator)
	w.said = &said
	call(w, "out_1_ib_v", 0, 0x101)
	call(w, "out_2_i_i", 0x20)
	text := strings.to_string(said)
	testing.expectf(t, strings.has_prefix(text, "  out_1_ib_v(0, 0x1) with memory ") && strings.contains(text, "\n  out_2_i_i(0x20) with memory "), "it says `%s`", text)
}
