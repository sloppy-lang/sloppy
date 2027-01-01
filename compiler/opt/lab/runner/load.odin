#+build linux
package main

import "base:intrinsics"
import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/linux"
import lab "../"
import opt "../../"

// The objects that a module was written as, loaded as one program.
Program :: struct {
	functions: map[string]u64,
	problem:   opt.Problem, // the first
	memory:    []u8,
	// The addresses that code reads from a table, each of which is in there once.
	table:     []u64,
	entries:   map[u64]int,
	stubs:     []Stub,
	stubbed:   int,
}

@(private = "file")
Object :: struct {
	bytes:    []u8,
	sections: []opt.Elf_Section,
	placed:   []int, // where each of them is in the memory, or NOWHERE for one that isn't loaded
	symbols:  []opt.Elf_Symbol,
	names:    [^]u8, // the symbols'
}
@(private = "file")
NOWHERE :: -1

// What ELF calls these.
@(private = "file")
RELOCATABLE :: 1 // Elf_Header.kind
@(private = "file")
SYMBOLS, RELOCATIONS_WITH_ADD, NO_BYTES, RELOCATIONS :: 2, 4, 8, 9 // Elf_Section.kind
@(private = "file")
LOADED :: 2 // Elf_Section.flags
@(private = "file")
UNDEFINED, ABSOLUTE, ELSEWHERE :: 0, 0xfff1, 0xffff // Elf_Symbol.section, and the last of them for Elf_Header.section_names
@(private = "file")
GLOBAL, WEAK :: 1, 2 // Elf_Symbol.info >> 4
@(private = "file")
FUNCTION :: 2 // and & 15

// Loads the objects that are at these paths, with a line each.
load :: proc(program: ^Program, paths: string) -> opt.Problem {
	objects: [dynamic]Object
	top, symbol_count := 0, 0
	rest := paths
	for path in strings.split_by_byte_iterator(&rest, '\n') {
		object := open_object(path, &top) or_return
		symbol_count += len(object.symbols)
		append(&objects, object)
	}
	table_at := mem.align_forward_int(top, 16)
	table_size := symbol_count + 8
	stubs_at := mem.align_forward_int(table_at + table_size * size_of(u64), size_of(Stub))
	stub_count := symbol_count + 1 + lab.TABLE_COUNT
	there: bool
	if program.memory, there = executable_memory(stubs_at + stub_count * size_of(Stub)); !there do return "no memory for it"
	program.table = slice.from_ptr((^u64)(&program.memory[table_at]), table_size)
	program.stubs = slice.from_ptr((^Stub)(&program.memory[stubs_at]), stub_count)
	constants: [dynamic]lab.Placed_Object
	for &object in objects do define(program, &object, &constants)
	slice.sort_by_cmp(constants[:], lab.by_address)
	world.constants = constants[:]
	for &object in objects do link(program, &object) or_return
	// What `tab_x` has are functions outside, whether or not an object names them.
	for name, i in lab.TABLE_NAMES do lab.put_table(i, stub_of(program, string(name)))
	clear_cache(program.memory)
	return program.problem
}

executable_memory :: proc(size: int) -> (memory: []u8, there: bool) {
	at, err := linux.mmap(0, uint(size), {.READ, .WRITE, .EXEC}, {.PRIVATE, .ANONYMOUS})
	return slice.from_ptr((^u8)(at), size), err == nil
}

// Reads an object, and finds a place after the others' for each of its sections.
@(private = "file")
open_object :: proc(path: string, top: ^int) -> (object: Object, problem: opt.Problem) {
	file, unopened := os.open(path)
	if unopened != nil do return object, fmt.aprintf("can't open %s", path)
	bytes, unread := os.read_entire_file(file, context.allocator)
	os.close(file)
	if unread != nil do return object, fmt.aprintf("can't read %s", path)
	header := (^opt.Elf_Header)(raw_data(bytes))
	if len(bytes) < size_of(opt.Elf_Header) || string(header.magic[:]) != "\x7fELF" || header.kind != RELOCATABLE || header.machine != MACHINE {
		return object, fmt.aprintf("%s isn't an object for this machine", path)
	}
	sections := mem.slice_data_cast([]opt.Elf_Section, bytes[header.sections:][:header.section_size])
	// With more of them than the header has room for, the first section says how many there are, and which one has their names.
	count := header.section_count != 0 ? int(header.section_count) : int(sections[0].size)
	names_in := header.section_names == ELSEWHERE ? sections[0].link : u32(header.section_names)
	sections = mem.slice_data_cast([]opt.Elf_Section, bytes[header.sections:][:count * size_of(opt.Elf_Section)])
	object = {bytes = bytes, sections = sections, placed = make([]int, count)}
	section_names := raw_data(bytes[sections[names_in].at:])
	for &section, i in sections {
		if section.kind == SYMBOLS {
			object.symbols = mem.slice_data_cast([]opt.Elf_Symbol, bytes[section.at:][:section.size])
			object.names = raw_data(bytes[sections[section.link].at:])
		}
		object.placed[i] = NOWHERE
		// Nothing here unwinds the stack.
		if section.flags & LOADED == 0 || cstring(section_names[section.name:]) == ".eh_frame" do continue
		object.placed[i] = mem.align_forward_int(top^, max(int(section.align), 1))
		top^ = object.placed[i] + int(section.size)
	}
	return object, nil
}

