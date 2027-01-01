package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"

// A third writer, round 46's prototype: a verified module as LLVM IR in text (`.ll`), which any clang compiles. It's what the
// playground's compiler, built for WASI, could hand the clang in the page in place of C, as it can't load the LLVM library. It prints
// what kit/llvm.cpp's `Writer::body` builds for a debug build (`lab_emit`, no passes), without the debug information: the same
// instructions, as text, but for an AT, which is a number here and made an address where one is needed. Nothing calls it but the lab's
// `SLOPPY_LAB_LL` (backend_lab_plugin.odin), for a debug build on this machine, and it uses nothing WASI hasn't got.
//
// For wasm32 the instructions are the same: an address is a word in the IR, and `inttoptr`/`ptrtoint` narrow it and widen it again.
// What differs is the C a call crosses into, where a word may be C's 32-bit `int`, `long` or `size_t` (see Lab_LL.c_params), and
// every layout the lowering worked out with 8-byte pointers, which is the lowering's to change, not this writer's.

Lab_LL_Target :: enum u8 {X86_64, Wasm32}

@(private = "file")
LL_Ty :: enum u8 {Void, I1, I32, I64, Ptr, Double, Agg}

@(private = "file")
LL_Val :: struct {
	name: string,
	ty:   LL_Ty,
	agg:  string, // the type, for an Agg
	null: bool, // the constant null address
	c_bytes: int, // the address of C's data that's narrower on wasm32 than the word the IR reads and writes there: see Lab_LL.c_globals
}

// A C function's parameters and result as wasm32's C has them, where they're narrower than the IR's words: `i32` for an
// `int`, `long`, `size_t` or address. With none known, a call passes its words as the IR has them.
Lab_LL_C_Sig :: struct {
	result:  string,
	params:  []string,
	structs: []^Lab_LL_C_Struct, // beside each parameter: the struct it passes by value (`byval`), as an address, or nil
	sret:    bool, // its result is a struct, which it writes where its first parameter says (`structs[0]`), and the IR has as words
}

// A struct C passes by value, as its scalars: where each is on wasm32 and where in the words the IR has it, as this machine's C lays
// it out, where an address is 8 bytes: see lab_ll_c_struct. The IR passes one of up to 16 bytes as two words, and gives one back so.
Lab_LL_C_Struct :: struct {
	fields:          []Lab_LL_C_Field,
	size, wide_size: int, // on wasm32, and with 8-byte addresses
}

Lab_LL_C_Field :: struct {
	at, wide_at: int,
	type:        string, // i8, i16, i32, i64, ptr, float or double
}

// How many of the IR's words a C parameter is.
lab_ll_c_words :: proc(c: ^Lab_LL_C_Sig, i: int) -> int {return c.structs[i] == nil ? 1 : (c.structs[i].wide_size + 7) / 8}

Lab_LL :: struct {
	target:   Lab_LL_Target,
	module:   ^Lab_ABI_Module,
	head:     strings.Builder, // declarations and constants, printed before the functions
	entry:    strings.Builder, // the current function's allocas
	body:     strings.Builder, // and its instructions
	temps:    int,
	texts:    int,
	defined:  map[string]^Lab_ABI_Sig,
	called:   map[string]bool, // names something calls, which are functions however their address is first taken
	declared: map[string]bool,
	intrinsics: map[string]string,
	c_params: map[string]Lab_LL_C_Sig, // for Wasm32: what the C functions called take, by name
	// For Wasm32: C's data that's an address or an `int` (`sl_where`), by its size there, 4 bytes, where the IR has a word. A word
	// read or written at one is narrowed to it, so it doesn't spill over what follows it.
	c_globals: map[string]int,
	values:   []LL_Val,
	// For Wasm32: whether the program's functions take and give words (see ll_wordy), and those that don't, as C or a call through
	// an address may call them.
	words:    bool,
	natural:  map[string]bool,
	in_words: bool, // whether the function being printed takes words, and so calls through an address as words
	data:     map[string]bool, // names the data defines: see lab_ll_program
}

@(private = "file")
ll_name :: proc(name: string) -> string {
	plain := len(name) > 0 && !(name[0] >= '0' && name[0] <= '9')
	for c in transmute([]u8)name {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '.' || c == '$' || c == '-') {
			plain = false
			break
		}
	}
	if plain do return fmt.aprintf("@%s", name)
	b := strings.builder_make()
	strings.write_string(&b, "@\"")
	for c in transmute([]u8)name {
		if c == '"' || c == '\\' || c < 0x20 || c >= 0x7f do fmt.sbprintf(&b, "\\%02X", c)
		else do strings.write_byte(&b, c)
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
ll_bytes :: proc(b: ^strings.Builder, text: string) {
	strings.write_string(b, "c\"")
	for c in transmute([]u8)text {
		if c == '"' || c == '\\' || c < 0x20 || c >= 0x7f do fmt.sbprintf(b, "\\%02X", c)
		else do strings.write_byte(b, c)
	}
	strings.write_string(b, "\\00\"")
}

@(private = "file")
ll_type :: proc(t: LL_Ty, agg := "") -> string {
	switch t {
	case .Void: return "void"
	case .I1: return "i1"
	case .I32: return "i32"
	case .I64: return "i64"
	case .Ptr: return "ptr"
	case .Double: return "double"
	case .Agg: return agg
	}
	return "void"
}

@(private = "file")
ll_kind :: proc(kind: Lab_ABI_Kind) -> (LL_Ty, string) {
	#partial switch kind {
	case .Void: return .Void, ""
	case .Bool: return .I1, ""
	case .I64: return .I64, ""
	case .Str, .Obj, .Addr, .Sret: return .Ptr, ""
	case .Optional: return .Agg, "{ i64, i64 }"
	case .F64: return .Double, ""
	case .Pair_F64: return .Agg, "{ i64, double }"
	case .F64_I64: return .Agg, "{ double, i64 }"
	case .F64_F64: return .Agg, "{ double, double }"
	}
	return .I64, ""
}

// For wasm32, a function of the program's takes and gives an address, a `bool` and nothing as a word, i64, as calls to it say one or
// the other and wasm checks that a call and what it calls agree, and a call through an address in one is the same. One that the
// runtime calls through its address (`natural`: Lab_Function.c_form, a drop, a share or a trace) takes and gives what its kinds say,
// `ptr`, `zeroext i1` and `void`, as C does, and so does a call through an address in it, to C's function that visits. C is given what
// it takes: see Lab_LL.c_params.
@(private = "file")
ll_wordy :: proc(w: ^Lab_LL, sig: ^Lab_ABI_Sig) -> bool {
	if !w.words do return false
	if sig.name == nil || sig.name == "" do return w.in_words
	return string(sig.name) not_in w.natural
}

@(private = "file")
ll_word_kind :: proc(kind: Lab_ABI_Kind, wordy: bool) -> Lab_ABI_Kind {
	return wordy && (ll_pointer(kind) && kind != .Sret || kind == .Bool) ? .I64 : kind
}

@(private = "file")
ll_sig_kind :: proc(kind: Lab_ABI_Kind, wordy: bool) -> (LL_Ty, string) {
	if wordy && kind == .Void do return .I64, ""
	return ll_kind(ll_word_kind(kind, wordy))
}

@(private = "file")
ll_sig_text :: proc(kind: Lab_ABI_Kind, wordy: bool) -> string {
	t, agg := ll_sig_kind(kind, wordy)
	return ll_type(t, agg)
}

