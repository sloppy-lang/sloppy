package sloppy

import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:strings"

// Calls into other C, as IR. What's called is only known by its `extern` declaration here, so each call says what it took that to mean, and the
// headers are asked about it before the IR is used: see lab_outside_settle. Where they say something else, the call is left to its C.

// A value on its way to C: a word, and a letter for what C has to take it as. `i` is an integer, `b` a bool, `d` a double, `s` a float and
// `p` a pointer.
@(private = "file")
Passed :: struct {word: int, how: u8}

@(private = "file")
how_of :: proc(t: ^Type) -> u8 {
	t := prune(t)
	switch {
	case lab_float_type(t): return 'd'
	case lab_f32_prim(t): return 's'
	case t.kind == .Prim && t.prim == .Bool: return 'b'
	case t.kind == .Prim && t.prim == .String, t.kind == .Named: return 'p'
	}
	return 'i'
}

// What C gives back, with how wide it is and whether it has a sign.
@(private = "file")
gives_of :: proc(t: ^Type) -> string {
	ct := lab_box_ctype(t)
	switch ct.name {
	case "int64_t": return "i8"
	case "int32_t": return "i4"
	case "int16_t": return "i2"
	case "int8_t": return "i1"
	case "uint64_t": return "u8"
	case "uint32_t": return "u4"
	case "uint16_t": return "u2"
	case "uint8_t": return "u1"
	}
	return ""
}

// The call itself. What it gives is a word: an integer is extended, and a bool is 0 or 1. With `through` it's made by what's at that
// address, which is given one thing first: see floats_back.
@(private = "file")
enter :: proc(c: ^Lab_Con, name: string, args: []Passed, gives: string, through := -1) -> int {
	says := strings.builder_make()
	fmt.sbprintf(&says, "%s %s ", name, gives)
	kinds, ids := make([]Lab_Kind, len(args)), make([]int, len(args))
	for a, i in args {
		strings.write_byte(&says, a.how == 'r' ? 'p' : a.how)
		ids[i] = a.word
		if a.how == 'r' {
			kinds[i] = .Sret // `r` is where C writes a struct it gives back, on AArch64
		} else if a.how == 'd' || a.how == 's' || a.how == 'f' {
			kinds[i] = .F64 // `f` is a struct's eightbyte of floats, or on AArch64 one of its floats
		} else if a.how == 'k' {
			kinds[i] = .Stack // and `k` one of a struct that's copied on the stack
		} else {
			kinds[i] = c.fn.code[a.word].kind
		}
	}
	// Those past the registers go on the stack, as the writers do for any call.
	if len(args) > LAB_MAX_PARAMS || !lab_verify_name(name, "") do c.ok = false
	append(&c.fn.outside, strings.to_string(says))
	result := Lab_Kind.I64
	switch gives {
	case "v": result = .Void
	case "d", "s": result = .F64
	case "o": result = .Optional
	case "q": result = .Pair_F64
	case "e": result = .F64_I64
	case "g": result = .F64_F64
	}
	append(&c.fn.calls, Lab_Call{symbol = through < 0 ? strings.clone(name) : "", result = result, params = kinds, args = ids})
	// A variadic function's call says where its `...` starts, so the writer says how many floats it's given, as C's call does.
	// One made `through` is AArch64's, which passes the same either way.
	r := through < 0 ? lab_mem_op(&c.b, .Call, gives == "v" ? .Void : .I64, len(c.fn.calls) - 1, value = c.variadic != "" && name == c.variadic ? 1 + i64(c.named) : 0) :
	     lab_mem_op(&c.b, .Call_Ptr, .I64, through, len(c.fn.calls) - 1)
	switch gives {
	case "o", "q", "e", "g":
		// A struct in two registers. The caller reads the second word next, which has to come straight after the call.
	case "b":  return lab_mem_op(&c.b, .And, .I64, r, lab_mem_const(&c.b, 0xff))
	case "i8":
		// C widens what the header says is narrower. See lab_outside_settle.
		all := lab_mem_const(&c.b, -1)
		at := lab_mem_op(&c.b, .And, .I64, r, all)
		append(&c.fn.widens, Lab_Widen{len(c.fn.outside) - 1, at})
		return at
	case "s":  return lab_mem_op(&c.b, .Extend, .I64, r, value = 0, width = 4)
	case "i1": return lab_mem_op(&c.b, .Extend, .I64, r, value = 1, width = 1)
	case "i2": return lab_mem_op(&c.b, .Extend, .I64, r, value = 1, width = 2)
	case "i4": return lab_mem_op(&c.b, .Extend, .I64, r, value = 1, width = 4)
	case "u1": return lab_mem_op(&c.b, .Extend, .I64, r, value = 0, width = 1)
	case "u2": return lab_mem_op(&c.b, .Extend, .I64, r, value = 0, width = 2)
	case "u4": return lab_mem_op(&c.b, .Extend, .I64, r, value = 0, width = 4)
	}
	return r
}

@(private = "file")
Site :: struct {
	location: string, // a literal, or a place in the table of them
	checked:  bool, // stops where the task has, as extern_call does
}

// Where the call is, for what stops there.
@(private = "file")
place_of :: proc(c: ^Lab_Con, s: Site) -> int {
	PLACES :: "fn_0_lab_places[sl_a"
	if !strings.has_prefix(s.location, PLACES) do return lab_con_location(c, s.location)
	n := 0
	for d in s.location[len(PLACES):] {
		if d < '0' || d > '9' do break
		n = n*10 + int(d-'0')
	}
	if n >= len(c.fn.params) {
		c.ok = false
		return 0
	}
	return lab_con_place(c, n)
}

// The last of what's passed, as C passes it through `...`: a float as a double, and a bool as an `int`. A narrow number is already the
// whole word C reads an `int` of.
@(private = "file")
promoted :: proc(c: ^Lab_Con, args: ^[dynamic]Passed) {
	a := &args[len(args) - 1]
	switch a.how {
	case 's': a^ = {lab_con_change(c, a.word, 2, 4, 8), 'd'}
	case 'b':
		// A bool is a word that's 0 or 1, of which C's `bool` is the low byte.
		if c.fn.code[a.word].kind == .Bool {
			word := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			on := lab_mem_op(&c.b, .When, .Void, a.word)
			lab_mem_op(&c.b, .Store, .Void, word, lab_mem_const(&c.b, 1))
			lab_mem_land(&c.b, on)
			a^ = {lab_mem_op(&c.b, .Load, .I64, word), 'i'}
		} else do a^ = {lab_mem_op(&c.b, .And, .I64, a.word, lab_mem_const(&c.b, 0xff)), 'i'}
	}
}

// A number that C has no room for, or this hasn't.
@(private = "file")
unfit :: proc(c: ^Lab_Con, s: Site, symbol: string, value: int, what: string) {
	at := place_of(c, s)
	append(&c.texts, what)
	lab_con_words(c, symbol, {at, value, lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)})
	lab_con_never_back(c)
	lab_con_zero(c)
}

@(private = "file")
fail :: proc(c: ^Lab_Con, s: Site, why: string) {
	at := place_of(c, s)
	append(&c.texts, strings.clone(why))
	lab_con_words(c, c.g.tasks ? "sl_panic_soft" : "sl_panic", {at, lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)})
}

// Goes back with nothing if the task is stopping, once what's `held` is let go of.
@(private = "file")
unwind :: proc(c: ^Lab_Con, s: Site, held := -1) {
	if !c.g.tasks || !s.checked do return
	told := lab_mem_op(&c.b, .And, .I64, lab_con_words(c, "sl_unwound", {}, .I64), lab_mem_const(&c.b, 0xff))
	on := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, told, 0))
	if held >= 0 do lab_con_words(c, "lab_release", {held})
	lab_con_zero(c)
	lab_mem_land(&c.b, on)
}

@(private = "file")
bytes_of :: proc(c: ^Lab_Con, s: int) -> int {return lab_mem_op(&c.b, .Read, .I64, s, value = 24, width = 8)}

@(private = "file")
no_nul :: proc(c: ^Lab_Con, s: Site, text: int, name: string) {
	zero := lab_mem_const(&c.b, 0)
	found := lab_con_words(c, "memchr", {bytes_of(c, text), zero, lab_mem_op(&c.b, .Read, .I64, text, value = 16, width = 8)}, .I64)
	none := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, found, 0))
	fail(c, s, aprintf("a string with a NUL byte in it was lent to `%s`, and C would only see the part before it", name))
	lab_con_zero(c)
	lab_mem_land(&c.b, none)
}

// A string of C's, copied.
@(private = "file")
copied :: proc(c: ^Lab_Con, bytes: int) -> int {
	return lab_con_words(c, "sl_string_copy_valid", {bytes, lab_con_words(c, "strlen", {bytes}, .I64)}, .I64)
}

@(private = "file")
handle_of :: proc(c: ^Lab_Con, pointer: int, drop: string) -> int {
	if drop == "" do c.ok = false
	made := lab_con_words(c, "sl_alloc", {lab_mem_const(&c.b, 24), lab_entry_symbol(&c.b, drop)}, .Obj)
	lab_mem_op(&c.b, .Write, .Void, made, pointer, 16, 8)
	return made
}

// A number of C's by its own name, which is the same everywhere a native build is for.
@(private = "file")
C_Number :: struct {wide: int, signed: bool}

@(private = "file")
c_number :: proc(name: string, facts: ^Lab_IR_Facts = nil) -> (n: C_Number, ok: bool) #optional_ok {
	switch name {
	// A plain `char` is signed on x86-64 and unsigned on AArch64, as lab_ir_c_int has it.
	case "char": return {1, !lab_arm()}, true
	case "signed char", "int8_t": return {1, true}, true
	case "unsigned char", "uint8_t": return {1, false}, true
	case "short", "int16_t": return {2, true}, true
	case "unsigned short", "uint16_t": return {2, false}, true
	case "int", "int32_t": return {4, true}, true
	case "unsigned int", "unsigned", "uint32_t": return {4, false}, true
	case "long", "long long", "int64_t", "ssize_t", "ptrdiff_t": return {8, true}, true
	case "unsigned long", "unsigned long long", "size_t", "uint64_t": return {8, false}, true
	}
	// One a prepared header names, in a strict build, which is what that header says.
	if facts != nil {
		if canon, named := facts.c_numbers[name]; named && canon != name do return c_number(canon)
	}
	return {}, false
}

Lab_IR_Int :: struct {wide: int, signed: bool}

Lab_IR_C_Type :: struct {
	spelled, canon: string,
}

lab_ir_c_int :: proc(canon: string) -> (Lab_IR_Int, bool) {
	switch canon {
	// A plain `char` is signed on x86-64 and unsigned on AArch64.
	case "char": return {1, !lab_arm()}, true
	case "signed char", "int8_t": return {1, true}, true
	case "unsigned char", "uint8_t": return {1, false}, true
	case "short", "int16_t": return {2, true}, true
	case "unsigned short", "uint16_t": return {2, false}, true
	case "int", "int32_t": return {4, true}, true
	case "unsigned int", "unsigned", "uint32_t": return {4, false}, true
	case "long", "long long", "int64_t", "ssize_t", "ptrdiff_t": return {8, true}, true
	case "unsigned long", "unsigned long long", "size_t", "uint64_t": return {8, false}, true
	}
	return {}, false
}


// A `float` or an `f32` in a slot, or that C gives back beside slots.
lab_ir_slot_float :: proc(t: ^Type) -> bool {
	return t != nil && (lab_float_type(prune(t)) || lab_f32_prim(prune(t)))
}

// What a strict import keeps in a slot for C to write: an `int` or one
// of the fixed-size integers.

lab_ir_slot_number :: proc(t: ^Type) -> bool {
	if t == nil do return false
	t := prune(t)
	_, fixed := lab_ir_fixed(t)
	// And C's `bool`, a byte that's 0 or 1.
	return fixed || types_equal(t, t_int) || t.kind == .Prim && t.prim == .Bool
}

// What one strict build read from the prepared headers: what each number
// type a header names is, as `typedef long long out_offset`, one name one
// integer, and each C struct the program declares. Per build, never shared.
Lab_IR_Facts :: struct {
	c_numbers: map[string]string,
	structs:   map[^Named_Info]Lab_IR_Struct_Use,
	variadic:  map[^Fn_Decl]int, // a function that takes `...`, and how many parameters the header names before it
	macros:    [dynamic]Lab_IR_Macro, // each function-like macro the program declares, in order, called through an entry: see kit_macro_entries
	by_address: map[^Fn_Decl]bool, // one whose entry takes the address of each struct C takes by value, and of room for one C gives back
}

// A declaration of a C macro that takes arguments, and the preparation of the headers that define it.
Lab_IR_Macro :: struct {
	pkg:      ^Package,
	decl:     ^Fn_Decl,
	prepared: string, // its directory
	agreed:   bool, // a function's, already held to its header
}

// Whether a call hands C's structs to an entry by their address: see lab_ir_through_entry.
@(private = "file")
structs_by_address :: proc(g: ^Gen, f: ^Fn_Info) -> bool {
	facts := lab_ir_facts_of(g)
	return facts != nil && f.decl in facts.by_address
}

lab_ir_facts_of :: proc(g: ^Gen) -> ^Lab_IR_Facts {
	return g != nil && g.ir_only != nil ? g.ir_only.facts : nil
}

