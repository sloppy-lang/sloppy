#+build !wasi
package sloppy

import "core:testing"

@(test)
type_extra_is_isolated_on_copy :: proc(t: ^testing.T) {
	a := Type{kind = .Set}
	type_extra_mut(&a).members = []^Type{&Type{kind = .Never}}
	b := type_clone(a)
	type_extra_mut(b).members = []^Type{&Type{kind = .Void}}
	testing.expect_value(t, len(type_members(&a)), 1)
	testing.expect(t, type_members(&a)[0].kind == .Never)
	testing.expect(t, type_members(b)[0].kind == .Void)
	param := Type{kind = .Param}
	copy := type_clone(param, context.temp_allocator)
	type_extra_mut(&param).constraints = []^Type{&Type{kind = .Prim}}
	testing.expect_value(t, len(type_constraints(&param)), 1)
	testing.expect(t, copy.extra == nil)
}