@(private = "file")
is_loaded :: proc(object: ^Object, section: int) -> bool {
	return section < len(object.sections) && object.placed[section] != NOWHERE
}

// Puts its sections where they go, and its functions where the others find them.
@(private = "file")
define :: proc(program: ^Program, object: ^Object, constants: ^[dynamic]lab.Placed_Object) {
	for &section, i in object.sections {
		if is_loaded(object, i) && section.kind != NO_BYTES do copy(program.memory[object.placed[i]:], object.bytes[section.at:][:section.size])
	}
	for &symbol in object.symbols[min(1, len(object.symbols)):] {
		if symbol.section == UNDEFINED || !is_loaded(object, int(symbol.section)) || symbol.info & 15 != FUNCTION && symbol.info >> 4 != GLOBAL do continue
		name := cstring(object.names[symbol.name:])
		at := address_in(program, object, &symbol)
		if string(name) not_in program.functions do program.functions[string(name)] = at
		if is, fine := lab.constant(name); fine && is.object do append(constants, lab.Placed_Object{at, is.closure})
	}
}

@(private = "file")
address_in :: proc(program: ^Program, object: ^Object, symbol: ^opt.Elf_Symbol) -> u64 {
	return u64(uintptr(raw_data(program.memory))) + u64(object.placed[symbol.section]) + symbol.value
}

// Puts the addresses where an object wants them.
@(private = "file")
link :: proc(program: ^Program, object: ^Object) -> opt.Problem {
	values := make([]u64, len(object.symbols))
	for &symbol, i in object.symbols {
		if i == 0 do continue
		name := string(cstring(object.names[symbol.name:]))
		switch name {
		case "sl_free_lists.sloppy": values[i] = lab.address_of(&free_blocks.lists)
		case "sl_free_counts.sloppy": values[i] = lab.address_of(&free_blocks.counts)
		case "sl_alloc_count.sloppy": values[i] = lab.address_of(&free_blocks.given)
		}
		if values[i] != 0 do continue
		// What the world has comes first. An object can have some of that too, to lead a writer astray (data.odin).
		if at, there := lab.data_symbol(&world, name); there {
			values[i] = at
			continue
		}
		if symbol.section == UNDEFINED {
			if at, there := program.functions[name]; there do values[i] = at
			else if symbol.info >> 4 != WEAK && name != "" do values[i] = stub_of(program, name)
		} else if is_loaded(object, int(symbol.section)) do values[i] = address_in(program, object, &symbol)
		else if symbol.section == ABSOLUTE do values[i] = symbol.value
	}
	for &section in object.sections {
		if section.kind != RELOCATIONS && section.kind != RELOCATIONS_WITH_ADD || !is_loaded(object, int(section.info)) do continue
		if section.kind == RELOCATIONS do return "relocations of another kind"
		for &is in mem.slice_data_cast([]opt.Elf_Relocation, object.bytes[section.at:][:section.size]) {
			if int(is.symbol) >= len(values) do return "a relocation of no symbol"
			at := &program.memory[object.placed[section.info] + int(is.at)]
			if relocate(program, at, is.kind, values[is.symbol], is.add) && program.problem == nil do continue
			name := cstring(object.names[object.symbols[is.symbol].name:])
			return program.problem != nil ? program.problem : fmt.aprintf("a relocation of type %d to %s that can't be made", is.kind, name)
		}
	}
	return program.problem
}

// Where the table has an address.
table_entry :: proc(program: ^Program, value: u64) -> u64 {
	i, there := program.entries[value]
	if !there {
		i = len(program.entries)
		if i == len(program.table) {
			program.problem = "too many symbols"
			return 0
		}
		program.entries[value] = i
		program.table[i] = value
	}
	return lab.address_of(&program.table[i])
}

// Code that goes to `outside` with the number of this name, or to one of the C library's functions.
@(private = "file")
stub_of :: proc(program: ^Program, name: string) -> u64 {
	if program.stubbed == len(program.stubs) {
		program.problem = "too many outside functions"
		return 0
	}
	to, number := code.stub, u32(0)
	switch name {
	case "memcpy": to = rawptr(libc.memcpy)
	case "memmove": to = rawptr(memmove)
	case "memset": to = rawptr(libc.memset)
	case "memcmp", "bcmp": to = rawptr(libc.memcmp)
	case "strlen": to = rawptr(libc.strlen)
	case:
		number = u32(len(symbols))
		is, named := lab.read_name(name)
		append(&symbols, Symbol{name, is, named})
	}
	stub := &program.stubs[program.stubbed]
	program.stubbed += 1
	stub^ = make_stub(number, u64(uintptr(to)))
	return lab.address_of(stub)
}

// The C library's. Odin declares that wherever it copies something, and a second one of the name isn't linked.
@(private = "file")
memmove :: proc "c" (to, from: rawptr, size: int) -> rawptr {
	intrinsics.mem_copy(to, from, size)
	return to
}
