#+build !wasi
package sloppy

import "core:hash"
import "core:hash/xxhash"
import "core:slice"
import "core:strings"
import "core:testing"

// goes with the C path: how the C is cut into files.
@(test)
split_declarations_follow_each_files_uses :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	header :: "#pragma GCC visibility push(hidden)\n"
	field :: "typedef struct { int n; } Field;\n"
	record :: "typedef struct Item { Field f; } Item;\n"
	forward :: "typedef struct Item Item;\n"
	said :: "typedef struct Other Other;\n"
	other :: "struct Other { int n; };\n"
	types :: field + record + said + other
	peek :: "void peek(Item *, Other *);\n"
	take :: "void take(Item *, Item);\n"
	protos :: peek + take + "static const char pos[] = \"here\";\n"
	first :: "void a(void) { peek(0, 0); }\n"
	last :: "void b(void) { (void)take; }\n"
	c_layout = {protos = len(types), funcs = len(types + protos), tail = len(types + protos + first)}
	append(&c_layout.cuts, Cut{name = "a", end = c_layout.tail})
	s := split_c(types + protos + first + last, 3)

	// The two units hash to different files. One needs a synthetic forward and a written one.
	key := part_key(s, 0, 17)
	item := "Item"
	pieces := []u64{text_hash(header), u64(hash.fnv32a(transmute([]u8)item)), text_hash(said), 0, text_hash(peek), 0, text_hash(first), 1}
	testing.expect_value(t, key, xxhash.XXH3_64_with_seed(slice.to_bytes(pieces), 17))
	testing.expect_value(t, part_text(s, 0), header + forward + said + peek + first)
	part := strings.builder_make()
	testing.expect_value(t, part_text(s, 0, true, &part), header + types + peek + first)
	testing.expect_value(t, part_key(s, 0, 17), key)
	testing.expect_value(t, part_text(s, 1, scratch = &part), header + field + record + take + last)
	testing.expect_value(t, part_text(s, 2, scratch = &part), header + "const char pos[] = \"here\";\n")
	testing.expect_value(t, part_text(s, 0, scratch = &part), header + forward + said + peek + first)
}

// goes with the C path: how the C is cut into files.
@(test)
split_lab_reaches_through_live_declarations :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	build :: proc(live, dead: string) -> ^C_Split {
		types := strings.concatenate({
			"typedef struct Leaf { int ", live, "; } Leaf;\n",
			"typedef struct Node { Leaf *leaf; } Node;\n",
			"typedef struct { int ", dead, "; } Removed;\n",
		})
		protos :: "static Node *node(void);\n"
		text := strings.concatenate({types, protos, "int read(void) { return node()->leaf->value; }\n"})
		c_layout = {protos = len(types), funcs = len(types)+len(protos), tail = len(text), lab = true}
		append(&c_layout.cuts, Cut{name = "read", end = len(text), needs = []string{"Leaf", "Removed", "Node"}})
		return split_c(text, 3)
	}
	s := build("value", "unused")
	key := part_key(s, 0, 42)
	text := part_text(s, 0)
	testing.expect(t, strings.contains(text, "Leaf { int value; }"))
	testing.expect(t, strings.contains(text, "Node { Leaf *leaf; }"))
	testing.expect(t, !strings.contains(text, "Removed"))
	testing.expect_value(t, part_key(build("value", "changed"), 0, 42), key)
	testing.expect(t, part_key(build("other", "unused"), 0, 42) != key)
}

