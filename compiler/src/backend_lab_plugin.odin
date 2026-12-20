#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

// The Linux x86-64 lab ABI, version 10 (sloppy-dev/spikes/speed-lab/ir/inproc/lab.h).
// Only verified modules cross this boundary. Ownership, layout and defer
// obligations have been checked; the writer needs ordinary ABI calls.
// Version 9 gives each function its source file and each instruction its line,
// and 10 a `-g` build's names their types, from a table of the module's.
LAB_ABI :: 12
Lab_ABI_Kind :: enum u8 {Void, Bool, I64, Str, Obj, Optional, Slot, Addr, F64, Stack, Pair_F64, F64_I64, F64_F64, Sret}
Lab_ABI_Opcode :: enum u8 {
	Arg, Const, Literal, Slot, Load, Store, Loop, Jump,
	Lt, Le, Gt, Ge, Eq, Ne, Add, Sub, Mul,
	When, Unless, Call, Guard, Byte_At, Panic, Defer_Push,
	Return, Some, None, Unwind, Payload,
	Read, Write, Offset, Symbol, Text, Call_Ptr, And, Room, Pair,
	Or, Xor, Shl, Shr, Sar, Wmul, Div, Udiv, Rem, Urem, Ult, Ule, At, Extend, Float, Convert, Trap, Swap, Cas,
	// Only while packing: lab_expand writes these as the operations above.
	Nothing, Read_Kept, Exchange, Indirect,
}

Lab_ABI_Sig :: struct {
	name: cstring,
	result: Lab_ABI_Kind,
	count: u8,
	params: [LAB_MAX_PARAMS]Lab_ABI_Kind,
}

Lab_ABI_Inst :: struct {
	op: Lab_ABI_Opcode,
	kind: Lab_ABI_Kind,
	a, b, target: u16,
	value: i64,
	callee: ^Lab_ABI_Sig,
	text: [2]cstring,
	args: [^]u16, // `few` of this instruction, or a longer list
	few: [12]u16, // keeps the size of Lab_Op, so packing can reuse its memory
}

Lab_ABI_Fn :: struct {
	sig: Lab_ABI_Sig,
	code: []Lab_ABI_Inst,
	file: cstring, // nil, or the source file it was lowered from
	name: cstring, // nil, or what the source calls it, for a debugger
	lines: [^]u32, // nil, or the line of each instruction, 0 for that of the one before
	names: [^]Lab_ABI_Name, // with lines, its parameters and locals that have names in the source
	name_count: uintptr,
}

// A parameter or local, as `Lab_Name`: the instruction whose value it is, or the slot that holds it, and from 10 its type and the
// words after its first.
Lab_ABI_Name :: struct {
	name: cstring,
	value: u16,
	shown: Lab_Shown,
	local: bool,
	line: u32,
	type: u32, // 0, or 1 + its index in Lab_ABI_Module.types
	more_count, gone_count: u16,
	more: [^]u16, // the words after its first
	gone: [^]u16, // the instructions after which it's moved out
	scope_head, scope_last: u16, // the loop it's seen in, when scope_last isn't 0: see lab_name_scope
	_: u32,
}

// A type a debugger is told of, as `Lab_Debug_Type`.
Lab_ABI_Type :: struct {
	name: cstring,
	kind: Lab_Debug_Kind,
	shown: Lab_Shown,
	_: u16,
	size, of, member_count: u32,
	members: [^]Lab_ABI_Member,
}

Lab_ABI_Member :: struct {
	name: cstring,
	type, offset: u32,
}

Lab_ABI_Module :: struct {
	version, inst_size: u32,
	functions: []Lab_ABI_Fn,
	types: []Lab_ABI_Type,
}

when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
	#assert(size_of(Lab_ABI_Sig) == 48 && size_of(Lab_ABI_Inst) == 72 && size_of(Lab_Op) == 72)
	#assert(size_of(Lab_ABI_Fn) == 104 && size_of(Lab_ABI_Name) == 48 && size_of(Lab_ABI_Module) == 40)
	#assert(size_of(Lab_ABI_Type) == 32 && size_of(Lab_ABI_Member) == 16)
}

lab_abi_kind :: proc(kind: Lab_Kind) -> Lab_ABI_Kind {
	switch kind {
	case .Void:         return .Void
	case .Bool:     return .Bool
	case .I64:      return .I64
	case .Str:      return .Str
	case .Obj:      return .Obj
	case .Optional: return .Optional
	case .F64:      return .F64
	case .Stack:    return .Stack
	case .Pair_F64: return .Pair_F64
	case .Sret:     return .Sret
	case .Slot, .Str_Slot, .Obj_Slot: return .Slot
	}
	panic("unknown lab type")
}

lab_abi_sig :: proc(name: string, result: Lab_Kind, params: []Lab_Kind) -> Lab_ABI_Sig {
	sig := Lab_ABI_Sig{strings.clone_to_cstring(name), lab_abi_kind(result), u8(len(params)), {}}
	for param, i in params do sig.params[i] = lab_abi_kind(param)
	return sig
}

@(private = "file")
lab_helpers := struct {
	length, equal, contains, starts, ends, retain, release, guard, byte_at, div, rem, panic: Lab_ABI_Sig,
}{
	{"lab_length", .I64, 1, {0 = .Str}},
	{"sl_string_eq", .Bool, 2, {0 = .Str, 1 = .Str}},
	{"sl_string_contains", .Bool, 2, {0 = .Str, 1 = .Str}},
	{"sl_string_starts_with", .Bool, 2, {0 = .Str, 1 = .Str}},
	{"sl_string_ends_with", .Bool, 2, {0 = .Str, 1 = .Str}},
	{"lab_retain", .Void, 1, {0 = .Obj}},
	{"lab_release", .Void, 1, {0 = .Obj}},
	{"lab_unwound", .Bool, 0, {}},
	{"lab_byte_at", .I64, 3, {0 = .Addr, 1 = .Str, 2 = .I64}},
	{"lab_div", .I64, 3, {0 = .Addr, 1 = .I64, 2 = .I64}},
	{"lab_rem", .I64, 3, {0 = .Addr, 1 = .I64, 2 = .I64}},
	{"lab_panic", .Void, 2, {0 = .Addr, 1 = .Addr}},
}

