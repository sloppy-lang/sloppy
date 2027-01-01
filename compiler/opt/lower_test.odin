#+build !wasi
package opt

import "core:fmt"
import "core:strings"
import "core:testing"

// Where a count is put in and where it stays a call, which goes by how large a function and a loop are. The rest of what `lower` does is in
// tests/opt/lower.txt, and what it leaves uncleared in a new object in quick_test.odin.

// One that counts something twice: in a loop that stores this many words, and after it, where it has stored that many.
@(private = "file")
stores :: proc(counts: string, inside, after: int) -> string {
	some :: proc(b: ^strings.Builder, count: int) {
		for i in 0 ..< count do fmt.sbprintfln(b, "    store8 p0 + %d, p1", 16 + 8 * i)
	}
	b := strings.builder_make()
	strings.write_string(&b, "fn f(obj, i64) void {\nb0:\n    jump b1(0)\nb1(v1: word) head:\n")
	some(&b, inside)
	fmt.sbprintf(&b, "    v2 = add v1, 1\n%s    v3 = lt v2, p1\n    branch v3, b1(v2), b2\nb2:\n", counts)
	some(&b, after)
	fmt.sbprintf(&b, "%s    return\n}\n", counts)
	return strings.to_string(b)
}

// How many of the two are still a call, of `lab_retain` or `lab_release`.
@(private = "file")
calls_left :: proc(count: string, inside, after: int, nested := false) -> (left: int) {
	arena: Arena
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&arena)
	name := fmt.aprintf("lab_%s", count)
	one := fmt.aprintf(`fn %s(obj) void {{
b0:
    v1 = eq p0, null
    branch v1, b2, b1
b1:
    call sl_%s_slow(obj p0) void
    jump b2
b2:
    return
}}
`, name, count)
	source := stores(fmt.aprintf("    call %s(obj p0) void\n", name), inside, after)
	if nested {
		source, _ = strings.replace(source, "    jump b1", "    jump b3\nb3 head:\n    jump b1", 1)
		source, _ = strings.replace(source, "    return", "    v4 = lt p1, 0\n    branch v4, b3, b4\nb4:\n    return", 1)
	}
	program := must(program_of({function_of(source, &arena), function_of(one, &arena)}))
	must(run_pass(program, find_pass("lower")))
	f := program.functions[0]
	for b in f.order.items {
		for id in get_block(f, b).code.items {
			inst := get(f, id)
			if inst.op == .Call && string(get_call(f, inst).sig.name) == name do left += 1
		}
	}
	return left
}

// Outside a loop one stays a call in a large function. So does one in a loop that's large itself, but for a retain.
@(test)
a_count_stays_a_call_where_it_isnt_worth_its_size :: proc(t: ^testing.T) {
	leaves :: proc(t: ^testing.T, count: string, inside, after, expected: int, loc := #caller_location) {
		left := calls_left(count, inside, after)
		testing.expectf(t, left == expected, "with %d stores in the loop and %d after it a %s is called %d times", inside, after, count, left, loc = loc)
	}
	for count in ([]string{"release", "retain"}) {
		leaves(t, count, 0, 0, 0)
		leaves(t, count, 0, 50, 0)
		leaves(t, count, 50, 0, 0)
		leaves(t, count, 0, 65, 0) // count the caller before the first replacement
		leaves(t, count, 0, 66, 1)
		leaves(t, count, 0, 90, 1)
		leaves(t, count, 0, 1000, 1)
		leaves(t, count, 150, 0, 1)
	}
	leaves(t, "release", 193, 0, 1)
	leaves(t, "release", 194, 0, 2)
	leaves(t, "release", 250, 0, 2)
	leaves(t, "release", 1000, 1000, 2)
	leaves(t, "retain", 250, 0, 1)
	leaves(t, "retain", 1000, 1000, 1)
	// The size of the outer loop includes the smaller one inside it.
	testing.expect_value(t, calls_left("release", 180, 30, nested = true), 1)
}
