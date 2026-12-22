#+feature dynamic-literals
package sloppy

import "core:strconv"
import "core:strings"

// The built-ins that mostly call something in the runtime, as IR. Each does what `builtin_body` writes in C for it.

// What a call gives back, and what's made of it.
@(private = "file")
Gives :: enum {
	Nothing,
	Word,          // the built-in's own answer
	Error,         // NULL, or why not: a `Result` of nothing
	Error_With,    // the same, where the value is put at `@`
	Error_Instead, // the value, where why not is put at `@`
	File,          // an SlFileResult: the text, or why not
	Some,          // NULL for `None`
	Index,         // less than 0 for `None`
	Found,         // whether it put a value at `@`
	List,          // nothing, as it adds to a list at `L`
	List_Error,    // NULL, or why not, having added to a list at `L`
}

// `args` is what's passed: a parameter by its number, one that's an `Option` of a number with `?` before it, for the highest there is where
// it's `None`, `#` and a number, `t` or `f`, `@` for room for a word, `L` for a new list, `B` for what runs what blocks, `I` for the stdin reader, and `n` and `b`
// for a string's length and bytes. `frees` is which parameters are let go after.
@(private = "file")
Run :: struct {symbol, args: string, gives: Gives, frees: string}

@(private = "file")
runs := map[string]Run {
	".print"                   = {"sl_print", "0", .Nothing, ""},
	".exit"                    = {"sl_exit", "0", .Nothing, ""},
	".sleep"                   = {"sl_sleep_ns", "0", .Nothing, ""},
	".yield"                   = {"sl_yield", "", .Nothing, ""},
	".$clockNanos"             = {"sl_now_ns", "", .Word, ""},
	".$anyRefused"             = {"sl_any_refused", "", .Word, ""},
	".$anySize"                = {"sl_any_size", "", .Word, ""},
	".$anyDraw"                = {"sl_any_draw", "0", .Word, ""},
	".$anyDrawAs"              = {"sl_any_draw_as", "0 1", .Word, ""},
	".$anyLabel"               = {"sl_any_label", "", .Word, ""},
	".$anyTelling"             = {"sl_any_telling", "", .Word, ""},
	".$anyTell"                = {"sl_any_tell", "0 1", .Nothing, "01"},
	".$anyGaveUp"              = {"sl_any_gave_up", "", .Nothing, ""},
	".$holdStill"              = {"sl_hold_still", "0", .Nothing, ""},
	".$panicHeld"              = {"sl_panic_held", "0", .Nothing, ""},
	".$intRadix"               = {"sl_int_radix", "0 1", .Word, ""},
	".$atomWriteBegin"         = {"sl_atom_write_begin", "0", .Nothing, "0"},
	".$atomWriteEnd"           = {"sl_atom_write_end", "0", .Nothing, "0"},
	".$atomMakeLeaf"           = {"sl_atom_make_leaf", "0", .Nothing, "0"},
	".$parallelStart"          = {"sl_parallel_start", "0 1 2", .Word, "0"},
	".$parallelWait"           = {"sl_parallel_wait", "0", .Nothing, "0"},
	".$parallelFor"            = {"sl_parallel_for", "2 0 1", .Nothing, "2"},
	".$cancelNew"              = {"sl_cancel_new", "0", .Word, ""},
	".$cancelCancel"           = {"sl_cancel_cancel", "0", .Nothing, "0"},
	".$cancelDue"              = {"sl_cancel_due", "0", .Word, "0"},
	".$cancelWatch"            = {"sl_fd_watch_gone", "1 0", .Nothing, "0"},
	".$cancelUnwatch"          = {"sl_fd_unwatch_gone", "0", .Nothing, ""},
	"program.stopping"         = {"sl_program_stopping", "", .Word, ""},
	"program.stop"             = {"sl_program_stop", "", .Nothing, ""},
	"program.$stopSignal"      = {"sl_program_stop_signal", "", .Word, ""},
	"program.$waitForStop"     = {"sl_program_wait_for_stop", "0", .Word, ""},
	"Scope.cancel"             = {"sl_scope_cancel", "0", .Nothing, "0"},
	"Scope.onEnd"              = {"sl_scope_on_end", "0 1", .Nothing, "0"},
	"stdout.write"             = {"sl_stdout_write", "0", .Nothing, ""},
	"stdout.flush"             = {"sl_stdout_flush", "", .Nothing, ""},
	"stderr.write"             = {"sl_stderr_write", "0 f", .Nothing, ""},
	"stderr.print"             = {"sl_stderr_write", "0 t", .Nothing, ""},
	"string.$asciiLower"       = {"sl_string_lower", "0", .Word, ""},
	"string.$asciiUpper"       = {"sl_string_upper", "0", .Word, ""},
	"string.$asciiTrim"        = {"sl_string_trim", "0", .Word, ""},
	"string.$asciiTrimStart"   = {"sl_string_trim_ends", "0 t f", .Word, ""},
	"string.$asciiTrimEnd"     = {"sl_string_trim_ends", "0 f t", .Word, ""},
	"string.$unicodeLower"     = {"sl_unicode_lower", "0", .Word, ""},
	"string.$unicodeUpper"     = {"sl_unicode_upper", "0", .Word, ""},
	"string.caseFold"          = {"sl_unicode_fold", "0", .Word, ""},
	"string.$unicodeTrim"      = {"sl_unicode_trim", "0 t t", .Word, ""},
	"string.$unicodeTrimStart" = {"sl_unicode_trim", "0 t f", .Word, ""},
	"string.$unicodeTrimEnd"   = {"sl_unicode_trim", "0 f t", .Word, ""},
	"string.equalsIgnoringCase" = {"sl_unicode_equal_folded", "0 1", .Word, ""},
	"string.$normalize"        = {"sl_unicode_normalize", "0 1", .Word, ""},
	"string.contains"          = {"sl_string_contains", "0 1", .Word, ""},
	"string.startsWith"        = {"sl_string_starts_with", "0 1", .Word, ""},
	"string.endsWith"          = {"sl_string_ends_with", "0 1", .Word, ""},
	"string.replace"           = {"sl_string_replace", "0 1 2", .Word, ""},
	"string.slice"             = {"sl_string_slice", "0 1 ?2", .Word, ""},
	"string.indexOf"           = {"sl_string_index_of", "0 1 2", .Index, ""},
	"string.lastIndexOf"       = {"sl_string_last_index_of", "0 1", .Index, ""},
	"string.toInt"             = {"sl_string_to_int", "0 1 @", .Found, ""},
	"string.toFloat"           = {"sl_string_to_float", "0 @", .Found, ""},
	"string.words"             = {"sl_string_split", "0 f L", .List, ""},
	"string.lines"             = {"sl_string_split", "0 t L", .List, ""},
	"string.split"             = {"sl_string_split_on", "0 1 L", .List, ""},
	"Char.$unicode"            = {"sl_unicode_props", "0", .Word, ""},
	"Char.$unicodeCase"        = {"sl_unicode_char_case", "0 1", .Word, ""},
	"Char.isWhitespace"        = {"sl_unicode_white", "0", .Word, ""},
	"float.fixed"              = {"sl_float_fixed", "0 1", .Word, ""},
	"float.floor"              = {"floor", "0", .Word, ""},
	"float.ceil"               = {"ceil", "0", .Word, ""},
	"float.round"              = {"round", "0", .Word, ""},
	"Bytes.toMut"              = {"sl_mutbytes_of", "b n", .Word, ""},
	"Bytes.toTextLossy"        = {"sl_string_make_valid", "0", .Word, ""},
	"Bytes.slice"              = {"sl_bytes_slice", "0 1 ?2", .Word, ""},
	"MutBytes.slice"           = {"sl_bytes_slice", "0 1 ?2", .Word, ""},
	"MutBytes.empty"           = {"sl_mutbytes_of", "#0 #0", .Word, ""},
	"MutBytes.$withCapacity"   = {"sl_mutbytes_capacity", "0", .Word, ""},
	"MutBytes.zeroed"          = {"sl_mutbytes_zeroed", "0", .Word, ""},
	"MutBytes.truncate"        = {"sl_mutbytes_truncate", "0 1", .Nothing, ""},
	"MutBytes.freeze"          = {"sl_mutbytes_freeze", "0", .Word, ""},
	"env.get"                  = {"sl_env_get", "0", .Some, ""},
	"stdin.readAll"            = {"sl_stdin_all", "t I", .File, ""},
	"stdin.readBytes"          = {"sl_stdin_all", "f I", .File, ""},
	"stdin.readLine"           = {"sl_stdin_line", "I", .Some, ""},
	"fs.rename"                = {"sl_fs_rename", "0 1 B", .Error, ""},
	"fs.remove"                = {"sl_fs_remove", "0 B", .Error, ""},
	"fs.mkdir"                 = {"sl_fs_mkdir", "0 B", .Error, ""},
	"fs.sync"                  = {"sl_fs_sync", "0 B", .Error, ""},
	"fs.create"                = {"sl_write_file", "0 1 #1 B", .Error, ""}, // SL_WRITE_CREATE
	"fs.append"                = {"sl_write_file", "0 1 #2 B", .Error, ""}, // SL_WRITE_APPEND
	"fs.mtime"                 = {"sl_fs_mtime", "0 @ B", .Error_With, ""},
	"fs.size"                  = {"sl_fs_size", "0 @ B", .Error_With, ""},
	"fs.realPath"              = {"sl_fs_real_path", "0 @ B", .Error_Instead, ""},
	"fs.$makeTemp"             = {"sl_fs_temp", "0 1 2 @ B", .Error_Instead, ""},
	"fs.readText"              = {"sl_read_file", "0 t B", .File, ""},
	"fs.readBytes"             = {"sl_read_file", "0 f B", .File, ""},
	"fs.readAt"                = {"sl_read_range", "0 1 2 B", .File, ""},
	"fs.list"                  = {"sl_list_dir", "0 f L B", .List_Error, ""},
	"fs.$entries"              = {"sl_list_dir", "0 t L B", .List_Error, ""},
	"fs.exists"                = {"sl_path_exists", "0 B", .Word, ""},
	"fs.isFile"                = {"sl_path_is_file", "0 B", .Word, ""},
	"fs.isDir"                 = {"sl_path_is_dir", "0 B", .Word, ""},
}

