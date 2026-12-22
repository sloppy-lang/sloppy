#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// `sloppy loops`: which of a program's loops LLVM made work on several items at once, why it didn't for the rest, and how what each reads is laid out.
//
// It's a `--release` build. A strict one gives LLVM each function's lines, and the kit's writer saves the remarks of LLVM's loop vectorizer, one file for
// each part it optimizes. Through C, each function's lines are in its C, as for a debugger, and clang, which has the same vectorizer, saves them as YAML:
// one file, or one for each of ThinLTO's files, as that's where a big program's loops are optimised. Each remark is at a line of a `.slop` file, so it's
// matched to the loop the tree has there. The reasons say what the code LLVM was given does, so each is turned into what the Sloppy does by looking at the
// C of the line it points at, which for a strict build is written from the IR in `loops_text_of_ir`:
// `sl_index_unfit` is a bounds check, `SL_ADD` a check for overflow, `fn_..._f_name` a call of `name`. Some come from how Sloppy builds a program rather than from
// the program, which are marked so, for whoever works on the compiler.
//
// LLVM's own words change between versions, so what's printed comes from the remark's name, which changes less, and a name it doesn't know is passed on
// as LLVM put it. tests/loops checks the reasons by their codes, which are what `--machine` gives.

// Where the build's remarks go, set by `start_loop_remarks`: see `compile`.
loop_remarks: string

@(private = "file")
loops_dir: string

// Somewhere of its own in the cache for the build's remarks and program, so two at once don't mix. Returns where the program goes.
start_loop_remarks :: proc() -> string {
	cc := os.get_env("SLOPPY_CC", context.allocator)
	words := strings.fields(cc)
	// A strict build's remarks are LLVM's, from the writer, whatever compiles C.
	if !ir_only_build && len(words) > 0 && !strings.contains(filepath.base(words[0]), "clang") {
		fmt.eprintfln("sloppy: `loops` reads what clang says about each loop, and SLOPPY_CC says to use `%s`", words[0])
		os.exit(1)
	}
	base := os.get_env("XDG_CACHE_HOME", context.allocator)
	if base == "" do base = strings.concatenate({os.get_env("HOME", context.allocator), "/.cache"})
	loops_dir = fmt.aprintf("%s/sloppy/loops-%d", base, os.get_pid())
	if err := os.make_directory_all(loops_dir); err != nil && err != .Exist {
		fmt.eprintfln("sloppy: can't create %s: %v", loops_dir, err)
		os.exit(1)
	}
	loop_remarks = fmt.aprintf("%s/remarks", loops_dir)
	// The writer keeps a file of them for each part it optimizes, there.
	if ir_only_build do posix.setenv("LAB_LLVM_REMARKS", strings.clone_to_cstring(loops_dir), true)
	return fmt.aprintf("%s/program", loops_dir)
}

// A loop in the program's own code, or a library's with `--std`, and what the tree says it does each time round.
@(private = "file")
Loop :: struct {
	path:      string, // whole, as its `#line` says
	shown:     string, // as the program's errors name the file
	line, last: int, // the lines it spans
	text:      string, // its first line, as written
	is_while:  bool,
	function:  string,
	user:      bool, // in the program's own code rather than a library's
	var_name:  string, // `x` in `for x in xs`, or `i` in `for i in 0..n`
	counter:   string, // `i` in `for i, x in xs` or `for i in 0..n`
	spans:     string, // the list whose every position the counter goes through: `xs` in `for i, x in xs` or `for i in 0..xs.length`
	body:      string, // its source
	over:      ^Type, // what a `for` walks
	item:      ^Type, // what each time round reads, if it's a list's item
	reads:     [dynamic]string, // the item's fields it reads
	deep:      string, // a field of a field it reads, through a second object: `x.a.b`
	indexed:   [dynamic]Indexed,
	walks_map: string, // `entries`, `keys` or `values`, when it walks a map
	lookups:   int, // maps it looks things up in
	inner:     bool, // has a loop of its own inside it
	leaves:    int, // the line of a `return` or `break` that leaves it, or 0
	copies:    [dynamic]Copy, // one for each place clang compiled it: a function can be copied into each caller, and made once for each type
	in_program: bool, // its function's C is there, so clang saw it
}

// `xs[i]` in a loop's body.
@(private = "file")
Indexed :: struct {
	list:    ^Type,
	line:    int,
	text:    string,
	in_range: bool, // known to be in range before the loop starts, as `xs[i]` in `for i in 0..xs.length` with nothing in the loop changing its length
	checked:  bool, // its C checks it: the generator leaves out what it knows is in range, as `in_range` for a `List`
	other:    bool, // its index is the loop's counter, which goes through the positions of another list
}

@(private = "file")
Outcome :: enum {
	Not_Vectorized,
	Vectorized,
	Interleaved, // not several items at once, but several times round at once
}

@(private = "file")
Copy :: struct {
	outcome:  Outcome,
	width, interleave: int,
	function: string, // the C function it ended up in
	analyses: [dynamic]Remark,
	headline: Remark, // the remark that said how it went
	orphan:   bool, // no remark said how it went, only why it couldn't: clang says nothing more about a loop with an early exit
}

@(private = "file")
Remark :: struct {
	kind, name: string, // `Passed`, `Missed` or `Analysis...`, and what clang calls it
	file:       string,
	line:       int,
	function:   string,
	text:       string, // what clang said, in its own words
	width, interleave: int,
}

@(private = "file")
Whose :: enum {
	Code, // the program would have to change
	Generator, // how Sloppy writes C would
}

@(private = "file")
Reason :: struct {
	code:   string, // what `--machine` and the tests go by
	whose:  Whose,
	lines:  [dynamic]int, // where it is in the loop
	names:  [dynamic]string, // what it's about, such as the functions called, which `<names>` in its text stands for
	text:   string,
	joined: string, // what goes between the last two names
	secondary: bool, // from how Sloppy writes C, beside something in the program that would stop the loop anyway
}

// A function's lines, for saying which one a remark outside a loop is in.
@(private = "file")
Fn_Span :: struct {
	path: string,
	first, last: int,
	name: string,
}

@(private = "file")
State :: struct {
	loops:   [dynamic]Loop,
	fns:     [dynamic]Fn_Span,
	paths:   map[string]bool, // the whole path of each file whose loops are reported
	chunks:  map[string]string, // the C of each line of those files, by `path\x00line`
	resolved: map[string]string, // what a remark calls a file, to its whole path, or "" for none of those
	cwd:     string,
}

@(private = "file")
st: State

// Prints the report for the program just built, and removes what the build left. Returns the exit code.
report_loops :: proc(c_source: string) -> int {
	defer clean_loops_dir()
	// What each item is in memory is said in C's terms, as `type_layout` works it out, which a strict build's values are laid out as.
	if ir_only_build do c_layouts_after_a_strict_build()
	if os.get_env("SLOPPY_LOOPS_KEEP", context.temp_allocator) != "" do _ = os.write_entire_file(fmt.tprintf("%s/program.c", loops_dir), transmute([]u8)c_source)
	st.cwd, _ = os.get_working_directory(context.allocator)
	for pkg in c.packages do collect_package(pkg, pkg.lib == nil && pkg != c.prelude && pkg != c.sql_pkg && pkg.file != nil && !strings.has_prefix(pkg.file.path, "<"))
	if lines_in_libraries && c.prelude != nil do collect_package(c.prelude, false)
	read_chunks(c_source)
	for &l in st.loops do l.in_program = key_of(l.path, l.line) in st.chunks
	remarks := read_remarks()
	if len(remarks) == 0 {
		fmt.eprintfln("sloppy: LLVM said nothing about any loop, so there's nothing to report.%s", ir_only_build ? "" : " It may be that this clang doesn't save remarks.")
		return 1
	}
	assign(remarks[:])
	if machine do print_machine()
	else do print_report()
	return 0
}

// SLOPPY_LOOPS_KEEP keeps clang's remarks and the program, and says where they are.
@(private = "file")
clean_loops_dir :: proc() {
	if loops_dir == "" do return
	if os.get_env("SLOPPY_LOOPS_KEEP", context.temp_allocator) != "" {
		fmt.eprintfln("sloppy: LLVM's remarks are in %s", loops_dir)
		return
	}
	if entries, err := os.read_all_directory_by_path(loops_dir, context.temp_allocator); err == nil {
		for entry in entries do os.remove(entry.fullpath)
	}
	os.remove(loops_dir)
}

// A file as a person here would name it: from this directory, if it's below it.
@(private = "file")
shown_from_here :: proc(path: string) -> string {
	if !filepath.is_abs(path) do return path
	if strings.has_prefix(path, st.cwd) && len(path) > len(st.cwd) && path[len(st.cwd)] == '/' do return path[len(st.cwd) + 1:]
	if rel, err := filepath.rel(st.cwd, path, context.allocator); err == nil do return rel
	return path
}

// What `#line` names a file by, as `debug_path` makes it.
@(private = "file")
whole_path :: proc(path: string) -> string {
	if filepath.is_abs(path) do return path
	whole, _ := filepath.clean(fmt.tprintf("%s/%s", st.cwd, path), context.allocator)
	return whole
}

@(private = "file")
key_of :: proc(path: string, line: int) -> string {
	return fmt.aprintf("%s\x00%d", path, line)
}

@(private = "file")
Walker :: struct {
	pkg:      ^Package,
	user:     bool,
	function: string,
	open:     [dynamic]int, // the loops it's inside, innermost last, in this function or closure
}

