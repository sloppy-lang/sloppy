package sloppy

import "core:fmt"
import "core:hash/xxhash"
import "core:mem"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:thread"

// What a lowering leaves behind, in a form the next build can read: see `Lab_Keep_Mode`. A file holds one body after another, each with
// all that's its own, and then a list of where each is. A build adds what it lowered at the end with a new list, so nothing that stays has to
// be written again. Once most of the file is bodies nothing has used, it's written anew with those this build did.
//
// A type is found again by what it's named, with its arguments. What a lowering asks of the rest of the generator is kept in the order it
// asked, and asked again. Anything here that can't be found or comes out with another name means the body is lowered as if it was new. So
// does a body that isn't what was written, which its hash says, as after a machine that stopped while the file was being written.

@(private = "file")
MAGIC :: 0x3830_5942_4c53 // "SLBY08"

// What a body says, and the text it names.
@(private = "file")
Saved_Writer :: struct {
	body:  [dynamic]u8,
	texts: [dynamic]u8,
	seen:  [1024]struct {text: string, at: u32, body: int}, // text written lately, by where it is in memory
	count: int,
}

Lab_Saving :: struct {
	using writer: Saved_Writer, // of the body being lowered, but for the functions themselves: see `lab_saving_write`
	file:    []u8, // the last build's
	settings: u64,
	shifted: u64, // the numbers that weren't what they'd be alone: see `lab_saving_stands`
	bodies:  map[u64]u64, // where each is in it, by its key
	said:    [dynamic]u8, // what `writer` wrote, one body after another
	added:   [dynamic]Saved_Body,
	called:  [dynamic][2]string, // the instance and symbol of each call in those, as the lowering left them
	places:  [dynamic]Saved_Place, // and constants that were given a value since
	functions: []Lab_Function,
	data:    []Lab_Data,
	path:    string,
	now_shifted: u64,
	worker:  ^thread.Thread,
	arena:   Bump,
	used:    [dynamic]struct {key: u64, at, size: int}, // what this build has taken from the file
	names:   [dynamic]string, // what ops and kinds are called
	opcodes: [dynamic]u8, // the instruction each of those names, once looked up: see `opcode_of`
	kind_codes: [dynamic]u8, // and the kind: see `get_kind`
	words:   [256]struct {text: string, at: u8},
	instances: map[string]^Instance, // by their C names
	externs: map[string]^Fn_Info,
	types:   map[u64]^Type, // of the interned ones, by `lab_kept_type`
	infos:   map[u64]^Named_Info, // what they're declared as
	typed:   int, // how many have been put there
	// The body being lowered.
	on:      bool,
	refused: string, // why it can't be kept
	depth:   int, // in something that's asked again as a whole
	from:    int, // its first function
	asks:    [dynamic]u64, // its types
	kinds:   [dynamic]u8, // and what's said of each
	interned: int, // how many there were before it
	grown:   [5]int, // how much of what's been written is accounted for
	before:  [5]int,
	forward: [dynamic]bool, // each time its entry was asked for, and whether as an option's
	reused, lowered: int,
}

@(private = "file")
Ask :: enum u8 {End, Box, Where, Id, Conversion, Need, Function}

Saved_Body :: struct {
	key:      u64,
	at, size: int, // in `said`
	from, to: int, // its functions
}

Saved_Place :: struct {
	function, op: int,
	value: i64,
}

// An op as it's kept. A few have a value as well, which follow in their order.
@(private = "file")
Saved_Op :: struct {
	op, kind: u8,
	valued:   bool,
	a, b, target, line, at_line: i32,
}

@(private = "file")
HEAD :: 24 // what it is, what it was made with, and where its list is

lab_saving_start :: proc(path: string, settings: u64) -> ^Lab_Saving {
	s := new(Lab_Saving)
	s.settings = settings
	append(&s.names, "")
	if lab_saving_anew do return s
	data := saved_file_open(path)
	r := Reader{data = data}
	if get(&r, u64) != MAGIC || get(&r, u64) != settings do return s
	r.at = int(min(get(&r, u64), u64(len(data))))
	whole := get(&r, u64)
	size := int(get(&r, u32))
	if r.bad || r.at + size > len(data) || xxhash.XXH3_64(data[r.at:][:size]) != whole do return s
	s.shifted = get(&r, u64)
	for left := int(get(&r, u32)); left > 0; left -= 1 {
		n := int(get(&r, u32))
		append(&s.names, string(data[r.at:][:n]))
		r.at += n
	}
	count := int(get(&r, u32))
	reserve(&s.bodies, count + count / 4)
	for _ in 0 ..< count {
		key, at := get(&r, u64), get(&r, u64)
		s.bodies[key] = at
	}
	s.file = data
	return s
}

// Whether what was reused can stand. A number two things would have goes to the first, so which of them has another depends on the whole
// program, and a kept body says the numbers it had. It's rare that any do, and rarer that it's others than last time.
lab_saving_stands :: proc(s: ^Lab_Saving, shifted: u64) -> bool {return s.reused == 0 || s.shifted == shifted}

// Set for a pass that has to lower everything, as what was kept didn't stand.
lab_saving_anew: bool

lab_saving_finish :: proc(g: ^Gen, path: string) {
	s := g.lab_saving
	if path == "" || len(s.added) == 0 do return
	s.path, s.now_shifted, s.functions, s.data = path, g.shifted_ids, g.lab[:], g.lab_data[:]
	lab_saving_now = s
	when ODIN_OS == .WASI do return
	else {
		s.worker = start_thread(s, proc(s: ^Lab_Saving) {
			context.allocator = bump_allocator(&s.arena)
			context.temp_allocator = context.allocator
			lab_saving_write(s)
		})
	}
}

// The writing that a build hasn't waited for yet. It reads the functions, so it's over before anything uses their memory for something else.
lab_saving_now: ^Lab_Saving

