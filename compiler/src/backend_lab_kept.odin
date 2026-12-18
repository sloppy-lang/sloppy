package sloppy

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"

// A body the native lowering has seen before needn't be lowered again. What identifies it is the C the ordinary walk just wrote for it, its
// source and its signature, with every type it reaches. The lowering translates that C, so the same C over the same types has the same
// translation.
//
// Anything the lowering reads that the key leaves out would give wrong code. `SLOPPY_LAB_KEEP=check` looks for that: it reuses nothing, and
// compares what every body published with what the last such build published under the same key. `off` neither keeps nor reuses.
Lab_Keep_Mode :: enum {Off, Check, Reuse}
lab_keep: Lab_Keep_Mode
lab_kept_path: string

// For a test: bodies whose key was there, and those of them that came out different.
lab_kept_same, lab_kept_differs: int

Lab_Kept_Check :: struct {
	key:   u64,
	boxes: string,
	text:  string,
}

Lab_Keeping :: struct {
	saved: map[string]Lab_Kept_Check,
	now:   map[string]Lab_Kept_Check,
	order: [dynamic]string,
	infos: map[^Named_Info]^Lab_Kept_Info,
	walk:  int,
	seen:  [dynamic]int, // by a type's number, the last body that reached it
	deep:  [dynamic]u64, // and what `lab_kept_deep` gave for it
	stamp: int,
	lines: [2]int, // the first and last of the body being lowered
	notes: strings.Builder, // what the body being lowered has published so far
	sums:  map[^Named_Info]u64,
	// The box of each type whose values it holds in one, and the drop that has. A drop is named for what's in it, and some of that depends on
	// the rest of the program, so a kept body is only good if its boxes still have the drops they had.
	boxes: [dynamic]^C_Type,
	making: int, // one's being made, and what that asks for isn't the body's
	same, refused, differs: int,
	wrong: [dynamic]string,
}

lab_keep_start :: proc() -> ^Lab_Keeping {
	if lab_keep == .Off do return nil
	k := new(Lab_Keeping)
	k.notes = strings.builder_make()
	if lab_keep != .Check do return k
	if data, err := os.read_entire_file(lab_kept_path, context.allocator); err == nil do lab_kept_read(k, string(data))
	return k
}

@(private = "file")
hash_text :: #force_inline proc(text: string, seed: u64 = 0) -> u64 {
	if len(text) == 0 do return seed + 1
	if len(text) > 32 do return xxhash.XXH3_64_with_seed(transmute([]u8)text, seed)
	// Nearly all of them are names and short C, which are too short for the long hash to be worth starting.
	p, n := raw_data(text), len(text)
	fold :: #force_inline proc(a, b: u64) -> u64 {
		product := u128(a) * u128(b)
		return u64(product) ~ u64(product >> 64)
	}
	word :: #force_inline proc(p: [^]u8) -> u64 {return intrinsics.unaligned_load((^u64)(p))}
	half :: #force_inline proc(p: [^]u8) -> u64 {return u64(intrinsics.unaligned_load((^u32)(p)))}
	h := seed ~ 0xA0761D6478BD642F
	a, b: u64
	switch {
	case n >= 8:
		if n > 16 do h = fold(word(p) ~ 0xE7037ED1A0B428DB, word(p[8:]) ~ h)
		a, b = word(p[max(n - 16, 0):]), word(p[n - 8:])
	case n >= 4: a, b = half(p), half(p[n - 4:])
	case: a = u64(p[0]) << 16 | u64(p[n >> 1]) << 8 | u64(p[n - 1])
	}
	return fold(fold(a ~ 0xE7037ED1A0B428DB, b ~ h), u64(n) ~ 0x8EBC6AF09C88C6E3)
}

@(private = "file")
mix :: #force_inline proc(h, v: u64) -> u64 {return (h ~ v) * 0x9E3779B97F4A7C15 ~ (h >> 29)}

// A type and all that's declared under the names in it, however deep. A body's key has this for each type the walk reached in it, so an edit
// to a type makes new only what could see it.
lab_kept_deep :: proc(k: ^Lab_Keeping, t: ^Type) -> u64 {
	t := prune(t)
	h := lab_kept_type(k, t)
	lab_kept_infos(k, t, &h, proc(k: ^Lab_Keeping, info: ^Named_Info, h: ^u64) {h^ += lab_kept_reach(k, info)})
	return h
}

