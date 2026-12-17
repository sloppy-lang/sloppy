package sloppy

// What a map or a set does with its entries and its index, as IR. Each does what the C next to it in define_table does, which says why.

@(private = "file")
Lab_Table_Code :: struct {
	using c: Lab_Con,
	t:       Lab_Con_Table,
	m:       int, // the table
	id:      int,
	self:    ^C_Type,
	counted: bool,
}

// Where its numbers are, after where they start.
@(private = "file")
Lab_Table_At :: enum i64 {Length = 0, Used = 8, Cap = 16, Entries = 24, Index_Cap = 32, Index = 40, Fill = 48, Changes = 56}

@(private = "file")
TABLE_SMALL :: 128
@(private = "file")
TABLE_BLOCK :: 64
@(private = "file")
TABLE_TAKEN :: 1 << 31 // an index holds less than this, or it's empty there

Lab_Table_Fn :: enum {Khash, Index_New, Index_Free, Turn, Index, Full, Rekey, Kfind, Miss, New, Put, Take, Copy}

LAB_TABLE_FNS := [Lab_Table_Fn]string {
	.Khash = "table_khash", .Index_New = "table_index_new", .Index_Free = "table_index_free", .Turn = "table_turn", .Index = "table_index",
	.Full = "table_full", .Rekey = "table_rekey", .Kfind = "table_kfind", .Miss = "table_miss", .New = "table_new", .Put = "table_put",
	.Take = "table_take", .Copy = "table_copy",
}

