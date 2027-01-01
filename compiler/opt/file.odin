#+build !wasi
package opt

import "core:fmt"
import "core:mem"
import "core:os"

// A Lab_Module in a file with everything it points to, and how the writer was called for it, so a writer can be called for it again without the compiler. A
// build never reads or writes one: they're for finding out what a writer or a pass makes of a real program, over and over.

Called :: struct {
	entry:   string, // which of a writer's entries: "lab_emit", "lab_emit_release_parts_with"
	target:  string, // the triple of what it writes for, or "" for x86-64 Linux
	folder:  string, // where the compiler was. Line tables name it
	objects: []Written, // in the order of the paths it was given
	linked:  bool, // whether it was told what else goes in the link, which the two below are
	runtime: string, // paths, from the module's file or from the root
	others:  []string,
	narrow:  Maybe([]cstring), // Lab_Release: which functions had narrow operations before optimization, even if none
}

// An object the writer made, so whoever calls a writer again can say whether it made the same.
Written :: struct {
	name:       string, // the last part of its path
	size, hash: u64,
}

// What's loaded is in the arena, and is gone once that's cleared.
Module_File :: struct {
	arena:  Arena,
	module: Lab_Module,
	called: Called,
}

save_module :: proc(module: ^Lab_Module, called: Called, path: string) -> Problem {
	if err := write_whole(path, pack_module(module, called)); err != nil do return fmt.aprintf("%s: %s", path, os.error_string(err))
	return nil
}

// A file that's cut short, or changed anywhere, or from another version of this or of Lab_Inst, isn't loaded.
load_module :: proc(path: string, out: ^Module_File) -> Problem {
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil do return fmt.aprintf("%s: %s", path, os.error_string(err))
	if why, wrong := unpack_module(bytes, out).?; wrong do return fmt.aprintf("%s: %s", path, why)
	return nil
}

// The file is this, and then the text there is, the signatures and the rest, each of which names what's before it by its number. Numbers are written seven
// bits at a time, as most are small: a large app's half a million instructions take 72 bytes each in memory and 7 here.
@(private = "file")
Header :: struct {
	magic:     [8]u8,
	version:   u32, // of what follows
	abi, inst: u32, // Lab_Module's version and inst_size
	zero:      u32,
	size:      u64, // of what follows
	hash:      u64, // of all the rest
}
#assert(size_of(Header) == 40)

@(private = "file")
MAGIC :: [8]u8{'l', 'a', 'b', 'm', 'o', 'd', '\r', '\n'}
@(private = "file")
VERSION :: 1
// Only calls that pass the optimizer's list of names need a newer file.
// Ordinary captures and the lab's own modules keep their original bytes.
@(private = "file")
WITH_NARROW :: 2

// Which fields of an instruction come after its op and kind. The others are 0.
@(private = "file")
Has :: enum u8 {A, B, Target, Value, Callee, Text, Few}

// Where its arguments are.
@(private = "file")
Args :: enum u8 {None, Few, Apart}

// A file's bytes, in `context.allocator`.
pack_module :: proc(module: ^Lab_Module, called: Called) -> []u8 {
	t: Tables
	body: [dynamic]u8
	put_number(&body, len(module.functions))
	for &f in module.functions do put_function(&body, &t, &f)
	put_number(&body, len(module.types))
	for &type in module.types do put_type(&body, &t, &type)
	put_called(&body, called)

	all := make([dynamic]u8, size_of(Header), size_of(Header) + len(t.texts) + len(t.sigs) + len(body) + 20)
	put_number(&all, len(t.text_ids))
	append(&all, ..t.texts[:])
	put_number(&all, len(t.sig_ids))
	append(&all, ..t.sigs[:])
	append(&all, ..body[:])

	rest := all[size_of(Header):]
	header := Header{magic = MAGIC, version = VERSION, abi = module.version, inst = module.inst_size, size = u64(len(rest))}
	if called.narrow != nil do header.version = WITH_NARROW
	header.hash = whole_hash(&header, rest)
	copy(all[:], mem.ptr_to_bytes(&header))
	return all[:]
}

