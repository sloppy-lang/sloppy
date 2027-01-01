#+build !wasi
package sloppy

import "core:fmt"
import "core:strings"

// The symbols of a WebAssembly object, for the C that's prepared for the page: see page_facts.odin. LLVM puts them in a section called `linking`, which
// https://github.com/WebAssembly/tool-conventions/blob/main/Linking.md describes.

@(private = "file")
Wasm_Reader :: struct {
	bytes: []u8,
	at:    int,
	short: bool, // it ended before what was to be read
}

@(private = "file")
wasm_byte :: proc(r: ^Wasm_Reader) -> u8 {
	if r.at >= len(r.bytes) {
		r.short = true
		return 0
	}
	defer r.at += 1
	return r.bytes[r.at]
}

@(private = "file")
wasm_number :: proc(r: ^Wasm_Reader) -> (n: int) {
	for shift := uint(0); shift < 63; shift += 7 {
		b := wasm_byte(r)
		n |= int(b & 0x7f) << shift
		if b & 0x80 == 0 do return n
	}
	r.short = true
	return 0
}

// The next `size` bytes, to be read on their own.
@(private = "file")
wasm_part :: proc(r: ^Wasm_Reader, size: int) -> Wasm_Reader {
	if size < 0 || size > len(r.bytes) - r.at {
		r.short = true
		return {}
	}
	defer r.at += size
	return {bytes = r.bytes[r.at:][:size]}
}

@(private = "file")
wasm_name :: proc(r: ^Wasm_Reader) -> string {
	part := wasm_part(r, wasm_number(r))
	return string(part.bytes)
}

// Reads them into `found`, or says that it isn't such an object, or not a whole one.
kit_wasm_names :: proc(object: []u8, found: ^Kit_Object_Names) -> bool {
	START :: "\x00asm\x01\x00\x00\x00"
	if !strings.has_prefix(string(object), START) do return false
	r := Wasm_Reader{bytes = object, at = len(START)}
	functions := make([dynamic]string) // what it imports
	for r.at < len(r.bytes) && !r.short {
		IMPORTS :: 2
		CUSTOM :: 0
		id := wasm_byte(&r)
		section := wasm_part(&r, wasm_number(&r))
		switch id {
		case IMPORTS: wasm_imports(&section, &functions)
		case CUSTOM: if wasm_name(&section) == "linking" do wasm_symbols(&section, functions[:], found)
		}
		r.short ||= section.short
	}
	return !r.short
}

@(private = "file")
wasm_imports :: proc(r: ^Wasm_Reader, functions: ^[dynamic]string) {
	limits :: proc(r: ^Wasm_Reader) {
		has_most := wasm_byte(r) & 1 != 0
		wasm_number(r)
		if has_most do wasm_number(r)
	}
	count := wasm_number(r)
	for _ in 0 ..< count {
		if r.short do return
		wasm_name(r)
		name := wasm_name(r)
		switch wasm_byte(r) {
		case 0: // a function, and its type
			append(functions, name)
			wasm_number(r)
		case 1: // a table
			wasm_byte(r)
			limits(r)
		case 2: limits(r) // the memory
		case 3: r.at += 2 // a global: its type, and whether it changes
		case 4: // what an exception carries
			wasm_byte(r)
			wasm_number(r)
		case: r.short = true
		}
	}
}

@(private = "file")
wasm_symbols :: proc(r: ^Wasm_Reader, functions: []string, found: ^Kit_Object_Names) {
	STARTS_BY_ITSELF :: 6
	SYMBOLS :: 8
	wasm_number(r) // the section's version
	for r.at < len(r.bytes) && !r.short {
		kind := wasm_byte(r)
		part := wasm_part(r, wasm_number(r))
		switch kind {
		case STARTS_BY_ITSELF: if wasm_number(&part) > 0 do found.stays = "it has a constructor, which runs by itself"
		case SYMBOLS:
			count := wasm_number(&part)
			for _ in 0 ..< count {
				if part.short do break
				FUNCTION, DATA, SECTION :: 0, 1, 3
				WEAK, LOCAL, UNDEFINED, OWN_NAME, RETAINED :: 0x1, 0x2, 0x10, 0x40, 0x80
				symbol := wasm_byte(&part)
				flags := wasm_number(&part)
				defined := flags & UNDEFINED == 0
				name := ""
				switch symbol {
				case SECTION: wasm_number(&part)
				case DATA:
					name = wasm_name(&part)
					if defined do for _ in 0 ..< 3 do wasm_number(&part) // where it is
				case:
					index := wasm_number(&part)
					if defined || flags & OWN_NAME != 0 do name = wasm_name(&part)
					else if symbol == FUNCTION && index < len(functions) do name = functions[index]
				}
				// A global, a table and a kind of exception are the C compiler's own, as the pointer to the stack is.
				if flags & LOCAL != 0 || symbol != FUNCTION && symbol != DATA do continue
				if defined && flags & RETAINED != 0 && found.stays == "" do found.stays = fmt.aprintf("it has %s, which the linker keeps", name)
				kit_note_symbol(found, name, defined, flags & WEAK != 0)
			}
		}
		r.short ||= part.short
	}
}
