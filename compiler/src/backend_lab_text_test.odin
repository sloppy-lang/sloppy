#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

@(test)
lab_settles_substitutions_once :: proc(t: ^testing.T) {
	// A generated rule can name a parameter by another object. Its
	// replacement may itself name a parameter of the caller.
	a := Type{kind = .Param, name = "A"}
	b := Type{kind = .Param, name = "B"}
	other := Type{kind = .Param, name = "A"}
	unknown := Type{kind = .Var}
	errors := Type{kind = .Set}
	type_extra_mut(&errors).members = []^Type{&b, t_void}
	fn := Type{kind = .Fn, params = []^Type{&other, &unknown}, ret = &errors}
	got := lab_settle_type(&fn, []^Type{&a, &b}, []^Type{&b, t_void})
	testing.expect(t, got.params[0] == &b && got.params[1] == t_void)
	testing.expect(t, got.ret == t_void)
	testing.expect(t, fn.params[0] == &other && fn.params[1] == &unknown && type_members(&errors)[0] == &b)
}

@(test)
types_equal_through_sets_and_bound_vars :: proc(t: ^testing.T) {
	int1 := Type{kind = .Prim, prim = .Int}
	int2 := Type{kind = .Prim, prim = .Int}
	text := Type{kind = .Prim, prim = .String}
	bound := Type{kind = .Var, bound = &int1}
	testing.expect(t, types_equal(&int1, &int2))
	testing.expect(t, !types_equal(&int1, &text))
	testing.expect(t, types_equal(&bound, &int2))
	info, other_info := Named_Info{}, Named_Info{}
	a := Type{kind = .Named, info = &info}
	b := Type{kind = .Named, info = &info}
	c := Type{kind = .Named, info = &other_info}
	testing.expect(t, types_equal(&a, &b))
	testing.expect(t, !types_equal(&a, &c))
	// A set with the same value under two spellings is flattened to one member.
	set := Type{kind = .Set, extra = &Type_Extra{members = []^Type{&int2, &bound}}}
	testing.expect(t, prune(&set) == &int2)
	testing.expect(t, types_equal(&set, &int1))
	testing.expect(t, types_equal(&set, &set))
}

@(test)
lab_variant_layout_boundary :: proc(t: ^testing.T) {
	// A ninth distinct variant has the same layout as the eighth.
	// They must have one parent and the same ordered members.
	file := new(Source_File)
	file.path, file.text = "layout.slop", "fn main() {}"
	check_program(file)
	p: Lab_IR_Program
	if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
	defer p.gen^ = {}
	info := new(Named_Info)
	info.kind, info.name = .Union, "Choice"
	members := make([]^Type, 9)
	for name, i in ([]string{"G", "F", "E", "D", "C", "B", "A"}) {
		n := new(Named_Info)
		n.name = name
		members[i] = new_clone(Type{kind = .Named, info = n})
	}
	members[7] = variant_type(info, nil, 0)
	members[8] = variant_type(info, nil, 1)
	small_in := Type{kind = .Set}
	type_extra_mut(&small_in).members = members[:8]
	small := lab_canon(&small_in)
	large_in := Type{kind = .Set}
	type_extra_mut(&large_in).members = members
	large := lab_canon(&large_in)
	testing.expect(t, small == large)
	testing.expect_value(t, len(type_members(small)), 8)
	for m, i in type_members(small) {
		testing.expect(t, m.kind == .Named)
		if i > 0 do testing.expect(t, type_members(small)[i-1].info.name < m.info.name)
	}
}

@(test)
lab_keeps_cleanup_signatures :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "cleanup.slop"
	file.text = `
fn saved(s: string, yes: bool): int {
  defer {
    if yes { print(s) }
  }
  return twice(s.length)
}
fn twice(n: int): int { return n + n }
fn main() { print(debug(saved("ok", yes: true))) }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	p: Lab_IR_Program
	if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
	defer p.gen^ = {}
	entries: [dynamic]Lab_Function
	if !testing.expect_value(t, lab_ir_resolve(&p, &entries), "") do return
	testing.expect_value(t, lab_verify(p.module), "")
	parent, cleanup := false, false
	for &f in p.module.functions {
		if strings.has_prefix(f.name, "lab_fn_cleanup_") {
			cleanup = len(f.params) == 2 && f.params[0] == .Bool && f.params[1] == .Str
		} else if f.display == "saved" {
			parent = len(f.params) == 2 && f.params[0] == .Str && f.params[1] == .Bool
		}
	}
	testing.expect(t, parent && cleanup)
}
