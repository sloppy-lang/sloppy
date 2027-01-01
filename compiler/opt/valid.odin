package opt

import "core:fmt"
import "core:slice"
import "core:strings"

// Whether a module's function is one that the compiler makes, or that a writer can take.

Valid_Rules :: struct {
	// Only what the compiler makes today, and not all that lab.odin has: no Swap, Cas, At, Ule or weak symbol, and no result that starts with a float.
	today:   bool,
	// It's not the compiler's but what a pass wrote of one, which the compiler's verifier never sees. There an Arg can be anywhere, a number can be extended by
	// something else than an Extend, a word can be an address, also one of which the low bytes are written or that's returned as a float, a Bool can be taken
	// for a word, an overflow can go to anything, and what cleans up after a failure can be the same code as something else, with loops in it.
	written: bool,
}

invalid :: proc {
	invalid_function,
	invalid_module,
}

// What the compiler's verifiers would say is wrong with a function, or nil: lab_verify_memory in src/backend_lab_memory.odin holds the functions made from
// layouts to its rules, and lab_verify_op in src/backend_lab_verify_ops.odin those made from what's written, which have a Guard, a Panic or an Unwind. Only
// what's still to be seen of it in a Lab_Fn is checked: not who owns an object, or which calls can start unwinding.
invalid_function :: proc(f: ^Lab_Fn, rules := Valid_Rules{}) -> Problem {
	v := Valid{f = f, rules = rules, words = (len(f.code) + 63) / 64}
	look(&v)
	return v.why == "" ? nil : v.why
}

// The same for each function, and that no two have a name.
invalid_module :: proc(module: ^Lab_Module, rules := Valid_Rules{}) -> Problem {
	if module.version != LAB_VERSION || module.inst_size != size_of(Lab_Inst) do return "a module of another version"
	names := make(map[string]bool)
	for &f in module.functions {
		invalid_function(&f, rules) or_return
		if string(f.sig.name) in names do return strings.concatenate({"two functions called ", string(f.sig.name)})
		names[string(f.sig.name)] = true
	}
	return nil
}

// How many low bytes of what an instruction makes are anything: 1, 2 or 4 for a narrow operation, and 0 for the whole word.
low_bytes_made :: proc(ins: ^Lab_Inst) -> u16 {
	#partial switch ins.op {
	case .Offset: if ins.kind != .I64 do return 0
	case .Wmul, .And, .Or, .Xor, .Shl:
	case: return 0
	}
	return is_narrow(ins.few[0]) ? ins.few[0] : 0
}

@(private = "file")
Valid :: struct {
	f:          ^Lab_Fn,
	rules:      Valid_Rules,
	words:      int, // how many have a bit for each instruction
	lowered:    bool, // it's made from what's written, and not from a layout
	pc:         int,
	// For each instruction what's made on every way to it, whether a panic or something else is being cleaned up after there, and which slots of strings and
	// objects are full.
	live, full: []u64,
	known:      []bool,
	failed:     []bool,
	why:        string, // the first thing that's wrong, or ""
}

@(private = "file")
is_narrow :: proc(bytes: u16) -> bool {
	return bytes == 1 || bytes == 2 || bytes == 4
}

@(private = "file")
is_width :: proc(bytes: u16) -> bool {
	return is_narrow(bytes) || bytes == 8
}

@(private = "file")
is_reference :: proc(kind: Lab_Kind) -> bool {
	return kind == .Str || kind == .Obj
}

@(private = "file")
is_scalar :: proc(kind: Lab_Kind) -> bool {
	return kind == .I64 || kind == .Bool || is_reference(kind)
}

// Keeps what's wrong, if it's the first thing that is. It gives false, which is what whoever asked goes on with.
@(private = "file")
fail :: proc(v: ^Valid, what: string, args: ..any) -> bool {
	if v.why != "" do return false
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s:%d: ", v.f.sig.name == nil ? "?" : v.f.sig.name, v.pc)
	fmt.sbprintf(&b, what, ..args)
	if v.pc < len(v.f.code) do fmt.sbprintf(&b, " in `%s`", show(v.f, v.pc))
	v.why = strings.to_string(b)
	return false
}