@(private = "file")
ll_pointer :: proc(kind: Lab_ABI_Kind) -> bool {return kind == .Str || kind == .Obj || kind == .Addr || kind == .Sret}

// A signature's parameters as LLVM's, as llvm.cpp's `Params`: a run of Stack words is one `byval` argument.
@(private = "file")
LL_Params :: struct {
	types: [dynamic]string,
	attrs: [dynamic]string,
	at:    [LAB_MAX_PARAMS]struct {arg, word: int},
}

@(private = "file")
ll_params :: proc(w: ^Lab_LL, sig: ^Lab_ABI_Sig) -> (p: LL_Params) {
	wordy := ll_wordy(w, sig)
	for i in 0 ..< int(sig.count) {
		kind := sig.params[i]
		if kind != .Stack {
			p.at[i] = {len(p.types), 0}
			append(&p.types, ll_sig_text(kind, wordy))
			append(&p.attrs, kind == .Bool && !wordy ? " zeroext" : kind == .Sret ? " sret(i8)" : "")
			continue
		}
		if i > 0 && sig.params[i-1] == .Stack {
			p.at[i] = {p.at[i-1].arg, p.at[i-1].word + 1}
			p.attrs[p.at[i].arg] = fmt.aprintf(" byval([%d x i64]) align 8", p.at[i].word + 1)
			continue
		}
		p.at[i] = {len(p.types), 0}
		append(&p.types, "ptr")
		append(&p.attrs, " byval([1 x i64]) align 8")
	}
	return
}

@(private = "file")
ll_sret :: proc(sig: ^Lab_ABI_Sig) -> int {
	for i in 0 ..< int(sig.count) do if sig.params[i] == .Sret do return i
	return -1
}

@(private = "file")
ll_result :: proc(w: ^Lab_LL, sig: ^Lab_ABI_Sig) -> string {return ll_sret(sig) >= 0 ? "void" : ll_sig_text(sig.result, ll_wordy(w, sig))}

@(private = "file")
ll_temp :: proc(w: ^Lab_LL) -> string {
	w.temps += 1
	return fmt.aprintf("%%t%d", w.temps)
}

// One instruction that makes a value, as `%tN = text`.
@(private = "file")
ll_make :: proc(w: ^Lab_LL, ty: LL_Ty, format: string, args: ..any) -> LL_Val {return ll_make_t(w, ty, "", format, ..args)}

@(private = "file")
ll_make_t :: proc(w: ^Lab_LL, ty: LL_Ty, agg: string, format: string, args: ..any) -> LL_Val {
	name := ll_temp(w)
	fmt.sbprintf(&w.body, "  %s = ", name)
	fmt.sbprintf(&w.body, format, ..args)
	strings.write_byte(&w.body, '\n')
	return {name = name, ty = ty, agg = agg}
}

@(private = "file")
ll_line :: proc(w: ^Lab_LL, format: string, args: ..any) {
	strings.write_string(&w.body, "  ")
	fmt.sbprintf(&w.body, format, ..args)
	strings.write_byte(&w.body, '\n')
}

@(private = "file")
ll_of :: proc(v: LL_Val) -> string {return fmt.aprintf("%s %s", ll_type(v.ty, v.agg), v.name)}

// The IR lets an address stand for a word and back, and a float's bits too: as llvm.cpp's `as`.
@(private = "file")
ll_as :: proc(w: ^Lab_LL, v: LL_Val, kind: Lab_ABI_Kind) -> LL_Val {
	v := v
	if kind == .F64 {
		if v.ty == .Double do return v
		return ll_make(w, .Double, "bitcast i64 %s to double", ll_as(w, v, .I64).name)
	}
	if v.ty == .Double do v = ll_make(w, .I64, "bitcast double %s to i64", v.name)
	if v.ty == .I32 do v = ll_make(w, .I64, "zext i32 %s to i64", v.name)
	if kind == .I64 && v.ty == .I1 do return ll_make(w, .I64, "zext i1 %s to i64", v.name)
	if kind == .Bool && v.ty != .I1 do return ll_make(w, .I1, "icmp ne %s, %s", ll_of(v), v.ty == .Ptr ? "null" : "0")
	if kind == .I64 && v.ty == .Ptr do return ll_make(w, .I64, "ptrtoint ptr %s to i64", v.name)
	if ll_pointer(kind) && v.ty == .I1 do v = ll_make(w, .I64, "zext i1 %s to i64", v.name)
	if ll_pointer(kind) && v.ty == .I64 do return ll_make(w, .Ptr, "inttoptr i64 %s to ptr", v.name)
	return v
}

// A slot holds a word, or an address as one.
@(private = "file")
ll_word :: proc(w: ^Lab_LL, v: LL_Val) -> LL_Val {return v.ty == .Ptr ? v : ll_as(w, v, .I64)}

@(private = "file")
ll_int :: proc(w: ^Lab_LL, v: LL_Val) -> LL_Val {
	#partial switch v.ty {
	case .Ptr: return ll_make(w, .I64, "ptrtoint ptr %s to i64", v.name)
	case .Double: return ll_make(w, .I64, "bitcast double %s to i64", v.name)
	}
	return v
}

@(private = "file")
ll_bits_of :: proc(t: LL_Ty) -> int {
	#partial switch t {
	case .I1: return 1
	case .I32: return 32
	}
	return 64
}

@(private = "file")
ll_width :: proc(v: LL_Val) -> int {
	if v.ty == .Agg && len(v.agg) > 1 && v.agg[0] == 'i' {
		n := 0
		for c in transmute([]u8)v.agg[1:] do n = n*10 + int(c - '0')
		return n
	}
	return ll_bits_of(v.ty)
}

// An integer as `bits` wide, extended with `sign` or with zeros, or cut.
@(private = "file")
ll_resize :: proc(w: ^Lab_LL, v: LL_Val, bits: int, sign := false) -> LL_Val {
	have := ll_width(v)
	if have == bits do return v
	to := fmt.aprintf("i%d", bits)
	ty: LL_Ty = bits == 64 ? .I64 : bits == 32 ? .I32 : bits == 1 ? .I1 : .Agg
	if have > bits do return ll_make_t(w, ty, to, "trunc %s to %s", ll_of(v), to)
	return ll_make_t(w, ty, to, "%s %s to %s", sign ? "sext" : "zext", ll_of(v), to)
}

@(private = "file")
ll_at :: proc(w: ^Lab_LL, base: LL_Val, offset: i64) -> string {
	return ll_make(w, .Ptr, "getelementptr i8, ptr %s, i64 %d", ll_as(w, base, .Obj).name, offset).name
}

@(private = "file")
ll_text :: proc(w: ^Lab_LL, text: cstring) -> string {
	w.texts += 1
	name := fmt.aprintf("@.text.%d", w.texts)
	s := string(text)
	fmt.sbprintf(&w.head, "%s = private unnamed_addr constant [%d x i8] ", name, len(s) + 1)
	ll_bytes(&w.head, s)
	strings.write_byte(&w.head, '\n')
	return name
}

@(private = "file")
ll_room :: proc(w: ^Lab_LL, type: string) -> string {
	name := ll_temp(w)
	fmt.sbprintf(&w.entry, "  %s = alloca %s, align 8\n", name, type)
	return name
}