unpack_module :: proc(bytes: []u8, out: ^Module_File) -> Problem {
	header: Header
	if copy(mem.ptr_to_bytes(&header), bytes) < size_of(Header) || header.magic != MAGIC do return "it isn't a lab module"
	rest := bytes[size_of(Header):]
	if header.version != VERSION && header.version != WITH_NARROW do return fmt.aprintf("it's version %d of a lab module's file, and this reads %d and %d", header.version, VERSION, WITH_NARROW)
	if header.inst != size_of(Lab_Inst) do return fmt.aprintf("its instructions are %d bytes, and a Lab_Inst is %d", header.inst, size_of(Lab_Inst))
	if header.size != u64(len(rest)) do return "it's cut short, or has more than it should"
	if header.hash != whole_hash(&header, rest) do return "it's damaged"

	l := Loader{left = rest, arena = &out.arena}
	get_tables(&l)
	out.module = {version = header.abi, inst_size = header.inst}
	out.module.functions = arena_make(l.arena, Lab_Fn, get_count(&l))
	for &f in out.module.functions do get_function(&l, &f)
	out.module.types = arena_make(l.arena, Lab_Type, get_count(&l))
	for &type in out.module.types do get_type(&l, &type)
	out.called = get_called(&l, header.version == WITH_NARROW)
	if len(l.left) > 0 do wrong(&l, "more than it should have")
	return l.problem
}

// A hash of bytes, the same on every machine.
hash_of :: proc(bytes: []u8) -> u64 {
	mix :: proc(hash, n: u64) -> u64 {
		mixed := (hash ~ n) * 0xff51afd7ed558ccd
		return mixed ~ (mixed >> 32)
	}
	hash := 0x9E3779B97F4A7C15 ~ u64(len(bytes))
	left := bytes
	eight: [8]u8
	for ; len(left) >= 8; left = left[8:] {
		copy(eight[:], left)
		hash = mix(hash, u64(transmute(u64le)eight))
	}
	eight = {}
	copy(eight[:], left)
	return mix(hash, u64(transmute(u64le)eight))
}

@(private = "file")
whole_hash :: proc(header: ^Header, rest: []u8) -> u64 {
	return hash_of(mem.ptr_to_bytes(header)[:offset_of(Header, hash)]) ~ hash_of(rest)
}

// Under a name of its own first, so nobody reads a part of one.
@(private = "file")
write_whole :: proc(path: string, bytes: []u8) -> os.Error {
	made := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	err := os.write_entire_file(made, bytes)
	if err == nil do err = os.rename(made, path)
	if err != nil do _ = os.remove(made)
	return err
}

// Writing.

@(private = "file")
put_number :: proc(out: ^[dynamic]u8, #any_int n: u64) {
	left := n
	for ; left >= 0x80; left >>= 7 do append(out, u8(left) | 0x80)
	append(out, u8(left))
}

@(private = "file")
put_signed :: proc(out: ^[dynamic]u8, n: i64) {
	put_number(out, (u64(n) << 1) ~ u64(n >> 63))
}

@(private = "file")
put_text :: proc(out: ^[dynamic]u8, text: string) {
	put_number(out, len(text))
	append(out, text)
}

// What's named by its number, once each, in the order it was first named. 0 is nil.
@(private = "file")
Tables :: struct {
	texts, sigs:       [dynamic]u8,
	text_ids, sig_ids: map[string]u32,
	seen:              map[rawptr]u32, // most of what's named is named by the same pointer, which says so without reading it
}

@(private = "file")
text_id :: proc(t: ^Tables, text: cstring) -> u32 {
	if text == nil do return 0
	if known, is := t.seen[rawptr(text)]; is do return known
	id, is := t.text_ids[string(text)]
	if !is {
		id = u32(len(t.text_ids) + 1)
		t.text_ids[string(text)] = id
		put_text(&t.texts, string(text))
	}
	t.seen[rawptr(text)] = id
	return id
}

