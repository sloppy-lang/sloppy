#+build !wasi
package sloppy

import "core:os"
import "core:slice"
import "core:testing"

// Which objects of its C a program has, and which libraries. Each case is a package's files, as objects.txt would have them, and what the program calls. The
// libraries are archives made here, which the choice reads as it does any.
@(private = "file")
DIR :: "build/linked-c-test"

@(private = "file")
linked_object :: proc(name: string, defines: []string = nil, needs: []string = nil, weak: []string = nil, stays := "") -> Lab_IR_Object {
	return {name = name, path = name, defines = slice.clone(defines), needs = slice.clone(needs), weak = slice.clone(weak), stays = stays}
}

// A file that `link` names, prepared as `objects`, whose first is the file itself.
@(private = "file")
linked_file :: proc(pkg: ^Package, source: string, objects: ..Lab_IR_Object) -> Lab_IR_Prepared {
	all := slice.clone(objects)
	all[0].path, all[0].name = source, LAB_IR_FILE_OBJECT
	return {source = source, pkg = pkg, objects = all, linked = true}
}

@(private = "file")
linked_library :: proc(t: ^testing.T, name: string, defines: []string, needs: []string = nil) {
	data := make([dynamic]Lab_Datum)
	for d, i in defines {
		refs := make([dynamic]Lab_Datum_Ref)
		if i == 0 do for need, j in needs do append(&refs, Lab_Datum_Ref{8 * j, need, 0})
		append(&data, Lab_Datum{name = d, bytes = make([]u8, 8 * max(1, len(refs))), refs = refs, fixed = true})
	}
	testing.expect(t, os.write_entire_file(tprintf("%s/%s", DIR, name), archive_of({lab_data_object(data[:])})) == nil)
}

@(private = "file")
linked_with :: proc(t: ^testing.T, what: string, calls: []string, prepared: []Lab_IR_Prepared, prebuilt: []Lab_IR_Prebuilt, objects: []string, libraries: []string = nil, loc := #caller_location) {
	called := make(map[string]bool)
	for name in calls do called[name] = true
	linked := lab_ir_linked(called, prepared, prebuilt, {DIR}, DIR + "/runtime.o")
	testing.expectf(t, slice.equal(linked.objects, objects), "%s: it's linked with %v, and not %v", what, linked.objects, objects, loc = loc)
	testing.expectf(t, slice.equal(linked.prebuilt, libraries), "%s: it's given %v, and not %v", what, linked.prebuilt, libraries, loc = loc)
}

@(test)
a_program_has_the_c_it_calls :: proc(t: ^testing.T) {
	pkg, other := new(Package), new(Package)
	files := []Lab_IR_Prepared{
		linked_file(pkg, "a.c", linked_object("", {"a", "a_more"}, {"b"}), linked_object("entries.o", {"sloppy_entry_0_a"}, {"a"})),
		linked_file(pkg, "b.c", linked_object("", {"b"}, weak = {"hook"})),
		linked_file(pkg, "hook.c", linked_object("", {"hook"})),
		linked_file(pkg, "alone.c", linked_object("", {"alone"})),
	}
	linked_with(t, "one that calls nothing", {"sl_print"}, files, nil, {})
	linked_with(t, "one file", {"alone"}, files, nil, {"alone.c"})
	// What `hook.c` defines is called by `b.c`, whose own is only a default.
	linked_with(t, "what a file calls, in turn", {"a_more"}, files, nil, {"a.c", "b.c", "hook.c"})
	linked_with(t, "a function with no symbol of its own", {"sloppy_entry_0_a"}, files, nil, {"a.c", "entries.o", "b.c", "hook.c"})

	kept := []Lab_IR_Prepared{linked_file(pkg, "starts.c", linked_object("", nil, {"alone"}, stays = "it runs something")), linked_file(pkg, "alone.c", linked_object("", {"alone"}))}
	linked_with(t, "a file that runs something by itself", {}, kept, nil, {"starts.c", "alone.c"})

	// The file is the same for both packages, and what calls the header's `static` functions is each package's own.
	twice := []Lab_IR_Prepared{
		linked_file(pkg, "a.c", linked_object("", {"a"}), linked_object("entries.o", {"sloppy_entry_0_one"})),
		linked_file(other, "a.c", linked_object("", {"a"}), linked_object("other/entries.o", {"sloppy_entry_1_two"}, {"a"})),
	}
	linked_with(t, "a file two packages link", {"a"}, twice, nil, {"a.c"})
	linked_with(t, "and the second's entry", {"sloppy_entry_1_two"}, twice, nil, {"a.c", "other/entries.o"})
	testing.expect(t, !lab_ir_defined_twice(twice), "a file that two packages link doesn't define anything twice")
	// Two of std's have one preparation between them, as they're in one directory.
	shared := []Lab_IR_Prepared{twice[0], linked_file(other, "a.c", linked_object("", {"a"}), linked_object("entries.o", {"sloppy_entry_0_one"}))}
	linked_with(t, "a file two packages in one directory link", {"a", "sloppy_entry_0_one"}, shared, nil, {"a.c", "entries.o"})
	testing.expect(t, !lab_ir_defined_twice(shared), "one preparation that two packages share doesn't define anything twice")

	// A header is compiled on its own for what it defines, and a linked file that includes it defines the same.
	header := Lab_IR_Prepared{source = "a.h", pkg = pkg, objects = slice.clone([]Lab_IR_Object{linked_object("header", {"a"}, weak = {"both"})})}
	linked_with(t, "a header that defines", {"a"}, {header}, nil, {"header"})
	linked_with(t, "one that a linked file includes", {"a"}, {header, linked_file(pkg, "a.c", linked_object("", {"a"}, weak = {"both"}))}, nil, {"a.c"})
	linked_with(t, "a header nothing calls", {"b"}, {header}, nil, {})
}

