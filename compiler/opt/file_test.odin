#+build !wasi
package opt

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:testing"

// A module with some of everything that a file has.
@(private = "file")
some_module :: proc(a: ^Arena) -> (module: Lab_Module, called: Called) {
	sig :: proc(a: ^Arena, name: cstring, result: Lab_Kind, params: ..Lab_Kind) -> ^Lab_Sig {
		made := arena_new(a, Lab_Sig)
		made.name, made.result, made.count = name, result, u8(len(params))
		copy(made.params[:], params)
		return made
	}
	wide := sig(a, "wide", .I64, .I64, .I64, .I64, .I64, .I64, .I64, .I64, .I64, .I64, .I64, .I64, .I64, .Stack, .F64)
	wide_args := arena_make(a, u16, 14)
	for &id, i in wide_args do id = u16(i * 300)

	code := arena_make(a, Lab_Inst, 7)
	code[0] = {op = .Arg, kind = .Obj, a = 1}
	code[1] = {op = .Const, kind = .I64, value = min(i64)}
	code[2] = {op = .Literal, kind = .Str, text = {"str_1", nil}}
	code[3] = {op = .Call, kind = .I64, callee = wide, args = raw_data(wide_args)}
	code[4] = {op = .Byte_At, kind = .I64, target = 0xffff, callee = sig(a, "lab_byte_at", .I64, .Addr, .Str, .I64), text = {"a.slop:3", nil}}
	code[4].few = {0, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0xffff}
	code[4].args = raw_data(code[4].few[:])
	code[5] = {op = .Panic, callee = sig(a, "lab_panic", .Void, .Addr, .Addr), text = {"a.slop:4", "str_1"}}
	code[6] = {op = .Return, a = 4, value = -1}
	lines := arena_make(a, u32, len(code))
	for &line, i in lines do line = u32(i * 1000)
	names := arena_make(a, Lab_Name, 2)
	more := arena_make(a, u16, 2)
	more[0], more[1] = 3, 400
	names[0] = {name = "order", value = 300, shown = .Object, local = true, line = 12, type = 2, more_count = 2, more = raw_data(more), scope_head = 1, scope_last = 500}
	names[1] = {name = "line", shown = .Int, gone_count = 1, gone = raw_data(more)}

	functions := arena_make(a, Lab_Fn, 2)
	functions[0] = {sig = sig(a, "lab_fn_1", .I64, .I64, .Obj)^, code = code, file = "a.slop", name = "total", lines = raw_data(lines), names = raw_data(names), name_count = 2}
	functions[1] = {sig = wide^}
	members := arena_make(a, Lab_Member, 1)
	members[0] = {"id", 1, 16}
	types := arena_make(a, Lab_Type, 2)
	types[0] = {name = "int", kind = .Base, shown = .Int, size = 8}
	types[1] = {kind = .Struct, size = 24, member_count = 1, members = raw_data(members)}
	module = {version = LAB_VERSION, inst_size = size_of(Lab_Inst), functions = functions, types = types}

	objects := arena_make(a, Written, 1)
	objects[0] = {"part-1.o", 1 << 40, 0x0123456789abcdef}
	others := arena_make(a, string, 2)
	others[0], others[1] = "files/runtime.o", "/usr/lib/libz.a"
	called = {"lab_emit_release_parts_with", "aarch64-linux-musl", "/home", objects, true, "files/runtime.bc", others, nil}
	return
}

@(test)
a_module_comes_back_as_it_was :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	module, called := some_module(&memory)
	bytes := pack_module(&module, called)
	file: Module_File
	defer arena_clear(&file.arena)
	testing.expect_value(t, unpack_module(bytes, &file), nil)
	testing.expect(t, slice.equal(pack_module(&file.module, file.called), bytes), "it packs to something else")

	code := file.module.functions[0].code
	testing.expect_value(t, code[1].value, min(i64))
	testing.expect_value(t, code[3].args[13], 3900)
	testing.expect(t, code[4].args == raw_data(code[4].few[:]), "its arguments aren't its own")
	testing.expect_value(t, code[5].text, [2]cstring{"a.slop:4", "str_1"})
	testing.expect_value(t, file.module.functions[0].lines[6], 6000)
	testing.expect_value(t, file.module.functions[0].names[0].more[1], 400)
	testing.expect_value(t, file.module.functions[1].sig, module.functions[1].sig)
	testing.expect_value(t, file.module.types[1].members[0], Lab_Member{"id", 1, 16})
	testing.expect_value(t, file.called.objects[0], called.objects[0])
	testing.expect_value(t, file.called.others[1], "/usr/lib/libz.a")
	testing.expect(t, file.called.narrow == nil)
	// A writer treats a known empty set differently from no information.
	for names in ([][]cstring{nil, {"read_byte", "add_32"}}) {
		called.narrow = names
		packed := pack_module(&module, called)
		testing.expect_value(t, unpack_module(packed, &file), nil)
		got, optimized := file.called.narrow.?
		testing.expect(t, optimized && slice.equal(got, names))
		testing.expect(t, slice.equal(pack_module(&file.module, file.called), packed))
		damage(t, packed, 200)
	}
}