@(private = "file")
sig_id :: proc(t: ^Tables, sig: ^Lab_Sig) -> u32 {
	made := make([dynamic]u8, 0, 8 + LAB_MAX_PARAMS)
	put_number(&made, text_id(t, sig.name))
	append(&made, u8(sig.result), sig.count)
	for param in sig.params[:sig.count] do append(&made, u8(param))
	id, is := t.sig_ids[string(made[:])]
	if !is {
		id = u32(len(t.sig_ids) + 1)
		t.sig_ids[string(made[:])] = id
		append(&t.sigs, ..made[:])
	}
	return id
}

@(private = "file")
callee_id :: proc(t: ^Tables, sig: ^Lab_Sig) -> u32 {
	if known, is := t.seen[sig]; is do return known
	id := sig_id(t, sig)
	t.seen[sig] = id
	return id
}

@(private = "file")
put_inst :: proc(out: ^[dynamic]u8, t: ^Tables, ins: ^Lab_Inst) {
	few: u16
	for id, i in ins.few do if id != 0 do few |= 1 << uint(i)
	has: bit_set[Has;u8]
	if ins.a != 0 do has += {.A}
	if ins.b != 0 do has += {.B}
	if ins.target != 0 do has += {.Target}
	if ins.value != 0 do has += {.Value}
	if ins.callee != nil do has += {.Callee}
	if ins.text != {} do has += {.Text}
	if few != 0 do has += {.Few}
	append(out, u8(ins.op), u8(ins.kind), transmute(u8)has)
	if .A in has do put_number(out, ins.a)
	if .B in has do put_number(out, ins.b)
	if .Target in has do put_number(out, ins.target)
	if .Value in has do put_signed(out, ins.value)
	if .Text in has do for text in ins.text do put_number(out, text_id(t, text))
	if .Few in has {
		put_number(out, few)
		for id in ins.few do if id != 0 do put_number(out, id)
	}
	if .Callee in has {
		put_number(out, callee_id(t, ins.callee))
		args: Args = ins.args == nil ? .None : ins.args == raw_data(ins.few[:]) ? .Few : .Apart
		append(out, u8(args))
		if args == .Apart do for id in ins.args[:ins.callee.count] do put_number(out, id)
	}
}

@(private = "file")
put_name :: proc(out: ^[dynamic]u8, t: ^Tables, name: ^Lab_Name) {
	put_number(out, text_id(t, name.name))
	put_number(out, name.value)
	append(out, u8(name.shown), u8(name.local))
	put_number(out, name.line)
	put_number(out, name.type)
	put_number(out, name.scope_head)
	put_number(out, name.scope_last)
	put_number(out, name.more_count)
	for id in name.more[:name.more_count] do put_number(out, id)
	put_number(out, name.gone_count)
	for id in name.gone[:name.gone_count] do put_number(out, id)
}

@(private = "file")
put_function :: proc(out: ^[dynamic]u8, t: ^Tables, f: ^Lab_Fn) {
	put_number(out, sig_id(t, &f.sig))
	put_number(out, text_id(t, f.file))
	put_number(out, text_id(t, f.name))
	put_number(out, len(f.code))
	for &ins in f.code do put_inst(out, t, &ins)
	append(out, u8(f.lines != nil))
	if f.lines != nil do for line in f.lines[:len(f.code)] do put_number(out, line)
	names := f.names == nil ? nil : f.names[:f.name_count]
	put_number(out, len(names))
	for &name in names do put_name(out, t, &name)
}

@(private = "file")
put_type :: proc(out: ^[dynamic]u8, t: ^Tables, type: ^Lab_Type) {
	put_number(out, text_id(t, type.name))
	append(out, u8(type.kind), u8(type.shown))
	put_number(out, type.size)
	put_number(out, type.of)
	members := type.members == nil ? nil : type.members[:type.member_count]
	put_number(out, len(members))
	for member in members {
		put_number(out, text_id(t, member.name))
		put_number(out, member.type)
		put_number(out, member.offset)
	}
}