lab_saving_wait :: proc() {
	s := lab_saving_now
	if s == nil do return
	when ODIN_OS != .WASI {
		thread.join(s.worker)
		thread.destroy(s.worker)
	}
	lab_saving_now = nil
}

// On a thread of its own, as putting every body of a program away takes as long as a tenth of lowering them, and nothing waits for it.
@(private = "file")
lab_saving_write :: proc(s: ^Lab_Saving) {
	// An array grows where it was made, and that's the main thread's to use.
	names := make([dynamic]string, 0, 256)
	append(&names, ..s.names[:])
	s.names = names
	w: Saved_Writer
	values: [dynamic]i64
	out := make([dynamic]u8, 0, 32 * mem.Megabyte)
	starts := make([]int, len(s.added))
	called, places := s.called[:], s.places[:]
	for it, i in s.added {
		starts[i] = len(out)
		put(&out, u64(0)); put(&out, u32(0))
		put(&out, u32(it.size))
		append(&out, ..s.said[it.at:][:it.size])
		w.count += 1
		clear(&w.body); clear(&w.texts)
		for &f, at in s.functions[it.from:it.to] {
			mine := 0
			for mine < len(places) && places[mine].function == it.from + at do mine += 1
			lab_save_code(s, &w, &f, called[:len(f.calls)], places[:mine], &values)
			called, places = called[len(f.calls):], places[mine:]
		}
		put(&out, u32(len(w.texts)))
		append(&out, ..w.texts[:])
		append(&out, ..w.body[:])
		from := starts[i] + 12
		hash, size := u64(xxhash.XXH3_64(out[from:])), u32(len(out) - from)
		mem.copy(&out[starts[i]], &hash, 8)
		mem.copy(&out[starts[i] + 8], &size, 4)
	}
	// What a word is has a byte, and there are some fifty.
	if len(s.names) > 255 do return

	base := len(s.file)
	live := len(out)
	for it in s.used do live += it.size
	head := make([dynamic]u8, 0, HEAD)
	list := make([dynamic]u8, 0, 1 << 17)
	write_list :: proc(s: ^Lab_Saving, list: ^[dynamic]u8, count: int) {
		put(list, u64(0)); put(list, u32(0)) // its hash and size
		put(list, s.now_shifted)
		put(list, u32(len(s.names) - 1))
		for name in s.names[1:] {
			put(list, u32(len(name)))
			append(list, name)
		}
		put(list, u32(count))
	}
	end_list :: proc(s: ^Lab_Saving, list: ^[dynamic]u8, starts: []int, base: int) {
		for it, i in s.added {put(list, it.key); put(list, u64(base + starts[i]))}
		rest := list[12:]
		hash, size := u64(xxhash.XXH3_64(rest)), u32(len(rest))
		mem.copy(&list[0], &hash, 8)
		mem.copy(&list[8], &size, 4)
	}
	put(&head, u64(MAGIC)); put(&head, s.settings)
	if base > 0 && base <= 3 * live + lab_saved_spare {
		put(&head, u64(base + len(out)))
		write_list(s, &list, len(s.bodies) + len(s.added))
		for key, at in s.bodies {put(&list, key); put(&list, at)}
		end_list(s, &list, starts, base)
		saved_file_add(s.path, base, s.file[:HEAD], head[:], out[:], list[:])
		return
	}
	kept := make([dynamic]u8, 0, live)
	write_list(s, &list, len(s.used) + len(s.added))
	for it in s.used {
		put(&list, it.key); put(&list, u64(HEAD + len(kept)))
		append(&kept, ..s.file[it.at:][:it.size])
	}
	end_list(s, &list, starts, HEAD + len(kept))
	put(&head, u64(HEAD + len(kept) + len(out)))
	if make_directories(filepath.dir(s.path)) == nil do try_write_atomic(s.path, string(head[:]), string(kept[:]), string(out[:]), string(list[:]))
}

// How much of a file can be bodies nothing uses, beyond three times what's used.
lab_saved_spare := 16 * mem.Megabyte

// ---- Writing

@(private = "file")
put :: #force_inline proc(b: ^[dynamic]u8, v: $T) {
	at := len(b)
	non_zero_resize(b, at + size_of(T))
	(^T)(&b[at])^ = v
}

// Text goes in a body once for each place it's at in memory, near enough.
@(private = "file")
put_text :: proc(s: ^Saved_Writer, text: string) {
	if len(text) == 0 {put(&s.body, u64(0)); return}
	slot := &s.seen[(uintptr(raw_data(text)) >> 3) % len(s.seen)]
	// Memory can be used again for something else, so it's what was written that has to be the same.
	if slot.body != s.count || raw_data(slot.text) != raw_data(text) || len(slot.text) != len(text) || string(s.texts[slot.at:][:len(text)]) != text {
		slot^ = {text, u32(len(s.texts)), s.count}
		append(&s.texts, text)
	}
	put(&s.body, slot.at); put(&s.body, u32(len(text)))
}

@(private = "file")
word :: proc(s: ^Lab_Saving, text: string) -> u8 {
	if len(text) == 0 do return 0
	slot := &s.words[(uintptr(raw_data(text)) ~ uintptr(len(text))) % len(s.words)]
	if raw_data(slot.text) == raw_data(text) && len(slot.text) == len(text) && s.names[slot.at] == text do return slot.at
	at := -1
	for name, i in s.names do if name == text {at = i; break}
	if at < 0 {
		at = len(s.names)
		append(&s.names, strings.clone(text))
	}
	if at > 255 {s.refused = "names"; return 0}
	slot^ = {text, u8(at)}
	return u8(at)
}

@(private = "file")
put_type :: proc(g: ^Gen, t: ^Type) {
	s := g.lab_saving
	if t == nil {put(&s.body, u16(0xffff)); return}
	put(&s.body, u16(ask_type(g, lab_canon(t))))
}

