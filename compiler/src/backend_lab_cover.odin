package sloppy

import "core:fmt"
import "core:hash"
import "core:slice"
import "core:strings"

// What a strict test program records of what each test entered, for a watcher's choice of tests and for `sloppy test --since`, as TEST_COVER does for
// stock's (test_cover.odin, test_select.odin and test_since.odin say what's done with it). Each function the lowering makes from an instance calls
// `sl_cover_enter` with its byte as it starts. What a function is, for both, is a number from its lowered body: its code, what it calls, its records
// and its texts, without where in the source it is. What it calls that has no byte of its own, as a helper the lowering made for the call does, is
// part of it, as what a C function mentions is part of it in `cover_hashes`.
//
// A function's byte and name are from what it is made from and for (`instance_identity`), not from the name the lowering gives it, which is a
// number in the order it was come to and so different in the program `--since` compares with.

// One function with a byte.
Lab_Cover_Fn :: struct {
	key:    string, // its name in what's recorded, the same in every build of the program
	slot:   int,
	fn:     string, // the lowered function's name, once it has one
	place:  Cover_Place, // in a build for `--since`, where it is and what a report calls it, if someone wrote it
	part:   bool, // made by the compiler for a function someone wrote, as a query's is, and part of each that calls it
	header: u64, // what its head is, where its defaults are: see `since_headers`
}

// Whether the build being lowered records what its tests enter.
lab_cover_on :: proc(g: ^Gen) -> bool {return g.ir_only != nil && lab_testing && test_cover}

// The byte of the function an instance is lowered as, and what it's recorded as.
lab_cover_of :: proc(g: ^Gen, inst: ^Instance) -> ^Lab_Cover_Fn {
	if found, ok := &g.lab_cover[inst.name]; ok do return found
	f := inst.f
	identity, field := "", lab_cover_word(f.name)
	if d := lab_test_of(f); d != nil {
		identity, field = fmt.tprintf("test %s", d.name), "test"
	} else if b := inst.let_of; b != nil {
		identity, field = fmt.tprintf("let %s:%s", b.pkg != nil ? since_package_id(b.pkg) : "", b.name), lab_cover_word(b.name)
	} else do identity = instance_identity(inst)
	entry := lab_cover_add(g, inst.name, identity, field)
	if test_since && lab_test_of(f) == nil && f.pkg != nil && f.pkg.file != nil {
		shown := ""
		if b := inst.let_of; b != nil {
			if b.pkg != nil && b.pkg.lib == nil && !strings.has_prefix(path_at(b.pkg.file, f.decl.pos.offset), "<") do shown = fmt.aprintf("let %s", b.name)
		} else do shown = since_shown(f)
		if shown != "" {
			entry.place = {path_at(f.pkg.file, f.decl.pos.offset), int(f.decl.pos.line), shown}
			entry.header = since_header_hash(f)
		}
		entry.part = inst.let_of == nil && since_made_for_users(f)
	}
	return entry
}

// A function with a byte, by `at`, which is what the lowering knows it by while it's lowered.
@(private = "file")
lab_cover_add :: proc(g: ^Gen, at, identity, field: string) -> ^Lab_Cover_Fn {
	// The names are written in lines of words, so they're words, and they're only told apart, never read back.
	key := ""
	for n := 0;; n += 1 {
		key = fmt.aprintf("fn_%x_%s", hash.fnv64a(transmute([]u8)fmt.tprintf("%s #%d", identity, n)), field)
		if other, taken := g.lab_cover_keys[key]; !taken || other == at do break
	}
	g.lab_cover_keys[key] = at
	slot := cover_slot(key)
	if test_since {
		// As `write_function`: a byte to each, the next free one after its own.
		for tries := 0; tries < COVER_SLOTS; tries += 1 {
			owner, taken := g.cover_taken[slot]
			if !taken || owner == key do break
			slot = slot % (COVER_SLOTS - 1) + 1
		}
		g.cover_taken[slot] = key
	}
	g.lab_cover[at] = Lab_Cover_Fn{key = key, slot = slot}
	return &g.lab_cover[at]
}

// A lambda's, as a function of its own, as stock's closure is: named for the function it's in, and which of that function's lambdas it is,
// counting in the order they're lowered, and in a report as `closure in fn NAME`, where it is.
lab_cover_lambda :: proc(l: ^Lab_Lowering, e: ^Expr, inst: ^Instance) {
	g := l.gen
	if l.early || !lab_cover_on(g) || inst.asked_by == nil do return
	outer := lab_cover_of(g, inst.asked_by)^
	n := g.lab_cover_lambdas[outer.key]
	g.lab_cover_lambdas[outer.key] = n + 1
	l.cover = fmt.aprintf("%s closure %d", outer.key, n)
	entry := lab_cover_add(g, l.cover, l.cover, "closure")
	if outer.place.what != "" {
		f := inst.asked_by.f
		entry.place = {path_at(f.pkg.file, e.pos.offset), int(e.pos.line), fmt.aprintf("closure in %s", strings.trim_prefix(outer.place.what, "closure in "))}
	}
	entry.part = outer.part
	lab_cover_call(l, e.pos, entry.slot)
}

lab_cover_lambda_named :: proc(l: ^Lab_Lowering) {
	if entry, found := &l.gen.lab_cover[l.cover]; found do entry.fn = l.fn.name
}

// At the start of a body, once its arguments are bound: its byte is set.
lab_cover_enter :: proc(l: ^Lab_Lowering, inst: ^Instance) {
	if l.early || !lab_cover_on(l.gen) do return
	lab_cover_call(l, inst.f.decl.pos, lab_cover_of(l.gen, inst).slot)
}

@(private = "file")
lab_cover_call :: proc(l: ^Lab_Lowering, pos: Pos, slot: int) {
	at := lab_add(l, {op = .Const, kind = .I64, value = i64(slot)})
	lab_call_at(l, pos, {instance = LAB_COVER_ENTER, result = .I64, records = make([]string, 2), params = slice.clone([]Lab_Kind{.I64}),
	                     takes = make([]bool, 1), args = slice.clone([]int{at})})
}

LAB_COVER_ENTER :: "fn_cover_enter"

// And the name it's published as.
lab_cover_named :: proc(l: ^Lab_Lowering, inst: ^Instance) {
	if l.early || !lab_cover_on(l.gen) do return
	lab_cover_of(l.gen, inst).fn = l.fn.name
}

// A name as it can go in a word: what isn't a letter, a digit or `_` is `_`.
@(private = "file")
lab_cover_word :: proc(name: string) -> string {
	out := transmute([]u8)strings.clone(name)
	for &ch in out do if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '_') do ch = '_'
	return string(out)
}
