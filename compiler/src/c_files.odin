package sloppy

import "core:hash"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

// Where the parts of the last generated C are, for split_c.
C_Layout :: struct {
	includes_end: int, // the includes and defines everything needs; the types follow
	protos:       int, // from here, prototypes and data
	funcs:        int, // the functions
	tail:         int, // after them, the cycle collector's tables and `main`
	cuts:         [dynamic]Cut, // each work item's name and where its definitions end, between `funcs` and `tail`
}

c_layout: C_Layout

// Roughly how much C each file gets in a debug build, so each file's fixed cost (about 60 ms for clang and the headers) is small next
// to its share of the work.
SPLIT_BYTES :: 160_000

// How many files a debug build's C is split into: one per `SPLIT_BYTES`, however much there is, so what an edit to one function
// recompiles stays the same size as a program grows. Each core compiles one file at a time. The count used to be capped at two per core,
// which made dbui's 48 files 390 KB each and an edit's two files 300 ms. `SLOPPY_SPLIT_BYTES` sets the size per file so tests can split
// small programs too. Then the count is capped at two per core, or the default count if that's more, since each file pays for its headers again.
// A release build counts lines, at `RELEASE_LINE_BYTES` each, as a name's length changes how many bytes there are and not how many lines: a
// rename can't then turn a one-file build into a split one, or cut it into one file more.
c_file_count :: proc(c_source: string, release := false) -> int {
	size := SPLIT_BYTES
	if n, ok := strconv.parse_int(os.get_env("SLOPPY_SPLIT_BYTES", context.temp_allocator)); ok && n > 0 do size = n
	length := release ? strings.count(c_source, "\n") * RELEASE_LINE_BYTES : len(c_source)
	most := max(2 * max(os.get_processor_core_count(), 1), length / SPLIT_BYTES)
	return clamp(length / size, 1, most)
}

// About how many bytes a line of generated C has: from 26 to 39 in the programs measured, and 28 in most.
RELEASE_LINE_BYTES :: 28

// Something a file can hold on its own: a work item's functions, a test, a piece of data, or the tail. Its text is as the generator
// wrote it; `statics` marks the lines starting with a `static ` that a file of its own leaves out. So a function with a prototype is defined on a
// line that starts with `static `, with any attributes after it: one written attribute first stays `static` after its prototype has lost it.
@(private = "file")
C_Unit :: struct {
	name:    string,
	text:    string,
	key:     u32, // a hash of its name, used to sort them, since names are long and start alike
	hash:    u64, // of its text
	uses:    [2]u32, // the range of its names in `uses`
	statics: [2]u32, // the range of its `static `s in `statics`
}

// A debug build's C, taken apart: the declarations, each with the names it needs, and the units by file. Names are numbers here, so
// what a file needs is found by following numbers. A file's own name is a hash of its pieces' hashes, so its text is only assembled
// when it has to be compiled.
C_Split :: struct {
	includes:      string,
	includes_hash: u64,
	declared:      C_Names, // every name a declaration declares
	name_first:    [dynamic]i32, // a declared name's first declaration; decl_next has the rest
	name_last:     [dynamic]i32,
	name_forward:  [dynamic]i32, // the declaration that only says it's a struct, or -1
	name_tagged:   [dynamic]bool, // a tagged struct with no such declaration, which one line can stand in for
	// A declaration a file might need: one of the types, or a line of prototypes and data.
	decl_text:     [dynamic]string,
	decl_hash:     [dynamic]u64,
	decl_type:     [dynamic]bool,
	decl_next:     [dynamic]i32, // another declaration of the same name (a struct is declared before it's defined), or -1
	decl_name:     [dynamic]i32, // a type's name
	decl_uses:     [dynamic]u32, // where its names start in `uses`, which is where the previous one's end
	// A name's number times two, plus one if the whole type is needed: one held by value or reached into. A type that's only pointed at
	// just needs declaring as a struct, so a change to its fields leaves a file that never looks at them unchanged.
	uses:          [dynamic]u32,
	statics:       [dynamic]u32,
	seen:          []u32, // by name: the scan that last saw it, times two, plus one if it needed the whole type
	scan:          u32,
	files:         [][dynamic]C_Unit, // the last is the positions, which need nothing declared
}

