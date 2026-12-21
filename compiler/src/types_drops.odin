package sloppy

// How an object is let go of: its retain, release and drop, which is what the runtime knows its kind by. Apart from codegen.odin so they
// outlive the C generator.

import "core:slice"
import "core:strings"

// Everything that holds references gets a retain and a release. Pointers just use the runtime's.
retain_of :: proc(ct: ^C_Type, value: string) -> string {
	if !ct.rc || g.no_text do return ""
	if ct.heap do return tprintf("sl_retain(%s);", value)
	if is_decimal_ct(ct) do return tprintf("sl_dec_retain(%s);", value)
	return tprintf("ret_%d(%s);", ct.id, value)
}

release_of :: proc(ct: ^C_Type, value: string) -> string {
	if !ct.rc || g.no_text do return ""
	if ct == &builder_ct do return tprintf("sl_b_free(&%s);", value)
	if ct.drop != "" do return tprintf("%s((SlObj *)%s);", ct.drop, value)
	if ct.heap do return tprintf("sl_release(%s);", value)
	if is_decimal_ct(ct) do return tprintf("sl_dec_release(%s);", value)
	return tprintf("rel_%d(%s);", ct.id, value)
}

// A `Decimal`, which is a value of two words that's counted only when it's a pointer to its heap form.
is_decimal_ct :: proc(ct: ^C_Type) -> bool {return ct.type != nil && ct.type.kind == .Prim && ct.type.prim == .Decimal}

/*
Drops. Each object's header has the function that releases what it holds before it's freed, and that's all the runtime knows of what kind of object it is.
The table of what can go to another core (see `write_shares`) and the cycle collector's (see "Cycles") are both looked up by it, and nothing else in the
runtime asks. So a kind's drop is made here together with its rows in both, and every allocation names it through what this returns: a type's `drop_fn`,
a box's or a closure's.

Many kinds have the same drop: a list of records and a list of strings, or two closures that each hold one object. Two kinds share one only if the runtime
couldn't tell them apart anyway: the same C, once the kind's own struct and field names are taken out, objects laid out the same, and the same rows in
both tables, down to the name a refusal or a report of a cycle says. A record that holds a `MutList` is refused, and one that holds a `List` of the same
items isn't, so they keep a drop each. `share_` and `trace_` are only reached through those rows, so any two with the same C are one function. A build
for a debugger (`-g`) keeps one of each for each kind, as the linker keeps every function there too, so the type a debugger shows in one is the type
it's for.
*/
Drop_Def :: struct {
	closes: string, // the C that a handle's drop calls, for its IR
	// Only unconditionally released fields, in declaration order, starting
	// immediately after the SlObj or SlClosure header.
	plain_header: int,
	plain_fields: []^C_Type,
	own:         string, // what this kind's C names are made from in a build for a debugger: a type's number, or a box's or a closure's name
	struct_name: string, // the C struct an object of this kind is
	body:        string, // C, the function's between its braces, in terms of `o`
	share:       Share_Def, // its row in the table of what crosses to another core, with `drop` left out
	shape:       Lab_Mem_Shape, // how it's laid out, where that's known without C
	trace:       string, // C: what its `trace_` visits, or nothing if it can't be on a cycle
	label:       string, // C: what a report of a cycle calls it
	root:        bool, // registered with the collector while alive
	// What tells kinds apart where their C is the same: the C names that are this kind's own, which `without_names` takes out, and what each place
	// in its struct holds, as far as that decides where everything is and how big.
	names:       []string, // its fields' and variants' C names, in the order they're declared
	layout:      string,
}

