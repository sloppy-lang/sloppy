package lab

import "core:strings"
import "core:testing"
import "core:time"
import opt ".."

@(private = "file")
has :: proc(module: ^opt.Lab_Module, op: opt.Lab_Opcode) -> bool {
	for &f in module.functions do for &ins in f.code do if ins.op == op do return true
	return false
}

@(test)
what_is_left_is_what_it_takes_to_fail :: proc(t: ^testing.T) {
	Case :: struct {
		why:   string,
		fails: proc(module: ^opt.Lab_Module) -> bool,
		from:  string,
		left:  string,
	}
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	for &c in ([]Case{
		{"a call doesn't take what it's given", proc(module: ^opt.Lab_Module) -> bool {return has(module, .Call)}, `
lab_fn_0_0_v() void
	0 return
lab_fn_1_ib_i(i64, bool) i64
	0 arg 0: i64
	1 arg 1: bool
	2 const 7: i64
	3 unless %1 -> 7
	4 add %0, %2 -> 8: i64
	5 call out_3_ii_i(%4, %0) i64: i64
	6 return %5
	7: return %2
	8: panic lab_panic("lab.slop:1", "integer overflow in +") void
	9 return %2
`, `
lab_fn_1_0_i() i64
  0  call out_3_0_i() i64: i64
  1  return %0
`},
		{"an operation takes the easiest words", proc(module: ^opt.Lab_Module) -> bool {return has(module, .Wmul)}, `
lab_fn_0_ii_i(i64, i64) i64
	0 arg 0: i64
	1 arg 1: i64
	2 slot %0: slot
	3: loop
	4 load %2: i64
	5 wmul.4 %4, %1: i64
	6 extend.4s %5: i64
	7 store %2, %6
	8 lt %6, %1: bool
	9 unless %8 -> 11
	10 jump -> 3
	11: return %6
`, `
lab_fn_0_0_i() i64
  0  const 0: i64
  1  const 0: i64
  2  wmul %1, %0: i64
  3  const 0: i64
  4  return %3
`},
		{"only the address matters", proc(module: ^opt.Lab_Module) -> bool {return has(module, .Write)}, `
lab_fn_0_oi_v(obj, i64) void
	0 arg 0: obj
	1 arg 1: i64
	2 call lab_retain(%0) void
	3 offset %0 + %1 * 8: obj
	4 write.8 %3 + 24, %1
	5 call lab_release(%0) void
	6 return
`, `
lab_fn_0_0_v() void
  0  const 0: i64
  1  symbol tab_shared: obj
  2  write.8 %1, %0
  3  return
`},
		{"what's put before a loop is there once, and the loop goes back to its own start", proc(module: ^opt.Lab_Module) -> bool {
			for &ins in module.functions[0].code do if ins.op == .Call && ins.callee.count == 1 do return has(module, .Jump)
			return false
		}, `
lab_fn_0_i_i(i64) i64
	0 arg 0: i64
	1: loop
	2 call out_1_i_b(%0) bool: bool
	3 unless %2 -> 5
	4 jump -> 1
	5: return %0
`, `
lab_fn_0_0_i() i64
  0  const 0: i64
  1: loop
  2  call out_1_i_b(%0) bool: bool
  3  jump -> 1
`},
		{"a function and who calls it lose a parameter together", proc(module: ^opt.Lab_Module) -> bool {return len(module.functions) > 1 && has(module, .Call)}, `
lab_fn_0_isi_i(i64, str, i64) i64
	0 arg 0: i64
	1 arg 1: str
	2 arg 2: i64
	3 xor %0, %2: i64
	4 return %3
lab_fn_1_i_i(i64) i64
	0 arg 0: i64
	1 literal lab_str_1: str
	2 call lab_fn_0_isi_i(%0, %1, %0) i64: i64
	3 return %2
`, `
lab_fn_0_0_i() i64
  0  const 0: i64
  1  return %0
lab_fn_1_0_i() i64
  0  call lab_fn_0_0_i() i64: i64
  1  return %0
`},
	}) {
		functions, problem := opt.parse_lab(c.from, &arena)
		testing.expectf(t, problem == nil, "%s: %v", c.why, problem)
		module := opt.Lab_Module{version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = functions}
		wrong, _ := opt.invalid(&module, {}).?
		testing.expectf(t, wrong == "", "%s: %s", c.why, wrong)
		small := smaller(&module, {proc(data: rawptr, module: ^opt.Lab_Module) -> bool {
			return opt.invalid(module, {}) == nil && (^Case)(data).fails(module)
		}, &c}, time.Hour, &arena)
		left := make([]string, len(small.functions))
		for &f, i in small.functions do left[i] = opt.show(&f)
		testing.expectf(t, strings.concatenate(left) == c.left[1:], "%s:\n%s", c.why, strings.concatenate(left))
	}
}