// A debug build's C, split so the C compiler can run on all of it at once, and so a file's text depends only on what's in it: an edit
// leaves the other files unchanged and their objects can be kept. Each work item, closure, test and piece of data goes in a file picked by
// a hash of its name, and each file keeps them in name order. Positions get a file of their own, since a line added above something
// changes them. Each file starts with the types, prototypes and `extern`s it needs, worked out from the names in it, so a file holds
// no more than it uses. Functions and data aren't `static` here, so the files can see each other's; they're hidden, so nothing outside
// the program can. Only one-line functions stay `static`, copied into each file that uses them. A release build's are cut otherwise:
// see `release_files`.
split_c :: proc(text: string, files: int, release := false) -> ^C_Split {
	l := c_layout
	s := new(C_Split)
	s.includes = strings.concatenate({text[:l.includes_end], "#pragma GCC visibility push(hidden)\n"})
	s.includes_hash = xxhash.XXH3_64(transmute([]u8)s.includes)
	name_it :: proc(s: ^C_Split, name: string, index: i32) -> i32 {
		h := hash_name(name)
		id := find_name(&s.declared, name, h)
		if id < 0 {
			id = add_name(&s.declared, name, h)
			append(&s.name_first, index)
			append(&s.name_last, index)
			append(&s.name_forward, -1)
			append(&s.name_tagged, false)
		} else if s.name_last[id] != index {
			s.decl_next[s.name_last[id]] = index
			s.name_last[id] = index
		}
		return id
	}
	add_decl :: proc(s: ^C_Split, decl: string, type: bool) -> i32 {
		append(&s.decl_text, decl)
		append(&s.decl_hash, xxhash.XXH3_64(transmute([]u8)decl))
		append(&s.decl_type, type)
		append(&s.decl_next, -1)
		append(&s.decl_name, -1)
		append(&s.decl_uses, 0)
		return i32(len(s.decl_text) - 1)
	}
	// The types, one declaration at a time: each ends where its braces close on a `;`. All their names are known before any is scanned
	// for what it uses, since a list is written before the record it's a list of.
	types := text[l.includes_end:l.protos]
	{
		start, depth, line_start := 0, 0, 0
		for i := 0; i < len(types); i += 1 {
			switch types[i] {
			case '{': depth += 1
			case '}': depth -= 1
			case '\n':
				line := strings.trim_space(types[line_start:i])
				line_start = i + 1
				if comment := strings.index(line, "/*"); comment >= 0 do line = strings.trim_space(line[:comment])
				if depth != 0 || !strings.has_suffix(line, ";") do continue
				decl := types[start:i + 1]
				start = i + 1
				index := add_decl(s, decl, true)
				tag, name := type_names_defined(decl)
				braces := strings.index_byte(decl, '{') >= 0
				if tag != "" {
					id := name_it(s, tag, index)
					s.decl_name[index] = id
					if name == tag && strings.has_prefix(decl, "typedef struct ") {
						if !braces && s.name_forward[id] < 0 do s.name_forward[id] = index
						if braces do s.name_tagged[id] = true
					}
				}
				if name != "" && name != tag do s.decl_name[index] = name_it(s, name, index)
			}
		}
	}
	// The prototypes and data, a line each. Data is defined once and `extern` everywhere.
	Data :: struct {
		name, text: string,
	}
	data := make([dynamic]Data, context.temp_allocator)
	protos := text[l.protos:l.funcs]
	for line in strings.split_lines_iterator(&protos) {
		if strings.trim_space(line) == "" do continue
		declared, definition := line, ""
		if strings.has_prefix(line, "static ") {
			rest := line[len("static "):]
			eq := strings.index(rest, " = ")
			paren := strings.index_byte(rest, '(')
			switch {
			case strings.has_prefix(rest, "void *const ") && eq < 0:
				// A table of methods, defined with the functions that come after it.
				declared = aprintf("extern %s", rest)
			case eq >= 0 && (paren < 0 || eq < paren):
				declared = aprintf("extern %s;", rest[:eq])
				definition = rest
			case strings.has_suffix(rest, ");"):
				declared = rest
			case strings.has_suffix(rest, ";"):
				declared = aprintf("extern %s", rest)
				definition = rest
			}
		}
		name := declared_name(declared)
		// A constant, as whether anything gives a parameter a value: `enum { NAME = 0 };`, which every file that names it declares for itself.
		if strings.has_prefix(line, "enum { ") do name = line[len("enum { "):strings.index(line, " = ")]
		index := add_decl(s, strings.concatenate({declared, "\n"}), false)
		if name != "" do name_it(s, name, index)
		if definition != "" do append(&data, Data{name, strings.concatenate({definition, "\n"})})
	}
	append(&s.decl_uses, 0)

	// What each declaration names. One that only declares a struct needs nothing, and a one-line function is scanned as code.
	s.seen = make([]u32, len(s.declared.names))
	for index in 0 ..< len(s.decl_text) {
		s.decl_uses[index] = u32(len(s.uses))
		decl := s.decl_text[index]
		if s.decl_type[index] {
			name := s.decl_name[index]
			if name >= 0 && s.name_forward[name] == i32(index) do continue
			scan_c(s, decl, .Declaration)
		} else {
			scan_c(s, decl, strings.index_byte(decl, '{') < 0 ? .Declaration : .Code)
		}
	}
	s.decl_uses[len(s.decl_text)] = u32(len(s.uses))

	// The functions, by work item, with what's after the last one as "rest"; then the data and the tail the same way. An owned entry
	// that nothing kept names is left out.
	unit_of :: proc(s: ^C_Split, name, chunk: string, needs: []string = nil) -> C_Unit {
		unit := C_Unit{name = name, text = chunk, key = hash.fnv32a(transmute([]u8)name), hash = xxhash.XXH3_64(transmute([]u8)chunk)}
		unit.uses[0], unit.statics[0] = u32(len(s.uses)), u32(len(s.statics))
		scan_c(s, chunk, .Unit)
		// What its code reaches into without naming: the generator knows this, and the text doesn't show it.
		for need in needs {
			if id := find_name(&s.declared, need, hash_name(need)); id >= 0 do append(&s.uses, u32(id) << 1 | 1)
		}
		unit.uses[1], unit.statics[1] = u32(len(s.uses)), u32(len(s.statics))
		return unit
	}
	cut_units := make([dynamic]C_Unit, 0, len(l.cuts) + len(data) + 2, context.temp_allocator)
	owned := make([dynamic]string, 0, len(l.cuts) + len(data) + 2, context.temp_allocator)
	from := l.funcs
	for cut in l.cuts {
		if cut.end > from {
			append(&cut_units, unit_of(s, cut.name, text[from:cut.end], cut.needs))
			append(&owned, cut.only_function)
		}
		from = cut.end
	}
	if l.tail > from {
		append(&cut_units, unit_of(s, "rest", text[from:l.tail]))
		append(&owned, "")
	}
	if len(text) > l.tail {
		append(&cut_units, unit_of(s, "tail", text[l.tail:]))
		append(&owned, "")
	}
	data_from := len(cut_units)
	positions := make([dynamic]C_Unit)
	for d in data {
		if strings.has_prefix(d.text, "const char ") {
			append(&positions, C_Unit{name = d.name, text = d.text, key = hash.fnv32a(transmute([]u8)d.name), hash = xxhash.XXH3_64(transmute([]u8)d.text)})
		} else {
			append(&cut_units, unit_of(s, d.name, d.text))
			append(&owned, "")
		}
	}
	named := make([]bool, len(s.declared.names), context.temp_allocator)
	for unit, i in cut_units {
		if owned[i] != "" do continue
		for use in s.uses[unit.uses[0]:unit.uses[1]] do named[use >> 1] = true
	}
	function_files := max(files - 1, 1)
	s.files = make([][dynamic]C_Unit, function_files + 1)
	kept := make([dynamic]int, 0, len(cut_units), context.temp_allocator)
	for unit, i in cut_units {
		if owned[i] != "" {
			// What's lent is the function itself, and only an owned entry can be left out.
			id := find_name(&s.declared, owned[i], hash_name(owned[i]))
			if id >= 0 && !named[id] do continue
		}
		append(&kept, i)
	}
	s.files[function_files] = positions
	if release {
		release_files(s, cut_units[:], kept[:], data_from, function_files)
		return s
	}
	for i in kept do append(&s.files[int(cut_units[i].key % u32(function_files))], cut_units[i])
	by_unit_name :: proc(a, b: C_Unit) -> bool {return a.key != b.key ? a.key < b.key : a.name < b.name}
	for &file in s.files do slice.sort_by(file[:], by_unit_name)
	return s
}