@(private = "file")
ll_intrinsic :: proc(w: ^Lab_LL, name, declaration: string) -> string {
	if name not_in w.intrinsics do w.intrinsics[name] = declaration
	return name
}

@(private = "file")
ll_declare :: proc(w: ^Lab_LL, name: string, sig: ^Lab_ABI_Sig, variadic_front := -1) {
	if name in w.defined || name in w.declared || name in w.data do return
	w.declared[name] = true
	p := ll_params(w, sig)
	b := &w.head
	ret_attr := sig.result == .Bool && !ll_wordy(w, sig) ? "zeroext " : ""
	if c, known := w.c_params[name]; known && w.target == .Wasm32 {
		fmt.sbprintf(b, "declare %s %s(%s)\n", ll_c_result(c.result), ll_name(name), strings.join(c.params, ", "))
		return
	}
	fmt.sbprintf(b, "declare %s%s %s(", ret_attr, ll_result(w, sig), ll_name(name))
	count := variadic_front >= 0 ? variadic_front : len(p.types)
	for i in 0 ..< count {
		if i > 0 do strings.write_string(b, ", ")
		fmt.sbprintf(b, "%s%s", p.types[i], p.attrs[i])
	}
	if variadic_front >= 0 do strings.write_string(b, count > 0 ? ", ..." : "...")
	strings.write_string(b, ")\n")
}

// A result's type with its attribute first, as LLVM writes it: `zeroext i1`.
@(private = "file")
ll_c_result :: proc(c: string) -> string {
	words := strings.split(c, " ", context.temp_allocator)
	if len(words) == 2 do return fmt.aprintf("%s %s", words[1], words[0])
	return c
}

// Whether a call with `words` arguments is one to `c`, as the IR passes structs: two words for each, and none for where one comes back.
@(private = "file")
ll_c_fits :: proc(c: ^Lab_LL_C_Sig, words: int) -> bool {
	wanted := 0
	for _, i in c.params do if !(c.sret && i == 0) do wanted += lab_ll_c_words(c, i)
	return wanted == words
}

// A struct C takes by value, made on wasm32 from the IR's words, which hold it as this machine's C lays it out; and its address.
@(private = "file")
ll_c_struct_out :: proc(w: ^Lab_LL, st: ^Lab_LL_C_Struct, words: []LL_Val) -> string {
	room := ll_room(w, fmt.aprintf("[%d x i8]", st.size))
	for f in st.fields {
		word := ll_as(w, words[f.wide_at / 8], .I64)
		if shift := (f.wide_at % 8) * 8; shift > 0 do word = ll_make(w, .I64, "lshr i64 %s, %d", word.name, shift)
		value: string
		switch f.type {
		case "ptr": value = ll_make_t(w, .Ptr, "", "inttoptr i64 %s to ptr", word.name).name
		case "i64": value = word.name
		case "double": value = ll_make_t(w, .Agg, "double", "bitcast i64 %s to double", word.name).name
		case "float":
			low := ll_make(w, .I32, "trunc i64 %s to i32", word.name)
			value = ll_make_t(w, .Agg, "float", "bitcast i32 %s to float", low.name).name
		case:
			value = ll_make_t(w, .Agg, f.type, "trunc i64 %s to %s", word.name, f.type).name
		}
		ll_line(w, "store %s %s, ptr %s, align 1", f.type, value, ll_at(w, {name = room, ty = .Ptr}, i64(f.at)))
	}
	return room
}

// What C gave back in a struct at `at`, as the IR's words hold it: one, or a pair.
@(private = "file")
ll_c_struct_in :: proc(w: ^Lab_LL, st: ^Lab_LL_C_Struct, at: string, kind: Lab_ABI_Kind) -> LL_Val {
	words := [2]string{"0", "0"}
	for f in st.fields {
		loaded := ll_make_t(w, .Agg, f.type, "load %s, ptr %s, align 1", f.type, ll_at(w, {name = at, ty = .Ptr}, i64(f.at)))
		word: string
		switch f.type {
		case "ptr": word = ll_make(w, .I64, "ptrtoint ptr %s to i64", loaded.name).name
		case "i64": word = loaded.name
		case "double": word = ll_make(w, .I64, "bitcast double %s to i64", loaded.name).name
		case "float":
			bits := ll_make(w, .I32, "bitcast float %s to i32", loaded.name)
			word = ll_make(w, .I64, "zext i32 %s to i64", bits.name).name
		case: word = ll_make(w, .I64, "zext %s %s to i64", f.type, loaded.name).name
		}
		if shift := (f.wide_at % 8) * 8; shift > 0 do word = ll_make(w, .I64, "shl i64 %s, %d", word, shift).name
		into := f.wide_at / 8
		words[into] = words[into] == "0" ? word : ll_make(w, .I64, "or i64 %s, %s", words[into], word).name
	}
	if st.wide_size <= 8 do return ll_as(w, LL_Val{name = words[0], ty = .I64}, kind)
	first := ll_make_t(w, .Agg, "{ i64, i64 }", "insertvalue {{ i64, i64 }} undef, i64 %s, 0", words[0])
	return ll_make_t(w, .Agg, "{ i64, i64 }", "insertvalue {{ i64, i64 }} %s, i64 %s, 1", first.name, words[1])
}

// A word for a C parameter of wasm32 that's narrower than it.
@(private = "file")
ll_to_c :: proc(w: ^Lab_LL, v: LL_Val, c_type: string) -> LL_Val {
	switch strings.split(c_type, " ", context.temp_allocator)[0] {
	case "i1": return ll_as(w, v, .Bool)
	case "i8", "i16":
		bits := c_type[1] == '8' ? 8 : 16
		cut := ll_resize(w, ll_int(w, v), bits)
		cut.ty, cut.agg = .Agg, fmt.aprintf("i%d", bits)
		return cut
	case "i32": return ll_resize(w, ll_int(w, v), 32)
	case "i64": return ll_resize(w, ll_int(w, v), 64)
	case "ptr": return ll_as(w, v, .Obj)
	case "double": return ll_as(w, v, .F64)
	case "float": return ll_make_t(w, .Agg, "float", "bitcast i32 %s to float", ll_resize(w, ll_int(w, v), 32).name)
	}
	return v
}

// The size of a buffer, for a `size_t` of wasm32. Cut to 32 bits, one of over 4 GB could be a small one, and the program would write
// past what it got. So that's made the largest there is, which `malloc` never has, and the program ends as it does without memory.
@(private = "file")
ll_size_to_c :: proc(w: ^Lab_LL, size: LL_Val) -> LL_Val {
	word := ll_as(w, size, .I64)
	past := ll_make(w, .I1, "icmp ugt i64 %s, 4294967295", word.name)
	return ll_make(w, .I64, "select i1 %s, i64 4294967295, i64 %s", past.name, word.name)
}

