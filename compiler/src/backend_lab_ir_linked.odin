package sloppy

import "core:os"
import "core:strings"

// Which objects of a program's C it's linked with.
//
// `link "x.c"` names a file whose C the program can call, and a program that calls nothing in it does without it, and without the libraries it needs. So a
// package can have its TLS in a file of its own, and a program that only uses the rest doesn't link OpenSSL. It's decided here, by object and not by the
// linker, from what preparing the C found each defines and needs.

// What C calls to wait. In a program with tasks the linker makes each call of one in C a call of the scheduler's own, `__wrap_sl_wait_ns` and the like in
// rt/tasks/waiting.odin. So only the task waits, and the program has no more of that than its C calls. `the_scheduler_waits_for_c` holds the list to the
// runtime.
C_WAITS_BY :: [?]string{"sl_wait_turn", "sl_wait_ns", "sl_wait_fd", "sl_wait_call", "sl_stdin_byte"}

// An object made from a package's C, and what decides whether a program has it: objects.txt, which `kit_object_facts` reads from it.
Lab_IR_Object :: struct {
	name, path: string,
	defines:    []string, // the names other objects can find in it
	weak:       []string, // the ones that another object's definition takes the place of, which are its own to call as well
	needs:      []string, // the names it leaves to others, without the ones below
	system:     []string, // and those that every link has: the C library's, the C compiler's and a sanitizer's
	stays:      string, // why a program that links its file has it whatever it calls, or nothing
}

// What's been chosen so far.
Lab_IR_Choice :: struct {
	objects:  [dynamic]Lab_IR_Chosen, // all there are, in the order they're linked
	names:    map[string]bool, // what the program's own code and the objects in it name
	defined:  map[string]bool, // by the objects in it
	replaced: map[string]bool, // what a library that's in it defines, and one of the objects does too
}

Lab_IR_Chosen :: struct {
	using object: ^Lab_IR_Object,
	from:         ^Lab_IR_Prepared,
	in_program:   bool,
}

// Whether the program can do without a file that `link` names: nothing in the program names anything it defines, weakly or not, nothing in it runs or is kept
// by itself, and it defines no name that the C library or another that's in the program has, whose place it would take. Where what's known doesn't show all
// of that, it's in the program.
lab_ir_can_do_without :: proc(choice: ^Lab_IR_Choice, o: ^Lab_IR_Object) -> bool {
	if o.stays != "" do return false
	for names in ([2][]string{o.defines, o.weak}) do for name in names do if name in choice.names || name in choice.replaced do return false
	return true
}

// Whether the program needs what a header defines that was compiled on its own. A file that includes it has its own, so that's only where nothing else has it.
@(private = "file")
has_what_nothing_else_does :: proc(choice: ^Lab_IR_Choice, o: ^Lab_IR_Object) -> bool {
	for names in ([2][]string{o.defines, o.weak}) do for name in names do if name in choice.names && name not_in choice.defined do return true
	return false
}

// What there is to choose from. A file that several packages link is in the program once, as the first of them has it.
lab_ir_choice :: proc(prepared: []Lab_IR_Prepared) -> (choice: Lab_IR_Choice) {
	for &p, i in prepared do for &o in p.objects {
		before := false
		for &other in prepared[:i] do for &theirs in other.objects do before ||= is_same_object(&p, &o, &other, &theirs)
		if !before do append(&choice.objects, Lab_IR_Chosen{object = &o, from = &p})
	}
	return
}

// Whether two packages have one object between them: what a file that both link is compiled to, and where one preparation of the file is for both, as std's
// packages are in one directory, what was made beside it too.
@(private = "file")
is_same_object :: proc(p: ^Lab_IR_Prepared, o: ^Lab_IR_Object, other: ^Lab_IR_Prepared, theirs: ^Lab_IR_Object) -> bool {
	if o.path == theirs.path do return true
	return p.linked && other.linked && o.name == LAB_IR_FILE_OBJECT && theirs.name == LAB_IR_FILE_OBJECT && p.source == other.source
}

lab_ir_choose :: proc(choice: ^Lab_IR_Choice, o: ^Lab_IR_Chosen) {
	o.in_program = true
	for names in ([2][]string{o.defines, o.weak}) do for name in names do choice.defined[name] = true
	// A weak definition is what it calls itself only where no other object has one that isn't.
	for names in ([3][]string{o.needs, o.system, o.weak}) do for name in names do choice.names[name] = true
}

