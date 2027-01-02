#+build !wasi
package sloppy

// Holds `C_THAT_WAITS` in waits.odin to the packages' C and the runtime, by which functions there can come to the runtime's `cancel_due`, and `LAB_C_NO_UNWIND` in
// backend_lab_unwind.odin, by which can come to `sl_unwinding`. And what the optimizer takes the runtime to do, in opt/effects.odin.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../opt"

// What C mentions, by function and macro, and the runtime's Odin, which waits_runtime_test.odin reads. A mention is taken for a call, so what's found may be more
// than what waits, and isn't less.
@(private)
C_Mentions :: struct {
	of:      map[string]map[string]bool, // `file:name` for what's `static` or a macro, and `rt/core:name` for what only the runtime can call
	text:    map[string]string, // of the same, without what's between words
	own:     map[string]bool,
	home:    map[string]string,
	headers: map[string]string, // the header that has a `static` of this name
	said:    map[string]string, // the header that declares this name and leaves it to others
	kept:    map[string]bool, // the functions it keeps, as `void (*name)(void);`, so a call by that name can be of anything
}

// What stands for a call that can be of anything, for one of an object's `drop`, and for putting something else in a variable.
@(private)
CALLS_A_FIELD :: "a call through a field"
@(private)
CALLS_A_DROP :: "a call of a drop"
@(private)
changes :: proc(name: string) -> string {
	return fmt.tprintf("a change of %s", name)
}

// The text without comments, strings and characters, and each line that goes on after a `\` joined with the next.
@(private = "file")
c_words_only :: proc(s: string) -> string {
	b := strings.builder_make()
	for i := 0; i < len(s); {
		rest := s[i:]
		switch {
		case strings.has_prefix(rest, "\\\n"):
			i += 2
		case strings.has_prefix(rest, "/*"):
			end := strings.index(rest[2:], "*/")
			strings.write_byte(&b, ' ')
			i = end < 0 ? len(s) : i + end + 4
		case strings.has_prefix(rest, "//"):
			end := strings.index_byte(rest, '\n')
			i = end < 0 ? len(s) : i + end
		case s[i] == '"' || s[i] == '\'':
			quote := s[i]
			i += 1
			for i < len(s) && s[i] != quote && s[i] != '\n' do i += s[i] == '\\' ? 2 : 1
			i += 1
			strings.write_byte(&b, ' ')
		case:
			strings.write_byte(&b, s[i])
			i += 1
		}
	}
	return strings.to_string(b)
}