@(private = "file")
STRING_LENGTH :: 16 // in an SlString
@(private = "file")
STRING_BYTES :: 24

@(private = "file")
as_word :: proc(id: int) -> Lab_Con_Value {return {ct = &lab_con_pointer, count = 1, room = -1, words = {id, 0}}}

@(private = "file")
num :: proc(c: ^Lab_Con, #any_int v: i64) -> int {return lab_mem_const(&c.b, v)}

@(private = "file")
free :: proc(c: ^Lab_Con, object: int) {lab_con_words(c, "lab_release", {object})}

@(private = "file")
answer :: proc(c: ^Lab_Con, word: int) {lab_mem_op(&c.b, .Return, a = word)}

// What runs a call that blocks, as `fs_runner` says.
@(private = "file")
runner :: proc(c: ^Lab_Con) -> int {return c.g.tasks ? lab_entry_symbol(&c.b, "sl_blocking_fs") : num(c, 0)}

// Gives back one arm of a union that's returned by value, and what it holds if that's anything.
@(private = "file")
give_arm :: proc(c: ^Lab_Con, arm: int, word := -1) {
	out := lab_con_zeros(c, c.ret)
	u, known := c.g.lab_mem_unions[c.ret]
	if !c.ok || !known || arm >= len(u.arms) {
		c.ok = false
		return
	}
	lab_mem_op(&c.b, .Write, .Void, out.room, num(c, arm), 0, u.tag)
	if word >= 0 {
		layout, _ := lab_mem_layout(c.g, c.ret)
		if len(u.arms[arm]) != 1 {
			c.ok = false
			return
		}
		held := u.arms[arm][0].ct
		size, ok := lab_mem_layout(c.g, held)
		if !ok || size.size > 8 {
			c.ok = false
			return
		}
		lab_con_store(c, out.room, layout.payload, {ct = held, count = 1, room = -1, words = {word, 0}})
	}
	lab_con_return(c, lab_con_settle(c, out))
}

// Gives back one arm if a word is 0 and the other if not.
@(private = "file")
give_either :: proc(c: ^Lab_Con, word, zero, zero_holds, other, other_holds: int) {
	is_zero := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, word, 0))
	give_arm(c, other, other_holds)
	lab_mem_land(&c.b, is_zero)
	give_arm(c, zero, zero_holds)
}

// Reads one of a string's bytes.
@(private = "file")
byte_at :: proc(c: ^Lab_Con, s, at: int) -> int {
	return lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, lab_mem_op(&c.b, .Read, .Obj, s, value = STRING_BYTES, width = 8), at, 1), width = 1)
}

@(private = "file")
length_of :: proc(c: ^Lab_Con, s: int) -> int {return lab_mem_op(&c.b, .Read, .I64, s, value = STRING_LENGTH, width = 8)}

// The task's unwinding, 0 if it isn't.
lab_con_unwinding :: proc(c: ^Lab_Con) -> int {
	append(&c.texts, "sl_unwinding")
	return lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1, value = 2), width = 1)
}