// Each of the types in `types`, by their numbers, once. The order is the walk's, which the C already says, so they're added up.
lab_kept_reached :: proc(k: ^Lab_Keeping, interned: []^Type, types: []u32) -> (sum: u64) {
	k.stamp += 1
	if len(k.seen) <= len(interned) do resize(&k.seen, 2 * len(interned) + 1)
	if len(k.deep) <= len(interned) do resize(&k.deep, 2 * len(interned) + 1)
	for id in types {
		if k.seen[id] == k.stamp do continue
		k.seen[id] = k.stamp
		if k.deep[id] == 0 do k.deep[id] = lab_kept_deep(k, interned[id - 1]) | 1
		sum += k.deep[id]
	}
	return
}

@(private = "file")
lab_kept_infos :: proc(k: ^Lab_Keeping, t: ^Type, to: $P, each: proc(k: ^Lab_Keeping, info: ^Named_Info, to: P)) {
	t := prune(t)
	if t == nil do return
	#partial switch t.kind {
	case .Named, .Variant:
		each(k, t.info, to)
		for a in t.args do lab_kept_infos(k, a, to, each)
	case .Fn:
		for p in t.params do lab_kept_infos(k, p, to, each)
		lab_kept_infos(k, t.ret, to, each)
	case .Set:
		for m in type_members(t) do lab_kept_infos(k, m, to, each)
	}
}

Lab_Kept_Info :: struct {
	own, reach: u64,
	names: [dynamic]^Named_Info, // those its declaration says
	stamp: int,
}

@(private = "file")
lab_kept_at :: proc(k: ^Lab_Keeping, info: ^Named_Info) -> ^Lab_Kept_Info {
	if at, ok := k.infos[info]; ok do return at
	at := new(Lab_Kept_Info)
	k.infos[info] = at
	at.own = lab_kept_info(k, info)
	note :: proc(k: ^Lab_Keeping, t: ^Type, at: ^Lab_Kept_Info) {
		lab_kept_infos(k, t, at, proc(k: ^Lab_Keeping, info: ^Named_Info, at: ^Lab_Kept_Info) {
			if !slice.contains(at.names[:], info) do append(&at.names, info)
		})
	}
	for f in info.fields do note(k, f.type, at)
	for v in info.variants {
		for f in v.fields do note(k, f.type, at)
		for p in v.payload do note(k, p, at)
	}
	note(k, info.base, at)
	if info.database != nil do append(&at.names, info.database)
	return at
}

@(private = "file")
lab_kept_reach :: proc(k: ^Lab_Keeping, info: ^Named_Info) -> u64 {
	from := lab_kept_at(k, info)
	if from.reach != 0 do return from.reach
	k.walk += 1
	from.stamp = k.walk
	todo := make([dynamic]^Lab_Kept_Info, context.temp_allocator)
	append(&todo, from)
	for len(todo) > 0 {
		at := pop(&todo)
		from.reach += at.own
		for name in at.names {
			next := lab_kept_at(k, name)
			if next.stamp == k.walk do continue
			next.stamp = k.walk
			append(&todo, next)
		}
	}
	return from.reach
}

@(private = "file")
lab_kept_info :: proc(k: ^Lab_Keeping, info: ^Named_Info) -> u64 {
	h := mix(hash_text(lab_type_name(info)), u64(info.kind))
	flags: u64
	if info.is_mutable do flags |= 1
	if info.is_opaque do flags |= 2
	if info.is_prelude do flags |= 4
	if info.drops != nil do flags |= 8
	if info.literal_checker != nil do flags |= 16
	if info.is_tuple do flags |= 32
	h = mix(h, flags)
	for p in info.params do h = mix(h, lab_kept_type(k, p))
	fields :: proc(k: ^Lab_Keeping, h: u64, fields: []Field) -> u64 {
		h := mix(h, u64(len(fields)))
		for f in fields do h = mix(mix(h, hash_text(f.name, f.is_var ? 1 : 0)), lab_kept_type(k, f.type) ~ (f.default != nil ? 1 : 0))
		return h
	}
	h = fields(k, h, info.fields)
	for v in info.variants {
		h = fields(k, mix(h, hash_text(v.name)), v.fields)
		for p in v.payload do h = mix(h, lab_kept_type(k, p))
	}
	h = mix(h, lab_kept_type(k, info.base))
	if info.database != nil do h = mix(h, hash_text(lab_type_name(info.database)))
	// Having a method can decide how a type is compared, shown or dropped. What one takes and gives is in the C of a call to it. The compiler's
	// own are made when something asks for them, which an earlier pass may not have.
	methods: u64
	for name in info.methods do if !strings.has_prefix(name, "$") do methods += hash_text(name)
	h = mix(h, methods)
	for t in info.conforms do h = mix(h, lab_kept_type(k, t))
	for t in info.listed do h = mix(h, lab_kept_type(k, t))
	if info.iface_decl != nil do for m in info.iface_decl.methods do h = mix(h, hash_text(m.name))
	return h
}

