#+build !wasi
package opt

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// The other objects and archives that a program is linked with: which functions they refer to, which have to stay where the program has them, and the data in
// them that never changes, such as an enum's units and the texts of its literals.
//
// They stay mapped for as long as this is there, as the names, the bytes and the texts are where they are in the files. What's read from a file is checked to
// be in it first. One that isn't as it should be is a Problem and not a guess, as a function that's taken out by mistake is missed only when it's linked.
Linked :: struct {
	arena:  Arena,
	files:  []Linked_File,
	needed: map[string]struct{}, // names that can resolve to functions of the program
	data:   map[string]Datum,
}

// Reads them, on this many threads. A writer can require the ELF machine
// it's writing for. `linked_clear` gives the mappings and names back.
read_linked :: proc(paths: []string, threads: int, machine: u16 = 0) -> (linked: ^Linked, problem: Problem) {
	linked = new(Linked, heap())
	linked.files = arena_make(&linked.arena, Linked_File, len(paths))
	for path, i in paths do linked.files[i] = {path = path, machine = machine}
	problem = each(len(paths), threads, linked, proc(linked: ^Linked, i, thread: int) -> Problem {
		file := &linked.files[i]
		return each_object(&file.mapped, file.path, file, read_object)
	})
	if problem != nil {
		linked_clear(linked)
		return nil, problem
	}
	needed, data := 0, 0
	for &file in linked.files do needed, data = needed + len(file.needed.items), data + len(file.data.items)
	linked.needed = make(map[string]struct{}, needed, arena_allocator(&linked.arena))
	linked.data = make(map[string]Datum, data, arena_allocator(&linked.arena))
	for &file in linked.files {
		for name in file.needed.items do linked.needed[name] = {}
		for d in file.data.items do linked.data[d.name] = d.is
	}
	// Of two definitions, even where one is weak, mutable or in an
	// archive, don't predict which the linker will choose.
	seen := make(map[string]struct{}, data)
	defer delete(seen)
	for &file in linked.files {
		for name in file.defined.items {
			if name not_in linked.data do continue
			if name in seen do delete_key(&linked.data, name)
			else do seen[name] = {}
		}
	}
	return linked, nil
}

linked_clear :: proc(linked: ^Linked) {
	for &file in linked.files {
		unmap(&file.mapped)
		arena_clear(&file.arena)
	}
	arena_clear(&linked.arena)
	free(linked, heap())
}

// Whether something outside the module refers to a function: the startup files do to `main`.
linked_needs :: proc(linked: rawptr, name: cstring) -> bool {
	return name == "main" || string(name) in (^Linked)(linked).needed
}

linked_data :: proc(linked: ^Linked) -> Data_At {
	return {proc(linked: rawptr, symbol: cstring) -> (is: Datum, known: bool) {return (^Linked)(linked).data[string(symbol)]}, linked}
}

Linked_File :: struct {
	path:    string,
	machine: u16,
	arena:   Arena,
	mapped:  Mapped,
	needed:  List(string),
	defined: List(string),
	data:    List(Linked_Datum),
}

@(private = "file")
Linked_Datum :: struct {
	name: string,
	is:   Datum,
}

// What `each_object` read, where it is in the files, so they stay mapped until `unmap`: one file, and the members of an archive that only names them.
Mapped :: struct {
	arena: Arena,
	files: List([]u8),
}

unmap :: proc(mapped: ^Mapped) {
	for bytes in mapped.files.items do virtual.unmap_file(bytes)
	arena_clear(&mapped.arena)
}

// Calls `visit` with an object or a shared library, or with each member of an archive, which `member` says it is.
each_object :: proc(mapped: ^Mapped, path: string, data: $T, visit: proc(data: T, elf: ^Elf, member: bool) -> Problem) -> Problem {
	Visitor :: struct {data: T, visit: proc(data: T, elf: ^Elf, member: bool) -> Problem}
	visitor := Visitor{data, visit}
	return visit_file({mapped, path, &visitor, proc(visitor: rawptr, elf: ^Elf, member: bool) -> Problem {
		v := (^Visitor)(visitor)
		return v.visit(v.data, elf, member)
	}}, path, false)
}

@(private = "file")
Visit :: struct {
	mapped: ^Mapped,
	path:   string, // the file that was asked for
	data:   rawptr,
	visit:  proc(data: rawptr, elf: ^Elf, member: bool) -> Problem,
}