// Only consume a verified generator module on its last use. Each published
// body owns its instructions (lab_freeze or a separate outlined cleanup).
// Other callers can share code between functions or still need the IR.
lab_pack :: proc(m: Lab_Module, consume_code := false, cuts: ..int) -> Lab_ABI_Module {
	functions := make([]Lab_ABI_Fn, len(m.functions))
	literals := make([]cstring, len(m.data))
	for d, i in m.data do literals[i] = strings.clone_to_cstring(d.symbol)
	if len(cuts) != 0 {
		// Each part consumes disjoint generator-owned instruction arrays.
		// The callee signatures and locations it allocates live through
		// plugin emission, just like the main thread's batch allocations.
		assert(consume_code && len(cuts) < LAB_PARTS)
		jobs: [LAB_PARTS]Lab_Pack_Job
		workers: [LAB_PARTS]^thread.Thread
		for i in 1 ..= len(cuts) {
			jobs[i] = {src = lab_part(m.functions, cuts, i), dst = lab_part(functions, cuts, i), literals = literals, direct = m.direct}
			workers[i] = start_thread(&jobs[i], lab_pack_worker)
		}
		lab_pack_range(m.functions[:cuts[0]], functions[:cuts[0]], literals, true, m.direct)
		for worker in workers[1:len(cuts)+1] {
			thread.join(worker)
			thread.destroy(worker)
		}
	} else {
		lab_pack_range(m.functions, functions, literals, consume_code, m.direct)
	}
	return {LAB_ABI, size_of(Lab_ABI_Inst), functions, lab_pack_types(m.debug)}
}

@(private = "file")
Lab_Pack_Job :: struct {
	src: []Lab_Function,
	dst: []Lab_ABI_Fn,
	literals: []cstring,
	direct: ^map[string]Lab_Direct,
	arena: Bump,
}

@(private = "file")
lab_pack_worker :: proc(job: ^Lab_Pack_Job) {
	context.allocator = bump_allocator(&job.arena)
	context.temp_allocator = context.allocator
	lab_pack_range(job.src, job.dst, job.literals, true, job.direct)
}

@(private = "file")
// The table of types a `-g` build's names have, as the writer reads it.
lab_pack_types :: proc(d: ^Lab_Debug_Types) -> []Lab_ABI_Type {
	if d == nil || len(d.types) == 0 do return nil
	out := make([]Lab_ABI_Type, len(d.types))
	for t, i in d.types {
		out[i] = {name = t.name == "" ? nil : strings.clone_to_cstring(t.name), kind = t.kind, shown = t.shown, size = u32(t.size), of = u32(t.of), member_count = u32(len(t.members))}
		if len(t.members) > 0 {
			members := make([]Lab_ABI_Member, len(t.members))
			for m, j in t.members do members[j] = {strings.clone_to_cstring(m.name), u32(m.type), u32(m.offset)}
			out[i].members = raw_data(members)
		}
	}
	return out
}