@(private = "file")
run_one :: proc(c: ^Lab_Con, r: Run, ret: ^C_Type, inst: ^Instance, self: int) {
	out, list := -1, -1
	args := make([dynamic]Lab_Con_Value, context.temp_allocator)
	for part in strings.split(r.args, " ", context.temp_allocator) {
		if part == "" do continue
		switch part[0] {
		case 't': append(&args, as_word(num(c, 1)))
		case 'f': append(&args, as_word(num(c, 0)))
		case 'B': append(&args, as_word(runner(c)))
		case 'I': append(&args, as_word(c.g.tasks ? lab_entry_symbol(&c.b, "sl_stdin_read") : num(c, 0)))
		case 'n': append(&args, as_word(length_of(c, self)))
		case 'b': append(&args, as_word(lab_mem_op(&c.b, .Read, .I64, self, value = STRING_BYTES, width = 8)))
		case '#':
			n, _ := strconv.parse_int(part[1:])
			append(&args, as_word(num(c, n)))
		case '@':
			out = lab_mem_op(&c.b, .Room, .Obj, value = 8)
			lab_mem_op(&c.b, .Write, .Void, out, num(c, 0), 0, 8)
			append(&args, as_word(out))
		case 'L':
			list = lab_con_new_list(c, r.gives == .List ? ret : lab_box_ctype(canon(inst.ret.args[0])), num(c, 8))
			if !c.ok do return
			append(&args, as_word(list))
		case '?':
			v := c.params[part[1]-'0']
			if v.count != 2 || v.room >= 0 {
				c.ok = false
				return
			}
			tag := lab_mem_op(&c.b, .And, .I64, v.words[0], num(c, 0xff))
			append(&args, as_word(lab_con_pick(c, lab_con_is(c, tag, 0), v.words[1], num(c, max(i64)))))
		case: append(&args, c.params[part[0]-'0'])
		}
	}
	if r.gives == .File {
		ids := make([]int, len(args), context.temp_allocator)
		for v, i in args do ids[i] = v.words[0]
		lab_con_words(c, r.symbol, ids, .I64)
		c.fn.calls[len(c.fn.calls)-1].result = .Optional // both words
		text := len(c.fn.code) - 1
		give_either(c, text, 1, lab_mem_op(&c.b, .Payload, .I64, text), 0, text)
		return
	}
	gives: ^C_Type
	#partial switch r.gives {
	case .Nothing, .List:
	case .Word: gives = ret
	case: gives = &lab_con_pointer
	}
	got, ok := lab_con_call(c, r.symbol, args[:], gives)
	if !ok {
		c.ok = false
		return
	}
	for i in r.frees do free(c, c.params[i-'0'].words[0])
	word := got.words[0]
	switch r.gives {
	case .Nothing: answer(c, num(c, 0))
	case .Word:
		if got.count != 1 {
			c.ok = false
			return
		}
		got.words[0] = lab_con_narrow(c, ret, word)
		lab_con_return(c, got)
	case .List: answer(c, list)
	case .Error: give_either(c, word, 0, -1, 1, word)
	case .Error_With: give_either(c, word, 0, lab_mem_op(&c.b, .Read, .I64, out, width = 8), 1, word)
	case .Error_Instead:
		why := lab_mem_op(&c.b, .Read, .I64, out, width = 8)
		give_either(c, why, 0, word, 1, why)
	case .Some: give_either(c, word, 1, -1, 0, word)
	case .Index:
		none := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, word, num(c, 0)))
		give_arm(c, 0, word)
		lab_mem_land(&c.b, none)
		give_arm(c, 1)
	case .Found:
		give_either(c, lab_mem_op(&c.b, .And, .I64, word, num(c, 0xff)), 1, -1, 0, lab_mem_op(&c.b, .Read, .I64, out, width = 8))
	case .List_Error:
		fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, word, 0))
		free(c, list)
		give_arm(c, 1, word)
		lab_mem_land(&c.b, fine)
		give_arm(c, 0, list)
	case .File:
	}
}