@(test)
a_number_is_the_first_easy_one_that_fails :: proc(t: ^testing.T) {
	Range :: struct {
		least, most: i64,
	}
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	for &c in ([]struct {
			fails: Range,
			left:  i64,
		}{
			{{-9, 9}, 0}, {{1, 9}, 1}, {{-9, -1}, -1}, {{2, 9}, 2}, {{3, 9}, 3}, {{4, 9}, 5}, {{6, 9}, 8}, {{9, 99}, 63}, {{64, 999}, 255}, {{256, 999}, 256}, {{257, max(i64)}, 1<<31 - 1},
			{{1 << 31, max(i64)}, 1 << 31}, {{1<<31 + 1, max(i64)}, 1<<32 - 1}, {{1 << 32, max(i64)}, max(i64)}, {{min(i64), -2}, min(i64)}, {{70, 80}, 77},
		}) {
		functions, problem := opt.parse_lab("lab_fn_0_0_i() i64\n 0 const 77: i64\n 1 return %0\n", &arena)
		testing.expect(t, problem == nil)
		functions[0].code[0].value = clamp(77, c.fails.least, c.fails.most)
		module := opt.Lab_Module{version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = functions}
		small := smaller(&module, {proc(range: rawptr, module: ^opt.Lab_Module) -> bool {
			ins := module.functions[0].code[0]
			return ins.op == .Const && ins.value >= (^Range)(range).least && ins.value <= (^Range)(range).most
		}, &c.fails}, time.Hour, &arena)
		testing.expectf(t, small.functions[0].code[0].value == c.left, "from %d to %d: %d", c.fails.least, c.fails.most, small.functions[0].code[0].value)
	}
}

// As in every version: what it tries, in which order, and what's left. One of three fails here, whatever is in it, so it takes every way there is now and then.
@(test)
a_seed_is_cut_down_as_ever :: proc(t: ^testing.T) {
	Asked :: struct {
		tries: int,
		tried: u64, // of all of them
	}
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = context.temp_allocator
	for c in ([]struct {
			functions, size: int,
			seeds, total:    u64,
		}{{3, 10, 40, 0xe53f11b8f902095e}, {1, 100, 12, 0xe089179d298cb7e5}}) {
		total: u64
		for seed in 0 ..< c.seeds {
			module := make_module(seed, {functions = c.functions, size = c.size, cas = true, beyond = true}, &arena)
			was, asked := opt.hash_of(opt.pack_module(&module, {})), Asked{}
			small := smaller(&module, {proc(data: rawptr, module: ^opt.Lab_Module) -> bool {
				asked := (^Asked)(data)
				if asked.tries == 2000 do return false
				asked.tries += 1
				hash := opt.hash_of(opt.pack_module(module, {}))
				asked.tried = mixed(asked.tried ~ hash) + 1
				for &f in module.functions do for &ins in f.code do if int(ins.target) >= len(f.code) do return false
				return hash % 3 == 0
			}, &asked}, time.Hour, &arena)
			for n in ([?]u64{u64(asked.tries), asked.tried, opt.hash_of(opt.pack_module(&small, {}))}) do total = mixed(total ~ n) + 1
			testing.expectf(t, opt.hash_of(opt.pack_module(&module, {})) == was, "seed %d: what it was given is something else now", seed)
			opt.arena_empty(&arena)
			free_all(context.temp_allocator)
		}
		testing.expectf(t, total == c.total, "%d functions of size %d: 0x%x", c.functions, c.size, total)
	}
}

@(test)
nothing_is_tried_without_time :: proc(t: ^testing.T) {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	module := make_module(1, MAKING, &arena)
	small := smaller(&module, {proc(t: rawptr, _: ^opt.Lab_Module) -> bool {
		testing.fail((^testing.T)(t))
		return true
	}, t}, 0, &arena)
	testing.expect_value(t, len(small.functions), len(module.functions))
	for &f, i in small.functions do testing.expect(t, opt.show(&f) == opt.show(&module.functions[i]), "it's another function")
}