// A type as it's named, with its arguments. What's declared under the name is in `lab_kept_deep`.
lab_kept_type :: proc(k: ^Lab_Keeping, t: ^Type) -> u64 {
	t := prune(t)
	if t == nil do return 1
	h := mix(2, u64(t.kind))
	#partial switch t.kind {
	case .Prim: return mix(h, u64(t.prim))
	case .Param: return mix(h, hash_text(t.name))
	case .Var: return mix(h, u64(t.literal))
	case .Named, .Variant:
		h = mix(mix(h, lab_kept_name(k, t.info)), u64(t.kind == .Variant ? t.variant + 1 : 0) | (t.taken_apart ? 1 << 32 : 0))
		for a in t.args do h = mix(h, lab_kept_type(k, a))
	case .Fn:
		h = mix(h, t.mutable ? 1 : 0)
		for p in t.params do h = mix(h, lab_kept_type(k, p))
		h = mix(h, lab_kept_type(k, t.ret))
	case .Set:
		for m in type_members(t) do h = mix(h, lab_kept_type(k, m))
	}
	return h
}

lab_kept_name :: proc(k: ^Lab_Keeping, info: ^Named_Info) -> u64 {
	if name, known := k.sums[info]; known do return name
	name := hash_text(lab_type_name(info))
	k.sums[info] = name
	return name
}

// Where a body is, in its source: the same text a line further down says so in what it lowers to.
lab_kept_source :: proc(k: ^Lab_Keeping, file: ^Source_File, pos: Pos, end: int) -> u64 {
	h := mix(hash_text(path_at(file, pos.offset)), u64(pos.line))
	k.lines = int(pos.line)
	if pos.offset < 0 || end <= pos.offset || end > len(file.text) do return h
	text := file.text[pos.offset:end]
	if lab_keep == .Check do k.lines[1] += strings.count(text, "\n")
	return mix(h, hash_text(text))
}

// What's called, whose own types the C of the call doesn't always show: every `fn` is a closure there.
lab_kept_calls :: proc(k: ^Lab_Keeping, calls: map[^Expr]^Instance) -> (sum: u64) {
	for _, inst in calls {
		if inst == nil do continue
		if inst.lab_signature == 0 {
			h := hash_text(inst.lent_name, hash_text(inst.name))
			for p in inst.params do h = mix(h, lab_kept_type(k, p))
			inst.lab_signature = mix(h, lab_kept_type(k, inst.ret)) | 1
		}
		sum += inst.lab_signature
	}
	return
}

lab_kept_text :: proc(h: u64, text: string) -> u64 {return mix(h, hash_text(text))}
lab_kept_word :: proc(h, v: u64) -> u64 {return mix(h, v)}

