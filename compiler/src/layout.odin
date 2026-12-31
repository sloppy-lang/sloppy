#+build !wasi
package sloppy

import "core:fmt"
import "core:strings"

// Ask the checker about a type in the program's scope. No need to synthesize a main, reach
// the type from a loop or run the optimizer. Errors in the argument point into the argument.
run_layout :: proc(args: []string) -> int {
	deep := false
	words := make([dynamic]string, context.temp_allocator)
	for arg in args {
		switch arg {
		case "--machine": machine = true
		case "--deep": deep = true
		case:
			if strings.has_prefix(arg, "-") do no_such_flag("layout", arg)
			append(&words, arg)
		}
	}
	if len(words) != 2 do command_needs("layout", "give a PATH and one type, as `sloppy layout app.slop 'List<Reading>'`")
	file := load_file(program_path(words[0]))
	check_program(file)
	stop_on_errors(file)
	source := Source_File{path = "<type>", text = words[1]}
	te := parse_layout_type(&source)
	stop_on_errors(&source)
	c.pkg, c.file = c.root, &source
	t := resolve_type(te, nil)
	if len(source.diagnostics) == 0 && (!lab_result_closed(t) || too_big(t)) {
		error(te.pos, te.end, "give a concrete type that fits the compiler's nesting and size limits")
	}
	stop_on_errors(&source)
	c.file = file
	walk_gen_fresh(file)
	if !machine do fmt.printfln("Sloppy %s%s · 64-bit storage · offsets and sizes in bytes", VERSION, COMMIT == "" ? "" : " " + COMMIT)
	queue := make([dynamic]^Type)
	seen: map[^Type]bool
	append(&queue, t)
	for i := 0; i < len(queue); i += 1 {
		raw := queue[i]
		if too_big(raw) {
			fmt.eprintln("sloppy: a nested type exceeds the compiler's type limits")
			return 1
		}
		item := canon(raw)
		if item in seen do continue
		seen[item] = true
		layout, base := visible_layout(item, c.root)
		show_layout(layout, base)
		if deep && base != nil do append(&queue, ..held_types(base))
	}
	return 0
}

print_machine_layout :: proc(layout: Type_Layout) {
	fmt.printfln("layout\t%s\t%s\t%s\t%d\t%d\t%d\t%d", machine_text(layout.name), layout.c_name, layout.object ? "object" : "value", layout.size, layout.align, layout.pointers, layout.padding)
	for f in layout.fields do fmt.printfln("field\t%s\t%s\t%s\t%s\t%d\t%d\t%s\t%s", machine_text(layout.name), layout.c_name, machine_text(f.name), f.c_name, f.offset, f.size, f.pointer ? "pointer" : f.holds ? "holds" : "-", f.variant)
}

@(private = "file")
show_layout :: proc(layout: Type_Layout, base: ^Type) {
	row :: proc(offset, size: int, text: string) {
		fmt.printfln("  %s  %s   %s", pad_left(fmt.tprintf("%d", offset), 6), pad_left(fmt.tprintf("%d", size), 5), text)
	}
	if machine {
		print_machine_layout(layout)
	} else {
		fmt.printfln("\n%s — %s", layout.name, layout_summary(layout))
		if len(layout.fields) > 0 do fmt.println("  offset   size   field")
		end := 0
		for f in layout.fields {
			if f.offset > end do row(end, f.offset - end, "padding")
			arm := f.variant == "" ? "" : fmt.tprintf("%s.", f.variant)
			row(f.offset, f.size, fmt.tprintf("%s%s: %s%s", arm, f.name, f.type,
				f.pointer ? " (pointer)" : f.holds ? " (may hold a pointer)" : ""))
			end = max(end, f.offset + f.size)
		}
		if end > 0 && layout.size > end do row(end, layout.size - end, "padding")
	}
	if base == nil || base.kind != .Named do return
	storage :: proc(ct: ^C_Type) -> string {return strings.has_suffix(ct.name, "*") ? "pointer" : "inline"}
	if is_list(base.info) {
		item := ctype(base.args[0])
		kind := storage(item)
		if machine do fmt.printfln("items\t%s\t%d\t%s\t%s", machine_text(layout.name), layout.item_size, kind, machine_text(type_name(base.args[0])))
		else do fmt.printfln("  Items: %s (%s). Up to %d bytes of slots can follow the list in the same allocation.", type_name(base.args[0]), kind, LIST_INSIDE)
	} else if is_table(base.info) {
		entry := layout.entry
		value := len(base.args) > 1 ? entry.value_at : -1
		if machine do fmt.printfln("entries\t%s\t%d\t%d\t%d\t4\t%s\t%s", machine_text(layout.name), entry.size, value, entry.hash_at, storage(entry.key), value < 0 ? "-" : storage(entry.value))
		else {
			middle := value < 0 ? "" : fmt.tprintf(", value at %d (%s)", value, storage(entry.value))
			fmt.printfln("  Entry: key at 0 (%s)%s, hash at %d.", storage(entry.key), middle, entry.hash_at)
			fmt.printfln("  Initial buffers: %d entries (%d bytes), %d index slots (%d bytes).", TABLE_START, TABLE_START*entry.size, TABLE_INDEX_START, TABLE_INDEX_START*4)
		}
	}
}