// The same where nothing more can be said.
@(private = "file")
is_right :: proc(v: ^Valid, good: bool) -> bool {
	return good && v.why == "" ? true : fail(v, "something in it can't be")
}

@(private = "file")
row :: proc(v: ^Valid, of: []u64, i: int) -> []u64 {
	return of[v.words * i:][:v.words]
}

@(private = "file")
has_bit :: proc(bits: []u64, id: u16) -> bool {
	return bits[id / 64] >> (id % 64) & 1 != 0
}

@(private = "file")
is_made :: proc(v: ^Valid, id: u16) -> bool {
	return (int(id) < len(v.f.code) && has_bit(row(v, v.live, v.pc), id)) || fail(v, "%%%d isn't made on every way here", id)
}

@(private = "file")
is_whole :: proc(v: ^Valid, id: u16) -> bool {
	return is_made(v, id) && (low_bytes_made(&v.f.code[id]) == 0 || fail(v, "%%%d has only its low bytes", id))
}

// A value of a kind. An address is a word too in what a pass wrote.
@(private = "file")
is_of :: proc(v: ^Valid, id: u16, kind: Lab_Kind) -> bool {
	if !is_whole(v, id) do return false
	is := v.f.code[id].kind
	if is == kind || (v.rules.written && is != .Slot && is != .Void && is != .Bool && kind != .Bool && kind != .Slot) do return true
	return fail(v, "%%%d is %s and not %s", id, lab_kind_name(is), lab_kind_name(kind))
}

// A word of which these low bytes are taken.
@(private = "file")
has_low :: proc(v: ^Valid, id, bytes: u16) -> bool {
	if !is_made(v, id) do return false
	ins := &v.f.code[id]
	are := low_bytes_made(ins)
	word := ins.kind == .I64 || (v.rules.written && is_scalar(ins.kind))
	return (word && (are == 0 || bytes <= are)) || fail(v, "%%%d hasn't so many bytes", id)
}

@(private = "file")
is_extended :: proc(v: ^Valid, id, bytes: u16, sign: bool) -> bool {
	if !is_of(v, id, .I64) do return false
	by := &v.f.code[id]
	return v.rules.written || (by.op == .Extend && by.few[0] == bytes && (by.value == 1) == sign) || fail(v, "%%%d isn't extended like that", id)
}

@(private = "file")
are_of :: proc(v: ^Valid, ins: ^Lab_Inst, kind: Lab_Kind) -> bool {
	return is_of(v, ins.a, kind) && is_of(v, ins.b, kind)
}

// It goes on to this one. `made_too` is where that's the next, and has what this one makes.
@(private = "file")
goes_on :: proc(v: ^Valid, to: int, made_too, failing: bool) -> bool {
	code, pc := v.f.code, v.pc
	if to >= len(code) do return fail(v, "it goes past the end")
	if code[to].op == .Payload && to != pc + 1 do return fail(v, "it goes between a call and its second word")
	from, into := row(v, v.live, pc), row(v, v.live, to)
	from_full, into_full := row(v, v.full, pc), row(v, v.full, to)
	if to <= pc {
		if code[to].op != .Loop || code[pc].op != .Jump do return fail(v, "it goes back, and not from a JUMP to a LOOP")
		if failing && !v.rules.written do return fail(v, "it goes back while it's cleaning up")
		for bits, i in into do if bits &~ from[i] != 0 do return fail(v, "a value is lost around a loop")
	} else if !v.known[to] {
		copy(into, from)
		copy(into_full, from_full)
		v.failed[to], v.known[to] = failing, true
	} else {
		for &bits, i in into do bits &= from[i]
		if made_too do into[pc / 64] &~= u64(1) << uint(pc % 64) // `look` puts it back where every way has it
	}
	if v.failed[to] != failing && !v.rules.written do return fail(v, "two ways meet, and one of them is cleaning up")
	if !slice.equal(from_full, into_full) do return fail(v, "two ways meet with different slots full")
	return true
}