@(private = "file")
c_words :: proc(s: string) -> []string {
	return strings.fields_proc(s, proc(r: rune) -> bool {
		return !(r == '_' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9')
	})
}

@(private = "file")
note_mentions :: proc(m: ^C_Mentions, file, name, text: string, static: bool) {
	key := name
	if static {
		key = fmt.aprintf("%s:%s", file, name)
		m.own[key] = true
		if strings.has_suffix(file, ".h") && name not_in m.headers do m.headers[name] = file
	} else do m.home[name] = file
	if key not_in m.of do m.of[key] = make(map[string]bool)
	into := &m.of[key]
	words := c_words(text)
	for word, i in words {
		// What's handed to these is called when the program ends, and not by whoever hands it over.
		if i > 0 && (words[i - 1] == "atexit" || words[i - 1] == "sl_before_quick_exit" || words[i - 1] == "sl_at_end") do continue
		into[word] = true
	}
	close, _ := strings.remove_all(text, " ")
	close, _ = strings.remove_all(close, "\t")
	close, _ = strings.remove_all(close, "\n")
	m.text[key] = strings.concatenate({m.text[key], close})
	// A call through a field, as `io->read(...)`, can be of anything. A `drop` and a `trace` are the runtime's own, for when a value goes, and those of
	// what a hash is made with are OpenSSL's.
	if strings.contains(file, "/sl_crypto") do return
	for i in 1 ..< len(text) {
		if text[i] != '(' do continue
		end := i
		if text[end - 1] == ')' do end -= 1
		start := end
		for start > 0 && (text[start - 1] == '_' || text[start - 1] >= 'a' && text[start - 1] <= 'z' || text[start - 1] >= '0' && text[start - 1] <= '9') do start -= 1
		if start == end || start == 0 do continue
		if text[start - 1] != '.' && !(start > 1 && text[start - 2:start] == "->") do continue
		field := text[start:end]
		if field == "drop" do into[CALLS_A_DROP] = true
		else if field != "trace" do into[CALLS_A_FIELD] = true
	}
}

// The function that a declaration is of, which is the word before the first `(` that isn't an attribute's, or nothing.
@(private = "file")
c_function_named :: proc(head: string) -> string {
	for from := 0; from < len(head); {
		open := strings.index_byte(head[from:], '(')
		if open < 0 do break
		before := c_words(head[from:from + open])
		if len(before) == 0 do break
		if before[len(before) - 1] != "__attribute__" do return before[len(before) - 1]
		end := strings.index(head[from:], "))")
		if end < 0 do break
		from += end + 2
	}
	return ""
}

@(private = "file")
read_mentions :: proc(m: ^C_Mentions, file, text: string) {
	code := strings.builder_make()
	for line in strings.split_lines(c_words_only(text)) {
		trimmed := strings.trim_space(line)
		if !strings.has_prefix(trimmed, "#") {
			strings.write_string(&code, line)
			strings.write_byte(&code, '\n')
			continue
		}
		directive := strings.trim_space(trimmed[1:])
		if !strings.has_prefix(directive, "define") do continue
		words := c_words(directive)
		if len(words) < 2 do continue
		at := strings.index(directive, words[1])
		note_mentions(m, file, words[1], directive[at + len(words[1]):], true)
	}
	s := strings.to_string(code)
	depth, last, begin := 0, 0, 0
	for i in 0 ..< len(s) {
		switch s[i] {
		case '{':
			if depth == 0 do begin = i
			depth += 1
		case '}':
			depth = max(0, depth - 1)
			if depth > 0 do continue
			head := s[last:begin]
			last = i + 1
			if strings.contains(head, "=") do continue
			if name := c_function_named(head); name != "" do note_mentions(m, file, name, s[begin:i + 1], slice.contains(c_words(head), "static"))
		case ';':
			if depth > 0 do continue
			head := strings.trim_space(s[last:i])
			last = i + 1
			words := c_words(head)
			if len(words) < 2 || words[0] == "typedef" do continue
			name := c_function_named(head)
			if open := strings.index_byte(head, '('); open >= 0 && strings.has_prefix(head[open:], "(*") {
				name = c_words(head[open:])[0]
				m.kept[name] = true
			} else if name == "" && words[0] == "extern" {
				// A variable, which can be an array.
				name = strings.trim_right_space(head[:strings.index_byte(head, '[')] if strings.contains(head, "[") else head)
				name = name[strings.last_index_any(name, " *") + 1:]
			}
			if strings.has_suffix(file, ".h") && name != "" && words[0] != "static" do m.said[name] = file
		}
	}
}

@(private = "file")
c_node :: proc(m: ^C_Mentions, file, word: string) -> string {
	if strings.has_prefix(file, "rt/") do return word // which says already whose it is
	if own := fmt.tprintf("%s:%s", file, word); own in m.own do return strings.clone(own)
	if header, ok := m.headers[word]; ok do return fmt.aprintf("%s:%s", header, word)
	return word
}

// What the C of the packages and the runtime's Odin mention.
@(private = "file")
read_the_c :: proc(t: ^testing.T) -> (m: C_Mentions) {
	for dir in ([]string{"lib", "runtime"}) {
		for ext in ([]string{"c", "h"}) {
			files, _ := filepath.glob(fmt.tprintf("%s/*.%s", dir, ext))
			slice.sort(files)
			for file in files {
				// Whole libraries of others', which know nothing of the runtime.
				if strings.contains(file, "clay") || strings.contains(file, "nanosvg") do continue
				text, err := os.read_entire_file(file, context.allocator)
				testing.expect(t, err == nil, file)
				read_mentions(&m, file, string(text))
			}
		}
	}
	read_the_runtime(t, &m)
	// In a program with tasks, C's calls of these are of the scheduler's.
	for name in C_WAITS_BY do (&m.of[name])[fmt.aprintf("%s%s", LINKED_IN_PLACE, name)] = true
	return
}

// What the linker puts before the name that `--wrap` gives it, for the one that's called in its place.
@(private = "file")
LINKED_IN_PLACE :: "__wrap_"

// Everything that can come to one of `queue`, by any way at all but through `past`, and what each comes to it by.
@(private = "file")
what_comes_to :: proc(m: ^C_Mentions, queue: ^[dynamic]string, past: []string) -> map[string]string {
	by := make(map[string][dynamic]string)
	for key, words in m.of {
		file := key in m.own ? key[:strings.index_byte(key, ':')] : m.home[key]
		for word in words {
			node := c_node(m, file, word)
			if node not_in by do by[node] = make([dynamic]string)
			append(&by[node], key)
		}
	}
	come := make(map[string]string)
	for node in queue do come[node] = ""
	for i := 0; i < len(queue); i += 1 {
		from := queue[i]
		callers := by[from]
		for key in callers {
			if key in come || slice.contains(past, key) do continue
			come[key] = from
			append(queue, key)
		}
	}
	return come
}

@(private = "file")
what_waits :: proc(t: ^testing.T, m: ^C_Mentions) -> map[string]string {
	// The runtime's hooks that a program with tasks gives something that waits, and a closure run from C.
	queue := make([dynamic]string)
	append(&queue, "rt/tasks:cancel_due", CALLS_A_FIELD, "sl_fd_io_hook", "sl_stdin_wait_hook", "sl_stdin_read_hook", "sl_frame_tasks_hook", c_node(m, "", "SL_CLOSURE_RUN"))
	testing.expect(t, queue[0] in m.own, "rt/tasks has no `cancel_due`")
	// The first asks whether it's held, and then doesn't wait. The second keeps a function, which is called as the program ends.
	return what_comes_to(m, &queue, {"sl_chan_try_send", "sl_at_end"})
}

// The C that can come to `sl_unwinding`, to a function the C keeps, or to a `drop` that isn't run by `sl_free`, and what each comes to it by. And the C that
// ends the process.
@(private = "file")
what_unwinds :: proc(t: ^testing.T, m: ^C_Mentions) -> (come: map[string]string, ends: []string) {
	// What it runs can be a package's own, and can't start unwinding all the same, as `what_keeps_a_drop_quiet` sees to that.
	testing.expect(t, CALLS_A_DROP in m.of["sl_free"], "`sl_free` wasn't found to run a `drop`")
	delete_key(&m.of["sl_free"], CALLS_A_DROP)
	testing.expect(t, "sl_panic_soft_hook" in m.kept && "sl_weak_freed" in m.kept, "the functions the runtime keeps weren't found")
	// The first `Weak` puts one function there, and nothing else puts another. So a call of it is one of that, which is what's noted of it.
	for node, words in m.of do testing.expectf(t, changes("sl_weak_freed") not_in words || node == "sl_weak_new", "`%s` puts something in `sl_weak_freed`", node)
	testing.expect(t, "rt/core/weak:forget" in m.of["sl_weak_freed"], "what goes in `sl_weak_freed` wasn't found")
	delete_key(&m.kept, "sl_weak_freed")
	delete_key(&m.of["sl_weak_new"], "sl_weak_freed")
	queue := make([dynamic]string)
	append(&queue, "sl_unwinding", CALLS_A_DROP, CALLS_A_FIELD, "sl_stdin_read_hook", c_node(m, "", "SL_CLOSURE_RUN"))
	for name in m.kept do append(&queue, name)
	past := make([dynamic]string)
	header, err := os.read_entire_file("runtime/sloppy.h", context.allocator)
	testing.expect(t, err == nil)
	for line in strings.split_lines(string(header)) {
		if strings.has_prefix(line, "_Noreturn ") do append(&past, strings.clone(c_words(line)[2]))
	}
	testing.expect(t, slice.contains(past[:], "sl_panic"), "sloppy.h has no `sl_panic`")
	come = what_comes_to(m, &queue, past[:])
	testing.expect(t, "sl_panic_soft" in come && "sl_yield" in come && "sl_json_key" in come, "the C that can set `sl_unwinding` wasn't found")
	return come, past[:]
}

// The C that sees to it that a `drop` which `sl_free` runs leaves `sl_unwinding` as it was: all that changes that, and all that says or asks whether one is
// running. A `drop` that changed it by itself would be among them.
@(private = "file")
what_keeps_a_drop_quiet :: proc(m: ^C_Mentions) -> []string {
	found := make([dynamic]string)
	for node, words in m.of {
		quiet := "sl_draining" not_in words && changes("sl_unwinding") not_in words
		parts := strings.split(m.text[node], "sl_unwinding")
		for i in 1 ..< len(parts) {
			set := strings.has_prefix(parts[i], "=") && !strings.has_prefix(parts[i], "==")
			lent := strings.has_suffix(parts[i - 1], "&") && !strings.has_suffix(parts[i - 1], "&&")
			if set || lent do quiet = false
		}
		if !quiet do append(&found, node)
	}
	slice.sort(found[:])
	return found[:]
}

// That a function which `list` says can't start a panic is in the C and can't.
@(private = "file")
expect_quiet :: proc(t: ^testing.T, m: ^C_Mentions, come: map[string]string, name, list: string) {
	node := c_node(m, "", name)
	if node not_in m.of do testing.expectf(t, !strings.has_prefix(name, "sl_"), "`%s`, in %s, wasn't found in the C", name, list)
	if node not_in come do return
	way := strings.builder_make()
	for at := node; at != ""; at = come[at] do fmt.sbprintf(&way, " > %s", at)
	testing.expectf(t, false, "%s says that `%s` can't start a panic, and it can:%s", list, name, strings.to_string(way))
}

// What a package's C is told it can call and read is in the runtime.
@(test)
the_runtime_has_what_its_headers_declare :: proc(t: ^testing.T) {
	m := read_the_c(t)
	for name, file in m.said {
		if file != "runtime/sloppy.h" && file != "runtime/tasks.h" do continue
		testing.expectf(t, strings.has_prefix(m.home[name], "rt/"), "%s declares `%s`, and the runtime has none that C can name", file, name)
	}
	testing.expect(t, "sl_panic" in m.said && "sl_share_work" in m.said && "sl_io_socket" in m.said, "what the headers declare wasn't found")
}

@(test)
the_scheduler_waits_for_c :: proc(t: ^testing.T) {
	m := read_the_c(t)
	listed := C_WAITS_BY
	for name in listed do testing.expectf(t, strings.has_prefix(m.home[fmt.tprintf("%s%s", LINKED_IN_PLACE, name)], "rt/tasks"), "rt/tasks has no `%s` for C", name)
	for name in m.home do if strings.has_prefix(name, LINKED_IN_PLACE) {
		testing.expectf(t, slice.contains(listed[:], name[len(LINKED_IN_PLACE):]), "`%s` is in the runtime, and C_WAITS_BY doesn't have it", name)
	}
	waits := what_waits(t, &m)
	for name in listed do testing.expectf(t, name in waits, "`%s` wasn't found to wait", name)
}

@(test)
c_with_no_guard_cannot_unwind :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := read_the_c(t)
	come, _ := what_unwinds(t, &m)
	for name in LAB_C_NO_UNWIND do expect_quiet(t, &m, come, name, "LAB_C_NO_UNWIND")
}