lab_pack_range :: proc(src: []Lab_Function, functions: []Lab_ABI_Fn, literals: []cstring, consume_code: bool, direct_of: ^map[string]Lab_Direct) {
	direct_table := direct_of != nil && len(direct_of^) != 0 ? direct_of : nil
	// Verification has already required every use of an import symbol
	// to agree, including ownership and nominal layouts. Key by that
	// symbol, not the shorter physical helper name. Direct calls often
	// have just one site per definition and need no second index.
	imports: map[string]^Lab_ABI_Sig
	calls: [dynamic]^Lab_ABI_Sig
	defer delete(imports)
	defer delete(calls)
	direct: [dynamic]^Lab_Direct // for each call of the function
	defer delete(direct)
	for &f, i in src {
		fn := &functions[i]
		expands := false
		fn.sig = lab_abi_sig(f.name, f.result, f.params[:])
		code := f.code[:]
		lines: []u32
		if lab_line_tables && len(code) > 0 && f.display != "" {
			// Read before packing writes over the instructions.
			lines = make([]u32, len(code))
			for op, pc in code do lines[pc] = u32(max(op.at_line, 0))
			fn.file, fn.name, fn.lines = strings.clone_to_cstring(lab_debug_file(f.file)), strings.clone_to_cstring(f.display), raw_data(lines)
			if len(f.names) > 0 {
				names := make([]Lab_ABI_Name, len(f.names))
				for n, i in f.names {
					names[i] = {name = strings.clone_to_cstring(n.name), value = u16(n.op), shown = n.shown, local = n.local, line = u32(n.line), type = u32(n.debug)}
					if len(n.more) > 0 {
						more := make([]u16, len(n.more))
						for m, j in n.more do more[j] = u16(m)
						names[i].more, names[i].more_count = raw_data(more), u16(len(more))
					}
					if len(n.gone) > 0 {
						gone := make([]u16, len(n.gone))
						for m, j in n.gone do gone[j] = u16(m)
						names[i].gone, names[i].gone_count = raw_data(gone), u16(len(gone))
					}
					if head, last := lab_name_scope(code, n); last > 0 do names[i].scope_head, names[i].scope_last = u16(head), u16(last)
				}
				fn.names, fn.name_count = raw_data(names), uintptr(len(names))
			}
		} else if lab_frame_names && len(code) > 0 && f.frame != "" {
			// A name and no lines: the entry's place is no `.slop` file, so SLOPPY_BACKTRACE leaves it out, as it does stock's.
			file := f.file != "" ? lab_debug_file(f.file) : "sloppy-generated"
			fn.file, fn.name = strings.clone_to_cstring(file), strings.clone_to_cstring(f.frame)
		}
		if consume_code && size_of(Lab_Op) == size_of(Lab_ABI_Inst) && align_of(Lab_Op) >= align_of(Lab_ABI_Inst) {
			fn.code = transmute([]Lab_ABI_Inst)code
			f.code = nil
		} else {
			fn.code = make([]Lab_ABI_Inst, len(code))
		}
		resize(&calls, len(f.calls))
		resize(&direct, len(f.calls))
		for &site, j in f.calls {
			direct[j] = direct_table == nil ? nil : &direct_table[site.symbol]
			if d := direct[j]; d != nil && d.kind == .Renamed {
				direct[j] = nil
				calls[j] = new_clone(lab_abi_sig(string(d.symbol), site.result, site.params))
				continue
			}
			if site.deferred do direct[j] = nil
			if d := direct[j]; d != nil {
				if d.kind != .Indirect do continue
				direct[j] = nil
				calls[j] = new_clone(lab_abi_sig("", site.result, site.params))
				continue
			}
			share := consume_code && !strings.has_prefix(site.symbol, "lab_fn_")
			if share {
				if existing, known := imports[site.symbol]; known {
					calls[j] = existing
					continue
				}
			}
			name := lab_intrinsic(&site)
			if name == "" do name = site.symbol
			calls[j] = new_clone(lab_abi_sig(name, site.result, site.params))
			if share do imports[site.symbol] = calls[j]
		}
		// Nearby checks can share the last location. Construct the writer's
		// NUL-terminated text once, without a formatted temporary per check.
		last_line: int
		place: cstring
		for &ins, pc in code {
			// Read the whole instruction before overwriting its slot. No
			// unused ABI fields may retain pointers or bits from the IR.
			packed: Lab_ABI_Inst
			dst := &packed
			many: [^]u16
			dst.kind = lab_abi_kind(ins.kind)
			dst.a, dst.b, dst.target, dst.value = u16(ins.a), u16(ins.b), u16(ins.target), ins.value
			#partial switch ins.op {
			case .Arg:        dst.op = .Arg
			case .Const:      dst.op = .Const
			case .Slot:       dst.op = .Slot
			case .Load:       dst.op = .Load
			case .Store:      dst.op = .Store
			case .Loop:       dst.op = .Loop
			case .Jump:       dst.op = .Jump
			case .Lt:         dst.op = .Lt
			case .Le:         dst.op = .Le
			case .Gt:         dst.op = .Gt
			case .Ge:         dst.op = .Ge
			case .Eq:         dst.op = .Eq
			case .Ne:         dst.op = .Ne
			case .Add:        dst.op = .Add
			case .Sub:        dst.op = .Sub
			case .Mul:        dst.op = .Mul
			case .When:       dst.op = .When
			case .Unless:     dst.op = .Unless
			case .Defer_Push: dst.op = .Defer_Push
			case .Return:     dst.op = .Return
			case .Some:       dst.op = .Some
			case .None:       dst.op = .None
			case .Unwind:     dst.op = .Unwind
			case .Payload:    dst.op = .Payload
			case .Literal:
				dst.op, dst.text[0] = .Literal, literals[ins.a]
			case .Call, .Defer_Call:
				if d := direct[ins.a]; d != nil {
					args := f.calls[ins.a].args
					dst.a, dst.b = 0, 0
					lab_pack_direct(dst, d, len(args) > 0 ? args[0] : 0, len(args) > 1 ? args[1] : 0)
					expands ||= dst.op == .Read_Kept || dst.op == .Exchange
					break
				}
				dst.op, dst.callee = .Call, calls[ins.a]
				if dst.callee.name == "" do dst.op, expands = .Indirect, true // the closure is its first argument
				args := f.calls[ins.a].args
				if len(args) > len(dst.few) do many = make([^]u16, len(args))
				for arg, j in args {
					if many != nil do many[j] = u16(arg)
					else do dst.few[j] = u16(arg)
				}
			case .Guard:
				dst.op, dst.callee = .Guard, &lab_helpers.guard
				// What a body does itself can't have failed.
				if pc > 0 do #partial switch fn.code[pc-1].op {
				case .Read, .Read_Kept, .Exchange, .Const, .Symbol:
					dst.op, dst.callee, dst.target = .Nothing, nil, 0
					expands = true
				}
			case .Byte_At, .Div, .Rem, .Panic:
				if place == nil || last_line != ins.line {
					buf: [24]u8
					line := strconv.write_int(buf[:], i64(ins.line), 10)
					text := strings.concatenate({f.file, ":", line, "\x00"})
					place, last_line = cstring(raw_data(text)), ins.line
				}
				dst.text[0] = place
				if ins.op != .Panic {
					#partial switch ins.op {
					case .Byte_At: dst.op, dst.callee = .Byte_At, &lab_helpers.byte_at
					case .Div:    dst.op, dst.callee = .Call, &lab_helpers.div
					case .Rem:    dst.op, dst.callee = .Call, &lab_helpers.rem
					}
					dst.few[1], dst.few[2] = dst.a, dst.b
				} else {
					dst.op, dst.callee = .Panic, &lab_helpers.panic
					// The verifier requires an earlier checked instruction.
					#partial switch fn.code[ins.a].op {
					case .Add: dst.text[1] = "integer overflow in +"
					case .Sub: dst.text[1] = "integer overflow in -"
					case .Mul: dst.text[1] = "integer overflow in *"
					case: panic("bad lab panic")
					}
				}
			case:
				dst.op = .Call
				dst.few[0], dst.few[1] = dst.a, dst.b
				#partial switch ins.op {
				case .Length:     dst.callee = &lab_helpers.length
				case .Equal:      dst.callee = &lab_helpers.equal
				case .Contains:   dst.callee = &lab_helpers.contains
				case .Starts_With: dst.callee = &lab_helpers.starts
				case .Ends_With:   dst.callee = &lab_helpers.ends
				case .Retain:     dst.callee = &lab_helpers.retain
				case .Release:    dst.callee = &lab_helpers.release
				case .Field:
					field := f.fields[ins.b]
					name := strings.concatenate({"lab_field_", field.owner, "_", field.member, "\x00"})
					if d := direct_table == nil ? nil : &direct_table[name[:len(name)-1]]; d != nil {
						lab_pack_direct(dst, d, ins.a, 0)
						break
					}
					dst.callee = new(Lab_ABI_Sig)
					dst.callee^ = {cstring(raw_data(name)), dst.kind, 1, {0 = .Obj}}
				case: panic("unknown lab operation")
				}
			}
			if packed.op == .Call || packed.op == .Call_Ptr do packed.value = 0 // not variadic
			fn.code[pc] = packed
			if packed.callee != nil do fn.code[pc].args = many != nil ? many : raw_data(fn.code[pc].few[:])
		}
		if expands do fn.code, fn.lines = lab_expand(fn.code, lines, fn.names[:fn.name_count])
		fn.code, fn.lines = lab_break_release(&f, fn.code, fn.lines, fn.names[:fn.name_count]) // only for the lab: see backend_lab_sanitize.odin
	}
}