@(private = "file")
is_signature :: proc(v: ^Valid, sig: ^Lab_Sig, own: bool) -> bool {
	if sig.name == nil || (own && sig.name == "") || sig.count > LAB_MAX_PARAMS do return fail(v, "a signature that can't be")
	for kind, i in sig.params[:sig.count] {
		if is_scalar(kind) || kind == .F64 || kind == .Stack || kind == .Sret do continue
		if kind != .Addr || own || i > 1 || (i == 1 && sig.params[0] != .Addr) do return fail(v, "a parameter that can't be")
	}
	#partial switch sig.result {
	case .Slot, .Addr, .Stack, .Sret: return fail(v, "a result that can't be")
	case .F64_I64, .F64_F64: if own && v.rules.today do return fail(v, "a result the compiler doesn't make")
	}
	return true
}

// The kind of what a call makes.
@(private = "file")
look_at_call :: proc(v: ^Valid, ins: ^Lab_Inst) -> (made: Lab_Kind, good: bool) {
	if ins.callee == nil || (ins.args == nil && ins.callee.count > 0) do return .Void, fail(v, "it has no signature")
	sig := ins.callee
	has_name := sig.name != nil && sig.name != ""
	if has_name == (ins.op == .Call_Ptr) do return .Void, fail(v, "its name")
	if sig.count > LAB_MAX_PARAMS || (sig.name != nil && !is_signature(v, sig, false)) do return .Void, fail(v, "a signature that can't be")
	for kind, i in sig.params[:sig.count] {
		if kind == .Addr {
			if i > 1 || ins.text[i] == nil do return .Void, fail(v, "a text that isn't there")
			continue
		}
		id := ins.args[i]
		if !is_whole(v, id) do return
		// An object can be given for a string and so on, as `lab_release` takes either.
		fits: bool
		#partial switch kind {
		case .Str, .Obj, .Sret: fits = is_reference(v.f.code[id].kind) || (v.rules.written && v.f.code[id].kind == .I64)
		case .F64, .Stack: fits = is_of(v, id, .I64)
		case: fits = is_of(v, id, kind)
		}
		if !fits do return .Void, fail(v, "an argument of another kind")
	}
	if ins.value < 0 || ins.value > 1 + i64(sig.count) do return .Void, fail(v, "where its `...` is")
	two := two_words(sig.result)
	if two && (v.pc + 1 >= len(v.f.code) || v.f.code[v.pc + 1].op != .Payload) do return .Void, fail(v, "nothing takes its second word")
	return two || sig.result == .F64 ? .I64 : sig.result, true
}

