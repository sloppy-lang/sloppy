#+build !wasi
package sloppy

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "../opt"

// The optimizer reads what a program is linked with from the files themselves (opt/linked.odin): the literals, the units and the constants as the compiler
// writes them here, and which of the program's functions something refers to.
@(test)
the_optimizer_reads_the_programs_constants :: proc(t: ^testing.T) {
	dir :: "build/linked-test"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	before := lab_target
	defer lab_target = before
	for arch in ([]type_of(lab_target.arch){.X86_64, .AArch64}) {
		lab_target.arch = arch
		literals := []Lab_Data{{symbol = "lab_str_0", bytes = transmute([]u8)string("hello\x00there")}, {symbol = "lab_str_1"}, {symbol = "lab_str_2", bytes = transmute([]u8)string("x")}}
		beside := lab_adapter_object(literals, {{"Color_Green", 3}}, {{drop = "drop_it", trace = "trace_it"}, {drop = "drop_it", refuse = "no"}})
		constants := lab_data_object({
			{name = "pair", bytes = {1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7}, refs = slice.to_dynamic([]Lab_Datum_Ref{{8, "called", 0}}), fixed = true},
			{name = "changes", bytes = {1, 2, 3, 4, 5, 6, 7, 8}},
			{name = "texts", bytes = make([]u8, 24), refs = slice.to_dynamic([]Lab_Datum_Ref{{16, "lab_str_2", 8}, {0, "pair", 0}}), fixed = true},
			{name = "empty", bytes = make([]u8, 8), refs = slice.to_dynamic([]Lab_Datum_Ref{{0, "", 0}}), fixed = true},
		})
		// A member of an archive may never be linked, so what's in it is no help. What it refers to has to be there all the same.
		member := lab_data_object({{name = "in_archive", bytes = make([]u8, 8), refs = slice.to_dynamic([]Lab_Datum_Ref{{0, "called_by_archive", 0}}), fixed = true}})
		testing.expect(t, os.write_entire_file(dir + "/beside.o", beside) == nil && os.write_entire_file(dir + "/constants.o", constants) == nil &&
			os.write_entire_file(dir + "/some.a", archive_of({member, lab_data_object({{name = "other", bytes = {1}}})})) == nil)
		linked, problem := opt.read_linked({dir + "/beside.o", dir + "/constants.o", dir + "/some.a"}, 2)
		if !testing.expect_value(t, problem, nil) do return
		defer opt.linked_clear(linked)

		for name in ([]cstring{"main", "drop_it", "trace_it", "called", "called_by_archive", "lab_str_2"}) do testing.expectf(t, opt.linked_needs(linked, name), "something refers to `%s`", name)
		for name in ([]cstring{"pair", "drop", "nobody", "in_archive"}) do testing.expectf(t, !opt.linked_needs(linked, name), "nothing refers to `%s`", name)
		at := opt.linked_data(linked)
		ask :: proc(at: opt.Data_At, name: cstring) -> (opt.Datum, bool) {return at.ask(at.data, name)}
		for literal in literals {
			is, known := ask(at, strings.clone_to_cstring(literal.symbol))
			testing.expectf(t, known && is.literal && is.text == string(literal.bytes), "`%s` is %q, and was read as %q", literal.symbol, string(literal.bytes), is.text)
		}
		unit, unit_known := ask(at, "Color_Green")
		testing.expect(t, unit_known && !unit.literal && slice.equal(unit.bytes, []u8{1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0}) && len(unit.addresses) == 0, "an enum's unit")
		pair, pair_known := ask(at, "pair")
		testing.expect(t, pair_known && len(pair.bytes) == 17 && pair.bytes[16] == 7 && slice.equal(pair.addresses, []opt.Datum_Address{{8, "called", 0}}), "a constant with an address in it")
		texts, texts_known := ask(at, "texts")
		testing.expect(t, texts_known && slice.equal(texts.addresses, []opt.Datum_Address{{0, "pair", 0}, {16, "lab_str_2", 8}}), "its addresses come in order")
		// What can change, what has an address that isn't a symbol's, and what may not be there.
		for name in ([]cstring{"changes", "empty", "in_archive", "sl_share_types", "nobody"}) {
			_, known := ask(at, name)
			testing.expectf(t, !known, "nothing can be said of `%s`", name)
		}
	}
	_, problem := opt.read_linked({dir + "/beside.o", dir + "/gone.o"}, 1)
	testing.expect_value(t, problem, "can't read " + dir + "/gone.o")
	testing.expect(t, os.write_entire_file(dir + "/text.o", "INPUT(-lc)") == nil)
	_, problem = opt.read_linked({dir + "/text.o"}, 1)
	testing.expect_value(t, problem, dir + "/text.o: it isn't an object or an archive")
}

// An archive of these, without the index a linker looks for a name in.
archive_of :: proc(members: [][]u8) -> []u8 {
	out := strings.builder_make()
	strings.write_string(&out, "!<arch>\n")
	for bytes, i in members {
		sbprintf(&out, "%-16s%-12d%-6d%-6d%-8s%-10d`\n", tprintf("%d.o/", i), 0, 0, 0, "644", len(bytes))
		strings.write_bytes(&out, bytes)
		if len(bytes) % 2 == 1 do strings.write_byte(&out, '\n')
	}
	return out.buf[:]
}
