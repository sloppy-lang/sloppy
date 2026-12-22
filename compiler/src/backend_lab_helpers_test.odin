#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

@(test)
lab_helper_list_sizes_and_abi :: proc(t: ^testing.T) {
	gen: Gen
	ptr := C_Type{name = "SlString *", heap = true, rc = true}
	flag := C_Type{name = "bool"}
	wide := C_Type{name = "double"}
	short := C_Type{name = "uint16_t"}
	narrow := C_Type{name = "float"}
	aggregate := C_Type{name = "sl_T99", rc = true}
	gen.lab_inline_sizes[&aggregate] = 24
	unknown := C_Type{name = "SlDecimal", rc = true}
	if info, ok := lab_list_item_info(&gen, &ptr); testing.expect(t, ok) {
		testing.expect_value(t, info, Lab_Item_Info{8, 0})
	}
	if info, ok := lab_list_item_info(&gen, &flag); testing.expect(t, ok) do testing.expect_value(t, info, Lab_Item_Info{1, 0})
	if info, ok := lab_list_item_info(&gen, &wide); testing.expect(t, ok) do testing.expect_value(t, info, Lab_Item_Info{8, 2})
	if info, ok := lab_list_item_info(&gen, &short); testing.expect(t, ok) do testing.expect_value(t, info, Lab_Item_Info{2, 0})
	if info, ok := lab_list_item_info(&gen, &narrow); testing.expect(t, ok) do testing.expect_value(t, info, Lab_Item_Info{4, 1})
	if info, ok := lab_list_item_info(&gen, &aggregate); testing.expect(t, ok) do testing.expect_value(t, info, Lab_Item_Info{24, 3})
	_, ok := lab_list_item_info(&gen, &unknown)
	testing.expect(t, !ok)
}

// goes with the C path: how much C is left out before lowered helpers take its place, which a strict build has none of.
@(test)
lab_helper_list_commit_budget_and_metadata :: proc(t: ^testing.T) {
	gen := Gen{lab_split_size = 100}
	strings.write_string(&gen.funcs, strings.repeat("x", 210))
	append(&gen.lab_forwards.omit, [2]int{50, 60})
	append(&gen.lab_helpers,
	       Lab_Pending_Helper{name = "list_new_1", drop = "drop_1", item_size = 8, kind = .ListNew, span = {20, 30}},
	       Lab_Pending_Helper{name = "list_push_1", item_size = 8, kind = .ListPush, span = {30, 40}})
	lab_commit_helpers(&gen)
	testing.expect(t, gen.lab_ref_runtime == .Undecided && len(gen.lab_makers) == 0 && len(gen.lab_forwards.omit) == 1)
	strings.write_string(&gen.funcs, strings.repeat("x", 20))
	lab_commit_helpers(&gen)
	testing.expect(t, gen.lab_ref_runtime == .Shared && len(gen.lab_makers) == 2 && len(gen.lab_forwards.omit) == 3)
	if len(gen.lab_forwards.omit) == 3 {
		for start, i in ([3]int{20, 30, 50}) do testing.expect_value(t, gen.lab_forwards.omit[i][0], start)
	}
	if len(gen.lab_makers) == 2 {
		testing.expect_value(t, gen.lab_makers[0].symbol, "list_new_1")
		testing.expect_value(t, gen.lab_makers[0].entry, "fn_0_list_new_typed")
		testing.expect_value(t, gen.lab_makers[0].drop, "drop_1")
		testing.expect_value(t, gen.lab_makers[0].layout.item_size, 8)
		testing.expect_value(t, gen.lab_makers[1].symbol, "list_push_1")
		testing.expect_value(t, gen.lab_makers[1].entry, "fn_0_list_push_8")
	}
}