// The number of a type among those the body's lowering asked for. One it was the first to make isn't there yet when the next build comes to
// the body, so how to make it follows, after what it's made of.
@(private = "file")
ask_type :: proc(g: ^Gen, t: ^Type) -> int {
	s := g.lab_saving
	h := lab_kept_type(g.lab_keeping, t)
	for had, i in s.asks do if had == h do return i
	parts := make([dynamic]u16, context.temp_allocator)
	made := int(t.canon_id) > s.interned
	if made {
		#partial switch t.kind {
		case .Named, .Variant: for a in t.args do append(&parts, u16(ask_type(g, lab_canon(a))))
		case .Fn:
			for p in t.params do append(&parts, u16(ask_type(g, lab_canon(p))))
			append(&parts, u16(ask_type(g, lab_canon(t.ret))))
		case: made = false
		}
	}
	append(&s.asks, h)
	put(&s.kinds, h)
	put(&s.kinds, made)
	if made {
		put(&s.kinds, t.kind)
		put(&s.kinds, t.info == nil ? 0 : lab_kept_name(g.lab_keeping, t.info))
		put(&s.kinds, i32(t.variant)); put(&s.kinds, t.taken_apart); put(&s.kinds, t.mutable)
		put(&s.kinds, u16(len(parts)))
		for p in parts do put(&s.kinds, p)
	}
	return len(s.asks) - 1
}

@(private = "file")
put_table :: proc(g: ^Gen, m: map[string]$T, each: proc(g: ^Gen, it: T)) {
	put(&g.lab_saving.body, u32(len(m)))
	for name, it in m {
		put_text(g.lab_saving, name)
		each(g, it)
	}
}

// From `lab_publish`, before its literals get this build's numbers.
lab_save_function :: proc(l: ^Lab_Lowering, cleanup: bool) {
	g := l.gen
	s := g.lab_saving
	if s == nil || !s.on do return
	put(&s.body, Ask.Function)
	put(&s.body, cleanup)
	lab_save_tables(l)
}

@(private = "file")
put_types :: proc(g: ^Gen, types: []^Type) {
	put(&g.lab_saving.body, u16(len(types)))
	for t in types do put_type(g, t)
}

// A C type is found by the type it's for.
@(private = "file")
put_c_type :: proc(g: ^Gen, ct: ^C_Type) {
	if ct != nil && (ct.type == nil || lab_box_ctype(ct.type) != ct) do g.lab_saving.refused = "a C type"
	put_type(g, ct == nil ? nil : ct.type)
}

@(private = "file")
put_instance :: proc(g: ^Gen, inst: ^Instance) {
	if inst != nil && g.lab_saving.instances[inst.name] != inst do g.lab_saving.refused = "an instance"
	put_text(g.lab_saving, inst == nil ? "" : inst.name)
}

// What's saved of a table is what ended up in the generator's, so the C an entry stands for is there and needn't be made again.
@(private = "file")
lab_save_tables :: proc(l: ^Lab_Lowering) {
	g := l.gen
	s := g.lab_saving
	b := &s.body
	put_table(g, l.shapes, proc(g: ^Gen, it: Lab_Shape) {
		b := &g.lab_saving.body
		put(b, it.op); put(b, i64(it.index)); put(b, i64(it.held))
		put_text(g.lab_saving, it.field)
		put_type(g, it.type); put_type(g, it.other)
	})
	put_table(g, l.lists, proc(g: ^Gen, it: Lab_List) {
		put(&g.lab_saving.body, it.op)
		put_text(g.lab_saving, it.key); put_text(g.lab_saving, it.at)
		put_type(g, it.item)
	})
	put_table(g, l.option_abis, proc(g: ^Gen, it: ^Instance) {put_instance(g, it)})
	put_table(g, l.unions, proc(g: ^Gen, it: Lab_Union) {
		put_type(g, it.type)
		put(&g.lab_saving.body, i32(it.index)); put(&g.lab_saving.body, i32(it.held))
	})
	put_table(g, l.closures, proc(g: ^Gen, it: Lab_Closure) {
		s := g.lab_saving
		put_text(s, it.entry); put_text(s, it.env); put_text(s, it.drop); put_text(s, it.list)
		put(&s.body, it.slots); put(&s.body, i32(it.captures))
		put_type(g, it.signature); put_types(g, it.options); put_c_type(g, it.boxed); put_type(g, it.atom_option)
	})
	put(b, u32(len(l.results)))
	for name, own in l.results {
		it := g.lab_results[name]
		put_text(s, name)
		put(b, it.op); put(b, i32(it.member))
		put(b, own.reuse) // not what it came to with every other body's
		put_text(s, it.convert); put_text(s, it.refusal); put_text(s, it.field)
		put_type(g, it.type); put_type(g, it.from); put_type(g, it.signature); put_type(g, it.field_type)
		put_instance(g, it.instance)
	}
	put(b, u32(len(l.externs)))
	for name in l.externs {
		it := g.lab_externs[name]
		id := lab_extern_id(it.f)
		if lab_saved_externs(s)[id] != it.f do s.refused = "an extern"
		put_text(s, name); put_text(s, id)
		put_text(s, it.name); put_text(s, it.location); put_text(s, it.abi)
		put(b, it.sql); put(b, it.deferred)
	}
	put_table(g, l.box_sites, proc(g: ^Gen, it: Lab_Box) {
		s := g.lab_saving
		put_text(s, it.name); put_text(s, it.drop); put_text(s, it.key); put_text(s, lab_kind_names[it.kind]); put_text(s, it.layout)
		put_type(g, it.type); put_c_type(g, it.ct)
		put(&s.body, it.rep); put(&s.body, it.root)
	})
	put_table(g, l.dispatches, proc(g: ^Gen, it: Lab_Dispatch) {
		s := g.lab_saving
		put_text(s, it.name); put_text(s, it.fn_cast); put(&s.body, i32(it.slot))
		put_type(g, it.iface); put_types(g, it.params); put_type(g, it.ret); put_type(g, it.result_ret); put_type(g, it.ask.target)
		put(&s.body, u16(len(it.ask.cases)))
		for x in it.ask.cases {put(&s.body, i32(x.member)); put_text(s, x.name); put(&s.body, x.lookup)}
	})
	named :: proc(s: ^Lab_Saving, names: map[string]$T, made: map[string]string) {
		put(&s.body, u32(len(names)))
		for name in names {put_text(s, name); put_text(s, made[name])}
	}
	named(s, l.float_ops, g.lab_float_ops)
	named(s, l.globals, g.lab_globals)
	named(s, l.static_loads, g.lab_globals)
	named(s, l.iface_globals, g.lab_iface_globals)
	named(s, l.same_panics, g.lab_same_panics)
	named(s, l.formats, g.lab_formats)
	named(s, l.assert_formats, g.lab_formats)
	put(b, u32(len(l.math) + len(l.conversions) + len(l.decimals)))
	for x in l.math {put_text(s, x.name); put_text(s, g.lab_math[x.name])}
	for x in l.conversions {put_text(s, x.name); put_text(s, g.lab_math[x.name])}
	for x in l.decimals {put_text(s, x.name); put_text(s, g.lab_math[x.name])}
	sum :: proc(g: ^Gen, name: string) {
		s, it := g.lab_saving, g.lab_sums[name] or_else {}
		put_text(s, it.at == "" ? "" : name) // nothing for one without
		if it.at == "" do return
		put(&s.body, it.convert); put(&s.body, it.op); put(&s.body, it.from); put(&s.body, it.to)
		put_text(s, it.name); put_text(s, it.at); put(&s.body, it.caller)
	}
	put(b, u32(len(l.formats) + len(l.assert_formats)))
	for name, t in l.formats {put_text(s, name); put_type(g, t)}
	for name, t in l.assert_formats {put_text(s, name); put_type(g, t)}
	put(b, u32(len(l.math) + len(l.conversions)))
	for x in l.math do sum(g, x.name)
	for x in l.conversions do sum(g, x.name)
}