// goes with the C path: how the C is cut into files.
@(test)
split_lab_opaque_heap_uses :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	build :: proc(body: string, field := "f_value", lab := true) -> ^C_Split {
		types := strings.concatenate({`typedef struct sl_T1 sl_T1;
struct sl_T1 {
  SlObj h;
  int `, field, `;
};
typedef struct sl_T2 {
  SlObj h;
  sl_T1 *f_child;
} sl_T2;
typedef struct { sl_T1 *f_child; } sl_T3;
`})
		protos :: `static void run(sl_T2 *p, sl_T1 *q);
static void pass(sl_T1 *);
static sl_T2 *get(void);
static int peek(sl_T2 *p) { return p->f_child->f_value; }
static void anon(sl_T3 *);
`
		text := strings.concatenate({types, protos, "static void run(sl_T2 *p, sl_T1 *q) { ", body, " }\n"})
		c_layout = {lab = lab, protos = len(types), funcs = len(types)+len(protos), tail = len(text)}
		append(&c_layout.cuts, Cut{name = "run", end = len(text), needs = []string{"sl_T1", "sl_T2"}})
		return split_c(text, 2)
	}
	pass :: `pass(q); anon(0); (void)"->f_value";`
	s := build(pass)
	text := part_text(s, 0)
	testing.expect(t, strings.contains(text, "typedef struct sl_T1 sl_T1;"))
	testing.expect(t, strings.contains(text, "typedef struct sl_T2 sl_T2;"))
	testing.expect(t, strings.contains(text, "typedef struct { sl_T1 *f_child; } sl_T3;"))
	testing.expect(t, !strings.contains(text, "SlObj h;"))
	key := part_key(s, 0, 42)
	testing.expect_value(t, part_key(build(pass, "f_changed"), 0, 42), key)
	testing.expect_value(t, strings.count(part_text(s, 0, true), "SlObj h;"), 2)
	testing.expect_value(t, part_key(s, 0, 42), key)
	testing.expect_value(t, strings.count(part_text(build(pass, lab = false), 0), "SlObj h;"), 2)
	child := part_text(build("pass(get()->f_child);"), 0)
	testing.expect(t, strings.contains(child, "typedef struct sl_T2 {"))
	testing.expect(t, !strings.contains(child, "int f_value;"))
	for body in ([]string{
		"(void)get()->f_child->f_value;", "(void)q->f_value;", "peek(p);", "READ(q);",
		"peek_macro /* from extern */ (q);", "(void)sizeof(*q);", "(void)sizeof(sl_T1);",
		"sl_T1 local;", "(void)q[0];", "(void)(q + 1);", "(void)(q - q);",
	}) {
		testing.expect(t, strings.contains(part_text(build(body), 0), "int f_value;"), body)
	}
}

// goes with the C path: how the C is cut into files.
@(test)
split_lab_combines_only_unused_forwards :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	build :: proc(recursive, earlier: bool) -> ^C_Split {
		types := strings.concatenate({
			"typedef struct sl_T1 sl_T1; /* Node */\n",
			"typedef struct { sl_T1 *next; } Link;\n",
			"struct sl_T1 {\n  SlObj h;\n", recursive ? "  sl_T1 *next;\n" : "", "};\n",
		})
		text := strings.concatenate({types, "int size(void) { return sizeof(sl_T1)", earlier ? " + sizeof(Link)" : "", "; }\n"})
		c_layout = {lab = true, protos = len(types), funcs = len(types), tail = len(text)}
		return split_c(text, 2)
	}
	s := build(false, false)
	key := part_key(s, 0, 13)
	testing.expect(t, strings.contains(part_text(s, 0), "typedef struct sl_T1 {\n  SlObj h;\n} sl_T1;\n"))
	testing.expect(t, !strings.contains(part_text(s, 0), "sl_T1 sl_T1;"))
	testing.expect(t, strings.contains(part_text(s, 0, true), "sl_T1 sl_T1;"))
	testing.expect_value(t, part_key(s, 0, 13), key)
	for recursive in ([]bool{false, true}) {
		other := build(recursive, !recursive)
		testing.expect_value(t, part_text(other, 0), part_text(other, 0, true))
	}
}

// goes with the C path: how the C is cut into files.
@(test)
split_lab_clusters_only_small_type_groups :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	build :: proc(padding: string) -> ^C_Split {
		types :: "typedef struct Item { int n; } Item;\n"
		a := strings.concatenate({"int a(Item *x) { return x->n;", padding, " }\n"})
		b :: "int b(Item *x) { return x->n; }\n"
		text := strings.concatenate({types, a, b})
		c_layout = {protos = len(types), funcs = len(types), tail = len(text), lab = true}
		append(&c_layout.cuts, Cut{name = "a", end = len(types)+len(a)}, Cut{name = "b", end = len(text)})
		return split_c(text, 3)
	}
	small := build("")
	testing.expect_value(t, len(small.files), 2) // one code file plus positions
	testing.expect_value(t, len(small.files[0]), 2)
	large := build(strings.repeat(" ", SPLIT_BYTES))
	testing.expect_value(t, len(large.files), 3)
	testing.expect_value(t, len(large.files[0]), 1)
	testing.expect_value(t, len(large.files[1]), 1)
}