@(private = "file")
ll_call :: proc(w: ^Lab_LL, ins: ^Lab_ABI_Inst) -> LL_Val {
	sig := ins.callee
	p := ll_params(w, sig)
	args := make([dynamic]LL_Val)
	runs := make(map[int]string)
	// wasm32's C takes what this machine's passes on the stack (`.Stack`) as arguments like the rest, one word each.
	_, to_c := w.c_params[string(sig.name)]
	to_c = to_c && w.target == .Wasm32 && ins.op != .Call_Ptr
	for i in 0 ..< int(sig.count) {
		kind := sig.params[i]
		if kind == .Stack && to_c {
			append(&args, ll_as(w, w.values[ins.args[i]], .I64))
			continue
		}
		if kind == .Stack {
			at := p.at[i]
			if at.word == 0 {
				words := 1
				for j := i + 1; j < int(sig.count) && sig.params[j] == .Stack; j += 1 do words += 1
				runs[at.arg] = ll_room(w, fmt.aprintf("[%d x i64]", words))
				append(&args, LL_Val{name = runs[at.arg], ty = .Ptr})
			}
			word := ll_as(w, w.values[ins.args[i]], .I64)
			ll_line(w, "store i64 %s, ptr %s, align 8", word.name, ll_at(w, {name = runs[at.arg], ty = .Ptr}, i64(8 * at.word)))
			continue
		}
		if kind == .Addr {
			text := LL_Val{name = ll_text(w, ins.text[i]), ty = .Ptr}
			append(&args, ll_wordy(w, sig) ? ll_as(w, text, .I64) : text)
			continue
		}
		append(&args, ll_as(w, w.values[ins.args[i]], ll_word_kind(kind, ll_wordy(w, sig))))
	}
	variadic := ins.value != 0 && (ins.op == .Call || ins.op == .Call_Ptr)
	front := len(p.types)
	if variadic {
		named := int(clamp(ins.value - 1, 0, i64(sig.count)))
		front = named > 0 ? p.at[named-1].arg + 1 : 0
	}
	target: string
	name := string(sig.name)
	if ins.op == .Call_Ptr {
		target = ll_as(w, w.values[ins.a], .Obj).name
	} else {
		target = ll_name(name)
		ll_declare(w, name, sig, variadic ? front : -1)
	}
	// wasm32's C: each word as the C it goes to takes it, and its result back as a word.
	if c, known := w.c_params[name]; known && w.target == .Wasm32 && ins.op != .Call_Ptr && !variadic && ll_c_fits(&c, len(args)) {
		b := strings.builder_make()
		given := 0
		returned: string // where a struct C gives back is
		sized := name == "sl_buf_alloc" || name == "sl_buf_grow" // what they take last is a size that the program works out
		for _, i in c.params {
			if i > 0 do strings.write_string(&b, ", ")
			if c.sret && i == 0 {
				returned = ll_room(w, fmt.aprintf("[%d x i8]", c.structs[0].size))
				fmt.sbprintf(&b, "ptr %s", returned)
				continue
			}
			if st := c.structs[i]; st != nil {
				words := (st.wide_size + 7) / 8
				fmt.sbprintf(&b, "ptr %s", ll_c_struct_out(w, st, args[given:given + words]))
				given += words
				continue
			}
			word := args[given]
			if sized && i == len(c.params) - 1 do word = ll_size_to_c(w, word)
			x := ll_to_c(w, word, c.params[i])
			given += 1
			words := strings.split(c.params[i], " ", context.temp_allocator)
			fmt.sbprintf(&b, "%s", ll_type(x.ty, x.agg))
			for attr in words[1:] do fmt.sbprintf(&b, " %s", attr)
			fmt.sbprintf(&b, " %s", x.name)
		}
		if c.sret {
			ll_line(w, "call void %s(%s)", target, strings.to_string(b))
			return ll_c_struct_in(w, c.structs[0], returned, sig.result)
		}
		if c.result == "void" {
			ll_line(w, "call void %s(%s)", target, strings.to_string(b))
			return {}
		}
		result := strings.split(c.result, " ", context.temp_allocator)[0]
		made := ll_make_t(w, .Agg, result, "call %s %s(%s)", ll_c_result(c.result), target, strings.to_string(b))
		switch result {
		case "i32": made.ty = .I32
		case "i64": made.ty = .I64
		case "ptr": made.ty = .Ptr
		case "double": made.ty = .Double
		case "float": made = ll_resize(w, ll_make(w, .I32, "bitcast float %s to i32", made.name), 64)
		case "i1": made.ty = .I1
		case "i8", "i16": made = ll_resize(w, made, 64, strings.has_suffix(c.result, "signext"))
		}
		if sig.result == .Bool && made.ty != .I1 do return ll_as(w, made, .Bool)
		if sig.result == .F64 do return ll_as(w, made, .I64)
		return made
	}
	type := strings.builder_make()
	fmt.sbprintf(&type, "%s (", ll_result(w, sig))
	for t, i in p.types[:front] {
		if i > 0 do strings.write_string(&type, ", ")
		strings.write_string(&type, t)
	}
	if variadic do strings.write_string(&type, front > 0 ? ", ..." : "...")
	strings.write_string(&type, ")")
	list := strings.builder_make()
	for v, i in args {
		if i > 0 do strings.write_string(&list, ", ")
		fmt.sbprintf(&list, "%s%s %s", ll_type(v.ty, v.agg), p.attrs[i], v.name)
	}
	ret_attr := sig.result == .Bool && !ll_wordy(w, sig) ? "zeroext " : ""
	if at := ll_sret(sig); at >= 0 {
		ll_line(w, "call %s %s(%s)", strings.to_string(type), target, strings.to_string(list))
		return ll_as(w, args[p.at[at].arg], .I64)
	}
	if sig.result == .Void {
		ll_line(w, "call %s %s(%s)", strings.to_string(type), target, strings.to_string(list))
		return {}
	}
	ty, agg := ll_sig_kind(sig.result, ll_wordy(w, sig))
	made := ll_make_t(w, ty, agg, "call %s%s %s(%s)", ret_attr, strings.to_string(type), target, strings.to_string(list))
	return sig.result == .F64 ? ll_as(w, made, .I64) : made
}

@(private = "file")
ll_branch :: proc(w: ^Lab_LL, condition: LL_Val, yes, no: int) {
	ll_line(w, "br i1 %s, label %%L%d, label %%L%d", condition.name, yes, no)
}

@(private = "file")
ll_real :: proc(w: ^Lab_LL, v: LL_Val, width: u16) -> LL_Val {
	word := ll_as(w, v, .I64)
	if width == 4 {
		low := ll_make(w, .I32, "trunc i64 %s to i32", word.name)
		return ll_make_t(w, .Agg, "float", "bitcast i32 %s to float", low.name)
	}
	return ll_make(w, .Double, "bitcast i64 %s to double", word.name)
}

@(private = "file")
ll_bits :: proc(w: ^Lab_LL, v: LL_Val) -> LL_Val {
	v := v
	if v.agg == "float" do v = ll_make(w, .I32, "bitcast float %s to i32", v.name)
	if v.ty == .Double do return ll_make(w, .I64, "bitcast double %s to i64", v.name)
	return ll_resize(w, v, 64)
}