// Whether it's one of these, with its body in `c`. `self` is its first parameter if that's an object.
lab_con_runs :: proc(c: ^Lab_Con, inst: ^Instance, key: string, ret: ^C_Type, self: int) -> bool {
	if r, known := runs[key]; known {
		run_one(c, r, ret, inst, self)
		return c.ok
	}
	first := len(c.params) > 0 ? c.params[0].words[0] : -1
	second := len(c.params) > 1 ? c.params[1].words[0] : -1
	switch key {
	case ".snapshot":
		// As stock's: whether `text` is what the snapshot called `name` holds, which says what differs if not, then both are let go. One that
		// differs fails the test as a failed assert does, by a quiet panic.
		if len(c.params) != 2 || !c.g.tasks do return false
		same := lab_con_words(c, "sl_snapshot", {first, second}, .I64)
		free(c, second)
		free(c, first)
		fine := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, same, num(c, 0xff)), 0))
		append(&c.texts, "a snapshot differs")
		lab_con_words(c, "sl_panic_quiet", {lab_con_where(c), lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)})
		lab_mem_land(&c.b, fine)
		answer(c, num(c, 0))
	case ".$asSame":
		// One where they differ only panics.
		if !types_equal(canon(inst.to[0]), canon(inst.to[1])) {
			lab_con_panic(c, `"__asSame"`, aprintf("`%s` isn't `%s`", type_name(inst.to[0]), type_name(inst.to[1])))
			lab_con_return(c, lab_con_settle(c, lab_con_zeros(c, ret)))
			return c.ok
		}
		if c.params[0].ct != ret do return false
		lab_con_return(c, c.params[0])
	case ".$ruleBound":
		// What a type's rule says of its `field`th field, by `which`, as builtin_body's switch has it: what nothing says, unless the rule does.
		if len(c.params) != 2 || len(inst.to) != 1 do return false
		nothing := rule_bound_words(no_bounds())
		word := num(c, nothing[7])
		for which := 6; which >= 0; which -= 1 do word = lab_con_pick(c, lab_con_is(c, second, which), num(c, nothing[which]), word)
		for bounds, i in fields_bounds(canon(inst.to[0])) {
			for n, which in rule_bound_words(bounds) {
				if n == nothing[which] do continue
				word = lab_con_pick(c, lab_con_is(c, first, i), lab_con_pick(c, lab_con_is(c, second, which), num(c, n), word), word)
			}
		}
		answer(c, word)
	case ".nameOfValue":
		out := lab_mem_op(&c.b, .Slot, .Slot, num(c, 0))
		lab_con_named(c, out, inst.params[0], c.params[0])
		if !c.ok do return false
		if !param_borrowed(inst.f, 0) do lab_con_count(c, c.params[0], false)
		answer(c, lab_mem_op(&c.b, .Load, .I64, out))
	case "env.$name":
		name := lab_con_words(c, "sl_out_env_name", {first}, .I64)
		lab_con_return(c, lab_con_option(c, ret, lab_con_pick(c, lab_con_is(c, name, 0), num(c, 1), num(c, 0)), name))
	case ".hashOf":
		if len(c.params) != 1 do return false
		made, ok := lab_con_call(c, aprintf("hash_%d", c.params[0].ct.id), {c.params[0]}, lab_box_ctype(t_int))
		if !ok do return false
		lab_con_count(c, c.params[0], false)
		answer(c, lab_mem_op(&c.b, .And, .I64, made.words[0], num(c, max(i64))))
	case ".$same":
		c.fn.params[self], c.fn.code[self].kind = .I64, .I64
		same := lab_mem_op(&c.b, .Eq, .Bool, first, second)
		free(c, first)
		free(c, second)
		lab_con_yes(c, same)
	case ".$locals":
		held := -1
		if c.g.tasks do held = lab_con_words(c, "sl_task_locals", {}, .I64)
		else do held = lab_mem_op(&c.b, .Read, .I64, lab_entry_object(c, "sl_locals"), width = 8)
		free_none := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, held, 0))
		lab_con_words(c, "lab_retain", {held})
		lab_mem_land(&c.b, free_none)
		give_either(c, held, 1, -1, 0, held)
	case ".$setLocals":
		v := c.params[0]
		if v.count != 2 || v.room >= 0 do return false
		next := lab_con_pick(c, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, v.words[0], num(c, 0xff)), 0), v.words[1], num(c, 0))
		if c.g.tasks {
			// From any thread that sets one, so through tasks.c, atomically.
			lab_con_words(c, "sl_offer_frames_for_core", {lab_entry_symbol(&c.b, "frames_for_core")})
			lab_con_words(c, "sl_task_set_locals", {next})
		} else {
			slot := lab_entry_object(c, "sl_locals")
			was := lab_mem_op(&c.b, .Read, .I64, slot, width = 8)
			lab_mem_op(&c.b, .Write, .Void, slot, next, width = 8)
			free(c, was)
		}
		answer(c, num(c, 0))
	case ".$shownDepth":
		if c.g.tasks {
			answer(c, lab_con_words(c, "sl_task_shown", {first}, .I64))
		} else {
			slot := lab_entry_object(c, "sl_shown_depth")
			depth := lab_mem_op(&c.b, .Offset, .I64, lab_mem_op(&c.b, .Read, .I64, slot, width = 8), first, 1)
			lab_mem_op(&c.b, .Write, .Void, slot, depth, width = 8)
			answer(c, depth)
		}
	case "Weak.new": answer(c, lab_con_words(c, "sl_weak_new", {first}, .I64))
	case "Weak.get":
		held := lab_con_words(c, "sl_weak_get", {first}, .I64)
		give_either(c, held, 1, -1, 0, held)
	case "float.fromBits32":
		fits := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Ult, .Bool, first, num(c, 1 << 32)))
		b := lab_mem_op(&c.b, .Room, .Obj, value = LAB_BUILDER_SIZE)
		lab_con_words(c, "sl_b_init", {b})
		lab_con_words(c, "sl_b_int", {b, first})
		append(&c.texts, " isn't the bits of a binary32, which go from 0 to 4294967295")
		lab_con_words(c, "sl_b_text", {b, lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)})
		why := lab_con_words(c, "sl_b_finish", {b}, .I64)
		lab_con_words(c, c.g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {lab_con_where(c), why})
		lab_mem_land(&c.b, fits)
		narrow := lab_mem_op(&c.b, .And, .I64, first, num(c, 0xffff_ffff))
		lab_con_return(c, {ct = ret, count = 1, room = -1, words = {lab_con_change(c, narrow, 2, 4, 8), 0}})
	case "MutBytes.push", "MutBytes.$push2", "MutBytes.$push4", "MutBytes.$push8":
		if self < 0 do return false
		n := len(c.params) - 1
		for v in c.params[1:] do fits_a_byte(c, v.words[0])
		length := length_of(c, self)
		left := lab_mem_op(&c.b, .Offset, .I64, lab_mem_op(&c.b, .Read, .I64, self, value = STRING_BYTES + 8, width = 8), length, -1)
		enough := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, left, num(c, n)))
		full := lab_con_words(c, "sl_mutbytes_reserve", {self, num(c, n)}, .I64)
		room := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, full, num(c, 0xff)), 0))
		answer(c, num(c, 0))
		lab_mem_land(&c.b, enough)
		lab_mem_land(&c.b, room)
		end := lab_mem_op(&c.b, .Offset, .Obj, lab_mem_op(&c.b, .Read, .Obj, self, value = STRING_BYTES, width = 8), length, 1)
		for v, i in c.params[1:] do lab_mem_op(&c.b, .Write, .Void, end, v.words[0], i64(i), 1)
		lab_mem_op(&c.b, .Write, .Void, self, lab_mem_op(&c.b, .Offset, .I64, length, num(c, 1), i64(n)), STRING_LENGTH, 8)
		answer(c, num(c, 0))
	case "MutBytes.set":
		if self < 0 do return false
		length := length_of(c, self)
		inside := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Ult, .Bool, second, length))
		lab_con_words(c, "sl_bytes_index_unfit", {lab_con_where(c), second, length})
		lab_con_never_back(c)
		answer(c, num(c, 0))
		lab_mem_land(&c.b, inside)
		value := c.params[2].words[0]
		fits_a_byte(c, value)
		lab_mem_op(&c.b, .Write, .Void, lab_mem_op(&c.b, .Offset, .Obj, lab_mem_op(&c.b, .Read, .Obj, self, value = STRING_BYTES, width = 8), second, 1), value, width = 1)
		answer(c, num(c, 0))
	case ".$mark": answer(c, num(c, 0))
	case "stdin.readFromC":
		// As stock's: in a program with tasks, what C reads of stdin with `sl_stdin_byte` waits as `readLine` does, parking only its task.
		if c.g.tasks {
			for hook in ([][2]string{{"sl_stdin_wait_hook", "sl_stdin_wait"}, {"sl_stdin_read_hook", "sl_stdin_read"}}) {
				append(&c.b.texts, hook[0])
				lab_mem_op(&c.b, .Write, .Void, lab_mem_op(&c.b, .Symbol, .Obj, len(c.b.texts) - 1), lab_entry_symbol(&c.b, hook[1]), 0, 8)
			}
		}
		answer(c, num(c, 0))
	case ".$absent": answer(c, lab_entry_symbol(&c.b, "sl_absent"))
	case ".$isAbsent":
		if self >= 0 do c.fn.params[self], c.fn.code[self].kind = .I64, .I64 // only its address is looked at
		lab_con_yes(c, lab_mem_op(&c.b, .Eq, .Bool, first, lab_entry_symbol(&c.b, "sl_absent")))
	case ".$cancelHeld", "Char.code", "float.bits", "float.fromBits":
		// The same bits, and all of them.
		word := key == "Char.code" ? lab_mem_op(&c.b, .And, .I64, first, num(c, 0xffff_ffff)) : first
		lab_con_return(c, {ct = ret, count = 1, room = -1, words = {word, 0}})
	case ".$cancelState", ".$cancelRun":
		args := key == ".$cancelRun" ? []int{first, second} : []int{first}
		why := lab_mem_op(&c.b, .And, .I64, lab_con_words(c, key == ".$cancelRun" ? "sl_cancel_run" : "sl_cancel_state", args, .I64), num(c, 0xff))
		if key == ".$cancelRun" do free(c, second)
		free(c, first)
		answer(c, why)
	case ".$atomRead", ".$atomReadDone":
		if self < 0 do return false
		flags := lab_mem_op(&c.b, .Read, .I64, self, value = 4, width = 2) // SlObj.flags
		alone := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, flags, num(c, 1)), 0)) // SL_SHARED
		lab_con_words(c, key == ".$atomRead" ? "sl_atom_value_lock" : "sl_atom_value_unlock", {self})
		lab_mem_land(&c.b, alone)
		free(c, self)
		answer(c, num(c, 0))
	case ".$markShared":
		if self < 0 do return false
		append(&c.texts, "sl_share_loudly")
		share := lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1)
		// Atomic, as C reads it: the runtime sets it while other threads run (ThreadSanitizer saw that in tests/cache).
		none := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_mem_op(&c.b, .Read, .I64, share, 1, width = 8), 0))
		// Once it's set it stays.
		if _, ok := lab_con_call(c, "", {as_word(self)}, nil, lab_mem_op(&c.b, .Read, .Obj, share, 1, width = 8)); !ok do return false
		lab_mem_land(&c.b, none)
		free(c, self)
		answer(c, num(c, 0))
	case "Scope.spawn":
		if len(c.params) > 2 {
			v := c.params[2]
			if v.count != 2 || v.room >= 0 do return false
			here := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, v.words[0], num(c, 0xff)), 0))
			lab_con_words(c, "sl_spawn_on", {first, second, v.words[1]})
			free(c, first)
			answer(c, num(c, 0))
			lab_mem_land(&c.b, here)
		}
		lab_con_words(c, "sl_scope_spawn", {first, second})
		free(c, first)
		answer(c, num(c, 0))
	case "fs.writeText":
		if len(c.params) != 3 do return false
		plain := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, c.params[2].words[0], num(c, 0xff)), 0))
		why := lab_con_words(c, "sl_write_atomic", {first, second, runner(c)}, .I64)
		give_either(c, why, 0, -1, 1, why)
		lab_mem_land(&c.b, plain)
		why = lab_con_words(c, "sl_write_file", {first, second, num(c, 0), runner(c)}, .I64) // SL_WRITE_OVER
		give_either(c, why, 0, -1, 1, why)
	case "fs.$run":
		if self < 0 do return false
		job := lab_mem_op(&c.b, .Read, .I64, self, value = 16, width = 8) // SlHandle.handle
		done :: proc(c: ^Lab_Con, handle: ^C_Type, object: int) {
			if handle.drop != "" do lab_con_words(c, handle.drop, {object})
			else do free(c, object)
		}
		if c.g.tasks {
			truth :: proc(c: ^Lab_Con, symbol: string, args: []int) -> int {
				return lab_mem_op(&c.b, .And, .I64, lab_con_words(c, symbol, args, .I64), num(c, 0xff))
			}
			fresh := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, truth(c, "sl_fs_job_begun", {job}), 0))
			held := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, truth(c, "sl_task_held", {}), 0))
			lab_con_words(c, "sl_yield", {})
			fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_con_unwinding(c), 0))
			done(c, c.params[0].ct, self)
			answer(c, num(c, 0))
			for at in ([3]int{fresh, held, fine}) do lab_mem_land(&c.b, at)
		}
		more := lab_mem_op(&c.b, .And, .I64, lab_con_words(c, "sl_fs_job_run", {job, runner(c)}, .I64), num(c, 0xff))
		done(c, c.params[0].ct, self)
		answer(c, more)
	case "string.byteAt", "string.charAt", "Bytes.at", "MutBytes.at":
		if self < 0 do return false
		length := length_of(c, self)
		outside := lab_con_outside(c, second, length)
		b := byte_at(c, self, second)
		wide := key == "string.charAt" ? lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, b, num(c, 0x80))) : 0
		answer(c, b)
		for at in outside do lab_mem_land(&c.b, at)
		if wide != 0 do lab_mem_land(&c.b, wide)
		switch key {
		case "string.byteAt": answer(c, lab_con_words(c, "sl_string_byte_at", {self, second}, .I64))
		case "string.charAt": answer(c, lab_con_narrow(c, ret, lab_con_words(c, "sl_string_char_at", {self, second}, .I64)))
		case:
			lab_con_words(c, "sl_bytes_index_unfit", {lab_con_where(c), second, length})
			lab_con_never_back(c)
			answer(c, num(c, 0))
		}
	case "string.checkOffset":
		if self < 0 do return false
		at_end := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, second, length_of(c, self)))
		lab_con_words(c, "sl_string_char_at", {self, second}, .I64)
		lab_mem_land(&c.b, at_end)
		answer(c, num(c, 0))
	case "string.peek":
		// What's a character's first byte has one there, so charAt's own can read it.
		if self < 0 do return false
		outside := lab_con_outside(c, second, length_of(c, self))
		inside := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, byte_at(c, self, second), num(c, 0xc0)), 0x80))
		give_arm(c, 0, lab_con_words(c, "sl_string_char_at", {self, second}, .I64))
		for at in outside do lab_mem_land(&c.b, at)
		lab_mem_land(&c.b, inside)
		give_arm(c, 1)
	case "Char.fromCode":
		less :: proc(c: ^Lab_Con, a, b: int) -> int {return lab_mem_op(&c.b, .Lt, .Bool, a, b)}
		below := lab_mem_op(&c.b, .When, .Void, less(c, first, num(c, 0)))
		above := lab_mem_op(&c.b, .When, .Void, less(c, num(c, 0x10ffff), first))
		low := lab_mem_op(&c.b, .When, .Void, less(c, first, num(c, 0xd800)))
		surrogate := lab_mem_op(&c.b, .When, .Void, less(c, first, num(c, 0xe000)))
		lab_mem_land(&c.b, low)
		give_arm(c, 0, first)
		for at in ([3]int{below, above, surrogate}) do lab_mem_land(&c.b, at)
		give_arm(c, 1)
	case "Bytes.toText":
		if self < 0 do return false
		valid := lab_con_words(c, "sl_utf8_valid", {lab_mem_op(&c.b, .Read, .I64, self, value = STRING_BYTES, width = 8), length_of(c, self)}, .I64)
		wrong := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, valid, num(c, 0xff)), 0))
		give_arm(c, 0, self)
		lab_mem_land(&c.b, wrong)
		free(c, self)
		give_arm(c, 1)
	case "MutBytes.pushAll":
		if self < 0 do return false
		c.fn.params[second], c.fn.code[second].kind = .Obj, .Obj
		// The bytes are read after making room, as both can be the same one.
		full := lab_con_words(c, "sl_mutbytes_reserve", {self, length_of(c, second)}, .I64)
		no := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, full, num(c, 0xff)), 0))
		more := length_of(c, second)
		none := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, num(c, 0), more))
		end := lab_mem_op(&c.b, .Offset, .I64, lab_mem_op(&c.b, .Read, .I64, self, value = STRING_BYTES, width = 8), length_of(c, self), 1)
		lab_con_words(c, "memcpy", {end, lab_mem_op(&c.b, .Read, .I64, second, value = STRING_BYTES, width = 8), more})
		lab_mem_land(&c.b, none)
		lab_mem_op(&c.b, .Write, .Void, self, lab_mem_op(&c.b, .Offset, .I64, length_of(c, self), length_of(c, second), 1), STRING_LENGTH, 8)
		lab_mem_land(&c.b, no)
		answer(c, num(c, 0))
	// A fixture for the whole run, which runtime/sl_tests.c asks the broker for and hosts, as RUN_FIXTURE_RUNTIME does.
	case ".$fixtureUse":
		if !lab_testing do return false
		failed := lab_con_words(c, "sl_lab_fixture_asked", {first}, .I64)
		free(c, first)
		said := lab_con_words(c, "sl_lab_fixture_said", {}, .I64)
		give_either(c, lab_mem_op(&c.b, .And, .I64, failed, num(c, 0xffff_ffff)), 0, said, 1, said)
	case ".$fixtureHostGive":
		if !lab_testing do return false
		lab_con_words(c, "sl_lab_host_give", {first}, .I64)
		free(c, first)
		give_arm(c, 0)
	case ".$fixtureHostSkip":
		if !lab_testing do return false
		lab_con_words(c, "sl_lab_host_skip", {first}, .I64)
		give_arm(c, 1, first)
	case ".bench":
		if !lab_testing || len(c.params) != 2 do return false
		lab_con_bench(c, inst, first, second) or_return
	case ".catchPanic":
		if self < 0 do return false
		held := lab_box_ctype(inst.ret.args[0])
		v, ok := lab_con_call(c, "", {as_word(self)}, held, lab_mem_op(&c.b, .Read, .Obj, self, value = 16, width = 8)) // SlClosure.fn
		if !ok do return false
		free(c, self)
		fine := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, lab_con_unwinding(c), 2)) // SL_UNWIND_PANIC
		lab_con_count(c, v, false)
		give_arm(c, 1, lab_con_words(c, "sl_take_panic", {}, .I64))
		lab_mem_land(&c.b, fine)
		out := lab_con_zeros(c, ret)
		u, known := c.g.lab_mem_unions[ret]
		layout, laid := lab_mem_layout(c.g, ret)
		if !c.ok || !known || !laid do return false
		// `void` has a byte of its own in C, which says nothing.
		if len(u.arms[0]) == 1 && u.arms[0][0].ct == held do lab_con_store(c, out.room, layout.payload, v)
		else if inst.ret.args[0].kind != .Void do return false
		lab_con_return(c, lab_con_settle(c, out))
	case "float.bits32":
		lab_con_return(c, {ct = ret, count = 1, room = -1, words = {lab_mem_op(&c.b, .And, .I64, lab_con_change(c, first, 2, 8, 4), num(c, 0xffff_ffff)), 0}})
	case "float.roundToInt":
		float := lab_box_ctype(t_float)
		x, ok := lab_con_call(c, "round", {c.params[0]}, float)
		if !ok do return false
		high := f64(u64(1) << 63)
		under := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Float, .Bool, lab_con_double(c, -high), x.words[0], LAB_FLOAT_LE, 8))
		over := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Float, .Bool, x.words[0], lab_con_double(c, high), LAB_FLOAT_LT, 8))
		answer(c, lab_con_change(c, x.words[0], 1, 8, 8))
		lab_mem_land(&c.b, under)
		lab_mem_land(&c.b, over)
		append(&c.texts, "int")
		name := lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)
		if _, said := lab_con_call(c, "sl_float_unfit", {as_word(lab_con_where(c)), x, as_word(name)}, nil); !said do return false
		answer(c, num(c, 0))
	case ".debug":
		if len(c.params) > 1 {
			out := lab_con_cut_debug(c, inst) or_return
			answer(c, out)
			break
		}
		if debug_both() do return false
		if self >= 0 do c.fn.params[self], c.fn.code[self].kind = .I64, .I64 // it's only passed on
		b, into := builder(c)
		lab_con_show(c, into, inst.to[0], c.params[0], inside = true, plain = true)
		lab_con_count(c, c.params[0], false)
		answer(c, lab_con_words(c, "sl_b_finish", {b}, .I64))
	case "Bytes.new":
		list := list_of(c, self)
		if !c.ok do return false
		made := lab_con_words(c, "sl_bytes_of", {lab_mem_op(&c.b, .Read, .I64, self, value = list.length_at + 16, width = 8), list.length}, .I64)
		free(c, self)
		answer(c, made)
	case "List.join", "Bytes.join":
		list := list_of(c, self)
		if !c.ok do return false
		b, into := builder(c)
		at, i := each(c, list.length)
		if key == "List.join" {
			one := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, i, 0))
			lab_con_words(c, "sl_b_string", {into, second})
			lab_mem_land(&c.b, one)
		}
		item := lab_con_load(c, lab_con_item(c, self, list.length_at, i, list.item), 0, list.item)
		if key == "List.join" do lab_con_show(c, into, inst.params[0].args[0], item, inside = false, plain = true)
		else do lab_con_words(c, "sl_b_string", {into, item.words[0]})
		next(c, at, i)
		answer(c, lab_con_words(c, "sl_b_finish", {b}, .I64))
	case "List.sortedBy": return sorted_by(c, inst, ret, self)
	case "MutMap.clear", "MutSet.clear":
		self_type := inst.params[0]
		value := len(self_type.args) > 1 ? self_type.args[1] : t_void
		shape, shaped := lab_con_shape_of(c.g, c.params[0].ct)
		t, ok := lab_con_table_of(c.g, c.params[0].ct, lab_box_ctype(self_type.args[0]), lab_box_ctype(value))
		if !ok || !shaped || self < 0 do return false
		walk := lab_con_walk(c, t, self)
		lab_con_count(c, lab_con_load(c, walk.entry, 0, t.key), false)
		if key == "MutMap.clear" do lab_con_count(c, lab_con_load(c, walk.entry, t.value_at, t.value), false)
		lab_con_walked(c, walk)
		zero := num(c, 0)
		for at in ([2]i64{0, 8}) do lab_mem_op(&c.b, .Write, .Void, self, zero, t.at + at, 8) // its length, and how many are used
		room := lab_mem_op(&c.b, .Read, .I64, self, value = t.at + 32, width = 8)
		keyed := lab_mem_op(&c.b, .Read, .I64, self, value = t.at + 56 + (shape.counts ? 8 : 0), width = 1)
		empty := lab_con_pick(c, lab_con_is(c, keyed, 0), num(c, 0xff), num(c, 0xfe))
		lab_con_words(c, "memset", {lab_mem_op(&c.b, .Read, .I64, self, value = t.at + 40, width = 8), empty, lab_mem_op(&c.b, .Offset, .I64, zero, room, 4)})
		fill := lab_mem_op(&c.b, .Read, .I64, self, value = t.at + 48, width = 8)
		none := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, fill, 0))
		lab_con_words(c, "memset", {fill, zero, lab_mem_op(&c.b, .Shr, .I64, room, num(c, 6))}) // SL_TABLE_FILL_BYTES
		lab_mem_land(&c.b, none)
		answer(c, num(c, 0))
	case "Result.expect":
		held, at := union_arm(c, c.params[0].ct, 0)
		why, why_at := union_arm(c, c.params[0].ct, 1)
		if !c.ok || held != ret do return false
		room := lab_con_room(c, c.params[0])
		place := lab_con_where(c)
		wrong := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, lab_mem_op(&c.b, .Read, .I64, room, width = c.g.lab_mem_unions[c.params[0].ct].tag), 0))
		free(c, second)
		lab_con_return(c, lab_con_load(c, room, at, ret))
		lab_mem_land(&c.b, wrong)
		b, into := builder(c)
		lab_con_words(c, "sl_b_string", {into, second})
		lab_con_say(c, into, ": ")
		err := lab_con_load(c, room, why_at, why)
		lab_con_show(c, into, inst.params[0].args[1], err, inside = false, plain = true)
		if c.g.tasks {
			fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_con_unwinding(c), 0))
			lab_con_words(c, "sl_b_free", {b})
			lab_con_count(c, err, false)
			free(c, second)
			lab_con_return(c, lab_con_settle(c, lab_con_zeros(c, ret)))
			lab_mem_land(&c.b, fine)
		}
		lab_con_count(c, err, false)
		free(c, second)
		lab_con_words(c, c.g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {place, lab_con_words(c, "sl_b_finish", {b}, .I64)})
		lab_con_return(c, lab_con_settle(c, lab_con_zeros(c, ret)))
	case: return false
	}
	return c.ok
}

