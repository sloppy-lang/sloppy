package lab

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import opt ".."

/*
Data of a random module that never changes, as the compiler writes a program's constants: in an object of its own, beside what a writer makes of the functions.

What's there is in the symbol's name, as with everything around a module (world.odin): con_NUMBER or con_NUMBER_FUNCTION. The number says what it is, and
FUNCTION is one of the module's or outside of it, whose address is somewhere in it. Other addresses in it are those of functions outside, of more data like this,
of itself, and of what can change: the shared memory, and `mut_0` and so on, which look like these and are written to.
*/
Constant :: struct {
	bytes:     [dynamic; 80]u8, // what's where an address goes is anything. There are never more than there's room for
	addresses: [dynamic; 7]Constant_Address, // in order, each of 8 bytes, and the same goes for them
	size:      u32, // how many of the bytes are the symbol's. What comes after them is there too, but belongs to nobody
	object:    bool, // it starts as an object that's never counted
	closure:   bool, // and goes on as an `e` does (world.odin)
	known:     bool, // whether its object says what kind of symbol it is. An optimizer hears nothing of one that doesn't
}

Constant_Address :: struct {
	at:    u32,
	to:    cstring,
	add:   i64,
	fixed: bool, // it's the same number wherever it's run, as the shared memory is always at one place. Otherwise nothing may be made of the number
}

@(private = "file", rodata)
TWIN_NAMES := [TWIN_COUNT]cstring{"mut_0", "mut_1", "mut_2", "mut_3"}

// What's there, and whether that's the name of any. The names in it are in `context.allocator`, or are a part of this one.
constant :: proc(name: cstring) -> (is: Constant, fine: bool) {
	if !strings.has_prefix(string(name), "con_") do return
	digits, _, holds := strings.partition(string(name)[4:], "_")
	if digits == "" || len(digits) > 7 do return
	number: u64
	for digit in transmute([]u8)digits {
		if digit < '0' || digit > '9' do return
		number = 10 * number + u64(digit - '0')
	}
	function := holds == "" ? nil : cstring(raw_data(holds)) // which ends where the name does

	from := random_from(number)
	rnd := &from
	is.known = !one_in(rnd, 8)
	is.closure = one_in(rnd, 4)
	is.object = is.closure || !one_in(rnd, 3)
	if is.object {
		put(&is, 1 + below(rnd, 3), 4)
		put(&is, one_in(rnd, 3) ? IMMORTAL | 64 : IMMORTAL, 2)
		put(&is, below(rnd, 3), 2)
		put(&is, 0, 8)
	}
	if is.closure {
		put_function(&is, rnd, function)
		put(&is, some_word(rnd), 8)
	}
	words := is.closure ? below(rnd, 3) : is.object ? 1 + below(rnd, 6) : 2 + below(rnd, 6)
	number_last := false // but for a closure's own, which whoever is given one may read
	for _ in 0 ..< words {
		number_last = false
		switch below(rnd, 9) {
		case 0, 1: put_function(&is, rnd, function)
		case 2:
			add := 8 * i64(below(rnd, 2))
			to := name
			if !one_in(rnd, 4) do to = fmt.caprintf("con_%d", below(rnd, 1 << 20))
			put_address(&is, rnd, to, add, false)
		case 3: put_address(&is, rnd, "tab_shared", 8 * i64(below(rnd, DATA_SIZE / 8)), true)
		case 4:
			add := 16 * i64(below(rnd, 2))
			put_address(&is, rnd, TWIN_NAMES[below(rnd, TWIN_COUNT)], add, true)
		case:
			number_last = true
			width := 8
			most := u64(20)
			if one_in(rnd, 3) do width, most = 1 << below(rnd, 3), 3
			for at := 0; at < 8; at += width do put(&is, one_in(rnd, 2) ? below(rnd, most) : some_word(rnd), width)
		}
	}
	is.size = u32(len(is.bytes))
	if number_last && one_in(rnd, 2) do is.size -= u32(below(rnd, 8))
	for _ in 0 ..< 2 do put(&is, some_word(rnd), 8)
	return is, true
}