@(private = "file")
lab_extern_id :: proc(f: ^Fn_Info) -> string {
	if f == nil do return ""
	return fmt.tprintf("%s:%s:%s.%s", f.pkg != nil ? f.pkg.path : "", f.library, f.owner != nil ? f.owner.name : "", f.name)
}

// Every `extern` there is. What has no body has no instance to find it by.
@(private = "file")
lab_saved_externs :: proc(s: ^Lab_Saving) -> map[string]^Fn_Info {
	if s.externs != nil do return s.externs
	s.externs = make(map[string]^Fn_Info)
	add :: proc(s: ^Lab_Saving, pkg: ^Package) {
		if pkg == nil do return
		for _, f in pkg.fns do if f.decl != nil && f.decl.is_extern do s.externs[strings.clone(lab_extern_id(f))] = f
	}
	add(s, c.prelude)
	for pkg in c.packages do add(s, pkg)
	return s.externs
}

// A function as the lowering left it, which `lab_bridges` has been at since.
@(private = "file")
lab_save_code :: proc(s: ^Lab_Saving, w: ^Saved_Writer, f: ^Lab_Function, called: [][2]string, places: []Saved_Place, values: ^[dynamic]i64) {
	b := &w.body
	put_text(w, f.name)
	put_text(w, f.file)
	put_text(w, f.display)
	put_text(w, f.frame)
	put(b, i32(f.line))
	put(b, word(s, lab_kind_names[f.result]))
	put(b, u16(len(f.params)))
	for p, i in f.params {put(b, word(s, lab_kind_names[p])); put(b, f.takes[i])}
	put(b, u16(len(f.records)))
	for r in f.records do put_text(w, r)
	put(b, u16(len(f.names)))
	for n in f.names {
		put_text(w, n.name); put(b, i32(n.op)); put(b, i32(n.line)); put(b, u8(n.shown)); put(b, n.local); put(b, n.boxed); put(b, n.kept)
		put(b, u16(len(n.more)))
		for m in n.more do put(b, i32(m))
		put(b, u16(len(n.gone)))
		for m in n.gone do put(b, i32(m))
		put(b, u16(len(n.env)))
		for e in n.env {put_text(w, e.name); put(b, e.kept); put(b, u8(e.how))}
	}
	put(b, u32(len(f.fields)))
	for x in f.fields {
		put_text(w, x.owner); put_text(w, x.member); put_text(w, lab_kind_names[x.result]); put_text(w, x.record)
		put(b, x.mutable)
	}
	words, args, records := 0, 0, 0
	for c in f.calls {words += len(c.params); args += len(c.args); records += len(c.records)}
	put(b, u32(len(f.calls))); put(b, u32(words)); put(b, u32(args)); put(b, u32(records))
	for c, i in f.calls {
		put_text(w, called[i][0]); put_text(w, called[i][1])
		put(b, word(s, lab_kind_names[c.result]))
		put(b, c.deferred); put(b, c.no_release); put(b, c.immortal); put(b, c.lent)
		put(b, u8(len(c.params))); put(b, u8(len(c.takes))); put(b, u8(len(c.args))); put(b, u8(len(c.records)))
		for p in c.params do put(b, word(s, lab_kind_names[p]))
		for t in c.takes do put(b, t)
		for a in c.args do put(b, i32(a))
		for r in c.records do put_text(w, r)
	}
	put(b, u32(len(f.code)))
	at := len(b)
	non_zero_resize(b, at + len(f.code) * size_of(Saved_Op))
	// Two calls can share a constant, and the first to change it knew what it was.
	places := places
	slice.stable_sort_by(places, proc(a, b: Saved_Place) -> bool {return a.op < b.op})
	valued, literals := 0, 0
	for op, i in f.code {
		value := op.value
		if len(places) > 0 && places[0].op == i {
			value = places[0].value
			for len(places) > 0 && places[0].op == i do places = places[1:]
		}
		it := Saved_Op{word(s, lab_op_names[op.op]), word(s, lab_kind_names[op.kind]), value != 0, i32(op.a), i32(op.b), i32(op.target), i32(op.line), op.at_line}
		mem.copy_non_overlapping(&b[at + i * size_of(Saved_Op)], &it, size_of(Saved_Op))
		if value != 0 {
			valued += 1
			append(values, value)
		}
		if op.op == .Literal do literals += 1
	}
	put(b, u32(valued))
	for value in values do put(b, value)
	clear(values)
	put(b, u32(literals))
	if literals > 0 do for op, i in f.code do if op.op == .Literal {put(b, u32(i)); put_text(w, string(s.data[op.a].bytes))}
}