/*
A release build's files, which ThinLTO links: what's in one file can be inlined into anything else there, and what's in another only as far as
ThinLTO imports it. So which file a function is in changes what's inlined, and the program's size. Placed by a hash of its name, as in a debug
build, a rename, or a change that numbers things differently, moved functions between files, and changed a release binary's size by up to
13 KB with no change to its code. Here nothing depends on a name.

Each work item goes in a file picked by a hash of its shape, its C without what a name decides (`shape_hash`), and of how many before it, in
the order they were written, had the same shape. That's the same whatever anything is called, however things are numbered, wherever the
program is and wherever a line was added, and an edit moves only what it changes. Without the count, work items of the same shape, as one
generic function's instances for records of the same field types are, all went in one file: 200 such records made one file 24 times the mean,
and the build three times as long. The hash picks the file as a jump consistent hash does, so when the program grows by a file, a
file's share of its work items moves to the new one and the rest stay.

It scatters, as a hash of the name did. Keeping callers beside what they call, with runs of the order the generator wrote them in, which is a
walk down from `main`, made the programs measured 2.3% bigger: more is inlined in a file than ThinLTO imports across files. What comes after the
work items (the cycle collector's tables and `main`) is placed the same way. A piece of data goes in the file of the first work item that
names it, or by its shape if none does.

Each file has what's in it in the order it was written, which is the order one file has. Where each function starts changes how fast a hot
loop runs, by several percent, with either compiler: `benchmarks/json/value.slop`'s writer is 6 to 11% faster or slower with no more than the
directory it's built in changed, and no order of the functions was found that's faster in general.
*/
@(private = "file")
release_files :: proc(s: ^C_Split, units: []C_Unit, kept: []int, data_from, function_files: int) {
	first_use := make([]i32, len(s.declared.names), context.temp_allocator)
	slice.fill(first_use, -1)
	seen := make(map[u64]u64, context.temp_allocator) // how many of each shape so far
	for i in kept {
		file := -1
		if i >= data_from {
			id := find_name(&s.declared, units[i].name, hash_name(units[i].name))
			if id >= 0 do file = int(first_use[id])
		}
		if file < 0 {
			shape := shape_hash(s, units[i].text)
			before := seen[shape]
			seen[shape] = before + 1
			file = jump_hash(shape ~ before * 0x9E3779B97F4A7C15, function_files)
		}
		append(&s.files[file], units[i])
		if i < data_from do for use in s.uses[units[i].uses[0]:units[i].uses[1]] do if first_use[use >> 1] < 0 do first_use[use >> 1] = i32(file)
	}
}

// A hash of some C without what a name decides: every name the program declares, every one with a digit in it (as a local's, or a helper's
// numbered by its type), every field (`f_...`) and member after a `.` or a `->` (a variant's too), every number, as a union's members and an
// interface's methods are numbered in the order of their names, and every string, character, comment and space. So it's the same whatever
// anything is called and however things are numbered, with a path in a string wherever the program is, and with `-g`'s `#line`s, a number
// and a path, wherever a line was added.
@(private = "file")
shape_hash :: proc(s: ^C_Split, c: string) -> u64 {
	h: u64 = 14695981039346656037
	mix :: #force_inline proc(h: ^u64, b: u8) {h^ = (h^ ~ u64(b)) * 1099511628211}
	member := false // after a `.` or a `->`
	for i := 0; i < len(c); {
		ch := c[i]
		switch {
		case ch >= '0' && ch <= '9':
			// With what follows it: `0x1F`, `10ULL`, `1.5e-3`.
			for i < len(c) && (C_NAME_PART[c[i]] || c[i] == '.' || (c[i] == '-' || c[i] == '+') && (c[i - 1] | 0x20 == 'e' || c[i - 1] | 0x20 == 'p')) do i += 1
			mix(&h, '0')
			member = false
		case C_NAME_START[ch]:
			from := i
			name_h: u32 = 2166136261
			numbered := false
			for i < len(c) && C_NAME_PART[c[i]] {
				name_h = (name_h ~ u32(c[i])) * 16777619
				numbered ||= c[i] >= '0' && c[i] <= '9'
				i += 1
			}
			word := c[from:i]
			if member || numbered || len(word) >= 2 && word[0] == 'f' && word[1] == '_' || find_name(&s.declared, word, name_h) >= 0 {
				mix(&h, '$')
			} else {
				for b in transmute([]u8)word do mix(&h, b)
				mix(&h, ' ')
			}
			member = false
		case ch == '"' || ch == '\'':
			i += 1
			for i < len(c) && c[i] != ch {
				if c[i] == '\\' do i += 1
				i += 1
			}
			i += 1
			mix(&h, ch)
			member = false
		case ch == '/' && i + 1 < len(c) && c[i + 1] == '*':
			end := strings.index(c[i + 2:], "*/")
			i = end < 0 ? len(c) : i + 2 + end + 2
		case ch == '/' && i + 1 < len(c) && c[i + 1] == '/':
			end := strings.index_byte(c[i:], '\n')
			i = end < 0 ? len(c) : i + end
		case ch == ' ' || ch == '\n' || ch == '\t':
			i += 1
		case:
			member = ch == '.' || ch == '>' && i > 0 && c[i - 1] == '-'
			mix(&h, ch)
			i += 1
		}
	}
	return h
}