@(private = "file")
put :: proc(is: ^Constant, n: u64, width: int) {
	bytes := transmute([8]u8)n
	append(&is.bytes, ..bytes[:width])
}

@(private = "file")
put_address :: proc(is: ^Constant, rnd: ^Random, to: cstring, add: i64, fixed: bool) {
	append(&is.addresses, Constant_Address{u32(len(is.bytes)), to, add, fixed})
	put(is, next_random(rnd), 8)
}

// The address of the function that it holds, or of one outside.
@(private = "file")
put_function :: proc(is: ^Constant, rnd: ^Random, function: cstring) {
	to := function
	if to == nil || one_in(rnd, 4) do to = TABLE_NAMES[below(rnd, TABLE_COUNT)]
	put_address(is, rnd, to, 0, false)
}

// The first address that's in any of these bytes, or nil.
address_within :: proc(is: ^Constant, at, width: u32) -> ^Constant_Address {
	for &address in is.addresses[:] do if address.at < at + width && at < address.at + 8 do return &address
	return nil
}

// As a person reads it, in `context.allocator`.
show_constant :: proc(is: ^Constant) -> string {
	text := strings.builder_make()
	fmt.sbprintf(&text, "%s%d bytes%s", is.closure ? "a closure of " : is.object ? "an object of " : "", is.size, is.known ? ":" : ", which nobody hears of:")
	for at := u32(0); at < u32(len(is.bytes)); at += 8 {
		if at >= is.size && at < is.size + 8 do strings.write_string(&text, ", and after them")
		if address := address_within(is, at, 8); address != nil {
			fmt.sbprintf(&text, " &%s", address.to)
			if address.add != 0 do fmt.sbprintf(&text, " + %d", address.add)
			continue
		}
		say_hex(&text, " ", (^u64)(&is.bytes[at])^)
	}
	return strings.to_string(text)
}

// All that a module's functions name, and what's named there again, however far.
Constants :: struct {
	all: []Named_Constant, // in the order of their names
}

Named_Constant :: struct {
	name:     cstring,
	using is: Constant,
	told:     opt.Datum, // what an optimizer hears of it. Whoever takes more of the bytes than there are said to be gets others than are there
}

// They're in `context.allocator`, and have names that are in the module.
constants_of :: proc(module: ^opt.Lab_Module) -> Constants {
	all: [dynamic]Named_Constant
	left: [dynamic]cstring
	had: map[string]struct{}
	for &f in module.functions {
		for &ins in f.code do if ins.op == .Symbol && strings.has_prefix(string(ins.text[0]), "con_") do append(&left, ins.text[0])
	}
	for len(left) > 0 {
		name := pop(&left)
		if string(name) in had do continue
		is, fine := constant(name)
		if !fine do continue
		had[string(name)] = {}
		for address in is.addresses[:] do append(&left, address.to)
		append(&all, Named_Constant{name = name, is = is})
	}
	slice.sort_by(all[:], proc(a, b: Named_Constant) -> bool {return string(a.name) < string(b.name)})
	for &c in all {
		bytes := slice.clone(c.bytes[:])
		for &b in bytes[c.size:] do b = ~b
		addresses := make([]opt.Datum_Address, len(c.addresses))
		for address, i in c.addresses[:] do addresses[i] = {u64(address.at), address.to, address.add}
		c.told = {bytes = bytes[:c.size], addresses = addresses}
	}
	return {all[:]}
}

// For an optimizer: what's at a symbol, if it's one of these and it's known, or a literal's. They have to stay where they are for as long as it asks.
constants_data :: proc(constants: ^Constants) -> opt.Data_At {
	return {proc(constants: rawptr, symbol: cstring) -> (is: opt.Datum, known: bool) {
		if text, literal := literal_text(string(symbol)); literal do return {literal = true, text = text}, true
		all := (^Constants)(constants).all
		i := slice.binary_search_by(all, string(symbol), proc(is: Named_Constant, symbol: string) -> slice.Ordering {
			return slice.cmp(string(is.name), symbol)
		}) or_return
		if !all[i].known do return
		return all[i].told, true
	}, constants}
}