// The width of one of Sloppy's own fixed-size integers.
lab_ir_fixed :: proc(t: ^Type) -> (Lab_IR_Int, bool) {
	t := prune(t)
	if t == nil || t.kind != .Prim do return {}, false
	#partial switch t.prim {
	case .I8: return {1, true}, true
	case .I16: return {2, true}, true
	case .I32: return {4, true}, true
	case .U8: return {1, false}, true
	case .U16: return {2, false}, true
	case .U32: return {4, false}, true
	case .I64: return {8, true}, true
	case .U64: return {8, false}, true
	}
	return {}, false
}

// A C struct as the facts prepared from its header lay it out.
Lab_IR_Struct_Field :: struct {
	name, kind: string, // kind is `field`, `bits` or `anonymous`
	offset:     int,
	type:       Lab_IR_C_Type, // of one item, for an array
	bound:      string, // how many, for an array: `0` for none
}

Lab_IR_Struct :: struct {
	key, at, tag: string,
	size, align:  int,
	fields:       []Lab_IR_Struct_Field,
}

// A C struct the program declares, by the record it is here: its facts,
// every struct those headers lay out, and which field of C's each of the
// record's is. Only what lab_ir_imports checked is here.
Lab_IR_Struct_Use :: struct {
	facts: ^Lab_IR_Struct,
	all:   map[string]^Lab_IR_Struct,
	named: []int,
	lengths: []int, // which field of C's each `lengthOf` is
}

lab_ir_struct_use :: proc(facts: ^Lab_IR_Facts, t: ^Type) -> (use: Lab_IR_Struct_Use, ok: bool) {
	t := prune(t)
	if facts == nil || t == nil || t.kind != .Named || c_struct_of(t) == nil do return {}, false
	return facts.structs[t.info]
}

// How SysV passes an eightbyte.
Lab_IR_Class :: enum u8 {None, Int, Sse}

// One field's C type: its size and class, or the struct it is.
lab_ir_leaf :: proc(all: map[string]^Lab_IR_Struct, canon: string) -> (size: int, class: Lab_IR_Class, nested: ^Lab_IR_Struct) {
	if n, ok := lab_ir_c_int(canon); ok do return n.wide, .Int, nil
	switch canon {
	case "bool": return 1, .Int, nil
	case "float": return 4, .Sse, nil
	case "double": return 8, .Sse, nil
	}
	if strings.has_suffix(canon, "*") do return 8, .Int, nil
	if s, ok := all[canon]; ok do return s.size, .None, s
	return 0, .None, nil
}

lab_ir_bound :: proc(f: Lab_IR_Struct_Field) -> (count: int, ok: bool) {
	if f.bound == "0" do return 1, true
	n := 0
	for b in transmute([]u8)f.bound {
		if b < '0' || b > '9' || n > 1 << 20 do return 0, false
		n = n*10 + int(b - '0')
	}
	return n, n > 0
}

// The class of each eightbyte of a struct of 16 bytes at most, from every
// field C has, named here or not. False for what SysV puts in memory
// whatever its size, as an unaligned field, and for what isn't known.
lab_ir_struct_classes :: proc(all: map[string]^Lab_IR_Struct, s: ^Lab_IR_Struct, base: int, out: ^[2]Lab_IR_Class, depth := 0) -> bool {
	// A union's members are each at its start, as its facts' offsets say, and an eightbyte any of them has a word in is INTEGER, as for a
	// struct's fields that share one.
	if depth > 16 || s.tag != "struct" && s.tag != "union" || s.size > 16 do return false
	for f in s.fields {
		if f.kind != "field" do return false
		count := lab_ir_bound(f) or_return
		size, class, nested := lab_ir_leaf(all, f.type.canon)
		if size == 0 do return false
		for k in 0 ..< count {
			at := base + f.offset + k*size
			if nested != nil {
				lab_ir_struct_classes(all, nested, at, out, depth + 1) or_return
				continue
			}
			if at % size != 0 || at + size > 16 do return false
			if out[at/8] != .Int do out[at/8] = class
		}
	}
	return true
}

// What a struct is made of, every field C has counted, for AAPCS64.
Lab_IR_Leaves :: struct {doubles, floats, others, unknown: int}

lab_ir_struct_leaves :: proc(all: map[string]^Lab_IR_Struct, s: ^Lab_IR_Struct, counts: ^Lab_IR_Leaves, depth := 0) {
	if depth > 16 || s.tag != "struct" {
		counts.unknown += 1
		return
	}
	for f in s.fields {
		count, bounded := lab_ir_bound(f)
		size, class, nested := lab_ir_leaf(all, f.type.canon)
		if f.kind != "field" || !bounded || size == 0 {
			counts.unknown += 1
			continue
		}
		for _ in 0 ..< count {
			switch {
			case nested != nil: lab_ir_struct_leaves(all, nested, counts, depth + 1)
			case class == .Int: counts.others += 1
			case size == 8: counts.doubles += 1
			case: counts.floats += 1
			}
		}
	}
}

// How many floats or doubles a struct is, and how wide each is, when AAPCS64 has it as a homogeneous aggregate: one to four of the same
// and nothing else, 32 bytes at most, each of which goes in a float register of its own. 0 for any other, which is words, or an address
// when it's over 16 bytes. False for what isn't known, unless something in it says it can't be one.
lab_ir_struct_floats :: proc(use: Lab_IR_Struct_Use) -> (count, wide: int, ok: bool) {
	if use.facts.size > 32 do return 0, 0, true
	n: Lab_IR_Leaves
	lab_ir_struct_leaves(use.all, use.facts, &n)
	if n.unknown > 0 && (use.facts.size <= 16 || n.others == 0) do return 0, 0, false
	if n.others > 0 || n.doubles > 0 && n.floats > 0 || n.doubles + n.floats > 4 do return 0, 0, true
	return n.doubles + n.floats, n.doubles > 0 ? 8 : 4, n.doubles + n.floats > 0
}

// How a struct goes to C by value: the kind of each word, given the
// registers left, or nothing where it can't. A struct of more than 16
// bytes, or one with too few registers left, is copied on the stack.
//
// On AArch64 a struct of words goes in integer registers and one of up to four floats or doubles in float ones, a register each (`s` for a
// float). One with registers left for only part of it goes on the stack, packed as it is, and C passes nothing more in those registers:
// words that are nothing (`z`, or `y` for a float) fill the ones that are left first. Any other of more than 16 bytes is copied, and the
// copy's address passed (`R`). See struct_args.
lab_ir_struct_words :: proc(use: Lab_IR_Struct_Use, ints, floats: ^int) -> (kinds: []u8, ok: bool) {
	s := use.facts
	count := (s.size + 7) / 8
	if count == 0 || s.align > 16 do return nil, false
	kinds = make([]u8, count, context.temp_allocator)
	if lab_arm() {
		// A union's members overlap, and how AAPCS64 passes one, or one aligned to 16, isn't worked out here.
		if s.align > 8 || s.tag != "struct" do return nil, false
		singles, wide := lab_ir_struct_floats(use) or_return
		if s.size > 16 && singles == 0 {
			ints^ = max(ints^ - 1, 0)
			kinds[0] = 'R'
			return kinds[:1], true
		}
		left := singles > 0 ? floats : ints
		need := singles > 0 ? singles : count
		fits := left^ >= need
		pad := fits ? 0 : left^
		left^ = fits ? left^ - need : 0
		kinds = make([]u8, pad + (fits ? need : count), context.temp_allocator)
		for &k, i in kinds do k = i < pad ? (singles > 0 ? 'y' : 'z') : singles == 0 ? 'i' : fits && wide == 4 ? 's' : 'f'
		return kinds, true
	}
	if s.size <= 16 {
		classes: [2]Lab_IR_Class
		lab_ir_struct_classes(use.all, s, 0, &classes) or_return
		// An eightbyte that's all padding, as the second of one aligned to 16 with 8 bytes in it, is in no register.
		if count == 2 && classes[1] == .None do count = 1
		want := 0
		for i in 0 ..< count do want += classes[i] == .Int ? 1 : 0
		if want <= ints^ && count - want <= floats^ {
			ints^ -= want
			floats^ -= count - want
			for i in 0 ..< count do kinds[i] = classes[i] == .Int ? 'i' : 'f'
			return kinds[:count], true
		}
	}
	// On the stack, where one aligned to 16 would have to be at an address that is, which struct_args doesn't see to; and a union's, whose
	// eightbytes aren't classed if it's more than 16 bytes.
	if s.align > 8 || s.tag != "struct" do return nil, false
	for &k in kinds do k = 'k'
	return kinds, true
}

// How C gives one back: in memory it's handed first (`m`), in one word
// (`i`, `f`), or in two (`o` for two integers, `q` for an integer and then
// a double, `e` for a double and then an integer, `g` for two doubles).
//
// On AArch64 one of words comes back in one or two integer registers, one float or double in a float register, and two to four of them in
// as many (`h`: see floats_back). Any other of more than 16 bytes is written where x8 says (`r` in place of `p`).
lab_ir_struct_result :: proc(use: Lab_IR_Struct_Use) -> (how: u8, ok: bool) {
	s := use.facts
	if lab_arm() {
		if s.tag != "struct" do return 0, false
		singles, _ := lab_ir_struct_floats(use) or_return
		if singles > 0 do return singles == 1 ? 'f' : 'h', true
		if s.size > 16 do return 'm', s.align <= 8
		return s.size <= 8 ? 'i' : 'o', true
	}
	// In memory, C's own room for it, which struct_room aligns as C does; a union's only where it's that big.
	if s.size > 16 do return 'm', s.align <= 16
	classes: [2]Lab_IR_Class
	lab_ir_struct_classes(use.all, s, 0, &classes) or_return
	if s.size <= 8 || classes[1] == .None do return classes[0] == .Int ? 'i' : 'f', true
	switch {
	case classes[0] == .Int && classes[1] == .Int: return 'o', true
	case classes[0] == .Int && classes[1] == .Sse: return 'q', true
	case classes[0] == .Sse && classes[1] == .Int: return 'e', true
	case classes[0] == .Sse && classes[1] == .Sse: return 'g', true
	}
	return 0, false
}

// The same for `enter`, of one in two registers.
@(private = "file")
struct_gives :: proc(how: u8) -> string {
	switch how {
	case 'q': return "q"
	case 'e': return "e"
	case 'g': return "g"
	}
	return "o"
}

// A number on its way to C as the C type it's declared, which it has to fit.
@(private = "file")
into_c :: proc(c: ^Lab_Con, s: Site, f: ^Fn_Info, x: Extern_Param, value: int) {
	n, known := c_number(x.c_type, lab_ir_facts_of(c.g))
	if !known {
		c.ok = false
		return
	}
	if n.wide == 8 && n.signed do return
	whole := n.wide < 8 ? lab_mem_op(&c.b, .Eq, .Bool, value, lab_mem_op(&c.b, .Extend, .I64, value, value = n.signed ? 1 : 0, width = n.wide)) : lab_mem_op(&c.b, .Lt, .Bool, lab_mem_const(&c.b, -1), value)
	fits := lab_mem_op(&c.b, .When, .Void, whole)
	unfit(c, s, "sl_c_unfit", value, aprintf("`%s` of `%s`, which is a C `%s`", x.name, f.name, x.c_type))
	lab_mem_land(&c.b, fits)
}

// Where C leaves an `out` or `inout` number: room on the adapter's stack, which is the task's own.
@(private = "file")
Slot :: struct {room, param: int}

@(private = "file")
slot_number :: proc(x: Extern_Param, facts: ^Lab_IR_Facts) -> (n: C_Number, ok: bool) {
	if x.c_type != "" do return c_number(x.c_type, facts)
	t := prune(x.resolved)
	if types_equal(t, t_int) do return {8, true}, true
	if t.kind == .Prim && t.prim == .Bool do return {1, false}, true
	fixed, is_fixed := lab_ir_fixed(t)
	return {fixed.wide, fixed.signed}, is_fixed
}

@(private = "file")
slot_of :: proc(c: ^Lab_Con, s: Site, f: ^Fn_Info, x: Extern_Param, arg: int) -> int {
	_, known := slot_number(x, lab_ir_facts_of(c.g))
	// A float's word is its bits, an f32's in the low half, which is where C reads and writes it.
	known ||= x.c_type == "" && lab_ir_slot_float(x.resolved)
	room := lab_mem_op(&c.b, .Room, .Obj, value = 8)
	start := lab_mem_const(&c.b, 0)
	if x.kind == .Inout {
		if !known || arg < 0 || arg >= len(c.fn.params) || c.fn.params[arg] == .Obj {
			c.ok = false
			return room
		}
		if x.c_type != "" do into_c(c, s, f, x, arg)
		start = arg
	}
	lab_mem_op(&c.b, .Write, .Void, room, start, 0, 8)
	return room
}

