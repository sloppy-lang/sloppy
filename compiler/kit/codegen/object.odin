package codegen

import "base:runtime"
import "core:c/libc"
import "core:mem"
import "../../opt"
import "../elf"

// What the object, its line table and a debug build take from the package
// that writes one processor's instructions. That package also has the
// rules for calls. How a file holds all of it is here and in lines.odin.
Machine :: struct {
	name: string, // what an error starts with
	number: u16le, // e_machine
	unwind: u32le, // the type of .eh_frame
	address, offset: u32le, // relocations of eight and of four bytes, for the debug sections
	unwind_table: proc(o: ^Object) -> (eh: [dynamic]u8, refs: [dynamic]elf.Rela),
	debug_function: proc(run: ^Debug_Run, frame: ^Frame, f: ^opt.Lab_Fn, index: int) -> opt.Problem,
	release_parts: proc(module: ^opt.Lab_Module, paths: []cstring, release: ^opt.Lab_Release) -> opt.Problem, // nil where only LLVM writes releases
}

// ELF64 ET_REL. Section numbers and symbol numbers are different: .text
// is the first section, .rodata the first local symbol.
TEXT :: 1
RODATA :: 2
EH_FRAME :: 4
DEBUG_ABBREV :: 6
DEBUG_INFO :: 7
DEBUG_LINE :: 9

Object :: struct {
	machine: ^Machine,
	text, rodata, names: [dynamic]u8,
	symbols: [dynamic]elf.Symbol,
	indices: map[string]u32,
	strings: map[string]int,
	first: int, // first global symbol, after the local section symbols
	references, places: [dynamic]elf.Rela,
	written: [dynamic]Written,
	rets: [dynamic]u32,
	lines: []Lines,
}

// The function's symbol gives its bounds. The unwinder also needs its
// prologue, the registers it saves and the offset of each leave.
Written :: struct {
	rets: int,
	saved: u32,
	framed: bool,
}

begin_object :: proc(o: ^Object, machine: ^Machine, count: int) {
	o.machine = machine
	append(&o.names, 0)
	non_zero_reserve(&o.symbols, count+16)
	append(&o.symbols, elf.Symbol{}, elf.Symbol{info = 3, section = RODATA}, elf.Symbol{info = 3, section = TEXT})
	if len(o.lines) != 0 do append(&o.symbols, elf.Symbol{info = 3, section = DEBUG_ABBREV}, elf.Symbol{info = 3, section = DEBUG_LINE})
	o.first = len(o.symbols)
	reserve(&o.indices, count+16)
	reserve(&o.written, count)
}

define_function :: proc(o: ^Object, i, start, size: int) {
	sym := &o.symbols[o.first+i]
	sym.info, sym.section, sym.value, sym.size = 0x12, TEXT, u64le(start), u64le(size)
}

// A weak address alone can be null. Any ordinary reference, such as a
// call, has to bring the definition in from an archive in either order.
symbol :: proc(o: ^Object, name: string, weak := false) -> u32 {
	_, s, added, _ := map_entry(&o.indices, name)
	if added {
		s^ = u32(len(o.symbols))
		append(&o.symbols, elf.Symbol{name = elf.add_string(&o.names, name), info = weak ? 0x20 : 0x10})
	} else if !weak && o.symbols[s^].info == 0x20 {
		o.symbols[s^].info = 0x10
	}
	return s^
}

// Reserve once for the whole field. As in src/emit_format.odin, none of
// the new bytes need clearing: the caller writes them straight away.
extend_bytes :: #force_inline proc(a: ^[dynamic]u8, size: int) -> []u8 {
	from := len(a)
	if from+size > cap(a) do non_zero_reserve(a, max(2*cap(a), from+size, 64))
	(^runtime.Raw_Dynamic_Array)(a).len = from+size
	return a[from:]
}

// Both host and target are little-endian. Offsets can be unaligned.
put :: #force_inline proc(a: ^[dynamic]u8, value: $T) {
	data := transmute([size_of(T)]u8)value
	copy(extend_bytes(a, size_of(T)), data[:])
}

patch :: #force_inline proc(a: []u8, at: int, value: $T) {
	data := transmute([size_of(T)]u8)value
	copy(a[at:at+size_of(T)], data[:])
}

// In the units of the table's CIE.
advance_cfa :: proc(eh: ^[dynamic]u8, delta: int) {
	switch {
	case delta == 0:
	case delta < 64: append(eh, 0x40 | u8(delta))
	case delta < 256: append(eh, 2, u8(delta))
	case delta < 65536:
		append(eh, 3)
		put(eh, u16(delta))
	case:
		append(eh, 4)
		put(eh, u32(delta))
	}
}

