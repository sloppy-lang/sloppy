#+build !wasi
package sloppy

// Holds `C_THAT_WAITS` in waits.odin to the C, by which functions there can come to the runtime's `cancel_due`.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

// What C mentions, by function and macro. A mention is taken for a call, so what's found may be more than what waits, and isn't less.
@(private = "file")
C_Mentions :: struct {
	of:      map[string]map[string]bool, // `file:name` for what's `static` or a macro
	own:     map[string]bool,
	home:    map[string]string,
	headers: map[string]string, // the header that has a `static` of this name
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
	for word in c_words(text) do into[word] = true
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
		if field := text[start:end]; field != "drop" && field != "trace" do into["a call through a field"] = true
	}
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
			// The word before the first `(` that isn't an attribute's.
			for from := 0; from < len(head); {
				open := strings.index_byte(head[from:], '(')
				if open < 0 do break
				before := c_words(head[from:from + open])
				if len(before) == 0 do break
				if before[len(before) - 1] == "__attribute__" {
					end := strings.index(head[from:], "))")
					if end < 0 do break
					from += end + 2
					continue
				}
				note_mentions(m, file, before[len(before) - 1], s[begin:i + 1], slice.contains(c_words(head), "static"))
				break
			}
		case ';':
			if depth == 0 do last = i + 1
		}
	}
}

@(private = "file")
c_node :: proc(m: ^C_Mentions, file, word: string) -> string {
	if own := fmt.tprintf("%s:%s", file, word); own in m.own do return strings.clone(own)
	if header, ok := m.headers[word]; ok do return fmt.aprintf("%s:%s", header, word)
	return word
}

// Each C function of a package that can come to `cancel_due`, by any way at all, is on the list, so what calls it while held is said to be unknown, and
// each that's on the list can. A function that's new, or that starts to wait, fails this until it's there.
@(test)
c_that_waits_is_on_the_list :: proc(t: ^testing.T) {
	m: C_Mentions
	for dir in ([]string{"lib", "runtime"}) {
		for ext in ([]string{"c", "h"}) {
			files, _ := filepath.glob(fmt.tprintf("%s/*.%s", dir, ext))
			for file in files {
				// Whole libraries of others', which know nothing of the runtime.
				if strings.contains(file, "clay") || strings.contains(file, "nanosvg") do continue
				text, err := os.read_entire_file(file, context.allocator)
				testing.expect(t, err == nil, file)
				read_mentions(&m, file, string(text))
			}
		}
	}
	by := make(map[string][dynamic]string)
	for key, words in m.of {
		file := key in m.own ? key[:strings.index_byte(key, ':')] : m.home[key]
		for word in words {
			node := c_node(&m, file, word)
			if node not_in by do by[node] = make([dynamic]string)
			append(&by[node], key)
		}
	}
	// The runtime's hooks that a program with tasks gives something that waits, and a closure run from C.
	queue := make([dynamic]string)
	append(&queue, "runtime/tasks.c:cancel_due", "a call through a field", "sl_fd_io_hook", "sl_stdin_wait_hook", "sl_stdin_read_hook", "sl_frame_tasks_hook", c_node(&m, "", "SL_CLOSURE_RUN"))
	testing.expect(t, queue[0] in m.own, "tasks.c has no `cancel_due`")
	waits := make(map[string]string)
	for node in queue do waits[node] = ""
	for i := 0; i < len(queue); i += 1 {
		from := queue[i]
		callers := by[from]
		for key in callers {
			// It asks whether it's held first, and then doesn't wait.
			if key in waits || key == "sl_chan_try_send" do continue
			waits[key] = from
			append(&queue, key)
		}
	}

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