lab_pack_direct :: proc(dst: ^Lab_ABI_Inst, d: ^Lab_Direct, a, b: int) {
	dst.a, dst.b, dst.value = u16(a), u16(b), d.value
	dst.few[0] = u16(d.width)
	switch d.kind {
	case .Read:      dst.op = .Read
	case .Read_Kept: dst.op = .Read_Kept
	case .Exchange:  dst.op = .Exchange
	case .Const:     dst.op, dst.a, dst.b, dst.few[0] = .Const, 0, 0, 0
	case .Indirect, .Renamed: unreachable()
	case .Symbol:    dst.op, dst.a, dst.b, dst.few[0], dst.text[0] = .Symbol, 0, 0, 0, d.symbol
	}
}

// Writes out what's more or less than one operation, and moves every
// reference to an instruction along with it.
lab_expand :: proc(code: []Lab_ABI_Inst, lines: []u32 = nil, names: []Lab_ABI_Name = nil) -> ([]Lab_ABI_Inst, [^]u32) {
	// Where each one's value is, and where it starts.
	moved, starts := make([]u16, len(code)+1, context.temp_allocator), make([]u16, len(code)+1, context.temp_allocator)
	n := 0
	for ins, i in code {
		moved[i], starts[i] = u16(n), u16(n)
		#partial switch ins.op {
		case .Nothing:
		case .Read_Kept, .Exchange: n += 2
		case .Indirect:
			moved[i] += 1
			n += 2
		case: n += 1
		}
	}
	out := make([]Lab_ABI_Inst, n)
	for &name in names {
		name.value = moved[name.value]
		for &m in name.more[:name.more_count] do m = moved[m]
		for &m in name.gone[:name.gone_count] do m = moved[m]
		if name.scope_last > 0 do name.scope_head, name.scope_last = moved[name.scope_head], moved[name.scope_last]
	}
	moved_lines := lines == nil ? nil : make([]u32, n)
	at := 0
	for ins, i in code {
		if ins.op == .Nothing do continue
		// Each instruction it's written as is from the same line.
		if lines != nil do for j in at ..< min(int(i + 1 < len(code) ? starts[i+1] : u16(n)), n) do moved_lines[j] = lines[i]
		if ins.op == .Indirect {
			out[at] = {op = .Read, kind = .Obj, a = moved[ins.args[0]], value = 16} // SlClosure.fn
			out[at].few[0] = 8
			at += 1
		}
		dst := &out[at]
		dst^ = ins
		at += 1
		#partial switch ins.op {
		case .Arg: // a parameter's number
		case .Call, .Indirect, .Guard, .Byte_At, .Panic, .Literal, .Const, .Defer_Push: dst.a, dst.b = 0, 0 // nothing a writer reads
		case: dst.a, dst.b = moved[ins.a], moved[ins.b]
		}
		if ins.target != 0 || ins.op == .Jump do dst.target = starts[ins.target]
		if ins.callee != nil {
			count := int(ins.callee.count)
			if count <= len(dst.few) do dst.args = raw_data(dst.few[:])
			for j in 0 ..< count do dst.args[j] = moved[dst.args[j]]
		}
		#partial switch ins.op {
		case .Indirect: dst.op, dst.a = .Call_Ptr, u16(at-2)
		case .Read_Kept:
			dst.op = .Read
			out[at] = {op = .Call, callee = &lab_helpers.retain}
			out[at].few[0] = u16(at-1)
			out[at].args = raw_data(out[at].few[:])
			at += 1
		case .Exchange:
			dst.op, dst.b = .Read, 0
			out[at] = {op = .Write, a = dst.a, b = moved[ins.b], value = ins.value} // of the base, and what goes there
			out[at].few[0] = ins.few[0]
			at += 1
		}
	}
	return out, raw_data(moved_lines)
}

// The first part runs here. The first error in module order is the answer.
lab_verify_parts :: proc(module: Lab_Module, cuts: []int, workspace, live_words: [LAB_PARTS]int) -> string {
	Job :: struct {
		module: Lab_Module,
		workspace, live_words: int,
		arena: Bump,
		worker: ^thread.Thread,
		err: string,
	}
	check :: proc(job: ^Job) {
		context.allocator = bump_allocator(&job.arena)
		context.temp_allocator = context.allocator
		job.err = lab_verify_range(job.module, job.workspace, job.live_words)
	}
	jobs: [LAB_PARTS]Job
	for &job, i in jobs[:len(cuts)+1] {
		job.module, job.workspace, job.live_words = module, workspace[i], live_words[i]
		job.module.functions = lab_part(module.functions, cuts, i)
		if i > 0 do job.worker = start_thread(&job, check)
	}
	err := lab_verify_range(jobs[0].module, workspace[0], live_words[0])
	for &job in jobs[1:len(cuts)+1] {
		thread.join(job.worker)
		thread.destroy(job.worker)
		if err == "" do err = job.err
	}
	return err
}

// The call and getter tables of each part on a thread. True only if every
// part passes and they agree; otherwise lab_verify checks them in order.
lab_verify_tables_parts :: proc(functions: []Lab_Function, definitions: map[string]^Lab_Function, cuts: []int) -> bool {
	Job :: struct {
		functions: []Lab_Function,
		definitions: map[string]^Lab_Function,
		tables: Lab_Tables,
		failed: bool,
		arena: Bump,
		worker: ^thread.Thread,
	}
	check :: proc(job: ^Job) {
		_, err := lab_verify_tables_in(job.functions, job.definitions, &job.tables)
		job.failed = err != ""
	}
	jobs: [LAB_PARTS]Job
	for &job, i in jobs[:len(cuts)+1] {
		job.functions, job.definitions = lab_part(functions, cuts, i), definitions
		if i > 0 {
			job.worker = start_thread(&job, proc(job: ^Job) {
				context.allocator = bump_allocator(&job.arena)
				context.temp_allocator = context.allocator
				check(job)
			})
		}
	}
	check(&jobs[0])
	parts: [LAB_PARTS]Lab_Tables
	agreed := true
	for &job, i in jobs[:len(cuts)+1] {
		if i > 0 {
			thread.join(job.worker)
			thread.destroy(job.worker)
		}
		agreed = agreed && !job.failed
		parts[i] = job.tables
	}
	return agreed && lab_tables_agree(parts[:len(cuts)+1])
}

