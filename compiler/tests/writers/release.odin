// Call the installed writer as a release build does. test.sh prepares
// the stripped library and the runtime without bitcode beside this.
package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import opt "../../opt"
import "../../opt/lab"

check :: proc(problem: opt.Problem) {
	if why, wrong := problem.?; wrong do panic(why)
}

read :: proc(path: string) -> string {
	bytes, err := os.read_entire_file(path, context.allocator)
	assert(err == nil && strings.has_prefix(string(bytes), "\x7fELF"))
	return string(bytes)
}

member :: proc(name, bytes: string) -> string {
	return fmt.aprintf("%-16s%-32s%-10d`\n%s%s", name, "", len(bytes), bytes, len(bytes)%2 == 0 ? "" : "\n")
}

// The only reference to from_table is in these data. Check the reader's
// view of the addresses, an embedded zero and two possible definitions.
data_object :: proc() -> string {
	name :: "con_1_from_table"
	code := []opt.Lab_Inst{{op = .Symbol, text = {name, nil}}}
	all := lab.constants_of(&opt.Lab_Module{functions = {{code = code}}})
	bytes := lab.constants_object(&all, nil, false)
	at := strings.index(string(bytes), "sloppy")
	assert(at >= 0)
	bytes[at+2] = 0
	assert(os.write_entire_file("data.o", bytes) == nil)
	linked, problem := opt.read_linked({"data.o"}, 1)
	check(problem)
	defer opt.linked_clear(linked)
	assert(opt.linked_needs(linked, "from_table") && !opt.linked_needs(linked, "unused"))
	is, found := lab.constant(name)
	d := linked.data[name]
	assert(found && is.known && len(d.bytes) == int(is.size) && len(d.addresses) == len(is.addresses))
	for a, i in is.addresses[:] do assert(d.addresses[i] == opt.Datum_Address{u64(a.at), a.to, a.add})
	assert("mut_0" not_in linked.data)
	assert(linked.data["lab_str_0"].literal && linked.data["lab_str_0"].text == "")
	assert(linked.data["lab_str_2"].literal && linked.data["lab_str_2"].text == "sl\x00ppy")
	twice, duplicate := opt.read_linked({"data.o", "data.o"}, 2)
	check(duplicate)
	defer opt.linked_clear(twice)
	assert(name not_in twice.data && "lab_str_2" not_in twice.data)
	return string(bytes)
}

write :: proc(writer: lab.Writer, module: ^opt.Lab_Module, paths: []string, others: []cstring) -> opt.Problem {
	return lab.write_module(writer, "lab_emit_release_parts_with", module, paths, {others = raw_data(others), other_count = uintptr(len(others))})
}

// An allocation may use the kit's free lists even without runtime bitcode.
// Other link inputs alone don't promise those names.
allocation :: proc(writer: lab.Writer, arena: ^opt.Arena) {
	functions, problem := opt.parse_lab(`
		main(obj) obj
		0 arg 0: obj
		1 const 32: i64
		2 call sl_alloc(%1, %0) obj: obj
		3 return %2
	`, arena)
	check(problem)
	module := opt.Lab_Module{version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = functions}
	runtime :: "plain/runtime/runtime-release.o"
	others := []cstring{"data.o", runtime, runtime}
	for count in 1 ..= 3 { // no marker, one, ambiguous
		check(write(writer, &module, {"allocation.o"}, others[:count]))
		assert(strings.contains(read("allocation.o"), "sl_free_lists.sloppy") == (count == 2))
	}
}

main :: proc() {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	bytes := data_object()
	// An ASan run also checks that the shared effects table goes away on unload.
	for _ in 0 ..< 4 {
		w, problem := lab.open_writer(os.args[1], "")
		check(problem)
		allocation(w, &arena)
		assert(posix.dlclose(w.handle) == 0)
	}
	writer, problem := lab.open_writer(os.args[1], "")
	check(problem)
	defer posix.dlclose(writer.handle)
	empty: lab.Constants
	archive := strings.concatenate({"!<arch>\n", member("/", "index"), member("a.o/", string(lab.constants_object(&empty, {"from_archive"}, false))),
		member("#1/5", strings.concatenate({"xyz.o", string(lab.constants_object(&empty, {"bsd"}, false))}))}) // unaligned
	assert(os.write_entire_file("other.a", archive) == nil)
	part := lab.constants_object(&empty, {"from_thin"}, false)
	header := member("/10", string(part))[:60]
	assert(os.write_entire_file("thin.o", part) == nil)
	assert(os.write_entire_file("plain/thin.a", strings.concatenate({"!<thin>\n", member("//", "unused.o/\n../thin.o/\n"), header})) == nil)
	others := []cstring{"data.o", "other.a", "other.so", "plain/thin.a", "weak.o"}
	paths := []string{"a.o", "b.o", "c.o", "d.o", "e.o"}
	code := []opt.Lab_Inst{{op = .Const, kind = .I64}, {op = .Return}}
	// The executable's definitions of both hooks must override the fallbacks.
	names := []cstring{"main", "from_table", "from_archive", "bsd", "from_shared", "from_thin", "shared_hook", "weak_hook", "unused"}
	functions := make([]opt.Lab_Fn, len(names))
	for &f, i in functions do f = {sig = {name = names[i], result = .I64}, code = code}
	module := opt.Lab_Module{version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = functions}
	check(lab.write_module(writer, "lab_emit_release", &module, {"single.o"}))
	assert(strings.contains(read("single.o"), "unused"))
	check(lab.write_module(writer, "lab_emit_release_parts", &module, paths))
	first := make([]string, len(paths))
	for path, i in paths do first[i] = read(path)
	assert(strings.contains(strings.concatenate(first), "unused"))
	for target, n in ([]string{"x86_64-linux-gnu", "", "x86_64-linux-musl"}) {
		w, opened := lab.open_writer(os.args[1], target)
		check(opened)
		defer posix.dlclose(w.handle)
		assert(os.set_env("LAB_X64_THREADS", n == 0 ? "1" : "4") == nil)
		for path in paths do _ = os.remove(path)
		check(write(w, &module, paths, others))
		for path, i in paths {
			part := read(path)
			if n == 0 do first[i] = part
			else do assert(first[i] == part)
		}
		slice.reverse(functions)
	}
	joined := strings.concatenate(first)
	for name in names do assert(strings.contains(joined, string(name)) == (name != "unused"))
	// An unreadable input must fail the build before any root could be lost.
	for bad in ([]string{bytes[:12], bytes[:len(bytes)-1], archive[:len(archive)-1], strings.concatenate({"!<thin>\n", header}),
		strings.concatenate({"!<thin>\n", member("//", "unused.o/\nmissing.o/\n"), header}), string(lab.constants_object(&empty, nil, true)),
		strings.concatenate({"!<arch>\n", strings.repeat("9", 58), "`\n"})}) {
		assert(os.write_entire_file("bad.o", bad) == nil)
		why, failed := write(writer, &module, paths, {"bad.o"}).?
		assert(failed && strings.contains(why, "bad.o"))
	}
}