write_bytes :: proc(file: ^libc.FILE, bytes: []u8) -> bool {
	return len(bytes) == 0 || libc.fwrite(raw_data(bytes), 1, uint(len(bytes)), file) == uint(len(bytes))
}

write_object :: proc(o: ^Object, path: cstring) -> opt.Problem {
	eh, relocs := o.machine.unwind_table(o)
	// Relocations of names first, then those of the object's own strings.
	append(&o.references, ..o.places[:])
	symtab := len(o.lines) == 0 ? DEBUG_ABBREV : DEBUG_LINE+2
	strtab := symtab+2
	headers: [DEBUG_LINE+5]elf.Section
	sections := headers[:strtab+1]
	contents: [len(headers)][]u8
	name :: elf.add_string
	relocation :: proc(names: ^[dynamic]u8, label: string, symtab, for_section: int) -> elf.Section {
		return {name = elf.add_string(names, label), kind = 4, flags = 64, link = u32le(symtab), info = u32le(for_section), entsize = size_of(elf.Rela)}
	}
	sections[TEXT] = {name = name(&o.names, ".text"), kind = 1, flags = 6}
	sections[RODATA] = {name = name(&o.names, ".rodata"), kind = 1, flags = 2}
	sections[3] = relocation(&o.names, ".rela.text", symtab, TEXT)
	sections[EH_FRAME] = {name = name(&o.names, ".eh_frame"), kind = o.machine.unwind, flags = 2}
	sections[5] = relocation(&o.names, ".rela.eh_frame", symtab, EH_FRAME)
	contents[TEXT], contents[RODATA], contents[3] = o.text[:], o.rodata[:], mem.slice_to_bytes(o.references[:])
	contents[EH_FRAME], contents[5] = eh[:], mem.slice_to_bytes(relocs[:])
	if len(o.lines) != 0 {
		d := line_table(o)
		sections[DEBUG_ABBREV] = {name = name(&o.names, ".debug_abbrev"), kind = 1, alignment = 1}
		sections[DEBUG_INFO] = {name = name(&o.names, ".debug_info"), kind = 1, alignment = 1}
		sections[8] = relocation(&o.names, ".rela.debug_info", symtab, DEBUG_INFO)
		sections[DEBUG_LINE] = {name = name(&o.names, ".debug_line"), kind = 1, alignment = 1}
		sections[10] = relocation(&o.names, ".rela.debug_line", symtab, DEBUG_LINE)
		contents[DEBUG_ABBREV] = transmute([]u8)string(ABBREVIATIONS)
		contents[DEBUG_INFO], contents[8] = d.info[:], mem.slice_to_bytes(d.info_refs[:])
		contents[DEBUG_LINE], contents[10] = d.line[:], mem.slice_to_bytes(d.line_refs[:])
	}
	sections[symtab] = {name = name(&o.names, ".symtab"), kind = 2, link = u32le(strtab), info = u32le(o.first), entsize = size_of(elf.Symbol)}
	sections[symtab+1] = {name = name(&o.names, ".note.GNU-stack"), kind = 1}
	sections[strtab] = {name = name(&o.names, ".strtab"), kind = 3}
	contents[symtab], contents[strtab] = mem.slice_to_bytes(o.symbols[:]), o.names[:]
	h := elf.Header{
		ident = {0x7f,'E','L','F',2,1,1,0,0,0,0,0,0,0,0,0}, kind = 1, machine = o.machine.number, version = 1,
		ehsize = size_of(elf.Header), shoff = size_of(elf.Header), shentsize = size_of(elf.Section),
		shnum = u16le(len(sections)), shstrndx = u16le(strtab),
	}
	at := size_of(h) + len(sections)*size_of(elf.Section)
	for i in 1 ..< len(sections) {
		sections[i].offset, sections[i].size = u64le(at), u64le(len(contents[i]))
		if sections[i].alignment == 0 do sections[i].alignment = 8
		at += (len(contents[i])+7) &~ 7
	}
	file := libc.fopen(path, "wb")
	if file == nil do return string(libc.strerror(libc.errno()^))
	zero: [8]u8
	ok := write_bytes(file, mem.ptr_to_bytes(&h)) && write_bytes(file, mem.slice_to_bytes(sections[:]))
	for i in 1 ..< len(sections) {
		if !ok do break
		ok = write_bytes(file, contents[i])
		if ok && i != strtab do ok = write_bytes(file, zero[:(-len(contents[i])) & 7])
	}
	if libc.fclose(file) != 0 || !ok do return "failed writing native object"
	return nil
}