// Before `lab_bridges` changes a function's calls and the constants in them.
lab_saving_called :: proc(s: ^Lab_Saving, f: ^Lab_Function) {
	for c in f.calls do append(&s.called, [2]string{c.instance, c.symbol})
}
lab_saving_place :: proc(s: ^Lab_Saving, function, op: int, value: i64) {append(&s.places, Saved_Place{function, op, value})}

// Something a lowering asks of the generator, around which what's written is accounted for. `put_ask` says what it was, if it's not part of
// something that's asked again as a whole.
lab_ask_begin :: proc(g: ^Gen) -> [5]int {
	s := g.lab_saving
	if s == nil || !s.on do return {}
	s.depth += 1
	return s.depth == 1 ? lab_sizes(g) : {}
}

lab_ask_end :: proc(g: ^Gen, was: [5]int) -> bool {
	s := g.lab_saving
	if s == nil || !s.on do return false
	s.depth -= 1
	if s.depth != 0 do return false
	s.grown += lab_sizes(g) - was
	return true
}

lab_ask_box :: proc(g: ^Gen, ct: ^C_Type) {
	put(&g.lab_saving.body, Ask.Box)
	put_type(g, ct.type)
	put_text(g.lab_saving, ct.held_drop)
}
lab_ask_where :: proc(g: ^Gen, text, name: string) {
	put(&g.lab_saving.body, Ask.Where)
	put_text(g.lab_saving, text); put_text(g.lab_saving, name)
}
lab_ask_id :: proc(g: ^Gen, identity: string, id: int) {
	put(&g.lab_saving.body, Ask.Id)
	put_text(g.lab_saving, identity); put(&g.lab_saving.body, i32(id))
}
lab_ask_conversion :: proc(g: ^Gen, from, to: ^Type, name: string) {
	put(&g.lab_saving.body, Ask.Conversion)
	put_type(g, from); put_type(g, to); put_text(g.lab_saving, name)
}

lab_ask_need :: proc(g: ^Gen, name: string, plain: bool) {
	if !plain {g.lab_saving.refused = "needs a function"; return}
	put(&g.lab_saving.body, Ask.Need)
	put_text(g.lab_saving, name)
}

lab_save_begin :: proc(g: ^Gen) {
	s := g.lab_saving
	s.on, s.refused, s.depth, s.from = true, "", 0, len(g.lab)
	s.count += 1
	s.grown, s.before = {}, lab_sizes(g)
	s.interned = len(g.interned)
	s.lowered += 1
	clear(&s.body); clear(&s.texts); clear(&s.asks); clear(&s.kinds); clear(&s.forward)
}

// What's kept beside the functions is what the caller makes of it: an entry's C, or a callback's.
lab_save_end :: proc(g: ^Gen, key: u64, lowered: bool, text, symbol: string, direct: bool, callback: Lab_Callback_Entry, entered: u8) {
	s := g.lab_saving
	s.on = false
	if s.refused == "" && lab_sizes(g) - s.before != s.grown do s.refused = "unaccounted"
	if s.refused != "" do return
	b := &s.body
	put(b, Ask.End)
	put(b, lowered)
	put_text(s, text); put_text(s, symbol)
	put(b, direct); put(b, entered)
	put(b, u8(len(s.forward)))
	for x in s.forward do put(b, x)
	if entered != 0 {
		put_text(s, callback.name); put_text(s, callback.target)
		put(b, callback.count); put(b, callback.args); put(b, callback.offsets)
		put(b, callback.unit); put(b, callback.u32); put(b, callback.option)
	}
	for f in g.lab[s.from:] do for c in f.calls do if len(c.params) > 255 || len(c.takes) > 255 || len(c.args) > 255 || len(c.records) > 255 do return
	at := len(s.said)
	put(&s.said, u32(len(s.texts)))
	append(&s.said, ..s.texts[:])
	put(&s.said, u16(len(s.asks)))
	append(&s.said, ..s.kinds[:])
	append(&s.said, ..s.body[:])
	append(&s.added, Saved_Body{key, at, len(s.said) - at, s.from, len(g.lab)})
}

// ---- Reading

@(private = "file")
Reader :: struct {
	data:  []u8,
	texts: []u8,
	at:    int,
	bad:   bool,
}

@(private = "file")
get :: #force_inline proc(r: ^Reader, $T: typeid) -> (v: T) {
	if r.at + size_of(T) > len(r.data) {r.bad = true; return}
	v = (^T)(&r.data[r.at])^
	r.at += size_of(T)
	return
}

@(private = "file")
get_text :: #force_inline proc(r: ^Reader) -> string {
	at, n := int(get(r, u32)), int(get(r, u32))
	if n == 0 do return ""
	if at + n > len(r.texts) {r.bad = true; return ""}
	return string(r.texts[at:][:n])
}

@(private = "file")
get_texts :: proc(r: ^Reader) -> bool {
	n := int(get(r, u32))
	if r.bad || r.at + n > len(r.data) do return false
	r.texts = r.data[r.at:][:n]
	r.at += n
	return true
}