// Which of `buckets` a key goes in, by Lamping and Veach's jump consistent hash: with one bucket more, only the keys that go in the new one move.
@(private = "file")
jump_hash :: proc(key: u64, buckets: int) -> int {
	key := key
	b, j := i64(-1), i64(0)
	for j < i64(buckets) {
		b = j
		key = key * 2862933555777941757 + 1
		j = i64(f64(b + 1) * (f64(i64(1) << 31) / f64((key >> 33) + 1)))
	}
	return int(b)
}

@(private = "file")
hash_name :: proc(name: string) -> u32 {
	h: u32 = 2166136261
	for i in 0 ..< len(name) do h = (h ~ u32(name[i])) * 16777619
	return h
}

// Names by number, found through `slots`: each holds a name's number plus one, at its hash or the next free slot after it.
@(private = "file")
C_Names :: struct {
	names:  [dynamic]string,
	hashes: [dynamic]u32,
	slots:  []u32,
}

// A name's number, or -1.
@(private = "file")
find_name :: proc(n: ^C_Names, name: string, h: u32) -> i32 {
	if len(n.slots) == 0 do return -1
	mask := u32(len(n.slots) - 1)
	for at := h & mask;; at = (at + 1) & mask {
		slot := n.slots[at]
		if slot == 0 do return -1
		if n.hashes[slot - 1] == h && n.names[slot - 1] == name do return i32(slot - 1)
	}
}

@(private = "file")
add_name :: proc(n: ^C_Names, name: string, h: u32) -> i32 {
	append(&n.names, name)
	append(&n.hashes, h)
	if 2 * len(n.names) > len(n.slots) {
		delete(n.slots)
		n.slots = make([]u32, max(1024, 4 * len(n.slots)))
		mask := u32(len(n.slots) - 1)
		for hash, id in n.hashes {
			at := hash & mask
			for n.slots[at] != 0 do at = (at + 1) & mask
			n.slots[at] = u32(id) + 1
		}
	} else {
		mask := u32(len(n.slots) - 1)
		at := h & mask
		for n.slots[at] != 0 do at = (at + 1) & mask
		n.slots[at] = u32(len(n.names))
	}
	return i32(len(n.names) - 1)
}

// What a file starts with: the declarations its units name, and the ones those name, in the order they were written. A type a
// declaration only points at appears as one line declaring it a struct; `forward` has those with no such line written. With
// `whole`, every type is there in full, as before any of this.
@(private = "file")
declarations_of :: proc(s: ^C_Split, file: int, wanted, forward: []bool, whole := false) {
	queue := make([dynamic]i32, context.temp_allocator)
	want :: proc(s: ^C_Split, uses: []u32, wanted, forward: []bool, queue: ^[dynamic]i32, whole: bool) {
		for use in uses {
			name := use >> 1
			if use & 1 == 0 && !whole {
				if said := s.name_forward[name]; said >= 0 {
					wanted[said] = true
					continue
				}
				if s.name_tagged[name] {
					forward[s.name_first[name]] = true
					continue
				}
			}
			for index := s.name_first[name]; index >= 0; index = s.decl_next[index] {
				if wanted[index] do continue
				wanted[index] = true
				append(queue, index)
			}
		}
	}
	for unit in s.files[file] do want(s, s.uses[unit.uses[0]:unit.uses[1]], wanted, forward, &queue, whole)
	for len(queue) > 0 {
		index := pop(&queue)
		want(s, s.uses[s.decl_uses[index]:s.decl_uses[index + 1]], wanted, forward, &queue, whole)
	}
}

// The key for a file's text, and so its object: each piece's hash in text order, plus `seed` for what every file's object also
// depends on.
part_key :: proc(s: ^C_Split, file: int, seed: u64) -> u64 {
	pieces := make([dynamic]u64, context.temp_allocator)
	if file < len(s.files) - 1 {
		wanted := make([]bool, len(s.decl_text), context.temp_allocator)
		forward := make([]bool, len(s.decl_text), context.temp_allocator)
		declarations_of(s, file, wanted, forward)
		append(&pieces, s.includes_hash)
		for type in ([]bool{true, false}) {
			for index in 0 ..< len(s.decl_text) {
				if s.decl_type[index] != type do continue
				if wanted[index] do append(&pieces, s.decl_hash[index])
				else if forward[index] do append(&pieces, u64(s.declared.hashes[s.decl_name[index]]))
			}
			append(&pieces, 0)
		}
	}
	for unit in s.files[file] do append(&pieces, unit.hash)
	append(&pieces, u64(len(s.files[file]))) // a file with nothing in it is still a file
	return xxhash.XXH3_64_with_seed(slice.to_bytes(pieces[:]), seed)
}

// A file's text. `whole` is for a file the C compiler said reaches into a struct it was only given the name of; see compile_parts.
part_text :: proc(s: ^C_Split, file: int, whole := false) -> string {
	b := strings.builder_make()
	if file < len(s.files) - 1 {
		wanted := make([]bool, len(s.decl_text), context.temp_allocator)
		forward := make([]bool, len(s.decl_text), context.temp_allocator)
		declarations_of(s, file, wanted, forward, whole)
		strings.write_string(&b, s.includes)
		for type in ([]bool{true, false}) {
			for index in 0 ..< len(s.decl_text) {
				if s.decl_type[index] != type do continue
				if wanted[index] {
					strings.write_string(&b, s.decl_text[index])
				} else if forward[index] {
					name := s.declared.names[s.decl_name[index]]
					strings.write_string(&b, "typedef struct ")
					strings.write_string(&b, name)
					strings.write_string(&b, " ")
					strings.write_string(&b, name)
					strings.write_string(&b, ";\n")
				}
			}
		}
	} else {
		strings.write_string(&b, "#pragma GCC visibility push(hidden)\n")
	}
	for unit in s.files[file] {
		from := u32(0)
		for at in s.statics[unit.statics[0]:unit.statics[1]] {
			strings.write_string(&b, unit.text[from:at])
			from = at + len("static ")
		}
		strings.write_string(&b, unit.text[from:])
	}
	return strings.to_string(b)
}