// What one lowering published, in an order that doesn't depend on a map's. A type is written out, and an instance named.
lab_keep_note :: proc(l: ^Lab_Lowering) {
	k := l.gen.lab_keeping
	if k == nil || lab_keep != .Check do return
	b := &k.notes
	f := l.fn
	// The notes write each kind as its text. These are written as the lowering's own were, with the same names.
	Lab_Field :: struct {
		owner, member: string,
		result: string,
		record: string,
		mutable: bool,
	}
	Lab_Call :: struct {
		instance: string,
		symbol: string,
		deferred: bool,
		result: string,
		params: []string,
		takes: []bool,
		no_release: bool,
		immortal: bool,
		lent: bool,
		records: []string,
		args: []int,
	}
	fmt.sbprintf(b, "fn %s %s %s:%d params %v takes %v records %v\n", f.name, lab_kind_names[f.result], f.file, f.line,
	             lab_kind_texts(f.params[:], context.temp_allocator), f.takes[:], f.records)
	for x in f.fields do fmt.sbprintf(b, "field %v\n", Lab_Field{x.owner, x.member, lab_kind_names[x.result], x.record, x.mutable})
	for c in f.calls {
		fmt.sbprintf(b, "call %v\n", Lab_Call{c.instance, c.symbol, c.deferred, lab_kind_names[c.result], lab_kind_texts(c.params, context.temp_allocator),
		                                         c.takes, c.no_release, c.immortal, c.lent, c.records, c.args})
	}
	for op, i in f.code {
		// A default can be written outside the body, and be further down than it was. Where it can fail is in the body's C, and so in its
		// key, and nothing else asks what line it's on.
		outside := op.line < k.lines[0] || op.line > k.lines[1]
		fmt.sbprintf(b, "%d %s %s %d %d %d %d :%d\n", i, lab_op_names[op.op], lab_kind_names[op.kind], op.a, op.b, op.target, op.value, outside ? 0 : op.line)
	}
	for text in l.literals do fmt.sbprintf(b, "literal %q\n", text)
	table :: proc(b: ^strings.Builder, file: ^Source_File, what: string, m: map[string]$T) {
		if len(m) == 0 do return
		names, _ := slice.map_keys(m, context.temp_allocator)
		slice.sort(names)
		for name in names {
			value := m[name]
			fmt.sbprintf(b, "%s %s ", what, name)
			lab_kept_dump(b, file, value)
			strings.write_byte(b, '\n')
		}
	}
	each :: proc(b: ^strings.Builder, file: ^Source_File, what: string, items: []$T) {
		for item in items {
			fmt.sbprintf(b, "%s ", what)
			lab_kept_dump(b, file, item)
			strings.write_byte(b, '\n')
		}
	}
	file := l.gen.file
	each(b, file, "math", l.math[:])
	each(b, file, "conversion", l.conversions[:])
	each(b, file, "decimal", l.decimals[:])
	each(b, file, "held", l.held_types[:])
	table(b, file, "float", l.float_ops)
	table(b, file, "shape", l.shapes)
	table(b, file, "extern", l.externs)
	table(b, file, "static", l.static_loads)
	table(b, file, "dispatch", l.dispatches)
	table(b, file, "global", l.globals)
	table(b, file, "iface", l.iface_globals)
	table(b, file, "panic", l.same_panics)
	table(b, file, "format", l.formats)
	table(b, file, "assert", l.assert_formats)
	table(b, file, "list", l.lists)
	table(b, file, "abi", l.option_abis)
	table(b, file, "union", l.unions)
	table(b, file, "closure", l.closures)
	table(b, file, "box", l.box_sites)
	table(b, file, "result", l.results)
}

@(private = "file")
lab_kept_dump :: proc(b: ^strings.Builder, file: ^Source_File, v: any) {
	switch x in v {
	case ^Type: lab_kept_dump_type(b, x); return
	case ^Instance:
		if x == nil {strings.write_string(b, "nil"); return}
		fmt.sbprintf(b, "%s/%s ", x.name, x.lent_name)
		for t in x.params {lab_kept_dump_type(b, t); strings.write_byte(b, ' ')}
		lab_kept_dump_type(b, x.ret)
		return
	case ^C_Type: strings.write_string(b, x == nil ? "nil" : x.name); return
	case ^Fn_Info:
		if x == nil {strings.write_string(b, "nil"); return}
		fmt.sbprintf(b, "%s.%s ", x.owner != nil ? x.owner.name : "", x.name)
		for p in x.params {lab_kept_dump_type(b, p.type); strings.write_byte(b, ' ')}
		lab_kept_dump_type(b, x.ret)
		return
	case Pos: fmt.sbprintf(b, "%s:%d", path_at(file, x.offset), x.line); return
	case string: fmt.sbprintf(b, "%q", x); return
	case Lab_Kind: fmt.sbprintf(b, "%q", lab_kind_names[x]); return
	}
	info := runtime.type_info_base(type_info_of(v.id))
	#partial switch i in info.variant {
	case runtime.Type_Info_Struct:
		strings.write_byte(b, '{')
		for at in 0 ..< int(i.field_count) {
			fmt.sbprintf(b, "%s=", i.names[at])
			lab_kept_dump(b, file, any{rawptr(uintptr(v.data) + i.offsets[at]), i.types[at].id})
			strings.write_byte(b, ' ')
		}
		strings.write_byte(b, '}')
	case runtime.Type_Info_Slice, runtime.Type_Info_Dynamic_Array, runtime.Type_Info_Array:
		strings.write_byte(b, '[')
		for at in 0 ..< reflect.length(v) {
			lab_kept_dump(b, file, reflect.index(v, at))
			strings.write_byte(b, ' ')
		}
		strings.write_byte(b, ']')
	case runtime.Type_Info_Pointer, runtime.Type_Info_Map:
		fmt.panicf("backend lab: can't keep a %v", v.id)
	case: fmt.sbprintf(b, "%v", v)
	}
}