// What C left in one, as Sloppy has it.
@(private = "file")
slot_back :: proc(c: ^Lab_Con, s: Site, f: ^Fn_Info, x: Extern_Param, room: int) -> int {
	if x.c_type == "" && lab_ir_slot_float(x.resolved) do return lab_mem_op(&c.b, .Read, .I64, room, width = lab_f32_prim(prune(x.resolved)) ? 4 : 8)
	n, known := slot_number(x, lab_ir_facts_of(c.g))
	if !known {
		c.ok = false
		return 0
	}
	r := lab_mem_op(&c.b, .Read, .I64, room, width = n.wide)
	if n.wide < 8 do r = lab_mem_op(&c.b, .Extend, .I64, r, value = n.signed ? 1 : 0, width = n.wide)
	if n.wide == 8 && !n.signed && x.c_type != "" {
		fits := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, r, lab_mem_const(&c.b, 0)))
		unfit(c, s, "sl_c_unfit_back", r, aprintf("`%s` left it in `%s` as a C `%s`", f.name, x.name, x.c_type))
		lab_mem_land(&c.b, fits)
	}
	return r
}

// What calls the function that `frees` names, as a call of it by hand does: by the entry one that's only in its header has, a macro's, or the
// name the header links it by. See lab_ir_package_prepared.
@(private = "file")
freeing :: proc(g: ^Gen, f: ^Fn_Info) -> string {
	if g.ir_only != nil do if symbol := g.ir_only.imports[f.decl]; symbol != "" do return symbol
	return c_fn_name(f)
}

// The string C left in a slot, copied, as `string?`: None where it left NULL. What C made for the caller goes back once it's copied.
@(private = "file")
text_back :: proc(c: ^Lab_Con, left: int, frees: string) -> int {
	at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
	none := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, left, 0))
	lab_mem_op(&c.b, .Store, .Void, at, copied(c, left))
	if frees != "" do enter(c, frees, {{left, 'p'}}, "v")
	lab_mem_land(&c.b, none)
	return lab_mem_op(&c.b, .Load, .I64, at)
}

// A struct passed by value, in the words lab_ir_struct_words says, from `room`: each word read from it, or each float for `s`, a word
// that's nothing for `z` or `y`, and for `R` its address, or a copy's when `copy`.
@(private = "file")
struct_args :: proc(c: ^Lab_Con, room: int, use: Lab_IR_Struct_Use, kinds: []u8, args: ^[dynamic]Passed, copy: bool) {
	w := 0
	for how in kinds {
		switch how {
		case 'z', 'y':
			append(args, Passed{lab_mem_const(&c.b, 0), how == 'z' ? 'i' : 'f'})
		case 'R':
			at := room
			if copy {
				size := lab_mem_round(max(use.facts.size, 8), 8)
				at = lab_mem_op(&c.b, .Room, .Obj, value = i64(size))
				for k := 0; k < size; k += 8 do lab_mem_op(&c.b, .Write, .Void, at, lab_mem_op(&c.b, .Read, .I64, room, value = i64(k), width = 8), i64(k), 8)
			}
			append(args, Passed{at, 'p'})
		case 's':
			append(args, Passed{lab_mem_op(&c.b, .Read, .I64, room, value = i64(4*w), width = 4), 'f'}) // not `s`, which `...` makes a double
			w += 1
		case:
			append(args, Passed{lab_mem_op(&c.b, .Read, .I64, room, value = i64(8*w), width = 8), how})
			w += 1
		}
	}
}

// Calls what gives back a struct of two to four floats or doubles on AArch64, each in a float register of its own, which a call's result
// here can't say. The runtime's sl_call_floats makes the call, with everything where C has it, and leaves v0 to v3 in what x8 says, which
// starts with the function and room for its own two words. Its address is read rather than named: calls that pass different things
// are to one function, and LLVM would make them agree with each other.
@(private = "file")
floats_back :: proc(c: ^Lab_Con, name: string, args: []Passed, room: int, use: Lab_IR_Struct_Use) {
	count, wide, known := lab_ir_struct_floats(use)
	if !known || !lab_arm() {
		c.ok = false
		return
	}
	BACK :: 24
	kept := lab_mem_op(&c.b, .Room, .Obj, value = BACK + 4*8)
	lab_mem_op(&c.b, .Write, .Void, kept, lab_entry_symbol(&c.b, name), 0, 8)
	append(&c.texts, "sl_call_floats_at")
	through := lab_mem_op(&c.b, .Read, .Obj, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1), width = 8)
	passed := make([dynamic]Passed, context.temp_allocator)
	append(&passed, Passed{kept, 'r'})
	append(&passed, ..args)
	enter(c, name, passed[:], "p", through)
	for k in 0 ..< count do lab_mem_op(&c.b, .Write, .Void, room, lab_mem_op(&c.b, .Read, .I64, kept, value = i64(BACK + 8*k), width = wide), i64(wide*k), wide)
}

// A C struct's room on the adapter's stack, all zeros, so what the record doesn't name is. Room is aligned to 8, so for one C aligns to 16
// it's a word longer and starts 8 bytes in where it would be at an odd word.
@(private = "file")
struct_room :: proc(c: ^Lab_Con, use: Lab_IR_Struct_Use) -> int {
	size := lab_mem_round(max(use.facts.size, 8), 8)
	room := lab_mem_op(&c.b, .Room, .Obj, value = i64(size + (use.facts.align > 8 ? 8 : 0)))
	if use.facts.align > 8 {
		// Its address as a number, which only memory turns it into, then 8 more where that's at an odd word.
		lab_mem_op(&c.b, .Write, .Void, room, room, 0, 8)
		address := lab_mem_op(&c.b, .Read, .I64, room, value = 0, width = 8)
		room = lab_mem_op(&c.b, .Offset, .Obj, room, lab_mem_op(&c.b, .And, .I64, address, lab_mem_const(&c.b, 8)), 1)
	}
	zero := lab_mem_const(&c.b, 0)
	if size > 256 do lab_con_words(c, "memset", {room, zero, lab_mem_const(&c.b, i64(size))})
	else do for at := 0; at < size; at += 8 do lab_mem_op(&c.b, .Write, .Void, room, zero, i64(at), 8)
	return room
}

// Where a record's fields are, and how wide each is.
@(private = "file")
record_fields :: proc(c: ^Lab_Con, t: ^Type) -> (offsets, widths: []int, ok: bool) {
	shape, known := lab_con_shape_of(c.g, lab_box_ctype(t))
	_, words, _ := lab_whole_words(c.g, t)
	if !known || shape.kind != .Fields || len(shape.slots) != len(t.info.fields) + words do return nil, nil, false
	offsets, widths = make([]int, len(shape.slots), context.temp_allocator), make([]int, len(shape.slots), context.temp_allocator)
	_, _ = lab_mem_fields(c.g, shape.slots, shape.header, offsets) or_return
	for slot, i in shape.slots {
		layout := lab_mem_layout(c.g, slot.ct) or_return
		widths[i] = layout.size
	}
	return offsets, widths, true
}

// A list's length and items, and how far apart and how wide they are.
@(private = "file")
list_items :: proc(c: ^Lab_Con, t: ^Type) -> (at: i64, stride: i64, width: int, layout: Lab_List_Layout, ok: bool) {
	layout = c.g.lab_list_layouts[lab_layout_id(lab_box_ctype(t).id)] or_return
	item := lab_mem_layout(c.g, layout.item) or_return
	if item.size == 0 || item.align > 8 do return 0, 0, 0, layout, false
	return layout.room ? 24 : 16, i64(lab_mem_round(item.size, item.align)), item.size, layout, true
}

// One number of a record's going where C has it, as stock's struct_into: one C has a type of its own for has to fit it.
@(private = "file")
number_into :: proc(c: ^Lab_Con, s: Site, c_type: string, value, room, at, width: int, what: string) {
	if c_type != "" {
		n, known := c_number(c_type, lab_ir_facts_of(c.g))
		if !known {
			c.ok = false
			return
		}
		if n.wide < 8 || !n.signed {
			whole := n.wide < 8 ? lab_mem_op(&c.b, .Eq, .Bool, value, lab_mem_op(&c.b, .Extend, .I64, value, value = n.signed ? 1 : 0, width = n.wide)) : lab_mem_op(&c.b, .Lt, .Bool, lab_mem_const(&c.b, -1), value)
			fits := lab_mem_op(&c.b, .When, .Void, whole)
			unfit(c, s, "sl_c_unfit", value, what)
			lab_mem_land(&c.b, fits)
		}
		lab_mem_op(&c.b, .Write, .Void, room, value, i64(at), n.wide)
		return
	}
	lab_mem_op(&c.b, .Write, .Void, room, value, i64(at), width)
}

// And back, as stock's struct_back: one C has a type of its own for is extended from it, and an unsigned one of 64 bits has to fit an `int`.
@(private = "file")
number_back :: proc(c: ^Lab_Con, s: Site, c_type: string, room, at, width: int, what: string, check: bool) -> int {
	if c_type == "" do return lab_mem_op(&c.b, .Read, .I64, room, value = i64(at), width = width)
	n, known := c_number(c_type, lab_ir_facts_of(c.g))
	if !known {
		c.ok = false
		return 0
	}
	r := lab_mem_op(&c.b, .Read, .I64, room, value = i64(at), width = n.wide)
	if n.wide < 8 do r = lab_mem_op(&c.b, .Extend, .I64, r, value = n.signed ? 1 : 0, width = n.wide)
	if check && n.wide == 8 && !n.signed {
		fits := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, r, lab_mem_const(&c.b, 0)))
		unfit(c, s, "sl_c_unfit_back", r, what)
		lab_mem_land(&c.b, fits)
	}
	return r
}

// What a record that's a C struct here holds, written where C has it in `room` from `base`.
@(private = "file")
struct_into :: proc(c: ^Lab_Con, s: Site, f: ^Fn_Info, t: ^Type, record, room, base: int, depth := 0) {
	t := canon(t)
	use, known := lab_ir_struct_use(lab_ir_facts_of(c.g), t)
	in_c := c_struct_of(t)
	offsets, widths, laid := record_fields(c, t)
	whole, words, kept := lab_whole_words(c.g, t)
	if !known || !laid || depth > 16 || in_c.rest && (!kept || 8*words < use.facts.size) || len(use.lengths) != len(in_c.lengths) {
		c.ok = false
		return
	}
	// With `..`, C's own struct first, as the record kept it, and then the fields the declaration names over it.
	for k in 0 ..< (in_c.rest ? words : 0) {
		width := min(8, use.facts.size - 8*k)
		if width <= 0 do break
		v := lab_mem_op(&c.b, .Read, .I64, record, value = i64(offsets[whole + k]), width = 8)
		copy_bytes(c, room, base + 8*k, v, width)
	}
	for field, i in t.info.fields {
		ft := canon(field.type)
		cf := in_c.fields[i]
		fact := use.facts.fields[use.named[i]]
		at := base + fact.offset
		what := aprintf("`%s` of the `%s` given to `%s`", field.name, t.info.name, f.name)
		switch {
		case cf.pointer:
			// A buffer lent for the call: the address of its bytes, as a `pointer` parameter passes.
			buffer := lab_mem_op(&c.b, .Read, .Obj, record, value = i64(offsets[i]), width = 8)
			lab_mem_op(&c.b, .Write, .Void, room, bytes_of(c, buffer), i64(at), 8)
		case cf.count > 0:
			list := lab_mem_op(&c.b, .Read, .Obj, record, value = i64(offsets[i]), width = 8)
			head, stride, width, _, listed := list_items(c, ft)
			size, _, _ := lab_ir_leaf(use.all, fact.type.canon)
			if !listed || size == 0 {
				c.ok = false
				return
			}
			length := lab_mem_op(&c.b, .Read, .I64, list, value = head, width = 8)
			same := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, length, lab_mem_const(&c.b, i64(cf.count))))
			fail(c, s, aprintf("`%s` of a `%s` is an array of %d in C, and the list given to `%s` isn't that long", field.name, t.info.name, cf.count, f.name))
			lab_con_zero(c)
			lab_mem_land(&c.b, same)
			items := lab_mem_op(&c.b, .Read, .Obj, list, value = head + 16, width = 8)
			for k in 0 ..< cf.count {
				v := lab_mem_op(&c.b, .Read, .I64, items, value = i64(k)*stride, width = width)
				number_into(c, s, cf.c_type, v, room, at + k*size, size, what)
			}
		case c_struct_of(ft) != nil:
			struct_into(c, s, f, ft, lab_mem_op(&c.b, .Read, .Obj, record, value = i64(offsets[i]), width = 8), room, at, depth + 1)
		case:
			size, _, _ := lab_ir_leaf(use.all, fact.type.canon)
			if size == 0 || cf.c_type == "" && size != widths[i] {
				c.ok = false
				return
			}
			v := lab_mem_op(&c.b, .Read, .I64, record, value = i64(offsets[i]), width = widths[i])
			number_into(c, s, cf.c_type, v, room, at, size, aprintf("%s, which is a C `%s`", what, cf.c_type))
		}
		if !c.ok do return
	}
	// And how long each lent buffer is, in the field of C's that says so, which the record doesn't have.
	for length, k in in_c.lengths {
		fact := use.facts.fields[use.lengths[k]]
		size, _, _ := lab_ir_leaf(use.all, fact.type.canon)
		c_type := length_c_type(length)
		if size == 0 || length.source < 0 || c_type == "" {
			c.ok = false
			return
		}
		source := t.info.fields[length.source].name
		buffer := lab_mem_op(&c.b, .Read, .Obj, record, value = i64(offsets[length.source]), width = 8)
		n := lab_mem_op(&c.b, .Read, .I64, buffer, value = 16, width = 8)
		number_into(c, s, c_type, n, room, base + fact.offset, size, aprintf("the length of `%s` of the `%s` given to `%s`, which is a C `%s`", source, t.info.name, f.name, c_type))
		if !c.ok do return
	}
}