// What opt/effects.odin says the C does. That a function can't unwind is seen here. The rest somebody has read, and beside it is a number made of what
// they read: the function, and all it comes to. When that has changed, somebody has to read it again and see that what's said of it there still holds.
// `lab_release` can come to any package's `drop`, so its number is made of what keeps one from unwinding.
@(test)
the_optimizer_knows_the_c :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := read_the_c(t)
	come, ends := what_unwinds(t, &m)
	// The hook is there in a program that has tasks.
	delete_key(&m.kept, "sl_panic_soft_hook")
	m.of["sl_panic_soft_hook"] = make(map[string]bool)
	(&m.of["sl_panic_soft_hook"])["sl_panic_soft"] = true
	// The compiler makes these two, for an object with no flags. The C that they call is there by name, in quotes.
	made, made_err := os.read_entire_file("src/backend_lab_ir_resolve.odin", context.allocator)
	testing.expect(t, made_err == nil)
	from := strings.index(string(made), "\n\tfor name in ([]string{\"retain\", \"release\"}) {")
	last := strings.index(string(made), "\nlab_ir_count_inline ::")
	testing.expect(t, from >= 0 && last > from, "what makes `lab_retain` and `lab_release` wasn't found in the compiler")
	both, _ := strings.replace_all(string(made)[from:][:last - from + strings.index(string(made)[last:], "\n}\n")], "\"", " ")
	for name in ([]string{"lab_retain", "lab_release"}) do note_mentions(&m, "", name, c_words_only(both), false)
	testing.expect(t, "sl_free" in m.of["lab_release"], "`lab_release` wasn't found to call `sl_free`")
	delete_key(&m.of["lab_retain"], "sl_free")
	(&m.of["lab_retain"])["sl_retain_slow"] = true
	(&m.of["lab_release"])["sl_release_slow"] = true

	list :: "opt/effects.odin"
	quiet := make([dynamic]string) // what it says can't unwind
	append(&quiet, ..opt.QUIET_FUNCTIONS)
	for known in opt.KNOWN_FUNCTIONS {
		if .Unwinds not_in known.effects do append(&quiet, known.name)
		node := c_node(&m, "", known.name)
		if node not_in m.of do continue
		// What else `lab_release` comes to can be anything.
		reaches := known.name == "lab_release" ? slice.concatenate([][]string{{node}, what_keeps_a_drop_quiet(&m)}) : what_it_comes_to(&m, node, ends)
		number := text_number(&m, reaches)
		testing.expectf(t, known.read == number, "what `%s` comes to isn't what it was when somebody read it for %s. See that what's said of it there " +
			"still holds, in these: %v. Then put 0x%08x there", known.name, list, reaches, number)
	}
	for name in quiet do expect_quiet(t, &m, come, name, list)
	for name in LAB_C_NO_UNWIND do testing.expectf(t, slice.contains(quiet[:], name) || name == "fmod", "%s doesn't say that `%s` can't unwind", list, name)
	// The optimizer leaves out what comes after a call of one of these.
	never := slice.concatenate([][]string{ends, {"abort", "exit"}})
	for name in never do testing.expectf(t, slice.contains(opt.NEVER_BACK, name), "%s doesn't say that `%s` never comes back", list, name)
	for name in opt.NEVER_BACK do testing.expectf(t, slice.contains(never, name), "%s says that `%s` never comes back, and neither sloppy.h nor C does", list, name)
}