// The instruction a name in the file is, if it's one.
@(private = "file")
opcode_of :: proc(s: ^Lab_Saving, i: u8) -> (Lab_Opcode, bool) {
	UNSEEN, NONE :: 0xfe, 0xff
	for len(s.opcodes) < len(s.names) do append(&s.opcodes, UNSEEN)
	if s.opcodes[i] == UNSEEN {
		s.opcodes[i] = NONE
		for name, code in lab_op_names do if name == s.names[i] {s.opcodes[i] = u8(code); break}
	}
	return Lab_Opcode(s.opcodes[i]), s.opcodes[i] != NONE
}

// The kind a name in the file is, if it's one.
@(private = "file")
kind_of :: proc(s: ^Lab_Saving, i: u8) -> (Lab_Kind, bool) {
	UNSEEN, NONE :: 0xfe, 0xff
	for len(s.kind_codes) < len(s.names) do append(&s.kind_codes, UNSEEN)
	if s.kind_codes[i] == UNSEEN {
		s.kind_codes[i] = NONE
		for name, kind in lab_kind_names do if name == s.names[i] {s.kind_codes[i] = u8(kind); break}
	}
	return Lab_Kind(s.kind_codes[i]), s.kind_codes[i] != NONE
}

@(private = "file")
get_kind :: proc(s: ^Lab_Saving, r: ^Reader) -> Lab_Kind {
	i := get(r, u8)
	if int(i) >= len(s.names) {r.bad = true; return .Void}
	kind, ok := kind_of(s, i)
	if !ok do r.bad = true
	return kind
}

// A kind written as text.
@(private = "file")
text_kind :: proc(r: ^Reader, text: string) -> Lab_Kind {
	for name, kind in lab_kind_names do if name == text do return kind
	r.bad = true
	return .Void
}


@(private = "file")
get_type :: proc(r: ^Reader, types: []^Type) -> ^Type {
	i := int(get(r, u16))
	if i == 0xffff do return nil
	if i >= len(types) {r.bad = true; return nil}
	return types[i]
}

Lab_Reused :: struct {
	lowered: bool, // or it was found that it can't be
	text, symbol: string,
	direct: bool,
	entered: u8,
	callback: Lab_Callback_Entry,
	forward: [4]bool,
	forwards: int,
	function: int, // its own, which is the last it published, in `g.lab`
}

// Everything a kept body's lowering did, done again. Nothing is left in `g.lab` if it can't be.
lab_reuse :: proc(g: ^Gen, key: u64) -> (it: Lab_Reused, ok: bool) {
	s := g.lab_saving
	at, kept := s.bodies[key]
	if !kept do return
	from := len(g.lab)
	cleanups := g.lab_cleanups
	defer if !ok {
		resize(&g.lab, from)
		g.lab_cleanups = cleanups
	}
	r := Reader{data = s.file, at = int(min(at, u64(len(s.file))))}
	whole, size := get(&r, u64), int(get(&r, u32))
	if r.bad || r.at + size > len(s.file) || xxhash.XXH3_64(s.file[r.at:][:size]) != whole do return
	all := s.file[r.at:][:size]
	r.data, r.at = all, 0
	said := int(get(&r, u32))
	if r.bad || r.at + said > size do return
	code := Reader{data = all[r.at + said:]}
	r.data, r.at = all[r.at:][:said], 0
	if !get_texts(&r) || !get_texts(&code) do return
	n := int(get(&r, u16))
	types := make([]^Type, n, context.temp_allocator)
	for &t, i in types {
		h, made := get(&r, u64), get(&r, bool)
		known: bool
		t, known = s.types[h]
		if !known {
			for s.typed < len(g.interned) {
				it := g.interned[s.typed]
				s.types[lab_kept_type(g.lab_keeping, it)] = it
				if it.kind == .Named || it.kind == .Variant do s.infos[lab_kept_name(g.lab_keeping, it.info)] = it.info
				s.typed += 1
			}
			t, known = s.types[h]
		}
		if made {
			shape := Type{kind = get(&r, Type_Kind)}
			info := get(&r, u64)
			shape.variant, shape.taken_apart, shape.mutable = int(get(&r, i32)), get(&r, bool), get(&r, bool)
			parts := make([]^Type, int(get(&r, u16)), context.temp_allocator)
			for &p in parts {
				at := int(get(&r, u16))
				if r.bad || at >= i do return
				p = types[at]
			}
			if known do continue
			if shape.kind == .Fn {
				if len(parts) == 0 do return
				shape.params, shape.ret = parts[:len(parts) - 1], parts[len(parts) - 1]
			} else {
				shape.info, shape.args = s.infos[info] or_return, parts
			}
			t = lab_canon(&shape)
			known = t != &shape && lab_kept_type(g.lab_keeping, t) == h
		}
		if !known do return
	}
	for !r.bad {
		switch get(&r, Ask) {
		case .Box:
			t, drop := get_type(&r, types), get_text(&r)
			if r.bad || t == nil || lab_asked_box(t).held_drop != drop do return
		case .Where:
			text, name := get_text(&r), get_text(&r)
			if lab_asked_where(text) != name do return
		case .Id:
			identity, id := get_text(&r), int(get(&r, i32))
			if lab_stable_id(identity) != id do return
		case .Conversion:
			a, b, name := get_type(&r, types), get_type(&r, types), get_text(&r)
			if r.bad || lab_asked_conversion(a, b) != name do return
		case .Need: lab_asked_need(get_text(&r))
		case .Function:
			if !lab_reuse_function(g, &r, &code, types) do return
			it.function = len(g.lab) - 1
		case .End:
			it.lowered = get(&r, bool)
			it.text, it.symbol = get_text(&r), get_text(&r)
			it.direct, it.entered = get(&r, bool), get(&r, u8)
			it.forwards = int(get(&r, u8))
			if it.forwards > len(it.forward) do return
			for i in 0 ..< it.forwards do it.forward[i] = get(&r, bool)
			if it.entered != 0 {
				c := &it.callback
				c.name, c.target = get_text(&r), get_text(&r)
				c.count, c.args, c.offsets = get(&r, int), get(&r, int), get(&r, [LAB_MAX_ENTRY]int)
				c.unit, c.u32, c.option = get(&r, bool), get(&r, bool), get(&r, bool)
			}
			if r.bad || r.at != said || code.at != len(code.data) || it.lowered != (len(g.lab) > from) do return
			append(&s.used, type_of(s.used[0]){key, int(at), size + 12})
			s.reused += 1
			return it, true
		case: return
		}
	}
	return
}

