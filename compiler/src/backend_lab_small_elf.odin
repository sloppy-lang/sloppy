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

lab_load_capture :: proc(text: ^[dynamic]u8, r: u8, offset: int) {
	if offset < 0 {
		if r >= 8 do append(text, 0x44)
		append(text, 0x0f,0xb6) // movzbl
	} else do append(text, r >= 8 ? 0x4c : 0x48, 0x8b)
	if abs(offset) < 128 do append(text, 0x47 | (r&7)<<3, u8(abs(offset)))
	else {
		d := u32le(abs(offset))
		append(text, 0x87 | (r&7)<<3)
		append(text, ..mem.ptr_to_bytes(&d))
	}
}

lab_small_object :: proc(m: Lab_Module, source: string, shim := Lab_Small_Import{}) -> []u8 {
	items := lab_small_items(m, source, shim)
	if items == nil do return nil
	return lab_adapter_object(items, m.data, nil)
}

lab_maker_object :: proc(makers: []Lab_Maker, updates: []Lab_Update = nil, walks: []Lab_Walk = nil, lifetimes: []Lab_Count_Entry = nil,
                          tags: []Lab_Tag_Load = nil, floats: []Lab_Float_Const = nil, stores: []Lab_Store_Entry = nil) -> []u8 {
	return lab_adapter_object(nil, nil, makers, updates = updates, walks = walks, lifetimes = lifetimes,
	                          tags = tags, floats = floats, stores = stores)
}

lab_stack_word :: proc(t: ^[dynamic]u8, r: u8, at: int, load: bool) {
	append(t, r < 8 ? 0x48 : 0x4c, load ? 0x8b : 0x89)
	if at < 128 do append(t, 0x44 | (r&7)<<3, 0x24, u8(at))
	else {
		d := u32le(at)
		append(t, 0x84 | (r&7)<<3, 0x24)
		append(t, ..mem.ptr_to_bytes(&d))
	}
}