// Adds what's needed for the names so far, until that needs nothing more.
lab_ir_choose_named :: proc(choice: ^Lab_IR_Choice) {
	adding: for {
		for &o in choice.objects do if !o.in_program && o.from.linked && !lab_ir_can_do_without(choice, o) {
			lab_ir_choose(choice, &o)
			continue adding
		}
		for &o in choice.objects do if !o.in_program && !o.from.linked && has_what_nothing_else_does(choice, o) {
			lab_ir_choose(choice, &o)
			continue adding
		}
		return
	}
}

// Whether an object is in the program, as it is or as the first package that links its file has it.
lab_ir_in_program :: proc(choice: ^Lab_IR_Choice, p: ^Lab_IR_Prepared, o: ^Lab_IR_Object) -> bool {
	for other in choice.objects do if is_same_object(p, o, other.from, other.object) do return other.in_program
	return false
}

// A name that the program needs and nothing in it defines, and the file that would, which couldn't be compiled here: see Lab_IR_Lacks.
Lab_IR_Unmet :: struct {
	name: string,
	from: ^Lab_IR_Prepared,
}

// Finds them, in what the program's own code calls of an `extern` block and what the C in the program calls. Which file has one can only be told from its text. Where
// none says the name, as a macro can make it, it's taken to be the first that couldn't be compiled of the package that declares it.
lab_ir_unmet :: proc(choice: ^Lab_IR_Choice, prepared: []Lab_IR_Prepared) -> []Lab_IR_Unmet {
	Uncompiled :: struct {
		p:    ^Lab_IR_Prepared,
		text: string,
	}
	files := make([dynamic]Uncompiled, context.temp_allocator)
	for &p in prepared do if p.lacks != {} {
		text, std := std_file(strings.trim_prefix(p.source, STD_DIR + "/"))
		if !std || p.package_dir != STD_DIR {
			bytes, _ := os.read_entire_file(p.source, context.temp_allocator)
			text = string(bytes)
		}
		append(&files, Uncompiled{&p, text})
	}
	if len(files) == 0 do return nil
	found := make([dynamic]Lab_IR_Unmet)
	look :: proc(found: ^[dynamic]Lab_IR_Unmet, files: []Uncompiled, choice: ^Lab_IR_Choice, name: string, pkg: ^Package) {
		if name not_in choice.names || name in choice.defined do return
		for other in found do if other.name == name do return
		from: ^Lab_IR_Prepared
		for file in files do if from == nil && says_word(file.text, name) do from = file.p
		for file in files do if from == nil && file.p.pkg == pkg do from = file.p
		if from != nil do append(found, Lab_IR_Unmet{name, from})
	}
	for &p in prepared do for name in p.outside do look(&found, files[:], choice, name, p.pkg)
	// The runtime has those that start with `sl_`, and a file that couldn't be compiled only calls them.
	for o in choice.objects do if o.in_program do for name in o.needs do if !strings.has_prefix(name, "sl_") do look(&found, files[:], choice, name, nil)
	return found[:]
}

// Whether C has a word in it, and not only as a part of a longer one.
@(private = "file")
says_word :: proc(text, word: string) -> bool {
	for from := 0; from < len(text); {
		at := strings.index(text[from:], word)
		if at < 0 do return false
		at += from
		from = at + len(word)
		if (at == 0 || !is_c_identifier_byte(text[at - 1])) && (from == len(text) || !is_c_identifier_byte(text[from])) do return true
	}
	return false
}