@(private = "file")
visit_file :: proc(v: Visit, path: string, member: bool) -> Problem {
	bytes, failed := virtual.map_file(path, {.Read})
	if failed != nil do return fmt.aprintf("can't read %s", path)
	push(&v.mapped.arena, &v.mapped.files, bytes)
	problem: Problem
	if !member && (strings.has_prefix(string(bytes), "!<arch>\n") || strings.has_prefix(string(bytes), "!<thin>\n")) {
		problem = visit_archive(v, string(bytes))
	} else {
		problem = visit_object(v, bytes, member)
	}
	if why, wrong := problem.?; wrong && !member do return fmt.aprintf("%s: %s", path, why)
	return problem
}

@(private = "file")
visit_object :: proc(v: Visit, bytes: []u8, member: bool) -> Problem {
	elf := read_elf(bytes) or_return
	return v.visit(v.data, &elf, member)
}

// What a file that's cut short or that isn't one gives.
@(private = "file")
TOO_SHORT :: "it ends before what it says is in it"

// So many bytes from there on.
@(private = "file")
part_of :: proc(bytes: []u8, at, size: u64) -> (part: []u8, problem: Problem) {
	if at > u64(len(bytes)) || size > u64(len(bytes)) - at do return nil, TOO_SHORT
	return bytes[at:][:size], nil
}

// An archive, as GNU's and LLVM's `ar` write one, and with the long names of BSD's.
@(private = "file")
visit_archive :: proc(v: Visit, archive: string) -> Problem {
	HEADER :: 60
	number :: proc(field: string) -> (n: u64, problem: Problem) {
		// At most 16 bytes, so even all nines fit.
		BAD :: "it has a number that can't be read"
		digits := strings.trim_right(field, " ")
		if digits == "" do return 0, BAD
		for c in digits {
			if c < '0' || c > '9' do return 0, BAD
			n = 10*n + u64(c - '0')
		}
		return
	}
	thin := strings.has_prefix(archive, "!<thin>")
	names: string
	for at := u64(8); at < u64(len(archive)); {
		header := string(part_of(transmute([]u8)archive, at, HEADER) or_return)
		if header[58:] != "`\n" do return "it has a member that doesn't start as one"
		name, size := strings.trim_right_space(header[:16]), number(header[48:58]) or_return
		at += HEADER
		index := name == "/" || name == "/SYM64/"
		if thin && !index && name != "//" {
			// It has only the member's path, from where the archive is.
			if !strings.has_prefix(name, "/") do return "invalid thin archive header"
			from := number(name[1:]) or_return
			if from >= u64(len(names)) || from != 0 && (from < 2 || names[from-2:from] != "/\n") do return "invalid thin archive offset"
			path, end, _ := strings.partition(names[from:], "/\n")
			if end == "" || path == "" || strings.contains(path, "\x00") do return "invalid thin archive name"
			if dir := filepath.dir(v.path); dir != "" && !filepath.is_abs(path) do path = fmt.aprintf("%s/%s", dir, path)
			if why, wrong := visit_file(v, path, true).?; wrong do return fmt.aprintf("%s: %s", path, why)
			continue
		}
		member := part_of(transmute([]u8)archive, at, size) or_return
		at += size + size % 2
		if at > u64(len(archive)) do return TOO_SHORT
		if name == "//" do names = string(member)
		if index || name == "//" do continue
		if strings.has_prefix(name, "#1/") { // as long as this, and the member starts with it
			long := number(name[3:]) or_return
			name = strings.trim_right_null(string(part_of(member, 0, long) or_return))
			member = member[long:]
		}
		if name == "__.SYMDEF" || name == "__.SYMDEF SORTED" || name == "__.SYMDEF_64" || name == "__.SYMDEF_64 SORTED" do continue
		if why, wrong := visit_object(v, member, true).?; wrong do return fmt.aprintf("%s: %s", strings.trim_suffix(name, "/"), why)
	}
	return nil
}

// What ELF has in a file, which can start anywhere in an archive, so it's read from wherever it is.
Elf_Header :: struct #packed {
	magic:                                      [4]u8,
	class, encoding, version:                   u8,
	_:                                          [9]u8,
	kind, machine:                              u16,
	file_version:                               u32,
	entry, segments, sections:                  u64,
	flags:                                      u32,
	size, segment_size, segment_count:          u16,
	section_size, section_count, section_names: u16,
}