@(private = "file")
ll_body :: proc(w: ^Lab_LL, f: ^Lab_ABI_Fn) {
	sig := &f.sig
	code := f.code
	n := len(code)
	w.in_words = w.words && string(sig.name) not_in w.natural
	strings.builder_reset(&w.entry)
	strings.builder_reset(&w.body)
	w.temps = 0
	w.values = make([]LL_Val, n)
	p := ll_params(w, sig)
	labels := make([]bool, n + 1)
	labels[0] = true
	for &ins, i in code {
		if ins.op == .Slot do w.values[i] = {name = ll_room(w, "i64"), ty = .Ptr}
		if ins.op == .Room do w.values[i] = {name = ll_room(w, fmt.aprintf("[%d x i8]", ins.value)), ty = .Ptr}
		if ins.target != 0 || ins.op == .Jump do labels[ins.target] = true
		#partial switch ins.op {
		case .When, .Unless, .Add, .Sub, .Mul, .Guard, .Byte_At: labels[i + 1] = true
		}
	}
	ret := ll_result(w, sig)
	wordy := ll_wordy(w, sig)
	fn_ret, fn_agg := ll_sig_kind(sig.result, wordy)
	ended := true // the entry block branches to L0
	for &ins, i in code {
		if !labels[i] && ended do labels[i] = true
		if labels[i] {
			if !ended do ll_line(w, "br label %%L%d", i)
			fmt.sbprintf(&w.body, "L%d:\n", i)
			ended = false
		}
		v: LL_Val
		a := int(ins.a)
		switch ins.op {
		case .Arg:
			at := p.at[a]
			kind := sig.params[a]
			v = {name = fmt.aprintf("%%a%d", at.arg)}
			v.ty, v.agg = ll_sig_kind(kind, wordy)
			if kind == .Stack {
				v = ll_make(w, .I64, "load i64, ptr %s, align 8", ll_at(w, {name = v.name, ty = .Ptr}, i64(8 * at.word)))
			} else if kind == .F64 {
				v = ll_as(w, v, .I64)
			}
		case .Room, .Slot:
			if ins.op == .Slot {
				x := ll_word(w, w.values[a])
				ll_line(w, "store %s, ptr %s", ll_of(x), w.values[i].name)
			}
			continue
		case .Pair:
			first := ll_as(w, w.values[a], sig.result == .F64_I64 || sig.result == .F64_F64 ? .F64 : .I64)
			second := ll_as(w, w.values[ins.b], sig.result == .Pair_F64 || sig.result == .F64_F64 ? .F64 : .I64)
			x := ll_make_t(w, .Agg, fn_agg, "insertvalue %s zeroinitializer, %s, 0", fn_agg, ll_of(first))
			y := ll_make_t(w, .Agg, fn_agg, "insertvalue %s, %s, 1", ll_of(x), ll_of(second))
			ll_line(w, "ret %s", ll_of(y))
		case .Const:
			ty, _ := ll_kind(ins.kind)
			#partial switch ty {
			case .Ptr: v = {name = "null", ty = .Ptr, null = true}
			case .I1: v = {name = ins.value & 1 != 0 ? "true" : "false", ty = .I1}
			case: v = {name = fmt.aprintf("%d", ins.value), ty = .I64}
			}
		case .Literal:
			name := string(ins.text[0])
			if name not_in w.declared && name not_in w.defined && name not_in w.data {
				w.declared[name] = true
				fmt.sbprintf(&w.head, "%s = external global ptr\n", ll_name(name))
			}
			v = ll_make(w, .Ptr, "load ptr, ptr %s", ll_name(name))
		case .Load:
			ty, agg := ll_kind(ins.kind)
			if narrow := w.values[a].c_bytes; narrow > 0 && ty != .Agg && ty != .Double {
				raw := ll_make(w, .I32, "load i%d, ptr %s", narrow * 8, ll_as(w, w.values[a], .Obj).name)
				if narrow < 4 do raw = ll_make(w, .I32, "zext i%d %s to i32", narrow * 8, raw.name)
				v = ll_as(w, raw, ins.kind)
			} else do v = ll_make_t(w, ty, agg, "load %s, ptr %s", ll_type(ty, agg), w.values[a].name)
		case .Store:
			x := ll_word(w, w.values[ins.b])
			if narrow := w.values[a].c_bytes; narrow > 0 {
				cut := ll_make_t(w, .Agg, fmt.aprintf("i%d", narrow * 8), "trunc i64 %s to i%d", ll_as(w, x, .I64).name, narrow * 8)
				ll_line(w, "store i%d %s, ptr %s", narrow * 8, cut.name, ll_as(w, w.values[a], .Obj).name)
			} else do ll_line(w, "store %s, ptr %s", ll_of(x), w.values[a].name)
		case .Loop, .Defer_Push:
		case .Read:
			bits := int(ins.few[0]) * 8
			if narrow := w.values[a].c_bytes; narrow > 0 && ins.value == 0 && narrow * 8 < bits do bits = narrow * 8
			at := ll_at(w, w.values[a], ins.value)
			ty: LL_Ty = bits == 64 ? .I64 : bits == 32 ? .I32 : .Agg
			raw := ins.few[2] != 0 ? ll_make_t(w, ty, fmt.aprintf("i%d", bits), "load atomic i%d, ptr %s seq_cst, align %d", bits, at, ins.few[0]) : ll_make_t(w, ty, fmt.aprintf("i%d", bits), "load i%d, ptr %s, align 1", bits, at)
			if ty == .Agg do raw.agg = fmt.aprintf("i%d", bits)
			#partial switch ins.kind {
			case .Bool: v = ll_make(w, .I1, "icmp ne i%d %s, 0", bits, raw.name)
			case .I64: v = bits == 64 ? raw : ll_make(w, .I64, "%s i%d %s to i64", ins.few[1] != 0 ? "sext" : "zext", bits, raw.name)
			case: v = ll_make(w, .Ptr, "inttoptr i%d %s to ptr", bits, raw.name)
			}
		case .Write:
			bits := int(ins.few[0]) * 8
			if narrow := w.values[a].c_bytes; narrow > 0 && ins.value == 0 && narrow * 8 < bits do bits = narrow * 8
			x := ll_int(w, w.values[ins.b])
			have := ll_width(x)
			if have < bits do x = ll_make(w, .I64, "zext %s to i%d", ll_of(x), bits)
			else if have > bits do x = ll_make(w, .Agg, "trunc %s to i%d", ll_of(x), bits)
			ll_line(w, "store i%d %s, ptr %s, align 1", bits, x.name, ll_at(w, w.values[a], ins.value))
		case .Offset:
			by := ll_as(w, w.values[ins.b], .I64)
			if ins.value == -1 do by = ll_make(w, .I64, "sub i64 0, %s", by.name)
			else if ins.value != 1 do by = ll_make(w, .I64, "mul i64 %s, %d", by.name, ins.value)
			if ins.kind == .I64 do v = ll_make(w, .I64, "add i64 %s, %s", ll_as(w, w.values[a], .I64).name, by.name)
			else if w.values[a].null do v = ll_make(w, .Ptr, "inttoptr i64 %s to ptr", by.name)
			else do v = ll_make(w, .Ptr, "getelementptr i8, ptr %s, i64 %s", ll_as(w, w.values[a], .Obj).name, by.name)
		case .Symbol:
			name := string(ins.text[0])
			if name in w.data {
			} else if c, is_c := w.c_params[name]; is_c && w.target == .Wasm32 && name not_in w.defined && name not_in w.called && name not_in w.declared {
				// One of C's functions, whose address the program passes on: declared as clang has it, not as data.
				w.declared[name] = true
				fmt.sbprintf(&w.head, "declare %s %s(%s)\n", ll_c_result(c.result), ll_name(name), strings.join(c.params, ", "))
			} else if name not_in w.defined && name not_in w.called && name not_in w.declared {
				w.declared[name] = true
				linkage := ins.value == 1 ? "extern_weak" : "external"
				tls := ins.value == 2 ? (w.target == .Wasm32 ? "thread_local(localexec) " : "thread_local(initialexec) ") : ""
				fmt.sbprintf(&w.head, "%s = %s %sglobal i8\n", ll_name(name), linkage, tls)
			} else if name in w.called && name not_in w.defined && name not_in w.declared {
				// Its address before any call: declared as the first call has it, or as taking nothing.
				for &g in w.module.functions do for &c in g.code {
					if c.callee != nil && c.op != .Call_Ptr && string(c.callee.name) == name {
						front := -1
						if c.value != 0 && c.op == .Call {
							named := int(clamp(c.value - 1, 0, i64(c.callee.count)))
							q := ll_params(w, c.callee)
							front = named > 0 ? q.at[named-1].arg + 1 : 0
						}
						ll_declare(w, name, c.callee, front)
						break
					}
				}
			}
			v = {name = ll_name(name), ty = .Ptr}
			if ins.value == 2 {
				ll_intrinsic(w, "llvm.threadlocal.address.p0", "declare ptr @llvm.threadlocal.address.p0(ptr)")
				v = ll_make(w, .Ptr, "call ptr @llvm.threadlocal.address.p0(ptr %s)", v.name)
			}
			v = ll_as(w, v, ins.kind)
			if narrow, known := w.c_globals[name]; known && w.target == .Wasm32 do v.c_bytes = narrow
		case .Text:
			v = ll_as(w, {name = ll_text(w, ins.text[0]), ty = .Ptr}, ins.kind)
		case .And, .Or, .Xor, .Shl, .Shr, .Sar, .Wmul, .Div, .Udiv, .Rem, .Urem:
			op: string
			#partial switch ins.op {
			case .And: op = "and"
			case .Or: op = "or"
			case .Xor: op = "xor"
			case .Shl: op = "shl"
			case .Shr: op = "lshr"
			case .Sar: op = "ashr"
			case .Wmul: op = "mul"
			case .Div: op = "sdiv"
			case .Udiv: op = "udiv"
			case .Rem: op = "srem"
			case .Urem: op = "urem"
			}
			v = ll_make(w, .I64, "%s i64 %s, %s", op, ll_as(w, w.values[a], .I64).name, ll_as(w, w.values[ins.b], .I64).name)
		case .Ult, .Ule:
			x := ll_make(w, .I1, "icmp %s i64 %s, %s", ins.op == .Ult ? "ult" : "ule", ll_as(w, w.values[a], .I64).name, ll_as(w, w.values[ins.b], .I64).name)
			v = ll_as(w, x, ins.kind)
		case .At:
			v = ll_make(w, .I64, "add i64 %s, %d", ll_as(w, w.values[a], .I64).name, ins.value)
		case .Extend:
			low := ll_resize(w, ll_as(w, w.values[a], .I64), int(ins.few[0]) * 8)
			v = ll_resize(w, low, 64, ins.value != 0)
		case .Float:
			x, y := ll_real(w, w.values[a], ins.few[0]), ll_real(w, w.values[ins.b], ins.few[0])
			ops := [8]string{"fadd", "fsub", "fmul", "fdiv", "fcmp olt", "fcmp ole", "fcmp oeq", "fcmp une"}
			op := ops[clamp(ins.value, 0, 7)]
			made := ll_make_t(w, ins.value >= 4 ? .I1 : x.ty, ins.value >= 4 ? "" : x.agg, "%s %s, %s", op, ll_of(x), y.name)
			v = ll_bits(w, made)
		case .Convert:
			to := ins.few[1] == 4 ? "float" : "double"
			to_ty: LL_Ty = ins.few[1] == 4 ? .Agg : .Double
			switch ins.value {
			case 0: v = ll_bits(w, ll_make_t(w, to_ty, to, "sitofp i64 %s to %s", ll_as(w, w.values[a], .I64).name, to))
			case 2:
				from := ll_real(w, w.values[a], ins.few[0])
				if ll_type(from.ty, from.agg) == to do v = ll_bits(w, from)
				else do v = ll_bits(w, ll_make_t(w, to_ty, to, "%s %s to %s", ins.few[0] < ins.few[1] ? "fpext" : "fptrunc", ll_of(from), to))
			case:
				bits := int(ins.few[1]) * 8
				made := ll_make(w, bits == 32 ? .I32 : .I64, "fptosi %s to i%d", ll_of(ll_real(w, w.values[a], ins.few[0])), bits)
				v = ll_resize(w, made, 64)
			}
		case .Swap, .Cas:
			bits := int(ins.few[0]) * 8
			ty: LL_Ty = bits == 64 ? .I64 : bits == 32 ? .I32 : .Agg
			address := ll_as(w, w.values[a], .Obj).name
			to := ll_resize(w, ll_as(w, w.values[ins.b], .I64), bits)
			if ins.op == .Swap {
				v = ll_make_t(w, ty, fmt.aprintf("i%d", bits), "atomicrmw %s ptr %s, i%d %s seq_cst, align %d", ins.value != 0 ? "add" : "xchg", address, bits, to.name, ins.few[0])
			} else {
				was := ll_resize(w, ll_as(w, w.values[ins.few[1]], .I64), bits)
				pair := ll_make(w, .Agg, "cmpxchg ptr %s, i%d %s, i%d %s seq_cst seq_cst, align %d", address, bits, was.name, bits, to.name, ins.few[0])
				v = ll_make_t(w, ty, fmt.aprintf("i%d", bits), "extractvalue {{ i%d, i1 }} %s, 0", bits, pair.name)
			}
			v = ll_resize(w, v, 64)
		case .Trap:
			ll_intrinsic(w, "llvm.trap", "declare void @llvm.trap()")
			ll_line(w, "call void @llvm.trap()")
		case .Jump:
			ll_line(w, "br label %%L%d", ins.target)
		case .Lt, .Le, .Gt, .Ge, .Eq, .Ne:
			preds := [6]string{"slt", "sle", "sgt", "sge", "eq", "ne"}
			x, y := w.values[a], w.values[ins.b]
			if x.ty != y.ty || x.agg != y.agg do x, y = ll_as(w, x, .I64), ll_as(w, y, .I64)
			v = ll_make(w, .I1, "icmp %s %s, %s", preds[int(ins.op) - int(Lab_ABI_Opcode.Lt)], ll_of(x), y.name)
			if ins.kind == .I64 do v = ll_as(w, v, .I64)
		case .Add, .Sub, .Mul:
			names := [3]string{"add", "sub", "mul"}
			op := names[int(ins.op) - int(Lab_ABI_Opcode.Add)]
			if ins.few[0] == 4 {
				sign := ins.few[1] != 0
				name := fmt.aprintf("llvm.%s%s.with.overflow.i32", sign ? "s" : "u", op)
				ll_intrinsic(w, name, fmt.aprintf("declare {{ i32, i1 }} @%s(i32, i32)", name))
				x := ll_resize(w, ll_as(w, w.values[a], .I64), 32)
				y := ll_resize(w, ll_as(w, w.values[ins.b], .I64), 32)
				pair := ll_make(w, .Agg, "call {{ i32, i1 }} @%s(i32 %s, i32 %s)", name, x.name, y.name)
				made := ll_make(w, .I32, "extractvalue {{ i32, i1 }} %s, 0", pair.name)
				v = ll_resize(w, made, 64, sign)
				ll_branch(w, ll_make(w, .I1, "extractvalue {{ i32, i1 }} %s, 1", pair.name), int(ins.target), i + 1)
			} else {
				name := fmt.aprintf("llvm.s%s.with.overflow.i64", op)
				ll_intrinsic(w, name, fmt.aprintf("declare {{ i64, i1 }} @%s(i64, i64)", name))
				pair := ll_make(w, .Agg, "call {{ i64, i1 }} @%s(i64 %s, i64 %s)", name, ll_as(w, w.values[a], .I64).name, ll_as(w, w.values[ins.b], .I64).name)
				v = ll_make(w, .I64, "extractvalue {{ i64, i1 }} %s, 0", pair.name)
				ll_branch(w, ll_make(w, .I1, "extractvalue {{ i64, i1 }} %s, 1", pair.name), int(ins.target), i + 1)
			}
		case .When:
			ll_branch(w, ll_as(w, w.values[a], .Bool), int(ins.target), i + 1)
		case .Unless:
			ll_branch(w, ll_as(w, w.values[a], .Bool), i + 1, int(ins.target))
		case .Call, .Call_Ptr, .Panic:
			v = ll_call(w, &ins)
		case .Payload:
			pair := w.values[a]
			first := ll_make(w, .I64, "extractvalue %s, 0", ll_of(pair))
			second := ll_make(w, .I64, "extractvalue %s, 1", ll_of(pair))
			if strings.has_prefix(pair.agg, "{ double") do first.ty = .Double
			if strings.has_suffix(pair.agg, "double }") do second.ty = .Double
			w.values[a] = ll_as(w, first, .I64)
			v = ll_as(w, second, .I64)
		case .Guard:
			ll_branch(w, ll_as(w, ll_call(w, &ins), .Bool), int(ins.target), i + 1)
		case .Byte_At:
			v = ll_call(w, &ins)
			ll_branch(w, ll_make(w, .I1, "icmp slt %s, 0", ll_of(ll_as(w, v, .I64))), int(ins.target), i + 1)
		case .Return:
			if wordy && sig.result == .Void do ll_line(w, "ret i64 0")
			else if sig.result == .Void || ll_sret(sig) >= 0 do ll_line(w, "ret void")
			else do ll_line(w, "ret %s", ll_of(ll_as(w, w.values[a], ll_word_kind(sig.result, wordy))))
		case .Some:
			x := ll_make_t(w, .Agg, fn_agg, "insertvalue %s zeroinitializer, i64 %s, 1", fn_agg, ll_as(w, w.values[a], .I64).name)
			ll_line(w, "ret %s", ll_of(x))
		case .None:
			ll_line(w, "ret {{ i64, i64 }} {{ i64 1, i64 0 }}")
		case .Unwind:
			if ret == "void" do ll_line(w, "ret void")
			else do ll_line(w, "ret %s zeroinitializer", ll_type(fn_ret, fn_agg))
		}
		w.values[i] = v
		#partial switch ins.op {
		case .Jump, .When, .Unless, .Add, .Sub, .Mul, .Guard, .Byte_At, .Return, .Some, .None, .Unwind, .Pair:
			ended = true
		}
	}
	if labels[n] {
		if !ended do ll_line(w, "br label %%L%d", n)
		fmt.sbprintf(&w.body, "L%d:\n", n)
		ended = false
	}
	if !ended do ll_line(w, "unreachable")
}