// What an instruction makes, if it's right. `falls` is whether the next one comes after it.
@(private = "file")
look_at_one :: proc(v: ^Valid, ins: ^Lab_Inst) -> (made: Lab_Kind, falls, good: bool) {
	f, rules, pc := v.f, v.rules, v.pc
	code := f.code
	few := ins.few[0]
	lowest: i64 = rules.written ? i64(min(i32)) : 0 // that a Read's or a Write's value can be
	// While something's cleaned up after, nothing else is done. What comes after it can be a Return too, of 0, which only a pass makes of an Unwind.
	if v.failed[pc] && !rules.written {
		#partial switch ins.op {
		case .Panic, .Load, .Jump, .Unwind:
		case .Call: if ins.callee != nil && ins.callee.result != .Void do return .Void, true, fail(v, "a call for its result while cleaning up")
		case .Const, .Return, .Pair: if rules.today do return .Void, true, fail(v, "something else than cleaning up")
		case: return .Void, true, fail(v, "something else than cleaning up")
		}
	}
	falls = true
	#partial switch ins.op {
	case .Arg:
		if int(ins.a) >= int(f.sig.count) || (!rules.written && !v.lowered && int(ins.a) != pc) do return .Void, true, fail(v, "an argument that isn't there")
		kind := f.sig.params[ins.a]
		if rules.written && kind != .Bool && ins.kind != .Bool && ins.kind != .Slot do return ins.kind, true, true
		as_word := ins.kind == .I64 && (kind == .F64 || kind == .Stack)
		return ins.kind, true, is_right(v, kind == ins.kind || as_word || (ins.kind == .Obj && kind == .Sret))
	case .Const:
		zero := (is_reference(ins.kind) || ins.kind == .Bool) && ins.value == 0
		return ins.kind, true, is_right(v, ins.kind == .I64 || zero || (ins.kind == .Bool && ins.value == 1))
	case .Literal: return ins.kind, true, is_right(v, is_reference(ins.kind) && ins.text[0] != nil)
	case .Text: return ins.kind, true, is_right(v, (ins.kind == .Obj || ins.kind == .I64) && ins.text[0] != nil)
	case .Symbol:
		if rules.today && ins.value == 1 do return .Void, true, fail(v, "a symbol the compiler doesn't make")
		named := ins.text[0] != nil && ins.text[0] != ""
		of_kind := ins.kind == .Obj || (ins.kind == .I64 && (ins.value == 0 || rules.written))
		return ins.kind, true, is_right(v, named && of_kind && ins.value >= 0 && ins.value <= 2)
	case .Room: return .Obj, true, is_right(v, ins.value > 0 && ins.value <= 1 << 20 && ins.value % 8 == 0)
	case .Slot: return .Slot, true, is_right(v, rules.written ? is_whole(v, ins.a) && is_scalar(code[ins.a].kind) : is_of(v, ins.a, .I64))
	case .Load:
		if !is_of(v, ins.a, .Slot) do return
		// A slot has a word, whatever was put there. LLVM's writer would take a Bool from it as one bit that nobody wrote.
		if !is_reference(ins.kind) || rules.written do return ins.kind, true, is_right(v, ins.kind == .I64 || (rules.written && is_reference(ins.kind)))
		// It takes a string or an object out.
		here := row(v, v.full, pc)
		if !has_bit(here, ins.a) do return .Void, true, fail(v, "nothing was put in the slot")
		here[ins.a / 64] &~= u64(1) << (ins.a % 64)
		return ins.kind, true, true
	case .Store:
		if !is_of(v, ins.a, .Slot) || !is_whole(v, ins.b) do return
		kind := code[ins.b].kind
		if !is_reference(kind) || rules.written do return .Void, true, is_right(v, kind == .I64 || (rules.written && is_scalar(kind)))
		first := &code[code[ins.a].a]
		if first.op != .Const || first.value != 0 do return .Void, true, fail(v, "a string or an object goes in a slot that's empty first")
		here := row(v, v.full, pc)
		if has_bit(here, ins.a) do return .Void, true, fail(v, "the slot is full")
		here[ins.a / 64] |= u64(1) << (ins.a % 64)
		return .Void, true, true
	case .Loop, .Defer_Push, .Trap: return .Void, true, true
	case .Jump: return .Void, false, goes_on(v, int(ins.target), false, v.failed[pc])
	case .When, .Unless:
		if !is_of(v, ins.a, .Bool) do return
		// One that takes the place of a Guard goes to where it's cleaned up.
		to := int(ins.target)
		cleans := v.lowered && to < len(code) && to > pc && v.known[to] && v.failed[to]
		return .Void, true, goes_on(v, to, false, cleans || (v.lowered && is_cleanup(v, to)))
	case .Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Ult, .Ule:
		there := int(ins.a) < len(code) && int(ins.b) < len(code)
		if ins.op == .Eq && there && code[ins.a].kind == .Obj && code[ins.b].kind == .Obj {
			return .Bool, true, is_right(v, is_whole(v, ins.a) && is_whole(v, ins.b))
		}
		if rules.today && ins.op == .Ule do return .Void, true, fail(v, "a comparison the compiler doesn't make")
		if rules.written && there && code[ins.a].kind == .Bool && code[ins.b].kind == .Bool {
			return .Bool, true, is_right(v, is_whole(v, ins.a) && is_whole(v, ins.b))
		}
		return .Bool, true, is_right(v, are_of(v, ins, .I64))
	case .Add, .Sub, .Mul:
		if few != 0 && few != 4 do return .Void, true, fail(v, "a checked operation in so many bytes")
		sign := ins.few[1] != 0
		if few == 4 ? !is_extended(v, ins.a, 4, sign) || !is_extended(v, ins.b, 4, sign) : !are_of(v, ins, .I64) do return
		to := int(ins.target)
		panics := to < len(code) && code[to].op == .Panic
		if few == 0 && !panics && !rules.written do return .Void, true, fail(v, "its overflow isn't a panic")
		return .I64, true, goes_on(v, to, false, panics || (rules.written && v.lowered && is_cleanup(v, to)))
	case .And, .Or, .Xor, .Wmul:
		return .I64, true, is_right(v, few == 0 ? are_of(v, ins, .I64) : is_narrow(few) && has_low(v, ins.a, few) && has_low(v, ins.b, few))
	case .Shl: return .I64, true, is_right(v, few == 0 ? are_of(v, ins, .I64) : is_narrow(few) && has_low(v, ins.a, few) && is_of(v, ins.b, .I64))
	case .Shr, .Sar:
		narrow := is_narrow(few) && is_extended(v, ins.a, few, ins.op == .Sar) && is_of(v, ins.b, .I64)
		return .I64, true, is_right(v, few == 0 ? are_of(v, ins, .I64) : narrow)
	case .Div, .Rem:
		sign := ins.few[1] != 0
		narrow := is_narrow(few) && is_extended(v, ins.a, few, sign) && is_extended(v, ins.b, few, sign)
		return .I64, true, is_right(v, few == 0 ? are_of(v, ins, .I64) : narrow)
	case .Udiv, .Urem: return .I64, true, is_right(v, are_of(v, ins, .I64))
	case .Offset:
		if is_narrow(few) && ins.kind == .I64 {
			return .I64, true, is_right(v, has_low(v, ins.a, few) && has_low(v, ins.b, few) && (ins.value == 1 || ins.value == -1))
		}
		taken := few == 0 && (ins.kind == .Obj || ins.kind == .I64) && is_of(v, ins.a, ins.kind) && is_of(v, ins.b, .I64)
		fits := rules.written ? ins.value == i64(i32(ins.value)) : (ins.value > 0 && ins.value <= 1 << 30) || (ins.value == -1 && ins.kind == .I64)
		return ins.kind, true, is_right(v, taken && fits)
	case .At:
		if rules.today do return .Void, true, fail(v, "an operation the compiler doesn't make")
		return ins.kind, true, is_right(v, is_of(v, ins.a, ins.kind) && (ins.kind == .Obj || ins.kind == .I64) && ins.value == i64(i32(ins.value)))
	case .Extend: return .I64, true, is_right(v, is_narrow(few) && has_low(v, ins.a, few) && (ins.value == 0 || ins.value == 1))
	case .Float:
		made = ins.value < 4 ? .I64 : .Bool
		return made, true, is_right(v, are_of(v, ins, .I64) && (few == 4 || few == 8) && ins.value >= 0 && ins.value <= 7)
	case .Convert:
		widths := (ins.value == 0 || few == 4 || few == 8) && (ins.few[1] == 4 || ins.few[1] == 8)
		return .I64, true, is_right(v, is_of(v, ins.a, .I64) && widths && ins.value >= 0 && ins.value <= 2)
	case .Read:
		bytes := ins.kind == .I64 ? is_width(few) : ins.kind == .Bool ? few == 1 : is_reference(ins.kind) && few == 8
		at := ins.value >= lowest && ins.value <= 1 << 30
		return ins.kind, true, is_right(v, is_of(v, ins.a, .Obj) && at && (ins.few[2] == 0 || (ins.few[2] == 1 && few == 8)) && bytes)
	case .Write:
		if !is_of(v, ins.a, .Obj) || int(ins.b) >= len(code) do return
		given := ins.value >= lowest && ins.value <= 1 << 30
		if given {
			kind := code[ins.b].kind
			if kind == .Bool do given = few == 1 && is_whole(v, ins.b)
			else if is_reference(kind) && !rules.written do given = few == 8 && is_whole(v, ins.b)
			else do given = is_width(few) && has_low(v, ins.b, few)
		}
		return .Void, true, is_right(v, given)
	case .Swap, .Cas:
		if rules.today do return .Void, true, fail(v, "an operation the compiler doesn't make")
		taken := is_of(v, ins.a, .Obj) && is_width(few) && has_low(v, ins.b, few)
		return .I64, true, is_right(v, taken && (ins.op == .Cas ? has_low(v, ins.few[1], few) : ins.value == 0 || ins.value == 1))
	case .Call, .Call_Ptr:
		if ins.op == .Call_Ptr && !is_of(v, ins.a, .Obj) do return
		made, good = look_at_call(v, ins)
		return
	case .Payload:
		by := pc > 0 ? &code[pc - 1] : nil
		of_call := by != nil && int(ins.a) == pc - 1 && (by.op == .Call || by.op == .Call_Ptr)
		return .I64, true, is_right(v, of_call && by.callee != nil && two_words(by.callee.result))
	case .Guard:
		before := pc
		// Between a call and its Guard come only its second word, and counting what it gave.
		for before > 0 && (code[before - 1].op == .Payload || (code[before - 1].op == .Call && gives_nothing(&code[before - 1]))) do before -= 1
		after := pc > 0 && (before < pc || code[pc - 1].op == .Call || code[pc - 1].op == .Call_Ptr)
		if (!after && !rules.written) || ins.callee == nil || ins.callee.count > 0 || ins.callee.result != .Bool {
			return .Void, true, fail(v, "a GUARD after no call")
		}
		return .Void, true, goes_on(v, int(ins.target), false, true)
	case .Byte_At:
		to := int(ins.target)
		if !rules.written && to < len(code) && code[to].op == .Panic do return .Void, true, fail(v, "it has panicked already")
		if ins.callee != nil && ins.callee.count == 3 do made, good = look_at_call(v, ins)
		if !good || made != .I64 do return .Void, true, fail(v, "a BYTE_AT that can't be")
		return .I64, true, goes_on(v, to, false, true)
	case .Panic:
		if (v.failed[pc] || rules.written) && ins.callee != nil && ins.callee.count == 2 do made, good = look_at_call(v, ins)
		if !good || made != .Void do return .Void, true, fail(v, "a PANIC where nothing failed")
		return .Void, true, true
	case .Return:
		result := f.sig.result
		if result == .Void do return .Void, false, true
		if !is_whole(v, ins.a) do return
		kind := code[ins.a].kind
		#partial switch result {
		case .F64: good = kind == .I64 || (rules.written && is_reference(kind))
		case .Bool: good = kind == .Bool
		case: good = is_scalar(result) && (kind == result || (kind != .Bool && is_scalar(kind)))
		}
		return .Void, false, is_right(v, good)
	case .Pair:
		if !two_words(f.sig.result) || !is_whole(v, ins.a) || !is_whole(v, ins.b) do return .Void, false, is_right(v, false)
		a, b := code[ins.a].kind, code[ins.b].kind
		return .Void, false, is_right(v, is_scalar(a) && a != .Bool && (rules.written ? is_scalar(b) && b != .Bool : b == .I64))
	case .Some: return .Void, false, is_right(v, f.sig.result == .Optional && is_of(v, ins.a, .I64))
	case .None: return .Void, false, is_right(v, f.sig.result == .Optional)
	case .Unwind:
		// It gives 0, and LLVM's writer can't write one where there's nothing to give, as with an Sret. There a Return does, since whoever called looks at the
		// flag. The compiler never has to: where a function that can fail gives nothing, it has it give an I64.
		if !is_scalar(f.sig.result) && f.sig.result != .Optional do return .Void, false, fail(v, "an UNWIND in a function that gives nothing, or a float")
		if slice.contains(f.sig.params[:f.sig.count], Lab_Kind.Sret) do return .Void, false, fail(v, "an UNWIND in a function that gives a struct")
		return .Void, false, is_right(v, v.failed[pc] || rules.written)
	}
	return .Void, true, fail(v, "no such operation")
}