Elf_Section :: struct #packed {
	name:                     u32,
	kind:                     Elf_Section_Kind,
	flags, address, at, size: u64,
	link, info:               u32,
	align, entry_size:        u64,
}

Elf_Symbol :: struct #packed {
	name:        u32,
	info, other: u8,
	section:     u16,
	value, size: u64,
}

Elf_Relocation :: struct #packed {
	at:           u64,
	kind, symbol: u32,
	add:          i64,
}

#assert(size_of(Elf_Header) == 64 && size_of(Elf_Section) == 64 && size_of(Elf_Symbol) == 24 && size_of(Elf_Relocation) == 24)

@(private = "file")
RELOCATABLE, SHARED :: 1, 3 // Elf_Header.kind

Elf_Section_Kind :: enum u32 {
	Program_Bits         = 1,
	Symbols              = 2,
	Strings              = 3,
	Relocations_With_Add = 4,
	Note                 = 7,
	No_Bits              = 8, // all zeros, so none of it's in the file
	Relocations          = 9,
	Dynamic_Symbols      = 11,
	Init                 = 14, // the addresses of what runs before `main`
	Fini                 = 15, // after it
	Before_Init          = 16, // and before the libraries' own
	Short_Relocations    = 0x40000014,
}

ELF_WRITTEN, ELF_LOADED, ELF_COMPRESSED, ELF_RETAINED :: 1, 2, 0x800, 0x200000 // Elf_Section.flags

Elf_Bind :: enum u8 { // Elf_Symbol.info >> 4
	Local,
	Global,
	Weak,
	Unique = 10,
}

ELF_COMMON :: 0xfff2 // the section of a symbol that has no value, which the linker makes room for

elf_bind :: proc(s: Elf_Symbol) -> Elf_Bind {return Elf_Bind(s.info >> 4)}

@(private = "file")
OBJECT :: 1 // Elf_Symbol.info & 15

// An object's or a shared library's sections and symbols, as they are in the file. A shared library's are the ones the dynamic linker reads.
Elf :: struct {
	bytes:         []u8,
	machine:       u16,
	shared:        bool,
	sections:      []Elf_Section,
	section_names: []u8, // for `elf_name`, and so are the symbols'
	symbols:       []Elf_Symbol,
	names:         []u8,
	symbols_in:    int, // the section, or -1 where there are none
}

read_elf :: proc(bytes: []u8) -> (elf: Elf, problem: Problem) {
	NEITHER :: "it isn't an object or an archive"
	elf.symbols_in = -1
	if !strings.has_prefix(string(bytes), "\x7fELF") do return elf, NEITHER
	header := &(elf_records(Elf_Header, bytes, 0, 1) or_return)[0]
	if header.class != 2 || header.encoding != 1 || header.kind != RELOCATABLE && header.kind != SHARED do return elf, NEITHER
	elf.bytes, elf.machine, elf.shared = bytes, header.machine, header.kind == SHARED
	if header.sections == 0 || header.section_size != size_of(Elf_Section) do return elf, "its sections can't be read"
	count, names_in := u64(header.section_count), u32(header.section_names)
	if count == 0 || names_in == 0xffff {
		// There are more than the header has room for, and the first section says how many.
		zero := elf_records(Elf_Section, bytes, header.sections, 1) or_return
		if count == 0 do count = zero[0].size
		if names_in == 0xffff do names_in = zero[0].link
	}
	if count == 0 || count > u64(max(u32)) do return elf, "invalid ELF section count"
	elf.sections = elf_records(Elf_Section, bytes, header.sections, count) or_return
	strings_of :: proc(elf: ^Elf, i: u32) -> (texts: []u8, problem: Problem) {
		if int(i) >= len(elf.sections) do return nil, TOO_SHORT
		if elf.sections[i].kind != .Strings do return nil, "invalid ELF string table"
		texts = part_of(elf.bytes, elf.sections[i].at, elf.sections[i].size) or_return
		if len(texts) > 0 && texts[len(texts) - 1] != 0 do return nil, TOO_SHORT
		return texts, nil
	}
	if names_in != 0 do elf.section_names = strings_of(&elf, names_in) or_return
	for &s, i in elf.sections {
		if i == 0 || s.kind == .No_Bits do continue
		if s.at > u64(len(bytes)) || s.size > u64(len(bytes)) - s.at do return elf, TOO_SHORT
		if s.kind != (elf.shared ? .Dynamic_Symbols : .Symbols) do continue
		if elf.symbols_in != -1 || s.entry_size != size_of(Elf_Symbol) || s.size % size_of(Elf_Symbol) != 0 do return elf, "invalid ELF symbol table"
		elf.symbols = elf_records(Elf_Symbol, bytes, s.at, s.size / size_of(Elf_Symbol)) or_return
		elf.names = strings_of(&elf, s.link) or_return
		elf.symbols_in = i
	}
	if elf.shared && elf.symbols_in == -1 do return elf, "missing ELF dynamic symbol table"
	return elf, nil
}