@(private = "file")
lab_kept_dump_type :: proc(b: ^strings.Builder, t: ^Type) {
	if t == nil {strings.write_string(b, "nil"); return}
	t := lab_canon(t)
	list :: proc(b: ^strings.Builder, types: []^Type) {
		for a, i in types {
			if i > 0 do strings.write_byte(b, ',')
			lab_kept_dump_type(b, a)
		}
	}
	#partial switch t.kind {
	case .Named, .Variant:
		strings.write_string(b, lab_type_name(t.info))
		if t.kind == .Variant do fmt.sbprintf(b, ".%d%s", t.variant, t.taken_apart ? "!" : "")
		if len(t.args) > 0 {
			strings.write_byte(b, '<')
			list(b, t.args)
			strings.write_byte(b, '>')
		}
	case .Fn:
		strings.write_string(b, t.mutable ? "mutable fn(" : "fn(")
		list(b, t.params)
		strings.write_string(b, "): ")
		lab_kept_dump_type(b, t.ret)
	case .Set:
		strings.write_string(b, "set(")
		list(b, type_members(t))
		strings.write_byte(b, ')')
	case .Param: fmt.sbprintf(b, "<%s>", t.name)
	case: strings.write_string(b, type_key(t))
	}
}

// After a body, whether it was lowered or not. `rest` is what its caller changes besides what was published.
lab_keep_body :: proc(k: ^Lab_Keeping, name: string, key: u64, rest: ..string) {
	if k == nil || lab_keep != .Check do return
	for text in rest {
		strings.write_string(&k.notes, text)
		strings.write_byte(&k.notes, '\n')
	}
	text := strings.to_string(k.notes)
	names := strings.builder_make(context.temp_allocator)
	for ct in k.boxes do fmt.sbprintf(&names, "%s=%s;", ct.held, ct.held_drop)
	boxes := strings.to_string(names)
	if had, ok := k.saved[name]; ok && had.key == key {
		k.same += 1
		if had.boxes != boxes {
			k.refused += 1
		} else if had.text != text {
			k.differs += 1
			append(&k.wrong, lab_kept_difference(name, had.text, text))
		}
	}
	if name not_in k.now {
		k.now[name] = {key, strings.clone(boxes), strings.clone(text)}
		append(&k.order, name)
	}
	strings.builder_reset(&k.notes)
	clear(&k.boxes)
}

// A box a lowering asked for, whether it was made then or before.
lab_keep_box :: proc(k: ^Lab_Keeping, ct: ^C_Type) {
	if k != nil && lab_keep == .Check && k.making == 0 && !slice.contains(k.boxes[:], ct) do append(&k.boxes, ct)
}

@(private = "file")
lab_kept_difference :: proc(name, had, has: string) -> string {
	a, b := had, has
	for {
		x, more := strings.split_lines_iterator(&a)
		y, yet := strings.split_lines_iterator(&b)
		if !more && !yet do return strings.clone(name)
		if x != y do return fmt.aprintf("%s:\n  kept    %s\n  lowered %s", name, more ? x : "(nothing)", yet ? y : "(nothing)")
	}
}

// Once the pass counts. A build that only drops it writes nothing.
lab_keep_finish :: proc(k: ^Lab_Keeping) {
	if k == nil || lab_keep != .Check do return
	lab_kept_same += k.same
	lab_kept_differs += k.differs
	if lab_kept_path == "" do return
	fmt.eprintfln("backend lab: %d of %d bodies had their key, %d of them with another drop, and %d differ", k.same, len(k.order), k.refused, k.differs)
	for text in k.wrong do fmt.eprintfln("backend lab: kept body differs: %s", text)
	b := strings.builder_make()
	for name in k.order {
		it := k.now[name]
		fmt.sbprintf(&b, "%s %x %d %s\n%s\n", name, it.key, len(it.text), it.boxes, it.text)
	}
	if make_directories(filepath.dir(lab_kept_path)) == nil do try_write_atomic(lab_kept_path, strings.to_string(b))
}

@(private = "file")
lab_kept_read :: proc(k: ^Lab_Keeping, text: string) {
	rest := text
	for len(rest) > 0 {
		end := strings.index_byte(rest, '\n')
		if end < 0 do return
		parts := strings.split_n(rest[:end], " ", 4, context.temp_allocator)
		if len(parts) != 4 do return
		key, key_ok := strconv.parse_u64_of_base(parts[1], 16)
		size, size_ok := strconv.parse_int(parts[2], 10)
		if !key_ok || !size_ok || size < 0 || end + 1 + size >= len(rest) do return
		k.saved[parts[0]] = {key, parts[3], rest[end + 1:][:size]}
		rest = rest[end + 1 + size + 1:]
	}
}
