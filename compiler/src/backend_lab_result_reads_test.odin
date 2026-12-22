#+build !wasi
#+feature dynamic-literals
package sloppy

import "core:strings"
import "core:testing"

@(test)
lab_result_read_contracts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, functions = {{
		name = "lab_fn_reads", params = {.Obj}, takes = {false}, records = {"T2", "T1"}, result = .Obj,
		calls = {{instance = "fn_result_value_T1", symbol = "lab_intrinsic_fn_result_value_T1",
		          params = {.Obj}, takes = {false}, records = {"T2", "T1"}, result = .Obj, args = {0}}},
		code = {{op = .Arg, kind = .Obj}, {op = .Call, kind = .Obj}, {op = .Return, a = 1}},
	}}}
	f := &m.functions[0]
	testing.expect_value(t, lab_verify(m), "")
	saved := f.calls[0]
	for name in ([]string{"fn_result_value_T3", "fn_result_value_T1_extra", "fn_result_error_0_T1", "fn_result_is_ok_T1"}) {
		f.calls[0].instance, f.calls[0].symbol = name, aprintf("lab_intrinsic_%s", name)
		testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
	}
	f.calls[0] = saved
	f.calls[0].no_release = true
	testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
	f.calls[0] = saved
	f.calls[0].deferred = true
	testing.expect(t, lab_verify(m) != "")
	f.calls[0] = saved
	f.calls[0].takes = {true}
	testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
	f.calls[0] = saved
	append(&f.calls, saved)
	f.calls[1].records = {"T3", "T1"}
	testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
}