// A `lengthOf` field's C type: what the declaration says, or the one of its own size a fixed-size integer is.
@(private = "file")
length_c_type :: proc(length: Extern_Length) -> string {
	if length.c_type != "" do return length.c_type
	t := prune(length.resolved)
	if types_equal(t, t_int) do return "int64_t"
	n, fixed := lab_ir_fixed(t)
	if !fixed do return ""
	switch n.wide {
	case 1: return n.signed ? "int8_t" : "uint8_t"
	case 2: return n.signed ? "int16_t" : "uint16_t"
	case 4: return n.signed ? "int32_t" : "uint32_t"
	}
	return n.signed ? "int64_t" : "uint64_t"
}

// What C left in a struct, as a new record. Each number is checked before
// anything is made, so a panic leaves nothing behind.
@(private = "file")
//
// A buffer that was lent in a field isn't C's to give back, so the new record holds the one `lent`, the record passed, held: only an `inout`
// brings back a struct that lends. C is held to having left the pointer and its length as they were, as stock's struct_back has it.
struct_back :: proc(c: ^Lab_Con, s: Site, f: ^Fn_Info, t: ^Type, room, base: int, check: bool, depth := 0, lent := -1) -> int {
	t := canon(t)
	use, known := lab_ir_struct_use(lab_ir_facts_of(c.g), t)
	in_c := c_struct_of(t)
	offsets, widths, laid := record_fields(c, t)
	whole, words, kept := lab_whole_words(c.g, t)
	if !known || !laid || depth > 16 || in_c.rest && (!kept || 8*words < use.facts.size) || len(use.lengths) != len(in_c.lengths) {
		c.ok = false
		return 0
	}
	made := 0
	if !check {
		shape, _ := lab_con_shape_of(c.g, lab_box_ctype(t))
		made = lab_con_object(c, lab_box_ctype(t), shape)
	}
	for field, i in t.info.fields {
		ft := canon(field.type)
		cf := in_c.fields[i]
		fact := use.facts.fields[use.named[i]]
		at := base + fact.offset
		what := aprintf("`%s` left it in `%s` of a `%s` as a C `%s`", f.name, field.name, t.info.name, cf.c_type)
		switch {
		case cf.pointer:
			if lent < 0 {
				c.ok = false
				return 0
			}
			was := lab_mem_op(&c.b, .Read, .Obj, lent, value = i64(offsets[i]), width = 8)
			if check {
				left := lab_mem_op(&c.b, .Read, .I64, room, value = i64(at), width = 8)
				same := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, left, bytes_of(c, was)))
				fail(c, s, aprintf("`%s` moved `%s` of the `%s` it was lent, and a buffer that's lent stays the program's: C can't swap it for memory of its own", f.name, field.name, t.info.name))
				lab_con_zero(c)
				lab_mem_land(&c.b, same)
				for length, k in in_c.lengths {
					if length.source != i do continue
					lf := use.facts.fields[use.lengths[k]]
					size, _, _ := lab_ir_leaf(use.all, lf.type.canon)
					n := number_back(c, s, length_c_type(length), room, base + lf.offset, size, "", false)
					kept := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, n, lab_mem_op(&c.b, .Read, .I64, was, value = 16, width = 8)))
					fail(c, s, aprintf("`%s` changed `%s` of the `%s` it was lent, which is how long the buffer in `%s` is, and that's the program's to say", f.name, length.name, t.info.name, field.name))
					lab_con_zero(c)
					lab_mem_land(&c.b, kept)
				}
			} else {
				lab_con_words(c, "lab_retain", {was})
				lab_mem_op(&c.b, .Write, .Void, made, was, i64(offsets[i]), 8)
			}
		case cf.count > 0:
			head, stride, width, layout, listed := list_items(c, ft)
			size, _, _ := lab_ir_leaf(use.all, fact.type.canon)
			if !listed || size == 0 {
				c.ok = false
				return 0
			}
			list, items: int
			if !check {
				list = lab_con_new_list(c, layout.owner, lab_mem_const(&c.b, i64(cf.count)))
				lab_mem_op(&c.b, .Write, .Void, list, lab_mem_const(&c.b, i64(cf.count)), head, 8)
				items = lab_mem_op(&c.b, .Read, .Obj, list, value = head + 16, width = 8)
			}
			for k in 0 ..< cf.count {
				v := number_back(c, s, cf.c_type, room, at + k*size, size, what, check)
				if !check do lab_mem_op(&c.b, .Write, .Void, items, v, i64(k)*stride, width)
			}
			if !check do lab_mem_op(&c.b, .Write, .Void, made, list, i64(offsets[i]), 8)
		case c_struct_of(ft) != nil:
			inner := struct_back(c, s, f, ft, room, at, check, depth + 1, lent >= 0 && lends(ft) ? lab_mem_op(&c.b, .Read, .Obj, lent, value = i64(offsets[i]), width = 8) : -1)
			if !check do lab_mem_op(&c.b, .Write, .Void, made, inner, i64(offsets[i]), 8)
		case:
			size, _, _ := lab_ir_leaf(use.all, fact.type.canon)
			if size == 0 || cf.c_type == "" && size != widths[i] {
				c.ok = false
				return 0
			}
			v := number_back(c, s, cf.c_type, room, at, size, what, check)
			if !check do lab_mem_op(&c.b, .Write, .Void, made, v, i64(offsets[i]), widths[i])
		}
		if !c.ok do return 0
	}
	// And with `..`, all of C's struct as it came back, which is where what the declaration doesn't name is kept.
	if !check && in_c.rest do for k in 0 ..< words {
		width := min(8, use.facts.size - 8*k)
		if width <= 0 do break
		lab_mem_op(&c.b, .Write, .Void, made, read_bytes(c, room, base + 8*k, width), i64(offsets[whole + k]), 8)
	}
	return made
}

// Part of a word into C's struct, or out of it, a whole word where there's room for one and the bytes that are left at the end.
@(private = "file")
copy_bytes :: proc(c: ^Lab_Con, room, at, value, width: int) {
	if width == 8 {
		lab_mem_op(&c.b, .Write, .Void, room, value, i64(at), 8)
		return
	}
	for k := 0; k < width; k += 1 {
		byte := k == 0 ? value : lab_mem_op(&c.b, .Shr, .I64, value, lab_mem_const(&c.b, i64(8*k)))
		lab_mem_op(&c.b, .Write, .Void, room, byte, i64(at + k), 1)
	}
}

@(private = "file")
read_bytes :: proc(c: ^Lab_Con, room, at, width: int) -> int {
	if width == 8 do return lab_mem_op(&c.b, .Read, .I64, room, value = i64(at), width = 8)
	r := lab_mem_const(&c.b, 0)
	for k := 0; k < width; k += 1 {
		byte := lab_mem_op(&c.b, .Read, .I64, room, value = i64(at + k), width = 1)
		r = lab_mem_op(&c.b, .Or, .I64, r, k == 0 ? byte : lab_mem_op(&c.b, .Shl, .I64, byte, lab_mem_const(&c.b, i64(8*k))))
	}
	return r
}

// A parameter that lends a buffer for the call: `pointer Bytes` or `pointer MutBytes`.
lab_ir_lent_bytes :: proc(x: Extern_Param) -> bool {
	t := prune(x.resolved)
	return x.pointer && c_struct_of(t) == nil && t != nil && t.kind == .Named && (t.info == bytes_info || lab_mut_bytes(t))
}

// Whether a C struct lends a buffer in a field, or in a struct in one.
@(private = "file")
lends :: proc(t: ^Type, depth := 0) -> bool {
	in_c := c_struct_of(t)
	if in_c == nil || depth > 16 do return false
	for cf, i in in_c.fields do if cf.pointer || i < len(canon(t).info.fields) && lends(canon(t).info.fields[i].type, depth + 1) do return true
	return false
}

// The record an `inout` struct was passed as, which what's lent in it comes back from. None for an `out`, which can't lend.
@(private = "file")
lent_of :: proc(c: ^Lab_Con, x: Extern_Param) -> int {
	if !lends(x.resolved) || x.kind != .Inout || x.arg < 0 || x.arg >= len(c.fn.params) || c.fn.params[x.arg] != .Obj do return -1
	return x.arg
}

// Whether C is called with just what the caller passed, and gives back just what it returns.
@(private = "file")
plain :: proc(g: ^Gen, f: ^Fn_Info) -> bool {
	d := f.decl
	sig := d.c_sig
	if sig == nil do return true
	// A constant is read through its entry in a strict build. See lab_ir_check_prepared.
	// A blocking one's string that `frees` frees is copied on the task's thread, and only there. See lab_con_extern.
	freed_beside := sig.frees.text != "" && g.ir_only != nil && sig.ret_c_type == ""
	if sig.is_const && g.ir_only == nil || sig.frees.text != "" && !freed_beside && f.decl.is_blocking && g.tasks do return false
	if _, known := c_number(sig.ret_c_type, lab_ir_facts_of(g)); sig.ret_c_type != "" && !known && !c_float(sig.ret_c_type) do return false
	if sig.frees.text != "" && sig.frees_fn == nil do return false
	passed := 0
	for x, i in sig.params {
		strict_struct := g.ir_only != nil && c_struct_of(x.resolved) != nil
		out_text := x.kind == .Out && lab_ir_slot_text(x.resolved) && x.length_of.text == "" && (x.frees.text == "" || x.frees_fn != nil)
		// A C number is checked, and a slot's converted, on the task's thread, so it can be a blocking one's too: the pool passes the word on.
		// A buffer lent in a strict build, as its bytes' address, and how long it is. See lab_ir_check_prepared.
		lent := g.ir_only != nil && lab_ir_lent_bytes(x)
		of_lent := x.source >= 0 && (types_equal(prune(sig.params[x.source].resolved), t_string) || g.ir_only != nil && lab_ir_lent_bytes(sig.params[x.source]))
		if x.c_type != "" && c_number(x.c_type, lab_ir_facts_of(g)).wide == 0 && !c_float(x.c_type) || x.pointer && !strict_struct && !lent || x.frees.text != "" && !out_text do return false
		if x.arg >= 0 do passed += 1
		if x.kind == .Plain && x.arg >= 0 && x.length_of.text == "" && (x.arg == i || g.ir_only != nil) do continue
		// A strict import's `out` and `inout` numbers and strings, and the length of a string. See slot_of. A `blocking` one's slots are on its task's stack.
		slot := (x.kind == .Out || x.kind == .Inout) && (x.length_of.text == "" || x.arg < 0 && of_lent)
		// On the pool, how long a string or a lent buffer is goes in a word of its own. See blocking_words.
		pool_length := x.kind == .Length && x.arg < 0 && of_lent
		slot_word := lab_ir_slot_number(x.resolved) || g.ir_only != nil && x.c_type == "" && lab_ir_slot_float(x.resolved)
		out_handle := x.kind == .Out && lab_ir_slot_handle(x.resolved)
		if g.ir_only == nil || f.decl.is_blocking && !(slot && (slot_word || out_text || strict_struct || out_handle)) && !pool_length do return false
		if slot && (slot_word || strict_struct || out_text || out_handle) do continue
		if x.kind == .Length && x.arg < 0 && of_lent do continue
		return false
	}
	return passed == len(f.params)
}

// C's `float` or `double` where an unchecked block declares the other, which the call converts: see lab_ir_agrees.
@(private = "file")
c_float :: proc(c_type: string) -> bool {return c_type == "float" || c_type == "double"}

// An `out` string, which C leaves a pointer to: written as `string` or `string?`.
lab_ir_slot_text :: proc(t: ^Type) -> bool {
	if t == nil do return false
	t := prune(t)
	if t.kind == .Named && t.info == option_info && len(t.args) == 1 && t.args[0] != nil do t = prune(t.args[0])
	return types_equal(t, t_string)
}

// An `out` handle, which C leaves its pointer to, and which comes back as a `T?`.
lab_ir_slot_handle :: proc(t: ^Type) -> bool {
	if t == nil do return false
	t := canon(t)
	if t.kind == .Named && t.info == option_info && len(t.args) == 1 && t.args[0] != nil do t = canon(t.args[0])
	return is_handle(t)
}

@(private = "file")
lab_slot_handle_type :: proc(t: ^Type) -> ^Type {
	t := canon(t)
	if t.kind == .Named && t.info == option_info && len(t.args) == 1 && t.args[0] != nil do return canon(t.args[0])
	return t
}

// The declaration's parameter that the caller's `i`th argument is, or none.
@(private = "file")
blocking_param :: proc(f: ^Fn_Info, i: int) -> Extern_Param {
	if sig := f.decl.c_sig; sig != nil do for x in sig.params do if x.arg == i do return x
	return {}
}

// How many `out` and `inout` slots a `blocking` one has, each the address of room on the task's stack, which the pool writes while the task is parked.
@(private = "file")
blocking_slots :: proc(f: ^Fn_Info) -> int {
	n := 0
	if sig := f.decl.c_sig; sig != nil do for x in sig.params do if x.kind == .Out || x.kind == .Inout do n += 1
	return n
}

// The words a `blocking` one's room has past what the caller passes: one for each slot, and in a strict build, how long each string or
// buffer that's lent is, which the caller doesn't pass either. Each is a word of C's arguments in order, as blocking_place has them.
@(private = "file")
blocking_words :: proc(f: ^Fn_Info) -> int {
	n := 0
	if sig := f.decl.c_sig; sig != nil do for x in sig.params do if blocking_word(sig, x) do n += 1
	return n
}