// goes with the C path: how the C is cut into files.
@(test)
split_lab_definition_is_not_a_call :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	protos :: "static int caller(void);\nstatic int step(int x);\nstatic int other(int);\n"
	body :: `static int caller(void) { return step(1); }
static int step(int x) { return x; }
static int other(int x) { return x; }
`
	c_layout = {funcs = len(protos), tail = len(protos + body), lab = true}
	s := split_c(protos + body, 2)
	text := part_text(s, 0)
	testing.expect(t, !strings.contains(text, "int caller(void);"))
	testing.expect(t, strings.contains(text, "int step(int x);"))
	testing.expect(t, strings.contains(text, "int other(int);"))
	testing.expect(t, strings.contains(text, "int caller(void) { return step(1); }"))
}

// goes with the C path: how the C is cut into files.
@(test)
split_lab_later_calls_see_earlier_definitions :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	protos :: `static int step(int x);
static int peek(int x) { return step(x); }
`
	step :: "static int step(int x) { return x ? step(0) : x; }\n"
	build :: proc(a, b: string) -> ^C_Split {
		text := strings.concatenate({protos, a, b})
		c_layout = {funcs = len(protos), tail = len(text), lab = true}
		append(&c_layout.cuts, Cut{name = "first", end = len(protos)+len(a)}, Cut{name = "second", end = len(text)})
		return split_c(text, 2)
	}
	call :: "int run(void) { return step(2); }\n"
	s := build(step, call)
	key := part_key(s, 0, 17)
	testing.expect(t, !strings.contains(part_text(s, 0), "int step(int x);"))
	testing.expect(t, strings.contains(part_text(s, 0, true), "int step(int x);"))
	testing.expect_value(t, part_key(s, 0, 17), key)
	testing.expect(t, strings.contains(part_text(build(call, step), 0), "int step(int x);"))
	testing.expect(t, strings.contains(part_text(build(step, "int run(void) { return peek(2); }\n"), 0), "int step(int x);"))
}

// goes with the C path: how the C is cut into files.
@(test)
split_lab_keeps_only_reachable_c_entries :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	protos :: `static const char here[] = "kept";
static const char inline_site[] = "helper";
static const char gone[] = "removed";
static int through_table(void);
static int lent(void);
static int helper_target(void);
static int via_helper(void) { (void)inline_site; return helper_target(); }
static int dead(void);
static int dead_lent(void);
`
	c_layout = {funcs = len(protos), lab = true}
	text := protos
	// Even if an owned wrapper calls a lent one, neither is needed unless
	// something else uses that entry. Definitions aren't uses of themselves.
	for item in ([][2]string{
		{"lent", "static int lent(void) { (void)here; return 11; }\n"},
		{"through_table", "static int through_table(void) { return lent(); }\n"},
		{"helper_target", "static int helper_target(void) { return 22; }\n"},
		{"dead", "static int dead(void) { return dead_lent(); }\n"},
		{"dead_lent", "static int dead_lent(void) { (void)gone; return 33; }\n"},
	}) {
		text = strings.concatenate({text, item[1]})
		append(&c_layout.cuts, Cut{name = item[0], only_function = item[0], end = len(text)})
	}
	c_layout.tail = len(text)
	text = strings.concatenate({text, "int (*table)(void) = through_table;\nint main(void) { return table() + via_helper(); }\n"})
	for release in ([]bool{false, true}) {
		s := split_c(text, 40, release)
		all := strings.builder_make()
		for file, i in s.files {
			if !release && i < len(s.files)-1 do testing.expect(t, len(file) != 0)
			strings.write_string(&all, part_text(s, i))
		}
		result := strings.to_string(all)
		testing.expect_value(t, strings.count(result, "return lent();"), 1)
		testing.expect_value(t, strings.count(result, "return 11;"), 1)
		testing.expect_value(t, strings.count(result, "return 22;"), 1)
		testing.expect(t, !strings.contains(result, "dead"))
		testing.expect(t, !strings.contains(result, "gone"))
		locations := part_text(s, len(s.files)-1)
		testing.expect(t, strings.contains(locations, `const char here[] = "kept";`))
		testing.expect(t, strings.contains(locations, `const char inline_site[] = "helper";`))
	}
	constant :: "static const char unused[] = \"removed\";\n"
	c_layout = {funcs = len(constant), tail = len(constant), lab = true}
	s := split_c(constant + "int main(void) { return 0; }\n", 40)
	testing.expect_value(t, len(s.files), 2)
	testing.expect_value(t, len(s.files[1]), 0)
	testing.expect(t, strings.contains(part_text(s, 0), "int main(void)"))
}