lab_part :: proc(all: []$T, cuts: []int, i: int) -> []T {
	return all[i > 0 ? cuts[i-1] : 0 : i < len(cuts) ? cuts[i] : len(all)]
}

// Cut the functions into parts with about as many instructions each.
lab_cuts :: proc(functions: []Lab_Function, buf: []int) -> []int {
	instructions := 0
	for &f in functions do instructions += len(f.code)
	if len(functions) < 256 || instructions < 64_000 do return nil
	done, n := 0, 0
	for &f, i in functions {
		done += len(f.code)
		if n < len(buf) && i+1 < len(functions) && done * (len(buf)+1) >= instructions * (n+1) {
			buf[n] = i+1
			n += 1
		}
	}
	return buf[:n]
}

Lab_Emit :: proc "c" (module: ^Lab_ABI_Module, path: cstring, error: [^]u8, capacity: uintptr) -> i32

@(private = "file")
Lab_Emit_Job :: struct {
	src: []Lab_Function,
	dst: []Lab_ABI_Fn,
	literals: []cstring,
	direct: ^map[string]Lab_Direct,
	emit: Lab_Emit,
	object: cstring,
	arena: Bump,
	worker: ^thread.Thread,
	failed: bool,
	message: [1024]u8,
}

// Each part becomes an object of its own, so a thread can go on from packing
// its instructions to writing them. The writer keeps nothing between calls,
// and a call from one part to another is like any other call out of an object.
@(private = "file")
lab_emit_parts :: proc(m: Lab_Module, cuts: []int, emit: Lab_Emit, objects: []string) -> (message: string) {
	run :: proc(job: ^Lab_Emit_Job) {
		context.allocator = bump_allocator(&job.arena)
		context.temp_allocator = context.allocator
		lab_pack_range(job.src, job.dst, job.literals, true, job.direct)
		view := Lab_ABI_Module{LAB_ABI, size_of(Lab_ABI_Inst), job.dst, nil}
		job.failed = job.emit(&view, job.object, raw_data(job.message[:]), len(job.message) - 1) != 0
	}
	functions := make([]Lab_ABI_Fn, len(m.functions))
	literals := make([]cstring, len(m.data))
	for d, i in m.data do literals[i] = strings.clone_to_cstring(d.symbol)
	jobs := make([]Lab_Emit_Job, len(cuts)+1)
	for &job, i in jobs {
		job.src, job.dst, job.literals, job.direct = lab_part(m.functions, cuts, i), lab_part(functions, cuts, i), literals, m.direct
		job.emit, job.object = emit, strings.clone_to_cstring(objects[i])
		if i > 0 do job.worker = start_thread(&job, run)
	}
	run(&jobs[0])
	for &job in jobs[1:] {
		thread.join(job.worker)
		thread.destroy(job.worker)
	}
	for &job in jobs do if job.failed do return string(cstring(raw_data(job.message[:])))
	return ""
}

// The native object being written, with the C compiler already running beside
// it when there's a thread for it. What's to link is known from the start.
Lab_Writing :: struct {
	module: Lab_Module,
	plugin: string,
	show_time, consume_code: bool,
	release: bool,
	early: ^Lab_Early_Verify, // bodies being verified already, if any
	// With `wait`, what the bodies read in place isn't all known when writing starts: it's packed once `ready` is signalled.
	wait: bool,
	ready: sync.One_Shot_Event,
	buf: [LAB_PARTS-1]int,
	cuts: int,
	objects: []string,
	err: string,
	arena: Bump,
	worker: ^thread.Thread,
}

// Writes the module as `object`, and what's worth writing on more threads as
// objects beside it too. With `beside`, returns at once. The caller mustn't
// look at the module's instructions, and calls lab_written before it links.
lab_write :: proc(w: ^Lab_Writing, object: string, one_object, beside: bool) {
	if w.consume_code && context.allocator.procedure == bump_allocator(nil).procedure {
		if cores := os.get_processor_core_count(); cores >= 3 do w.cuts = len(lab_cuts(w.module.functions, w.buf[:min(cores, LAB_PARTS)-1]))
	}
	w.objects = make([]string, one_object ? 1 : w.cuts+1)
	w.objects[0] = object
	for &path, i in w.objects[1:] do path = fmt.aprintf("%s-%d.o", strings.trim_suffix(object, ".o"), i+2)
	if !beside {
		w.err = lab_emit_object(w)
		return
	}
	w.worker = start_thread(w, proc(w: ^Lab_Writing) {
		context.allocator = bump_allocator(&w.arena)
		context.temp_allocator = context.allocator
		w.err = lab_emit_object(w)
	})
}

// Lets a writer that waits go on, and waits for it, for when what it writes won't be used.
lab_write_stop :: proc(w: ^Lab_Writing) {
	if w.worker == nil do return
	if w.wait do sync.one_shot_event_signal(&w.ready)
	thread.join(w.worker)
	thread.destroy(w.worker)
	w.worker = nil
}

lab_written :: proc(w: ^Lab_Writing) {
	if w.worker != nil {
		thread.join(w.worker)
		thread.destroy(w.worker)
		w.worker = nil
	}
	if w.err != "" {
		fmt.eprintfln("backend lab: %s", w.err)
		os.exit(1)
	}
}

