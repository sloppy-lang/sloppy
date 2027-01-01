package elf

// ELF64 output on the two Linux targets. The compiler writes data and
// the native writer writes code. opt/linked.odin reads unaligned inputs.
Header :: struct {
	ident: [16]u8,
	kind, machine: u16le,
	version: u32le,
	entry, phoff, shoff: u64le,
	flags: u32le,
	ehsize, phentsize, phnum, shentsize, shnum, shstrndx: u16le,
}
Section :: struct {
	name, kind: u32le,
	flags, addr, offset, size: u64le,
	link, info: u32le,
	alignment, entsize: u64le,
}
Symbol :: struct {
	name: u32le,
	info, other: u8,
	section: u16le,
	value, size: u64le,
}
Rela :: struct {
	offset: u64le,
	kind, symbol: u32le,
	addend: i64le,
}

#assert(size_of(Header) == 64 && size_of(Section) == 64 && size_of(Symbol) == 24 && size_of(Rela) == 24)

add_string :: proc(table: ^[dynamic]u8, text: string) -> u32le {
	at := len(table)
	append(table, text)
	append(table, 0)
	return u32le(at)
}