// All that a function of the C can come to, itself too, in order. What ends the process isn't gone into.
@(private = "file")
what_it_comes_to :: proc(m: ^C_Mentions, node: string, ends: []string) -> []string {
	found := make([dynamic]string)
	append(&found, node)
	for i := 0; i < len(found); i += 1 {
		key := found[i]
		file := key in m.own ? key[:strings.index_byte(key, ':')] : m.home[key]
		for word in m.of[key] {
			to := c_node(m, file, word)
			if to in m.of && !slice.contains(found[:], to) && !slice.contains(ends, to) do append(&found, to)
		}
	}
	slice.sort(found[:])
	return found[:]
}

@(private = "file")
text_number :: proc(m: ^C_Mentions, nodes: []string) -> u32 {
	n: u32 = 2166136261
	for node in nodes {
		for part in ([]string{node, m.text[node]}) do for c in transmute([]u8)part do n = (n ~ u32(c)) * 16777619
	}
	return n
}

// Each C function of a package that can come to `cancel_due`, by any way at all, is on the list, so what calls it while held is said to be unknown, and
// each that's on the list can. A function that's new, or that starts to wait, fails this until it's there.
@(test)
c_that_waits_is_on_the_list :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := read_the_c(t)
	waits := what_waits(t, &m)
	listed := make(map[string]bool)
	for name in C_THAT_WAITS do listed[name] = true
	seen := make(map[string]bool)
	packages, _ := filepath.glob("lib/*.slop")
	for path in packages {
		text, _ := os.read_entire_file(path, context.allocator)
		inside := false
		for line in strings.split_lines(string(text)) {
			if strings.has_prefix(line, "extern \"") do inside = true
			else if strings.has_prefix(line, "}") do inside = false
			trimmed := strings.trim_prefix(strings.trim_space(line), "pub ")
			// A `blocking fn` that's called while held runs where it is.
			if !inside || !strings.has_prefix(trimmed, "fn ") do continue
			name := c_words(trimmed)[1]
			node := c_node(&m, "", name)
			seen[name] = true
			if node not_in m.of {
				// A C library's, as `sin`, and none of ours.
				testing.expectf(t, !strings.has_prefix(name, "sl_"), "%s: `%s` wasn't found in the C", path, name)
				continue
			}
			if node in waits && name not_in listed {
				way := strings.builder_make()
				for at := node; at != ""; at = waits[at] do fmt.sbprintf(&way, " > %s", at)
				testing.expectf(t, false, "%s: C_THAT_WAITS in waits.odin needs `%s`, which can wait:%s", path, name, strings.to_string(way))
			}
			testing.expectf(t, node in waits || name not_in listed, "%s: `%s` is in C_THAT_WAITS and can't wait", path, name)
		}
	}
	for name in C_THAT_WAITS do testing.expectf(t, name in seen, "`%s` is in C_THAT_WAITS and no package has it", name)
	testing.expect(t, len(seen) > 500, "the packages' C wasn't found")
}

