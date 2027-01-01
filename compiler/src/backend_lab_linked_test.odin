#+build !wasi
package sloppy

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "../opt"

// The optimizer reads what a program is linked with from the files themselves (opt/linked.odin): the literals, the units and the constants as the compiler
// writes them here, and which of the program's functions something refers to.
@(test)
the_optimizer_reads_the_programs_constants :: proc(t: ^testing.T) {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	dir, err := os.make_directory_temp("", "sloppy-linked-*", context.allocator)
	if !testing.expect_value(t, err, nil) do return
	defer os.remove_all(dir)
	literals_path := fmt.aprintf("%s/beside.o", dir)
	data_path := fmt.aprintf("%s/constants.o", dir)
	archive_path := fmt.aprintf("%s/some.a", dir)
	other_path := fmt.aprintf("%s/other.o", dir)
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
		testing.expect(t, os.write_entire_file(literals_path, beside) == nil && os.write_entire_file(data_path, constants) == nil &&
			os.write_entire_file(archive_path, archive_of({member, lab_data_object({{name = "other", bytes = {1}}})})) == nil)
		machine: u16 = arch == .AArch64 ? 183 : 62
		linked, problem := opt.read_linked({literals_path, data_path, archive_path}, 2, machine)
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

		// A second definition makes even an otherwise usable datum
		// ambiguous. It can be in a section we can't read as constant.
		other := lab_data_object({{name = "pair", bytes = {9}}})
		testing.expect(t, os.write_entire_file(other_path, other) == nil)
		twice, issue := opt.read_linked({literals_path, other_path, data_path, literals_path}, 2)
		if !testing.expect_value(t, issue, nil) do return
		defer opt.linked_clear(twice)
		for name in ([]string{"pair", "lab_str_0", "Color_Green"}) do testing.expect(t, name not_in twice.data)
		testing.expect(t, "texts" in twice.data && opt.linked_needs(twice, "drop_it"))
		_, wrong_arch := opt.read_linked({archive_path}, 1, machine == 62 ? 183 : 62)
		testing.expect(t, wrong_arch != nil, "a member for another machine")
	}
	gone := fmt.aprintf("%s/gone.o", dir)
	_, problem := opt.read_linked({literals_path, gone}, 1)
	testing.expect_value(t, problem, fmt.aprintf("can't read %s", gone))
	testing.expect(t, os.write_entire_file(gone, "INPUT(-lc)") == nil)
	_, problem = opt.read_linked({gone}, 1)
	testing.expect_value(t, problem, fmt.aprintf("%s: it isn't an object or an archive", gone))
}

