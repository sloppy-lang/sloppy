package codegen

import "core:fmt"
import "core:os"
import "core:strings"
import "../../opt"
import "../elf"

// The short path for a debug build. It reads the packed module directly,
// once for the frame and once to emit, in the order the compiler gave it.
//
// A place is a register or a word of the stack, by number: the BANK general
// registers, as many vector registers, and the words that hold what this
// function passes in memory, what it's passed there, and its own values.
// The general register 0 takes what each instruction gives. A constant can
// have a place without a word of the stack, for a writer that makes each
// where it's used: CONSTANT plus the number of its instruction.
CONSTANT :: u32(1)<<31

Frame :: struct {
	last, ends: [dynamic]int,
	target: [dynamic]bool,
	home: [dynamic]u32, // 0 for a value that goes straight to the next instruction
	room: [dynamic]i32,
	param: [opt.LAB_MAX_PARAMS]u32,
	positions: [dynamic]int,
	jumps: [dynamic]Debug_Jump,
}

Debug_Jump :: struct {
	at: int, // where the distance goes, or the instruction that has it
	target: u32,
}

// Where a signature's parameters are.
Places :: struct {
	at: [opt.LAB_MAX_PARAMS]u32,
	floats, words: u32, // how many are in vector registers, and how many in memory
}

// Only forward to a consumer whose first action would be to load this
// value into register 0. Nobody else can enter at that instruction.
forward :: #force_inline proc(f: ^opt.Lab_Fn, frame: ^Frame, i: int, $takes: proc(next: ^opt.Lab_Inst, i: int) -> bool) -> bool {
	if frame.last[i] != i+1 || frame.target[i+1] || f.code[i].op == .Slot || f.code[i].op == .Payload do return false
	return takes(&f.code[i+1], i)
}

BRANCHES :: bit_set[opt.Lab_Opcode]{.Jump, .When, .Unless, .Guard, .Byte_At, .Add, .Sub, .Mul}