@(private = "file")
gives_nothing :: proc(ins: ^Lab_Inst) -> bool {
	return ins.callee != nil && ins.callee.result == .Void
}

// Whether a place that's only reached by going there is where something's cleaned up after: what's there first says so, up to its Unwind.
@(private = "file")
is_cleanup :: proc(v: ^Valid, from: int) -> bool {
	code := v.f.code
	at := from
	for steps := 0; at < len(code) && steps < len(code); steps += 1 {
		ins := &code[at]
		#partial switch ins.op {
		case .Unwind, .Panic: return true
		case .Jump:
			if int(ins.target) <= at do return false
			at = int(ins.target)
		case .Load: at += 1
		case .Call:
			if !gives_nothing(ins) do return false
			at += 1
		case: return false
		}
	}
	return false
}

// All of a function, and `why` is what's wrong with it.
@(private = "file")
look :: proc(v: ^Valid) {
	f, count := v.f, len(v.f.code)
	if count == 0 || count + int(f.sig.count) > 16384 {
		v.why = fmt.aprintf("%s: a function of no size, or too large a one", f.sig.name == nil ? "?" : f.sig.name)
		return
	}
	for &ins in f.code do if ins.op == .Guard || ins.op == .Unwind || ins.op == .Panic || ins.op == .Byte_At do v.lowered = true
	v.live, v.full = make([]u64, v.words * count), make([]u64, v.words * count)
	v.known, v.failed = make([]bool, count), make([]bool, count)
	if !is_signature(v, &f.sig, true) do return
	v.known[0] = true
	taken := make([]bool, f.sig.count)
	for &ins, pc in f.code {
		v.pc = pc
		if !v.known[pc] {
			fail(v, "nothing comes here")
			return
		}
		if ins.target != 0 {
			#partial switch ins.op {
			case .Add, .Sub, .Mul, .When, .Unless, .Guard, .Byte_At, .Jump:
			case:
				fail(v, "it goes somewhere")
				return
			}
		}
		made, falls, good := look_at_one(v, &ins)
		if !is_right(v, good) do return
		if made != ins.kind {
			fail(v, "it makes %s", lab_kind_name(made))
			return
		}
		if ins.op == .Arg {
			if taken[ins.a] && !v.rules.written {
				fail(v, "an argument taken twice")
				return
			}
			taken[ins.a] = true
		}
		if !falls do continue
		if pc + 1 >= count {
			fail(v, "it falls off the end")
			return
		}
		fresh := !v.known[pc + 1]
		if !goes_on(v, pc + 1, made != .Void, v.failed[pc]) do return
		if made != .Void && fresh do row(v, v.live, pc + 1)[pc / 64] |= u64(1) << uint(pc % 64)
	}
	v.pc = count
	for is in taken do if v.lowered && !is && !v.rules.written do fail(v, "an argument nobody takes")
}
