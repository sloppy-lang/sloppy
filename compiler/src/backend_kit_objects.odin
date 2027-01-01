#+build !wasi
package sloppy

import "../opt"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// What the objects made from a package's C say of themselves, and what the libraries that it links say: see backend_lab_ir_linked.odin.

// What's read from an object, on the way to its rows.
Kit_Object_Names :: struct {
	system:                       map[string]bool,
	defines, weak, needs, common: [dynamic]string,
	stays:                        string,
}

// An object's symbols and what it does by itself, as objects.txt has them. `system` is what every link has: see `kit_system_names`.
kit_object_facts :: proc(path: string, system: map[string]bool) -> (rows: []string, problem: string) {
	found := Kit_Object_Names{system = system}
	if strings.has_prefix(lab_target.triple, "wasm32") {
		object, err := os.read_entire_file(path, context.allocator)
		if err != nil || !kit_wasm_names(object, &found) do return nil, fmt.aprintf("can't read %s as a WebAssembly object", path)
	} else {
		mapped: opt.Mapped
		defer opt.unmap(&mapped)
		failed := opt.each_object(&mapped, path, &found, proc(found: ^Kit_Object_Names, elf: ^opt.Elf, _: bool) -> opt.Problem {
			found.stays = kept_by_itself(elf)
			for s in elf.symbols {
				bind := opt.elf_bind(s)
				if bind == .Local || s.name == 0 do continue
				// Two with no value are no error either, where the C compiler's told to allow them.
				kit_note_symbol(found, strings.clone_from_cstring(opt.elf_name(elf.names, s.name)), s.section != 0, bind != .Global || s.section == opt.ELF_COMMON)
			}
			return nil
		})
		if why, is := failed.?; is do return nil, strings.clone(why)
	}
	out := make([dynamic]string)
	if found.stays != "" do append(&out, fmt.aprintf("stays\t%s", found.stays))
	for kind in ([]struct {name: string, names: []string}{{"defines", found.defines[:]}, {"weak", found.weak[:]}, {"needs", found.needs[:]}, {"system", found.common[:]}}) {
		slice.sort(kind.names)
		for name in kind.names do append(&out, fmt.aprintf("%s\t%s", kind.name, name))
	}
	return out[:], ""
}

// A symbol that other objects can find, or that this one leaves to them. Two weak ones are no error.
kit_note_symbol :: proc(found: ^Kit_Object_Names, name: string, defined, weak: bool) {
	known := name in found.system
	tools := has_any_prefix(name, TOOLS_NAMES)
	switch {
	case !defined: append(known || tools ? &found.common : &found.needs, name)
	// Every sanitized object has these, and none is another's to call.
	case tools: return
	case weak: append(&found.weak, name)
	case: append(&found.defines, name)
	}
	if defined && known && found.stays == "" do found.stays = fmt.aprintf("it defines `%s`, which the C library has", name)
}

// What the C compiler leaves to the linker and to a sanitizer, or makes for one, which is none of the program's and in no library that's linked by name.
@(private = "file", rodata)
TOOLS_NAMES := []string{"__asan_", "___asan_", "__hwasan_", "__lsan_", "__sanitizer_", "__tsan_", "__ubsan_", "__start_", "__stop_", "_Unwind_", "_GLOBAL_OFFSET_TABLE_", "__dso_handle"}

@(private = "file")
has_any_prefix :: proc(name: string, prefixes: []string) -> bool {
	for prefix in prefixes do if strings.has_prefix(name, prefix) do return true
	return false
}