debug_frame :: proc(frame: ^Frame, f: ^opt.Lab_Fn, params: ^Places, $BANK: u32, $CONSTANTS: bool, $places: proc(sig: ^opt.Lab_Sig, entry: bool) -> Places,
                    $takes: proc(next: ^opt.Lab_Inst, i: int) -> bool) -> (size: u32, problem: opt.Problem) {
	LOCAL :: 2*BANK + 2*opt.LAB_MAX_PARAMS
	code := f.code
	fit(&frame.last, len(code))
	fit(&frame.target, len(code))
	for &t in frame.target do t = false
	read :: #force_inline proc(code: []opt.Lab_Inst, last: []int, i: int, v: u16) -> opt.Problem {
		if int(v) >= i || code[v].kind == .Void do return "invalid native operand"
		last[v] = i
		return nil
	}
	outgoing, rooms := 0, false
	last := frame.last[:]
	for &inst, i in code {
		// What doesn't branch has 0 there, and a loop can start at 0.
		if (inst.target != 0 || inst.op in BRANCHES) && int(inst.target) < len(code) do frame.target[inst.target] = true
		last[i] = i
		#partial switch inst.op {
		case .Room: rooms = true
		case .Literal, .Symbol:
			if !opt.lab_named(inst.text[0]) do return 0, "missing symbol name"
		case .Text:
			if inst.text[0] == nil do return 0, "missing text"
		case .Store, .Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Add, .Sub, .Mul, .Write, .Offset, .And, .Pair, .Or, .Xor,
		     .Shl, .Shr, .Sar, .Wmul, .Ult, .Ule, .Div, .Udiv, .Rem, .Urem, .Float, .Swap, .Cas:
			if inst.op == .Cas do read(code, last, i, inst.few[1]) or_return
			read(code, last, i, inst.b) or_return
			fallthrough
		case .Slot, .Load, .When, .Unless, .Some, .Read, .At, .Extend, .Convert:
			read(code, last, i, inst.a) or_return
		case .Return:
			if f.sig.result != .Void do read(code, last, i, inst.a) or_return
		case .Call_Ptr, .Call, .Guard, .Byte_At, .Panic:
			if inst.op == .Call_Ptr do read(code, last, i, inst.a) or_return
			sig := inst.callee
			if !opt.lab_has_signature(&inst) do return 0, "invalid call signature"
			if sig.count > 0 do outgoing = max(outgoing, int(places(sig, false).words))
			for kind, j in sig.params[:sig.count] {
				if kind == .Addr do continue
				if inst.args == nil do return 0, "missing call arguments"
				read(code, last, i, inst.args[j]) or_return
			}
		case .Jump:
			// Extend every interval crossing the loop header to this
			// backedge. An enclosing loop sees these extensions too.
			if int(inst.target) < i {
				for &end in last[:inst.target] do if end >= int(inst.target) do end = i
			}
		case .Payload:
			if int(inst.a) >= i || code[inst.a].callee == nil do return 0, "invalid payload"
		}
	}
	// Entry spills the general registers, then the vector registers. A
	// parameter passed in memory already has a home there.
	spills := int(f.sig.count)-int(params.words)
	regs := u32(LOCAL)
	for at, j in params.at[:f.sig.count] {
		if at < BANK {
			frame.param[j] = regs
			regs += 1
		} else if at < 2*BANK {
			frame.param[j] = LOCAL+u32(spills)-params.floats+(at-BANK)
		} else {
			frame.param[j] = at
		}
	}
	fit(&frame.home, len(code))
	clear(&frame.ends)
	for &inst, i in code {
		if inst.op == .Arg {
			if inst.a >= u16(f.sig.count) do return 0, "invalid argument index"
			if f.sig.params[inst.a] != .Bool {
				frame.home[i] = frame.param[inst.a]
				continue
			}
		}
		if inst.kind == .Void do continue
		when CONSTANTS do if inst.op == .Const {
			frame.home[i] = CONSTANT+u32(i)
			continue
		}
		if forward(f, frame, i, takes) {
			frame.home[i] = 0
			continue
		}
		// The first free slot, with both ends of an interval included.
		ends := frame.ends[:]
		slot := 0
		for slot < len(ends) && ends[slot] >= i do slot += 1
		if slot == len(ends) do append(&frame.ends, last[i])
		else do ends[slot] = last[i]
		frame.home[i] = LOCAL+u32(spills+slot)
	}
	words := spills+len(frame.ends)
	if rooms {
		fit(&frame.room, len(code))
		for &inst, i in code {
			if inst.op != .Room do continue
			if inst.value <= 0 || inst.value > 1<<20 do return 0, "invalid room"
			words += (int(inst.value)+7)/8
			if words > int(max(i32))/8 do return 0, "native frame too large"
			frame.room[i] = -8*i32(words)
		}
	}
	// Keep the stack pointer aligned and fixed, with space at it for the
	// widest call.
	bytes := (words+outgoing+1)/2*16
	if bytes > int(max(i32)) do return 0, "native frame too large"
	return u32(bytes), nil
}

// What refers to a name or a string, by the name or the string itself.
// join_debug finds the symbol or the offset in .rodata when the functions
// before this one are all written.
Debug_Ref :: struct {
	name: cstring,
	at: int,
	kind: u32,
	addend: i8,
	weak, thread: bool, // thread is for a symbol that each thread has its own of
	text: u8, // for a string, one plus which of the two lists in join_debug it's in
}

Debug_Run :: struct {
	arena: opt.Arena,
	machine: ^Machine,
	functions: []opt.Lab_Fn,
	symbols: []elf.Symbol,
	written: []Written,
	lines: []Lines,
	o: Object,
	rows: [dynamic]Row,
	line: u32, // the last row's
	refs: [dynamic]Debug_Ref,
}

// A function starts with a row for its prologue, and after it another.
first_row :: proc(run: ^Debug_Run, f: ^opt.Lab_Fn) {
	run.line = 0
	if run.lines == nil do return
	if f.lines != nil {
		for line in f.lines[:len(f.code)] {
			run.line = line
			if line != 0 do break
		}
	}
	append(&run.rows, Row{0, run.line})
}

// The instruction i of the function at start is next. It gets a row if its
// line is another one.
next_row :: #force_inline proc(run: ^Debug_Run, f: ^opt.Lab_Fn, start, i: int) {
	if run.lines == nil || f.lines == nil || f.lines[i] == 0 || f.lines[i] == run.line do return
	run.line = f.lines[i]
	last := &run.rows[len(run.rows)-1]
	here := u32(len(run.o.text)-start)
	if last.offset == here do last.line = run.line
	else do append(&run.rows, Row{here, run.line})
}