@(private = "file")
collect_package :: proc(pkg: ^Package, user: bool) {
	if pkg == nil || pkg.ast == nil || pkg.file == nil do return
	if !user && !lines_in_libraries do return
	w := Walker{pkg = pkg, user = user}
	for d in pkg.ast.fns {
		if d.body == nil || d.is_generated || d.written_at != nil || d.pos.offset < 0 || strings.has_prefix(d.name, "$") do continue
		if _, merged := merged_sources[rawptr(d)]; merged do continue
		w.function = d.owner != "" ? fmt.aprintf("%s.%s", d.owner, d.name) : d.name
		path := path_at(pkg.file, d.pos.offset)
		whole := whole_path(path)
		st.paths[whole] = true
		append(&st.fns, Fn_Span{whole, int(d.pos.line), int(d.pos.line) + lines_between(pkg.file.text, d.pos.offset, d.body.end), w.function})
		walk_block(&w, d.body)
	}
}

@(private = "file")
lines_between :: proc(text: string, from, to: int) -> int {
	if from < 0 || to > len(text) || from >= to do return 0
	return strings.count(text[from:to], "\n")
}

// The line something starts on, as written, without its indentation or a `{` at its end.
@(private = "file")
line_text :: proc(text: string, offset: int) -> string {
	if offset < 0 || offset > len(text) do return ""
	start := strings.last_index_byte(text[:offset], '\n') + 1
	end := strings.index_byte(text[offset:], '\n')
	line := end < 0 ? text[start:] : text[start:offset + end]
	return strings.trim_space(strings.trim_suffix(strings.trim_space(line), "{"))
}

@(private = "file")
walk_block :: proc(w: ^Walker, b: ^Block) {
	if b == nil do return
	for s in b.stmts do walk_stmt(w, s)
}

@(private = "file")
open_loop :: proc(w: ^Walker, s: ^Stmt, body: ^Block, is_while: bool) -> int {
	text := w.pkg.file.text
	path := path_at(w.pkg.file, s.pos.offset)
	end := min(body != nil ? body.end : s.end, len(text))
	l := Loop {
		path     = whole_path(path),
		shown    = shown_from_here(path),
		line     = int(s.pos.line),
		last     = int(s.pos.line) + lines_between(text, s.pos.offset, end),
		text     = line_text(text, s.pos.offset),
		body     = text[s.pos.offset:max(end, s.pos.offset)],
		is_while = is_while,
		function = w.function,
		user     = w.user,
	}
	if len(w.open) > 0 do st.loops[w.open[len(w.open) - 1]].inner = true
	append(&st.loops, l)
	return len(st.loops) - 1
}

// What one time round a `for` over this gets, if it's a list's item.
@(private = "file")
item_of :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if t == nil || t.kind != .Named || !t.info.is_prelude || len(t.args) == 0 do return nil
	switch t.info.name {
	case "List", "MutList": return is_concrete(t.args[0]) ? t.args[0] : nil
	}
	return nil
}

// Whether a type is known as it's written, and not a generic's `T`, which is something else in each copy of its function.
@(private = "file")
is_concrete :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil do return false
	#partial switch t.kind {
	case .Param, .Poison: return false
	case .Named, .Variant:
		for a in t.args do if !is_concrete(a) do return false
	case .Set:
		for m in type_members(t) do if !is_concrete(m) do return false
	}
	return true
}

@(private = "file")
is_map :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.is_prelude && (t.info.name == "Map" || t.info.name == "MutMap" || t.info.name == "SharedMap")
}

@(private = "file")
walk_stmt :: proc(w: ^Walker, s: ^Stmt) {
	if s == nil do return
	switch v in s.v {
	case Let_Stmt:
		walk_expr(w, v.value)
		walk_block(w, v.otherwise)
	case Assign_Stmt:
		walk_expr(w, v.target)
		walk_expr(w, v.value)
	case Expr_Stmt:
		walk_expr(w, v.expr)
	case Return_Stmt:
		walk_expr(w, v.value)
		for at in w.open do if st.loops[at].leaves == 0 do st.loops[at].leaves = int(s.pos.line)
	case Jump_Stmt:
		if !v.is_continue && len(w.open) > 0 {
			at := w.open[len(w.open) - 1]
			if st.loops[at].leaves == 0 do st.loops[at].leaves = int(s.pos.line)
		}
	case While_Stmt:
		at := open_loop(w, s, v.body, true)
		append(&w.open, at)
		walk_expr(w, v.cond)
		walk_block(w, v.body)
		pop(&w.open)
	case For_Stmt:
		walk_expr(w, v.iterable)
		if for_is_inline(v) || for_table(v) != nil {
			walk_block(w, v.body)
			return
		}
		at := open_loop(w, s, v.body, false)
		l := &st.loops[at]
		l.over = v.iterable.type
		l.var_name = v.name
		l.counter = for_index_name(v)
		src := w.pkg.file.text
		if r, is_range := v.iterable.v.(Range_Expr); is_range {
			l.counter = v.name
			// `0..xs.length`
			if from, is_int := r.from.v.(Int_Lit); is_int && from.text == "0" && !r.inclusive && r.to != nil {
				if f, is_field := r.to.v.(Field_Expr); is_field && f.name == "length" && f.base != nil && item_of(f.base.type) != nil do l.spans = src[f.base.pos.offset:f.base.end]
			}
		} else {
			l.item = item_of(v.iterable.type)
			if l.item != nil && l.counter != "" do l.spans = src[v.iterable.pos.offset:v.iterable.end]
		}
		if call, is_call := v.iterable.v.(Call); is_call {
			if f, is_field := call.callee.v.(Field_Expr); is_field && f.base != nil && is_map(f.base.type) && (f.name == "entries" || f.name == "keys" || f.name == "values") {
				l.walks_map = f.name
			}
		}
		append(&w.open, at)
		walk_block(w, v.body)
		pop(&w.open)
	case Defer_Stmt:
		walk_expr(w, v.expr)
	case Assert_Stmt:
		walk_expr(w, v.cond)
	case Scope_Stmt:
		walk_block(w, v.body)
	}
}

// Notes what the innermost loop reads of its item: `x.price` for `for x in xs`, or `xs[i].price` for `for i in 0..n`.
@(private = "file")
note_field :: proc(w: ^Walker, e: ^Expr, v: Field_Expr) {
	if len(w.open) == 0 || v.base == nil do return
	l := &st.loops[w.open[len(w.open) - 1]]
	base := v.base
	deeper := ""
	// `x.a.b`: `a` is read, and `b` is in the object `a` points to.
	if inner, nested := base.v.(Field_Expr); nested && inner.base != nil {
		if id, is_id := inner.base.v.(Ident); is_id && id.name == l.var_name && l.item != nil {
			if t := prune(inner.base.type); t != nil && t.kind == .Named && (t.info.kind == .Record || t.info.kind == .Union) {
				if at := prune(base.type); at != nil && at.kind == .Named && (at.info.kind == .Record || at.info.kind == .Union) && !at.info.is_tuple do deeper = fmt.aprintf("%s.%s.%s", id.name, inner.name, v.name)
			}
		}
	}
	if deeper != "" && l.deep == "" do l.deep = deeper
	reads_item := false
	#partial switch b in base.v {
	case Ident:
		reads_item = b.name == l.var_name && l.item != nil
	case Index_Expr:
		if id, is_id := b.index.v.(Ident); is_id && l.counter != "" && id.name == l.counter && l.spans != "" {
			if l.item == nil do l.item = item_of(b.base.type)
			reads_item = l.item != nil
		}
	}
	if reads_item && !slice.contains(l.reads[:], v.name) do append(&l.reads, v.name)
}

@(private = "file")
walk_expr :: proc(w: ^Walker, e: ^Expr) {
	if e == nil do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Ident, Dot_Name, Match_Type:
	case String_Lit:
		for part in v.parts do walk_expr(w, part)
	case List_Lit:
		for item in v.items do walk_expr(w, item)
	case Field_Expr:
		note_field(w, e, v)
		walk_expr(w, v.base)
	case Call:
		if len(w.open) > 0 {
			if f, is_field := v.callee.v.(Field_Expr); is_field && f.base != nil && is_map(f.base.type) && (f.name == "get" || f.name == "has" || f.name == "put") {
				st.loops[w.open[len(w.open) - 1]].lookups += 1
			}
		}
		walk_expr(w, v.callee)
		for arg in v.args do walk_expr(w, arg.value)
		walk_expr(w, call_trailing(v))
	case Record_Lit:
		for field in v.fields do if !field.from_default do walk_expr(w, field.value)
	case With_Expr:
		walk_expr(w, v.base)
		for field in v.fields do walk_expr(w, field.value)
	case Into_Expr:
		walk_expr(w, v.base)
		walk_expr(w, v.literal)
	case Lambda:
		// A closure's loops are its own, and a `return` in it doesn't leave the loop around it.
		outer := w.open
		w.open = make([dynamic]int)
		walk_expr(w, v.body)
		w.open = outer
	case Binary:
		walk_expr(w, v.left)
		walk_expr(w, v.right)
	case Unary:
		walk_expr(w, v.value)
	case Try_Expr:
		walk_expr(w, v.value)
	case If_Expr:
		walk_expr(w, v.cond)
		for clause in if_clauses(v) do walk_expr(w, clause.value)
		walk_block(w, v.then)
		walk_expr(w, v.otherwise)
	case Match_Expr:
		walk_expr(w, v.subject)
		for arm in v.arms {
			walk_expr(w, arm.guard)
			walk_expr(w, arm.body)
		}
	case Is_Expr:
		walk_expr(w, v.value)
	case Block_Expr:
		walk_block(w, v.block)
	case Range_Expr:
		walk_expr(w, v.from)
		walk_expr(w, v.to)
	case Index_Expr:
		if len(w.open) > 0 && v.base != nil {
			l := &st.loops[w.open[len(w.open) - 1]]
			if is_map(v.base.type) {
				l.lookups += 1
			} else if item_of(v.base.type) != nil {
				src := w.pkg.file.text
				id, is_id := v.index.v.(Ident)
				base := src[v.base.pos.offset:min(v.base.end, len(src))]
				in_range := is_id && l.counter != "" && id.name == l.counter && base == l.spans && !strings.contains(l.body, fmt.tprintf("%s = ", base))
				// A `MutList`'s length can change in the loop, as far as the C compiler knows, unless nothing in it can change it.
				if t := prune(v.base.type); in_range && t.kind == .Named && t.info.name == "MutList" {
					for change in ([]string{".push(", ".pop(", ".insert(", ".remove(", ".clear("}) do if strings.contains(l.body, change) do in_range = false
				}
				other := is_id && l.counter != "" && id.name == l.counter && l.spans != "" && base != l.spans
				append(&l.indexed, Indexed{v.base.type, int(e.pos.line), src[e.pos.offset:min(e.end, len(src))], in_range, !(v.base in index_check_left_out), other})
			}
		}
		walk_expr(w, v.base)
		walk_expr(w, v.index)
	case Path_Expr:
		for s in v.steps do walk_expr(w, s.index)
	}
}