@(private = "file")
List_Of :: struct {item: ^C_Type, length_at: i64, length: int}

@(private = "file")
list_of :: proc(c: ^Lab_Con, self: int) -> (list: List_Of) {
	layout, known := c.g.lab_list_layouts[lab_layout_id(c.params[0].ct.id)]
	if !known || self < 0 {
		c.ok = false
		return
	}
	list.item, list.length_at = layout.item, layout.room ? 24 : 16
	list.length = lab_mem_op(&c.b, .Read, .I64, self, value = list.length_at, width = 8)
	return
}

// What one arm of a by-value union holds, and where.
@(private = "file")
union_arm :: proc(c: ^Lab_Con, ct: ^C_Type, arm: int) -> (held: ^C_Type, at: int) {
	u, known := c.g.lab_mem_unions[ct]
	layout, ok := lab_mem_layout(c.g, ct)
	if !known || !ok || arm >= len(u.arms) || len(u.arms[arm]) != 1 {
		c.ok = false
		return
	}
	return u.arms[arm][0].ct, layout.payload
}

// A new SlBuilder, and its address as a word.
@(private = "file")
builder :: proc(c: ^Lab_Con) -> (b, into: int) {
	b = lab_mem_op(&c.b, .Room, .Obj, value = LAB_BUILDER_SIZE)
	lab_con_words(c, "sl_b_init", {b})
	place := lab_mem_op(&c.b, .Room, .Obj, value = 8)
	lab_mem_op(&c.b, .Write, .Void, place, b, 0, 8)
	return b, lab_mem_op(&c.b, .Read, .I64, place, width = 8)
}