// Whether a function is a wrapper that can jump, without a frame: it passes
// its arguments on in their original registers, of which there are so many,
// followed only by constants and addresses.
passes_on :: proc(f: ^opt.Lab_Fn, registers: int) -> bool {
	argc, at := int(f.sig.count), len(f.code)-2
	if argc > registers || at < argc || at > argc+registers do return false
	call, done := &f.code[at], &f.code[at+1]
	if call.op != .Call || done.op != .Return || call.value != 0 || !opt.lab_has_signature(call) do return false
	callee := call.callee
	if int(callee.count) < argc || int(callee.count) > registers || callee.result != f.sig.result do return false
	if callee.result != .Void {
		if callee.result != .I64 && callee.result != .Obj && callee.result != .Str || int(done.a) != at do return false
	}
	if callee.count != 0 && call.args == nil do return false
	target := string(callee.name)
	if strings.has_prefix(target, "lab_ref_") || strings.has_prefix(target, "lab_result_") do return false
	for kind, i in f.sig.params[:argc] {
		if kind == .Bool || kind >= .F64 || f.code[i].op != .Arg || int(f.code[i].a) != i || int(call.args[i]) != i do return false
	}
	for &inst in f.code[argc:at] {
		if inst.op != .Const && (inst.op != .Symbol || inst.value != 0 || !opt.lab_named(inst.text[0])) do return false
	}
	for kind, j in callee.params[:callee.count] {
		if kind >= .Addr || j >= argc && (int(call.args[j]) < argc || int(call.args[j]) >= at) do return false
	}
	return true
}

// Shortcuts for reserved calls after verification: what they make of their
// only argument. Get and cast still need the runtime's retain; some
// transfers ownership.
Shortcut :: enum {
	None, // it has to be called
	Null, // 0, without an argument
	Present, // whether it isn't 0
	Itself,
	Is_Ok, // whether the byte after the 16 bytes an object starts with is 0
	Is_Err, // or 1
	Value, // the word after those 24
}

shortcut :: proc(f: ^opt.Lab_Fn, call: ^opt.Lab_Inst) -> Shortcut {
	sig := call.callee
	if call.op != .Call || call.kind != sig.result || sig.name == nil || (^u8)(sig.name)^ != 'l' do return .None
	if sig.count == 0 do return call.kind == .Obj && sig.name == "lab_ref_none" ? .Null : .None
	if sig.count != 1 || call.kind == .Void || sig.params[0] == .Addr || f.code[call.args[0]].kind != sig.params[0] do return .None
	name := string(sig.name)
	#partial switch sig.params[0] {
	case .Str:
		if call.kind == .Obj && name == "lab_ref_some_str" do return .Itself
	case .Obj:
		#partial switch call.kind {
		case .Obj: if name == "lab_ref_some_obj" do return .Itself
		case .I64: if name == "lab_result_get_i64" do return .Value
		case .Bool: switch name {
			case "lab_ref_present": return .Present
			case "lab_result_is_ok": return .Is_Ok
			case "lab_result_is_err": return .Is_Err
			}
		}
	}
	return .None
}

debug_run :: proc(run: ^Debug_Run) -> opt.Problem {
	caller := context.allocator
	context.allocator = opt.arena_allocator(&run.arena)
	frame: Frame
	code := 0
	for &f in run.functions do code += len(f.code)
	non_zero_reserve(&run.o.text, 64*len(run.functions) + 20*code)
	// A runtime call and its guard each refer to a symbol. Reserve for
	// these up front: growing an array in the arena keeps all the copies.
	non_zero_reserve(&run.refs, code/2 + len(run.functions)*4)
	non_zero_reserve(&run.o.rets, 2*len(run.functions))
	if run.lines != nil do non_zero_reserve(&run.rows, 2*len(run.functions) + code/8)
	for &f, i in run.functions {
		start, row := len(run.o.text), len(run.rows)
		run.written[i].rets = len(run.o.rets)
		if why, failed := run.machine.debug_function(run, &frame, &f, i).?; failed {
			context.allocator = caller
			return fmt.aprintf("%s: %s", f.sig.name, why)
		}
		if len(run.lines) != 0 do run.lines[i] = {f.file, f.name, run.rows[row:]}
		run.symbols[i].value = u64le(start)
		run.symbols[i].size = u64le(len(run.o.text)-start)
	}
	return nil
}