// Two files that `link` names can't define the same name, whether or not the program calls them. Says which do at the second's line, and where it's a header
// that defines something, which is compiled for its `extern` block as well as in a file that includes it. Returns whether there was one.
lab_ir_defined_twice :: proc(prepared: []Lab_IR_Prepared) -> bool {
	choice := lab_ir_choice(prepared)
	Definition :: struct {
		p:      ^Lab_IR_Prepared,
		object: string,
	}
	first := make(map[string]Definition, context.temp_allocator)
	in_headers := make([dynamic]string, context.temp_allocator)
	beside: ^Lab_IR_Prepared // a file that defines one of those too
	any := false
	for &p in prepared do if p.linked {
		both := make([dynamic]string, context.temp_allocator) // with one other file, as the rest are said of that
		with: ^Lab_IR_Prepared
		for o in choice.objects do if o.from == &p do for name in o.defines {
			was, known := first[name]
			if !known do first[name] = {&p, o.name}
			else if was.object != LAB_IR_FILE_OBJECT || o.name != LAB_IR_FILE_OBJECT {
				beside = was.object == LAB_IR_FILE_OBJECT ? was.p : &p
				append(&in_headers, name)
			} else if with == nil || with == was.p {
				with = was.p
				append(&both, name)
			}
		}
		if with == nil do continue
		any = true
		them := len(both) == 1 ? "it" : "them"
		lab_ir_mistake(p.pkg, p.link.pos, p.link.end, tprintf("`%s` and `%s` both define %s", shown_path(p.source), shown_path(with.source), names_listed(both[:])),
		               tprintf("Rename %s in one of the files, or make %s `static` if only that file uses %s.", them, them, them))
	}
	if beside == nil do return any
	found := headers_that_define(in_headers[:])
	for h in found do report(h.pkg.file, h.at, h.at.offset + 1, h.message, HEADER_DEFINES_HELP)
	if len(found) == 0 {
		lab_ir_mistake(beside.pkg, beside.link.pos, beside.link.end, tprintf("%s %s defined here, and in a header that an `extern` block names", names_listed(in_headers[:]), len(in_headers) == 1 ? "is" : "are"), HEADER_DEFINES_HELP)
	}
	return true
}

// Whether a program that an object is in has to have tasks: it includes the scheduler's header, so it may wait. Reading a constant doesn't.
lab_ir_may_wait :: proc(o: Lab_IR_Chosen) -> bool {
	return o.from.tasks && o.name != LAB_IR_CONSTANTS_OBJECT
}

// Finds which names bring C that may wait into a program that calls them, by what that C names in turn. What a library calls back, and what's in the program
// whatever it calls, is in `tasks`.
lab_ir_find_tasks :: proc(facts: ^Lab_IR_Facts, prepared: []Lab_IR_Prepared, prebuilt: []Lab_IR_Prebuilt) {
	choice := lab_ir_choice(prepared)
	for more := true; more; {
		more = false
		for &o in choice.objects {
			waits := lab_ir_may_wait(o)
			for names in ([3][]string{o.needs, o.system, o.weak}) do for name in names do waits ||= name in facts.on_tasks
			if !waits do continue
			facts.tasks ||= o.from.linked && o.stays != ""
			for names in ([2][]string{o.defines, o.weak}) do for name in names do if name not_in facts.on_tasks {
				facts.on_tasks[name], more = true, true
				facts.tasks ||= len(prebuilt) > 0 && o.name == LAB_IR_FILE_OBJECT && !strings.has_prefix(name, "sl_")
			}
		}
	}
}

// The names the program's own code calls or takes the address of, in its bodies and in what was made for them.
lab_ir_called :: proc(p: ^Lab_IR_Program, entries: []Lab_Function) -> map[string]bool {
	called := make(map[string]bool)
	for _, d in p.direct do if d.kind == .Symbol || d.kind == .Renamed do called[string(d.symbol)] = true
	for fn in entries {
		for call in fn.calls do called[call.symbol] = true
		for op in fn.code do if op.op == .Symbol do called[fn.records[op.a]] = true
	}
	return called
}

// What an `objects.txt` says, or nothing where it isn't one.
lab_ir_read_objects :: proc(dir, text: string) -> (objects: []Lab_IR_Object, ok: bool) {
	lines := strings.split_lines(strings.trim_right(text, "\n"), context.temp_allocator)
	if lines[0] != LAB_IR_OBJECTS_FORMAT do return
	found := make([dynamic]Lab_IR_Object)
	names: [4][dynamic]string
	done :: proc(found: []Lab_IR_Object, names: ^[4][dynamic]string) {
		if len(found) == 0 do return
		o := &found[len(found) - 1]
		o.defines, o.weak, o.needs, o.system = names[0][:], names[1][:], names[2][:], names[3][:]
		names^ = {}
	}
	for line in lines[1:] {
		kind, tab, value := strings.partition(line, "\t")
		if tab == "" || value == "" || len(found) == 0 && kind != "object" do return
		switch kind {
		case "object":
			done(found[:], &names)
			append(&found, Lab_IR_Object{name = strings.clone(value), path = aprintf("%s/%s", dir, value)})
		case "defines": append(&names[0], strings.clone(value))
		case "weak": append(&names[1], strings.clone(value))
		case "needs": append(&names[2], strings.clone(value))
		case "system": append(&names[3], strings.clone(value))
		case "stays": found[len(found) - 1].stays = strings.clone(value)
		case: return
		}
	}
	done(found[:], &names)
	return found[:], true
}