@(private = "file")
put_called :: proc(out: ^[dynamic]u8, called: Called) {
	put_text(out, called.entry)
	put_text(out, called.target)
	put_text(out, called.folder)
	put_number(out, len(called.objects))
	for object in called.objects {
		put_text(out, object.name)
		put_number(out, object.size)
		hash := transmute([8]u8)u64le(object.hash)
		append(out, ..hash[:])
	}
	append(out, u8(called.linked))
	put_text(out, called.runtime)
	put_number(out, len(called.others))
	for other in called.others do put_text(out, other)
	if names, optimized := called.narrow.?; optimized {
		put_number(out, len(names))
		for name in names do put_text(out, string(name))
	}
}

// Reading. After the first thing that can't be right it gives zeros, and says so in `problem`.

@(private = "file")
Loader :: struct {
	left:    []u8, // what hasn't been read yet
	problem: Problem,
	arena:   ^Arena,
	texts:   []cstring,
	sigs:    []Lab_Sig,
}

@(private = "file")
wrong :: proc(l: ^Loader, what: string) {
	if l.problem == nil do l.problem = what
	l.left = nil
}

@(private = "file")
get_byte :: proc(l: ^Loader) -> u8 {
	if len(l.left) == 0 {
		wrong(l, "it ends too soon")
		return 0
	}
	defer l.left = l.left[1:]
	return l.left[0]
}

@(private = "file")
get_number :: proc(l: ^Loader) -> u64 {
	n: u64
	for shift := uint(0); shift < 64; shift += 7 {
		b := get_byte(l)
		n |= u64(b & 0x7f) << shift
		if b & 0x80 == 0 do return n
	}
	wrong(l, "a number that's too long")
	return 0
}

@(private = "file")
get_signed :: proc(l: ^Loader) -> i64 {
	n := get_number(l)
	return i64(n >> 1) ~ -i64(n & 1)
}

@(private = "file")
get_number_as :: proc(l: ^Loader, $T: typeid) -> T {
	n := get_number(l)
	if n > u64(max(T)) {
		wrong(l, "a number that's too large")
		return 0
	}
	return T(n)
}

// How many of something follow, each of which takes a byte at least, so what's made for them is never far more than the file.
@(private = "file")
get_count :: proc(l: ^Loader) -> int {
	n := get_number(l)
	if n > u64(len(l.left)) {
		wrong(l, "more of something than the file has room for")
		return 0
	}
	return int(n)
}

// A text of its own, which ends in a 0.
@(private = "file")
get_text :: proc(l: ^Loader) -> cstring {
	size := get_count(l)
	defer l.left = l.left[size:]
	return arena_text(l.arena, string(l.left[:size]))
}

// One that's named by its number.
@(private = "file")
get_named :: proc(l: ^Loader) -> cstring {
	id := get_number(l)
	if id == 0 do return nil
	if id > u64(len(l.texts)) {
		wrong(l, "text that isn't there")
		return nil
	}
	return l.texts[id - 1]
}

@(private = "file")
get_sig :: proc(l: ^Loader) -> ^Lab_Sig {
	id := get_number(l)
	if id == 0 || id > u64(len(l.sigs)) {
		wrong(l, "a signature that isn't there")
		return nil
	}
	return &l.sigs[id - 1]
}

@(private = "file")
get_ids :: proc(l: ^Loader, #any_int count: int) -> [^]u16 {
	ids := arena_make(l.arena, u16, count)
	for &id in ids do id = get_number_as(l, u16)
	return raw_data(ids)
}

@(private = "file")
get_tables :: proc(l: ^Loader) {
	l.texts = arena_make(l.arena, cstring, get_count(l))
	for &text in l.texts do text = get_text(l)
	l.sigs = arena_make(l.arena, Lab_Sig, get_count(l))
	for &sig in l.sigs {
		sig.name = get_named(l)
		sig.result = Lab_Kind(get_byte(l))
		count := get_byte(l)
		if count > LAB_MAX_PARAMS || sig.result > max(Lab_Kind) {
			wrong(l, "a signature that can't be")
			return
		}
		sig.count = count
		for &param in sig.params[:count] {
			param = Lab_Kind(get_byte(l))
			if param > max(Lab_Kind) do wrong(l, "a signature that can't be")
		}
	}
}