@(private = "file")
Each :: struct {at, head, done: int}

// From 0 up to a count.
@(private = "file")
each :: proc(c: ^Lab_Con, count: int) -> (e: Each, i: int) {
	e.at = lab_mem_op(&c.b, .Slot, .Slot, num(c, 0))
	e.head = lab_mem_op(&c.b, .Loop)
	i = lab_mem_op(&c.b, .Load, .I64, e.at)
	e.done = lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, i, count))
	return
}

@(private = "file")
next :: proc(c: ^Lab_Con, e: Each, i: int) {
	lab_mem_op(&c.b, .Store, .Void, e.at, lab_mem_op(&c.b, .Offset, .I64, i, num(c, 1), 1))
	back := lab_mem_op(&c.b, .Jump)
	c.fn.code[back].target = e.head
	lab_mem_land(&c.b, e.done)
}

// Merges the places of keys until they're in order, as sl_sort_order does: what's at `order_at` of `keys` starts as 0, 1, 2 and so on, with as
// much room again after it. Returns where the places in order are.
@(private = "file")
merge_sort :: proc(c: ^Lab_Con, keys, length, order_at: int, key_size: int, key_ct: ^C_Type, compare: string) -> int {
	variable :: proc(c: ^Lab_Con, v: int) -> int {return lab_mem_op(&c.b, .Slot, .Slot, v)}
	get :: proc(c: ^Lab_Con, at: int) -> int {return lab_mem_op(&c.b, .Load, .I64, at)}
	set :: proc(c: ^Lab_Con, at, v: int) {lab_mem_op(&c.b, .Store, .Void, at, v)}
	plus :: proc(c: ^Lab_Con, a, b: int) -> int {return lab_mem_op(&c.b, .Offset, .I64, a, b, 1)}
	least :: proc(c: ^Lab_Con, a, b: int) -> int {return lab_con_pick(c, lab_mem_op(&c.b, .Lt, .Bool, a, b), a, b)}
	place :: proc(c: ^Lab_Con, keys, from, i: int) -> int {return lab_mem_op(&c.b, .Offset, .Obj, keys, lab_mem_op(&c.b, .Offset, .I64, from, i, 8), 1)}
	// A loop for as long as one is below another.
	While :: struct {head, done: int}
	begin :: proc(c: ^Lab_Con, at, limit: int) -> (w: While, v: int) {
		w.head = lab_mem_op(&c.b, .Loop)
		v = get(c, at)
		w.done = lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, v, limit))
		return
	}
	end :: proc(c: ^Lab_Con, w: While) {
		back := lab_mem_op(&c.b, .Jump)
		c.fn.code[back].target = w.head
		lab_mem_land(&c.b, w.done)
	}
	zero, one := num(c, 0), num(c, 1)
	width, low_at, left, right, to, from_right := variable(c, one), variable(c, zero), variable(c, zero), variable(c, zero), variable(c, zero), variable(c, zero)
	order := variable(c, order_at)
	spare := variable(c, lab_mem_op(&c.b, .Offset, .I64, order_at, plus(c, length, one), 8))

	widths, w := begin(c, width, length)
	set(c, low_at, zero)
	runs, lo := begin(c, low_at, length)
	mid := least(c, plus(c, lo, w), length)
	hi := least(c, lab_mem_op(&c.b, .Offset, .I64, lo, w, 2), length)
	set(c, left, lo)
	set(c, right, mid)
	set(c, to, lo)
	merge, k := begin(c, to, hi)
	i, j := get(c, left), get(c, right)
	now, next_one := get(c, order), get(c, spare)
	set(c, from_right, one)
	no_left := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, i, mid))
	set(c, from_right, zero)
	no_right := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, j, hi))
	pair: [2]Lab_Con_Value
	for at, n in ([2]int{j, i}) {
		which := lab_mem_op(&c.b, .Read, .I64, place(c, keys, now, at), width = 8)
		pair[n] = lab_con_load(c, lab_mem_op(&c.b, .Offset, .Obj, keys, which, i64(key_size)), 0, key_ct)
	}
	if !c.ok do return 0
	told, ok := lab_con_call(c, compare, pair[:], lab_box_ctype(t_int))
	if !ok {
		c.ok = false
		return 0
	}
	before := lab_mem_op(&c.b, .Lt, .Bool, lab_mem_op(&c.b, .Extend, .I64, told.words[0], value = 1, width = 4), zero)
	set(c, from_right, lab_con_pick(c, before, one, zero))
	lab_mem_land(&c.b, no_left)
	lab_mem_land(&c.b, no_right)
	took := get(c, from_right)
	moved := lab_mem_op(&c.b, .Read, .I64, place(c, keys, now, lab_con_pick(c, lab_con_is(c, took, 1), j, i)), width = 8)
	lab_mem_op(&c.b, .Write, .Void, place(c, keys, next_one, k), moved, 0, 8)
	set(c, right, plus(c, j, took))
	set(c, left, lab_mem_op(&c.b, .Offset, .I64, plus(c, i, one), took, -1))
	set(c, to, plus(c, k, one))
	end(c, merge)
	set(c, low_at, lab_mem_op(&c.b, .Offset, .I64, lo, w, 2))
	end(c, runs)
	was := get(c, order)
	set(c, order, get(c, spare))
	set(c, spare, was)
	set(c, width, plus(c, w, w))
	end(c, widths)
	return get(c, order)
}

