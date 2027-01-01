package lab

import "core:strings"
import "core:testing"
import opt ".."

@(private = "file")
Way :: struct {
	how:   Making,
	seeds: u64, // from 0 on
	total: u64, // of what they give
}
@(private = "file", rodata)
WAYS := [?]Way {
	{{functions = 32, size = 60, cas = true, beyond = true}, 16, 0x0b7ab84c2c27e999},
	{{functions = 32, size = 60, cas = true, beyond = true, arm64 = true}, 16, 0x4540028dc6becec0},
	{{functions = 32, size = 60, cas = true, beyond = true, today = true}, 16, 0xb0c846432f342832},
	{{functions = 32, size = 60, beyond = true}, 16, 0xcad544966f582b8b},
	{{functions = 32, size = 60, cas = true}, 16, 0x3bc307de37bc992c},
	{{functions = 1, size = 60, cas = true, beyond = true}, 200, 0xdbba594d5f432c15},
	{{functions = 100, size = 60, cas = true, beyond = true}, 5, 0x0da1fcaca99de81a},
	{{functions = 32, size = 10, cas = true, beyond = true}, 60, 0xf4d1edd21274876f},
	{{functions = 32, size = 200, cas = true, beyond = true}, 5, 0x2f166a86c70f1ab5},
}

// Each module of a way, for as long as `look` has it.
@(private = "file")
each_made :: proc(way: Way, data: ^$T, look: proc(data: ^T, seed: u64, module: ^opt.Lab_Module)) {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = context.temp_allocator
	for seed in 0 ..< way.seeds {
		module := make_module(seed, way.how, &arena)
		look(data, seed, &module)
		opt.arena_empty(&arena)
		free_all(context.temp_allocator)
	}
}

// As in every version, so what was found with a seed can be looked at again. Somebody who changes what's made has other numbers here.
@(test)
a_seed_makes_the_same_module_as_ever :: proc(t: ^testing.T) {
	for way in WAYS {
		total: u64
		each_made(way, &total, proc(total: ^u64, _: u64, module: ^opt.Lab_Module) {
			total^ = mixed(total^ ~ opt.hash_of(opt.pack_module(module, {}))) + 1
		})
		testing.expectf(t, total == way.total, "%v: 0x%x", way.how, total)
	}
}

@(test)
what_is_made_follows_the_rules :: proc(t: ^testing.T) {
	Seen :: struct {
		t:          ^testing.T,
		how:        Making,
		only_after: int, // a pass, and not in what the compiler writes
	}
	for way in WAYS {
		seen := Seen{t = t, how = way.how}
		each_made(way, &seen, proc(seen: ^Seen, seed: u64, module: ^opt.Lab_Module) {
			left := left_by_a_pass(seed, seen.how)
			why, wrong := opt.invalid(module, {today = seen.how.today, written = left}).?
			testing.expectf(seen.t, !wrong, "%v, seed %d: %s", seen.how, seed, why)
			if left && opt.invalid(module, {}) != nil do seen.only_after += 1
		})
		testing.expectf(t, (seen.only_after > 0) == !way.how.today, "%v: %d are only right after a pass", way.how, seen.only_after)
	}
}

// A function is called with as much as its name says, and is there. What it's called with can be of another kind than that says, as a word is a word.
@(test)
names_say_what_a_function_takes :: proc(t: ^testing.T) {
	each_made(WAYS[0], t, proc(t: ^testing.T, seed: u64, module: ^opt.Lab_Module) {
		there := make(map[string]u8)
		for &f in module.functions {
			name := string(f.sig.name)
			testing.expectf(t, name not_in there, "seed %d has two that are called `%s`", seed, name)
			there[name] = f.sig.count
			is, fine := read_name(name)
			if !strings.has_prefix(name, "lab_fn_") do continue // one of the runtime's, as a module has it that was built with it
			testing.expectf(t, fine && is.prefix == .Own && len(is.params) == int(f.sig.count), "seed %d: `%s` takes %d", seed, name, f.sig.count)
		}
		for &f in module.functions do for &ins in f.code {
			if ins.op != .Call do continue
			name := string(ins.callee.name)
			count, here := there[name]
			if here do testing.expectf(t, count == ins.callee.count, "seed %d: `%s` takes %d and is given %d", seed, name, count, ins.callee.count)
			else do testing.expectf(t, !strings.has_prefix(name, "lab_fn_"), "seed %d: `%s` isn't there", seed, name)
		}
	})
}

@(test)
what_is_asked_for_is_what_is_made :: proc(t: ^testing.T) {
	Seen :: struct {
		functions, instructions, cas, by_sret, beyond: int,
	}
	seen: [len(WAYS)]Seen
	for way, w in WAYS {
		each_made(way, &seen[w], proc(seen: ^Seen, _: u64, module: ^opt.Lab_Module) {
			seen.functions += len(module.functions)
			for &f in module.functions {
				seen.instructions += len(f.code)
				if f.sig.count > 0 && f.sig.params[0] == .Sret do seen.by_sret += 1
				for &ins in f.code {
					if ins.op == .Cas do seen.cas += 1
					if ins.op != .Read || f.code[ins.a].op != .Symbol do continue
					data, one := constant(f.code[ins.a].text[0])
					if one && ins.value + i64(ins.few[0]) > i64(data.size) do seen.beyond += 1
				}
			}
		})
		testing.expectf(t, seen[w].functions >= int(way.seeds) * way.how.functions, "%v: %d functions", way.how, seen[w].functions)
		testing.expectf(t, (seen[w].cas > 0) == (way.how.cas && !way.how.today), "%v: %d times Cas", way.how, seen[w].cas)
		testing.expectf(t, (seen[w].by_sret > 0) == way.how.arm64, "%v: %d with an Sret", way.how, seen[w].by_sret)
		testing.expectf(t, (seen[w].beyond > 0) == way.how.beyond, "%v: %d reads go past what a constant has", way.how, seen[w].beyond)
	}
	long :: proc(seen: Seen) -> int {return seen.instructions / seen.functions}
	short, usual, most := long(seen[7]), long(seen[0]), long(seen[8])
	testing.expectf(t, short < usual && usual < most, "they're %d, %d and %d long", short, usual, most)
}