@(test)
a_program_is_given_the_libraries_its_c_needs :: proc(t: ^testing.T) {
	_ = os.remove_all(DIR)
	_ = os.make_directory_all(DIR)
	defer os.remove_all(DIR)
	testing.expect(t, os.write_entire_file(DIR + "/runtime.o", lab_data_object({{name = "sl_runtime", bytes = make([]u8, 8), refs = slice.to_dynamic([]Lab_Datum_Ref{{0, "malloc", 0}}), fixed = true}})) == nil)
	linked_library(t, "libfar.a", {"far_real"}, {"farther", "on_far"})
	linked_library(t, "libfarther.a", {"farther"})
	linked_library(t, "liballoc.a", {"malloc", "alloc_stats"})
	linked_library(t, "libuses_near.a", {"uses_near"}, {"near"})
	testing.expect(t, os.write_entire_file(DIR + "/libscript.a", "INPUT(-lfar)") == nil)

	pkg, other := new(Package), new(Package)
	near, far := linked_file(pkg, "near.c", linked_object("", {"near"})), linked_file(pkg, "far.c", linked_object("", {"far"}, {"far_real"}))
	files := []Lab_IR_Prepared{near, far}
	gives :: proc(pkg: ^Package, names: ..string) -> []Lab_IR_Prebuilt {
		args := make([dynamic]Lab_IR_Arg)
		for name in names do append(&args, Lab_IR_Arg{text = name, link = name})
		return slice.clone([]Lab_IR_Prebuilt{{pkg, args[:]}})
	}
	linked_with(t, "a program that doesn't need it", {"near"}, files, gives(pkg, "-lfar"), {"near.c"})
	linked_with(t, "one that does", {"far"}, files, gives(pkg, "-lfar"), {"far.c"}, {"-lfar"})
	linked_with(t, "a library that isn't there", {"near"}, files, gives(pkg, "-lnowhere"), {"near.c"})
	linked_with(t, "and that's needed, which the linker says", {"far"}, files, gives(pkg, "-lnowhere"), {"far.c"}, {"-lnowhere"})

	// Two that one line names go together, as `pkg:openssl` does.
	both := []Lab_IR_Prebuilt{{pkg, {{text = "-L/opt/far", link = "pkg:far"}, {text = "-lfarther", link = "pkg:far"}, {text = "-lfar", link = "pkg:far"}}}}
	linked_with(t, "two by one name", {"near"}, files, both, {"near.c"}, {"-L/opt/far"})
	linked_with(t, "and both needed", {"far"}, files, both, {"far.c"}, {"-L/opt/far", "-lfarther", "-lfar"})
	// The second has nothing that the package's C calls, so nothing says what it's for.
	linked_with(t, "one with no reason", {"near"}, files, gives(pkg, "-lfar", "-lfarther"), {"near.c"}, {"-lfarther"})

	linked_with(t, "a library and no C", {}, nil, gives(pkg, "-lalloc"), {}, {"-lalloc"})
	stats := []Lab_IR_Prepared{linked_file(pkg, "stats.c", linked_object("", {"stats"}, {"alloc_stats"}))}
	linked_with(t, "one that has what the runtime calls too", {}, stats, gives(pkg, "-lalloc"), {}, {"-lalloc"})
	linked_with(t, "one that can't be read", {"near"}, files, gives(pkg, "-lscript"), {"near.c", "far.c"}, {"-lscript"})
	flagged := []Lab_IR_Prebuilt{{pkg, {{text = "-lfar", link = "pkg:far"}, {text = "--export-dynamic", link = "pkg:far", flag = true}}}}
	linked_with(t, "a flag for the linker", {}, files, flagged, {"near.c", "far.c"}, {"-lfar", "--export-dynamic"})

	// A file that defines what the library does too takes its place, and then it's what the library calls.
	linked_library(t, "liberror.a", {"error_real", "error_says"}, {"error_says"})
	replaces := []Lab_IR_Prepared{linked_file(pkg, "calls.c", linked_object("", {"calls"}, {"error_real"})), linked_file(pkg, "says.c", linked_object("", {"error_says"}))}
	linked_with(t, "a file in the place of a library's function", {"calls"}, replaces, gives(pkg, "-lerror"), {"calls.c", "says.c"}, {"-lerror"})
	linked_with(t, "and neither", {}, replaces, gives(pkg, "-lerror"), {}, {})

	// A library can call the program's own C, and another that's linked.
	back := []Lab_IR_Prepared{far, linked_file(other, "back.c", linked_object("", {"on_far"}))}
	linked_with(t, "C that a library calls", {"far"}, back, gives(pkg, "-lfar"), {"far.c", "back.c"}, {"-lfar"})
	two := slice.concatenate([][]Lab_IR_Prebuilt{gives(pkg, "-lfar"), gives(other, "-lfarther")})
	wanted := []Lab_IR_Prepared{far, linked_file(other, "farther.c", linked_object("", {"its"}, {"farther"}))}
	linked_with(t, "a library that another needs", {"far"}, wanted, two, {"far.c"}, {"-lfar", "-lfarther"})
	linked_with(t, "and neither", {}, wanted, two, {}, {})

	// A declaration straight from a library's header, with no C of the package's own.
	system := []Lab_IR_Prepared{{source = "far.h", pkg = pkg, system = true, outside = slice.to_dynamic([]string{"far_real"})}}
	linked_with(t, "a function the library has", {"far_real"}, system, gives(pkg, "-lfar"), {}, {"-lfar"})
	linked_with(t, "and that nothing calls", {}, system, gives(pkg, "-lfar"), {}, {})
}