// The module as LLVM IR in text, for this machine. Everything it allocates is the caller's context's.
lab_ll_module :: proc(module: ^Lab_ABI_Module, target: Lab_LL_Target) -> string {
	w := Lab_LL{target = target, module = module}
	return ll_print(&w, nil)
}

// A program's data, which a native build writes as objects of its own (backend_lab_small_elf.odin, backend_lab_constants.odin): the
// literals, the units, the table of shared types and the global slots.
Lab_LL_Data :: struct {
	literals: []Lab_Data,
	units:    []Lab_Unit,
	shares:   []Lab_Share_Row,
	slots:    []Lab_Datum,
}

// A whole program for wasm32, its functions and its data, as one module: what `sloppy emit-ll` prints. `c_params` is what C's functions
// take there: see lab_ll_c_sigs.
lab_ll_program_text :: proc(module: ^Lab_ABI_Module, c_params: map[string]Lab_LL_C_Sig, data: ^Lab_LL_Data, natural: map[string]bool,
                            c_globals: map[string]int = nil) -> string {
	w := Lab_LL{target = .Wasm32, module = module, c_params = c_params, words = true, natural = natural, c_globals = c_globals}
	return ll_print(&w, data)
}

@(private = "file")
ll_print :: proc(w: ^Lab_LL, data: ^Lab_LL_Data) -> string {
	module, target := w.module, w.target
	w.head = strings.builder_make()
	w.entry = strings.builder_make()
	w.body = strings.builder_make()
	for &f in module.functions do w.defined[string(f.sig.name)] = &f.sig
	for &f in module.functions do for &ins in f.code {
		if ins.callee != nil && ins.op != .Call_Ptr do w.called[string(ins.callee.name)] = true
	}
	if data != nil {
		for d in data.literals do w.data[d.symbol] = true
		for u in data.units {
			w.data[u.name] = true
		}
		for d in data.slots do w.data[d.name] = true
		if len(data.shares) > 0 do w.data["sl_share_types"] = true
	}
	// Besides what the build says C calls (lab_mem_function's), a function of the program's whose address is given straight to C, as a
	// drop is to `sl_alloc`, is called by C.
	if w.words do for &f in module.functions do for &ins in f.code {
		if ins.op != .Call || ins.callee == nil || string(ins.callee.name) in w.defined do continue
		for i in 0 ..< int(ins.callee.count) {
			given := &f.code[ins.args[i]]
			if given.op == .Symbol && string(given.text[0]) in w.defined do w.natural[string(given.text[0])] = true
		}
	}
	functions := strings.builder_make()
	for &f in module.functions {
		ll_body(w, &f)
		sig := &f.sig
		p := ll_params(w, sig)
		ret_attr := sig.result == .Bool && !ll_wordy(w, sig) ? "zeroext " : ""
		fn_name := string(sig.name)
		if target == .Wasm32 && fn_name == "main" do fn_name = "lab_main_words"
		fmt.sbprintf(&functions, "\ndefine %s%s %s(", ret_attr, ll_result(w, sig), ll_name(fn_name))
		for t, i in p.types {
			if i > 0 do strings.write_string(&functions, ", ")
			fmt.sbprintf(&functions, "%s%s %%a%d", t, p.attrs[i], i)
		}
		fmt.sbprintf(&functions, ")%s {{\nentry:\n", target == .X86_64 ? " #0" : "")
		strings.write_string(&functions, strings.to_string(w.entry))
		strings.write_string(&functions, "  br label %L0\n")
		strings.write_string(&functions, strings.to_string(w.body))
		strings.write_string(&functions, "}\n")
	}
	out := strings.builder_make()
	switch target {
	case .X86_64: strings.write_string(&out, "target triple = \"x86_64-pc-linux-gnu\"\n\n")
	case .Wasm32: strings.write_string(&out, "target triple = \"wasm32-unknown-wasip1\"\n\n")
	}
	if data != nil do ll_data(w, &out, data)
	strings.write_string(&out, strings.to_string(w.head))
	// In an order of names, which a map hasn't got.
	intrinsics := make([dynamic]string, 0, len(w.intrinsics))
	for _, declaration in w.intrinsics do append(&intrinsics, declaration)
	slice.sort(intrinsics[:])
	for declaration in intrinsics do fmt.sbprintf(&out, "%s\n", declaration)
	strings.write_string(&out, strings.to_string(functions))
	// wasi-libc's start calls C's `main` by this name, with C's types.
	if target == .Wasm32 && "main" in w.defined {
		fmt.sbprintf(&out, "\ndefine i32 @__main_argc_argv(i32 %%c, ptr %%v) {{\n  %%w = zext i32 %%c to i64\n  %%p = ptrtoint ptr %%v to i64\n  %%r = call i64 @lab_main_words(i64 %%w, i64 %%p)\n  %%t = trunc i64 %%r to i32\n  ret i32 %%t\n}}\n")
	}
	if target == .X86_64 do strings.write_string(&out, "\nattributes #0 = { \"probe-stack\"=\"inline-asm\" }\n")
	return strings.to_string(out)
}