@(private = "file")
get_inst :: proc(l: ^Loader, made: ^Lab_Inst) {
	made.op = Lab_Opcode(get_byte(l))
	made.kind = Lab_Kind(get_byte(l))
	fields := get_byte(l)
	if made.op > max(Lab_Opcode) || made.kind > max(Lab_Kind) || fields & 0x80 != 0 do wrong(l, "an instruction that can't be")
	has := transmute(bit_set[Has;u8])fields
	if .A in has do made.a = get_number_as(l, u16)
	if .B in has do made.b = get_number_as(l, u16)
	if .Target in has do made.target = get_number_as(l, u16)
	if .Value in has do made.value = get_signed(l)
	if .Text in has do for &text in made.text do text = get_named(l)
	if .Few in has {
		few := get_number_as(l, u16)
		for &id, i in made.few do if few >> uint(i) & 1 != 0 do id = get_number_as(l, u16)
	}
	if .Callee in has {
		made.callee = get_sig(l)
		args := Args(get_byte(l))
		if made.callee == nil || args == .None do return
		if args == .Few && made.callee.count <= len(made.few) do made.args = raw_data(made.few[:])
		else if args == .Apart do made.args = get_ids(l, made.callee.count)
		else do wrong(l, "arguments that can't be")
	}
}

@(private = "file")
get_name :: proc(l: ^Loader, made: ^Lab_Name) {
	made.name = get_named(l)
	made.value = get_number_as(l, u16)
	made.shown = Lab_Shown(get_byte(l))
	made.local = get_byte(l) != 0
	made.line = get_number_as(l, u32)
	made.type = get_number_as(l, u32)
	made.scope_head = get_number_as(l, u16)
	made.scope_last = get_number_as(l, u16)
	made.more_count = get_number_as(l, u16)
	made.more = get_ids(l, made.more_count)
	made.gone_count = get_number_as(l, u16)
	made.gone = get_ids(l, made.gone_count)
}

@(private = "file")
get_function :: proc(l: ^Loader, made: ^Lab_Fn) {
	if sig := get_sig(l); sig != nil do made.sig = sig^
	made.file = get_named(l)
	made.name = get_named(l)
	made.code = arena_make(l.arena, Lab_Inst, get_count(l))
	for &ins in made.code do get_inst(l, &ins)
	if get_byte(l) != 0 {
		lines := arena_make(l.arena, u32, len(made.code))
		for &line in lines do line = get_number_as(l, u32)
		made.lines = raw_data(lines)
	}
	names := arena_make(l.arena, Lab_Name, get_count(l))
	for &name in names do get_name(l, &name)
	made.names, made.name_count = raw_data(names), uintptr(len(names))
}

@(private = "file")
get_type :: proc(l: ^Loader, made: ^Lab_Type) {
	made.name = get_named(l)
	made.kind = Lab_Type_Kind(get_byte(l))
	made.shown = Lab_Shown(get_byte(l))
	made.size = get_number_as(l, u32)
	made.of = get_number_as(l, u32)
	members := arena_make(l.arena, Lab_Member, get_count(l))
	for &member in members {
		member.name = get_named(l)
		member.type = get_number_as(l, u32)
		member.offset = get_number_as(l, u32)
	}
	made.members, made.member_count = raw_data(members), u32(len(members))
}

@(private = "file")
get_called :: proc(l: ^Loader, optimized: bool) -> (made: Called) {
	made.entry = string(get_text(l))
	made.target = string(get_text(l))
	made.folder = string(get_text(l))
	made.objects = arena_make(l.arena, Written, get_count(l))
	for &object in made.objects {
		object.name = string(get_text(l))
		object.size = get_number(l)
		hash: [8]u8
		for &b in hash do b = get_byte(l)
		object.hash = u64(transmute(u64le)hash)
	}
	made.linked = get_byte(l) != 0
	made.runtime = string(get_text(l))
	made.others = arena_make(l.arena, string, get_count(l))
	for &other in made.others do other = string(get_text(l))
	if optimized {
		names := arena_make(l.arena, cstring, get_count(l))
		for &name in names do name = get_text(l)
		made.narrow = names
	}
	return
}