// goes with the C path: how the C is cut into files.
@(test)
split_edits_keep_closures_and_private_data_with_their_user :: proc(t: ^testing.T) {
	old := c_layout
	defer c_layout = old
	build :: proc(files: int, number, literal: string, extra := "", lab := false) -> ^C_Split {
		inner := aprintf("lambda_fn_7_f_main_%s_1", number)
		outer := aprintf("lambda_fn_7_f_main_%s", number)
		protos := aprintf(`static int shared = 1;
static int lit_%s = %s;
static int %s(void);
static int %s(void);
static int fn_7_f_main(void);
`, literal, literal, inner, outer)
		c_layout = {funcs = len(protos), entry = "fn_7_f_main", lab = lab}
		text := protos
		pieces := [][2]string {
			{inner, aprintf("static int %s(void) {{ return lit_%s; }}\n", inner, literal)},
			{outer, aprintf("static int %s(void) {{ return %s(); }}\n", outer, inner)},
			{"fn_7_f_main", aprintf("static int fn_7_f_main(void) {{ %sreturn shared + %s(); }}\n", extra, outer)},
			{"other", "static int other(void) { return shared; }\n"},
			{"fn_8_f_main", "static int fn_8_f_main(void) { return 8; }\n"},
			{"lab_fn_7_f_main", "int lab_adapter(void) { return 7; }\n"},
		}
		for piece in pieces {
			text = strings.concatenate({text, piece[1]})
			append(&c_layout.cuts, Cut{name = piece[0], end = len(text)})
		}
		c_layout.tail = len(text)
		return split_c(strings.concatenate({text, "int main(void) { return fn_7_f_main(); }\n"}), files)
	}
	for files, trial in ([]int{7, 19, 7}) {
		lab := trial == 2
		before := build(files, "9", "1", lab = lab)
		moved := build(files, "10", "1", lab = lab)
		edited := build(files, "10", "2", lab = lab)
		testing.expect_value(t, len(moved.files), len(before.files))
		testing.expect_value(t, len(edited.files), len(before.files))
		drivers := 0
		for _, i in before.files {
			text := part_text(before, i)
			driver := strings.contains(text, "return shared +")
			if driver do drivers += 1
			testing.expect_value(t, strings.contains(text, "int lit_1 = 1;"), driver)
			testing.expect_value(t, strings.contains(text, "return lit_1;"), driver)
			testing.expect_value(t, strings.contains(text, "return lambda_fn_7_f_main_9_1();"), driver)
			if (lab || files == 19) && driver {
				testing.expect(t, strings.contains(text, "extern int shared;"))
				testing.expect(t, strings.contains(text, "lab_adapter(") && !strings.contains(text, "fn_8_f_main("))
				testing.expect(t, !strings.contains(text, "int shared =") && !strings.contains(text, "other(void)") && !strings.contains(text, "int main("))
			}
			testing.expect_value(t, part_key(before, i, 17) != part_key(moved, i, 17), driver)
			testing.expect_value(t, part_key(moved, i, 17) != part_key(edited, i, 17), driver)
			if !driver do testing.expect_value(t, part_text(edited, i), text)
		}
		testing.expect_value(t, drivers, 1)
	}
	// The driver is now large enough to compile on its own. Its closures keep
	// their own files, and the private literal stays with the closure that reads it.
	large := build(19, "9", "1", strings.repeat(" ", SPLIT_BYTES))
	for _, i in large.files {
		text := part_text(large, i)
		testing.expect_value(t, strings.contains(text, "return shared +"), i == 1)
		testing.expect_value(t, strings.contains(text, "int lit_1 = 1;"), strings.contains(text, "return lit_1;"))
		if i == 1 do testing.expect(t, !strings.contains(text, "return lit_1;"))
	}
}