@(private = "file")
blocking_word :: proc(sig: ^Extern_Sig, x: Extern_Param) -> bool {
	return x.kind == .Out || x.kind == .Inout || x.kind == .Length && x.arg < 0 && x.source >= 0
}

// What C itself gives back: with slots, `f.ret` is a tuple of that and what they hold.
@(private = "file")
blocking_ret :: proc(f: ^Fn_Info) -> ^Type {
	if blocking_slots(f) == 0 do return canon(f.ret)
	sig := f.decl.c_sig
	return sig.ret != nil ? canon(sig.ret_resolved) : t_void
}

// For each of C's arguments in order, which field of the room it's in: the caller's own come first, as they're declared, then a word for each slot.
@(private = "file")
blocking_place :: proc(f: ^Fn_Info, count: int) -> []int {
	place := make([]int, count, context.temp_allocator)
	sig := f.decl.c_sig
	if blocking_words(f) == 0 || sig == nil || len(sig.params) != count {
		for i in 0 ..< count do place[i] = i
		return place
	}
	k := 0
	for x, i in sig.params {
		if blocking_word(sig, x) {
			place[i] = len(f.params) + k
			k += 1
		} else do place[i] = x.arg
	}
	return place
}

// Where a `blocking` one's arguments go in what it's handed on its task's stack, and then what it gives back, which is the last. See blocking_extern_call.
@(private = "file")
blocking_fields :: proc(f: ^Fn_Info) -> (at, width: []int, size: int) {
	slots := blocking_words(f)
	n := len(f.params) + slots
	at, width = make([]int, n+1, context.temp_allocator), make([]int, n+1, context.temp_allocator)
	for i in 0 ..= n {
		if i >= len(f.params) && i < n {
			// A slot's address, or how long what's lent is.
			width[i] = 8
			at[i] = lab_mem_round(size, 8)
			size = at[i] + 8
			continue
		}
		t := i < n ? canon(f.params[i].type) : blocking_ret(f)
		if i == n && t.kind == .Void do break
		width[i] = 8
		if c_struct_of(t) != nil || i < n && lab_ir_lent_bytes(blocking_param(f, i)) {
			at[i] = lab_mem_round(size, 8)
			size = at[i] + 8
			continue
		}
		// `Bytes` C made is C's `SlBytes`, its bytes and how many.
		if i == n && is_c_bytes(t) do width[i] = 16
		switch width[i] == 16 ? 0 : how_of(t) {
		case 'b': width[i] = 1
		case 's': width[i] = 4
		case 'i':
			gives := gives_of(t)
			if gives == "" do return nil, nil, 0
			width[i] = int(gives[1] - '0')
		}
		at[i] = lab_mem_round(size, width[i])
		size = at[i] + width[i]
	}
	return at, width, max(lab_mem_round(size, 8), 8)
}

// The call itself, from what it's handed, on whichever thread that is. Only for what's passed on as it is.
lab_con_blocking :: proc(g: ^Gen, name: string, f: ^Fn_Info, calls: string, copied, runtime: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) || !plain(g, f) do return nil
	ret := blocking_ret(f)
	inner := ret.kind == .Named && ret.info == option_info ? canon(ret.args[0]) : nil
	outside := ret.kind == .Named && ret.info.kind == .Foreign || inner != nil && inner.kind == .Named && inner.info.kind == .Foreign
	made_bytes := !runtime && is_c_bytes(ret)
	// A C struct, in a strict build, is room on the task's stack the pool is handed the address of. See lab_con_extern.
	facts := lab_ir_facts_of(g)
	ret_struct := g.ir_only != nil && c_struct_of(ret) != nil
	// A `string?` that `frees` names what frees comes back as C gave it, and is copied and freed on the task's thread.
	freed := g.ir_only != nil && f.decl.c_sig != nil && f.decl.c_sig.frees_fn != nil && inner != nil && inner.kind == .Prim && inner.prim == .String
	if !ret_struct && (c_struct_of(ret) != nil || inner != nil && c_struct_of(inner) != nil || ret.kind != .Void && ret.kind != .Prim && !copied && !outside && !made_bytes && !freed) do return nil
	for p, i in f.params {
		if g.ir_only != nil && (c_struct_of(p.type) != nil || lab_ir_lent_bytes(blocking_param(f, i))) do continue
		// `Bytes` or `Bytes?` given to the program's own C is handed over as itself, and read as C's `SlBytes` on the pool: they stay
		// where they are until it's back, as sloppy.h promises.
		if g.ir_only != nil && !runtime && is_c_bytes(p.type) do continue
		t := canon(p.type)
		// An optional text or handle is a pointer or NULL by the time it's handed over.
		if t.kind == .Named && t.info == option_info && len(t.args) == 1 {
			inner := canon(t.args[0])
			if inner.kind == .Prim && inner.prim == .String || is_handle(inner) do continue
		}
		if t.kind != .Prim && !is_handle(t) && !runtime || c_struct_of(t) != nil do return nil
	}
	at, width, size := blocking_fields(f)
	c: Lab_Con
	if size == 0 || !lab_con_begin(&c, g, name, {&lab_con_pointer}, nil) do return nil
	c.fn.params[0], c.fn.code[0].kind = .Obj, .Obj
	slots := blocking_words(f)
	// One for each of C's arguments: an `inout` one's value is in its slot, not where the caller's own are.
	place := blocking_place(f, slots > 0 && f.decl.c_sig != nil ? len(f.decl.c_sig.params) : len(f.params) + slots)
	args := make([dynamic]Passed, context.temp_allocator)
	last := len(at) - 1
	ret_use: Lab_IR_Struct_Use
	gives_struct: u8
	ret_room := -1
	if ret_struct {
		known, passable: bool
		ret_use, known = lab_ir_struct_use(facts, ret)
		if !known do return nil
		gives_struct, passable = lab_ir_struct_result(ret_use)
		by_address := structs_by_address(g, f)
		if by_address do gives_struct = 'm'
		else if !passable do return nil
		ret_room = lab_mem_op(&c.b, .Read, .Obj, 0, value = i64(at[last]), width = 8)
		if gives_struct == 'm' do append(&args, Passed{ret_room, lab_arm() && !by_address ? 'r' : 'p'})
	}
	for i, k in place {
		if i >= len(f.params) {
			// A slot's address, or how long a lent buffer is.
			sig := f.decl.c_sig
			length := sig != nil && k < len(sig.params) && sig.params[k].kind == .Length
			append(&args, Passed{lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at[i]), width = 8), length ? 'i' : 'p'})
			continue
		}
		p := f.params[i]
		if c_struct_of(p.type) != nil {
			room := lab_mem_op(&c.b, .Read, .Obj, 0, value = i64(at[i]), width = 8)
			sig := f.decl.c_sig
			if sig == nil || k >= len(sig.params) do return nil
			if sig.params[k].pointer || structs_by_address(g, f) {
				append(&args, Passed{room, 'p'})
				continue
			}
			// By value: in registers as lab_con_extern has them, counted from what's before.
			use, known := lab_ir_struct_use(facts, p.type)
			if !known do return nil
			ints, floats := lab_c_registers()
			for a in args {
				switch a.how {
				case 'd', 's', 'f': floats -= 1
				case 'k', 'r': // on the stack, or in x8
				case: ints -= 1
				}
			}
			ints, floats = max(ints, 0), max(floats, 0)
			kinds, passable := lab_ir_struct_words(use, &ints, &floats)
			if !passable do return nil
			// The record's own memory, which C mustn't change.
			struct_args(&c, room, use, kinds, &args, true)
			continue
		}
		if g.ir_only != nil && !runtime && is_c_bytes(p.type) {
			bytes := lab_mem_op(&c.b, .Read, .Obj, 0, value = i64(at[i]), width = 8)
			if canon(p.type).info != option_info {
				append(&args, Passed{bytes_of(&c, bytes), 'p'}, Passed{lab_mem_op(&c.b, .Read, .I64, bytes, value = 16, width = 8), 'i'})
				continue
			}
			// `None` has no bytes: NULL and 0.
			data := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			length := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			none := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, bytes, lab_mem_op(&c.b, .Const, .Obj)))
			lab_mem_op(&c.b, .Store, .Void, data, bytes_of(&c, bytes))
			lab_mem_op(&c.b, .Store, .Void, length, lab_mem_op(&c.b, .Read, .I64, bytes, value = 16, width = 8))
			lab_mem_land(&c.b, none)
			append(&args, Passed{lab_mem_op(&c.b, .Load, .I64, data), 'p'}, Passed{lab_mem_op(&c.b, .Load, .I64, length), 'i'})
			continue
		}
		how := how_of(canon(p.type))
		word := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at[i]), width = width[i])
		if how == 'i' && width[i] < 8 && gives_of(canon(p.type))[0] == 'i' do word = lab_mem_op(&c.b, .Extend, .I64, word, value = 1, width = width[i])
		append(&args, Passed{word, how})
	}
	if ret_struct {
		// Left in its room, which the task reads once it's back.
		switch gives_struct {
		case 'm': enter(&c, calls, args[:], "p")
		case 'i', 'f':
			r := enter(&c, calls, args[:], gives_struct == 'i' ? "p" : "d")
			lab_mem_op(&c.b, .Write, .Void, ret_room, r, 0, 8)
		case 'o', 'q', 'e', 'g':
			r := enter(&c, calls, args[:], struct_gives(gives_struct))
			second := lab_mem_op(&c.b, .Payload, .I64, r)
			lab_mem_op(&c.b, .Write, .Void, ret_room, r, 0, 8)
			lab_mem_op(&c.b, .Write, .Void, ret_room, second, 8, 8)
		case 'h': floats_back(&c, calls, args[:], ret_room, ret_use)
		case: return nil
		}
		lab_mem_op(&c.b, .Return)
		return c.ok ? lab_con_end(&c) : nil
	}
	gives := "v"
	if made_bytes do gives = "o"
	else if ret.kind != .Void do switch how_of(ret) {
	case 'p': gives = "p"
	case 'd': gives = "d"
	case 's': gives = "s"
	case 'b': gives = "b"
	case: gives = gives_of(ret)
	}
	// A C number is read as wide as C gives it, and kept in a whole word for the task. See lab_con_extern.
	if sig := f.decl.c_sig; sig != nil && sig.ret_c_type != "" && ret.kind != .Void {
		n, known := c_number(sig.ret_c_type, lab_ir_facts_of(g))
		if !known do return nil
		gives = aprintf("%s%d", n.signed ? "i" : "u", n.wide)
	}
	r := enter(&c, calls, args[:], gives)
	if made_bytes {
		// Both words, as they're adopted on the task's own thread. See lab_con_extern.
		second := lab_mem_op(&c.b, .Payload, .I64, r)
		lab_mem_op(&c.b, .Write, .Void, 0, r, i64(at[last]), 8)
		lab_mem_op(&c.b, .Write, .Void, 0, second, i64(at[last] + 8), 8)
		lab_mem_op(&c.b, .Return)
		return c.ok ? lab_con_end(&c) : nil
	}
	if copied {
		// C can change its own once this is back, so what's kept is a copy.
		at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
		none := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, r, 0))
		kept := lab_con_words(&c, "strdup", {r}, .I64)
		lab_mem_op(&c.b, .Store, .Void, at, kept)
		fine := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, kept, 0))
		lab_con_words(&c, "abort", {})
		lab_mem_land(&c.b, fine)
		lab_mem_land(&c.b, none)
		r = lab_mem_op(&c.b, .Load, .I64, at)
	}
	if gives != "v" do lab_mem_op(&c.b, .Write, .Void, 0, r, i64(at[last]), width[last])
	lab_mem_op(&c.b, .Return)
	return c.ok ? lab_con_end(&c) : nil
}

// Hands it over, and waits for it.
@(private = "file")
hand_over :: proc(c: ^Lab_Con, thunk: string, f: ^Fn_Info, args: []Passed, gives: string, ret_room := -1) -> (r: int, second: int) {
	at, width, size := blocking_fields(f)
	room := lab_mem_op(&c.b, .Room, .Obj, value = i64(size))
	place := blocking_place(f, len(args))
	// With slots, one for each of C's arguments, as blocking_place has them: an `inout` one's own value is in its slot.
	sig := f.decl.c_sig
	if blocking_words(f) > 0 ? sig == nil || len(args) != len(sig.params) : len(args) != len(at) - 1 {
		c.ok = false
		return 0, 0
	}
	for a, k in args do lab_mem_op(&c.b, .Write, .Void, room, a.word, i64(at[place[k]]), width[place[k]])
	last := len(at) - 1
	if ret_room >= 0 do lab_mem_op(&c.b, .Write, .Void, room, ret_room, i64(at[last]), 8)
	lab_con_words(c, "sl_blocking_extern", {lab_entry_symbol(&c.b, thunk), room})
	if gives == "v" do return 0, 0
	if gives == "o" {
		r = lab_mem_op(&c.b, .Read, .I64, room, value = i64(at[last]), width = 8)
		return r, lab_mem_op(&c.b, .Read, .I64, room, value = i64(at[last] + 8), width = 8)
	}
	r = lab_mem_op(&c.b, .Read, .I64, room, value = i64(at[last]), width = width[last])
	if gives[0] == 'i' && width[last] < 8 do r = lab_mem_op(&c.b, .Extend, .I64, r, value = 1, width = width[last])
	return r, 0
}

