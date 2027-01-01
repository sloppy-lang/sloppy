package main

import "core:fmt"
import "core:slice"
import "core:strings"
import opt "../../"

show :: proc(args: []string) {
	if len(args) < 1 do fail("show MODULE [FUNCTION...]")
	file: opt.Module_File
	read_module(args[0], &file)
	functions := file.module.functions
	wanted := make([]bool, len(functions))
	if len(args) == 1 do slice.fill(wanted, true)
	for name in args[1:] {
		// One that's called just that, and if there's none those that have it in their names.
		found := false
		for &f, i in functions do if string(f.sig.name) == name || string(f.name) == name do wanted[i], found = true, true
		if !found do for &f, i in functions {
			if strings.contains(string(f.sig.name), name) || strings.contains(string(f.name), name) do wanted[i], found = true, true
		}
		if !found do fail("no function %s", name)
	}
	first := true
	for &f, i in functions {
		if !wanted[i] do continue
		if !first do fmt.println()
		first = false
		fmt.print(opt.show(&f))
	}
}

list :: proc(args: []string) {
	if len(args) != 1 do fail("list MODULE")
	file: opt.Module_File
	read_module(args[0], &file)
	for f in file.module.functions do fmt.printfln("% 6d  %s%s%s", len(f.code), f.sig.name, f.name != nil ? "  // " : "", f.name != nil ? f.name : "")
}

@(private = "file")
Counts :: struct {
	functions, instructions, calls, own, pointers, guards, slots, loops, branches, memory: int,
}

@(private = "file")
add_counts :: proc(to: ^Counts, f: ^opt.Lab_Fn, own: map[string]struct{}) {
	to.functions += 1
	to.instructions += len(f.code)
	for ins in f.code {
		#partial switch ins.op {
		case .Call_Ptr: to.pointers, to.calls = to.pointers + 1, to.calls + 1
		case .Call: to.own, to.calls = to.own + int(string(ins.callee.name) in own), to.calls + 1
		case .Byte_At, .Panic: to.calls += 1
		case .Guard: to.guards += 1
		case .Slot: to.slots += 1
		case .Loop: to.loops += 1
		case .When, .Unless, .Jump: to.branches += 1
		case .Read, .Write: to.memory += 1
		}
	}
}

@(private = "file")
Row :: struct {
	name:  string,
	count: int,
}

// Most first.
@(private = "file")
print_rows :: proc(title: string, rows: []Row) {
	slice.sort_by(rows, proc(a, b: Row) -> bool {return a.count != b.count ? a.count > b.count : a.name < b.name})
	fmt.print(title)
	for row in rows do fmt.printf(" %s %d", row.name, row.count)
	fmt.println()
}

count :: proc(args: []string) {
	if len(args) < 1 do fail("count MODULE...")
	SIZES := [?]int{5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, max(int)}
	for path, m in args {
		file: opt.Module_File
		read_module(path, &file)
		own: map[string]struct{}
		for f in file.module.functions do own[string(f.sig.name)] = {}
		all: Counts
		by_size: [len(SIZES)]Counts
		outside: map[string]int
		operations: [opt.Lab_Opcode]int
		for &f in file.module.functions {
			add_counts(&all, &f, own)
			size := 0
			for len(f.code) > SIZES[size] do size += 1
			add_counts(&by_size[size], &f, own)
			for ins in f.code {
				operations[ins.op] += 1
				if ins.op == .Call_Ptr || ins.op == .Guard || ins.callee == nil || ins.callee.name == nil do continue
				if name := string(ins.callee.name); name not_in own do outside[name] += 1
			}
		}
		fmt.printfln("%s%s, by %s for %s", m > 0 ? "\n" : "", path, file.called.entry != "" ? file.called.entry : "nobody", file.called.target != "" ? file.called.target : "this machine")
		fmt.printfln("%-14s %9s %12s %9s %9s %10s %9s %9s %7s %9s %11s", "instructions", "functions", "instructions", "calls", "own", "by address", "guards", "slots", "loops",
			"branches", "read/write")
		print_counts :: proc(name: string, c: Counts) {
			fmt.printfln("%-14s % 9d % 12d % 9d % 9d % 10d % 9d % 9d % 7d % 9d % 11d", name, c.functions, c.instructions, c.calls, c.own, c.pointers, c.guards, c.slots, c.loops, c.branches, c.memory)
		}
		for counts, i in by_size {
			if counts.functions > 0 do print_counts(SIZES[i] == max(int) ? "more" : fmt.tprintf("up to %d", SIZES[i]), counts)
		}
		print_counts("all", all)
		rows: [dynamic]Row
		for n, op in operations do if n > 0 do append(&rows, Row{opt.lab_op_name(op), n})
		print_rows("operations:", rows[:])
		clear(&rows)
		for name, n in outside do append(&rows, Row{name, n})
		slice.sort_by(rows[:], proc(a, b: Row) -> bool {return a.count != b.count ? a.count > b.count : a.name < b.name})
		print_rows("called most of what's outside:", rows[:min(len(rows), 20)])
	}
}
