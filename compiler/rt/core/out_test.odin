#+build !wasi
package core

import "core:testing"

import "../abi"

@(test)
divides_toward_zero :: proc(t: ^testing.T) {
	testing.expect_value(t, [4]i64{sl_out_div(7, 2), sl_out_div(-7, 2), sl_out_div(7, -2), sl_out_div(-7, -2)}, [4]i64{3, -3, -3, 3})
	testing.expect_value(t, [4]i64{sl_out_rem(7, 2), sl_out_rem(-7, 2), sl_out_rem(7, -2), sl_out_rem(-7, -2)}, [4]i64{1, -1, 1, -1})
}

@(test)
quotes_as_a_literal_does :: proc(t: ^testing.T) {
	s := made_of("a \"b\" \\ \n \x01 ${c} $d")
	defer release(s)
	is_new(t, sl_out_quoted(s), `"a \"b\" \\ \n \x01 \${c} $d"`)
}

// What `main` failed with, after the name of its type. That name is only said once.
@(test)
says_the_type_of_a_failure_once :: proc(t: ^testing.T) {
	for c in ([][3]string {
		{"", "text", "text"}, // one that has no type to name
		{"Error", "no such file", "Error: no such file"},
		{"Missing", "Missing(3)", "Missing(3)"},
		{"Missing", "Missing", "Missing"},
		{"Missing", "Missing { at: 3 }", "Missing { at: 3 }"},
		{"Missing", "MissingToo(3)", "Missing: MissingToo(3)"},
		{"Missing", "Miss", "Missing: Miss"},
		{"app.store.Missing", "Missing(3)", "app.store.Missing(3)"},
		{"app.Held<store.Row>", "Held(3)", "app.Held<store.Row>(3)"},
		{"Held<Row>", "Row(3)", "Held<Row>: Row(3)"},
	}) {
		name := c[0] == "" ? nil : made_of(c[0])
		b: abi.Builder = ---
		sl_b_init(&b)
		sl_out_named(&b, name, made_of(c[1])) // which takes the text, and not the name
		is_new(t, sl_b_finish(&b), c[2])
		if name != nil do is_new(t, name, c[0])
	}
}

@(test)
drops_what_a_cell_holds :: proc(t: ^testing.T) {
	Cell :: struct {
		using object: abi.Object,
		holds:        ^abi.Object,
	}
	held := made_of("held")
	retain(held)
	cell := (^Cell)(sl_alloc(size_of(Cell), sl_out_drop_cell))
	cell.holds = held
	release(cell)
	is_new(t, held, "held")
}