// The runtime promises hidden names by defining a constant byte. A weak
// definition, an archive and a shared library only contribute roots. Any
// of them can also make another definition ambiguous.
@(test)
linked_definitions_and_roots :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir, err := os.make_directory_temp(".", "linked-*", context.allocator)
	if !testing.expect_value(t, err, nil) do return
	defer os.remove_all(dir)
	marker :: "sl_release_runtime.sloppy"
	object := lab_data_object({
		{name = marker, bytes = {1}, fixed = true},
		{name = "table", bytes = make([]u8, 8), refs = slice.to_dynamic([]Lab_Datum_Ref{{0, "callback", 0}}), fixed = true},
	})
	here := fmt.aprintf("%s/a member.o", dir)
	if !testing.expect_value(t, os.write_entire_file(here, object), nil) do return
	check :: proc(t: ^testing.T, paths: []string, known: bool, loc := #caller_location) {
		inputs, problem := opt.read_linked(paths, 2)
		if !testing.expect_value(t, problem, nil, loc) do return
		defer opt.linked_clear(inputs)
		testing.expect_value(t, string(inputs.data[marker].bytes) == "\x01", known, loc)
		testing.expect(t, opt.linked_needs(inputs, "callback"), "the callback must stay", loc = loc)
	}
	check(t, {here}, true)
	weak, shared := slice.clone(object), slice.clone(object)
	sections :: proc(bytes: []u8) -> []opt.Elf_Section {
		h := (^opt.Elf_Header)(raw_data(bytes))
		return mem.slice_data_cast([]opt.Elf_Section, bytes[h.sections:])
	}
	syms := sections(weak)[4]
	mem.slice_data_cast([]opt.Elf_Symbol, weak[syms.at:][:syms.size])[syms.info].info = 0x21 // STB_WEAK | STT_OBJECT
	(^opt.Elf_Header)(raw_data(shared)).kind = 3 // ET_DYN
	sections(shared)[4].kind = .Dynamic_Symbols // only SHT_DYNSYM remains after stripping
	archive := archive_of({object})
	for bytes in ([][]u8{weak, shared, archive}) {
		path := fmt.aprintf("%s/other", dir)
		testing.expect_value(t, os.write_entire_file(path, bytes), nil)
		check(t, {path}, false)
		check(t, {here, path}, false)
		check(t, {path, here}, false)
	}
	// A thin archive given by its bare filename resolves a relative
	// member in the current directory. It may have spaces in its name.
	f, created := os.create_temp_file(".", "linked-*.a")
	if !testing.expect_value(t, created, nil) do return
	name := strings.clone(filepath.base(os.name(f)))
	_ = os.close(f)
	defer os.remove(name)
	header :: proc(label: string, size: int) -> string {return fmt.aprintf("%-16s%-32s%-10d`\n", label, "", size)}
	names := fmt.aprintf("%s/\n", here)
	thin := fmt.aprintf("!<thin>\n%s%s%s", header("//", len(names)), names, len(names)%2 == 0 ? "" : "\n")
	testing.expect_value(t, os.write_entire_file(name, fmt.aprintf("%s%s", thin, header("/0", len(object)))), nil)
	check(t, {name}, false)
	check(t, {here, name}, false)

	// A bad input must stop the build, as continuing could discard a
	// function that the link needs.
	for bad in ([]string{
		string(object[:12]), string(object[:len(object)-1]), string(archive[:len(archive)-1]),
		fmt.aprintf("!<arch>\n%sx", header("/", 1)), fmt.aprintf("!<arch>\n%s", header("/", -1)),
		fmt.aprintf("!<thin>\n%s", header("/0", 0)), fmt.aprintf("%s%s", thin, header("/1", 0)), fmt.aprintf("%s%s", thin, header("/0:12", 0)),
	}) {
		testing.expect_value(t, os.write_entire_file(name, bad), nil)
		linked, problem := opt.read_linked({here, name}, 2)
		if linked != nil do opt.linked_clear(linked)
		testing.expect(t, problem != nil && strings.contains(problem.?, name), "reject an unreadable link input")
	}
}

// A thin archive only points at its members. The lab must be able to
// recover their callbacks even after the build directory has gone away.
@(test)
saving_a_thin_archive_keeps_its_members :: proc(t: ^testing.T) {
	when !LAB_HOST do return
	context.allocator = context.temp_allocator
	if kit_find_program("llvm-ar") == "" do return
	dir, err := os.make_directory_temp(".", "@lab save-*", context.allocator)
	if !testing.expect_value(t, err, nil) do return
	defer os.remove_all(dir)
	member, archive := fmt.aprintf("%s/a member.o", dir), fmt.aprintf("%s/thin.a", dir)
	bytes := lab_data_object({{name = "table", bytes = make([]u8, 8), refs = slice.to_dynamic([]Lab_Datum_Ref{{0, "callback", 0}}), fixed = true}})
	if !testing.expect_value(t, os.write_entire_file(member, bytes), nil) do return
	run := run_child({"llvm-ar", "rcST", fmt.aprintf("./%s", archive), fmt.aprintf("./%s", member)}, capture = true)
	if !testing.expectf(t, run.code == 0, "llvm-ar: %s", string(run.stderr)) do return
	module := Lab_ABI_Module{version = LAB_ABI, inst_size = size_of(Lab_ABI_Inst)}
	save :: proc(dir, member, archive: string, module: ^Lab_ABI_Module) -> opt.Problem {
		return lab_save_in(dir, module, "lab_emit_release_parts_with", {member}, true, "", {archive}, nil)
	}
	if !testing.expect_value(t, save(dir, member, archive, &module), nil) do return
	testing.expect_value(t, os.remove(archive), nil)
	why, failed := save(dir, member, archive, &module).?
	testing.expect(t, failed && strings.contains(why, archive))
	testing.expect_value(t, os.remove(member), nil)
	modules, _ := filepath.glob(fmt.aprintf("%s/*.lab", dir))
	if !testing.expect_value(t, len(modules), 1) do return
	file: opt.Module_File
	defer opt.arena_clear(&file.arena)
	if !testing.expect_value(t, opt.load_module(modules[0], &file), nil) do return
	testing.expect(t, file.called.narrow == nil)
	inputs, problem := opt.read_linked({fmt.aprintf("%s/%s", dir, file.called.others[0])}, 1)
	if !testing.expect_value(t, problem, nil) do return
	defer opt.linked_clear(inputs)
	testing.expect(t, opt.linked_needs(inputs, "callback"))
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