// One that's cut short or has a byte changed isn't loaded. With the size and hash made to fit what's left, so that nothing stops it before the reading, it's
// either loaded or refused, and never read past.
@(private = "file")
damage :: proc(t: ^testing.T, bytes: []u8, rounds: int, loc := #caller_location) -> (loaded: int) {
	HEADER, SIZE, HASH :: 40, 24, 32 // as Header in file.odin has it
	state := u64(1)
	below :: proc(state: ^u64, n: int) -> int {
		state^ = state^ * 6364136223846793005 + 1442695040888963407
		return int(state^ >> 33) % n
	}
	memory: Arena // of one round
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	for round in 0 ..< rounds {
		arena_clear(&memory)
		changed := slice.clone(bytes)
		if round % 2 == 1 do changed = changed[:below(&state, len(bytes))]
		else do changed[below(&state, len(bytes))] ~= u8(1 + below(&state, 255))
		file: Module_File
		testing.expect(t, unpack_module(changed, &file) != nil, "it's loaded with a change in it", loc = loc)
		arena_clear(&file.arena)
		if len(changed) <= HEADER do continue
		for _ in 0 ..< below(&state, 4) do changed[HEADER + below(&state, len(changed) - HEADER)] = u8(below(&state, 256))
		size := transmute([8]u8)u64(len(changed) - HEADER)
		copy(changed[SIZE:], size[:])
		hash := transmute([8]u8)(hash_of(changed[:HASH]) ~ hash_of(changed[HEADER:]))
		copy(changed[HASH:], hash[:])
		if unpack_module(changed, &file) == nil {
			loaded += 1
			pack_module(&file.module, file.called) // which reads all there is
		}
		arena_clear(&file.arena)
	}
	return
}

@(test)
a_damaged_module_is_refused :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	module, called := some_module(&memory)
	loaded := damage(t, pack_module(&module, called), 4000)
	testing.expect(t, loaded > 10 && loaded < 2000, "what's changed isn't both loaded and refused")

	// Arguments that are said to be in the instruction itself, which has no room for so many.
	code := module.functions[0].code
	code[4].callee = code[3].callee
	file: Module_File
	defer arena_clear(&file.arena)
	testing.expect_value(t, unpack_module(pack_module(&module, called), &file), "arguments that can't be")
}

// The same of modules that builds saved, which have thousands of functions, and all that a writer is told for a debugger: src/backend_lab_save.odin says how
// to save some. SLOPPY_OPT_SAVED names the folder they're in, and without it this does nothing.
@(test)
saved_modules_come_back_and_damaged_ones_are_refused :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	folder := os.get_env("SLOPPY_OPT_SAVED", context.allocator)
	if folder == "" do return
	saved, err := filepath.glob(fmt.aprintf("%s/*.lab", folder), context.allocator)
	testing.expectf(t, err == nil && len(saved) > 0, "there's no .lab file in %s", folder)
	for path in saved {
		bytes, problem := os.read_entire_file(path, context.allocator)
		if !testing.expectf(t, problem == nil, "%s: %s", path, os.error_string(problem)) do continue
		file: Module_File
		defer arena_clear(&file.arena)
		why, wrong := unpack_module(bytes, &file).?
		if !testing.expectf(t, !wrong, "%s: %s", path, why) do continue
		testing.expectf(t, slice.equal(pack_module(&file.module, file.called), bytes), "%s packs to something else", path)
		damage(t, bytes, len(bytes) < 200_000 ? 400 : 8)
	}
}