lab_con_extern :: proc(g: ^Gen, call: ^Lab_Call, site: Lab_Extern) -> ^Lab_Function {
	f := site.f
	if f == nil || !plain(g, f) || !lab_con_wanted(g) || g.lab_ref_runtime != .Shared do return nil
	c: Lab_Con
	adapted := site.abi != "" || g.ir_only != nil && (lab_ir_bundled(f) || lab_ir_own_import(g, f))
	s := Site{site.location, adapted}
	if call.deferred {
		rows := site.sql == .RowsDone && len(f.params) == 1 && is_handle(canon(f.params[0].type))
		if len(call.params) != 1 || call.params[0] != .Obj || call.result != .Void || !rows && !closes_handle(f) || canon(f.ret).kind != .Void do return nil
		c.g, c.ok, c.into = g, true, -1
		c.fn.name = call.symbol
		append(&c.fn.params, .Obj)
		lab_mem_op(&c.b, .Arg, .Obj, 0)
		was, message: int
		if g.tasks {
			append(&c.fn.calls, Lab_Call{symbol = "sl_defer_begin", result = .Optional})
			was = lab_mem_op(&c.b, .Call, .I64, len(c.fn.calls) - 1)
			message = lab_mem_op(&c.b, .Payload, .I64, was)
		}
		if rows {
			h := lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)
			passed := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			open := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, h, 0))
			fail(&c, s, "this `Db` was used after `close` closed it")
			lab_mem_op(&c.b, .Store, .Void, passed, lab_mem_const(&c.b, 1))
			lab_mem_land(&c.b, open)
			closed := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, lab_mem_op(&c.b, .Load, .I64, passed), 0))
			enter(&c, site.name, {{h, 'p'}}, "v")
			lab_mem_land(&c.b, closed)
		} else do close(&c, site.name)
		if g.tasks do lab_con_words(&c, "sl_defer_end", {was, message})
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
		return lab_con_end(&c)
	}
	thunk := ""
	if f.decl.is_blocking && g.tasks {
		thunk = g.lab_blocking[f]
		if thunk == "" || site.sql != .None do return nil
	}
	// The place in the table, if there is one, comes after what's passed.
	if len(call.params) < len(f.params) || !lab_con_adapter(&c, g, call) do return nil
	ret := canon(f.ret)
	if site.sql == .Close || adapted && closes_handle(f) {
		if len(f.params) != 1 || c.fn.params[0] != .Obj do return nil
		if ret.kind != .Void {
			// A numeric close, called by hand, gives back what C does, and zero if the handle was already closed, as stock's extern_close.
			sig := f.decl.c_sig
			c_type := sig != nil ? sig.ret_c_type : ""
			n, known := c_number(c_type, lab_ir_facts_of(g))
			if site.sql != .None || thunk != "" || c_type != "" && !known || c_type == "" && gives_of(ret) == "" || how_of(ret) != 'i' do return nil
			gives := c_type != "" ? aprintf("%s%d", n.signed ? "i" : "u", n.wide) : gives_of(ret)
			r := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			h := lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)
			closed := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, h, 0))
			lab_mem_op(&c.b, .Store, .Void, r, enter(&c, site.name, {{h, 'p'}}, gives))
			lab_mem_op(&c.b, .Write, .Void, 0, lab_mem_const(&c.b, 0), 16, 8)
			lab_mem_land(&c.b, closed)
			got := lab_mem_op(&c.b, .Load, .I64, r)
			if known && n.wide == 8 && !n.signed {
				fits := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, got, lab_mem_const(&c.b, 0)))
				unfit(&c, s, "sl_c_unfit_back", got, aprintf("`%s` returned it as a C `%s`", f.name, c_type))
				lab_mem_land(&c.b, fits)
			}
			lab_mem_op(&c.b, .Return, a = got)
			return lab_con_end(&c)
		}
		close(&c, site.name)
		lab_con_zero(&c)
		return lab_con_end(&c)
	}
	runtime := f.decl.c_sig != nil && f.decl.c_sig.runtime
	if adapted {
		lib := find_library(f.library)
		runtime = lib != nil && (lib.on_tasks || lib.lends_strings) || f.library == "prelude"
	} else if f.decl.c_sig == nil do return nil
	args := make([dynamic]Passed, context.temp_allocator)
	sig := f.decl.c_sig
	slots := make([dynamic]Slot, context.temp_allocator)
	// A struct C returns in memory is written where it's handed first.
	returned: Lab_IR_Struct_Use
	returns_struct := false
	gives_struct: u8
	ret_room := -1
	if sig != nil && sig.ret != nil && c_struct_of(sig.ret_resolved) != nil {
		known: bool
		returned, known = lab_ir_struct_use(lab_ir_facts_of(g), sig.ret_resolved)
		if !known || site.sql != .None do return nil
		passable: bool
		gives_struct, passable = lab_ir_struct_result(returned)
		by_address := structs_by_address(g, f)
		if by_address do gives_struct = 'm'
		else if !passable do return nil
		returns_struct = true
		ret_room = struct_room(&c, returned)
		if gives_struct == 'm' && thunk == "" do append(&args, Passed{ret_room, lab_arm() && !by_address ? 'r' : 'p'})
	}
	// One that takes `...`: what's passed there is promoted as C promotes it, and the call says where it starts. See lab_ir_check_prepared.
	named := -1
	if facts := lab_ir_facts_of(g); facts != nil && sig != nil do if n, variadic := facts.variadic[f.decl]; variadic {
		if thunk != "" || site.sql != .None do return nil
		named = n
		c.variadic = site.name
	}
	for ci in 0 ..< (sig != nil ? len(sig.params) : len(f.params)) {
		if named >= 0 && ci > named do promoted(&c, &args)
		if ci == named do c.named = len(args)
		i := ci
		x: Extern_Param
		if sig != nil {
			x = sig.params[ci]
			i = x.arg
		}
		if sig != nil && c_struct_of(x.resolved) != nil {
			// A record that's a C struct here: copied into room of C's layout, which C is lent the address of, or which is passed by value.
			use, known := lab_ir_struct_use(lab_ir_facts_of(g), x.resolved)
			if !known || site.sql != .None do return nil
			room := struct_room(&c, use)
			if x.kind != .Out {
				if i < 0 || i >= len(c.fn.params) || c.fn.params[i] != .Obj do return nil
				struct_into(&c, s, f, x.resolved, i, room, 0)
			}
			if !c.ok do return nil
			switch {
			case x.kind == .Out || x.kind == .Inout:
				append(&slots, Slot{room, ci})
				append(&args, Passed{room, 'p'})
			case x.pointer, thunk != "", structs_by_address(g, f):
				// A blocking one's is unpacked on the pool's thread. See lab_con_blocking.
				append(&args, Passed{room, 'p'})
			case:
				ints, floats := lab_c_registers()
				for a in args {
					switch a.how {
					case 'd', 's', 'f': floats -= 1
					case 'k', 'r': // on the stack, or in x8
					case: ints -= 1
					}
				}
				ints, floats = max(ints, 0), max(floats, 0)
				kinds, passable := lab_ir_struct_words(use, &ints, &floats)
				if !passable do return nil
				struct_args(&c, room, use, kinds, &args, false)
			}
			continue
		}
		if sig != nil && (x.kind == .Out || x.kind == .Inout) && x.length_of.text != "" {
			// How long a lent buffer is, in a slot C can change, which is what comes back.
			if x.arg >= 0 || x.source < 0 || sig.params[x.source].arg < 0 || c.fn.params[sig.params[x.source].arg] != .Obj do return nil
			length := lab_mem_op(&c.b, .Read, .I64, sig.params[x.source].arg, value = 16, width = 8)
			if x.c_type != "" && x.kind == .Inout do into_c(&c, s, f, x, length)
			room := lab_mem_op(&c.b, .Room, .Obj, value = 8)
			lab_mem_op(&c.b, .Write, .Void, room, x.kind == .Inout ? length : lab_mem_const(&c.b, 0), 0, 8)
			if !c.ok do return nil
			append(&slots, Slot{room, ci})
			append(&args, Passed{room, 'p'})
			continue
		}
		if sig != nil && (x.kind == .Out || x.kind == .Inout) {
			room := slot_of(&c, s, f, x, i)
			if !c.ok do return nil
			append(&slots, Slot{room, ci})
			append(&args, Passed{room, 'p'})
			continue
		}
		if i < 0 {
			// The length of a string that's passed, as C's number.
			if sig == nil || x.source < 0 || sig.params[x.source].arg < 0 || c.fn.params[sig.params[x.source].arg] != .Obj do return nil
			length := lab_mem_op(&c.b, .Read, .I64, sig.params[x.source].arg, value = 16, width = 8)
			if x.c_type != "" do into_c(&c, s, f, x, length)
			append(&args, Passed{length, 'i'})
			continue
		}
		p := f.params[i]
		t := canon(p.type)
		object := c.fn.params[i] == .Obj
		inner := t.kind == .Named && t.info == option_info ? canon(t.args[0]) : nil
		how := how_of(t)
		switch {
		case i == 0 && (site.sql == .Length || site.sql == .Cell):
			// A query's rows, which a body holds in a handle whatever they're declared as.
			if !object do return nil
			append(&args, Passed{lab_mem_op(&c.b, .Read, .I64, i, value = 16, width = 8), 'p'})
		case sig != nil && x.pointer && lab_ir_lent_bytes(x):
			// The bytes alone, as C's own functions take them. A `MutBytes` has room for as many as it holds, and C is trusted to write no more.
			if !object do return nil
			append(&args, Passed{bytes_of(&c, i), 'p'})
		case !runtime && t.kind == .Named && t.info == bytes_info && sig != nil:
			// The bytes and how many, lent for the call as C's `SlBytes`, a struct of two words: in two registers, or all of it on the stack when
			// there aren't two left, which isn't done here. A blocking call's room has a word for each parameter, so it isn't done there either.
			if !object do return nil
			if thunk != "" {
				// The `Bytes` itself, which the pool reads: see lab_con_blocking.
				append(&args, Passed{i, 'p'})
				continue
			}
			ints := 6
			for a in args do if a.how != 'd' && a.how != 's' && a.how != 'f' && a.how != 'k' do ints -= 1
			if ints < 2 do return nil
			append(&args, Passed{bytes_of(&c, i), 'p'}, Passed{lab_mem_op(&c.b, .Read, .I64, i, value = 16, width = 8), 'i'})
		case !runtime && inner != nil && inner.kind == .Named && inner.info == bytes_info && sig != nil:
			// A `Bytes?` the same way, as stock's: `None` has no bytes, NULL and 0.
			if !object || !lab_ref_option(t) do return nil
			if thunk != "" {
				append(&args, Passed{i, 'p'})
				continue
			}
			ints := 6
			for a in args do if a.how != 'd' && a.how != 's' && a.how != 'f' && a.how != 'k' do ints -= 1
			if ints < 2 do return nil
			data := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			length := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			none := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, i, lab_mem_op(&c.b, .Const, .Obj)))
			lab_mem_op(&c.b, .Store, .Void, data, bytes_of(&c, i))
			lab_mem_op(&c.b, .Store, .Void, length, lab_mem_op(&c.b, .Read, .I64, i, value = 16, width = 8))
			lab_mem_land(&c.b, none)
			append(&args, Passed{lab_mem_op(&c.b, .Load, .I64, data), 'p'}, Passed{lab_mem_op(&c.b, .Load, .I64, length), 'i'})
		case c_struct_of(t) != nil, !runtime && is_c_bytes(t): return nil
		case inner != nil:
			if !object || !lab_ref_option(t) do return nil
			text := inner.kind == .Prim
			if text && inner.prim != .String || !text && !is_handle(inner) && !runtime do return nil
			at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			none := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, i, lab_mem_op(&c.b, .Const, .Obj)))
			if text && (f.library == "" || site.sql == .Param) do no_nul(&c, s, i, f.name)
			value: int
			switch {
			case text: value = bytes_of(&c, i)
			case is_handle(inner): value = lab_mem_op(&c.b, .Read, .I64, i, value = 16, width = 8)
			case: return nil
			}
			lab_mem_op(&c.b, .Store, .Void, at, value)
			lab_mem_land(&c.b, none)
			append(&args, Passed{lab_mem_op(&c.b, .Load, .I64, at), 'p'})
		case is_handle(t):
			if !object do return nil
			h := lab_mem_op(&c.b, .Read, .I64, i, value = 16, width = 8)
			// A library is trusted with its own.
			if f.library == "" {
				open := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, h, 0))
				sql := is_sql_pkg(t.info.pkg)
				fail(&c, s, aprintf("this `%s` was used after `%s` closed it", sql ? "Db" : type_name(t), sql ? "close" : t.info.drops.name))
				lab_con_zero(&c)
				lab_mem_land(&c.b, open)
			}
			append(&args, Passed{h, 'p'})
		case t.kind == .Prim && t.prim == .String && !runtime:
			if !object do return nil
			if f.library == "" do no_nul(&c, s, i, f.name)
			append(&args, Passed{bytes_of(&c, i), 'p'})
		case sig != nil && c_float(x.c_type):
			// Converted as C would, on the task's thread: a pool's thunk passes a word as the other.
			if object || how != 'd' && how != 's' || thunk != "" do return nil
			if (how == 'd') == (x.c_type == "float") {
				append(&args, Passed{lab_con_change(&c, i, 2, how == 'd' ? 8 : 4, how == 'd' ? 4 : 8), how == 'd' ? 's' : 'd'})
			} else do append(&args, Passed{i, how})
		case sig != nil && x.c_type != "":
			if object || how != 'i' do return nil
			into_c(&c, s, f, x, i)
			append(&args, Passed{i, how})
		case:
			append(&args, Passed{i, how})
		}
		if !c.ok do return nil
	}
	if named >= 0 && len(sig.params) > named do promoted(&c, &args)
	if named >= 0 && named == len(sig.params) do c.named = len(args)
	if named >= 0 && named > len(sig.params) do return nil

	name := site.name
	switch {
	case f.library == "fetch" && name == "sl_fetch_ws_text": name = "sl_fetch_ws_message" // its header says so with a macro
	case f.library == "http" && name == "sl_ws_text": name = "sl_ws_message"
	case f.library == "prelude" && name == "sl_string_quoted": name = "sl_out_quoted" // it's `static inline` in the runtime's
	}
	frees := f.decl.c_sig != nil && f.decl.c_sig.frees_fn != nil ? freeing(g, f.decl.c_sig.frees_fn) : thunk != "" ? "free" : "" // of a string
	ret_c, ret_is_c := c_number(f.decl.c_sig != nil ? f.decl.c_sig.ret_c_type : "", lab_ir_facts_of(g))
	go :: proc(c: ^Lab_Con, thunk: string, f: ^Fn_Info, name: string, args: []Passed, gives: string) -> int {
		if thunk == "" do return enter(c, name, args, gives)
		r, _ := hand_over(c, thunk, f, args, gives)
		return r
	}
	// Stops where C gave nothing and says it doesn't. One that was told its task is cancelled can.
	not_null :: proc(c: ^Lab_Con, s: Site, r: int, thunk, why: string) {
		some := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, r, 0))
		told := thunk == "" ? -1 : lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, lab_con_unwinding(c), 0))
		fail(c, s, why)
		if told >= 0 do lab_mem_land(&c.b, told)
		lab_con_zero(c)
		lab_mem_land(&c.b, some)
	}
	null := aprintf("%s returned NULL, but its `extern` declaration doesn't say it can be empty", f.name)
	prefix := f.pkg != nil && is_sql_pkg(f.pkg) ? engine_c_prefix(f.pkg.engine) : ""
	#partial switch site.sql {
	case .Run:
		if site.abi != "" || f.pkg == nil do return nil
		r := enter(&c, name, args[:], "p")
		none := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, r, 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, none)
		lab_mem_op(&c.b, .Return, a = handle_of(&c, r, aprintf("sl_out_%sdrop_rows", prefix)))
		return lab_con_end(&c)
	case .Count:
		if site.abi != "" || f.pkg == nil do return nil
		r := enter(&c, name, args[:], "p")
		some := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, r, 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, some)
		n := enter(&c, aprintf("%saffected", prefix), {{r, 'p'}}, "i8")
		enter(&c, aprintf("%sclear", prefix), {{r, 'p'}}, "v")
		lab_mem_op(&c.b, .Pair, .Void, lab_mem_const(&c.b, 0), n)
		return lab_con_end(&c)
	case .Cell:
		if site.abi != "" do return nil
		r := enter(&c, name, args[:], "p")
		some := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, r, 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, some)
		lab_mem_op(&c.b, .Return, a = copied(&c, r))
		return lab_con_end(&c)
	}

	if len(slots) > 0 || returns_struct {
		// What C returned, if anything, and then what it left in each slot, as one value or a tuple.
		if site.sql != .None || sig == nil do return nil
		parts := make([dynamic]int, context.temp_allocator)
		objects := make([dynamic]bool, context.temp_allocator)
		inline_text := make([dynamic]bool, context.temp_allocator) // a `string?`, which a tuple holds whole: see the end
		ret_text := -1 // a string C returned, copied once every number's been checked
		if returns_struct && thunk != "" {
			hand_over(&c, thunk, f, args[:], "v", ret_room)
			append(&parts, -1)
			append(&objects, true)
			append(&inline_text, false)
		} else if returns_struct {
			switch gives_struct {
			case 'm': enter(&c, name, args[:], "p")
			case 'i', 'f':
				r := enter(&c, name, args[:], gives_struct == 'i' ? "p" : "d")
				lab_mem_op(&c.b, .Write, .Void, ret_room, r, 0, 8)
			case 'o', 'q', 'e', 'g':
				r := enter(&c, name, args[:], struct_gives(gives_struct))
				second := lab_mem_op(&c.b, .Payload, .I64, r)
				lab_mem_op(&c.b, .Write, .Void, ret_room, r, 0, 8)
				lab_mem_op(&c.b, .Write, .Void, ret_room, second, 8, 8)
			case 'h': floats_back(&c, name, args[:], ret_room, returned)
			case: return nil
			}
			append(&parts, -1)
			append(&objects, true)
			append(&inline_text, false)
		} else if sig.ret != nil && lab_ir_slot_text(sig.ret_resolved) {
			// A string beside the slots, C's own, or one it made that `frees` frees. Off the task's thread only the latter, as it's copied here.
			if thunk != "" && frees == "" do return nil
			ret_text = go(&c, thunk, f, name, args[:], "p")
			option := canon(sig.ret_resolved).kind == .Named
			if !option do not_null(&c, s, ret_text, thunk, null)
			append(&parts, -1)
			append(&objects, !option)
			append(&inline_text, option)
		} else if sig.ret != nil {
			rt := canon(sig.ret_resolved)
			// A `float` or an `f32` too, as frexp's is. See lab_ir_slot_float.
			float := lab_ir_slot_float(rt)
			if !lab_ir_slot_number(rt) && !float || float && c_float(sig.ret_c_type) do return nil
			gives := float ? lab_f32_prim(rt) ? "s" : "d" : how_of(rt) == 'b' ? "b" : gives_of(rt)
			if ret_is_c do gives = aprintf("%s%d", ret_c.signed ? "i" : "u", ret_c.wide)
			if gives == "" do return nil
			r := go(&c, thunk, f, name, args[:], gives)
			if ret_is_c && ret_c.wide == 8 && !ret_c.signed {
				fits := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, r, lab_mem_const(&c.b, 0)))
				unfit(&c, s, "sl_c_unfit_back", r, aprintf("`%s` returned it as a C `%s`", f.decl.shown_as != "" ? f.decl.shown_as : f.name, sig.ret_c_type))
				lab_mem_land(&c.b, fits)
			}
			append(&parts, r)
			append(&objects, false)
			append(&inline_text, false)
		} else do go(&c, thunk, f, name, args[:], "v")
		if ret_text >= 0 && thunk != "" && g.tasks {
			stopping := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_con_unwinding(&c), 0))
			given := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, ret_text, 0))
			enter(&c, frees, {{ret_text, 'p'}}, "v")
			lab_mem_land(&c.b, given)
			lab_mem_land(&c.b, stopping)
		}
		// What C made for the caller goes back if the task stops as soon as it's back, as extern_call does.
		if thunk != "" && g.tasks do for slot in slots {
			x := sig.params[slot.param]
			if x.frees_fn == nil || !lab_ir_slot_text(x.resolved) do continue
			left := lab_mem_op(&c.b, .Read, .I64, slot.room, width = 8)
			stopping := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_con_unwinding(&c), 0))
			given := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, left, 0))
			enter(&c, freeing(g, x.frees_fn), {{left, 'p'}}, "v")
			lab_mem_land(&c.b, given)
			lab_mem_land(&c.b, stopping)
		}
		// A handle C left is held at once, before anything can unwind the task, so what C made is dropped even then. NULL is None.
		handles := make(map[int]int, context.temp_allocator)
		for slot, k in slots {
			x := sig.params[slot.param]
			if x.kind != .Out || !lab_ir_slot_handle(x.resolved) do continue
			drop := lab_box_ctype(lab_slot_handle_type(x.resolved)).drop_fn
			if drop == "" do return nil
			left := lab_mem_op(&c.b, .Read, .I64, slot.room, width = 8)
			at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			none := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, left, 0))
			lab_mem_op(&c.b, .Store, .Void, at, lab_word(&c, handle_of(&c, left, drop)))
			lab_mem_land(&c.b, none)
			handles[k] = at
		}
		if len(handles) > 0 && g.tasks && s.checked {
			// As unwind does, letting go of each.
			told := lab_mem_op(&c.b, .And, .I64, lab_con_words(&c, "sl_unwound", {}, .I64), lab_mem_const(&c.b, 0xff))
			on := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, told, 0))
			for _, at in handles do lab_con_words(&c, "lab_release", {lab_mem_op(&c.b, .Load, .I64, at)})
			lab_con_zero(&c)
			lab_mem_land(&c.b, on)
		} else do unwind(&c, s)
		// Every number is checked before any record is made, so a panic leaves none behind.
		if returns_struct do struct_back(&c, s, f, sig.ret_resolved, ret_room, 0, true)
		for slot in slots {
			x := sig.params[slot.param]
			if c_struct_of(x.resolved) != nil {
				struct_back(&c, s, f, x.resolved, slot.room, 0, true, lent = lent_of(&c, x))
				append(&parts, -1)
				append(&objects, true)
				append(&inline_text, false)
			} else if at, held := handles[len(parts) - (sig.ret != nil || returns_struct ? 1 : 0)]; held {
				// A `T?`, which a tuple holds whole, as a `string?`.
				append(&parts, lab_mem_op(&c.b, .Load, .I64, at))
				append(&objects, false)
				append(&inline_text, true)
			} else if lab_ir_slot_text(x.resolved) {
				// Copied once every number's been checked, below.
				append(&parts, -1)
				append(&objects, false)
				append(&inline_text, true)
			} else {
				append(&parts, slot_back(&c, s, f, x, slot.room))
				append(&objects, false)
				append(&inline_text, false)
			}
		}
		if returns_struct do parts[0] = struct_back(&c, s, f, sig.ret_resolved, ret_room, 0, false)
		if ret_text >= 0 do parts[0] = text_back(&c, ret_text, frees)
		for slot, k in slots {
			x := sig.params[slot.param]
			at := k + (sig.ret != nil ? 1 : 0)
			if c_struct_of(x.resolved) != nil do parts[at] = struct_back(&c, s, f, x.resolved, slot.room, 0, false, lent = lent_of(&c, x))
			else if lab_ir_slot_text(x.resolved) do parts[at] = text_back(&c, lab_mem_op(&c.b, .Read, .I64, slot.room, width = 8), x.frees_fn != nil ? freeing(g, x.frees_fn) : "")
		}
		if !c.ok do return nil
		if len(parts) == 1 {
			lab_mem_op(&c.b, .Return, a = parts[0])
			return lab_con_end(&c)
		}
		whole := lab_box_ctype(ret)
		shape, known := lab_con_shape_of(g, whole)
		if !known || shape.kind != .Fields || len(shape.slots) != len(parts) || call.result != .Obj do return nil
		offsets := make([]int, len(shape.slots), context.temp_allocator)
		if _, _, fits := lab_mem_fields(g, shape.slots, shape.header, offsets); !fits do return nil
		made := lab_con_object(&c, whole, shape)
		for part, k in parts {
			layout, fits := lab_mem_layout(g, shape.slots[k].ct)
			if fits && inline_text[k] {
				// A `string?` in the tuple is its tag, which is 0 for Some, and then where the string is.
				u, union_known := g.lab_mem_unions[shape.slots[k].ct]
				if !union_known || shape.slots[k].ct.heap || layout.payload == 0 || layout.size != layout.payload + 8 do return nil
				lab_mem_op(&c.b, .Write, .Void, made, lab_con_is(&c, part, 0), i64(offsets[k]), u.tag)
				lab_mem_op(&c.b, .Write, .Void, made, part, i64(offsets[k] + layout.payload), 8)
				continue
			}
			if !fits || shape.slots[k].ct.heap != objects[k] || layout.size == 0 || layout.size > 8 do return nil
			lab_mem_op(&c.b, .Write, .Void, made, part, i64(offsets[k]), layout.size)
		}
		lab_mem_op(&c.b, .Return, a = made)
		return lab_con_end(&c)
	}
	// An object it made is held before the task can stop.
	switch {
	case !runtime && is_c_bytes(ret) && sig != nil && site.sql == .None && site.abi == "":
		// Room from `sl_bytes_alloc` that becomes the `Bytes` itself, C's `SlBytes` in two registers. It's adopted here, on the task's own thread,
		// even after a call on the pool, as extern_call does: what a task that stops as soon as C is back was given goes back first.
		data, length: int
		if thunk != "" {
			data, length = hand_over(&c, thunk, f, args[:], "o")
		} else {
			data = enter(&c, name, args[:], "o")
			length = lab_mem_op(&c.b, .Payload, .I64, data)
		}
		option := ret.info == option_info
		if !option do not_null(&c, s, data, thunk, null)
		if thunk != "" && g.tasks {
			stopping := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_con_unwinding(&c), 0))
			given := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, data, 0))
			lab_con_words(&c, "sl_bytes_free", {data})
			lab_mem_land(&c.b, given)
			lab_mem_land(&c.b, stopping)
		}
		unwind(&c, s)
		at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
		none := option ? lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, data, 0)) : -1
		append(&c.texts, strings.clone(f.name))
		named := lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)
		lab_mem_op(&c.b, .Store, .Void, at, lab_con_words(&c, "sl_bytes_adopt", {data, length, place_of(&c, s), named}, .I64))
		if option do lab_mem_land(&c.b, none)
		got := lab_mem_op(&c.b, .Load, .I64, at)
		unwind(&c, s, got)
		lab_mem_op(&c.b, .Return, a = got)
	case ret.kind == .Void:
		go(&c, thunk, f, name, args[:], "v")
		unwind(&c, s)
		lab_con_zero(&c)
	case ret.kind == .Prim && ret.prim == .String && !(runtime && site.sql != .ErrorText && site.sql != .Quote):
		r := go(&c, thunk, f, name, args[:], "p")
		not_null(&c, s, r, thunk, null)
		if frees != "" && g.tasks {
			calm := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_con_unwinding(&c), 0))
			enter(&c, frees, {{r, 'p'}}, "v")
			lab_con_zero(&c)
			lab_mem_land(&c.b, calm)
		} else do unwind(&c, s)
		made := copied(&c, r)
		if frees != "" do enter(&c, frees, {{r, 'p'}}, "v")
		lab_mem_op(&c.b, .Return, a = made)
	case ret.kind == .Named && ret.info == option_info:
		inner := canon(ret.args[0])
		if inner.kind == .Named && inner.info.kind == .Foreign && !is_handle(inner) && call.result == .Optional && site.sql == .None {
			// An address that only C knows what's at.
			r := go(&c, thunk, f, name, args[:], "p")
			unwind(&c, s)
			lab_mem_op(&c.b, .Pair, .Void, lab_con_pick(&c, lab_con_is(&c, r, 0), lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)), r)
			break
		}
		// `Db?` is only ever what a driver's open gives. A strict checked
		// import may also return a copied `const char *` as `string?`.
		strict_copy := g.ir_only != nil && site.abi == "" && (site.sql == .None || site.sql == .Stream && adapted) && !runtime &&
		               inner.kind == .Prim && inner.prim == .String
		// The checked drop was registered with this handle's layout. A
		// non-null result owns a fresh wrapper; NULL remains None.
		// So does a handle the program's own prepared C gives, which its own `drops` closes.
		strict_open := g.ir_only != nil && adapted && (site.sql == .Open && lab_db_handle(inner) ||
		               runtime && site.sql == .None && lab_extern_handle(inner) && lab_ir_bundled(inner.info.drops) ||
		               !runtime && site.sql == .None && lab_extern_handle(inner) && lab_ir_own_import(g, f) &&
		               inner.info.drops != nil && lab_ir_own_import(g, inner.info.drops))
		if !strict_copy &&
		   (site.abi == "" && !strict_open && site.sql != .MaybeText && (!runtime || is_handle(inner)) && !lab_pool_held(inner) ||
		    !lab_ref_option(ret) && site.sql != .Open || c_struct_of(inner) != nil || !runtime && is_c_bytes(ret)) {
			return nil
		}
		at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
		r := go(&c, thunk, f, name, args[:], "p")
		none := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, r, 0))
		value := r
		if inner.kind == .Prim && !runtime {
			value = copied(&c, r)
			if frees != "" do enter(&c, frees, {{r, 'p'}}, "v")
		}
		else if is_handle(inner) do value = lab_word(&c, handle_of(&c, r, lab_box_ctype(inner).drop_fn))
		lab_mem_op(&c.b, .Store, .Void, at, value)
		lab_mem_land(&c.b, none)
		got := lab_mem_op(&c.b, .Load, .I64, at)
		unwind(&c, s, got)
		lab_mem_op(&c.b, .Return, a = got)
	case c_struct_of(ret) != nil, !runtime && is_c_bytes(ret): return nil
	case ret.kind == .Named && ret.info.kind == .Foreign:
		if !adapted {
			// What a pool holds, which is an object of the program's own.
			if !lab_pool_held(ret) do return nil
			lab_mem_op(&c.b, .Return, a = go(&c, thunk, f, name, args[:], "p"))
			break
		}
		r := go(&c, thunk, f, name, args[:], "p")
		not_null(&c, s, r, thunk, null)
		if is_handle(ret) {
			made := handle_of(&c, r, lab_box_ctype(ret).drop_fn)
			unwind(&c, s, made)
			lab_mem_op(&c.b, .Return, a = made)
		} else {
			unwind(&c, s)
			lab_mem_op(&c.b, .Return, a = r)
		}
	case ret.kind == .Prim && ret.prim == .String, ret.kind == .Named && lab_box_ctype(ret).heap && runtime:
		// One of the runtime's own.
		r := go(&c, thunk, f, name, args[:], "p")
		unwind(&c, s, r)
		lab_mem_op(&c.b, .Return, a = r)
	case ret.kind == .Prim:
		gives: string
		switch how_of(ret) {
		case 'd': gives = "d"
		case 's': gives = "s"
		case 'b': gives = "b"
		case: gives = gives_of(ret)
		}
		if ret_is_c do gives = aprintf("%s%d", ret_c.signed ? "i" : "u", ret_c.wide)
		// A float or a double the header gives where the other is declared, converted as C would.
		ret_float := f.decl.c_sig != nil ? f.decl.c_sig.ret_c_type : ""
		swaps := c_float(ret_float) && (gives == "d") == (ret_float == "float") && (gives == "d" || gives == "s")
		if c_float(ret_float) && thunk != "" || c_float(ret_float) && gives != "d" && gives != "s" do return nil
		if swaps do gives = gives == "d" ? "s" : "d"
		if gives == "" do return nil
		r := go(&c, thunk, f, name, args[:], gives)
		if swaps do r = lab_con_change(&c, r, 2, gives == "s" ? 4 : 8, gives == "s" ? 8 : 4)
		unwind(&c, s)
		if ret_is_c && how_of(ret) == 'b' {
			// A C integer where the `extern` says `bool`: true for anything but 0, as C's conversion is.
			truth := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			zero := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, r, 0))
			lab_mem_op(&c.b, .Store, .Void, truth, lab_mem_const(&c.b, 1))
			lab_mem_land(&c.b, zero)
			lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Load, .I64, truth))
			break
		}
		if ret_is_c && ret_c.wide == 8 && !ret_c.signed {
			fits := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, r, lab_mem_const(&c.b, 0)))
			unfit(&c, s, "sl_c_unfit_back", r, aprintf("`%s` returned it as a C `%s`", f.decl.shown_as != "" ? f.decl.shown_as : f.name, f.decl.c_sig.ret_c_type))
			lab_mem_land(&c.b, fits)
		}
		lab_mem_op(&c.b, .Return, a = r)
	case: return nil
	}
	return lab_con_end(&c)
}