@(private = "file")
C_NAME_START := [256]bool{'_' = true, 'a' ..= 'z' = true, 'A' ..= 'Z' = true}
@(private = "file")
C_NAME_PART := [256]bool{'_' = true, 'a' ..= 'z' = true, 'A' ..= 'Z' = true, '0' ..= '9' = true}

@(private = "file")
C_Scan :: enum {
	Declaration, // a name with a `*` after it is only pointed at
	Code,
	Unit, // code, with each line that starts with `static ` noted
}

// Whether `rest` is lower-case letters and then only digits, as `t12` of a local's `sl_t12`.
@(private = "file")
numbered_local :: #force_inline proc(rest: string) -> bool {
	i := 0
	for i < len(rest) && rest[i] >= 'a' && rest[i] <= 'z' do i += 1
	if i == len(rest) do return false
	for j in i ..< len(rest) do if rest[j] < '0' || rest[j] > '9' do return false
	return true
}

// Appends each declared name in some C to `uses`, once, skipping its strings and comments and names that can't be declared at the top
// level, such as a local's `sl_t12` or a field's `f_name`.
@(private = "file")
scan_c :: proc(s: ^C_Split, c: string, mode: C_Scan) {
	s.scan += 1
	if mode == .Unit && strings.has_prefix(c, "static ") do append(&s.statics, 0)
	for i := 0; i < len(c); {
		ch := c[i]
		switch {
		case C_NAME_START[ch]:
			from := i
			h: u32 = 2166136261
			for i < len(c) && C_NAME_PART[c[i]] {
				h = (h ~ u32(c[i])) * 16777619
				i += 1
			}
			word := c[from:i]
			// A local or a field is never declared at the top level: `sl_` and a lower-case letter and a number, or `f_`.
			id := i32(-1)
			if !(len(word) >= 2 && word[0] == 'f' && word[1] == '_' || len(word) >= 5 && word[0] == 's' && word[1] == 'l' && word[2] == '_' && word[3] >= 'a' && word[3] <= 'z' && word[len(word) - 1] >= '0' && word[len(word) - 1] <= '9' && numbered_local(word[3:])) {
				id = find_name(&s.declared, word, h)
			}
			if id < 0 do continue
			whole := u32(1)
			if mode == .Declaration {
				after := i
				for after < len(c) && c[after] == ' ' do after += 1
				if after < len(c) && c[after] == '*' do whole = 0
			}
			seen := s.seen[id]
			if seen >> 1 == s.scan && seen & 1 >= whole do continue
			s.seen[id] = s.scan << 1 | whole
			append(&s.uses, u32(id) << 1 | whole)
		case ch == '"' || ch == '\'':
			i += 1
			for i < len(c) && c[i] != ch {
				if c[i] == '\\' do i += 1
				i += 1
			}
			i += 1
		case ch == '/' && i + 1 < len(c) && c[i + 1] == '*':
			end := strings.index(c[i + 2:], "*/")
			i = end < 0 ? len(c) : i + 2 + end + 2
		case ch == '/' && i + 1 < len(c) && c[i + 1] == '/':
			// To the end of its line, as an apostrophe in one would otherwise open a character that swallows the code after it.
			end := strings.index_byte(c[i:], '\n')
			i = end < 0 ? len(c) : i + end
		case ch == '\n':
			i += 1
			if mode == .Unit && strings.has_prefix(c[i:], "static ") do append(&s.statics, u32(i))
		case:
			i += 1
		}
	}
}