@(private = "file")
num :: proc(f: ^Lab_Table_Code, #any_int v: i64) -> int {return lab_mem_const(&f.b, v)}
@(private = "file")
add :: proc(f: ^Lab_Table_Code, a, b: int) -> int {return lab_mem_op(&f.b, "offset", "i64", a, b, 1)}
@(private = "file")
less :: proc(f: ^Lab_Table_Code, a, b: int) -> int {return lab_mem_op(&f.b, "lt", "bool", a, b)}
@(private = "file")
get :: proc(f: ^Lab_Table_Code, at: Lab_Table_At, kind := "i64", from := -1) -> int {
	return lab_mem_op(&f.b, "read", kind, from < 0 ? f.m : from, value = f.t.at + i64(at), width = 8)
}
@(private = "file")
put :: proc(f: ^Lab_Table_Code, at: Lab_Table_At, v: int) {lab_mem_op(&f.b, "write", "", f.m, v, f.t.at + i64(at), 8)}
@(private = "file")
keyed_at :: proc(f: ^Lab_Table_Code) -> i64 {return f.t.at + i64(Lab_Table_At.Changes) + (f.counted ? 8 : 0)}
@(private = "file")
keyed :: proc(f: ^Lab_Table_Code, from := -1) -> int {return lab_mem_op(&f.b, "read", "i64", from < 0 ? f.m : from, value = keyed_at(f), width = 1)}
@(private = "file")
when_not :: proc(f: ^Lab_Table_Code, v: int) -> int {return lab_mem_op(&f.b, "when", "", lab_con_is(&f.c, v, 0))}
@(private = "file")
unless :: proc(f: ^Lab_Table_Code, v: int) -> int {return lab_mem_op(&f.b, "unless", "", v)}
@(private = "file")
land :: proc(f: ^Lab_Table_Code, branch: int) {lab_mem_land(&f.b, branch)}
@(private = "file")
slot :: proc(f: ^Lab_Table_Code, v: int) -> int {return lab_mem_op(&f.b, "slot", "slot", v)}
@(private = "file")
load :: proc(f: ^Lab_Table_Code, s: int) -> int {return lab_mem_op(&f.b, "load", "i64", s)}
@(private = "file")
store :: proc(f: ^Lab_Table_Code, s, v: int) {lab_mem_op(&f.b, "store", "", s, v)}
@(private = "file")
again :: proc(f: ^Lab_Table_Code, head: int) {
	back := lab_mem_op(&f.b, "jump")
	f.fn.code[back].target = head
}
@(private = "file")
live_bits :: proc(f: ^Lab_Table_Code, v: int) -> int {return lab_mem_op(&f.b, "and", "i64", v, num(f, max(i64)))}

@(private = "file")
word :: proc(ct: ^C_Type, id: int) -> Lab_Con_Value {return {ct = ct, count = 1, room = -1, words = {id, 0}}}

// Calls one of its own.
@(private = "file")
own :: proc(f: ^Lab_Table_Code, fn: Lab_Table_Fn, args: []Lab_Con_Value, ret: ^C_Type = nil) -> int {
	out, ok := lab_con_call(&f.c, aprintf("%s_%d", LAB_TABLE_FNS[fn], f.id), args, ret)
	f.ok &&= ok
	return out.words[0]
}

@(private = "file")
some_or_abort :: proc(f: ^Lab_Table_Code, v: int) {
	there := lab_mem_op(&f.b, "unless", "", lab_con_is(&f.c, v, 0))
	lab_con_words(&f.c, "abort", {})
	land(f, there)
}

@(private = "file")
place_in :: proc(f: ^Lab_Table_Code, index, at: int) -> int {return lab_mem_op(&f.b, "offset", "obj", index, at, 4)}
@(private = "file")
index_at :: proc(f: ^Lab_Table_Code, index, at: int) -> int {return lab_mem_op(&f.b, "read", "i64", place_in(f, index, at), width = 4)}
@(private = "file")
mask_of :: proc(f: ^Lab_Table_Code) -> int {return add(f, get(f, .Index_Cap), num(f, -1))}
@(private = "file")
step :: proc(f: ^Lab_Table_Code, at, mask: int) -> int {return lab_mem_op(&f.b, "and", "i64", add(f, at, num(f, 1)), mask)}
@(private = "file")
hash_of :: proc(f: ^Lab_Table_Code, entry: int) -> int {return lab_mem_op(&f.b, "read", "i64", entry, value = i64(f.t.hash_at), width = 8)}

// Looks along the index from a hash, and leaves in `out` which entry has the key, if one does.
@(private = "file")
probe :: proc(f: ^Lab_Table_Code, k: Lab_Con_Value, hash, out: int) {
	mask, index := mask_of(f), get(f, .Index, "obj")
	at := slot(f, lab_mem_op(&f.b, "and", "i64", hash, mask))
	head := lab_mem_op(&f.b, "loop")
	place := load(f, at)
	e := index_at(f, index, place)
	empty := unless(f, less(f, e, num(f, TABLE_TAKEN)))
	entry := lab_con_table_entry(&f.c, f.t, f.m, e)
	no := make([dynamic]int, context.temp_allocator)
	lab_con_same(&f.c, hash_of(f, entry), hash, &no)
	lab_con_equal(&f.c, lab_con_load(&f.c, entry, 0, f.t.key), k, lab_box_ctype(t_bool), &no)
	if !f.ok do return
	store(f, out, e)
	done := lab_mem_op(&f.b, "jump")
	for jump in no do land(f, jump)
	store(f, at, step(f, place, mask))
	again(f, head)
	land(f, empty)
	land(f, done)
}

lab_con_table_fn :: proc(g: ^Gen, self, key, value: ^C_Type, counted, odd: bool, fn: Lab_Table_Fn) -> ^Lab_Function {
	if !lab_con_wanted(g) || self.drop_fn == "" do return nil
	integer, boolean := lab_box_ctype(t_int), lab_box_ctype(t_bool)
	f := Lab_Table_Code{id = self.id, self = self, counted = counted}
	f.t.key, f.t.value = key, value
	ret: ^C_Type
	params: []^C_Type
	switch fn {
	case .Khash:
		if odd && g.ir_only == nil do return nil
		params, ret = {key}, integer
	case .Index_New: params, ret = {self, integer}, &lab_con_pointer
	case .Index_Free, .Turn, .Index, .Rekey: params = {self}
	case .Full: params = {self, integer}
	case .Kfind: params, ret = {self, key, integer}, integer
	case .Miss: params, ret = {&lab_con_pointer, key}, integer
	case .New: ret = self
	case .Put: params = {self, key, value}
	case .Take: params = {self, integer}
	case .Copy: params, ret = {self}, self
	}
	if !lab_con_begin(&f.c, g, aprintf("%s_%d", LAB_TABLE_FNS[fn], self.id), params, ret) do return nil
	known: bool
	if f.t, known = lab_con_table_of(g, self, key, value); !known do return nil
	if fn == .Khash {
		if odd {
			// A key equal to nothing goes anywhere. Don't build a long
			// probe chain out of distinct keys with identical NaN bits.
			no := make([dynamic]int, context.temp_allocator)
			lab_con_equal(&f.c, f.params[0], f.params[0], boolean, &no)
			if !f.ok do return nil
			same := lab_mem_op(&f.b, "jump")
			for at in no do land(&f, at)
			lab_mem_op(&f.b, "return", a = lab_con_words(&f.c, "sl_map_hash_unequal", {}, "i64"))
			land(&f, same)
		}
		out, ok := lab_con_call(&f.c, aprintf("khash_%d", key.id), {f.params[0]}, integer)
		if !ok do return nil
		lab_con_return(&f.c, out)
		return lab_con_end(&f.c)
	}
	if len(params) > 0 {
		// It's read through here.
		f.m = f.params[0].words[0]
		f.fn.params[f.m], f.fn.code[f.m].kind = "obj", "obj"
	}
	me := word(self, f.m)
	finish := true // it only returns at the end, with nothing
	switch fn {
	case .Khash: unreachable()
	case .Index_New:
		finish = false
		bytes := lab_mem_op(&f.b, "shl", "i64", f.params[1].words[0], num(&f, 2))
		plain := when_not(&f, keyed(&f))
		made := lab_con_words(&f.c, "sl_buf_alloc", {add(&f, bytes, num(&f, 16))}, "obj")
		there := unless(&f, lab_con_null(&f.c, made))
		lab_con_zero(&f.c)
		land(&f, there)
		lab_mem_op(&f.b, "write", "", made, f.m, 0, 8)
		lab_mem_op(&f.b, "return", a = lab_mem_op(&f.b, "offset", "obj", made, num(&f, 1), 16))
		land(&f, plain)
		lab_mem_op(&f.b, "return", a = lab_con_words(&f.c, "sl_buf_alloc", {bytes}, "i64"))
	case .Index_Free:
		index := get(&f, .Index)
		lab_con_words(&f.c, "sl_buf_free", {lab_con_pick(&f.c, lab_con_is(&f.c, keyed(&f), 0), index, add(&f, index, num(&f, -16)))})
	case .Turn:
		own(&f, .Index_Free, {me})
		lab_mem_op(&f.b, "write", "", f.m, num(&f, 1), keyed_at(&f), 1)
		index := own(&f, .Index_New, {me, word(integer, get(&f, .Index_Cap))}, &lab_con_pointer)
		put(&f, .Index, index)
		some_or_abort(&f, index)
	case .Index:
		args := [8]int{get(&f, .Index), get(&f, .Index_Cap), get(&f, .Fill), keyed(&f), get(&f, .Entries), get(&f, .Used), num(&f, f.t.size), num(&f, f.t.hash_at)}
		values: [8]Lab_Con_Value
		for a, i in args do values[i] = word(i == 3 ? boolean : integer, a)
		long, ok := lab_con_call(&f.c, "sl_table_index", values[:], boolean)
		if !ok do return nil
		fine := when_not(&f, lab_con_narrow(&f.c, boolean, long.words[0]))
		own(&f, .Rekey, {me})
		land(&f, fine)
	case .Full:
		already := unless(&f, lab_con_is(&f.c, keyed(&f), 0))
		long := lab_con_words(&f.c, "sl_table_long", {get(&f, .Index), get(&f, .Index_Cap), f.params[1].words[0]}, "i64")
		fine := when_not(&f, lab_con_narrow(&f.c, boolean, long))
		own(&f, .Rekey, {me})
		land(&f, fine)
		land(&f, already)
	case .Rekey:
		own(&f, .Turn, {me})
		walk := lab_con_walk(&f.c, f.t, f.m)
		hash := own(&f, .Khash, {lab_con_load(&f.c, walk.entry, 0, key)}, integer)
		lab_mem_op(&f.b, "write", "", walk.entry, live_bits(&f, hash), i64(f.t.hash_at), 8)
		lab_con_walked(&f.c, walk)
		own(&f, .Index, {me})
	case .Kfind:
		finish = false
		out := slot(&f, num(&f, -1))
		probe(&f, f.params[1], f.params[2].words[0], out)
		lab_mem_op(&f.b, "return", a = load(&f, out))
	case .Miss:
		finish = false
		// A keyed map is right before its index. This starts with the index.
		back := lab_mem_op(&f.b, "offset", "obj", f.m, num(&f, -16), 1)
		table := lab_mem_op(&f.b, "read", "i64", back, width = 8)
		hash := live_bits(&f, own(&f, .Khash, {f.params[1]}, integer))
		lab_mem_op(&f.b, "return", a = own(&f, .Kfind, {word(self, table), f.params[1], word(integer, hash)}, integer))
	case .New:
		finish = false
		size := int(keyed_at(&f)) + 8
		f.m = lab_con_words(&f.c, "sl_alloc", {num(&f, size), lab_entry_symbol(&f.b, self.drop_fn)}, "obj")
		if self.root do lab_con_words(&f.c, "sl_cycle_root", {f.m}, "obj")
		zero := num(&f, 0)
		put(&f, .Used, zero)
		if counted do put(&f, .Changes, zero)
		lab_mem_op(&f.b, "write", "", f.m, zero, keyed_at(&f), 1)
		put(&f, .Cap, num(&f, 8))
		entries := lab_con_words(&f.c, "sl_buf_alloc", {num(&f, 8*f.t.size)}, "i64")
		put(&f, .Entries, entries)
		put(&f, .Index_Cap, num(&f, 16))
		index := lab_con_words(&f.c, "sl_buf_alloc", {num(&f, 64)}, "obj")
		put(&f, .Index, index)
		some_or_abort(&f, entries)
		there := unless(&f, lab_con_null(&f.c, index))
		lab_con_words(&f.c, "abort", {})
		land(&f, there)
		empty := num(&f, -1)
		for i in 0 ..< 8 do lab_mem_op(&f.b, "write", "", index, empty, i64(8*i), 8)
		put(&f, .Fill, zero)
		lab_mem_op(&f.b, "return", a = f.m)
	case .Put: lab_table_put(&f, me)
	case .Take:
		e := f.params[1].words[0]
		mask, index := mask_of(&f), get(&f, .Index, "obj")
		gone := lab_con_table_entry(&f.c, f.t, f.m, e)
		hash := hash_of(&f, gone)
		hole := slot(&f, lab_mem_op(&f.b, "and", "i64", hash, mask))
		head := lab_mem_op(&f.b, "loop")
		place := load(&f, hole)
		found := lab_mem_op(&f.b, "when", "", lab_mem_op(&f.b, "eq", "bool", index_at(&f, index, place), e))
		store(&f, hole, step(&f, place, mask))
		again(&f, head)
		land(&f, found)
		next := slot(&f, step(&f, load(&f, hole), mask))
		head = lab_mem_op(&f.b, "loop")
		at := load(&f, next)
		other := index_at(&f, index, at)
		end := unless(&f, less(&f, other, num(&f, TABLE_TAKEN)))
		home := lab_mem_op(&f.b, "and", "i64", hash_of(&f, lab_con_table_entry(&f.c, f.t, f.m, other)), mask)
		empty := load(&f, hole)
		from_home := lab_mem_op(&f.b, "and", "i64", lab_mem_op(&f.b, "offset", "i64", at, home, -1), mask)
		from_hole := lab_mem_op(&f.b, "and", "i64", lab_mem_op(&f.b, "offset", "i64", at, empty, -1), mask)
		stays := lab_mem_op(&f.b, "when", "", less(&f, from_home, from_hole))
		lab_mem_op(&f.b, "write", "", place_in(&f, index, empty), other, 0, 4)
		store(&f, hole, at)
		land(&f, stays)
		store(&f, next, step(&f, at, mask))
		again(&f, head)
		land(&f, end)
		last := load(&f, hole)
		lab_mem_op(&f.b, "write", "", place_in(&f, index, last), lab_con_pick(&f.c, lab_con_is(&f.c, keyed(&f), 0), num(&f, 0xffff_ffff), num(&f, 0xfefe_fefe)), 0, 4)
		small := unless(&f, less(&f, num(&f, TABLE_SMALL), get(&f, .Index_Cap)))
		lab_table_block(&f, last, -1)
		land(&f, small)
		lab_mem_op(&f.b, "write", "", gone, lab_mem_op(&f.b, "or", "i64", hash, num(&f, min(i64))), i64(f.t.hash_at), 8)
		put(&f, .Length, add(&f, get(&f, .Length), num(&f, -1)))
		if counted do put(&f, .Changes, add(&f, get(&f, .Changes), num(&f, 1)))
		head = lab_mem_op(&f.b, "loop")
		used := get(&f, .Used)
		none := unless(&f, less(&f, num(&f, 0), used))
		before := add(&f, used, num(&f, -1))
		alive := unless(&f, less(&f, hash_of(&f, lab_con_table_entry(&f.c, f.t, f.m, before)), num(&f, 0)))
		put(&f, .Used, before)
		again(&f, head)
		land(&f, none)
		land(&f, alive)
	case .Copy:
		finish = false
		from := f.m
		made := own(&f, .New, {}, self)
		// What it gives is a word, and it's read through here.
		f.fn.code[made].kind = "obj"
		f.fn.calls[f.fn.code[made].a].result = "obj"
		plain := when_not(&f, keyed(&f, from))
		own(&f, .Turn, {word(self, made)})
		f.m = made
		lab_con_words(&f.c, "memset", {get(&f, .Index), num(&f, 0xfe), lab_mem_op(&f.b, "shl", "i64", get(&f, .Index_Cap), num(&f, 2))}, "i64")
		f.m = from
		land(&f, plain)
		walk := lab_con_walk(&f.c, f.t, from)
		k, v := lab_con_load(&f.c, walk.entry, 0, key), lab_con_load(&f.c, walk.entry, f.t.value_at, value)
		if !f.ok do return nil
		lab_con_count(&f.c, k, true)
		lab_con_count(&f.c, v, true)
		own(&f, .Put, {word(self, made), k, v})
		lab_con_walked(&f.c, walk)
		lab_mem_op(&f.b, "return", a = made)
	}
	if !f.ok do return nil
	if finish do lab_mem_op(&f.b, "return", a = num(&f, 0))
	return lab_con_end(&f.c)
}

// How many of a block's places are taken, with one more or less. Gives the number after.
@(private = "file")
lab_table_block :: proc(f: ^Lab_Table_Code, at, more: int) -> int {
	block := lab_mem_op(&f.b, "offset", "obj", get(f, .Fill, "obj"), lab_mem_op(&f.b, "shr", "i64", at, num(f, 6)), 1)
	now := lab_mem_op(&f.b, "and", "i64", add(f, lab_mem_op(&f.b, "read", "i64", block, width = 1), num(f, more)), num(f, 0xff))
	lab_mem_op(&f.b, "write", "", block, now, 0, 1)
	return now
}

@(private = "file")
lab_table_put :: proc(f: ^Lab_Table_Code, me: Lab_Con_Value) {
	integer := lab_box_ctype(t_int)
	k, v := f.params[1], f.params[2]
	hash, found := slot(f, num(f, 0)), slot(f, num(f, -1))
	plain := when_not(f, keyed(f))
	h := live_bits(f, own(f, .Khash, {k}, integer))
	store(f, hash, h)
	store(f, found, own(f, .Kfind, {me, k, word(integer, h)}, integer))
	looked := lab_mem_op(&f.b, "jump")
	land(f, plain)
	first, ok := lab_con_call(&f.c, aprintf("hash_%d", f.t.key.id), {k}, integer)
	f.ok &&= ok
	h = live_bits(f, first.words[0])
	store(f, hash, h)
	probe(f, k, h, found)
	land(f, looked)
	if !f.ok do return

	e := load(f, found)
	missing := lab_mem_op(&f.b, "when", "", less(f, e, num(f, 0)))
	entry := lab_con_table_entry(&f.c, f.t, f.m, e)
	lab_con_count(&f.c, k, false)
	lab_con_count(&f.c, lab_con_load(&f.c, entry, f.t.value_at, f.t.value), false)
	// Letting go of the old one can run anything but what changes this.
	lab_con_store(&f.c, lab_con_table_entry(&f.c, f.t, f.m, e), f.t.value_at, v)
	lab_mem_op(&f.b, "return", a = num(f, 0))
	land(f, missing)

	// A map that turned keyed just now places the key by its other hash.
	turned :: proc(f: ^Lab_Table_Code, k: Lab_Con_Value, hash: int, integer: ^C_Type) {
		plain := when_not(f, keyed(f))
		store(f, hash, live_bits(f, own(f, .Khash, {k}, integer)))
		land(f, plain)
	}
	used, cap := get(f, .Used), get(f, .Cap)
	roomy := unless(f, lab_mem_op(&f.b, "eq", "bool", used, cap))
	dead := lab_mem_op(&f.b, "offset", "i64", used, get(f, .Length), -1)
	grow := unless(f, less(f, lab_mem_op(&f.b, "shr", "i64", cap, num(f, 2)), dead))
	to := slot(f, num(f, 0))
	walk := lab_con_walk(&f.c, f.t, f.m)
	kept := load(f, to)
	into := lab_con_table_entry(&f.c, f.t, f.m, kept)
	for at := 0; at < f.t.size; at += 8 do lab_mem_op(&f.b, "write", "", into, lab_mem_op(&f.b, "read", "i64", walk.entry, value = i64(at), width = 8), i64(at), 8)
	store(f, to, add(f, kept, num(f, 1)))
	lab_con_walked(&f.c, walk)
	put(f, .Used, load(f, to))
	own(f, .Index, {me})
	turned(f, k, hash, integer)
	closed := lab_mem_op(&f.b, "jump")
	land(f, grow)
	twice := lab_mem_op(&f.b, "shl", "i64", cap, num(f, 1))
	put(f, .Cap, twice)
	entries := lab_con_words(&f.c, "sl_buf_grow", {get(f, .Entries), lab_mem_op(&f.b, "wmul", "i64", twice, num(f, f.t.size))}, "i64")
	put(f, .Entries, entries)
	some_or_abort(f, entries)
	land(f, closed)
	land(f, roomy)

	many := lab_mem_op(&f.b, "shl", "i64", add(f, get(f, .Length), num(f, 1)), num(f, 1))
	index_cap := get(f, .Index_Cap)
	sparse := unless(f, less(f, index_cap, many))
	own(f, .Index_Free, {me})
	wide := lab_mem_op(&f.b, "shl", "i64", index_cap, num(f, 1))
	put(f, .Index_Cap, wide)
	made := own(f, .Index_New, {me, word(integer, wide)}, &lab_con_pointer)
	put(f, .Index, made)
	some_or_abort(f, made)
	small := unless(f, less(f, num(f, TABLE_SMALL), wide))
	old := get(f, .Fill)
	no_old := when_not(f, old)
	lab_con_words(&f.c, "sl_buf_free", {old})
	land(f, no_old)
	fill := lab_con_words(&f.c, "sl_buf_alloc", {lab_mem_op(&f.b, "shr", "i64", wide, num(f, 6))}, "i64")
	put(f, .Fill, fill)
	some_or_abort(f, fill)
	land(f, small)
	own(f, .Index, {me})
	turned(f, k, hash, integer)
	land(f, sparse)

	h = load(f, hash)
	mask, index := mask_of(f), get(f, .Index, "obj")
	at := slot(f, lab_mem_op(&f.b, "and", "i64", h, mask))
	head := lab_mem_op(&f.b, "loop")
	place := load(f, at)
	empty := unless(f, less(f, index_at(f, index, place), num(f, TABLE_TAKEN)))
	store(f, at, step(f, place, mask))
	again(f, head)
	land(f, empty)
	place = load(f, at)
	used = get(f, .Used)
	lab_mem_op(&f.b, "write", "", place_in(f, index, place), used, 0, 4)
	into = lab_con_table_entry(&f.c, f.t, f.m, used)
	lab_con_store(&f.c, into, 0, k)
	lab_con_store(&f.c, into, f.t.value_at, v)
	lab_mem_op(&f.b, "write", "", into, h, i64(f.t.hash_at), 8)
	put(f, .Used, add(f, used, num(f, 1)))
	put(f, .Length, add(f, get(f, .Length), num(f, 1)))
	if f.counted do put(f, .Changes, add(f, get(f, .Changes), num(f, 1)))
	uncounted := unless(f, less(f, num(f, TABLE_SMALL), get(f, .Index_Cap)))
	partly := unless(f, lab_con_is(&f.c, lab_table_block(f, place, 1), TABLE_BLOCK))
	own(f, .Full, {me, word(integer, place)})
	land(f, partly)
	land(f, uncounted)
}