// Works out every key here. The runtime orders them if they're of a kind it knows, and they're ordered here if not.
@(private = "file")
sorted_by :: proc(c: ^Lab_Con, inst: ^Instance, ret: ^C_Type, self: int) -> bool {
	by := inst.to[len(inst.to)-1]
	key_ct := lab_box_ctype(by)
	// The runtime has direct orders for these three keys. Strict builds
	// never ask the text generator for a comparison function.
	compare, kind := "", -1 // in SlSortKey
	if c.g.ir_only == nil do compare = cmp_fn(by)
	else if order := c.g.ir_only.orders[lab_ir_order_id(by)]; order != nil do compare = order.name
	for t, i in ([3]^Type{t_int, t_float, t_string}) {
		base := lab_box_ctype(t)
		if c.g.ir_only != nil ? key_ct == base && order_method(by) == nil : compare == tprintf("cmp_%d", base.id) do kind = i
	}
	list := list_of(c, self)
	layout, fits := lab_mem_layout(c.g, key_ct)
	if kind < 0 && compare == "" || c.g.ir_only == nil && key_ct.name == "SlDecimal" || !fits || !c.ok do return false
	size := layout.size
	closure := c.params[1].words[0]
	c.fn.params[closure], c.fn.code[closure].kind = .Obj, .Obj
	made := lab_con_words(c, "sl_buf_alloc", {lab_mem_op(&c.b, .Offset, .I64, num(c, size + 16), list.length, i64(size + 16))}, .I64)
	there := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, made, 0))
	lab_con_words(c, "abort", {})
	lab_mem_land(&c.b, there)
	place := lab_mem_op(&c.b, .Room, .Obj, value = 8)
	lab_mem_op(&c.b, .Write, .Void, place, made, 0, 8)
	keys := lab_mem_op(&c.b, .Read, .Obj, place, width = 8)
	key_at :: proc(c: ^Lab_Con, keys, i, size: int) -> int {return lab_mem_op(&c.b, .Offset, .Obj, keys, i, i64(size))}
	order_at := lab_mem_op(&c.b, .Offset, .I64, num(c, size), list.length, i64(size))

	ask, i := each(c, list.length)
	item := lab_con_load(c, lab_con_item(c, self, list.length_at, i, list.item), 0, list.item)
	if !c.ok do return false
	lab_con_count(c, item, true)
	key, ok := lab_con_call(c, "", {as_word(closure), item}, key_ct, lab_mem_op(&c.b, .Read, .Obj, closure, value = 16, width = 8)) // SlClosure.fn
	if !ok do return false
	lab_con_store(c, key_at(c, keys, i, size), 0, key)
	if kind < 0 do lab_mem_op(&c.b, .Write, .Void, lab_mem_op(&c.b, .Offset, .Obj, keys, lab_mem_op(&c.b, .Offset, .I64, order_at, i, 8), 1), i, 0, 8)
	if c.g.tasks {
		fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_con_unwinding(c), 0))
		if key_ct.rc {
			drop, j := each(c, lab_mem_op(&c.b, .Offset, .I64, i, num(c, 1), 1))
			lab_con_count(c, lab_con_load(c, key_at(c, keys, j, size), 0, key_ct), false)
			next(c, drop, j)
		}
		lab_con_words(c, "sl_buf_free", {keys})
		answer(c, num(c, 0))
		lab_mem_land(&c.b, fine)
	}
	next(c, ask, i)

	order: int
	if kind >= 0 do order = lab_con_words(c, "sl_sort_order", {keys, list.length, num(c, kind)}, .Obj)
	else do order = lab_mem_op(&c.b, .Offset, .Obj, keys, merge_sort(c, keys, list.length, order_at, size, key_ct, compare), 1)
	out := lab_con_new_list(c, ret, list.length)
	if !c.ok do return false
	put, n := each(c, list.length)
	from := lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, order, n, 8), width = 8)
	moved := lab_con_load(c, lab_con_item(c, self, list.length_at, from, list.item), 0, list.item)
	lab_con_count(c, moved, true)
	lab_con_push(c, out, ret, moved)
	if key_ct.rc do lab_con_count(c, lab_con_load(c, key_at(c, keys, n, size), 0, key_ct), false)
	next(c, put, n)
	lab_con_words(c, "sl_buf_free", {keys})
	answer(c, out)
	return c.ok
}

