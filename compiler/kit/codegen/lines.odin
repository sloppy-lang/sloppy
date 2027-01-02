package codegen

import "core:encoding/varint"
import "core:sys/posix"
import "../elf"

// DWARF 4. Line zero is for functions that didn't come from source.
Row :: struct {offset, line: u32}
Lines :: struct {
	file, name: cstring,
	rows: []Row,
}

Debug_Tables :: struct {
	info, line: [dynamic]u8,
	info_refs, line_refs: [dynamic]elf.Rela,
}

// DW_TAG_compile_unit: producer, language, name, stmt_list, comp_dir,
// low_pc, high_pc. Its children are DW_TAG_subprogram: name, low_pc, size.
ABBREVIATIONS :: "\x01\x11\x01\x25\x08\x13\x05\x03\x08\x10\x17\x1b\x08\x11\x01\x12\x07\x00\x00" +
                 "\x02\x2e\x00\x03\x08\x11\x01\x12\x06\x00\x00\x00"

uleb :: proc(out: ^[dynamic]u8, v: int) {
	buf: [10]u8
	n, _ := varint.encode_uleb128(buf[:], u128(v))
	append(out, ..buf[:n])
}

line_table :: proc(o: ^Object) -> (d: Debug_Tables) {
	numbers: map[string]int
	files: [dynamic]string
	for f in o.lines {
		if f.file == nil || string(f.file) in numbers do continue
		append(&files, string(f.file))
		numbers[string(f.file)] = len(files)
	}
	l := &d.line
	put(l, u32(0)) // length
	put(l, u16(4))
	put(l, u32(0)) // header length
	header := len(l^)
	// Instruction length, operations per instruction, is_stmt, line base
	// -5, range 14, opcode base 13. Then the standard opcodes' operands.
	append(l, "\x01\x01\x01\xfb\x0e\x0d\x00\x01\x01\x01\x01\x00\x00\x00\x01\x00\x00\x01")
	append(l, 0) // every file is relative to comp_dir
	for file in files {
		append(l, file)
		put(l, u32(0)) // terminator, directory, time, length
	}
	append(l, 0)
	patch(l^[:], header-4, u32(len(l^)-header))
	append(l, "\x00\x09\x02") // DW_LNE_set_address .text
	append(&d.line_refs, elf.Rela{u64le(len(l^)), o.machine.address, 2, 0})
	put(l, u64(0))
	address, line, file := 0, 1, 1
	for f, i in o.lines {
		if f.file != nil && numbers[string(f.file)] != file {
			file = numbers[string(f.file)]
			append(l, 4) // DW_LNS_set_file
			uleb(l, file)
		}
		for row, j in f.rows {
			if j == 1 && o.written[i].framed do append(l, 10) // DW_LNS_set_prologue_end
			to := int(o.symbols[o.first+i].value) + int(row.offset)
			at := f.file == nil ? 0 : int(row.line)
			step, by := at-line, to-address
			if step < -5 || step > 8 {
				append(l, 3) // DW_LNS_advance_line
				buf: [10]u8
				n, _ := varint.encode_ileb128(buf[:], i128(step))
				append(l, ..buf[:n])
				step = 0
			}
			if step+5 + 14*by + 13 > 255 {
				append(l, 2) // DW_LNS_advance_pc
				uleb(l, by)
				by = 0
			}
			append(l, u8(step+5 + 14*by + 13))
			address, line = to, at
		}
	}
	append(l, 2)
	uleb(l, len(o.text)-address)
	append(l, "\x00\x01\x01") // DW_LNE_end_sequence
	patch(l^[:], 0, u32(len(l^)-4))

	info := &d.info
	put(info, u32(0))
	put(info, u16(4))
	append(&d.info_refs, elf.Rela{u64le(len(info^)), o.machine.offset, 3, 0}) // .debug_abbrev
	put(info, u32(0))
	append(info, "\x08\x01sloppy native writer\x00")
	put(info, u16(0x0c)) // DW_LANG_C99 for debugger expressions
	elf.add_string(info, files[0])
	append(&d.info_refs, elf.Rela{u64le(len(info^)), o.machine.offset, 4, 0}) // .debug_line
	put(info, u32(0))
	// The lab supplies the captured compilation directory through getcwd.
	dir: [4096]u8
	elf.add_string(info, string(posix.getcwd(raw_data(dir[:]), len(dir))))
	append(&d.info_refs, elf.Rela{u64le(len(info^)), o.machine.address, 2, 0}) // .text
	put(info, u64(0))
	put(info, u64(len(o.text)))
	for f, i in o.lines {
		if f.file == nil || f.name == nil do continue
		sym := &o.symbols[o.first+i]
		append(info, 2)
		elf.add_string(info, string(f.name))
		append(&d.info_refs, elf.Rela{u64le(len(info^)), o.machine.address, 2, i64le(sym.value)})
		put(info, u64(0))
		put(info, u32(sym.size))
	}
	append(info, 0)
	patch(info^[:], 0, u32(len(info^)-4))
	return
}