// So many records from there on, where they're all in the file.
elf_records :: proc($T: typeid, bytes: []u8, at, count: u64) -> (records: []T, problem: Problem) {
	if count > u64(len(bytes)) / size_of(T) do return nil, TOO_SHORT
	return mem.slice_data_cast([]T, part_of(bytes, at, count * size_of(T)) or_return), nil
}

elf_name :: proc(names: []u8, at: u32) -> cstring {
	return int(at) < len(names) ? cstring(raw_data(names[at:])) : ""
}

// A section whose data never changes.
@(private = "file")
Constant :: struct {
	bytes:     []u8,
	known:     bool,
	addresses: [dynamic]Elf_Relocation, // in order
}

// What an object refers to, and a shared library that's given by its path, as it can refer back to the program. Its data is of use where it's an object and no
// archive's member, as the one that's linked can be another then.
@(private = "file")
read_object :: proc(file: ^Linked_File, elf: ^Elf, member: bool) -> Problem {
	bytes, sections, symbols, names, table := elf.bytes, elf.sections, elf.symbols, elf.names, elf.symbols_in
	if file.machine != 0 && file.machine != elf.machine do return "object for a different machine"
	for s in symbols {
		if elf_bind(s) == .Local || s.name == 0 do continue
		if int(s.name) >= len(names) do return "invalid ELF symbol name"
		name := string(elf_name(names, s.name))
		// A call can reach the program's function even from a file that defines it weakly, or a shared library that exports it.
		if s.section == 0 || elf_bind(s) == .Weak || elf.shared do push(&file.arena, &file.needed, name)
		if s.section != 0 do push(&file.arena, &file.defined, name)
	}
	if member || elf.shared || table == -1 || len(elf.section_names) == 0 do return nil

	EXECUTABLE, GROUP, TLS :: 4, 0x200, 0x400
	constants := make([]Constant, len(sections))
	for &s, i in sections {
		if s.kind != .Program_Bits || s.flags & (ELF_LOADED | EXECUTABLE | TLS | GROUP | ELF_COMPRESSED) != ELF_LOADED do continue
		if int(s.name) >= len(elf.section_names) do return "invalid ELF section name"
		name := string(elf_name(elf.section_names, s.name))
		rodata := name == ".rodata" || strings.has_prefix(name, ".rodata.")
		relro := name == ".data.rel.ro" || strings.has_prefix(name, ".data.rel.ro.")
		if !relro && !(rodata && s.flags & ELF_WRITTEN == 0) do continue
		constants[i] = {bytes = part_of(bytes, s.at, s.size) or_return, known = true}
	}
	// Bound the space for relocations even where sections overlap or
	// several symbols describe the same range of bytes.
	remaining := u64(len(bytes))
	absolute: u32 = elf.machine == 183 ? 257 : 1 // R_AARCH64_ABS64, and R_X86_64_64
	for &s in sections {
		if s.kind != .Relocations_With_Add && s.kind != .Relocations && s.kind != .Short_Relocations do continue
		if int(s.info) >= len(sections) || int(s.link) != table do return "invalid ELF relocation section"
		to := &constants[s.info]
		if !to.known do continue
		if s.kind != .Relocations_With_Add {
			to.known = false
			continue
		}
		if s.entry_size != size_of(Elf_Relocation) || s.size % size_of(Elf_Relocation) != 0 || s.size > remaining do return "invalid ELF relocations"
		remaining -= s.size
		refs := elf_records(Elf_Relocation, bytes, s.at, s.size / size_of(Elf_Relocation)) or_return
		for r in refs {
			if r.kind != absolute {
				to.known = false
				break
			}
			if r.at > u64(len(to.bytes)) || u64(len(to.bytes))-r.at < 8 || int(r.symbol) >= len(symbols) do return "invalid ELF relocation"
		}
		if to.known do append(&to.addresses, ..refs)
	}
	// Nothing in ELF says that they're in order.
	in_order :: proc(a, b: Elf_Relocation) -> bool {return a.at < b.at}
	for &c in constants do if !slice.is_sorted_by(c.addresses[:], in_order) do slice.stable_sort_by(c.addresses[:], in_order)

	left := len(bytes) / size_of(Elf_Relocation)
	for s in symbols {
		if elf_bind(s) != .Global || s.name == 0 || names[s.name] == 0 || s.section == 0 || s.section >= 0xff00 || int(s.section) >= len(sections) || !constants[s.section].known do continue
		here, name := &constants[s.section], elf_name(names, s.name)
		if strings.has_prefix(string(name), "lab_str_") {
			if text, is := literal_at(constants, symbols, s.section, s.value); is {
				push(&file.arena, &file.data, Linked_Datum{string(name), {literal = true, text = text}})
				continue
			}
		}
		if s.info & 15 != OBJECT || s.size == 0 || s.value > u64(len(here.bytes)) || s.size > u64(len(here.bytes)) - s.value do continue
		in_it := addresses_from(here, s.value, s.size)
		if len(in_it) > left do continue
		left -= len(in_it)
		list := arena_make(&file.arena, Datum_Address, len(in_it))
		fine, next := true, s.value
		for r, i in in_it {
			to := symbols[r.symbol]
			fine &&= r.at >= next && r.at + 8 <= s.value + s.size && elf_bind(to) == .Global && to.name != 0 && names[to.name] != 0
			list[i], next = {r.at - s.value, elf_name(names, to.name), r.add}, r.at + 8
		}
		if fine do push(&file.arena, &file.data, Linked_Datum{string(name), {bytes = here.bytes[s.value:][:s.size], addresses = list}})
	}
	return nil
}