// An interned type, by `lab_kept_type`, or nil if there's none: a name's type in a kept body, which a debugger is then not told.
lab_saved_type :: proc(g: ^Gen, h: u64) -> ^Type {
	s := g.lab_saving
	if s == nil || h == 0 do return nil
	t, known := s.types[h]
	if known do return t
	for s.typed < len(g.interned) {
		it := g.interned[s.typed]
		s.types[lab_kept_type(g.lab_keeping, it)] = it
		if it.kind == .Named || it.kind == .Variant do s.infos[lab_kept_name(g.lab_keeping, it.info)] = it.info
		s.typed += 1
	}
	return s.types[h]
}

@(private = "file")
lab_reuse_function :: proc(g: ^Gen, said, r: ^Reader, types: []^Type) -> bool {
	s := g.lab_saving
	f: Lab_Function
	cleanup := get(said, bool)
	f.name, f.file, f.display, f.frame, f.line = get_text(r), get_text(r), get_text(r), get_text(r), int(get(r, i32))
	f.result = get_kind(s, r)
	n := int(get(r, u16))
	f.params, f.takes = make([dynamic]Lab_Kind, n), make([dynamic]bool, n)
	for i in 0 ..< n do f.params[i], f.takes[i] = get_kind(s, r), get(r, bool)
	n = int(get(r, u16))
	if n > 0 {
		f.records = make([]string, n)
		for &x in f.records do x = get_text(r)
	}
	n = int(get(r, u16))
	if n > 0 {
		f.names = make([]Lab_Name, n)
		for &x in f.names {
			x = {name = get_text(r), op = int(get(r, i32)), line = int(get(r, i32)), shown = Lab_Shown(get(r, u8)), local = get(r, bool), boxed = get(r, bool), kept = get(r, u64)}
			x.type = lab_saved_type(g, x.kept)
			if more := int(get(r, u16)); more > 0 && !r.bad {
				x.more = make([]int, more)
				for &m in x.more do m = int(get(r, i32))
			}
			if gone := int(get(r, u16)); gone > 0 && !r.bad {
				x.gone = make([]int, gone)
				for &m in x.gone do m = int(get(r, i32))
			}
			if env := int(get(r, u16)); env > 0 && !r.bad {
				x.env = make([]Lab_Env_Part, env)
				for &e in x.env {
					e.name, e.kept = get_text(r), get(r, u64)
					e.how = type_of(e.how)(get(r, u8))
					e.type = lab_saved_type(g, e.kept)
				}
			}
		}
	}
	n = int(get(r, u32))
	if r.bad || n > len(r.data) do return false
	if n > 0 {
		f.fields = make([dynamic]Lab_Field, n)
		for &x in f.fields do x = {get_text(r), get_text(r), text_kind(r, get_text(r)), get_text(r), get(r, bool)}
	}
	n = int(get(r, u32))
	words, args, records := int(get(r, u32)), int(get(r, u32)), int(get(r, u32))
	if r.bad || n + words + args + records > len(r.data) do return false
	if n > 0 {
		f.calls = make([dynamic]Lab_Call, n)
		kinds := make([]Lab_Kind, words)
		texts := make([]string, records)
		takes := make([]bool, words)
		numbers := make([]int, args)
		for &c in f.calls {
			c.instance, c.symbol, c.result = get_text(r), get_text(r), get_kind(s, r)
			c.deferred, c.no_release, c.immortal, c.lent = get(r, bool), get(r, bool), get(r, bool), get(r, bool)
			np, nt, na, nr := int(get(r, u8)), int(get(r, u8)), int(get(r, u8)), int(get(r, u8))
			if np > len(kinds) || nr > len(texts) || nt > len(takes) || na > len(numbers) do return false
			c.params, kinds = kinds[:np], kinds[np:]
			c.records, texts = texts[:nr], texts[nr:]
			c.takes, takes = takes[:nt], takes[nt:]
			c.args, numbers = numbers[:na], numbers[na:]
			for &p in c.params do p = get_kind(s, r)
			for &t in c.takes do t = get(r, bool)
			for &a in c.args do a = int(get(r, i32))
			for &x in c.records do x = get_text(r)
		}
	}
	n = int(get(r, u32))
	if r.bad || r.at + n * size_of(Saved_Op) > len(r.data) do return false
	f.code = make([dynamic]Lab_Op, n)
	ops := raw_data(r.data[r.at:])
	r.at += n * size_of(Saved_Op)
	valued := int(get(r, u32))
	values := r.at
	r.at += valued * 8
	if r.at > len(r.data) do return false
	for &to, i in f.code {
		op: Saved_Op
		mem.copy_non_overlapping(&op, &ops[i * size_of(Saved_Op)], size_of(Saved_Op))
		if int(op.op) >= len(s.names) || int(op.kind) >= len(s.names) do return false
		code := opcode_of(s, op.op) or_return
		kind := kind_of(s, op.kind) or_return
		to = {op = code, kind = kind, a = int(op.a), b = int(op.b), target = int(op.target), line = int(op.line), at_line = op.at_line}
		if op.valued {
			if values + 8 > r.at do return false
			to.value = (^i64)(&r.data[values])^
			values += 8
		}
	}
	n = int(get(r, u32))
	for _ in 0 ..< n {
		at, text := int(get(r, u32)), get_text(r)
		if r.bad || at >= len(f.code) do return false
		f.code[at].a = lab_data_id(g, text)
	}
	if r.bad || !lab_reuse_tables(g, said, types) do return false
	if r.bad do return false
	append(&g.lab, f)
	if cleanup do g.lab_cleanups += 1
	return true
}