// Why an object is part of a program that calls nothing in it: it runs something before or after `main`, or it has what the linker keeps, or puts together
// with other objects' for the program to find, as a section named as C names things is.
@(private = "file")
kept_by_itself :: proc(elf: ^opt.Elf) -> string {
	for &s, i in elf.sections {
		name := string(opt.elf_name(elf.section_names, s.name))
		if s.size == 0 || is_a_sanitizers(strings.trim_prefix(name, ".text.")) do continue
		#partial switch s.kind {
		case .Before_Init, .Init, .Fini:
			if only_a_sanitizers(elf, i) do continue
			return fmt.aprintf("it has %s, which runs by itself", name)
		}
		if name == ".init" || name == ".fini" || strings.has_prefix(name, ".ctors") || strings.has_prefix(name, ".dtors") do return fmt.aprintf("it has %s, which runs by itself", name)
		if s.flags & opt.ELF_LOADED == 0 do continue
		named_as_c_does := is_c_identifier(name) && name != "asan_globals"
		if s.flags & opt.ELF_RETAINED != 0 || named_as_c_does || s.kind == .Note && name != ".note.gnu.property" do return fmt.aprintf("it has %s, which the linker keeps", name)
	}
	return ""
}

@(private = "file")
is_c_identifier :: proc(name: string) -> bool {
	if name == "" || name[0] >= '0' && name[0] <= '9' do return false
	for i in 0 ..< len(name) do if !is_c_identifier_byte(name[i]) do return false
	return true
}

// What a sanitizer has the C compiler put in every object, which tells it of the object's globals.
@(private = "file")
is_a_sanitizers :: proc(function: string) -> bool {
	return function == "asan.module_ctor" || function == "asan.module_dtor" || function == "tsan.module_ctor"
}

// Whether that's all an object's list of what runs by itself has.
@(private = "file")
only_a_sanitizers :: proc(elf: ^opt.Elf, section: int) -> bool {
	found := 0
	for &s in elf.sections {
		if s.kind != .Relocations_With_Add || int(s.info) != section do continue
		relocations, problem := opt.elf_records(opt.Elf_Relocation, elf.bytes, s.at, s.size / size_of(opt.Elf_Relocation))
		if problem != nil do return false
		for r in relocations {
			if int(r.symbol) >= len(elf.symbols) do return false
			symbol := elf.symbols[r.symbol]
			name := string(opt.elf_name(elf.names, symbol.name))
			// Clang says where a function is by its section, which each has of its own.
			if symbol.name == 0 && int(symbol.section) < len(elf.sections) do name = strings.trim_prefix(string(opt.elf_name(elf.section_names, elf.sections[symbol.section].name)), ".text.")
			if !is_a_sanitizers(name) do return false
			found += 1
		}
	}
	return found > 0
}

// What a library defines and what it leaves to others, until `visit` has seen enough. An archive's is all its objects'. Returns false for what isn't an
// object, a library or an archive, as a linker script isn't.
kit_each_name :: proc(path: string, data: $T, visit: proc(data: T, name: string, defined: bool) -> (enough: bool)) -> bool {
	Visitor :: struct {
		data:  T,
		visit: proc(data: T, name: string, defined: bool) -> bool,
		done:  bool,
	}
	v := Visitor{data = data, visit = visit}
	mapped: opt.Mapped
	defer opt.unmap(&mapped)
	failed := opt.each_object(&mapped, path, &v, proc(v: ^Visitor, elf: ^opt.Elf, _: bool) -> opt.Problem {
		for s in elf.symbols {
			if opt.elf_bind(s) == .Local || s.name == 0 do continue
			v.done = v.visit(v.data, string(opt.elf_name(elf.names, s.name)), s.section != 0)
			if v.done do return "that's enough"
		}
		return nil
	})
	return v.done || failed == nil
}

// Where the linker finds `-lssl`, as `libssl.so` or `libssl.a` in the first directory that has one, and only as an archive where the program's static. A path
// is what it is. Nothing where there's none.
kit_find_library :: proc(arg: string, dirs: []string) -> string {
	if !strings.has_prefix(arg, "-l") do return path_exists(arg) ? arg : ""
	name := arg[2:]
	for dir in dirs {
		if strings.has_prefix(name, ":") {
			if path := fmt.tprintf("%s/%s", dir, name[1:]); path_exists(path) do return path
			continue
		}
		for ending in (lab_static ? []string{"a"} : []string{"so", "a"}) {
			if path := fmt.tprintf("%s/lib%s.%s", dir, name, ending); path_exists(path) do return path
		}
	}
	return ""
}