/*
The generator writes a type's definition when it's reached, and reaching one type can define others in the middle of it: `Node?` reached first defines
`Node`, whose struct holds a `Node?`, before `Node?`'s own definition is written. So the types are put in an order C can take once they're all written.
What a definition holds by value, as a field, a union's member, a list's or a map's items or entries, at any depth, is defined in full before it, and
what it only points at is declared before it, with one line saying it's a struct where there's none. A struct with no tag, as `typedef struct { ... } T5;`
is, can't be declared before it's defined, so pointing at one needs it in full too. Otherwise the order is the order they were written in.
*/
order_types :: proc(text: string) -> string {
	Decl :: struct {
		text:      string,
		tag, name: string, // what it defines: a struct's tag, and a typedef's name
		full:      bool, // a struct in full, not just its name
		state:     u8, // 0 to write, 1 being written, 2 written
	}
	decls := make([dynamic]Decl, context.temp_allocator)
	{
		start, depth, line_start := 0, 0, 0
		for i := 0; i < len(text); i += 1 {
			switch text[i] {
			case '{': depth += 1
			case '}': depth -= 1
			case '\n':
				line := strings.trim_space(text[line_start:i])
				line_start = i + 1
				if comment := strings.index(line, "/*"); comment >= 0 do line = strings.trim_space(line[:comment])
				if depth != 0 || !strings.has_suffix(line, ";") do continue
				decl := text[start:i + 1]
				start = i + 1
				tag, name := type_names_defined(decl)
				append(&decls, Decl{text = decl, tag = tag, name = name, full = strings.index_byte(decl, '{') >= 0})
			}
		}
		if start < len(text) do append(&decls, Decl{text = text[start:]})
	}
	// By the name code uses for it: the declaration in full, and one that says only that it's a struct.
	full := make(map[string]int, len(decls), context.temp_allocator)
	only := make(map[string]int, len(decls), context.temp_allocator)
	for d, i in decls {
		for name in ([]string{d.tag, d.name}) {
			if name == "" do continue
			if d.full {
				if name not_in full do full[name] = i
			} else if name not_in only {
				only[name] = i
			}
		}
	}
	declared := make(map[string]bool, len(decls), context.temp_allocator)
	b := strings.builder_make(0, len(text) + len(text) / 8)
	write :: proc(b: ^strings.Builder, decls: []Decl, at: int, full, only: map[string]int, declared: ^map[string]bool) {
		d := &decls[at]
		if d.state != 0 do return // a definition can't hold itself by value, so this is only a pointer back
		d.state = 1
		c := d.full ? d.text : "" // one that only says it's a struct needs nothing
		for i := 0; i < len(c); {
			ch := c[i]
			switch {
			case ch == '_' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z':
				from := i
				for i < len(c) && C_NAME_PART[c[i]] do i += 1
				word := c[from:i]
				defined, is_type := full[word]
				if !is_type do continue
				after := i
				for after < len(c) && c[after] == ' ' do after += 1
				pointed := after < len(c) && c[after] == '*'
				if defined != at && (!pointed || decls[defined].tag == "") do write(b, decls, defined, full, only, declared)
				// A struct with a tag only needs its name declared, which one written in full with no typedef doesn't do.
				if !declared[word] && decls[defined].tag != "" && word != d.name {
					if forward, ok := only[word]; ok {
						write(b, decls, forward, full, only, declared)
					} else {
						strings.write_string(b, "typedef struct ")
						strings.write_string(b, decls[defined].tag)
						strings.write_string(b, " ")
						strings.write_string(b, word)
						strings.write_string(b, ";\n")
						declared[word] = true
					}
				}
			case ch >= '0' && ch <= '9':
				for i < len(c) && C_NAME_PART[c[i]] do i += 1
			case ch == '/' && i + 1 < len(c) && c[i + 1] == '*':
				end := strings.index(c[i + 2:], "*/")
				i = end < 0 ? len(c) : i + 2 + end + 2
			case:
				i += 1
			}
		}
		strings.write_string(b, d.text)
		d.state = 2
		if d.name != "" do declared[d.name] = true
	}
	for _, i in decls do write(&b, decls[:], i, full, only, &declared)
	return strings.to_string(b)
}

// What a declaration of the types names: a struct's tag, and what a typedef calls it.
@(private = "file")
type_names_defined :: proc(decl: string) -> (tag, name: string) {
	is_part :: proc(c: u8) -> bool {return C_NAME_PART[c]}
	text := strings.trim_left_space(decl)
	rest := text
	if strings.has_prefix(rest, "typedef ") do rest = rest[len("typedef "):]
	for kind in ([]string{"struct ", "union ", "enum "}) {
		if !strings.has_prefix(rest, kind) do continue
		rest = rest[len(kind):]
		end := 0
		for end < len(rest) && is_part(rest[end]) do end += 1
		tag = rest[:end]
	}
	if strings.has_prefix(text, "typedef ") {
		end := strings.last_index_byte(text, ';')
		for end > 0 && text[end - 1] == ' ' do end -= 1
		start := end
		for start > 0 && is_part(text[start - 1]) do start -= 1
		name = text[start:end]
	}
	return
}

// What a prototype or an `extern` declares: the name before its parameters, its size, or its `;`.
@(private = "file")
declared_name :: proc(line: string) -> string {
	end := len(line)
	if paren := strings.index_byte(line, '('); paren >= 0 do end = paren
	if bracket := strings.index_byte(line[:end], '['); bracket >= 0 do end = bracket
	if semi := strings.index_byte(line[:end], ';'); semi >= 0 do end = semi
	for end > 0 && line[end - 1] == ' ' do end -= 1
	start := end
	for start > 0 && (line[start - 1] == '_' || (line[start - 1] >= 'a' && line[start - 1] <= 'z') || (line[start - 1] >= 'A' && line[start - 1] <= 'Z') || (line[start - 1] >= '0' && line[start - 1] <= '9')) do start -= 1
	return line[start:end]
}

// A file that C's `#include "..."` can reach: `found` if it's there, with its text.
C_Include :: struct {
	path:  string,
	text:  string,
	found: bool,
}

// Every file `#include "NAME"` reaches from `text`, the C of the file at `path`, and from what those reach in turn. NAME is looked for beside the
// file that includes it, then in each of `dirs`, as clang looks beside it and then in each `-I`. Every place counts, not only the first that has it,
// so a file that appears earlier in that order is noticed too, and so is one that isn't there yet, since that name would find it if it ever is.
// A NAME that's a whole path is that file alone. `#if` isn't read, so what's included only sometimes counts always, and `#include <NAME>` is the
// system's. Each file is listed once, which also ends a cycle. The cache of a debug build's objects and the watcher both go by this, so what
// one notices the other does. Reading a 3.7 MB header for its includes takes about a millisecond.
c_includes :: proc(path, text: string, dirs: []string, seen: ^map[string]bool, out: ^[dynamic]C_Include) {
	beside := filepath.dir(path)
	i := 0
	for i < len(text) {
		next := strings.index_byte(text[i:], '#')
		if next < 0 do break
		at := i + next
		i = at + 1
		// Only a `#` with nothing but spaces before it on its line.
		start := at
		for start > 0 && (text[start - 1] == ' ' || text[start - 1] == '\t') do start -= 1
		if start > 0 && text[start - 1] != '\n' do continue
		directive := strings.trim_left(text[i:], " \t")
		if !strings.has_prefix(directive, "include") do continue
		directive = strings.trim_left(directive[len("include"):], " \t")
		if !strings.has_prefix(directive, "\"") do continue
		end := strings.index_any(directive[1:], "\"\n")
		if end <= 0 || directive[1 + end] != '"' do continue
		name := directive[1:][:end]
		if filepath.is_abs(name) {
			whole, _ := filepath.clean(name, context.temp_allocator)
			c_include_file(whole, dirs, seen, out)
			continue
		}
		there, _ := filepath.join({beside, name}, context.temp_allocator)
		c_include_file(there, dirs, seen, out)
		for dir in dirs {
			there, _ = filepath.join({dir, name}, context.temp_allocator)
			c_include_file(there, dirs, seen, out)
		}
	}
}