@(private = "file")
get_types :: proc(r: ^Reader, types: []^Type) -> []^Type {
	n := int(get(r, u16))
	if n == 0 || r.at + n * 2 > len(r.data) do return nil
	out := make([]^Type, n)
	for &t in out do t = get_type(r, types)
	return out
}

@(private = "file")
get_c_type :: proc(r: ^Reader, types: []^Type) -> ^C_Type {
	t := get_type(r, types)
	return t == nil ? nil : lab_box_ctype(t)
}

@(private = "file")
get_instance :: proc(s: ^Lab_Saving, r: ^Reader) -> ^Instance {
	name := get_text(r)
	if name == "" do return nil
	inst := s.instances[name]
	if inst == nil do r.bad = true
	return inst
}

@(private = "file")
lab_reuse_tables :: proc(g: ^Gen, r: ^Reader, types: []^Type) -> bool {
	s := g.lab_saving
	count :: proc(r: ^Reader) -> int {
		n := int(get(r, u32))
		if n > len(r.data) do r.bad = true
		return r.bad ? 0 : n
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		it: Lab_Shape
		it.op, it.index, it.held = get(r, type_of(it.op)), int(get(r, i64)), int(get(r, i64))
		it.field, it.type, it.other = get_text(r), get_type(r, types), get_type(r, types)
		if r.bad do return false
		g.lab_shapes[name] = it
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		it: Lab_List
		it.op, it.key, it.at, it.item = get(r, type_of(it.op)), get_text(r), get_text(r), get_type(r, types)
		if r.bad do return false
		g.lab_lists[name] = it
	}
	for left := count(r); left > 0; left -= 1 {
		name, inst := get_text(r), get_instance(s, r)
		if r.bad do return false
		g.lab_option_abis[name] = inst
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		it := Lab_Union{type = get_type(r, types), index = int(get(r, i32)), held = int(get(r, i32))}
		if r.bad do return false
		g.lab_unions[name] = it
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		it := Lab_Closure{entry = get_text(r), env = get_text(r), drop = get_text(r), list = get_text(r)}
		it.slots, it.captures = get(r, [LAB_MAX_PARAMS]u8), int(get(r, i32))
		it.signature, it.options, it.boxed, it.atom_option = get_type(r, types), get_types(r, types), get_c_type(r, types), get_type(r, types)
		if r.bad do return false
		g.lab_closures[name] = it
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		it: Lab_Result
		it.op, it.member, it.reuse = get(r, type_of(it.op)), int(get(r, i32)), get(r, bool)
		it.convert, it.refusal, it.field = get_text(r), get_text(r), get_text(r)
		it.type, it.from, it.signature, it.field_type = get_type(r, types), get_type(r, types), get_type(r, types), get_type(r, types)
		it.instance = get_instance(s, r)
		if r.bad do return false
		if prev, seen := g.lab_results[name]; seen do it.reuse = it.reuse && prev.reuse
		g.lab_results[name] = it
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		it := Lab_Extern{f = lab_saved_externs(s)[get_text(r)]}
		it.name, it.location, it.abi = get_text(r), get_text(r), get_text(r)
		it.sql, it.deferred = get(r, type_of(it.sql)), get(r, bool)
		if r.bad || it.f == nil do return false
		g.lab_externs[name] = it
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		it := Lab_Box{name = get_text(r), drop = get_text(r), key = get_text(r), kind = text_kind(r, get_text(r)), layout = get_text(r)}
		it.type, it.ct = get_type(r, types), get_c_type(r, types)
		it.rep, it.root = get(r, Lab_Box_Rep), get(r, bool)
		if r.bad do return false
		g.lab_boxes[name] = it
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		it := Lab_Dispatch{name = get_text(r), fn_cast = get_text(r), slot = int(get(r, i32))}
		it.iface, it.params, it.ret, it.result_ret = get_type(r, types), get_types(r, types), get_type(r, types), get_type(r, types)
		it.ask.target = get_type(r, types)
		for left := int(get(r, u16)); left > 0; left -= 1 {
			if r.bad do return false
			append(&it.ask.cases, Lab_Interface_Case{int(get(r, i32)), get_text(r), get(r, bool)})
		}
		if r.bad do return false
		g.lab_dispatches[name] = it
	}
	for into in ([]^map[string]string{&g.lab_float_ops, &g.lab_globals, &g.lab_globals, &g.lab_iface_globals, &g.lab_same_panics, &g.lab_formats, &g.lab_formats, &g.lab_math}) {
		for left := count(r); left > 0; left -= 1 {
			name, text := get_text(r), get_text(r)
			if r.bad do return false
			into[name] = text
		}
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		t := get_type(r, types)
		if r.bad do return false
		g.lab_shown[name] = t
	}
	for left := count(r); left > 0; left -= 1 {
		name := get_text(r)
		if r.bad do return false
		if name == "" do continue
		it := Lab_Sum{convert = get(r, bool), op = get(r, Binary_Op), from = get(r, Prim), to = get(r, Prim), name = get_text(r), at = get_text(r)}
		it.caller = get(r, bool)
		if r.bad do return false
		g.lab_sums[name] = it
	}
	return true
}

lab_saving_say :: proc(s: ^Lab_Saving) {
	fmt.eprintfln("backend lab: %d bodies reused, %d lowered, %d of them added to %d KB", s.reused, s.lowered, len(s.added), len(s.file) / 1024)
}