@(private = "file")
lab_emit_object :: proc(w: ^Lab_Writing) -> (err: string) {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		module, plugin, objects, cuts := w.module, w.plugin, w.objects, w.buf[:w.cuts]
		start := time.tick_now()
		if err = lab_verify_module(module, lab_verify_early_end(w.early), cuts); err != "" do return
		verified := time.tick_now()
		handle := posix.dlopen(strings.clone_to_cstring(plugin), {.NOW})
		if handle == nil do return strings.clone(string(posix.dlerror()))
		defer posix.dlclose(handle)
		if why := lab_writer_target(posix.dlsym(handle, "lab_target")); why != "" do return why
		emit := lab_writer_entry(handle, w.release)
		if emit == nil && w.release do return "this writer does not implement lab_emit_release"
		// The loader owns the message; even dlclose can invalidate it.
		if emit == nil do return strings.clone(string(posix.dlerror()))
		loaded := time.tick_now()
		packed := loaded
		if w.wait do sync.one_shot_event_wait(&w.ready)
		// Packing writes over the instructions, whichever way it's done, and the bodies being kept are read from them.
		lab_saving_wait()
		if len(objects) > 1 {
			if message := lab_emit_parts(module, cuts, emit, objects); message != "" do return fmt.aprintf("%s failed: %s", plugin, message)
		} else {
			view := lab_pack(module, w.consume_code, ..cuts)
			packed = time.tick_now()
			message: [1024]u8
			if emit(&view, strings.clone_to_cstring(objects[0]), raw_data(message[:]), len(message) - 1) != 0 {
				return fmt.aprintf("%s failed: %s", plugin, string(cstring(raw_data(message[:]))))
			}
		}
		done := time.tick_now()
		if w.show_time {
			fmt.eprintfln("backend lab: skipped=%d verify_ns=%d pack_ns=%d load_ns=%d emit_ns=%d",
				lab_skipped(), i64(time.tick_diff(start, verified)), i64(time.tick_diff(loaded, packed)),
				i64(time.tick_diff(verified, loaded)), i64(time.tick_diff(packed, done)))
		}
		return
	} else {
		return "unsupported platform"
	}
}

// An optimized build must never silently use the debug entry point.
lab_writer_entry :: proc(handle: posix.Symbol_Table, release: bool) -> Lab_Emit {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		if release do return Lab_Emit(posix.dlsym(handle, "lab_emit_release"))
		return Lab_Emit(posix.dlsym(handle, "lab_emit"))
	} else {
		return nil
	}
}

// The writer in a plugin, which stays loaded.
lab_load_writer :: proc(plugin: string) -> Lab_Emit {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		if plugin == "" do return nil
		if handle := posix.dlopen(strings.clone_to_cstring(plugin), {.NOW}); handle != nil do return Lab_Emit(posix.dlsym(handle, "lab_emit"))
	}
	return nil
}

// The functions made from layouts, in an object of their own.
lab_write_memory :: proc(functions: []Lab_Function, plugin, object: string) {
	if message := lab_emit_memory(functions, plugin, object, false); message != "" {
		fmt.eprintfln("backend lab: %s", message)
		os.exit(1)
	}
}

// Verifies and packs functions made from layouts. Parts of a long list go to
// threads; the first error in list order is the answer, as on one thread.
@(private = "file")
Lab_Memory_Job :: struct {
	src: []Lab_Function,
	dst: []Lab_ABI_Fn,
	err: string,
	arena: Bump,
	worker: ^thread.Thread,
}

@(private = "file")
lab_memory_part :: proc(job: ^Lab_Memory_Job) {
	for &f, i in job.src {
		if err := lab_verify_memory(&f); err != "" {
			job.err = err
			return
		}
		when ODIN_OS == .Linux && ODIN_ARCH == .amd64 do lab_pack_memory(&f, &job.dst[i])
	}
}

when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
@(private = "file")
lab_pack_memory :: proc(f: ^Lab_Function, packed: ^Lab_ABI_Fn) {
	code := make([]Lab_ABI_Inst, len(f.code))
	packed^ = {sig = lab_abi_sig(f.name, f.result, f.params[:]), code = code}
	// The entry, `main`, is called that in a build that names frames: see lab_frame_names.
	if lab_frame_names && len(code) > 0 && f.frame != "" do packed.file, packed.name = "sloppy-generated", strings.clone_to_cstring(f.frame)
	for op, pc in f.code {
		dst := &code[pc]
		dst.kind = lab_abi_kind(op.kind)
		dst.a, dst.b, dst.target, dst.value = u16(op.a), u16(op.b), u16(op.target), op.value
		#partial switch op.op {
		case .Arg:    dst.op = .Arg
		case .Const:  dst.op = .Const
		case .Slot:   dst.op = .Slot
		case .Load:   dst.op = .Load
		case .Store:  dst.op = .Store
		case .Loop:   dst.op = .Loop
		case .Trap:   dst.op = .Trap
		case .Jump:   dst.op = .Jump
		case .Eq:     dst.op = .Eq
		case .Ge:     dst.op = .Ge
		case .Lt:     dst.op = .Lt
		case .When:   dst.op = .When
		case .Unless: dst.op = .Unless
		case .Return: dst.op = .Return
		case .Offset: dst.op, dst.few[0] = .Offset, u16(op.line) // narrow from 12: see lab_mem_narrow
		case .Read:   dst.op, dst.b, dst.few[0], dst.few[2] = .Read, 0, u16(op.line), u16(op.b)
		case .And:    dst.op, dst.few[0] = .And, u16(op.line)
		case .Or:     dst.op, dst.few[0] = .Or, u16(op.line)
		case .Xor:    dst.op, dst.few[0] = .Xor, u16(op.line)
		case .Shl:    dst.op, dst.few[0] = .Shl, u16(op.line)
		case .Shr:    dst.op, dst.few[0] = .Shr, u16(op.line)
		case .Sar:    dst.op, dst.few[0] = .Sar, u16(op.line)
		case .Wmul:   dst.op, dst.few[0] = .Wmul, u16(op.line)
		// Signed, by neither 0 nor -1: lab_con_sum checks both first. A narrow one says its sign in few[1].
		case .Add:    dst.op, dst.value, dst.few[0], dst.few[1] = .Add, 0, u16(op.line), u16(op.value) // narrow and checked: see lab_con_sum
		case .Sub:    dst.op, dst.value, dst.few[0], dst.few[1] = .Sub, 0, u16(op.line), u16(op.value)
		case .Mul:    dst.op, dst.value, dst.few[0], dst.few[1] = .Mul, 0, u16(op.line), u16(op.value)
		// An unsigned one of 8 bytes (lab_mem_narrow) is the word's UDIV or UREM.
		case .Div:
			if op.line == 8 do dst.op, dst.value, dst.few[0], dst.few[1] = .Udiv, 0, 0, 0
			else do dst.op, dst.value, dst.few[0], dst.few[1] = .Div, 0, u16(op.line), u16(op.line != 0 ? op.value : 0)
		case .Rem:
			if op.line == 8 do dst.op, dst.value, dst.few[0], dst.few[1] = .Urem, 0, 0, 0
			else do dst.op, dst.value, dst.few[0], dst.few[1] = .Rem, 0, u16(op.line), u16(op.line != 0 ? op.value : 0)
		case .Ult:    dst.op = .Ult
		case .Extend: dst.op, dst.few[0] = .Extend, u16(op.line)
		case .Float:  dst.op, dst.few[0] = .Float, u16(op.line)
		case .Convert: dst.op, dst.b, dst.few[0], dst.few[1] = .Convert, 0, u16(op.line), u16(op.b)
		case .Write:  dst.op, dst.few[0] = .Write, u16(op.line)
		case .Room:   dst.op = .Room
		case .Pair:   dst.op = .Pair
		case .Payload: dst.op = .Payload
		case .Some:   dst.op = .Some
		case .None:   dst.op = .None
		case .Symbol: dst.op, dst.text[0] = .Symbol, strings.clone_to_cstring(f.records[op.a])
		case .Call:
			call := &f.calls[op.a]
			dst.op, dst.a, dst.callee = .Call, 0, new_clone(lab_abi_sig(call.symbol, call.result, call.params))
			dst.args = len(call.args) > len(dst.few) ? make([^]u16, len(call.args)) : raw_data(dst.few[:])
			for id, j in call.args do dst.args[j] = u16(id)
		case .Text:   dst.op, dst.text[0] = .Text, strings.clone_to_cstring(f.records[op.a])
		case .Call_Ptr:
			call := &f.calls[op.b]
			dst.op, dst.callee = .Call_Ptr, new_clone(lab_abi_sig("", call.result, call.params))
			dst.args = len(call.args) > len(dst.few) ? make([^]u16, len(call.args)) : raw_data(dst.few[:])
			for id, j in call.args do dst.args[j] = u16(id)
		case: panic("unknown memory operation")
		}
	}
}
}