// The C of each line of the files reported on, from the `#line`s a build for a debugger has. A function's C between two of them is all on one line.
@(private = "file")
read_chunks :: proc(c_source: string) {
	text := c_source
	path := ""
	line := 0
	for each in strings.split_lines_iterator(&text) {
		if strings.has_prefix(each, "#line ") {
			rest := each[len("#line "):]
			space := strings.index_byte(rest, ' ')
			number := space < 0 ? rest : rest[:space]
			line, _ = strconv.parse_int(number)
			if space >= 0 do path = c_unquote(strings.trim_space(rest[space + 1:]))
			continue
		}
		if path != "" && path in st.paths {
			key := key_of(path, line)
			st.chunks[key] = strings.concatenate({st.chunks[key] or_else "", each, "\n"})
		}
		line += 1
	}
}

@(private = "file")
c_unquote :: proc(text: string) -> string {
	if len(text) < 2 || text[0] != '"' do return text
	b := strings.builder_make()
	for i := 1; i < len(text) - 1; i += 1 {
		if text[i] == '\\' && i + 1 < len(text) - 1 do i += 1
		strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}

// Every remark the build saved: one file for a program compiled as one, or one for each file ThinLTO optimised, named after it.
@(private = "file")
read_remarks :: proc() -> [dynamic]Remark {
	out := make([dynamic]Remark)
	entries, err := os.read_all_directory_by_path(loops_dir, context.allocator)
	if err != nil do return out
	names := make([dynamic]string)
	for entry in entries do if strings.has_prefix(entry.name, "remarks") || strings.has_suffix(entry.name, ".remarks.yaml") do append(&names, entry.fullpath)
	// In the order ThinLTO numbered them, so a report comes out the same each time.
	slice.sort_by(names[:], proc(a, b: string) -> bool {
		number :: proc(name: string) -> int {
			n, _ := strconv.parse_int(strings.trim_suffix(name[strings.last_index(name, ".thin.") + 6:], "."))
			return strings.contains(name, ".thin.") ? n : -1
		}
		// A strict build's are by part, `part-00.o.remarks.yaml`, in order of their names.
		return number(a) < number(b) || number(a) == number(b) && a < b
	})
	for name in names {
		data, read_err := os.read_entire_file(name, context.allocator)
		if read_err != nil do continue
		parse_remarks(string(data), &out)
	}
	return out
}

// Clang's YAML, which only ever has this shape: a document for each remark, its fields at the start of a line, and `Args` a list of one-key maps.
@(private = "file")
parse_remarks :: proc(text: string, out: ^[dynamic]Remark) {
	text := text
	r: Remark
	open := false
	in_loc := false
	loc := strings.builder_make()
	finish :: proc(out: ^[dynamic]Remark, r: Remark) {
		if r.kind != "" do append(out, r)
	}
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "--- !") {
			if open do finish(out, r)
			r = Remark{kind = strings.clone(strings.trim_space(line[len("--- !"):]))}
			open = true
			continue
		}
		if !open do continue
		if in_loc {
			strings.write_string(&loc, line)
			if strings.contains(line, "}") {
				in_loc = false
				r.file, r.line = read_loc(strings.to_string(loc))
			}
			continue
		}
		switch {
		case strings.has_prefix(line, "Name:"):
			r.name = strings.clone(yaml_value(line[len("Name:"):]))
		case strings.has_prefix(line, "Function:"):
			r.function = strings.clone(yaml_value(line[len("Function:"):]))
		case strings.has_prefix(line, "DebugLoc:"):
			strings.builder_reset(&loc)
			strings.write_string(&loc, line)
			if strings.contains(line, "}") do r.file, r.line = read_loc(line)
			else do in_loc = true
		case strings.has_prefix(line, "  - "):
			item := line[len("  - "):]
			colon := strings.index_byte(item, ':')
			if colon < 0 do continue
			key, value := item[:colon], yaml_value(item[colon + 1:])
			switch key {
			case "VectorizationFactor": r.width, _ = strconv.parse_int(value)
			case "InterleaveCount": r.interleave, _ = strconv.parse_int(value)
			}
			r.text = strings.concatenate({r.text, value})
		case line == "...":
			finish(out, r)
			open = false
		}
	}
	if open do finish(out, r)
}

// `{ File: 'src/a.slop', Line: 12, Column: 0 }`
@(private = "file")
read_loc :: proc(text: string) -> (file: string, line: int) {
	at := strings.index(text, "File:")
	if at < 0 do return
	rest := strings.trim_left_space(text[at + len("File:"):])
	if strings.has_prefix(rest, "'") {
		b := strings.builder_make()
		i := 1
		for i < len(rest) {
			if rest[i] == '\'' {
				if i + 1 < len(rest) && rest[i + 1] == '\'' {
					strings.write_byte(&b, '\'')
					i += 2
					continue
				}
				break
			}
			strings.write_byte(&b, rest[i])
			i += 1
		}
		file = strings.to_string(b)
	} else {
		end := strings.index_byte(rest, ',')
		file = strings.clone(strings.trim_space(end < 0 ? rest : rest[:end]))
	}
	if l := strings.index(text, "Line:"); l >= 0 {
		digits := strings.trim_left_space(text[l + len("Line:"):])
		n := 0
		for n < len(digits) && digits[n] >= '0' && digits[n] <= '9' do n += 1
		line, _ = strconv.parse_int(digits[:n])
	}
	return
}

@(private = "file")
yaml_value :: proc(text: string) -> string {
	value := strings.trim_space(text)
	if len(value) >= 2 && value[0] == '\'' && value[len(value) - 1] == '\'' {
		unquoted, _ := strings.replace_all(value[1:len(value) - 1], "''", "'")
		return unquoted
	}
	if len(value) >= 2 && value[0] == '"' && value[len(value) - 1] == '"' do return value[1:len(value) - 1]
	return value
}

// The whole path of a file a remark names, if it's one reported on. Clang writes one under the directory it ran in from there, so it's matched by its end.
@(private = "file")
resolve :: proc(file: string) -> string {
	if file == "" do return ""
	if found, ok := st.resolved[file]; ok do return found
	found := ""
	if file in st.paths {
		found = file
	} else if !filepath.is_abs(file) {
		joined := whole_path(file)
		if joined in st.paths do found = joined
		else {
			for path in st.paths {
				if strings.has_suffix(path, file) && len(path) > len(file) && path[len(path) - len(file) - 1] == '/' {
					found = path
					break
				}
			}
		}
	}
	st.resolved[strings.clone(file)] = found
	return found
}

// The loop a remark of how one went is about. Clang puts a `for` at its first line. A `while` is a C `while (1)`, which has nothing to say where it
// starts, so it's put at a line of its body. Anything else at a line inside a `for` is another loop, of a call's that was copied in there.
@(private = "file")
loop_at :: proc(path: string, line: int) -> int {
	best := -1
	for l, i in st.loops {
		if l.path != path || line < l.line || line > l.last do continue
		if l.line == line do return i
		if l.is_while && (best < 0 || l.line >= st.loops[best].line) do best = i
	}
	if best >= 0 do for l in st.loops do if l.path == path && !l.is_while && line > l.line && line <= l.last && l.line > st.loops[best].line do return -1
	return best
}

// The innermost loop with this line, for a remark of why one couldn't be done, which is at whatever line stopped it.
@(private = "file")
loop_around :: proc(path: string, line: int) -> int {
	best := -1
	for l, i in st.loops {
		if l.path != path || line < l.line || line > l.last do continue
		if best < 0 || l.line >= st.loops[best].line do best = i
	}
	return best
}

@(private = "file")
OUTCOME_NAMES :: []string{"Vectorized", "Interleaved", "MissedDetails", "VectorizationNotBeneficial", "MissedExplicitlyDisabled"}

