package sloppy

// Names that stay the same from one build to the next, as they come from what a thing is rather than when it was made. Apart from
// codegen.odin so they outlive the C generator.

import "core:hash"
import "core:strings"
import "core:hash/xxhash"

// A number for something the whole program shares, from what it is (its package, declaration and type arguments, or its text) rather than
// from when it was first needed, so an edit elsewhere doesn't rename it and unchanged code gives the same C. On a collision, whichever came
// first keeps the number. `identity` starts with the kind of thing it is, so a type and a literal can't collide. Two are the same only if their
// text is, as closures, drops and the rest are merged by it: two with the same hash and different text would otherwise run each other's code.
stable_id :: proc(identity: string) -> int {
	s := g.lab_saving
	if s == nil || !s.on || s.depth != 0 do return stable_id_in(identity, &g.ids_taken)
	was := lab_ask_begin(&g)
	id := stable_id_in(identity, &g.ids_taken)
	lab_ask_end(&g, was)
	lab_ask_id(&g, identity, id)
	return id
}

stable_id_in :: proc(identity: string, taken_ids: ^map[int]Taken_Id) -> int {
	whole := hash.fnv64a(transmute([]u8)identity)
	if stable_id_hash_bits < 64 do whole &= (u64(1) << stable_id_hash_bits) - 1
	id := int(whole % 100_000_000)
	for {
		taken, ok := taken_ids^[id]
		if !ok {
			// A helper built off the main thread only finds an id that's taken already: see lab_ir_helpers. One it would take is
			// a number nothing else has; it's built again.
			if !lab_ir_may_write() do return 100_000_000 + id
			taken_ids^[id] = {whole, strings.clone(identity)}
			if id != int(whole % 100_000_000) do g.shifted_ids += (whole ~ u64(id)) * 0x9E3779B97F4A7C15
			return id
		}
		if taken.hash == whole && taken.identity == identity do return id
		id = (id + 1) % 100_000_000
	}
}

// For a test, which makes it fewer so that things whose text differs have the same hash.
stable_id_hash_bits: uint = 64

// The same for data, from its contents. Identical data seen again gets the next number, as they're separate objects.
content_id :: proc(kind, text: string) -> int {
	if g.no_text {
		// Nothing outside the pass uses these names. Repeated data needn't probe for the next free name either.
		g.next_id += 1
		return g.next_id
	}
	for n := 0;; n += 1 {
		identity := tprintf("%s %s #%d", kind, text, n)
		whole := hash.fnv64a(transmute([]u8)identity)
		if whole in g.contents do continue
		g.contents[whole] = true
		return stable_id(identity)
	}
}

// A strict build's name for an instance: `fn_` and a 64-bit hash, in base 62, of what it's made of, as the C names one (see
// `find_instance`), so that an edit elsewhere leaves it, and every call to it, as it was. The pieces are `instance_identity`'s, which
// `--since` keys a function by, and which function types are in each type argument, as `find_instance`'s key has them, which the identity
// leaves out. They're hashed together, with no string made of them, as a build names every instance and only `--since` asks for
// identities. The hash is 128 bits: the low half names it and the high half tells it apart. Two made of the same pieces, as two
// generated in one place are, go in the order they're made. Two that only share the low half, which a program with a few thousand
// instances has about once in 10^12, are told apart by the high half: the second one found takes the next name its own high half gives.
instance_id :: proc(f: ^Fn_Info, concrete: []^Type, key: string, log: ^Lab_Fn_Log = nil, id: ^[2]u64 = nil) -> string {
	buf: [256]u8
	pieces := strings.builder_from_bytes(buf[:])
	if f.library == "prelude" {
		strings.write_string(&pieces, "prelude:")
	} else if f.library != "" {
		strings.write_string(&pieces, f.library)
		strings.write_string(&pieces, ":std")
	} else {
		if f.pkg != nil do strings.write_string(&pieces, f.pkg.path)
		strings.write_byte(&pieces, ':')
	}
	strings.write_string(&pieces, f.owner != nil ? f.owner.name : f.default_of != nil ? f.default_of.name : "")
	strings.write_byte(&pieces, '.')
	strings.write_string(&pieces, f.name)
	// `find_instance`'s key after the template's address: each type's key and part, then which function types are in them.
	if len(concrete) > 0 do strings.write_string(&pieces, key[strings.index_any(key, ",;"):])
	if had, apart := grew_params(f); had > 0 && len(f.params) > had do strings.write_string(&pieces, apart)
	strings.write_string(&pieces, given_apart(f, concrete))
	text := strings.to_string(pieces)
	if len(text) == len(buf) {
		// It didn't fit: the same again, on the heap.
		whole := strings.builder_make(context.temp_allocator)
		if f.library == "prelude" {
			strings.write_string(&whole, "prelude:")
		} else if f.library != "" {
			strings.write_string(&whole, f.library)
			strings.write_string(&whole, ":std")
		} else {
			if f.pkg != nil do strings.write_string(&whole, f.pkg.path)
			strings.write_byte(&whole, ':')
		}
		strings.write_string(&whole, f.owner != nil ? f.owner.name : f.default_of != nil ? f.default_of.name : "")
		strings.write_byte(&whole, '.')
		strings.write_string(&whole, f.name)
		if len(concrete) > 0 do strings.write_string(&whole, key[strings.index_any(key, ",;"):])
		if had, apart := grew_params(f); had > 0 && len(f.params) > had do strings.write_string(&whole, apart)
		strings.write_string(&whole, given_apart(f, concrete))
		text = strings.to_string(whole)
	}
	both := xxhash.XXH3_128(transmute([]u8)text)
	name, apart := u64(both), u64(both >> 64)
	if stable_id_hash_bits < 64 do name &= (u64(1) << stable_id_hash_bits) - 1
	for {
		was, taken := g.instance_ids[name]
		// While a function's lowering is logged, the names its new instances took are in the log until it's published.
		if !taken && log != nil do was, taken = lab_log_instance_id(log, name)
		if !taken do break
		// The same pieces again go to the next name; another instance with this name goes to the next its own high half gives.
		name = was == apart ? (name ~ 1) * 0x9E3779B97F4A7C15 : (name ~ apart) * 0x9E3779B97F4A7C15
	}
	if log != nil do id^ = {name, apart}
	else do g.instance_ids[name] = apart
	digits: [11]u8
	return strings.concatenate({"fn_", name_digits(&digits, name)})
}

// `x` in base 62, in `digits`: 11 at most for 64 bits. The digits are letters and numbers only, so a name made of them never has a `_`
// that a fixed name's prefix, as `fn_box_new_`, ends with.
name_digits :: proc(digits: ^[11]u8, x: u64) -> string {
	letters := "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
	x, at := x, len(digits)
	for {
		at -= 1
		digits[at] = letters[x % 62]
		x /= 62
		if x == 0 do break
	}
	return string(digits[at:])
}

c_fn_name :: proc(f: ^Fn_Info) -> string {
	return f.decl.c_name != "" ? f.decl.c_name : f.name
}