// The C that each of the prelude's functions with no body is made into, from the lowering's text: a line of a table, or a `case` up to the next.
@(private = "file")
lowered_to :: proc(t: ^testing.T, keys: map[string]bool) -> map[string]map[string]bool {
	into := make(map[string]map[string]bool)
	for file in ([]string{"src/backend_lab_calls.odin", "src/backend_lab_methods.odin"}) {
		text, err := os.read_entire_file(file, context.allocator)
		testing.expect(t, err == nil, file)
		open := make([dynamic]string)
		depth := 0
		for line in strings.split_lines(string(text)) {
			trimmed := strings.trim_left(line, "\t")
			tabs := len(line) - len(trimmed)
			quoted := strings.split(trimmed, "\"")
			row := strings.has_prefix(trimmed, "\"") && strings.contains(trimmed, "= {\"")
			if row || strings.has_prefix(trimmed, "case ") || trimmed == "case:" || trimmed != "" && tabs < depth {
				if row || len(open) == 0 || tabs <= depth {
					clear(&open)
					depth = tabs
					for i := 1; i < len(quoted); i += 2 do if quoted[i] in keys do append(&open, strings.clone(quoted[i]))
				}
			}
			for key in open {
				if key not_in into do into[key] = make(map[string]bool)
				symbols := &into[key]
				for i := 1; i < len(quoted); i += 2 do if strings.has_prefix(quoted[i], "sl_") do symbols[quoted[i]] = true
				// What the C is handed to run what blocks, or to read stdin: `B` and `I` in the table.
				given := row ? strings.fields(quoted[5]) : nil
				if slice.contains(given, "B") || !row && strings.contains(line, "runner(c)") do symbols["sl_blocking_fs"] = true
				if slice.contains(given, "I") do symbols["sl_stdin_read"] = true
			}
		}
	}
	return into
}