// Whether something besides a module's functions refers to one of them. Nothing does to one of three, or to the compiler's helpers, so those go once nobody in
// the module needs them. It goes by the name, which stays the same when a module is made smaller.
needed :: proc(function: string) -> bool {
	name := read_name(function) or_return
	return mixed(name.hash) % 3 != 0
}

@(private = "file")
Section :: enum u16 {
	None,
	Rodata,
	Relro,
	Data,
	Symbols,
	Names,
	Relro_Addresses,
	Data_Addresses,
	No_Stack,
}

@(private = "file")
Object :: struct {
	contents:    [Section][dynamic]u8,
	symbols:     [dynamic]opt.Elf_Symbol,
	relocations: [Section][dynamic]opt.Elf_Relocation, // where an address goes in that one
	numbers:     map[string]u32, // of the symbols that have a name
	absolute:    u32, // the kind of relocation that an address is, on the machine it's for
}

// An object with these in it, for x86-64 or ARM64, and with symbols that look like some of them but are in writable data. The literals are there as the compiler
// writes them. It refers to each of `others` as well, so nobody who goes by it leaves those out. It's in `context.allocator`.
constants_object :: proc(constants: ^Constants, others: []cstring, arm64: bool) -> []u8 {
	SECTION :: 3 // Elf_Symbol.info
	o := Object{absolute = arm64 ? 257 : 1} // R_AARCH64_ABS64, R_X86_64_64
	append(&o.contents[.Names], 0)
	append(&o.symbols, opt.Elf_Symbol{}) // none, and then those two sections, which are the local ones
	for section in ([]Section{.Rodata, .Relro}) do append(&o.symbols, opt.Elf_Symbol{info = SECTION, section = u16(section)})

	for &c in constants.all do define(&o, string(c.name), len(c.addresses) == 0 ? .Rodata : .Relro, &c)
	// The world has something else at these than what's here, so whoever goes by this says something wrong.
	for name, i in TWIN_NAMES {
		is: Constant
		for like := i; !is.object || !is.known || is.size < size_of(Counted); like += TWIN_COUNT do is, _ = constant(fmt.caprintf("con_%d", like))
		define(&o, string(name), .Data, &is)
	}
	// At a literal's symbol is where its string is, and that comes right after, with its text elsewhere: src/backend_lab_small_elf.odin.
	for i in 0 ..< LITERAL_COUNT {
		name := fmt.aprintf("lab_str_%d", i)
		text, _ := literal_text(name)
		into, texts := &o.contents[.Relro], &o.contents[.Rodata]
		at := u64(len(into))
		number := symbol_of(&o, name)
		made := &o.symbols[number]
		made.section, made.value = u16(Section.Relro), at
		append(&o.relocations[.Relro], opt.Elf_Relocation{at, o.absolute, u32(Section.Relro), i64(at + 8)})
		append(&o.relocations[.Relro], opt.Elf_Relocation{at + 32, o.absolute, u32(Section.Rodata), i64(len(texts))})
		words := [5]u64{0, 1 | IMMORTAL << 32, 0, u64(len(text)), 0}
		append(into, ..mem.ptr_to_bytes(&words))
		append_text(texts, text)
	}
	for name in others do symbol_of(&o, string(name))
	return object_file(&o, arm64)
}

@(private = "file")
append_text :: proc(to: ^[dynamic]u8, text: string) {
	append(to, text)
	append(to, 0)
}

@(private = "file")
GLOBAL, OBJECT :: 1 << 4, 1 // Elf_Symbol.info

// The number of a symbol with this name, which is defined later, or nowhere here.
@(private = "file")
symbol_of :: proc(o: ^Object, name: string) -> u32 {
	if at, had := o.numbers[name]; had do return at
	at := u32(len(o.symbols))
	o.numbers[name] = at
	append(&o.symbols, opt.Elf_Symbol{name = u32(len(o.contents[.Names])), info = GLOBAL})
	append_text(&o.contents[.Names], name)
	return at
}