lab_adapter_object :: proc(items: []Lab_Small_Item, literals: []Lab_Data, makers: []Lab_Maker, indirects: []string = nil, c_names: []string = nil,
                           callbacks: []Lab_Callback_Entry = nil, positions: []Lab_Position = nil, places: []string = nil, c_strings: []Lab_Data = nil,
                           indices: []string = nil, units: []Lab_Unit = nil, updates: []Lab_Update = nil, walks: []Lab_Walk = nil,
                           shares: []Lab_Share_Row = nil, lifetimes: []Lab_Count_Entry = nil, tags: []Lab_Tag_Load = nil,
                           floats: []Lab_Float_Const = nil, stores: []Lab_Store_Entry = nil) -> []u8 {
	TEXT :: 1
	RODATA :: 2
	DATA :: 3
	EH :: 4
	SYMTAB :: 5
	STRTAB :: 6
	// For AArch64 (another target's strict build) only data and the units' entries are written, which a strict build is all that asks for.
	arm := lab_target.arch == .AArch64
	assert(!arm || len(items) + len(indirects) + len(indices) + len(makers) + len(lifetimes) + len(callbacks) + len(updates) + len(walks) + len(tags) + len(floats) + len(stores) == 0)
	ABS64 := u32le(arm ? 257 : 1) // R_AARCH64_ABS64, R_X86_64_64
	PC32 :: 2
	PLT32 :: 4

	text, rodata: [dynamic]u8
	data: [dynamic]u64le
	code_relocs, data_relocs, eh_relocs: [dynamic]Lab_ELF_Rela
	names := make([dynamic]u8, 1)
	symbols := make([dynamic]Lab_ELF_Symbol, 1)
	for section in TEXT ..= DATA do append(&symbols, Lab_ELF_Symbol{info = 3, section = u16le(section)})
	first_global := u32le(len(symbols))
	externals: map[string]u32le
	// A maker can already have a relocation to this drop. Define the same
	// symbol in place, so either order gives C and native callers one PC.
	publish :: proc(symbols: ^[dynamic]Lab_ELF_Symbol, names: ^[dynamic]u8, externals: ^map[string]u32le, name: string, start, size: int) {
		index, found := externals^[name]
		if !found {
			index = u32le(len(symbols^))
			externals^[name] = index
			append(symbols, Lab_ELF_Symbol{name = lab_elf_string(names, name)})
		}
		s := &symbols^[index]
		assert(s.section == 0)
		s.info, s.other, s.section, s.value, s.size = 0x12, 2, TEXT, u64le(start), u64le(size)
	}

	// CIE: "zR", code alignment 1, data alignment -8, return register
	// RIP, PC-relative sdata4. CFA = rsp+8; RIP saved at CFA-8.
	eh: [dynamic]u8
	if !arm do append(&eh,
		20,0,0,0, 0,0,0,0, 1,'z','R',0, 1,0x78,16,1,
		0x1b, 0x0c,7,8, 0x90,1, 0,0,
	)
	for item in items {
		start := len(text)
		sym := len(symbols)
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, item.name), info = 0x10,
		                               section = TEXT, value = u64le(start)})
		if item.kind == .Field {
			// mov disp8(%rdi), %rax; ret. All six slots fit a signed byte.
			append(&text, 0x48, 0x8b, 0x47, u8(item.offset), 0xc3)
			continue
		}
		target, known := externals[item.target]
		if !known {
			target = u32le(len(symbols))
			externals[item.target] = target
			append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, item.target), info = 0x10})
		}
		if item.kind == .Constructor {
			// xor each unused SysV argument register with itself. Writing
			// edi, esi, edx, ecx, r8d or r9d clears the full pointer.
			clear_reg := []string{"\x31\xff", "\x31\xf6", "\x31\xd2", "\x31\xc9", "\x45\x31\xc0", "\x45\x31\xc9"}
			for code in clear_reg[item.arity:] do append(&text, ..transmute([]u8)code)
		}
		if item.kind == .Frame {
			if item.location != "" {
				append(&text, 0x48, 0x8d, 0x35) // lea location(%rip), %rsi
				at := lab_elf_string(&rodata, item.location)
				append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PC32, RODATA, i64le(at)-4})
				append(&text, 0,0,0,0)
			}
			// FDE starts at push, after any lea. CFA offset becomes 16
			// after push (+1), then 8 after call and pop (+6).
			append(&eh_relocs, Lab_ELF_Rela{u64le(len(eh)+8), PC32, TEXT, i64le(len(text))})
			back := u32le(len(eh)+4)
			append(&eh, 20,0,0,0)
			append(&eh, ..mem.ptr_to_bytes(&back))
			append(&eh, 0,0,0,0, 8,0,0,0, 0, 0x41,0x0e,16, 0x46,0x0e,8, 0)
			append(&text, 0x50, 0xe8) // push %rax; call
		} else {
			append(&text, 0xe9) // jmp
		}
		append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PLT32, target, -4})
		append(&text, 0,0,0,0)
		if item.kind == .Frame {
			append(&text, 0x59, 0xc3) // pop %rcx; ret
			symbols[sym].info = 0x12 // STB_GLOBAL | STT_FUNC
			symbols[sym].size = u64le(len(text)-start)
		}
	}
	if len(makers) > 0 {
		// A constructor loads its own prefix and drop, then tail-jumps to
		// the shared allocation sequence for that layout and arity.
		// No new frame, extra retain or lookup in an application table.
		alloc := u32le(len(symbols))
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, "sl_alloc"), info = 0x10})
		Layout :: struct {words, size: int, offsets: [LAB_MAX_ENTRY]i16, options: u16}
		bodies: map[Layout]int
		for maker in makers {
			if maker.kind == .StaticBool {
				publish(&symbols, &names, &externals, maker.symbol, len(text), 6)
				if maker.alias != "" do publish(&symbols, &names, &externals, maker.alias, len(text), 6)
				append(&text, 0xb8,u8(maker.count),0,0,0,0xc3) // mov $0/1,%eax; ret
				continue
			}
			if maker.kind == .ListDrop || maker.kind == .StaticAddress || maker.kind == .WireForward {
				target, found := externals[maker.entry]
				if !found {
					target = u32le(len(symbols))
					externals[maker.entry] = target
					append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, maker.entry), info = 0x10})
				}
				if maker.kind == .StaticAddress {
					// The split data definition is hidden and has process lifetime.
					// lea object(%rip), %rax; ret. No allocation or retain.
					publish(&symbols, &names, &externals, maker.symbol, len(text), 8)
					if maker.alias != "" do publish(&symbols, &names, &externals, maker.alias, len(text), 8)
					append(&code_relocs, Lab_ELF_Rela{u64le(len(text)+3), PC32, target, -4})
					append(&text, 0x48,0x8d,0x05,0,0,0,0,0xc3)
					continue
				}
				publish(&symbols, &names, &externals, maker.symbol, len(text), 5)
				if maker.alias != "" do publish(&symbols, &names, &externals, maker.alias, len(text), 5)
				append(&code_relocs, Lab_ELF_Rela{u64le(len(text)+1), PLT32, target, -4})
				append(&text, 0xe9,0,0,0,0)
				continue
			}
			if maker.kind == .ListNew || maker.kind == .ListPush || maker.kind == .ListCopy {
				start := len(text)
				// Load the item width and concrete drop into the shared
				// runtime's arguments, then tail-jump. The original symbol
				// keeps the C caller's ABI and hidden identity.
				// Push already has the exact register class and width.
				if maker.kind != .ListPush {
					imm := u32le(maker.layout.item_size)
					append(&text, 0xbe) // mov item_size,%esi
					append(&text, ..mem.ptr_to_bytes(&imm))
					if maker.drop == "" {
						append(&text, 0x31,0xd2) // xor %edx,%edx
					} else {
						index, found := externals[maker.drop]
						if !found {
							index = u32le(len(symbols))
							externals[maker.drop] = index
							append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, maker.drop), info = 0x10})
						}
						append(&text, 0x48,0x8d,0x15) // lea drop(%rip),%rdx
						append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PC32, index, -4})
						append(&text, 0,0,0,0)
					}
					if maker.kind == .ListCopy {
						if maker.retains do append(&text, 0xb9,1,0,0,0) // mov $1,%ecx
						else do append(&text, 0x31,0xc9) // xor %ecx,%ecx
					}
				}
				target, found := externals[maker.entry]
				if !found {
					target = u32le(len(symbols))
					externals[maker.entry] = target
					append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, maker.entry), info = 0x10})
				}
				append(&text, 0xe9)
				append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PLT32, target, -4})
				append(&text, 0,0,0,0)
				publish(&symbols, &names, &externals, maker.symbol, start, len(text)-start)
				continue
			}
			if maker.kind == .Held || maker.kind == .Empty || maker.kind == .List || maker.kind == .ListBuiltin || maker.kind == .Variant && maker.entry != "" {
				start := len(text)
				drop_reg := 1
				if maker.kind == .List || maker.kind == .ListBuiltin {
					// After the transferred items, the last register holds the concrete drop.
					drop_reg = maker.count
				} else {
					if maker.kind == .Empty do append(&text, 0x31,0xff) // xor edi,edi
					if maker.kind == .Variant {
						tag := u32le(maker.tag)
						append(&text, 0xb9) // mov tag,ecx
						append(&text, ..mem.ptr_to_bytes(&tag))
					}
					append(&text, 0xba) // mov size or member,edx
					value := u32le(maker.kind == .Variant ? maker.size : maker.count)
					append(&text, ..mem.ptr_to_bytes(&value))
				}
				for name, i in ([2]string{maker.drop, maker.entry}) {
					if i == 0 && name == "" {
						if maker.kind == .ListBuiltin do continue // push has no drop operand
						append(&text, 0x31,0xf6) // xor esi,esi
						continue
					}
					index, found := externals[name]
					if !found {
						index = u32le(len(symbols))
						externals[name] = index
						append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, name), info = 0x10})
					}
					if i == 0 {
						regs := [6]u8{7,6,2,1,8,9} // rdi rsi rdx rcx r8 r9
						reg := regs[drop_reg]
						append(&text, 0x48 | (reg>>3)<<2,0x8d,0x05 | (reg&7)<<3)
					} else do append(&text, 0xe9) // jmp helper
					append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), i == 0 ? PC32 : PLT32, index, -4})
					append(&text, 0,0,0,0)
				}
				if maker.kind == .ListBuiltin {
					publish(&symbols, &names, &externals, maker.symbol, start, len(text)-start)
					if maker.alias != "" do publish(&symbols, &names, &externals, maker.alias, start, len(text)-start)
				} else {
					append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, maker.symbol), info = 0x12,
					                               section = TEXT, value = u64le(start), size = u64le(len(text)-start)})
				}
				continue
			}
			n := maker.count
			prefix := maker.kind == .Record ? 0 : 1
			words := prefix + n
			key := Layout{words, maker.size, maker.offsets, maker.options}
			if key not_in bodies {
				body := len(text)
				bodies[key] = body
				// Spill only registers. Stack arguments follow the return
				// address and survive sl_alloc. Keep rsp aligned at the call.
				regs := min(n, 6)
				frame := u8(8 + 16*((regs+prefix)/2))
				append(&text, 0x48,0x83,0xec,frame) // sub $frame,%rsp (aligned at call)
				if prefix != 0 do append(&text, 0x4c,0x89,0x14,0x24) // save entry or tag %r10
				// Save rdi, rsi, rdx, rcx, r8 and r9 as needed.
				for i in 0..<regs {
					reg := [6]u8{7,6,2,1,0,1}
					append(&text, i < 4 ? 0x48 : 0x4c, 0x89, 0x44 | reg[i]<<3, 0x24, u8(8*(i+prefix)))
				}
				// A record ends with the aligned word containing its last
				// field, even for a run of adjacent booleans.
				bytes := 16+words*8
				if maker.size != 0 do bytes = maker.size
				append(&text, 0x4c,0x89,0xde, 0xbf,u8(bytes),0,0,0, 0xe8) // sl_alloc(size, %r11)
				append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PLT32, alloc, -4})
				append(&text, 0,0,0,0)
				for i in 0..<words {
					src, dst := i*8, 16+i*8
					if i >= regs+prefix do src = int(frame)+8+(i-regs-prefix)*8
					if maker.size != 0 && i >= prefix do dst = int(maker.offsets[i-prefix])
					// mov src(%rsp),%rdx; mov %rdx (or %dl),dst(%rax)
					if src < 128 do append(&text, 0x48,0x8b,0x54,0x24,u8(src))
					else do append(&text, 0x48,0x8b,0x94,0x24,u8(src),0,0,0)
					if i >= prefix && maker.options & (1 << uint(i-prefix)) != 0 {
						// test %rdx,%rdx; sete tag(%rax). Store the original
						// pointer (including null) in the following word.
						append(&text, 0x48,0x85,0xd2,0x0f,0x94)
						if dst < 128 do append(&text, 0x40,u8(dst))
						else do append(&text, 0x80,u8(dst),0,0,0)
						dst += 8
					}
					if dst < 0 do append(&text, 0x88)
					else do append(&text, 0x48,0x89)
					if abs(dst) < 128 do append(&text, 0x50,u8(abs(dst)))
					else do append(&text, 0x90,u8(abs(dst)),0,0,0)
				}
				append(&text, 0x48,0x83,0xc4,frame, 0xc3)
				// Same CIE as the entry frames. Advance over sub and add;
				// at the call, the return address is frame bytes above rsp.
				assert(len(text)-body <= 255)
				size := u8(len(text)-body)
				append(&eh_relocs, Lab_ELF_Rela{u64le(len(eh)+8), PC32, TEXT, i64le(body)})
				back := u32le(len(eh)+4)
				append(&eh, 20,0,0,0)
				append(&eh, ..mem.ptr_to_bytes(&back))
				append(&eh, 0,0,0,0, size,0,0,0, 0, 0x44,0x0e,frame+8, 0x02,size-5,0x0e,8)
			}
			start := len(text)
			for name, i in ([2]string{maker.entry, maker.drop}) {
				if i == 0 && maker.kind != .Closure {
					// The word contains the tag byte followed by zero padding.
					if maker.kind == .Ok do append(&text, 0x45,0x31,0xd2) // xor %r10d,%r10d
					if maker.kind == .Err do append(&text, 0x41,0xba,1,0,0,0) // mov $1,%r10d
					if maker.kind == .Variant {
						tag := u32le(maker.tag)
						append(&text, 0x41,0xba)
						append(&text, ..mem.ptr_to_bytes(&tag))
					}
					continue
				}
				if i == 1 && name == "" {
					append(&text, 0x45,0x31,0xdb) // xor %r11d,%r11d: uncounted payload
					continue
				}
				index, found := externals[name]
				if !found {
					index = u32le(len(symbols))
					externals[name] = index
					append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, name), info = 0x10})
				}
				append(&text, 0x4c,0x8d,u8(0x15+8*i)) // lea symbol(%rip), %r10 or %r11
				append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PC32, index, -4})
				append(&text, 0,0,0,0)
			}
			append(&text, 0xe9)
			delta := i32le(bodies[key] - (len(text)+4))
			append(&text, ..mem.ptr_to_bytes(&delta))
			append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, maker.symbol), info = 0x12,
			                               section = TEXT, value = u64le(start), size = u64le(len(text)-start)})
		}
	}
	for walk in walks {
		start := len(text)
		// Each live bit is one child, in visit order. Only a multi-child
		// walk needs to keep the parent across calls. Tail-call the last.
		mask := walk.mask
		if mask == 0 do append(&text, 0xc3) // distinct no-op drop
		tagged := walk.tagged
		framed := mask & (mask-1) != 0
		if framed do append(&text, 0x53, 0x48,0x89,0xfb) // push %rbx; mov %rdi,%rbx
		for i := 0; mask != 0; i += 1 {
			bit := u64(1) << uint(i)
			if mask & bit == 0 do continue
			mask &~= bit
			// Read just this child after all earlier releases. A tagged
			// field passes its address instead, never an inactive payload.
			target := walk.release ? "lab_release" : "sl_share_add"
			op := u8(0x8b) // mov offset(%rbx or %rdi),%rdi
			if len(tagged) > 0 && tagged[0].word == i {
				target, op = walk.release ? "fn_0_drop_tagged" : "fn_0_share_tagged", 0x8d // lea
				plan := u32le(tagged[0].plan)
				append(&text, 0xbe) // mov plan,%esi
				append(&text, ..mem.ptr_to_bytes(&plan))
				tagged = tagged[1:]
			}
			index, found := externals[target]
			if !found {
				index = u32le(len(symbols))
				externals[target] = index
				append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, target), info = 0x10})
			}
			base := framed ? u8(3) : u8(7)
			if i < 16 {
				append(&text, 0x48,op,0x78 | base,u8(8*i))
			} else {
				offset := u32le(8*i)
				append(&text, 0x48,op,0xb8 | base)
				append(&text, ..mem.ptr_to_bytes(&offset))
			}
			if mask == 0 && framed do append(&text, 0x5b) // pop %rbx
			append(&text, mask == 0 ? 0xe9 : 0xe8)
			append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PLT32, index, -4})
			append(&text, 0,0,0,0)
		}
		if framed {
			// After push: CFA = rsp+16, rbx at CFA-16. Restore both
			// after pop. A dense walk can exceed 255 bytes.
			size := u32le(len(text)-start)
			advance := u16le(size-6)
			append(&eh_relocs, Lab_ELF_Rela{u64le(len(eh)+8), PC32, TEXT, i64le(start)})
			back := u32le(len(eh)+4)
			append(&eh, 28,0,0,0)
			append(&eh, ..mem.ptr_to_bytes(&back))
			append(&eh, 0,0,0,0)
			append(&eh, ..mem.ptr_to_bytes(&size))
			append(&eh, 0, 0x41,0x0e,16,0x83,2, 0x03)
			append(&eh, ..mem.ptr_to_bytes(&advance))
			append(&eh, 0x0e,8,0xc3, 0,0,0,0)
		}
		assert(len(tagged) == 0)
		publish(&symbols, &names, &externals, walk.name, start, len(text)-start)
	}
	for update in updates {
		// Keep base and replacements in their incoming argument registers.
		// Append the plan in rdx/rcx/r8 and the drop in rcx/r8/r9.
		i := update.count-1
		start := len(text)
		mov := [3]string{"\x48\xba", "\x48\xb9", "\x49\xb8"}
		lea := [3]string{"\x48\x8d\x0d", "\x4c\x8d\x05", "\x4c\x8d\x0d"}
		helpers := [3]string{"fn_0_with1", "fn_0_with2", "fn_0_with3"}
		if update.guarded do helpers = {"fn_0_guarded1", "fn_0_guarded2", "fn_0_guarded3"}
		append(&text, mov[i])
		plan := u64le(update.plan)
		append(&text, ..mem.ptr_to_bytes(&plan))
		for name, j in ([2]string{update.drop, helpers[i]}) {
			index, found := externals[name]
			if !found {
				index = u32le(len(symbols))
				externals[name] = index
				append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, name), info = 0x10})
			}
			if j == 0 do append(&text, lea[i])
			else do append(&text, 0xe9)
			append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), j == 0 ? PC32 : PLT32, index, -4})
			append(&text, 0,0,0,0)
		}
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, update.symbol), info = 0x12, other = 2,
		                               section = TEXT, value = u64le(start), size = u64le(len(text)-start)})
	}
	for tag in tags {
		start := len(text)
		// Sign-extend the stored int32_t tag into the int64_t result.
		assert(tag.offset == 16 || tag.offset == 24)
		append(&text, 0x48, 0x63, 0x47, u8(tag.offset), 0xc3)
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, tag.symbol), info = 0x12, other = 2,
		                               section = TEXT, value = u64le(start), size = u64le(len(text)-start)})
	}
	for f in floats {
		start := len(text)
		append(&text, 0x48, 0xb8) // movabs bits, %rax
		bits := u64le(f.bits)
		append(&text, ..mem.ptr_to_bytes(&bits))
		append(&text, 0xc3)
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, f.symbol), info = 0x12, other = 2,
		                               section = TEXT, value = u64le(start), size = u64le(len(text)-start)})
	}
	for store in stores {
		start := len(text)
		append(&text, 0xb9) // mov offset,%ecx
		offset := u32le(store.offset)
		append(&text, ..mem.ptr_to_bytes(&offset))
		append(&text, 0x4c, 0x8d, 0x05) // lea location(%rip), %r8
		at := lab_elf_string(&rodata, store.location)
		append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PC32, RODATA, i64le(at)-4})
		append(&text, 0, 0, 0, 0)
		helper := lab_elf_external(&symbols, &names, &externals, store.subtract ? "lab_store_sub" : "lab_store_add")
		append(&text, 0xe9) // jmp helper
		append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PLT32, helper, -4})
		append(&text, 0, 0, 0, 0)
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, store.symbol), info = 0x12, other = 2,
		                               section = TEXT, value = u64le(start), size = u64le(len(text)-start)})
	}
	jumps := len(text)
	if len(indirects) > 0 {
		// Self is already in %rdi. All symbols can share jmp *16(%rdi)
		// without disturbing the argument registers, stack or return PC.
		start := len(text)
		append(&text, 0xff,0x67,0x10)
		for name in indirects {
			append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, name), info = 0x12,
			                               section = TEXT, value = u64le(start), size = 3})
		}
	}
	if len(indices) > 0 {
		// The runtime is shared across programs. Supply this program's
		// table in the fourth register, preserving list, index and site.
		start := len(text)
		id := u32le(len(symbols))
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, "fn_0_lab_places"), info = 0x10},
		                 Lab_ELF_Symbol{name = lab_elf_string(&names, "fn_0_list_index"), info = 0x10})
		append(&text, 0x48,0x8d,0x0d,0,0,0,0, 0xe9,0,0,0,0) // lea places(%rip), %rcx; jmp
		append(&code_relocs, Lab_ELF_Rela{u64le(start+3), PC32, id, -4},
		                     Lab_ELF_Rela{u64le(start+8), PLT32, id+1, -4})
		for name in indices {
			append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, name), info = 0x12, other = 2,
			                               section = TEXT, value = u64le(start), size = 12})
		}
	}
	if len(text) > jumps {
		// The CIE's initial rules apply throughout both tail jumps.
		append(&eh_relocs, Lab_ELF_Rela{u64le(len(eh)+8), PC32, TEXT, i64le(jumps)})
		back := u32le(len(eh)+4)
		append(&eh, 20,0,0,0)
		append(&eh, ..mem.ptr_to_bytes(&back))
		append(&eh, 0,0,0,0, u8(len(text)-jumps),0,0,0, 0,0,0,0,0,0,0,0)
	}
	for cb in callbacks {
		start := len(text)
		reg := [6]u8{7,6,2,1,8,9} // rdi rsi rdx rcx r8 r9
		framed := cb.unit || cb.u32 || cb.option
		total := cb.count + cb.args
		// A single capture replaces self in place, even with stack
		// arguments, as long as the wrapper can tail-jump.
		wide := (cb.args > 5 || total > 6) && (cb.count != 1 || framed)
		frame := 0
		if wide {
			// Spill above the outgoing area only via the original caller's
			// frame. Finish all stack transfers before moving registers.
			frame = max(0, total-6)/2*16+8
			assert(frame+8 < 128 && total <= LAB_MAX_ENTRY)
			append(&text, 0x48,0x83,0xec,u8(frame))
			for i in 6..<total {
				src := 1+i-cb.count
				r := u8(0)
				if i < cb.count do lab_load_capture(&text, r, cb.offsets[i])
				else if src < 6 do r = reg[src]
				else do lab_stack_word(&text, r, frame+8+8*(src-6), true)
				lab_stack_word(&text, r, 8*(i-6), false)
			}
		}
		// Slide transferred registers in the direction preserving overlap.
		if cb.count != 1 {
			count := min(cb.args, max(0, 6-cb.count))
			for j in 0..<count {
				i := cb.count == 0 ? j : count-1-j
				if i == 5 {
					lab_stack_word(&text, reg[5], frame+8, true)
					continue
				}
				src, dst := reg[i+1], reg[i+cb.count]
				append(&text, 0x48 | (src>>3)<<2 | dst>>3, 0x89, 0xc0 | (src&7)<<3 | (dst&7))
			}
		}
		// Load rdi last: it still addresses the environment.
		for i := min(6, cb.count)-1; i >= 0; i -= 1 do lab_load_capture(&text, reg[i], cb.offsets[i])
		after_push := u8(len(text)-start+1)
		if wide do append(&text, 0xe8)
		else if framed {
			append(&text, 0x50,0xe8) // push rax for alignment; call
		} else do append(&text, 0xe9) // tail jump, no new frame
		target := u32le(len(symbols))
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, cb.target), info = 0x10})
		append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PLT32, target, -4})
		append(&text, 0,0,0,0)
		if wide || framed {
			if !wide do append(&text, 0x59) // pop rcx
			if cb.option {
				// Return the original pointer in rdx and the None tag in
				// rax. No retain: the IR transfers its reference to Some.
				append(&text, 0x48,0x89,0xc2, 0x31,0xc0, 0x48,0x85,0xd2, 0x0f,0x94,0xc0)
			} else if cb.unit do append(&text, 0x0f,0xb6,0xc0) // movzbl %al, %eax
			else if cb.u32 do append(&text, 0x89,0xc0) // mov %eax, %eax
			if wide do append(&text, 0x48,0x83,0xc4,u8(frame))
			append(&text, 0xc3)
		}
		assert(len(text)-start < 256)
		size := u8(len(text)-start)
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, cb.name), info = 0x12, other = 2,
		                               section = TEXT, value = u64le(start), size = u64le(size)})
		append(&eh_relocs, Lab_ELF_Rela{u64le(len(eh)+8), PC32, TEXT, i64le(start)})
		back := u32le(len(eh)+4)
		append(&eh, 20,0,0,0)
		append(&eh, ..mem.ptr_to_bytes(&back))
		append(&eh, 0,0,0,0, size,0,0,0, 0)
		if wide {
			// Four-byte sub, then restore just before ret. advance_loc1
			// keeps the FDE exactly 24 bytes for both short and long moves.
			append(&eh, 0x44,0x0e,u8(frame+8), 0x02,size-5,0x0e,8)
		} else if framed {
			// The push follows any capture loads and register moves.
			append(&eh, 0x02,after_push,0x0e,16, 0x46,0x0e,8)
		} else do append(&eh, 0,0,0,0,0,0,0)
	}
	// Named C arrays have distinct addresses. The IR table instead holds
	// pointers, made read-only after relocation like the split C original.
	for pos in positions {
		at := lab_elf_string(&rodata, pos.text)
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, pos.name), info = 0x11, other = 2,
		                               section = RODATA, value = u64le(at), size = u64le(len(pos.text)+1)})
	}
	if len(places) > 0 {
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, "fn_0_lab_places"), info = 0x11, other = 2,
		                               section = DATA, value = u64le(len(data)*8), size = u64le(len(places)*8)})
		for place in places {
			append(&data_relocs, Lab_ELF_Rela{u64le(len(data)*8), ABS64, RODATA, i64le(len(rodata))})
			append(&data, 0)
			lab_elf_string(&rodata, place)
		}
	}
	assert(len(c_names) == 0 || len(c_names) == len(literals))
	for d, i in literals {
		// Each global points to its adjacent immortal SlString. The byte
		// count excludes the trailing zero but includes any embedded ones.
		at := len(data)*8
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, d.symbol), info = 0x10,
		                               section = DATA, value = u64le(at)})
		if len(c_names) > 0 {
			// C references the SlString itself, IR reads its pointer. Match
			// the two hidden object definitions from the split C translation.
			pointer := &symbols[len(symbols)-1]
			pointer.info, pointer.other, pointer.size = 0x11, 2, 8
			append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, c_names[i]), info = 0x11,
			                               other = 2, section = DATA, value = u64le(at+8), size = 32})
		}
		append(&data_relocs, Lab_ELF_Rela{u64le(at), ABS64, DATA, i64le(at+8)},
		                     Lab_ELF_Rela{u64le(at+32), ABS64, RODATA, i64le(len(rodata))})
		append(&data, 0, 1 | (2<<32), 0, u64le(len(d.bytes)), 0)
		lab_elf_string(&rodata, string(d.bytes))
	}

	// A C-only SlString needs the same immortal header and terminated
	// byte sequence but no adjacent pointer or extra exported name.
	for d in c_strings {
		at := len(data)*8
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, d.symbol), info = 0x11, other = 2,
		                               section = DATA, value = u64le(at), size = 32})
		append(&data_relocs, Lab_ELF_Rela{u64le(at+24), ABS64, RODATA, i64le(len(rodata))})
		append(&data, 1 | (2<<32), 0, u64le(len(d.bytes)), 0)
		lab_elf_string(&rodata, string(d.bytes))
	}

	for unit in units {
		at := len(data)*8
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, unit.name), info = 0x11, other = 2,
		                               section = DATA, value = u64le(at), size = 24})
		append(&data, 1 | (2<<32), 0, u64le(unit.tag))
		if unit.entry == "" do continue
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, unit.entry), info = 0x12, other = 2,
		                               section = TEXT, value = u64le(len(text)), size = arm ? 12 : 8})
		if arm {
			// adrp x0, unit; add x0, x0, :lo12:unit; ret
			append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), 275, DATA, i64le(at)}, Lab_ELF_Rela{u64le(len(text)+4), 277, DATA, i64le(at)})
			append(&text, 0x00,0x00,0x00,0x90, 0x00,0x00,0x00,0x91, 0xc0,0x03,0x5f,0xd6)
			continue
		}
		append(&code_relocs, Lab_ELF_Rela{u64le(len(text)+3), PC32, DATA, i64le(at-4)})
		append(&text, 0x48,0x8d,0x05,0,0,0,0,0xc3) // lea unit(%rip), %rax; ret
	}

	// One implementation per active-tag set and operation. Unlike drop
	// addresses, these internal helper addresses are never type identities.
	if len(lifetimes) != 0 {
		ops := [2]string{"lab_release", "lab_retain"}
		for op, i in ops {
			target := u32le(len(symbols))
			append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, op), info = 0x10})
			bodies: [4]Lab_ELF_Symbol
			for life in lifetimes {
				if life.retain != (i == 1) do continue
				sym := &bodies[life.tags]
				if sym.size == 0 {
					// cmp dil, tag; jne (or ja for both) skip; mov rsi,rdi;
					// jmp lab_{release,retain}; skip: ret. Ignore tag padding.
					start := len(text)
					append(&text, 0x40,0x80,0xff, life.tags == 1 ? 0 : 1, life.tags == 3 ? 0x77 : 0x75, 8)
					append(&text, 0x48,0x89,0xf7,0xe9)
					append(&code_relocs, Lab_ELF_Rela{u64le(len(text)), PLT32, target, -4})
					append(&text, 0,0,0,0,0xc3)
					sym^ = {info = 0x12, other = 2, section = TEXT, value = u64le(start), size = u64le(len(text)-start)}
				}
				sym.name = lab_elf_string(&names, life.name)
				append(&symbols, sym^)
			}
		}
	}

	// In a separate object both C and native callbacks are external. Keep
	// one row per drop, including refusals, in the generator's original order.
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
		{name = lab_elf_string(&names, ".text"), kind = 1, flags = 6, alignment = 4},
		{name = lab_elf_string(&names, ".rodata"), kind = 1, flags = 2, alignment = 1},
		{name = lab_elf_string(&names, ".data.rel.ro"), kind = 1, flags = 3, alignment = 8},
		{name = lab_elf_string(&names, ".eh_frame"), kind = 0x70000001, flags = 2, alignment = 8},
		{name = lab_elf_string(&names, ".symtab"), kind = 2, link = STRTAB, info = first_global, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".strtab"), kind = 3, alignment = 1},
		{name = lab_elf_string(&names, ".rela.text"), kind = 4, flags = 64, link = SYMTAB, info = TEXT, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".rela.data.rel.ro"), kind = 4, flags = 64, link = SYMTAB, info = DATA, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".rela.eh_frame"), kind = 4, flags = 64, link = SYMTAB, info = EH, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".note.GNU-stack"), kind = 1, alignment = 1},
	}
	contents := [len(sections)][]u8{
		nil, text[:], rodata[:], mem.slice_to_bytes(data[:]), eh[:],
		mem.slice_to_bytes(symbols[:]), names[:], mem.slice_to_bytes(code_relocs[:]),
		mem.slice_to_bytes(data_relocs[:]), mem.slice_to_bytes(eh_relocs[:]), nil,
	}
	return lab_elf_object(sections[:], contents[:], STRTAB)
}