// What this process has read of each file, or found missing. A build walks the same headers for the watcher's inputs and again for its objects, and a
// large header was read twice. It's kept in whatever `context.allocator` the first build had and for the rest of the process, so a test that builds
// in process under an arena it frees does so under `runtime.heap_allocator()`, or the next build in that process reads freed memory.
@(private = "file")
c_files_read: map[string]C_Include

@(private = "file")
c_include_file :: proc(path: string, dirs: []string, seen: ^map[string]bool, out: ^[dynamic]C_Include) {
	if path in seen do return
	file, read := c_files_read[path]
	if !read {
		file = C_Include{path = strings.clone(path)}
		if data, err := os.read_entire_file(file.path, context.allocator); err == nil do file.text, file.found = string(data), true
		c_files_read[file.path] = file
	}
	seen[file.path] = true
	append(out, file)
	if file.found do c_includes(file.path, file.text, dirs, seen, out)
}

// The directory of the program's own package, which a build names with `-I`, and where its `extern` headers are found.
root_package_dir :: proc() -> string {
	if c.root.dir != "" do return c.root.dir
	whole, err := absolute_path(c.root.file.path, context.temp_allocator)
	return err == nil ? filepath.dir(whole) : "."
}

// A hash of a file's text, which is 0 for none: XXH3 won't take an empty one.
text_hash :: proc(text: string) -> u64 {
	return len(text) == 0 ? 0 : xxhash.XXH3_64(transmute([]u8)text)
}

// An object the C compiler keeps by what it read. It's compiled with `-MD`, which lists every file it read, through `-I` and `<...>`, through a macro, and
// the system's headers; the list is kept beside its objects, and an object's name is a hash of that list and of each file on it as it is now. So an object
// is only ever found while every file it was compiled from is as it was, and an edit anywhere in them compiles it again. The first build has no list, and
// what `c_includes` finds goes into the name too, so a header that would now be found first counts as well. A file the program has, or a package, is
// known by a hash of its text. Any other one, a system header or what pkg-config names, by its size and when it was last changed: a file can include a few
// hundred of those, and a change to one is an install, which changes both.
C_Deps_Compile :: struct {
	seed:    string, // what else names the object: its flags, and what `c_includes` found
	stem:    string, // the object is this and a hash, with `.o`
	list:    string, // what the C compiler read the last time, one path to a line
	private: string, // where it's compiled, and what this build links
	depfile: string,
	started: time.Time,
	cache:   string, // the runtime's headers, written once by name
	program: string, // the program's directory, whose files the compiler wrote and named by what's in them
	object:  string, // once it's compiled: the name it's kept under, or nothing if a file changed while it was read
}

// What this process has found of each file a list names, so a header that every file of a split build reads is looked at once.
@(private = "file")
file_states: map[string]string

// Where the files are that are known by their text: the program's directory and each of its packages', and the directory of each C file that `link`
// names and each header an `extern` block names, which may be outside them, as `link "../shared/k.c"` is.
@(private = "file")
project_dirs: [dynamic]string

@(private = "file")
in_project :: proc(path: string) -> bool {
	if len(project_dirs) == 0 {
		root := root_package_dir()
		append(&project_dirs, root)
		for pkg in c.packages do if pkg.lib == nil && pkg.dir != "" do append(&project_dirs, pkg.dir)
		for pkg in c.packages {
			if pkg.lib != nil || pkg.ast == nil do continue
			dir := pkg.dir != "" ? pkg.dir : root
			named := make([dynamic]string, context.temp_allocator)
			for link in pkg.ast.links do if strings.has_suffix(link.path, ".c") || strings.has_suffix(link.path, ".h") do append(&named, link.path)
			append(&named, ..pkg.ast.includes[:])
			for name in named {
				// A whole path or a system's header is found where the C compiler looks, and isn't one of these.
				if strings.has_prefix(name, "/") || strings.has_prefix(name, "<") do continue
				whole, _ := filepath.clean(fmt.tprintf("%s/%s", dir, name), context.temp_allocator)
				beside := strings.clone(filepath.dir(whole))
				if !slice.contains(project_dirs[:], beside) do append(&project_dirs, beside)
			}
		}
	}
	for dir in project_dirs do if strings.has_prefix(path, dir) && (len(path) == len(dir) || path[len(dir)] == '/') do return true
	return false
}

// How a file is: a hash of its text, or its size and time, or that it isn't there. `now` reads it again, past what this process has seen.
file_state :: proc(path: string, now := false) -> string {
	if !now {
		if state, seen := file_states[path]; seen do return state
	}
	state := "missing"
	if info, err := os.stat(path, context.temp_allocator); err == nil {
		if !in_project(path) {
			state = fmt.aprintf("%d %d", info.size, time.to_unix_nanoseconds(info.modification_time))
		} else if file, read := c_files_read[path]; read && file.found && !now {
			state = fmt.aprintf("%016x", text_hash(file.text))
		} else if data, read_err := os.read_entire_file(path, context.temp_allocator); read_err == nil {
			state = fmt.aprintf("%016x", text_hash(string(data)))
		}
	}
	if !now do file_states[strings.clone(path)] = state
	return state
}

// The files on a list, each as it is: part of an object's name.
deps_states :: proc(paths: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for path in paths do fmt.sbprintf(&b, "%s\x00%s\x00", path, file_state(path))
	return strings.to_string(b)
}