lab_emit_memory :: proc(functions: []Lab_Function, plugin, object: string, release: bool) -> string {
	packed, err := lab_pack_memory_all(functions)
	if err != "" do return err
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		handle := posix.dlopen(strings.clone_to_cstring(plugin), {.NOW})
		if handle == nil do return strings.clone(string(posix.dlerror()))
		defer posix.dlclose(handle)
		if why := lab_writer_target(posix.dlsym(handle, "lab_target")); why != "" do return why
		emit := lab_writer_entry(handle, release)
		if emit == nil do return strings.clone(string(posix.dlerror()))
		view := Lab_ABI_Module{LAB_ABI, size_of(Lab_ABI_Inst), packed, nil}
		message: [1024]u8
		if emit(&view, strings.clone_to_cstring(object), raw_data(message[:]), len(message) - 1) != 0 {
			return fmt.aprintf("%s failed: %s", plugin, string(cstring(raw_data(message[:]))))
		}
	}
	return ""
}

// Verifies and packs the functions made from layouts.
lab_pack_memory_all :: proc(functions: []Lab_Function) -> ([]Lab_ABI_Fn, string) {
	packed := make([]Lab_ABI_Fn, len(functions))
	parts := len(functions) >= 1024 ? LAB_PARTS : 1
	jobs: [LAB_PARTS]Lab_Memory_Job
	for &job, i in jobs[:parts] {
		from, to := len(functions) * i / parts, len(functions) * (i+1) / parts
		job.src, job.dst = functions[from:to], packed[from:to]
		if i > 0 {
			job.worker = start_thread(&job, proc(job: ^Lab_Memory_Job) {
				context.allocator = bump_allocator(&job.arena)
				context.temp_allocator = context.allocator
				lab_memory_part(job)
			})
		}
	}
	lab_memory_part(&jobs[0])
	for &job in jobs[1:parts] {
		thread.join(job.worker)
		thread.destroy(job.worker)
	}
	for job in jobs[:parts] do if job.err != "" do return nil, strings.clone(job.err)
	return packed, ""
}

// How many objects an optimized strict build writes. Which object a function
// goes in depends only on its name and this, never on the machine. An edit
// writes again the part its function is in, on one thread, so the smaller the
// parts, the sooner it's done: 96 halves that against 48, and the parts still
// take no more time altogether.
LAB_RELEASE_PARTS :: 96
// How many an unoptimized build in parts writes (SLOPPY_LAB_DEBUG_PARTS).
LAB_DEBUG_PARTS :: 48

Lab_Emit_Parts :: proc "c" (module: ^Lab_ABI_Module, paths: [^]cstring, count: uintptr, cache: cstring, error: [^]u8, capacity: uintptr) -> i32

// What else goes in the link, for a writer with lab_emit_release_parts_with: see lab.h.
Lab_ABI_Release :: struct {
	runtime: cstring,
	others: [^]cstring,
	other_count: uintptr,
}
Lab_Emit_Parts_With :: proc "c" (module: ^Lab_ABI_Module, paths: [^]cstring, count: uintptr, cache: cstring, release: ^Lab_ABI_Release, error: [^]u8, capacity: uintptr) -> i32

// Whether the writer can make an optimized build in parts, or with `entry`
// lab_emit_debug_parts, an unoptimized one.
lab_release_parts_entry :: proc(plugin: string, entry: cstring = "lab_emit_release_parts") -> bool {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		handle := posix.dlopen(strings.clone_to_cstring(plugin, context.temp_allocator), {.NOW})
		if handle == nil do return false
		defer posix.dlclose(handle)
		return posix.dlsym(handle, entry) != nil
	} else {
		return false
	}
}