// Gives each remark to its loop. A loop's remarks come one after another: why it couldn't, then how it went. A loop that leaves early has only the why.
@(private = "file")
assign :: proc(remarks: []Remark) {
	pending := make([dynamic]Remark)
	function := ""
	orphans := make(map[int]int) // a loop's copy made of remarks with no outcome, in this function
	last_loop := -1
	// Only an early exit's reasons come with nothing after them. Any other reason outside the loop whose outcome follows is another loop's.
	orphan :: proc(a: Remark, orphans: ^map[int]int) {
		path := resolve(a.file)
		if path == "" || !slice.contains(EARLY_EXITS, a.name) do return
		at := loop_around(path, a.line)
		if at < 0 do return
		copy_at, has := orphans^[at]
		if !has {
			append(&st.loops[at].copies, Copy{function = a.function, orphan = true})
			copy_at = len(st.loops[at].copies) - 1
			orphans^[at] = copy_at
		}
		append(&st.loops[at].copies[copy_at].analyses, a)
	}
	for r in remarks {
		if r.function != function {
			for a in pending do orphan(a, &orphans)
			clear(&pending)
			clear(&orphans)
			function = r.function
			last_loop = -1
		}
		if strings.has_prefix(r.kind, "Analysis") {
			append(&pending, r)
			continue
		}
		at := -1
		if path := resolve(r.file); path != "" do at = loop_at(path, r.line)
		// What's said of interleaving after it wasn't worth vectorizing is the same loop.
		if strings.has_prefix(r.name, "Interleav") {
			if last_loop >= 0 && len(pending) == 0 {
				cp := &st.loops[last_loop].copies[len(st.loops[last_loop].copies) - 1]
				if r.name == "Interleaved" {
					cp.outcome = .Interleaved
					cp.interleave = r.interleave
				}
				continue
			}
		}
		if !slice.contains(OUTCOME_NAMES, r.name) && r.kind != "Passed" && r.kind != "Missed" {
			continue
		}
		if at < 0 {
			// Another loop's: a library's or the runtime's, which may be at a line of the program's where it was copied in. What's said at that same place
			// is about it.
			for a in pending do if a.file != r.file || a.line != r.line do orphan(a, &orphans)
			clear(&pending)
			last_loop = -1
			continue
		}
		cp := Copy{function = r.function, headline = r, width = r.width, interleave = r.interleave}
		switch {
		case r.name == "Vectorized": cp.outcome = .Vectorized
		case r.name == "Interleaved": cp.outcome = .Interleaved
		}
		l := &st.loops[at]
		// A `for` always has a counter, so a loop with none at its first line is a call's that was copied in there, as when the whole loop is on one line.
		counterless := false
		for a in pending do counterless = counterless || a.name == "NoInductionVariable" && resolve(a.file) == l.path && a.line == r.line
		if counterless && !l.is_while {
			clear(&pending)
			last_loop = -1
			continue
		}
		for a in pending {
			path := resolve(a.file)
			if path == l.path && a.line >= l.line && a.line <= l.last || path == "" || !(path in st.paths) do append(&cp.analyses, a)
			else do orphan(a, &orphans)
		}
		clear(&pending)
		append(&l.copies, cp)
		last_loop = at
	}
	for a in pending do orphan(a, &orphans)
}

// What a line's C calls and checks, which is what clang's reasons are about.
@(private = "file")
C_Calls :: struct {
	bounds, overflow, divide, shift, convert, panics, counts, allocates, adds, builds, table, closure, method, unwinding: bool,
	fns:     [dynamic]string, // the program's functions, and the prelude's, by their names in it
	runtime: [dynamic]string, // the runtime's own, as `sl_print`
}