// What the last compile read, as `deps_list_write` kept it, or nothing.
deps_list_read :: proc(list: string) -> []string {
	data, err := os.read_entire_file(list, context.allocator)
	if err != nil do return nil
	paths := make([dynamic]string)
	text := string(data)
	for line in strings.split_lines_iterator(&text) do if line != "" do append(&paths, line)
	return paths[:]
}

deps_list_write :: proc(list: string, paths: []string) {
	if slice.equal(deps_list_read(list), paths) do return
	write_atomic(list, strings.join(paths, "\n", context.temp_allocator), "\n")
}

// The files a make rule from `-MD` names after its target, each whole and cleaned, without those in `leave_out`'s directory, which the compiler wrote itself
// and names by what's in them. A space in a name is `\ `, a `$` is `$$`, and a line goes on after a `\` at its end.
deps_of :: proc(depfile, leave_out: string) -> []string {
	data, err := os.read_entire_file(depfile, context.temp_allocator)
	if err != nil do return nil
	text := string(data)
	colon := strings.index(text, ": ")
	if colon < 0 do colon = strings.index(text, ":\n")
	if colon < 0 do return nil
	cwd, _ := os.get_working_directory(context.temp_allocator)
	paths := make([dynamic]string)
	word := strings.builder_make(context.temp_allocator)
	end_word :: proc(word: ^strings.Builder, paths: ^[dynamic]string, cwd, leave_out: string) {
		if strings.builder_len(word^) == 0 do return
		name := strings.to_string(word^)
		whole := filepath.is_abs(name) ? name : fmt.tprintf("%s/%s", cwd, name)
		path, _ := filepath.clean(whole, context.allocator)
		strings.builder_reset(word)
		if leave_out != "" && strings.has_prefix(path, leave_out) && len(path) > len(leave_out) && path[len(leave_out)] == '/' do return
		append(paths, path)
	}
	for i := colon + 1; i < len(text); i += 1 {
		ch := text[i]
		switch {
		case ch == '\\' && i + 1 < len(text) && text[i + 1] == '\n':
			end_word(&word, &paths, cwd, leave_out)
			i += 1
		case ch == '\\' && i + 1 < len(text) && (text[i + 1] == ' ' || text[i + 1] == '#'):
			strings.write_byte(&word, text[i + 1])
			i += 1
		case ch == '$' && i + 1 < len(text) && text[i + 1] == '$':
			strings.write_byte(&word, '$')
			i += 1
		case ch == ' ' || ch == '\t' || ch == '\r':
			end_word(&word, &paths, cwd, leave_out)
		case ch == '\n':
			end_word(&word, &paths, cwd, leave_out)
			i = len(text) // one rule: without `-MP` there are no others
		case:
			strings.write_byte(&word, ch)
		}
	}
	end_word(&word, &paths, cwd, leave_out)
	slice.sort(paths[:])
	unique := slice.unique(paths[:])
	return unique
}

// Whether a file on the list may have changed while it was read. One that was looked at before is looked at again; any other one, which the C compiler
// found where nothing said it would, was last changed after the compile began, or so near it that the kernel's clock can't say. The cache's own files
// are written once, by name, and don't count.
deps_moved :: proc(paths: []string, started: time.Time, cache: string) -> bool {
	for path in paths {
		if strings.has_prefix(path, cache) do continue
		if before, seen := file_states[path]; seen {
			if before != file_state(path, now = true) do return true
			continue
		}
		info, err := os.stat(path, context.temp_allocator)
		if err != nil || time.diff(started, info.modification_time) > -10 * time.Millisecond do return true
	}
	return false
}

// The name an object compiled as `d` is kept under, from what it read: `object` stays empty if something changed meanwhile.
finish_deps :: proc(d: ^C_Deps_Compile) {
	paths := deps_of(d.depfile, d.program)
	os.remove(d.depfile)
	if paths == nil || deps_moved(paths, d.started, d.cache) do return
	deps_list_write(d.list, paths)
	d.object = fmt.aprintf("%s%016x.o", d.stem, xxhash.XXH3_64(transmute([]u8)strings.concatenate({d.seed, deps_states(paths)}, context.temp_allocator)))
	_ = os.link(d.private, d.object)
}

// Whether any of these files, the program's or a package's, has `word` in its text, read once by this process. A file in the cache is the runtime's
// or a library's, which `mentions_in_libraries` reads where it's built in, and a system header isn't read.
mentions_in_files :: proc(paths: []string, cache, word: string) -> bool {
	for path in paths {
		if strings.has_prefix(path, cache) || !in_project(path) do continue
		file, read := c_files_read[path]
		if !read {
			file = C_Include{path = strings.clone(path)}
			if data, err := os.read_entire_file(file.path, context.allocator); err == nil do file.text, file.found = string(data), true
			c_files_read[file.path] = file
		}
		if file.found && c_mentions(file.text, word) do return true
	}
	return false
}

// Whether C's text has `word` as a name, outside its comments, strings and characters.
c_mentions :: proc(text, word: string) -> bool {
	if !strings.contains(text, word) do return false
	is_name :: proc(b: u8) -> bool {return b == '_' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9'}
	for i := 0; i < len(text); {
		switch {
		case strings.has_prefix(text[i:], "//"):
			end := strings.index_byte(text[i:], '\n')
			i = end < 0 ? len(text) : i + end
		case strings.has_prefix(text[i:], "/*"):
			end := strings.index(text[i + 2:], "*/")
			i = end < 0 ? len(text) : i + 2 + end + 2
		case text[i] == '"' || text[i] == '\'':
			quote := text[i]
			i += 1
			for i < len(text) && text[i] != quote && text[i] != '\n' {
				if text[i] == '\\' do i += 1
				i += 1
			}
			i += 1
		case is_name(text[i]):
			start := i
			for i < len(text) && is_name(text[i]) do i += 1
			if text[start:i] == word do return true
		case:
			i += 1
		}
	}
	return false
}