@(private = "file")
fits_a_byte :: proc(c: ^Lab_Con, value: int) {
	fits := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Ult, .Bool, value, num(c, 256)))
	lab_con_words(c, "sl_byte_unfit", {lab_con_where(c), value})
	lab_con_never_back(c)
	answer(c, num(c, 0))
	lab_mem_land(&c.b, fits)
}

// The address of something with a name, to read and write through.
@(private = "file")
lab_entry_object :: proc(c: ^Lab_Con, name: string) -> int {
	append(&c.texts, name)
	return lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1)
}

// Passes an unnamed union on to what its member goes to, or what could be one to the member that it looks like.
lab_con_arms :: proc(c: ^Lab_Con, choice: Builtin_Choice, ret: ^C_Type) -> ^Lab_Function {
	tag, u_at, room := 0, 0, -1
	of := c.params[0]
	u, known := c.g.lab_mem_unions[of.ct]
	if choice.asks != "" {
		for p in c.params do lab_con_count(c, p, true)
		takes := lab_box_ctype(t_int)
		kind, ok := lab_con_call(c, choice.asks, {c.params[0], c.params[1], {ct = takes, count = 1, room = -1, words = {num(c, choice.takes), 0}}}, takes)
		if !ok do return nil
		tag = kind.words[0]
	} else {
		layout, laid := lab_mem_layout(c.g, of.ct)
		if !known || !laid || u.tag == 0 do return nil
		room, u_at = of.room, layout.payload
		if room < 0 {
			room = lab_mem_op(&c.b, .Room, .Obj, value = i64(8*of.count))
			for j in 0 ..< of.count do lab_mem_op(&c.b, .Write, .Void, room, of.words[j], i64(8*j), 8)
		}
		tag = lab_mem_op(&c.b, .Read, .I64, room, value = 0, width = u.tag)
	}
	for arm in choice.arms {
		other := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, tag, arm.at))
		args := make([]Lab_Con_Value, len(c.params))
		copy(args, c.params)
		if arm.member >= 0 {
			if arm.member >= len(u.arms) || len(u.arms[arm.member]) != 1 do return nil
			args[0] = lab_con_load(c, room, u_at, u.arms[arm.member][0].ct)
		}
		if !c.ok || len(args) != len(arm.target.params) do return nil
		for p, i in arm.target.params do if lab_box_ctype(p) != args[i].ct do return nil
		out, ok := lab_con_call(c, arm.target.name, args, lab_box_ctype(arm.target.ret))
		if ok && arm.convert != "" {
			if !lab_verify_name(arm.convert, "") do return nil
			out, ok = lab_con_call(c, arm.convert, {out}, ret)
		}
		if !ok || out.ct != ret do return nil
		lab_con_return(c, out)
		lab_mem_land(&c.b, other)
	}
	if choice.asks != "" {
		for p in c.params do lab_con_count(c, p, false)
		give_arm(c, 1)
	} else if ret.name == "SlUnit" || ret.heap do answer(c, num(c, 0)) // it's one of those
	else do lab_con_return(c, lab_con_settle(c, lab_con_zeros(c, ret)))
	return c.ok ? lab_con_end(c) : nil
}

// `bench(label) { work }`: in a test, `work` once. In `sloppy test --bench`'s program, runtime/counters.c's loop, as the C backend writes it:
// `while (sl_bench_more(b)) { run once }`, with sl_bench_more's look at the runs left before the clock written here, so a run costs what it
// does there. A run that panics ends it, and the test then fails; without tasks it ends the run, as the C backend's does.
@(private = "file")
lab_con_bench :: proc(c: ^Lab_Con, inst: ^Instance, label, work: int) -> bool {
	held := lab_box_ctype(canon(inst.params[1]).ret)
	// The closure is read through, as the label is.
	c.fn.params[work], c.fn.code[work].kind = .Obj, .Obj
	run :: proc(c: ^Lab_Con, work: int, held: ^C_Type) -> bool {
		v := lab_con_call(c, "", {as_word(work)}, held, lab_mem_op(&c.b, .Read, .Obj, work, value = 16, width = 8)) or_return // SlClosure.fn
		lab_con_count(c, v, false)
		return true
	}
	if !test_bench {
		run(c, work, held) or_return
	} else {
		b := lab_con_words(c, "sl_bench_start", {lab_mem_op(&c.b, .Read, .I64, label, value = STRING_BYTES, width = 8), length_of(c, label)}, .Obj)
		finished := lab_mem_op(&c.b, .Slot, .Slot, num(c, 1))
		head := lab_mem_op(&c.b, .Loop)
		left := lab_mem_op(&c.b, .Read, .I64, b, value = 0, width = 8) // SlBench.left
		turn := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, left, 0))
		lab_mem_op(&c.b, .Write, .Void, b, lab_mem_op(&c.b, .Offset, .I64, left, num(c, -1), 1), 0, 8)
		running := lab_mem_op(&c.b, .Jump)
		lab_mem_land(&c.b, turn)
		more := lab_mem_op(&c.b, .And, .I64, lab_con_words(c, "sl_bench_turn", {b}, .I64), num(c, 0xff))
		done := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, more, 0))
		lab_mem_land(&c.b, running)
		run(c, work, held) or_return
		// Without tasks, which only a test program that measures can be, a panic ends the run, so there's no unwinding to look for.
		cut := -1
		if c.g.tasks {
			fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_con_unwinding(c), 0))
			lab_mem_op(&c.b, .Store, .Void, finished, num(c, 0))
			cut = lab_mem_op(&c.b, .Jump)
			lab_mem_land(&c.b, fine)
		}
		back := lab_mem_op(&c.b, .Jump)
		c.fn.code[back].target = head
		lab_mem_land(&c.b, done)
		if cut >= 0 do lab_mem_land(&c.b, cut)
		lab_con_words(c, "sl_bench_end", {b, lab_mem_op(&c.b, .Load, .I64, finished)})
	}
	free(c, work)
	free(c, label)
	answer(c, num(c, 0))
	return true
}