// `gives_way`, which is written by hand, says of each of the prelude's functions with no body what its C does.
@(test)
what_the_prelude_waits_in_is_known :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := read_the_c(t)
	waits := what_waits(t, &m)
	text, err := os.read_entire_file("src/prelude.slop", context.allocator)
	testing.expect(t, err == nil)
	keys := make(map[string]bool)
	for line in strings.split_lines(string(text)) {
		if !strings.has_prefix(line, "fn ") do continue
		// What it says after `//` can have a brace in it.
		declared := strings.split(line, "//")[0]
		if strings.contains(declared, " {") && !strings.contains(declared, "= {") do continue
		name := declared[3:strings.index_any(declared, "(<")]
		keys[strings.contains(name, ".") ? name : fmt.aprintf(".%s", name)] = true
	}
	found := 0
	for key, symbols in lowered_to(t, keys) {
		dot := strings.index_byte(key, '.')
		said := gives_way(key[:dot], key[dot + 1:])
		way := ""
		for symbol in symbols do if node := c_node(&m, "", symbol); node in waits do way = node
		found += 1
		switch key {
		case ".$holdStill", ".$cancelRun", ".catchPanic", "List.sortedBy":
			// They run what they're handed, which is followed there.
			continue
		case "Channel.$trySend", ".$cancelState", "stdin.readFromC", "Scope.spawn", ".$parallelStart":
			// The first two share a `case` with one that does, the third only names what will wait, and the others' C mentions what the new task runs.
			testing.expectf(t, !said, "`%s` doesn't wait", key)
			continue
		}
		testing.expectf(t, said == (way != ""), "`gives_way` in waits.odin says %v of `%s`, whose C is %v, and which can wait by `%s`", said, key, symbols, way)
	}
	testing.expectf(t, found > 100, "only %d of the prelude's functions were found in the lowering", found)
}