// An optimized build of the program and the functions made from layouts
// together, as the objects given, that the writer makes on threads, so
// small functions can be inlined wherever they're called. With `cache`, the
// writer keeps each object there under a hash of what it was made from.
// `runtime` is "" or the prepared runtime's bitcode, which a writer whose
// `entry` has a `_with` form may inline from, and `others` the rest of what's
// linked.
lab_write_release_parts :: proc(program: Lab_Module, entries: []Lab_Function, plugin, cache: string, objects: []string, show_time: bool,
                                entry: cstring = "lab_emit_release_parts", runtime := "", others: []string = nil) -> string {
	Job :: struct {
		entry: cstring,
		program: Lab_Module,
		entries: []Lab_Function,
		plugin, cache, runtime: string,
		objects, others: []string,
		show_time: bool,
		err: string,
		arena: Bump,
	}
	job := Job{program = program, entries = entries, plugin = plugin, cache = cache, objects = objects, show_time = show_time, entry = entry, runtime = runtime, others = others}
	worker := start_thread(&job, proc(job: ^Job) {
		context.allocator = bump_allocator(&job.arena)
		context.temp_allocator = context.allocator
		job.err = lab_emit_release_parts(job.program, job.entries, job.plugin, job.cache, job.objects, job.show_time, job.entry, job.runtime, job.others)
	})
	thread.join(worker)
	thread.destroy(worker)
	return strings.clone(job.err)
}

@(private = "file")
lab_emit_release_parts :: proc(module: Lab_Module, entries: []Lab_Function, plugin, cache: string, objects: []string, show_time: bool, entry: cstring, runtime: string, others: []string) -> string {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		start := time.tick_now()
		buf: [LAB_PARTS-1]int
		cuts: []int
		if cores := os.get_processor_core_count(); cores >= 3 do cuts = lab_cuts(module.functions, buf[:min(cores, LAB_PARTS)-1])
		if err := lab_verify(module, ..cuts); err != "" do return err
		made, err := lab_pack_memory_all(entries)
		if err != "" do return err
		handle := posix.dlopen(strings.clone_to_cstring(plugin), {.NOW})
		if handle == nil do return strings.clone(string(posix.dlerror()))
		defer posix.dlclose(handle)
		if why := lab_writer_target(posix.dlsym(handle, "lab_target")); why != "" do return why
		emit := Lab_Emit_Parts(posix.dlsym(handle, entry))
		if emit == nil do return fmt.aprintf("this writer does not implement %s", entry)
		emit_with := Lab_Emit_Parts_With(posix.dlsym(handle, strings.clone_to_cstring(fmt.tprintf("%s_with", entry))))
		// Packing writes over the instructions, and the bodies being kept are read from them.
		lab_saving_wait()
		view := lab_pack(module, true, ..cuts)
		all := make([]Lab_ABI_Fn, len(view.functions) + len(made))
		copy(all, view.functions)
		copy(all[len(view.functions):], made)
		view.functions = all
		packed := time.tick_now()
		paths := make([]cstring, len(objects))
		for path, i in objects do paths[i] = strings.clone_to_cstring(path)
		message: [1024]u8
		kept: cstring = cache == "" ? nil : strings.clone_to_cstring(cache)
		failed: i32
		if emit_with != nil {
			release := Lab_ABI_Release{runtime = runtime == "" ? nil : strings.clone_to_cstring(runtime), other_count = uintptr(len(others))}
			named := make([]cstring, len(others))
			for path, i in others do named[i] = strings.clone_to_cstring(path)
			release.others = raw_data(named)
			failed = emit_with(&view, raw_data(paths), uintptr(len(paths)), kept, &release, raw_data(message[:]), len(message) - 1)
		} else {
			failed = emit(&view, raw_data(paths), uintptr(len(paths)), kept, raw_data(message[:]), len(message) - 1)
		}
		if failed != 0 {
			return fmt.aprintf("%s failed: %s", plugin, string(cstring(raw_data(message[:]))))
		}
		if show_time {
			fmt.eprintfln("backend lab: %s parts=%d functions=%d verify_pack_ns=%d emit_ns=%d", entry == "lab_emit_release_parts" ? "release" : "debug", len(objects), len(all),
				i64(time.tick_diff(start, packed)), i64(time.tick_diff(packed, time.tick_now())))
		}
		return ""
	} else {
		return "unsupported platform"
	}
}

// The writer a strict `-g` build uses: LLVM unoptimized, which writes what a debugger reads. That's the plugin itself if it has debug
// parts, or else the kit's llvm.so beside it, as the native writer has lines and unwind tables but not yet locals.
lab_ir_symbols_writer :: proc(plugin: string) -> (writer, why: string) {
	if plugin != "" && lab_release_parts_entry(plugin, "lab_emit_debug_parts") do return plugin, ""
	beside := fmt.aprintf("%s/llvm.so", filepath.dir(plugin))
	if plugin != "" && path_exists(beside) && lab_release_parts_entry(beside, "lab_emit_debug_parts") do return beside, ""
	return "", "`-g` needs the LLVM writer, llvm.so beside SLOPPY_LAB_PLUGIN, with lab_emit_debug_parts"
}

// The name a debugger has for a function's file. A package a program's build made is in the cache, under a hash of the compiler and the
// call that made it (see mapped.odin), and named there it would make two builds of the same program by two compilers, or by two users,
// differ: it's named from that folder, `api/api.slop`, as the package is to whoever wrote the call.
lab_debug_file :: proc(path: string) -> string {
	at := strings.index(path, MAPPER_DIR)
	if at < 0 do return path
	rest := path[at + len(MAPPER_DIR):]
	slash := strings.index_byte(rest, '/')
	return slash < 0 ? path : rest[slash + 1:]
}

// The instructions a name is seen in, when that's less than its function: the innermost loop it's made in, from the loop's head to the
// last jump back to it. A debugger then has a loop's names only in the loop, as stock's C, which declares them in its block. A parameter,
// a closure's environment and a name made outside every loop are the whole function's, (0, 0).
lab_name_scope :: proc(code: []Lab_Op, n: Lab_Name) -> (head, last: int) {
	if n.op < 0 || n.op >= len(code) || n.local do return 0, 0
	at := n.op
	#partial switch code[at].op {
	case .Arg: return 0, 0
	case .Slot:
		// A slot is given its first value where it is, each time that's reached. One an argument fills is the parameter's.
		if code[at].a >= 0 && code[at].a < len(code) && code[code[at].a].op == .Arg do return 0, 0
	}
	for op, pc in code {
		if op.op != .Jump || op.target > pc || op.target > at || pc < at || op.target < 0 || code[op.target].op != .Loop do continue
		// The innermost: the latest head, and its last jump back.
		if op.target > head || op.target == head && last > 0 do head, last = op.target, pc
		else if last == 0 do head, last = op.target, pc
	}
	return
}
