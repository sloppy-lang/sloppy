package lab

import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"
import opt ".."

// A module that names these symbols.
@(private = "file")
naming :: proc(arena: ^opt.Arena, symbols: ..cstring) -> ^opt.Lab_Module {
	code := opt.arena_make(arena, opt.Lab_Inst, len(symbols) + 1)
	for name, i in symbols do code[i] = {op = .Symbol, kind = .Obj, text = {name, nil}}
	code[len(symbols)] = {op = .Return}
	module := opt.arena_new(arena, opt.Lab_Module)
	module^ = {version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = opt.arena_make(arena, opt.Lab_Fn, 1)}
	module.functions[0] = {sig = {name = "lab_fn_0_0_v"}, code = code}
	return module
}

// As in every version, so a module that was kept still says what's in its data.
@(test)
a_number_says_the_same_as_ever :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	total: u64
	for n in 0 ..< 5000 {
		is, fine := constant(fmt.caprintf(n % 2 == 1 ? "con_%d_lab_fn_3_iw_i" : "con_%d", n))
		testing.expect(t, fine)
		for c in transmute([]u8)show_constant(&is) do total = mixed(total ~ u64(c)) + 1
	}
	testing.expect_value(t, total, 0x748013ab9ed5d0a3)
	for name in ([]cstring{"", "con_", "con__", "con_x", "con_1x", "con_12345678", "co_1", "mut_1"}) {
		_, fine := constant(name)
		testing.expectf(t, !fine, "`%s` is none", name)
	}
}

@(test)
addresses_within_some_bytes :: proc(t: ^testing.T) {
	is: Constant
	append(&is.addresses, Constant_Address{at = 16}, Constant_Address{at = 32})
	for c in ([]struct {
			at, width: u32,
			first:     int, // or -1
		}{{0, 16, -1}, {0, 17, 16}, {15, 1, -1}, {16, 1, 16}, {23, 1, 16}, {24, 8, -1}, {20, 32, 16}, {24, 32, 32}, {40, 8, -1}}) {
		address := address_within(&is, c.at, c.width)
		testing.expectf(t, (address == nil ? -1 : int(address.at)) == c.first, "%d bytes at %d", c.width, c.at)
	}
}

@(test)
constants_of_a_module :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	// con_0 names two others, and one of them itself.
	all := constants_of(naming(&arena, "con_0", "tab_x", "lab_str_2", "con_4", "con_0", "con_x"))
	testing.expect(t, len(all.all) > 2 && slice.is_sorted_by(all.all, proc(a, b: Named_Constant) -> bool {return string(a.name) < string(b.name)}))
	at := constants_data(&all)
	for &c in all.all {
		for address in c.addresses[:] {
			if _, one := constant(address.to); !one do continue
			there := false
			for other in all.all do there ||= other.name == address.to
			testing.expectf(t, there, "`%s` is named and isn't there", address.to)
		}
		is, known := at.ask(at.data, c.name)
		testing.expect_value(t, known, c.known)
		if !known do continue
		testing.expect(t, slice.equal(is.bytes, c.bytes[:c.size]) && len(is.addresses) == len(c.addresses))
		for b, i in c.bytes[c.size:] do testing.expect(t, raw_data(is.bytes)[int(c.size) + i] == ~b, "what comes after them is as it is there")
	}
	is, known := at.ask(at.data, "lab_str_2")
	testing.expect(t, known && is.literal && is.text == "sloppy")
	_, known = at.ask(at.data, "con_x")
	testing.expect(t, !known)
}

// The optimizer reads what a program is linked with, and hears the same of this object as it hears without it.
@(test)
an_object_says_what_an_optimizer_hears :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	names := make([]cstring, 200)
	for &name, i in names do name = fmt.caprintf("con_%d", i)
	all := constants_of(naming(&arena, ..names))
	asked := constants_data(&all)
	total: u64 // of all the bytes, which a linker sees more in than the optimizer does
	defer testing.expect_value(t, total, 0xc30bdabd148f8f6d)
	for arm64 in ([]bool{false, true}) {
		bytes := constants_object(&all, {"lab_fn_0_0_v"}, arm64)
		for b in bytes do total = mixed(total ~ u64(b)) + 1
		path := fmt.aprintf("%slab_data_%d%s.o", #directory + "../../build/", os.get_pid(), arm64 ? "_arm64" : "")
		testing.expect(t, os.write_entire_file(path, bytes) == nil)
		defer os.remove(path)
		linked, problem := opt.read_linked({path}, 1)
		testing.expect_value(t, problem, nil)
		if problem != nil do return
		defer opt.linked_clear(linked)
		testing.expect(t, opt.linked_needs(linked, "lab_fn_0_0_v") && !opt.linked_needs(linked, "lab_fn_1_0_v"))
		read := opt.linked_data(linked)
		for &c in all.all {
			here, known := asked.ask(asked.data, c.name)
			there, found := read.ask(read.data, c.name)
			testing.expect_value(t, found, known)
			testing.expectf(t, slice.equal(here.bytes, there.bytes) && len(here.addresses) == len(there.addresses), "%s", c.name)
			for a, i in here.addresses do testing.expectf(t, a == there.addresses[i], "%s, at %d", c.name, a.at)
		}
		for i in 0 ..< LITERAL_COUNT {
			name := fmt.caprintf("lab_str_%d", i)
			here, _ := literal_text(string(name))
			there, found := read.ask(read.data, name)
			testing.expect(t, found && there.literal && there.text == here)
		}
	}
}

@(test)
what_is_needed_goes_by_the_name :: proc(t: ^testing.T) {
	count := 0
	for i in 0 ..< 3000 do if needed(fmt.tprintf("lab_fn_%d_iw_i", i)) do count += 1
	testing.expectf(t, count > 1850 && count < 2150, "%d of 3000 are, and it should be two of three", count)
	testing.expect(t, !needed("sl_helper"), "the compiler's helpers aren't")
}