// What the linker's given of a program's C, and of what its packages link that's built already.
Lab_IR_Linked :: struct {
	objects, prebuilt: []string,
	waits:             string, // one of the objects that only a program with tasks can have
	unmet:             Lab_IR_Unmet, // what it would have of C that couldn't be compiled here, where there's something
}

@(private = "file")
Library :: struct {
	arg, link:   string, // as the linker takes it, and the `link` line that names it, which is several libraries' as `pkg:openssl` is
	pkg:         int, // whose it is, in `packages`
	given, read: bool,
	wanted:      bool, // whether it has something that its package's C or declarations have from a library
	missing:     bool,
}

@(private = "file")
Linking :: struct {
	choice:    Lab_IR_Choice,
	prepared:  []Lab_IR_Prepared,
	packages:  []Lab_IR_Prebuilt,
	wants:     []Wants, // of each package
	libraries: [dynamic]Library, // and the runtime's object, which is as good as one that's given
	dirs:      []string, // where the linker looks for one
	ours:      map[string]bool, // what any of the program's C defines
}

// What a package's C and its declarations have from a library, whether anything that does is in the program, and whether the package links an object that's
// built already, which is in the program whatever it has from one. And whether part of its C couldn't be compiled here, so what that has from one isn't known.
@(private = "file")
Wants :: struct {
	names:                 map[string]bool,
	in_use, object, lacks: bool,
}

// Chooses it from what the program's own code calls. A package's libraries are left out with the C that needs them, so a program that only hashes needs no
// OpenSSL to be there. `runtime` is the object that every program has.
lab_ir_linked :: proc(called: map[string]bool, prepared: []Lab_IR_Prepared, packages: []Lab_IR_Prebuilt, dirs: []string, runtime: string) -> Lab_IR_Linked {
	l := Linking{choice = lab_ir_choice(prepared), prepared = prepared, packages = packages, wants = make([]Wants, len(packages)), dirs = dirs}
	for name in called do l.choice.names[name] = true
	for o in l.choice.objects do for names in ([2][]string{o.defines, o.weak}) do for name in names do l.ours[name] = true
	flagged := false
	for b, i in packages do for arg in b.args {
		if arg.flag do flagged = true
		else if !strings.has_prefix(arg.text, "-L") {
			object := strings.has_suffix(arg.text, ".o")
			append(&l.libraries, Library{arg = arg.text, link = arg.link, pkg = i, given = object})
			l.wants[i].object ||= object
		}
	}
	for p in prepared do if p.lacks != {} do for b, i in packages do l.wants[i].lacks ||= b.pkg == p.pkg
	if len(l.libraries) > 0 do append(&l.libraries, Library{arg = runtime, pkg = -1, given = true})
	// A flag can mean more than what's linked, as `--export-dynamic` lets a library find a function of the program's by its name.
	if flagged do give_all(&l)
	for {
		lab_ir_choose_named(&l.choice)
		if len(l.libraries) == 0 || !choose_libraries(&l) do break
	}

	// A library that can't be read may have anything, and then the linker says what's missing.
	unmet := slice.to_dynamic(lab_ir_unmet(&l.choice, prepared))
	for library in l.libraries do if library.given && len(unmet) > 0 {
		path := kit_find_library(library.arg, dirs)
		if path == "" do continue
		readable := kit_each_name(path, &unmet, proc(unmet: ^[dynamic]Lab_IR_Unmet, name: string, defined: bool) -> bool {
			for u, i in unmet do if defined && u.name == name {
				ordered_remove(unmet, i)
				break
			}
			return len(unmet) == 0
		})
		if !readable do clear(&unmet)
	}
	if len(unmet) > 0 do return {unmet = unmet[0]}

	objects, prebuilt := make([dynamic]string), make([dynamic]string)
	waits := ""
	for linked in ([2]bool{true, false}) do for o in l.choice.objects do if o.in_program && o.from.linked == linked {
		append(&objects, o.path)
		if lab_ir_may_wait(o) do waits = o.from.source
	}
	for b, i in packages do for arg in b.args {
		given := true
		for library in l.libraries do if library.pkg == i && library.arg == arg.text do given = library.given
		if arg.flag do append(&prebuilt, arg.text)
		else if given do add_once(&prebuilt, arg.text)
	}
	return {objects[:], prebuilt[:], waits, {}}
}