@(private = "file")
define :: proc(o: ^Object, name: string, section: Section, is: ^Constant) {
	into := &o.contents[section]
	at := u64(len(into))
	number := symbol_of(o, name)
	made := &o.symbols[number]
	made.section, made.value = u16(section), at
	if is.known do made.info, made.size = GLOBAL | OBJECT, u64(is.size)
	for address in is.addresses[:] {
		to := symbol_of(o, string(address.to))
		append(&o.relocations[section], opt.Elf_Relocation{at + u64(address.at), o.absolute, to, address.add})
	}
	append(into, ..is.bytes[:])
	pad(into)
}

// Up to where the next 8 bytes start.
@(private = "file")
pad :: proc(bytes: ^[dynamic]u8) {
	resize(bytes, mem.align_forward_int(len(bytes), 8))
}

// The bytes of the file, once everything is in it.
@(private = "file")
object_file :: proc(o: ^Object, arm64: bool) -> []u8 {
	@(static, rodata)
	NAMES := [Section]string {
		.None            = "",
		.Rodata          = ".rodata",
		.Relro           = ".data.rel.ro",
		.Data            = ".data",
		.Symbols         = ".symtab",
		.Names           = ".strtab",
		.Relro_Addresses = ".rela.data.rel.ro",
		.Data_Addresses  = ".rela.data",
		.No_Stack        = ".note.GNU-stack",
	}
	LOADED, WRITTEN :: opt.ELF_LOADED, opt.ELF_WRITTEN
	RELOCATION :: size_of(opt.Elf_Relocation)
	sections := [Section]opt.Elf_Section {
		.None            = {},
		.Rodata          = {kind = .Program_Bits, flags = LOADED, align = 8},
		.Relro           = {kind = .Program_Bits, flags = LOADED | WRITTEN, align = 8},
		.Data            = {kind = .Program_Bits, flags = LOADED | WRITTEN, align = 8},
		.Symbols         = {kind = .Symbols, link = u32(Section.Names), info = 3, align = 8, entry_size = size_of(opt.Elf_Symbol)},
		.Names           = {kind = .Strings, align = 1},
		.Relro_Addresses = {kind = .Relocations_With_Add, link = u32(Section.Symbols), info = u32(Section.Relro), align = 8, entry_size = RELOCATION},
		.Data_Addresses  = {kind = .Relocations_With_Add, link = u32(Section.Symbols), info = u32(Section.Data), align = 8, entry_size = RELOCATION},
		.No_Stack        = {kind = .Program_Bits, align = 1},
	}
	append(&o.contents[.Symbols], ..mem.slice_to_bytes(o.symbols[:]))
	append(&o.contents[.Relro_Addresses], ..mem.slice_to_bytes(o.relocations[.Relro][:]))
	append(&o.contents[.Data_Addresses], ..mem.slice_to_bytes(o.relocations[.Data][:]))
	for &s, i in sections {
		if i == .None do continue
		s.name = u32(len(o.contents[.Names]))
		append_text(&o.contents[.Names], NAMES[i])
	}
	out := make([dynamic]u8, size_of(opt.Elf_Header))
	for &s, i in sections {
		if i == .None do continue
		pad(&out)
		s.at, s.size = u64(len(out)), u64(len(o.contents[i]))
		append(&out, ..o.contents[i][:])
	}
	pad(&out)
	header := (^opt.Elf_Header)(raw_data(out))
	header^ = {
		magic         = {0x7f, 'E', 'L', 'F'},
		class         = 2, // for addresses of 8 bytes
		encoding      = 1, // the low byte comes first
		version       = 1,
		kind          = 1, // it's to be linked
		machine       = arm64 ? 183 : 62,
		file_version  = 1,
		sections      = u64(len(out)),
		size          = size_of(opt.Elf_Header),
		section_size  = size_of(opt.Elf_Section),
		section_count = len(Section),
		section_names = u16(Section.Names),
	}
	append(&out, ..mem.ptr_to_bytes(&sections))
	return out[:]
}
