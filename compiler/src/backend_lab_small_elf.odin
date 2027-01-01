#+build !wasi
package sloppy

import "core:mem"

// ELF64 ET_REL, with one string table for both symbols and sections. The
// first three sections double as the indices of their local section symbols.
Lab_ELF_Header :: struct {
	ident: [16]u8,
	kind, machine: u16le,
	version: u32le,
	entry, phoff, shoff: u64le,
	flags: u32le,
	ehsize, phentsize, phnum, shentsize, shnum, shstrndx: u16le,
}
Lab_ELF_Section :: struct {
	name, kind: u32le,
	flags, addr, offset, size: u64le,
	link, info: u32le,
	alignment, entsize: u64le,
}
Lab_ELF_Symbol :: struct {
	name: u32le,
	info, other: u8,
	section: u16le,
	value, size: u64le,
}
Lab_ELF_Rela :: struct {
	offset: u64le,
	kind, symbol: u32le,
	addend: i64le,
}

lab_elf_string :: proc(table: ^[dynamic]u8, text: string) -> u32le {
	at := len(table)
	append(table, ..transmute([]u8)text)
	append(table, 0)
	return u32le(at)
}

lab_elf_external :: proc(symbols: ^[dynamic]Lab_ELF_Symbol, names: ^[dynamic]u8, externals: ^map[string]u32le, name: string) -> u32le {
	index, found := externals^[name]
	if !found {
		index = u32le(len(symbols^))
		externals^[name] = index
		append(symbols, Lab_ELF_Symbol{name = lab_elf_string(names, name), info = 0x10})
	}
	return index
}

// The program's constant data: its literals, the units of its heap unions, and the table of what `share` walks.
// The optimizer looks up here what a literal's text is, so `literal_at` in opt/linked.odin has to know how one is laid out.
lab_adapter_object :: proc(literals: []Lab_Data, units: []Lab_Unit, shares: []Lab_Share_Row) -> []u8 {
	RODATA :: 1
	DATA :: 2
	SYMTAB :: 3
	STRTAB :: 4
	ABS64 := u32le(lab_target.arch == .AArch64 ? 257 : 1) // R_AARCH64_ABS64, R_X86_64_64

	rodata: [dynamic]u8
	data: [dynamic]u64le
	data_relocs: [dynamic]Lab_ELF_Rela
	names := make([dynamic]u8, 1)
	symbols := make([dynamic]Lab_ELF_Symbol, 1)
	for section in RODATA ..= DATA do append(&symbols, Lab_ELF_Symbol{info = 3, section = u16le(section)})
	first_global := u32le(len(symbols))
	externals: map[string]u32le
	for d in literals {
		// Each global points to its adjacent immortal SlString. The byte
		// count excludes the trailing zero but includes any embedded ones.
		at := len(data)*8
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, d.symbol), info = 0x10,
		                               section = DATA, value = u64le(at)})
		append(&data_relocs, Lab_ELF_Rela{u64le(at), ABS64, DATA, i64le(at+8)},
		                     Lab_ELF_Rela{u64le(at+32), ABS64, RODATA, i64le(len(rodata))})
		append(&data, 0, 1 | (2<<32), 0, u64le(len(d.bytes)), 0)
		lab_elf_string(&rodata, string(d.bytes))
	}

	for unit in units {
		at := len(data)*8
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, unit.name), info = 0x11, other = 2,
		                               section = DATA, value = u64le(at), size = 24})
		append(&data, 1 | (2<<32), 0, u64le(unit.tag))
	}

	// One row per drop, including refusals, in the order they were made.
	if len(shares) > 0 {
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, "sl_share_types"), info = 0x11, other = 2,
		                               section = DATA, value = u64le(len(data)*8), size = u64le(len(shares)*24)})
		for row in shares {
			entries := [2]string{row.drop, row.trace}
			for name in entries {
				if name != "" {
					target, known := externals[name]
					if !known {
						target = u32le(len(symbols))
						externals[name] = target
						append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, name), info = 0x10})
					}
					append(&data_relocs, Lab_ELF_Rela{u64le(len(data)*8), ABS64, target, 0})
				}
				append(&data, 0)
			}
			if row.refuse != "" {
				at := lab_elf_string(&rodata, row.refuse)
				append(&data_relocs, Lab_ELF_Rela{u64le(len(data)*8), ABS64, RODATA, i64le(at)})
			}
			append(&data, 0)
		}
	}

	sections := [?]Lab_ELF_Section{
		{},
		{name = lab_elf_string(&names, ".rodata"), kind = 1, flags = 2, alignment = 1},
		{name = lab_elf_string(&names, ".data.rel.ro"), kind = 1, flags = 3, alignment = 8},
		{name = lab_elf_string(&names, ".symtab"), kind = 2, link = STRTAB, info = first_global, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".strtab"), kind = 3, alignment = 1},
		{name = lab_elf_string(&names, ".rela.data.rel.ro"), kind = 4, flags = 64, link = SYMTAB, info = DATA, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".note.GNU-stack"), kind = 1, alignment = 1},
	}
	contents := [len(sections)][]u8{
		nil, rodata[:], mem.slice_to_bytes(data[:]), mem.slice_to_bytes(symbols[:]), names[:],
		mem.slice_to_bytes(data_relocs[:]), nil,
	}
	return lab_elf_object(sections[:], contents[:], STRTAB)
}