@(private = "file")
give_all :: proc(l: ^Linking) {
	for &o in l.choice.objects do if o.from.linked && !o.in_program do lab_ir_choose(&l.choice, &o)
	for &library in l.libraries do library.given = true
}

// Gives the libraries that are needed for what's in the program so far, and returns whether that can need more.
//
// The program can do without a library where its package says what it's for, as the library has something that the package's C or declarations have from
// one, nothing that does is in the program, and the library has nothing that the program names for another reason, as `malloc`. One that isn't there
// can't be linked anyway, and where part of the package's C couldn't be compiled, it's likely to be that part's.
@(private = "file")
choose_libraries :: proc(l: ^Linking) -> (more: bool) {
	want :: proc(l: ^Linking, pkg: ^Package, name: string, in_use: bool) {
		if name in l.ours || strings.has_prefix(name, "sl_") do return
		for b, i in l.packages do if b.pkg == pkg {
			l.wants[i].names[name] = true
			l.wants[i].in_use ||= in_use
		}
	}
	for &p in l.prepared {
		for name in p.outside do want(l, p.pkg, name, name in l.choice.names)
		for &o in p.objects {
			in_program := lab_ir_in_program(&l.choice, &p, &o)
			for name in o.needs do want(l, p.pkg, name, in_program)
		}
	}
	// A library is looked into only where something may be left out. None of them names what starts with `sl_`.
	look := false
	for &library in l.libraries do if !library.given {
		wants := &l.wants[library.pkg]
		library.given = (wants.in_use || wants.object || len(wants.names) == 0) && !(wants.lacks && kit_find_library(library.arg, l.dirs) == "")
		look ||= !library.given
	}
	for o in l.choice.objects do if !o.in_program && o.from.linked do for names in ([2][]string{o.defines, o.weak}) do for name in names do look ||= !strings.has_prefix(name, "sl_")
	if !look do return false
	for &library in l.libraries do if library.given && !library.read {
		library.read = true
		path := kit_find_library(library.arg, l.dirs)
		if path == "" do continue // which the linker says
		if !kit_each_name(path, l, proc(l: ^Linking, name: string, defined: bool) -> bool {
			if defined {
				if name in l.ours && name not_in l.choice.replaced do l.choice.replaced[strings.clone(name)] = true
			} else if name not_in l.choice.names do l.choice.names[strings.clone(name)] = true
			return false
		}) {
			give_all(l)
			return false
		}
	}
	// What a library names can be in a file, and so can what it defines, which the program then has from the file.
	for &o in l.choice.objects do if !o.in_program && o.from.linked do more ||= !lab_ir_can_do_without(&l.choice, o)
	if more do return
	for &library in l.libraries do if !library.given {
		look_into(l, &library)
		more ||= library.given
	}
	for &library in l.libraries do if !library.given && !library.missing {
		wanted := false
		for other in l.libraries do if other.pkg == library.pkg && other.link == library.link do wanted ||= other.wanted
		if wanted do continue
		library.given, more = true, true
	}
	return
}

@(private = "file")
look_into :: proc(l: ^Linking, library: ^Library) {
	path := kit_find_library(library.arg, l.dirs)
	library.missing = path == ""
	if library.missing do return
	Names :: struct {
		choice:  ^Lab_IR_Choice,
		wanted:  ^map[string]bool,
		library: ^Library,
	}
	names := Names{&l.choice, &l.wants[library.pkg].names, library}
	readable := kit_each_name(path, &names, proc(n: ^Names, name: string, defined: bool) -> bool {
		if !defined do return false
		n.library.wanted ||= name in n.wanted
		n.library.given = name in n.choice.names && name not_in n.choice.defined
		return n.library.given
	})
	library.given ||= !readable
}