// The addresses that have a byte in these.
@(private = "file")
addresses_from :: proc(c: ^Constant, at, size: u64) -> []Elf_Relocation {
	first, _ := slice.binary_search_by(c.addresses[:], at, proc(r: Elf_Relocation, at: u64) -> slice.Ordering {return r.at + 8 <= at ? .Less : .Greater})
	last := first
	for last < len(c.addresses) && c.addresses[last].at < at + size do last += 1
	return c.addresses[first:last]
}

// The text of the literal that's there, as lab_adapter_object in src/backend_lab_small_elf.odin writes one: the address of its string, which comes right after
// it, and in there is how long the text is and where.
@(private = "file")
literal_at :: proc(constants: []Constant, symbols: []Elf_Symbol, section: u16, at: u64) -> (text: string, is: bool) {
	// The two addresses have to be of local sections. A symbol that's
	// visible elsewhere might refer to a different definition at link time.
	section_of :: proc(s: Elf_Symbol) -> u16 {
		return s.info == 3 && s.value == 0 ? s.section : 0 // STB_LOCAL | STT_SECTION
	}
	Literal :: struct #packed {pointer, header, drop, length, bytes: u64}
	here := &constants[section]
	if at > u64(len(here.bytes)) || u64(len(here.bytes))-at < size_of(Literal) do return
	found := addresses_from(here, at, size_of(Literal))
	if len(found) != 2 || found[0].at != at || found[1].at != at+32 do return
	if section_of(symbols[found[0].symbol]) != section || u64(found[0].add) != at+8 do return
	value := (^Literal)(raw_data(here.bytes[at:]))
	if value.header != 1 | (2 << 32) || value.drop != 0 do return // immortal SlString
	to, offset := section_of(symbols[found[1].symbol]), u64(found[1].add)
	if to == 0 || int(to) >= len(constants) || !constants[to].known || len(constants[to].addresses) != 0 do return
	from := constants[to].bytes
	if offset >= u64(len(from)) || value.length >= u64(len(from))-offset || from[offset+value.length] != 0 do return
	return string(from[offset:][:value.length]), true
}