lab_elf_object :: proc(sections: []Lab_ELF_Section, contents: [][]u8, strtab: u16le) -> []u8 {
	header := Lab_ELF_Header{
		ident = {0x7f,'E','L','F',2,1,1,0,0,0,0,0,0,0,0,0}, kind = 1, machine = lab_target.arch == .AArch64 ? 183 : 62, version = 1, // EM_AARCH64, EM_X86_64
		ehsize = size_of(Lab_ELF_Header), shentsize = size_of(Lab_ELF_Section),
		shnum = u16le(len(sections)), shstrndx = strtab,
	}
	size := size_of(header)
	for &section, i in sections {
		if i == 0 do continue
		alignment := int(section.alignment)
		size = (size + alignment-1) & ~(alignment-1)
		section.offset, section.size = u64le(size), u64le(len(contents[i]))
		size += len(contents[i])
	}
	size = (size+7) &~ 7
	header.shoff = u64le(size)
	out := make([]u8, size + len(sections)*size_of(Lab_ELF_Section))
	copy(out, mem.ptr_to_bytes(&header))
	for section, i in sections do copy(out[int(section.offset):], contents[i])
	copy(out[size:], mem.slice_to_bytes(sections))
	return out
}

// What gdb runs when it loads a `-g` program: a `.debug_gdb_scripts` section with one
// script inline, kind 4, its name on the first line. The section isn't loaded, as gdb reads it from the file.
lab_gdb_script_object :: proc(script: string) -> []u8 {
	names := make([dynamic]u8)
	append(&names, 0)
	body := make([dynamic]u8)
	append(&body, 4)
	append(&body, ..transmute([]u8)script)
	append(&body, 0)
	symbols := [1]Lab_ELF_Symbol{}
	sections := [?]Lab_ELF_Section{
		{},
		{name = lab_elf_string(&names, ".debug_gdb_scripts"), kind = 1, alignment = 1},
		{name = lab_elf_string(&names, ".symtab"), kind = 2, link = 3, info = 1, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".strtab"), kind = 3, alignment = 1},
		{name = lab_elf_string(&names, ".note.GNU-stack"), kind = 1, alignment = 1},
	}
	contents := [len(sections)][]u8{nil, body[:], mem.slice_to_bytes(symbols[:]), names[:], nil}
	return lab_elf_object(sections[:], contents[:], 3)
}