@(private = "file")
calls_in :: proc(text: string) -> C_Calls {
	out: C_Calls
	is_word :: proc(ch: u8) -> bool {return ch == '_' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9'}
	if strings.contains(text, "sl_unwinding") do out.unwinding = true
	text := without_unwinding(text)
	if strings.contains(text, "->fn))(") do out.closure = true
	if strings.contains(text, "->vt[") || strings.contains(text, ".vt[") do out.method = true
	i := 0
	for i < len(text) {
		ch := text[i]
		if ch == '"' {
			i += 1
			for i < len(text) && text[i] != '"' {
				if text[i] == '\\' do i += 1
				i += 1
			}
			i += 1
			continue
		}
		if !is_word(ch) || i > 0 && is_word(text[i - 1]) {
			i += 1
			continue
		}
		start := i
		for i < len(text) && is_word(text[i]) do i += 1
		if i >= len(text) || text[i] != '(' do continue
		word := strings.trim_suffix(text[start:i], "_FAILS")
		switch {
		case word == "sl_index_unfit": out.bounds = true
		case word == "SL_ADD" || word == "SL_SUB" || word == "SL_MUL" || word == "SL_NEG": out.overflow = true
		case word == "SL_DIV" || word == "SL_REM": out.divide = out.divide || !by_constant(text[i:])
		case word == "SL_SHL" || word == "SL_SHR": out.shift = out.shift || !by_constant(text[i:])
		case word == "SL_FLOAT_TO_INT" || word == "sl_float_unfit": out.convert = true
		case strings.has_prefix(word, "sl_panic"): out.panics = true
		case strings.has_prefix(word, "sl_retain") || strings.has_prefix(word, "sl_release") || is_numbered(word, "rel_") || is_numbered(word, "ret_"): out.counts = true
		case strings.has_prefix(word, "sl_alloc") || strings.has_prefix(word, "list_new_") || strings.has_prefix(word, "list_copy_") || strings.has_prefix(word, "sl_string_new") || strings.has_prefix(word, "sl_string_copy"): out.allocates = true
		case strings.has_prefix(word, "list_push_"): out.adds = true
		case strings.has_prefix(word, "sl_b_") || strings.has_prefix(word, "show_"): out.builds = true
		case strings.has_prefix(word, "table_"): out.table = true
		case strings.has_prefix(word, "fn_"):
			at := strings.index(word, "_f_")
			if at < 0 do continue
			name := c_field_name(strings.trim_suffix(word[at + 3:], "_lent"))
			if !slice.contains(out.fns[:], name) do append(&out.fns, name)
		case strings.has_prefix(word, "sl_") && word != "sl_where":
			if !slice.contains(out.runtime[:], word) do append(&out.runtime, word)
		}
	}
	return out
}

// The name `c_field` in types_layout.odin wrote, without its `f_`: `__` is `$`, `_u` is `_`, and `_` and two hex digits a byte.
c_field_name :: proc(written: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(written); i += 1 {
		if written[i] != '_' || i + 1 >= len(written) {
			strings.write_byte(&b, written[i])
			continue
		}
		switch next := written[i + 1]; {
		case next == '_':
			strings.write_byte(&b, '$')
			i += 1
		case next == 'u':
			strings.write_byte(&b, '_')
			i += 1
		case i + 2 < len(written):
			if byte, ok := strconv.parse_uint(written[i + 1:i + 3], 16); ok {
				strings.write_byte(&b, u8(byte))
				i += 2
			} else {
				strings.write_byte(&b, '_')
			}
		case:
			strings.write_byte(&b, '_')
		}
	}
	return strings.to_string(b)
}

// Whether the checked `/`, `%` or shift whose arguments start here is by a number written out, other than 0 and -1, which clang folds away: as
// `(int64_t, a, ((int64_t)2LL), "where")`.
@(private = "file")
by_constant :: proc(text: string) -> bool {
	depth := 0
	commas := 0
	start := -1
	for ch, i in text {
		switch ch {
		case '(': depth += 1
		case ')':
			depth -= 1
			if depth == 0 do return false
		case ',':
			if depth != 1 do continue
			commas += 1
			if commas == 2 do start = i + 1
			if commas == 3 {
				arg := strings.trim_space(text[start:i])
				arg = strings.trim_suffix(strings.trim_suffix(arg, ")"), "LL")
				if close := strings.last_index_byte(arg, ')'); close >= 0 do arg = arg[close + 1:]
				if arg == "" || arg == "0" || arg == "-1" || arg == "0U" do return false
				for c in arg do if (c < '0' || c > '9') && c != 'U' && c != '-' do return false
				return true
			}
		}
	}
	return false
}

// The C without what runs when a task is being stopped, after each call in a program with tasks: it lets go of what's held and returns, which is a way
// out of the loop (`task-check`), and not something done each time round. The same way out is in the branch of a check that failed, after the call
// that says why, which stays, as the check is the loop's.
@(private = "file")
without_unwinding :: proc(text: string) -> string {
	MARK :: "if (SL_UNLIKELY("
	if !strings.contains(text, MARK) do return text
	b := strings.builder_make(context.temp_allocator)
	rest := text
	for {
		at := strings.index(rest, MARK)
		if at < 0 do break
		// The condition, to its last bracket, and the block after it.
		close := at + 3
		for depth := 0; close < len(rest); close += 1 {
			if rest[close] == '(' do depth += 1
			if rest[close] == ')' {
				depth -= 1
				if depth == 0 do break
			}
		}
		if !strings.has_prefix(rest[min(close + 1, len(rest)):], " {") {
			strings.write_string(&b, rest[:at + len(MARK)])
			rest = rest[at + len(MARK):]
			continue
		}
		open := close + 2
		end := open
		for depth := 0; end < len(rest); end += 1 {
			if rest[end] == '{' do depth += 1
			if rest[end] == '}' {
				depth -= 1
				if depth == 0 do break
			}
		}
		body := rest[open + 1:min(end, len(rest))]
		switch {
		case rest[at + len(MARK):close] == "sl_unwinding)":
			strings.write_string(&b, rest[:at])
		case strings.contains(body, "return"):
			strings.write_string(&b, rest[:open + 1])
			if first := strings.index_byte(body, ';'); first >= 0 && strings.contains(body[:first], "_unfit(") do strings.write_string(&b, body[:first + 1])
			strings.write_string(&b, " }")
		case:
			strings.write_string(&b, rest[:min(end + 1, len(rest))])
		}
		rest = rest[min(end + 1, len(rest)):]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

@(private = "file")
is_numbered :: proc(word, prefix: string) -> bool {
	if !strings.has_prefix(word, prefix) || len(word) == len(prefix) do return false
	for ch in word[len(prefix):] do if ch < '0' || ch > '9' do return false
	return true
}

// The C of a line, and only what's inside the loop on the loop's own first line, which also has what's done before the loop starts.
@(private = "file")
chunk_at :: proc(l: ^Loop, path: string, line: int) -> string {
	text := st.chunks[key_of(path, line)] or_else ""
	if path != l.path || line != l.line do return text
	for start in ([]string{"for (", "while ("}) {
		if at := strings.index(text, start); at >= 0 do return text[at:]
	}
	return text
}

@(private = "file")
EARLY_EXITS :: []string{"TooManyUncountableEarlyExits", "EarlyExitNotLatchPredecessor", "UnsafeOperationsEarlyExitLoop", "PotentiallyFaultingLoadsNotSupported", "PotentiallyFaultingEarlyExitLoop", "WritesInEarlyExitLoop", "RecurrencesInEarlyExitLoop", "NoConditionLoadForEarlyExitLoop", "EarlyExitLoadInvariantAddress", "EarlyExitLoopWithStridedFaultOnlyFirstLoad", "EarlyExitTooManySuccessors", "UncountableEarlyExitLoopsUnsupported", "CantVectorizeEarlyExit"}

@(private = "file")
UNKNOWN_COUNTS :: []string{"UnsupportedUncountableLoop", "CantComputeNumberOfIterations", "NoInductionVariable", "NoIntegerInductionVariable"}

@(private = "file")
CALLS :: []string{"CantVectorizeLibcall", "CantVectorizeCall", "CantVectorizeInstruction", "NoCFGForSelect", "CantVectorizeInstructionReturnType", "CantVectorizeIntrinsic"}

// Adds a reason, or the line and names to one already there with the same code and text.
@(private = "file")
add_reason :: proc(out: ^[dynamic]Reason, code: string, whose: Whose, line: int, text: string, names: []string = nil, joined := "or") {
	for &each in out {
		if each.code != code || each.text != text do continue
		if line != 0 && !slice.contains(each.lines[:], line) do append(&each.lines, line)
		for n in names do if !slice.contains(each.names[:], n) do append(&each.names, n)
		return
	}
	r := Reason{code = code, whose = whose, text = text, joined = joined}
	if line != 0 do append(&r.lines, line)
	for n in names do append(&r.names, n)
	append(out, r)
}

// What a reason says, with its names put in.
@(private = "file")
reason_text :: proc(r: Reason) -> string {
	text := r.text
	one := len(r.names) == 1
	text, _ = strings.replace_all(text, "<names>", names_list(r.names[:], r.joined))
	text, _ = strings.replace_all(text, "<check>", one ? "checks that its position is" : "check that their positions are")
	text, _ = strings.replace_all(text, "<call>", one ? "its call of" : "one of its calls, of")
	text, _ = strings.replace_all(text, "<call,>", one ? "" : ",")
	return text
}

// `line 4: `, or `lines 4 and 9: `, leaving out the loop's own first line.
@(private = "file")
lines_text :: proc(r: Reason, l: ^Loop) -> string {
	lines := make([dynamic]string, context.temp_allocator)
	sorted := slice.clone(r.lines[:], context.temp_allocator)
	slice.sort(sorted)
	for n in sorted do if n != l.line do append(&lines, fmt.tprintf("%d", n))
	switch len(lines) {
	case 0: return ""
	case 1: return fmt.tprintf("line %s: ", lines[0])
	}
	return fmt.tprintf("lines %s and %s: ", strings.join(lines[:len(lines) - 1], ", ", context.temp_allocator), lines[len(lines) - 1])
}

// `a`, `b` or `c`.
@(private = "file")
names_list :: proc(names: []string, joined := "or") -> string {
	quoted := make([dynamic]string, context.temp_allocator)
	for n in names do append(&quoted, fmt.tprintf("`%s`", n))
	switch len(quoted) {
	case 0: return ""
	case 1: return quoted[0]
	}
	return fmt.tprintf("%s %s %s", strings.join(quoted[:len(quoted) - 1], ", ", context.temp_allocator), joined, quoted[len(quoted) - 1])
}

// The reasons that a panic leaves the loop for.
@(private = "file")
PANICS :: []string{"bounds-check", "bounds-check-known", "overflow-check", "divide-check", "shift-check", "convert-check", "can-panic"}

// What on a line of C stops clang from doing several items at once, in the program's terms. `where_` says where it is, if not in the loop itself.
@(private = "file")
call_reasons :: proc(out: ^[dynamic]Reason, l: ^Loop, line: int, calls: C_Calls, where_: string) -> bool {
	before := len(out)
	if calls.bounds {
		known := make([dynamic]string, context.temp_allocator)
		other := make([dynamic]string, context.temp_allocator)
		unknown := make([dynamic]string, context.temp_allocator)
		// Each by whether its own C has the check, as the line's can be another's.
		for x in l.indexed {
			if x.line != line || where_ != "" || !x.checked do continue
			list := x.in_range ? &known : x.other ? &other : &unknown
			if !slice.contains(list[:], x.text) do append(list, x.text)
		}
		if len(known) > 0 do add_reason(out, "bounds-check-known", .Generator, line, "<names> <check> in range, and a failed check panics, which is a way out of the loop. The loop only goes through positions of that list, so the check can't fail", known[:], "and")
		if len(other) > 0 do add_reason(out, "bounds-check", .Code, line, "<names> <check> in range, and a failed check panics, which is a way out of the loop. The loop goes by another list's length", other[:], "and")
		if len(unknown) > 0 do add_reason(out, "bounds-check", .Code, line, "<names> <check> in range, and a failed check panics, which is a way out of the loop. A `for x in xs`, or `for i, x in xs`, needs no check", unknown[:], "and")
		if len(known) == 0 && len(other) == 0 && len(unknown) == 0 do add_reason(out, "bounds-check", .Code, line, fmt.tprintf("an index into a list%s checks that its position is in range, and a failed check panics, which is a way out of the loop", where_))
	}
	if calls.overflow do add_reason(out, "overflow-check", .Code, line, fmt.tprintf("`+`, `-` or `*` on a whole number%s checks for overflow, which panics: a way out of the loop. `+%%`, `-%%` and `*%%` wrap instead, where that's what's meant", where_))
	if calls.divide do add_reason(out, "divide-check", .Code, line, fmt.tprintf("`/` or `%%`%s checks for dividing by zero, which panics: a way out of the loop", where_))
	if calls.shift do add_reason(out, "shift-check", .Code, line, fmt.tprintf("a shift%s checks its width, which panics if it's too wide", where_))
	if calls.convert do add_reason(out, "convert-check", .Code, line, fmt.tprintf("`int(x)` of a float%s checks that it fits, which panics if it doesn't", where_))
	if calls.panics do add_reason(out, "can-panic", .Code, line, fmt.tprintf("something%s can panic, as a `match` with no arm that fits or an `expect` does, which is a way out of the loop", where_))
	if calls.allocates do add_reason(out, "allocates", .Code, line, fmt.tprintf("it makes an object, a list or a string%s each time round, which is a call to the allocator", where_))
	if calls.adds do add_reason(out, "adds-to-list", .Code, line, fmt.tprintf("it adds to a list%s, which now and then has to grow it", where_))
	if calls.builds do add_reason(out, "builds-string", .Code, line, fmt.tprintf("it builds a string%s", where_))
	if calls.table do add_reason(out, "uses-map", .Code, line, fmt.tprintf("it looks up or changes a map or a set%s", where_))
	if calls.counts do add_reason(out, "counts", .Code, line, fmt.tprintf("it keeps or lets go of an object%s each time round, which counts references to it", where_))
	if calls.closure do add_reason(out, "calls-closure", .Code, line, fmt.tprintf("it calls a function it was given%s, which LLVM can't see into", where_))
	if calls.method do add_reason(out, "calls-method", .Code, line, fmt.tprintf("it calls a method through an interface%s, which LLVM can't see into", where_))
	if len(calls.fns) > 0 do add_reason(out, "calls", .Code, line, fmt.tprintf("<call> <names><call,>%s stays a call, which LLVM can't make for several items at once", where_), calls.fns[:])
	if len(out) == before && len(calls.runtime) > 0 do add_reason(out, "calls-runtime", .Code, line, fmt.tprintf("it calls the runtime's <names>%s", where_), calls.runtime[:], "and")
	return len(out) > before
}

// Why a loop wasn't vectorized, from what clang said of one copy of it.
@(private = "file")
copy_reasons :: proc(out: ^[dynamic]Reason, l: ^Loop, cp: ^Copy) {
	header := chunk_at(l, l.path, l.line)
	found_specific := false
	count_unknown, early, value_after, generic := false, false, false, false
	for a in cp.analyses {
		path := resolve(a.file)
		at := path == l.path && a.line != l.line ? a.line : 0
		switch {
		case a.name == "CantReorderFPOps":
			add_reason(out, "float-order", .Code, 0, "it adds or multiplies floats, and LLVM keeps them in the order written, as another order can round differently")
			found_specific = true
		case slice.contains(CALLS, a.name):
			generic = true
			if path == "" || !(path in st.paths) {
				if a.name == "CantVectorizeLibcall" {
					add_reason(out, "calls-elsewhere", .Code, 0, "a call stays in it from code the runtime or the standard library put there")
					found_specific = true
				}
				continue
			}
			if path == l.path && a.line >= l.line && a.line <= l.last {
				if call_reasons(out, l, a.line, calls_in(chunk_at(l, path, a.line)), "") do found_specific = true
				continue
			}
			// In a function clang copied into the loop.
			name := ""
			for f in st.fns do if f.path == path && a.line >= f.first && a.line <= f.last do name = f.name
			if call_reasons(out, l, 0, calls_in(chunk_at(l, path, a.line)), name != "" ? fmt.tprintf(" (in `%s`, which is copied into the loop)", name) : "") do found_specific = true
		case slice.contains(UNKNOWN_COUNTS, a.name):
			count_unknown = true
		case slice.contains(EARLY_EXITS, a.name):
			early = true
		case a.name == "NonReductionValueUsedOutsideLoop":
			value_after = true
		case a.name == "LoopContainsUnsupportedSwitch":
			add_reason(out, "switch", .Code, at, "it has a `match`, or `if`s on one value, that became a switch")
			found_specific = true
		case strings.contains(a.name, "MemDep") || strings.contains(a.name, "UnsafeDep") || strings.contains(a.name, "ArrayBounds") || strings.contains(a.name, "RuntimeCheck") || a.kind == "AnalysisAliasing":
			add_reason(out, "may-overlap", .Code, at, "it writes to memory it might also read, as far as LLVM can tell, such as two lists that could be the same list, so it can't do several at once")
			found_specific = true
		case a.name == "CFGNotUnderstood" || a.name == "UnsupportedLoopShape":
			add_reason(out, "shape", .Code, 0, "its branches are a shape LLVM can't vectorize: more than one way round, or a way out in the middle")
			found_specific = true
		case:
			add_reason(out, fmt.aprintf("llvm:%s", a.name), .Code, at, fmt.aprintf("LLVM says: %s", strings.trim_prefix(a.text, "loop not vectorized: ")))
			found_specific = true
		}
	}
	if count_unknown {
		switch {
		case l.is_while:
			add_reason(out, "unknown-count", .Code, 0, "it's a `while`, and LLVM can't tell from its condition how many times it goes round")
		case strings.contains(header, "->f_length; i"):
			add_reason(out, "length-read-each-time", .Code, 0, "it's over a `MutList`, which the loop could change, so its length is read again each time round, and LLVM can't tell that nothing in the body changes it. A `List` is read once")
		case:
			add_reason(out, "unknown-count", .Code, 0, "LLVM can't tell how many times it goes round")
		}
	}
	if early || cp.orphan && !found_specific {
		if l.leaves > 0 do add_reason(out, "leaves-early", .Code, l.leaves, "it can leave before the end, at the `return` or `break`")
		body := strings.builder_make(context.temp_allocator)
		for line in l.line ..= l.last do strings.write_string(&body, st.chunks[key_of(l.path, line)] or_else "")
		panics := false
		for r in out do panics = panics || slice.contains(PANICS, r.code)
		if strings.contains(strings.to_string(body), "sl_unwinding") do add_reason(out, "task-check", .Generator, 0, "in a program with tasks, the caller looks after each call that can fail to see whether its task is being stopped, and leaves the loop if so")
		else if l.leaves == 0 && !panics do add_reason(out, "leaves-early", .Code, 0, "it can leave before the end, as far as LLVM can tell: at a check that panics, or in something it calls")
	}
	if cp.headline.name == "VectorizationNotBeneficial" {
		found_specific = true
		layout_reason(out, l)
	}
	if !found_specific && len(out) == 0 {
		if value_after do add_reason(out, "value-after", .Code, 0, "something it works out is used after it, and isn't a running total LLVM knows how to split, such as the last item it saw")
		else if generic {
			// What's said is at the loop's own line when what it's about was copied in from a call.
			if names := loop_calls(l); len(names) > 0 do add_reason(out, "calls", .Code, 0, "LLVM said only that something in it can't be done for several items at once, most likely in its call of <names>", names)
			else do add_reason(out, "instruction", .Code, 0, "something in it can't be done for several items at once, and LLVM didn't say what")
		} else do add_reason(out, "no-reason", .Code, 0, "LLVM didn't say why")
	}
}

// Why vectorizing wasn't worth it, by what each item is in memory.
@(private = "file")
layout_reason :: proc(out: ^[dynamic]Reason, l: ^Loop) {
	if l.item == nil {
		add_reason(out, "not-worth-it", .Code, 0, "LLVM could have, and worked out it would be no faster")
		return
	}
	item := type_layout(l.item)
	switch {
	case item.object:
		add_reason(out, "pointer-per-item", .Code, 0, "LLVM could have, and worked out it would be no faster: each item of the list is a pointer to an object of its own, so reading several at once means fetching each from wherever it is")
	case len(l.reads) > 0 || item.padding > 0:
		add_reason(out, "spread-out", .Code, 0, fmt.tprintf("LLVM could have, and worked out it would be no faster: each `%s` takes %d bytes in the list, so what the loop reads of several isn't side by side", item.name, item.size))
	case:
		add_reason(out, "not-worth-it", .Code, 0, "LLVM could have, and worked out it would be no faster")
	}
}

// The functions called on a loop's lines, by name.
@(private = "file")
loop_calls :: proc(l: ^Loop) -> []string {
	calls := make([dynamic]string, context.temp_allocator)
	for line in l.line ..= l.last {
		for name in calls_in(chunk_at(l, l.path, line)).fns do if !slice.contains(calls[:], name) do append(&calls, name)
	}
	return calls[:]
}

// The reasons for all of a loop's copies, each once. A reason from how Sloppy writes C is only worth fixing for a loop that would then be left with nothing in
// its way, so beside a call that stays, it's secondary.
@(private = "file")
loop_reasons :: proc(l: ^Loop) -> []Reason {
	out := make([dynamic]Reason)
	if len(l.copies) == 0 {
		switch {
		case l.inner:
			add_reason(&out, "has-inner-loop", .Code, 0, "it has a loop inside it, and LLVM only vectorizes the innermost")
		case:
			calls := loop_calls(l)
			if len(calls) > 0 do add_reason(&out, "has-inner-loop", .Code, 0, "LLVM said nothing of it, most likely because a call in it, of <names>, has a loop that was copied in, and LLVM only vectorizes the innermost", calls)
			else do add_reason(&out, "no-remark", .Code, 0, "LLVM said nothing of it: it may have been unrolled or folded away")
		}
		return out[:]
	}
	for &cp in l.copies {
		if cp.outcome == .Vectorized do continue
		copy_reasons(&out, l, &cp)
	}
	stays := false
	for r in out do stays = stays || strings.has_prefix(r.code, "calls")
	for &r in out do r.secondary = stays && (r.code == "task-check" || r.code == "length-read-each-time")
	return out[:]
}

@(private = "file")
vectorized_copies :: proc(l: ^Loop) -> (vectorized, widest, interleave, interleaved: int) {
	for cp in l.copies {
		#partial switch cp.outcome {
		case .Vectorized:
			vectorized += 1
			if cp.width > widest do widest, interleave = cp.width, cp.interleave
		case .Interleaved:
			interleaved += 1
		}
	}
	return
}

@(private = "file")
outcome_code :: proc(l: ^Loop) -> string {
	if len(l.copies) == 0 do return "not-looked-at"
	vectorized, _, _, interleaved := vectorized_copies(l)
	switch {
	case vectorized == len(l.copies): return "vectorized"
	case vectorized > 0: return "vectorized-in-some"
	case interleaved > 0: return "interleaved"
	}
	return "not-vectorized"
}

@(private = "file")
outcome_text :: proc(l: ^Loop) -> string {
	vectorized, widest, interleave, interleaved := vectorized_copies(l)
	several := len(l.copies) > 1 ? fmt.tprintf(" (in %d of the %d places LLVM compiled it)", vectorized, len(l.copies)) : ""
	at_once := interleave > 1 ? fmt.tprintf(", and %d such steps each time round", interleave) : ""
	switch outcome_code(l) {
	case "not-looked-at": return "not looked at"
	case "vectorized": return fmt.tprintf("vectorized: %d items at a time%s%s", widest, at_once, len(l.copies) > 1 ? fmt.tprintf(", in each of the %d places LLVM compiled it", len(l.copies)) : "")
	case "vectorized-in-some": return fmt.tprintf("vectorized: %d items at a time%s%s", widest, at_once, several)
	case "interleaved": return fmt.tprintf("not vectorized, though LLVM goes round several times at once%s", interleaved < len(l.copies) ? fmt.tprintf(" in %d of the %d places it compiled it", interleaved, len(l.copies)) : "")
	}
	return len(l.copies) > 1 ? fmt.tprintf("not vectorized, in any of the %d places LLVM compiled it", len(l.copies)) : "not vectorized"
}

// What a loop reads of each item, in memory.
@(private = "file")
Reads :: struct {
	layout:  Type_Layout,
	read:    int, // bytes of each it reads, when it reads fields
	allocated: int, // what an object takes, as the allocator hands out 16 bytes at a time
	fields:  []string,
}

@(private = "file")
reads_of :: proc(l: ^Loop) -> (Reads, bool) {
	if l.item == nil do return {}, false
	out := Reads{layout = type_layout(l.item), fields = l.reads[:]}
	out.allocated = (out.layout.size + 15) / 16 * 16
	for name in l.reads {
		for f in out.layout.fields do if f.name == name && f.variant == "" do out.read += f.size
	}
	return out, true
}

@(private = "file")
reads_text :: proc(l: ^Loop) -> string {
	r, ok := reads_of(l)
	if !ok do return ""
	list := l.over != nil ? type_name(l.over) : fmt.tprintf("List<%s>", r.layout.name)
	if r.layout.object && r.layout.c_name == "" do return fmt.tprintf("each item of a `%s` is a pointer to a `%s`, 8 bytes apart", list, r.layout.name)
	if !r.layout.object do return fmt.tprintf("each `%s` of a `%s` is held in the list itself, %d bytes apart", r.layout.name, list, r.layout.size)
	fields := names_list(r.fields)
	fields, _ = strings.replace_all(fields, " or ", " and ")
	if len(r.fields) > 0 do return fmt.tprintf("it reads %s of each `%s` in a `%s`: a pointer to each, then %d of the %d bytes the object takes", fields, r.layout.name, list, r.read, r.allocated)
	return fmt.tprintf("each item of a `%s` is a pointer to a `%s`, an object of %d bytes", list, r.layout.name, r.allocated)
}

// What might help a loop that reads its memory in a way that defeats the caches, in Sloppy's terms, with nothing measured.
@(private = "file")
loop_patterns :: proc(l: ^Loop) -> [][2]string {
	out := make([dynamic][2]string)
	r, ok := reads_of(l)
	if ok && l.item != nil {
		t := prune(l.item)
		named := t.kind == .Named ? t.info : nil
		switch {
		case named != nil && named == option_info:
			append(&out, [2]string{"optional-items", fmt.tprintf("each `%s` is %d bytes with a tag beside its value, so the values are %d bytes apart. A list of the values alone, with what stands for none kept apart, would put them side by side", r.layout.name, r.layout.size, r.layout.size)})
		case named != nil && named.is_prelude && (named.name == "List" || named.name == "MutList"):
			append(&out, [2]string{"nested-lists", fmt.tprintf("each item is a list of its own: a pointer to its header, then a pointer to its items. One `%s` of everything, with each row found by where it starts, keeps it all in one block", type_name(l.item))})
		case named != nil && named.kind == .Union && r.layout.object:
			append(&out, [2]string{"union-items", fmt.tprintf("each item is a pointer to a `%s`, whose tag is read before anything else. A list for each variant the loop cares about would let it go straight through", r.layout.name)})
		case r.layout.object && r.layout.c_name != "" && len(r.fields) > 0 && r.read * 2 <= r.allocated:
			fields := names_list(r.fields)
			fields, _ = strings.replace_all(fields, " or ", " and ")
			append(&out, [2]string{"pointer-chasing", fmt.tprintf("it follows a pointer to each `%s` and uses %d of its %d bytes, so most of each cache line it loads goes unused. If this loop matters, a list of just %s, kept beside the records, or a record of lists in place of a list of records, would be read straight through. Records made one after another often sit next to each other, which makes this cheaper than it looks", r.layout.name, r.read, r.allocated, fields)})
		}
	}
	if l.deep != "" do append(&out, [2]string{"two-pointers", fmt.tprintf("`%s` goes through two objects for each item", l.deep)})
	if l.walks_map != "" do append(&out, [2]string{"walks-map", fmt.tprintf("`.%s()` makes a new list each time this loop starts, and walking a map visits its entries, each with a hash beside it. If the same map is walked often, a list kept beside it would be read straight through", l.walks_map)})
	if l.lookups > 0 do append(&out, [2]string{"map-lookups", "it looks up a map each time round: a hash, then a load from wherever the entry is. Keys that are small whole numbers could be positions in a list instead"})
	return out[:]
}

@(private = "file")
reported :: proc(l: ^Loop) -> bool {
	return l.in_program && (l.user || lines_in_libraries)
}

@(private = "file")
print_report :: proc() {
	shown := 0
	vectorized := 0
	types := make([dynamic]^Type)
	type_keys := make(map[string]bool)
	generator := make(map[string][dynamic]string) // a reason that's the generator's, and the loops it's in
	often := make(map[string]int) // how many loops have each reason
	order := make([dynamic]^Loop)
	for &l in st.loops do if reported(&l) do append(&order, &l)
	slice.sort_by(order[:], proc(a, b: ^Loop) -> bool {
		if a.user != b.user do return a.user
		if a.shown != b.shown do return a.shown < b.shown
		return a.line < b.line
	})
	for l in order {
		shown += 1
		code := outcome_code(l)
		if code == "vectorized" || code == "vectorized-in-some" do vectorized += 1
		fmt.printfln("%s:%d  %s", l.shown, l.line, l.text)
		fmt.printfln("  %s", outcome_text(l))
		for r in loop_reasons(l) {
			if r.secondary do continue
			often[r.code] += 1
			fmt.printfln("  - %s%s%s", lines_text(r, l), reason_text(r), r.whose == .Generator ? " (from how Sloppy builds a program)" : "")
			if r.whose == .Generator {
				list := generator[r.code] or_else make([dynamic]string)
				place := fmt.aprintf("%s:%d", l.shown, l.line)
				if !slice.contains(list[:], place) do append(&list, place)
				generator[r.code] = list
			}
		}
		if text := reads_text(l); text != "" do fmt.printfln("  %s", text)
		for p in loop_patterns(l) do fmt.printfln("  might help: %s", p[1])
		if l.item != nil {
			key := type_name(l.item)
			if !(key in type_keys) {
				type_keys[key] = true
				append(&types, l.item)
			}
		}
		fmt.println()
	}
	if shown == 0 {
		fmt.println("no loops in this program's own code that LLVM compiled")
		return
	}
	if len(types) > 0 {
		fmt.println("What each loop's items are, in memory")
		for t in types do print_layout(t)
		fmt.println()
	}
	if len(often) > 1 {
		codes := make([dynamic]string, context.temp_allocator)
		for code in often do append(&codes, code)
		slice.sort_by(codes[:], proc(a, b: string) -> bool {return a < b})
		ranked := make([dynamic][2]string, context.temp_allocator)
		for code in codes do append(&ranked, [2]string{code, fmt.tprintf("%d", often[code])})
		slice.stable_sort_by(ranked[:], proc(a, b: [2]string) -> bool {
			x, _ := strconv.parse_int(a[1])
			y, _ := strconv.parse_int(b[1])
			return x > y
		})
		fmt.println("What stops them most often, by how many loops")
		for r in ranked[:min(len(ranked), 8)] do fmt.printfln("  %s  %s", pad_left(r[1], 5), r[0])
		fmt.println()
	}
	if len(generator) > 0 {
		fmt.println("From how Sloppy builds a program, not from this one")
		codes := make([dynamic]string, context.temp_allocator)
		for code in generator do append(&codes, code)
		slice.sort(codes[:])
		for code in codes {
			places := generator[code]
			more := len(places) > 6 ? fmt.tprintf(" and %d more", len(places) - 6) : ""
			fmt.printfln("  %s, in %s: %s%s", code, counted(len(places), "loop"), strings.join(places[:min(len(places), 6)], ", "), more)
		}
		fmt.println()
	}
	fmt.printfln("%d loop%s, %d vectorized. What might help is a guess from how memory is laid out: nothing here was measured.", shown, shown == 1 ? "" : "s", vectorized)
}

@(private = "file")
print_layout :: proc(t: ^Type) {
	layout := type_layout(t)
	switch {
	case layout.object && layout.c_name == "":
		fmt.printfln("  %s: an object of its own, reached through a pointer", layout.name)
		return
	case layout.object:
		allocated := (layout.size + 15) / 16 * 16
		taken := allocated != layout.size ? fmt.tprintf(", which takes %d as memory is handed out 16 bytes at a time", allocated) : ""
		fmt.printfln("  %s: an object of %d bytes%s, aligned to %d, with %s and %s", layout.name, layout.size, taken, layout.align, counted(layout.pointers, "pointer"), padding_text(layout.padding))
	case len(layout.fields) == 0:
		fmt.printfln("  %s: %d bytes, held in place", layout.name, layout.size)
		return
	case:
		fmt.printfln("  %s: %d bytes held in place, aligned to %d, with %s and %s", layout.name, layout.size, layout.align, counted(layout.pointers, "pointer"), padding_text(layout.padding))
	}
	width := 0
	for f in layout.fields do width = max(width, len(f.name))
	for f in layout.fields {
		variant := f.variant != "" ? fmt.tprintf(", when it's %s", f.variant) : ""
		fmt.printfln("    %s  %s  %s  %s%s%s", pad_left(fmt.tprintf("%d", f.offset), 4), pad_right(f.name, width), pad_left(fmt.tprintf("%d", f.size), 3), f.type, f.pointer && !strings.has_prefix(f.type, "where") ? ", a pointer" : f.holds ? ", which can hold a pointer" : "", variant)
	}
}

@(private = "file")
print_machine :: proc() {
	seen := make(map[string]bool)
	for &l in st.loops {
		if !reported(&l) do continue
		_, widest, interleave, _ := vectorized_copies(&l)
		fmt.printfln("loop\t%s\t%d\t%s\t%d\t%d\t%d\t%s\t%s", machine_text(l.shown), l.line, outcome_code(&l), widest, interleave, len(l.copies), l.user ? "user" : "std", machine_text(l.text))
		for r in loop_reasons(&l) {
			lines := make([dynamic]string, context.temp_allocator)
			for n in r.lines do append(&lines, fmt.tprintf("%d", n))
			fmt.printfln("reason\t%s\t%d\t%s\t%s\t%s\t%s\t%s", machine_text(l.shown), l.line, r.code, r.whose == .Generator ? "generator" : "code", r.secondary ? "secondary" : "main", strings.join(lines[:], ","), machine_text(reason_text(r)))
		}
		if r, ok := reads_of(&l); ok {
			fmt.printfln("reads\t%s\t%d\t%s\t%s\t%s\t%d\t%d", machine_text(l.shown), l.line, machine_text(r.layout.name), r.layout.object ? "pointer" : "in-place", strings.join(r.fields, ","), r.read, r.layout.object ? r.allocated : r.layout.size)
			key := type_name(l.item)
			if !(key in seen) {
				seen[key] = true
				layout := r.layout
				fmt.printfln("layout\t%s\t%s\t%s\t%d\t%d\t%d\t%d", machine_text(layout.name), layout.c_name, layout.object ? "object" : "value", layout.size, layout.align, layout.pointers, layout.padding)
				for f in layout.fields do fmt.printfln("field\t%s\t%s\t%s\t%s\t%d\t%d\t%s\t%s", machine_text(layout.name), layout.c_name, machine_text(f.name), f.c_name, f.offset, f.size, f.pointer ? "pointer" : f.holds ? "holds" : "-", f.variant)
			}
		}
		for p in loop_patterns(&l) do fmt.printfln("pattern\t%s\t%d\t%s\t%s", machine_text(l.shown), l.line, p[0], machine_text(p[1]))
	}
}

@(private = "file")
counted :: proc(n: int, what: string) -> string {
	if n == 0 do return fmt.tprintf("no %ss", what)
	return fmt.tprintf("%d %s%s", n, what, n == 1 ? "" : "s")
}

@(private = "file")
padding_text :: proc(n: int) -> string {
	if n == 0 do return "no padding"
	return fmt.tprintf("%d byte%s of padding", n, n == 1 ? "" : "s")
}

@(private = "file")
pad_left :: proc(text: string, width: int) -> string {
	return strings.concatenate({strings.repeat(" ", max(width - len(text), 0), context.temp_allocator), text}, context.temp_allocator)
}

@(private = "file")
pad_right :: proc(text: string, width: int) -> string {
	return strings.concatenate({text, strings.repeat(" ", max(width - len(text), 0), context.temp_allocator)}, context.temp_allocator)
}

// A strict build's program, as the C of each line that `read_chunks` reads: a `#line` before each line of the program's own functions, and
// for each what the IR the writer was given does there, written as the C that `calls_in` and the reasons above look for: a checked `+` is
// `SL_ADD(`, a call of the program's `total` is `fn_0_f_total(`, a checked index is `sl_index_unfit(`. Set by `lab_ir_build` for `loops`, from
// the program's functions and the helpers they call, which say what a call does.
loops_ir_text: string

loops_text_of_ir :: proc(program: []Lab_Function, helpers: []Lab_Function) -> string {
	b := strings.builder_make()
	cwd, _ := os.get_working_directory(context.temp_allocator)
	by_name := make(map[string]^Lab_Function, context.temp_allocator)
	for &f in program do by_name[f.name] = &f
	for &f in helpers do by_name[f.name] = &f
	for &f in program {
		if f.file == "" || f.display == "" do continue
		path := f.file
		if !filepath.is_abs(path) do path, _ = filepath.clean(fmt.tprintf("%s/%s", cwd, path), context.temp_allocator)
		line := f.line
		at, loop_line := -1, -1
		for op, pc in f.code {
			if op.at_line > 0 do line = int(op.at_line)
			if line != at {
				fmt.sbprintf(&b, "\n#line %d \"%s\"\n", line, path)
				at = line
			}
			if op.op == .Loop do loop_line = line
			step := line == loop_line && op.op == .Add && op.b >= 0 && op.b < len(f.code) && f.code[op.b].op == .Const && f.code[op.b].value == 1
			loops_op_text(&b, &f, pc, by_name, step)
		}
	}
	strings.write_byte(&b, '\n')
	return strings.to_string(b)
}

@(private = "file")
loops_op_text :: proc(b: ^strings.Builder, f: ^Lab_Function, pc: int, by_name: map[string]^Lab_Function, step: bool) {
	op := f.code[pc]
	// What's written of a checked operation, with its second number when that's one written out, as `by_constant` reads it.
	checked :: proc(b: ^strings.Builder, f: ^Lab_Function, op: Lab_Opcode, second: int) {
		name: string
		#partial switch op {
		case .Add: name = "ADD"
		case .Sub: name = "SUB"
		case .Mul: name = "MUL"
		case .Div: name = "DIV"
		case .Rem: name = "REM"
		case .Shl: name = "SHL"
		case .Shr, .Sar: name = "SHR"
		case: return
		}
		by := second >= 0 && second < len(f.code) && f.code[second].op == .Const ? fmt.tprintf("%d", f.code[second].value) : "b"
		fmt.sbprintf(b, "SL_%s(int64_t, a, %s, w); ", name, by)
	}
	call := -1
	#partial switch op.op {
	case .Loop: strings.write_string(b, "for (; ; ) ")
	case .Call, .Defer_Call: call = op.a
	case .Call_Ptr: call = op.b
	case .Retain: strings.write_string(b, "sl_retain(x); ")
	case .Release: strings.write_string(b, "sl_release(x); ")
	case .Guard:
		// After a check that says whether it failed, it's that it goes by, and only where the check failed is the task stopping.
		if pc > 0 && f.code[pc-1].op == .Call && lab_check_call(f.calls[f.code[pc-1].a].instance) do break
		strings.write_string(b, "sl_unwinding; ")
	case .Add, .Sub, .Mul:
		// The step of a loop's counter, on its first line, which C's `i++` doesn't check.
		if op.target == 0 || step do break
		checked(b, f, op.op, op.b)
	case .Div, .Rem: checked(b, f, op.op, op.b)
	}
	if call < 0 || call >= len(f.calls) do return
	c := &f.calls[call]
	name := c.instance != "" ? c.instance : c.symbol
	callee := by_name[fmt.tprintf("lab_%s", name)] or_else by_name[fmt.tprintf("lab_call_%s", name)]
	switch {
	case callee != nil && (callee.display != "" || callee.frame != "") && !strings.has_prefix(callee.display, "closure in"):
		// As C names a function of the program's or the prelude's: `fn_N_f_` and its name, which `c_field_name` reads back.
		shown := callee.display != "" ? callee.display : callee.frame
		shown = shown[strings.last_index_byte(shown, '.') + 1:]
		strings.write_string(b, "fn_0_f_")
		for ch in transmute([]u8)shown {
			switch {
			case ch == '$': strings.write_string(b, "__")
			case ch == '_': strings.write_string(b, "_u")
			case ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9': strings.write_byte(b, ch)
			case: fmt.sbprintf(b, "_%02x", ch)
			}
		}
		strings.write_string(b, "(x); ")
	case strings.has_prefix(name, "fn_math_"):
		// The checks of one done in a helper of its own, as for a field: what the helper does, by what the call gives it.
		if callee == nil do return
		for inner in callee.code do if inner.op == .Div || inner.op == .Rem || inner.op == .Shl || inner.op == .Shr || inner.op == .Sar || inner.target != 0 && (inner.op == .Add || inner.op == .Sub || inner.op == .Mul) {
			checked(b, f, inner.op, len(c.args) > 1 ? c.args[1] : -1)
			return
		}
	case strings.has_prefix(name, "fn_convert_"):
		if callee == nil do return
		for inner in callee.code do if inner.op == .Convert && inner.value == 1 {
			strings.write_string(b, "SL_FLOAT_TO_INT(x); ")
			return
		}
	case lab_check_call(name), strings.has_prefix(name, "fn_list_index_"), strings.has_prefix(name, "fn_list_lend_index_"), strings.has_prefix(name, "fn_list_exchange_"),
	     strings.has_prefix(name, "fn_list_at_") && !strings.has_prefix(name, "fn_list_at_known_"),
	     strings.has_prefix(name, "fn_list_put_") && !strings.has_prefix(name, "fn_list_put_known_"):
		strings.write_string(b, "sl_index_unfit(x); ")
	case strings.has_prefix(name, "fn_list_make_"), strings.has_prefix(name, "fn_make"), strings.has_prefix(name, "fn_variant_"):
		strings.write_string(b, "sl_alloc(x); ")
	case strings.has_prefix(name, "fn_list_append_"): strings.write_string(b, "list_push_(x); ")
	case strings.has_prefix(name, "fn_text_format"), strings.has_prefix(name, "fn_format_"), strings.has_prefix(name, "fn_text_float"):
		strings.write_string(b, "sl_b_(x); ")
	case strings.has_prefix(name, "table_"): strings.write_string(b, "table_(x); ")
	case strings.has_prefix(name, "fn_indirect_"): strings.write_string(b, "((x)->fn))(x); ")
	case strings.has_prefix(name, "fn_vtable_"): strings.write_string(b, "x->vt[0](x); ")
	case strings.has_prefix(name, "fn_panic_"), strings.has_prefix(name, "sl_panic"): strings.write_string(b, "sl_panic(x); ")
	case strings.has_prefix(name, "fn_ir_lab_"): fmt.sbprintf(b, "sl_%s(x); ", name[len("fn_ir_lab_"):])
	case strings.has_prefix(name, "sl_"): fmt.sbprintf(b, "%s(x); ", name)
	}
}