// The data for wasm32. An object of the program's keeps the host's 64-bit shape, with an address in the low half of a word whose high
// half is 0, as the code reads them by the word: the header is C's, 12 bytes on wasm32, and 4 more that nothing reads. The table of
// shared types is C's own (SlShareType), as the runtime reads it. A name the data refers to that nothing here defines is declared as
// what it is: one of C's functions (Lab_LL.c_params), or C's data.
@(private = "file")
ll_data :: proc(w: ^Lab_LL, b: ^strings.Builder, data: ^Lab_LL_Data) {
	extern :: proc(w: ^Lab_LL, b: ^strings.Builder, name: string) {
		if name == "" || name in w.defined || name in w.data || name in w.declared do return
		w.declared[name] = true
		if c, known := w.c_params[name]; known do fmt.sbprintf(b, "declare %s %s(%s)\n", ll_c_result(c.result), ll_name(name), strings.join(c.params, ", "))
		else do fmt.sbprintf(b, "%s = external global i8\n", ll_name(name))
	}
	for d, i in data.literals {
		fmt.sbprintf(b, "@.lit.%d.bytes = private unnamed_addr constant [%d x i8] ", i, len(d.bytes) + 1)
		ll_bytes(b, string(d.bytes))
		// As this machine's literals are (lab_adapter_object): the symbol is a word that points to the immortal SlString after it, which
		// is what data that holds the string refers to, at the symbol and 8. In data, not constant, as there: the runtime may mark it.
		fmt.sbprintf(b, "\n%s = global <{{ ptr, i32, {{ i32, i16, i16, ptr, i32, i64, ptr, i32 }} }> <{{ ptr getelementptr (i8, ptr %s, i64 8), i32 0, {{ i32, i16, i16, ptr, i32, i64, ptr, i32 }} {{ i32 1, i16 2, i16 0, ptr null, i32 0, i64 %d, ptr @.lit.%d.bytes, i32 0 } }>, align 8\n", ll_name(d.symbol), ll_name(d.symbol), len(d.bytes), i)
	}
	for u in data.units {
		fmt.sbprintf(b, "%s = constant {{ i32, i16, i16, ptr, i32, i64 }} {{ i32 1, i16 2, i16 0, ptr null, i32 0, i64 %d }, align 8\n", ll_name(u.name), u.tag)
	}
	if len(data.shares) > 0 {
		for row in data.shares {
			extern(w, b, row.drop)
			extern(w, b, row.trace)
		}
		fmt.sbprintf(b, "@sl_share_types = hidden constant [%d x {{ ptr, ptr, ptr }] [", len(data.shares))
		for row, i in data.shares {
			if i > 0 do strings.write_string(b, ", ")
			refuse := row.refuse != "" ? fmt.aprintf("@.refuse.%d", i) : "null"
			fmt.sbprintf(b, "{{ ptr, ptr, ptr } {{ ptr %s, ptr %s, ptr %s }", row.drop == "" ? "null" : ll_name(row.drop), row.trace == "" ? "null" : ll_name(row.trace), refuse)
		}
		strings.write_string(b, "]\n")
		for row, i in data.shares do if row.refuse != "" {
			fmt.sbprintf(b, "@.refuse.%d = private constant [%d x i8] ", i, len(row.refuse) + 1)
			ll_bytes(b, row.refuse)
			strings.write_byte(b, '\n')
		}
	}
	if len(data.slots) > 0 do strings.write_string(b, "@.empty = private constant [1 x i8] zeroinitializer\n")
	for d in data.slots {
		// The cycle collector's table is C's own (SlCycleType): a drop, a trace and a name, and whether it's a root, in 16 bytes, where
		// lab_ir_trace_data lays it out in 32 for this machine.
		if d.name == "sl_cycle_types" {
			rows := len(d.bytes) / 32
			fmt.sbprintf(b, "%s = constant [%d x {{ ptr, ptr, ptr, i8 }] [", ll_name(d.name), rows)
			for i in 0 ..< rows {
				ref :: proc(d: Lab_Datum, at: int) -> string {
					for r in d.refs do if r.at == at do return r.name == "" ? "null" : ll_name(r.name)
					return "null"
				}
				for r in d.refs do if r.at == i * 32 || r.at == i * 32 + 8 || r.at == i * 32 + 16 do extern(w, b, r.name)
				fmt.sbprintf(b, "%s{{ ptr, ptr, ptr, i8 } {{ ptr %s, ptr %s, ptr %s, i8 %d }", i > 0 ? ", " : "", ref(d, i * 32), ref(d, i * 32 + 8), ref(d, i * 32 + 16), d.bytes[i * 32 + 24])
			}
			strings.write_string(b, "]\n")
			continue
		}
		for r in d.refs do extern(w, b, r.name)
		types, values := strings.builder_make(), strings.builder_make()
		piece :: proc(types, values: ^strings.Builder, type, value: string) {
			if strings.builder_len(types^) > 0 {
				strings.write_string(types, ", ")
				strings.write_string(values, ", ")
			}
			strings.write_string(types, type)
			fmt.sbprintf(values, "%s %s", type, value)
		}
		at := 0
		refs := slice.clone(d.refs[:], context.temp_allocator) // in whichever order the datum was filled in
		slice.sort_by(refs, proc(a, b: Lab_Datum_Ref) -> bool {return a.at < b.at})
		for r in refs {
			if r.at > at do piece(&types, &values, fmt.aprintf("[%d x i8]", r.at - at), ll_byte_array(d.bytes[at:r.at]))
			target := r.name == "" ? "@.empty" : ll_name(r.name)
			piece(&types, &values, "ptr", fmt.aprintf("getelementptr (i8, ptr %s, i64 %d)", target, r.add))
			piece(&types, &values, "i32", "0")
			at = r.at + 8
		}
		if at < len(d.bytes) do piece(&types, &values, fmt.aprintf("[%d x i8]", len(d.bytes) - at), ll_byte_array(d.bytes[at:]))
		fmt.sbprintf(b, "%s = %s <{{ %s }> <{{ %s }>, align 16\n", ll_name(d.name), d.fixed ? "constant" : "global", strings.to_string(types), strings.to_string(values))
	}
}

@(private = "file")
ll_byte_array :: proc(bytes: []u8) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '[')
	for x, i in bytes {
		if i > 0 do strings.write_string(&b, ", ")
		fmt.sbprintf(&b, "i8 %d", x)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}