// Give every nominal accessor its own symbol, sharing only the bytes.
lab_fields_elf :: proc(loads: []Lab_Field_Load, refs: []Lab_Variant_Ref) -> []u8 {
	text: [dynamic]u8
	names := make([dynamic]u8, 1)
	symbols := make([dynamic]Lab_ELF_Symbol, 1)
	Body :: struct {offset: int, boolean, exchange: bool}
	address :: proc(text: ^[dynamic]u8, reg: u8, offset: int) {
		if offset <= 127 {
			append(text, 0x47 | reg<<3, u8(offset))
		} else {
			disp := u32le(offset)
			append(text, 0x87 | reg<<3)
			append(text, ..mem.ptr_to_bytes(&disp))
		}
	}
	bodies: map[Body]Lab_ELF_Symbol
	for load in loads {
		key := Body{load.offset, load.boolean, load.exchange}
		sym, found := bodies[key]
		if !found {
			start := len(text)
			// SysV: p in rdi, word in rax or zero-extended _Bool in eax.
			if load.boolean do append(&text, 0x0f, 0xb6) // movzbl
			else do append(&text, 0x48, 0x8b) // movq
			address(&text, 0, load.offset)
			if load.exchange {
				// As in C, two ordinary memory operations, not a locked xchg.
				if load.boolean do append(&text, 0x40, 0x88) // movb %sil
				else do append(&text, 0x48, 0x89) // movq %rsi
				address(&text, 6, load.offset)
			}
			append(&text, 0xc3) // ret
			sym = {info = 0x12, section = 1, value = u64le(start), size = u64le(len(text)-start)}
			bodies[key] = sym
		}
		sym.name = lab_elf_string(&names, load.symbol)
		append(&symbols, sym)
	}
	// A variant projection owns its result. Pass the pointer directly to
	// the runtime retain-and-return helper without creating a stack frame.
	relocs: [dynamic]Lab_ELF_Rela
	if len(refs) > 0 {
		target := u32le(len(symbols))
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, "lab_ref_get_obj"), info = 0x10})
		Projection :: struct {offset: int, optional, nullable_base, raw: bool}
		retained: map[Projection]Lab_ELF_Symbol
		for ref in refs {
			key := Projection{ref.offset, ref.optional, ref.nullable_base, ref.raw}
			sym, found := retained[key]
			if !found {
				start := len(text)
				if ref.nullable_base {
					append(&text, 0x48,0x85,0xff, 0x75,3, 0x31,0xc0,0xc3) // non-null skips return NULL
				}
				if ref.optional {
					append(&text, 0x80)
					address(&text, 7, ref.offset-8) // cmpb $0,tag(%rdi)
					append(&text, 0, 0x74,3, 0x31,0xc0,0xc3) // je present; xor eax,eax; ret
				}
				if ref.raw {
					append(&text, 0x48, 0x8b)
					address(&text, 0, ref.offset) // mov disp(%rdi), %rax
					append(&text, 0xc3)
				} else {
					append(&text, 0x48, 0x8b)
					address(&text, 7, ref.offset) // mov disp(%rdi), %rdi
					append(&text, 0xe9)
					append(&relocs, Lab_ELF_Rela{u64le(len(text)), 4, target, -4}) // R_X86_64_PLT32
					append(&text, 0,0,0,0)
				}
				sym = {info = 0x12, section = 1, value = u64le(start), size = u64le(len(text)-start)}
				retained[key] = sym
			}
			sym.name = lab_elf_string(&names, ref.symbol)
			append(&symbols, sym)
		}
	}
	sections := [?]Lab_ELF_Section{
		{},
		{name = lab_elf_string(&names, ".text"), kind = 1, flags = 6, alignment = 4},
		{name = lab_elf_string(&names, ".symtab"), kind = 2, link = 3, info = 1, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".strtab"), kind = 3, alignment = 1},
		{name = lab_elf_string(&names, ".note.GNU-stack"), kind = 1, alignment = 1},
		{name = lab_elf_string(&names, ".rela.text"), kind = 4, flags = 64, link = 2, info = 1, alignment = 8, entsize = 24},
	}
	contents := [len(sections)][]u8{nil, text[:], mem.slice_to_bytes(symbols[:]), names[:], nil, mem.slice_to_bytes(relocs[:])}
	return lab_elf_object(sections[:], contents[:], 3)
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

// What gdb runs when it loads a strict `-g` program, as stock's C has it (`write_debug_script`): a `.debug_gdb_scripts` section with one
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