@(test)
c_that_may_wait_gives_a_program_tasks :: proc(t: ^testing.T) {
	pkg := new(Package)
	waits := linked_file(pkg, "waits.c", linked_object("", {"waits"}), linked_object(LAB_IR_CONSTANTS_OBJECT, {"sloppy_const_0"}))
	waits.tasks = true
	calls, apart := linked_file(pkg, "calls.c", linked_object("", {"calls"}, {"waits"})), linked_file(pkg, "apart.c", linked_object("", {"apart"}))
	facts: Lab_IR_Facts
	lab_ir_find_tasks(&facts, {calls, waits, apart}, nil)
	testing.expect(t, facts.on_tasks["waits"] && facts.on_tasks["calls"] && len(facts.on_tasks) == 2 && !facts.tasks)
	// A library could call it.
	facts = {}
	lab_ir_find_tasks(&facts, {calls, waits, apart}, {{pkg, {{text = "-lfar", link = "far"}}}})
	testing.expect(t, facts.tasks)
	// It can't call what's made here for the program, such as what reads a table that the file has.
	facts = {}
	table := linked_file(pkg, "table.c", linked_object("", {"sl_shelf_table"}), linked_object(LAB_IR_CONSTANTS_OBJECT, {"sloppy_const_0"}, {"sl_shelf_table"}))
	table.tasks = true
	lab_ir_find_tasks(&facts, {table}, {{pkg, {{text = "-lfar", link = "far"}}}})
	testing.expect(t, facts.on_tasks["sloppy_const_0"] && !facts.tasks)
	facts = {}
	waits.objects[0].stays = "it runs something"
	lab_ir_find_tasks(&facts, {waits}, nil)
	testing.expect(t, facts.tasks)
}
