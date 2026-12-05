package sloppy

import "core:hash"
import "core:strings"

// Generated C's top-level definitions, by name, found by matching braces while skipping strings, character constants, comments and preprocessor lines.
// Positions, which a debug build keeps separate as `..._at0`, are left out, so a line added above a function doesn't count as changing it.
c_definitions :: proc(source: string) -> map[string]string {
	// A watched test program calls this twice, for its fixtures and for its tests.
	if raw_data(source) == raw_data(last_source) && len(source) == len(last_source) && last_definitions != nil do return last_definitions
	defs := make(map[string]string)
	defer {
		last_source = source
		last_definitions = defs
	}
	depth, start, at := 0, 0, 0
	nothing_on_line := true
	for at < len(source) {
		ch := source[at]
		if ch == '\n' {
			nothing_on_line = true
			at += 1
			continue
		}
		if ch == ' ' || ch == '\t' {
			at += 1
			continue
		}
		// Most of the text is names and numbers, which don't matter here.
		if is_identifier_byte(ch) {
			nothing_on_line = false
			at += 1
			for at < len(source) && is_identifier_byte(source[at]) do at += 1
			continue
		}
		if ch == '#' && nothing_on_line {
			for at < len(source) && !(source[at] == '\n' && source[at - 1] != '\\') do at += 1
			if depth == 0 do start = at
			continue
		}
		nothing_on_line = false
		if ch == '"' || ch == '\'' {
			at += 1
			for at < len(source) && source[at] != ch do at += source[at] == '\\' ? 2 : 1
			at += 1
			continue
		}
		if ch == '/' && at + 1 < len(source) && source[at + 1] == '*' {
			end := strings.index(source[at:], "*/")
			at = end < 0 ? len(source) : at + end + 2
			continue
		}
		if ch == '/' && at + 1 < len(source) && source[at + 1] == '/' {
			end := strings.index_byte(source[at:], '\n')
			at = end < 0 ? len(source) : at + end
			continue
		}
		if ch == '{' do depth += 1
		if ch == '}' do depth -= 1
		at += 1
		if depth != 0 || (ch != '}' && ch != ';') do continue

		text := source[start:at]
		brace := strings.index_byte(text, '{')
		head := brace < 0 ? text : text[:brace]
		before := strings.trim_left_space(head)
		is_type := strings.has_prefix(before, "typedef") || ((strings.has_prefix(before, "struct") || strings.has_prefix(before, "union") || strings.has_prefix(before, "enum")) && strings.index_byte(head, '(') < 0)
		// A brace ending a type or an initialiser still has a `;` to come. One ending a function ends the definition.
		if ch == '}' && (is_type || strings.index_byte(head, '=') >= 0) do continue
		start = at
		if is_type || (brace < 0 && strings.index_byte(text, '=') < 0) do continue // a type, a prototype or a plain declaration
		name := declared_name(head)
		if name != "" && !says_where(name) do defs[name] = text
	}
	return defs
}

@(private = "file")
last_source: string
@(private = "file")
last_definitions: map[string]string

@(private = "file")
is_identifier_byte :: proc(ch: u8) -> bool {
	return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')
}

// The last word before the first `(`, `=` or `[`.
@(private = "file")
declared_name :: proc(head: string) -> string {
	end := strings.index_any(head, "(=[")
	if end < 0 do end = len(head)
	for end > 0 && !is_identifier_byte(head[end - 1]) do end -= 1
	begin := end
	for begin > 0 && is_identifier_byte(head[begin - 1]) do begin -= 1
	return head[begin:end]
}

@(private = "file")
says_where :: proc(name: string) -> bool {
	at := strings.last_index(name, "_at")
	if at < 0 || at + 3 == len(name) do return false
	for ch in transmute([]u8)name[at + 3:] do if ch < '0' || ch > '9' do return false
	return true
}

// A hash that changes if `root` changes, or anything it mentions however indirectly. `also` maps a name to something it depends on that its C doesn't
// mention. The hashes are summed, so the order they're reached in doesn't matter.
c_closure_hash :: proc(definitions: map[string]string, root: string, also: map[string]string) -> u64 {
	sum: u64 = 0
	seen := make(map[string]bool, context.temp_allocator)
	todo := make([dynamic]string, context.temp_allocator)
	seen[root] = true
	append(&todo, root)
	for len(todo) > 0 {
		name := pop(&todo)
		text, found := definitions[name]
		if !found do continue
		sum += hash.fnv64a(transmute([]u8)text)
		if next, more := also[name]; more && next not_in seen {
			seen[next] = true
			append(&todo, next)
		}
		at := 0
		for at < len(text) {
			if !is_identifier_byte(text[at]) {
				at += 1
				continue
			}
			begin := at
			for at < len(text) && is_identifier_byte(text[at]) do at += 1
			word := text[begin:at]
			if word in definitions && word not_in seen {
				seen[word] = true
				append(&todo, word)
			}
		}
	}
	return sum
}

// The same definitions as a graph of what each mentions, built once, for computing the above for thousands of them.
C_Node :: struct {
	hash:    u64, // of its text
	refs:    []^C_Node,
	stop:    bool, // left out of another's sum, with everything only it mentions
	more:    u64, // what it adds besides its own text
	visited: int, // the last sum that reached it
}

c_graph :: proc(definitions: map[string]string) -> map[string]^C_Node {
	nodes := make(map[string]^C_Node, len(definitions))
	for name, text in definitions {
		node := new(C_Node)
		node.hash = hash.fnv64a(transmute([]u8)text)
		nodes[name] = node
	}
	refs := make([dynamic]^C_Node, context.temp_allocator)
	for name, text in definitions {
		clear(&refs)
		at := 0
		for at < len(text) {
			if !is_identifier_byte(text[at]) {
				at += 1
				continue
			}
			begin := at
			for at < len(text) && is_identifier_byte(text[at]) do at += 1
			if other, found := nodes[text[begin:at]]; found do append(&refs, other)
		}
		node := nodes[name]
		node.refs = make([]^C_Node, len(refs))
		copy(node.refs, refs[:])
	}
	return nodes
}

// A hash that changes if `root` changes, or anything it mentions that isn't a `stop`. `sum` numbers this call, counting from 1, so each node is visited
// only once.
c_graph_hash :: proc(root: ^C_Node, sum: int) -> u64 {
	total: u64 = 0
	todo := make([dynamic]^C_Node, context.temp_allocator)
	root.visited = sum
	append(&todo, root)
	for len(todo) > 0 {
		node := pop(&todo)
		total += node.hash + node.more
		for other in node.refs {
			if other.visited == sum || other.stop do continue
			other.visited = sum
			append(&todo, other)
		}
	}
	return total
}