// Keep the last four misses in insertion order. Consecutive checks often
// have the same source location; overflow diagnostics repeat across functions.
Recent :: struct {
	value: [4]string,
	at: [4]int,
	count: int,
}

debug_string :: proc(o: ^Object, recent: ^Recent, value: string) -> int {
	for i in 0 ..< min(4, recent.count) do if recent.value[i] == value do return recent.at[i]
	i := recent.count % 4
	recent.count += 1
	recent.value[i] = value
	recent.at[i] = int(elf.add_string(&o.rodata, value))
	return recent.at[i]
}

// Each thread writes consecutive functions. Assign external names and
// place strings in program order so worker count never changes an object.
join_debug :: proc(o: ^Object, runs: []Debug_Run) {
	code, refs, rets := 0, 0, 0
	for &run in runs {
		code += len(run.o.text)
		refs += len(run.refs)
		rets += len(run.o.rets)
	}
	if len(runs) > 1 {
		non_zero_reserve(&o.text, code)
		non_zero_reserve(&o.rets, rets)
	}
	non_zero_reserve(&o.references, refs)
	// Finish the slices into o.symbols before interning external names
	// can move the array.
	base := 0
	for &run in runs {
		for &sym in run.symbols {
			sym.info, sym.section = 0x12, TEXT
			sym.value += u64le(base)
		}
		base += len(run.o.text)
	}
	recent: [2]Recent
	// As in opt.find_name, repeated calls usually have the very same
	// pointer. Names and signatures live until the module is written.
	known: [256]struct {name: rawptr, symbol: u32}
	for &run in runs {
		base := len(o.text)
		for &w in run.written do w.rets += len(o.rets)
		for r in run.refs {
			at := u64le(base+r.at)
			if r.text != 0 {
				offset := debug_string(o, &recent[r.text-1], string(r.name))
				append(&o.places, elf.Rela{at, u32le(r.kind), 1, i64le(offset+int(r.addend))})
				continue
			}
			key := uintptr(rawptr(r.name))
			entry := &known[(key ~ key >> 10) % len(known)]
			if entry.name != rawptr(r.name) {
				// A later call with the same name must still upgrade a weak reference.
				entry^ = {r.weak ? nil : rawptr(r.name), symbol(o, string(r.name), r.weak)}
			}
			s := entry.symbol
			if r.thread do o.symbols[s].info = 0x16
			append(&o.references, elf.Rela{at, u32le(r.kind), u32le(s), i64le(r.addend)})
		}
		if len(runs) == 1 {
			o.text, o.rets = run.o.text, run.o.rets
		} else {
			append(&o.text, ..run.o.text[:])
			append(&o.rets, ..run.o.rets[:])
		}
	}
}

write_debug :: proc(machine: ^Machine, functions: []opt.Lab_Fn, path: cstring) -> opt.Problem {
	o: Object
	count, code := len(functions), 0
	for &f in functions {
		if f.file != nil && f.lines != nil && o.lines == nil do o.lines = make([]Lines, count)
		code += len(f.code)
	}
	begin_object(&o, machine, count)
	for &f, i in functions {
		if int(symbol(&o, string(f.sig.name))) != o.first+i do return "duplicate function symbol"
	}
	resize(&o.written, count)
	threads := 1
	if code >= 40000 && count >= 64 do threads = clamp(os.get_processor_core_count(), 1, min(8, code/20000))
	runs := make([]Debug_Run, threads)
	defer for &run in runs do opt.arena_clear(&run.arena)
	from, to, done := 0, 0, 0
	for &run, k in runs {
		for to < count && done*threads < (code+8*count)*(k+1) {
			done += len(functions[to].code)+8
			to += 1
		}
		run.machine = machine
		run.functions = functions[from:to]
		run.symbols = o.symbols[o.first+from:o.first+to]
		run.written = o.written[from:to]
		if o.lines != nil do run.lines = o.lines[from:to]
		from = to
	}
	if threads == 1 {
		debug_run(&runs[0]) or_return
	} else {
		opt.each(threads, threads, &runs, proc(runs: ^[]Debug_Run, i, thread: int) -> opt.Problem {
			return debug_run(&runs^[i])
		}) or_return
	}
	join_debug(&o, runs)
	return write_object(&o, path)
}