define_drop :: proc(d: Drop_Def) -> string {
	if g.no_text do return "drop"
	if g.lab_split_size > 0 && d.shape.kind != .Unknown do g.lab_mem_shapes[strings.clone(d.struct_name)] = lab_mem_keep(d.shape)
	name := strings.concatenate({"drop_", d.own})
	if !debug_lines {
		key := strings.builder_make(context.temp_allocator)
		strings.write_string(&key, "drop")
		kind_layout(&key, d.names, d.layout)
		without_names(&key, d.struct_name, d.names, d.body)
		if d.share.refuse != "" {
			strings.write_string(&key, "\x00refused ")
			strings.write_string(&key, c_string(d.share.refuse))
		} else {
			strings.write_string(&key, "\x00shared ")
			without_names(&key, d.share.struct_name, d.names, share_text(d.share, nil, nil))
		}
		if d.trace != "" {
			strings.write_string(&key, "\x00traced ")
			without_names(&key, d.struct_name, d.names, d.trace)
			strings.write_byte(&key, 0)
			strings.write_string(&key, d.label)
			if d.root do strings.write_string(&key, "\x00root")
		}
		name = aprintf("drop_%d", stable_id(strings.to_string(key)))
		if name in g.drops_made do return name
		g.drops_made[name] = true
	}
	sbprintf(&g.protos, "static void %s(SlObj *o);\n", name)
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void %s(SlObj *o) {{%s}}\n\n", name, d.body)
	if d.closes != "" do if made := lab_con_close(&g, name, d.closes); made != nil do lab_con_cut(start, made.name, made)
	if g.lab_split_size > 0 && !g.lab_in_bridges && !d.root && d.plain_header != 0 {
		if walk, ok := lab_drop_walk(&g, name, d.plain_header, d.plain_fields); ok {
			append(&g.lab_drops, Lab_Pending_Drop{walk, "", {start, strings.builder_len(g.funcs)}})
		}
	}
	if g.lab_split_size > 0 && !g.lab_in_bridges && !debug_lines && d.shape.kind != .Unknown {
		append(&g.lab_mem_drops, Lab_Mem_Pending{name, strings.clone(d.struct_name), lab_mem_keep(d.shape), {start, strings.builder_len(g.funcs)}})
	}
	s := d.share
	s.shape = d.shape.kind == .Unknown ? {} : lab_mem_keep(d.shape)
	s.drop, s.struct_name, s.fields = strings.clone(name), strings.clone(s.struct_name), slice.clone(s.fields)
	s.refuse, s.names, s.layout = strings.clone(s.refuse), slice.clone(d.names), strings.clone(d.layout)
	append(&g.shares, s)
	define_trace(name, d)
	return name
}

// What tells apart two kinds whose C is the same once `without_names` has taken their names out, and so has the same machine code as long as their
// objects are laid out the same: how they're laid out, and which of their names are the same as which, as two variants can each have a field of one name.
@(private = "file")
kind_layout :: proc(b: ^strings.Builder, names: []string, layout: string) {
	strings.write_byte(b, 0)
	strings.write_string(b, layout)
	strings.write_byte(b, 0)
	for name, i in names {
		same := i
		for j in 0 ..< i {
			if names[j] == name {
				same = j
				break
			}
		}
		strings.write_int(b, same)
		strings.write_byte(b, ',')
	}
	strings.write_byte(b, 0)
}

// Writes some C with what's a kind's own taken out: its struct's name, and its fields' and variants' names, each as where it's first declared.
@(private = "file")
without_names :: proc(b: ^strings.Builder, struct_name: string, names: []string, c: string) {
	start := 0
	for i := 0; i < len(c); {
		ch := c[i]
		switch {
		case ch == '_' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9':
			from := i
			for i < len(c) && (c[i] == '_' || c[i] >= 'a' && c[i] <= 'z' || c[i] >= 'A' && c[i] <= 'Z' || c[i] >= '0' && c[i] <= '9') do i += 1
			word := c[from:i]
			if word == struct_name {
				strings.write_string(b, c[start:from])
				strings.write_string(b, "@S")
				start = i
				continue
			}
			at := -1
			// A field's C name starts `f_`, a variant's `v_f_`, and a variant's unnamed value is `sl_p0` and on.
			if word[0] == 'f' || word[0] == 'v' || strings.has_prefix(word, "sl_p") {
				for name, j in names {
					if name == word {
						at = j
						break
					}
				}
			}
			if at >= 0 {
				strings.write_string(b, c[start:from])
				strings.write_byte(b, '@')
				strings.write_int(b, at)
				start = i
			}
		case ch == '"' || ch == '\'':
			// As it is: a label in a report is part of what a kind is.
			i += 1
			for i < len(c) && c[i] != ch {
				if c[i] == '\\' do i += 1
				i += 1
			}
			i = min(i + 1, len(c))
		case:
			i += 1
		}
	}
	strings.write_string(b, c[start:])
}

// A name for a `trace_` or a `share_` with this C, which kinds whose C is the same share.
same_c_name :: proc(prefix, struct_name: string, names: []string, layout, c: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, prefix)
	kind_layout(&b, names, layout)
	without_names(&b, struct_name, names, c)
	return aprintf("%s_%d", prefix, stable_id(strings.to_string(b)))
}

// The drop that a new object of this type is made with.
drop_of :: proc(ct: ^C_Type) -> string {
	if ct.drop_fn == "" && !g.grew_said do gen_error(aprintf("the code generator made a `%s` before it had a drop", ct.key))
	return ct.drop_fn
}