@(private = "file")
lab_word :: proc(c: ^Lab_Con, object: int) -> int {
	// Out of what it's an address in, as a slot only has words.
	room := lab_mem_op(&c.b, .Room, .Obj, value = 8)
	lab_mem_op(&c.b, .Write, .Void, room, object, 0, 8)
	return lab_mem_op(&c.b, .Read, .I64, room, width = 8)
}

// A handle's last release.
lab_con_close :: proc(g: ^Gen, name, closes: string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, strings.clone(name), {&lab_con_pointer}, nil) do return nil
	c.fn.params[0], c.fn.code[0].kind = .Obj, .Obj
	h := lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)
	closed := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, h, 0))
	enter(&c, closes, {{h, 'p'}}, "v")
	lab_mem_land(&c.b, closed)
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

@(private = "file")
close :: proc(c: ^Lab_Con, name: string) {
	h := lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)
	closed := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, h, 0))
	enter(c, name, {{h, 'p'}}, "v")
	lab_mem_op(&c.b, .Write, .Void, 0, lab_mem_const(&c.b, 0), 16, 8)
	lab_mem_land(&c.b, closed)
}

// --- what the headers say ---

when ODIN_OS == .Linux {

// Whether a call is to a function by this name, that takes and gives what's said. It isn't if it's a macro, or a function that's in the
// header itself, which has no name to call it by unless it's a driver's.
@(private = "file")
outside_plain :: proc(shared: ^CC_Shared, says: string) -> bool {
	parts := strings.split(says, " ", context.temp_allocator)
	if len(parts) != 3 do return false
	name, gives, takes := parts[0], parts[1], parts[2]
	if name in shared.macros do return false
	c := new(CC)
	source := CC_Source{find = proc(data: rawptr, name: string, nth: int) -> (text: string, decl: int, ok: bool) {return}}
	source.state = proc(data: rawptr, name: string) -> u64 {return 0}
	c.source = &source
	cc_start(c, shared)
	s := cc_find(c, name)
	if c.bad != "" || s == nil || s.kind != .Func || s.type.kind != .Func || s.body != nil && !lab_driver_has(name) || s.odd || s.weak || s.saves || s.static_data || s.link != name do return false
	f := s.type
	if f.variadic || f.unspecified || len(f.params) != len(takes) || f.atomic do return false
	for p, i in f.params {
		if p.atomic do return false
		ok: bool
		switch takes[i] {
		case 'd': ok = p.kind == .F64
		case 's': ok = p.kind == .F32
		case 'p': ok = p.kind == .Ptr
		case 'b': ok = cc_is_int(p)
		case 'i': ok = cc_is_int(p) && p.kind != .Bool
		}
		if !ok do return false
	}
	r := f.base
	if r == nil || r.atomic do return false
	switch gives {
	case "v": return r.kind == .Void || cc_is_int(r) || cc_is_float(r) || r.kind == .Ptr
	case "p": return r.kind == .Ptr
	case "d": return r.kind == .F64
	case "s": return r.kind == .F32
	case "b": return r.kind == .Bool
	}
	return cc_is_int(r) && r.kind != .Bool && r.size == int(gives[1]-'0') && cc_is_unsigned(r) == (gives[0] == 'u')
}

// What was read to ask, for the C that's compiled after.
cc_early: ^CC_Shared

// Asks the headers about each call into other C, and leaves those they say something else about to their C. The checks that aren't plainly right
// are given back. What the headers said is kept, as it's the same until one of them changes.
lab_outside_settle :: proc(cuts: []Cut, checks: []Outside_Check, includes, dir: string) -> []Outside_Check {
	cc_early = nil
	asked := len(checks) != 0
	for cut in cuts do asked ||= cut.memory != nil && len(cut.memory.outside) != 0
	if !asked do return nil
	Asker :: struct {
		includes: string,
		known: map[string]bool,
		seen:  map[string]bool, // asked in this build, when what was kept is checked
		c:     ^CC, // for the checks, which share what they've read
		again: bool,
		found: bool,
	}
	answer :: proc(a: ^Asker, says: string) -> bool {
		yes, before := a.known[says]
		if before && (!a.again || a.seen[says]) do return yes
		if cc_early == nil && a.includes != "" do cc_early = cc_prepare(a.includes, nil)
		now := cc_early != nil && (says[0] == '?' ? cc_outside_check(&a.c, cc_early, says[1:]) : outside_plain(cc_early, says))
		if before && now != yes do panic("what a header said about a call was kept, and isn't what it says now")
		a.known[says], a.seen[says] = now, true
		a.found ||= !before
		return now
	}
	a := Asker{includes = includes, again = os.get_env("SLOPPY_LAB_CC", context.temp_allocator) == "check"}
	path := aprintf("%s/lab-outside", dir)
	first := aprintf("%016x", xxhash.XXH3_64(transmute([]u8)strings.concatenate({compiler_identity(), includes})))
	if data, err := os.read_entire_file(path, context.allocator); err == nil {
		rest := string(data)
		if line, ok := strings.split_lines_iterator(&rest); ok && line == first {
			for line in strings.split_lines_iterator(&rest) do if len(line) > 2 do a.known[line[2:]] = line[0] == '+'
		}
	}
	for &cut in cuts {
		if cut.memory == nil do continue
		ok := true
		for says, i in cut.memory.outside {
			if answer(&a, says) do continue
			// C that gives less than the declaration says, which is only known here.
			widened := false
			for w in cut.memory.widens do if w.outside == i {
				parts := strings.split(says, " ", context.temp_allocator)
				for gives in ([]string{"i4", "u4", "i2", "u2", "i1", "u1"}) {
					if !answer(&a, aprintf("%s %s %s", parts[0], gives, parts[2])) do continue
					op := &cut.memory.code[w.op]
					op^ = {op = .Extend, kind = .I64, a = op.a, value = gives[0] == 'i' ? 1 : 0, line = int(gives[1] - '0')}
					widened = true
					break
				}
			}
			ok &&= widened
		}
		if !ok do cut.memory = nil
	}
	left := make([dynamic]Outside_Check)
	for it in checks do if it.ask == "" || !answer(&a, it.ask) do append(&left, it)
	if a.found && includes != "" {
		out := strings.builder_make()
		fmt.sbprintln(&out, first)
		for says, yes in a.known do fmt.sbprintfln(&out, "%s %s", yes ? "+" : "-", says)
		write_atomic(path, strings.to_string(out))
	}
	return left[:]
}

} // Linux: the C reader in backend_lab_cc.odin
