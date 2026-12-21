#+build !wasi
package sloppy

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

// `sloppy lsp`: the Language Server Protocol on stdin and stdout, for editors other than ours (which keeps using `--machine`).
//
// This process only holds what the editor has open and passes messages along. A fork answers each question: it gets the open files as `source_overrides`, calls the same
// procedures the commands do, writes the reply to a pipe and exits. So the checker's globals can't carry over, its memory is freed when it's done, a crash costs one
// answer, and an answer nobody wants any more is a SIGKILL. A fork costs a fraction of a millisecond. See "An editor other than ours" in compiler/docs/internals.md.

// A check starts this long after the last edit.
LSP_DEBOUNCE :: 150 * time.Millisecond
// At most this many forks run at once. The rest wait, and can still be cancelled.
LSP_MAX_FORKS :: 4
// A fork can't run longer than this, however it's stuck, even if this process has gone.
LSP_FORK_SECONDS :: 60
LSP_FORK_MEMORY :: 4 * 1024 * 1024 * 1024
// Anything bigger isn't a message from an editor, and there's no way to find the next one.
LSP_MAX_MESSAGE :: 1024 * 1024 * 1024
LSP_MAX_HEADER :: 64 * 1024
LSP_MAX_DEPTH :: 256
// Ends a fork's output, so a fork that died partway isn't taken for an answer.
LSP_DONE :: "\x00done"

LSP_PARSE_ERROR :: -32700
LSP_INVALID_REQUEST :: -32600
LSP_METHOD_NOT_FOUND :: -32601
LSP_INTERNAL_ERROR :: -32603
LSP_NOT_INITIALIZED :: -32002
LSP_CANCELLED :: -32800
LSP_CONTENT_MODIFIED :: -32801
LSP_REQUEST_FAILED :: -32803

@(private = "file")
Doc :: struct {
	uri, path, text: string,
	version:         int,
	check_at:        time.Tick,
	check_wanted:    bool,
	reported:        [dynamic]string, // the files its last check had something to say about
}

@(private = "file")
Job_Kind :: enum {
	Check,
	Definition,
	References,
	Hover,
	Completion,
	Symbols,
	Tokens,
	Prepare_Rename,
	Rename,
	Format,
	Code_Action,
}

// A request or a check, with what it needs to run later, since its message is gone by then. `pid` is 0 until it starts.
@(private = "file")
Job :: struct {
	kind:             Job_Kind,
	id:               string, // the request's id, as JSON
	path:             string,
	uri:              string,
	from_line, from:  int, // a position, as the editor counts
	to_line, to:      int,
	new_name:         string,
	with_declaration: bool,
	pid:              posix.pid_t,
	fd:               posix.FD,
	output:           [dynamic]u8,
}

@(private = "file")
Server :: struct {
	heap:        runtime.Allocator,
	initialized: bool,
	shut_down:   bool,
	done:        bool,
	exit_code:   int,
	docs:       map[string]^Doc,
	jobs:        [dynamic]^Job,
	finished:    [dynamic]posix.pid_t, // still to be waited for
	input:       [dynamic]u8,
	output:      [dynamic]u8,
	sent:        int,
	wake:        [2]posix.FD,
}

@(private = "file")
server: Server

@(private = "file")
told_to_stop: bool

// Only wakes the loop, which must also hear about a signal that came just before it went to sleep.
@(private = "file")
on_lsp_signal :: proc "c" (sig: posix.Signal) {
	saved := posix.errno()
	if sig != .SIGCHLD do told_to_stop = true
	byte_to_send: u8
	posix.write(server.wake[1], &byte_to_send, 1)
	posix.errno(saved)
}

run_lsp :: proc(args: []string) -> int {
	for arg in args {
		if arg != "--stdio" { 	// clients add it to name the transport, and it's the only one there is
			fmt.eprintln("usage: sloppy lsp [--stdio]")
			return 2
		}
	}
	server.heap = context.allocator
	start_linting() // as every program checked here with no errors is linted
	server.docs = make(map[string]^Doc)
	server.jobs = make([dynamic]^Job)
	server.finished = make([dynamic]posix.pid_t)
	server.input = make([dynamic]u8)
	server.output = make([dynamic]u8)
	if posix.pipe(&server.wake) != .OK {
		fmt.eprintln("sloppy: can't make a pipe")
		return 1
	}
	nonblocking(server.wake[0])
	nonblocking(server.wake[1])
	// A client that's gone shows up in what `write` returns, and what's being answered goes with it.
	action := posix.sigaction_t{sa_handler = on_lsp_signal}
	posix.sigfillset(&action.sa_mask)
	for sig in ([?]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, .SIGCHLD}) do posix.sigaction(sig, &action, nil)
	ignore := posix.sigaction_t{sa_handler = auto_cast posix.SIG_IGN}
	posix.sigaction(.SIGPIPE, &ignore, nil)
	// So a client that's slow to read can't stop this from reading what it sends. A terminal's flags outlast this process, so they're restored.
	flags := posix.fcntl(1, .GETFL)
	nonblocking(1)
	context.allocator = context.temp_allocator
	for !server.done {
		free_all(context.temp_allocator)
		step()
	}
	for job in server.jobs do if job.pid != 0 do posix.kill(job.pid, .SIGKILL)
	flush_output()
	posix.fcntl(1, .SETFL, flags)
	return server.exit_code
}

// One turn of the loop: wait for something, then handle all of it. Input comes first, so an edit stops the jobs it makes out of date before their answers are used.
@(private = "file")
step :: proc() {
	polls := make([dynamic]posix.pollfd)
	append(&polls, posix.pollfd{fd = 0, events = {.IN}}, posix.pollfd{fd = server.wake[0], events = {.IN}})
	if server.sent < len(server.output) do append(&polls, posix.pollfd{fd = 1, events = {.OUT}})
	first_job := len(polls)
	for job in server.jobs {
		if job.pid != 0 do append(&polls, posix.pollfd{fd = job.fd, events = {.IN}})
	}
	if posix.poll(raw_data(polls), posix.nfds_t(len(polls)), next_timeout_ms()) < 0 && posix.errno() != .EINTR {
		server.done = true
		return
	}
	if told_to_stop {
		server.exit_code = 1
		server.done = true
		return
	}
	if polls[1].revents != {} {
		drained: [64]u8
		for posix.read(server.wake[0], raw_data(drained[:]), len(drained)) > 0 {}
	}
	if polls[0].revents != {} do read_input()
	if server.done do return

	// Input above can have stopped any of these, so they're looked up again. Nothing's been started since, so each descriptor still means the same job.
	for ready in polls[first_job:] {
		if ready.revents == {} do continue
		for job in server.jobs {
			if job.pid != 0 && job.fd == ready.fd {
				read_job(job)
				break
			}
		}
	}
	start_what_is_due()
	// After reading, since that's where a job is let go. A job's SIGCHLD can come before its pipe is seen to end; if this ran first, its process would wait to be
	// reaped until something else happened, which could be never.
	wait_for_finished()
	flush_output()
}

@(private = "file")
next_timeout_ms :: proc() -> c.int {
	now := time.tick_now()
	soonest := -1
	for _, doc in server.docs {
		if !doc.check_wanted do continue
		left := int(time.duration_milliseconds(time.tick_diff(now, doc.check_at))) + 1
		left = max(left, 0)
		if soonest < 0 || left < soonest do soonest = left
	}
	return c.int(soonest)
}

@(private = "file")
read_input :: proc() {
	buffer: [65536]u8
	got := posix.read(0, raw_data(buffer[:]), len(buffer))
	if got == 0 {
		server.exit_code = server.shut_down ? 0 : 1
		server.done = true
		return
	}
	if got < 0 {
		if posix.errno() != .EINTR && posix.errno() != .EAGAIN {
			server.exit_code = 1
			server.done = true
		}
		return
	}
	append(&server.input, ..buffer[:got])
	used := 0
	for !server.done {
		body, size := next_message(string(server.input[used:]))
		if size == 0 do break
		used += size
		if body != "" do handle_message(body)
	}
	remove_range(&server.input, 0, used)
}

// A message and how many bytes it took, or a size of 0 if it isn't all here yet. A header with no length can't be measured, so it's reported and skipped.
@(private = "file")
next_message :: proc(text: string) -> (body: string, size: int) {
	head_end := strings.index(text, "\r\n\r\n")
	if head_end < 0 {
		if len(text) > LSP_MAX_HEADER do give_up("a header that never ends")
		return "", 0
	}
	length := -1
	head := text[:head_end]
	for line in strings.split_iterator(&head, "\r\n") {
		colon := strings.index_byte(line, ':')
		if colon < 0 || !strings.equal_fold(strings.trim_space(line[:colon]), "content-length") do continue
		if n, ok := strconv.parse_int(strings.trim_space(line[colon + 1:]), 10); ok && n >= 0 do length = n
	}
	start := head_end + 4
	if length < 0 {
		send_error("null", LSP_PARSE_ERROR, "a message needs a Content-Length")
		return "", start
	}
	if length > LSP_MAX_MESSAGE {
		give_up("a message too big to be one")
		return "", 0
	}
	if len(text) < start + length do return "", 0
	if length == 0 {
		send_error("null", LSP_PARSE_ERROR, "an empty message")
		return "", start
	}
	return text[start:start + length], start + length
}

@(private = "file")
give_up :: proc(why: string) {
	fmt.eprintfln("sloppy lsp: %s, so this is the end of it", why)
	server.exit_code = 1
	server.done = true
}

// Reads a message's fields, which might be anything: a missing field or one of the wrong type reads as empty.
@(private = "file")
field :: proc(value: json.Value, path: ..string) -> json.Value {
	at := value
	for key in path {
		object, is_object := at.(json.Object)
		if !is_object do return nil
		at = object[key]
	}
	return at
}

@(private = "file")
field_text :: proc(value: json.Value, path: ..string) -> string {
	text, _ := field(value, ..path).(json.String)
	return text
}

@(private = "file")
field_int :: proc(value: json.Value, path: ..string) -> int {
	n, _ := field(value, ..path).(json.Integer)
	return int(n)
}

// As JSON, to go back in the reply, or nothing if there isn't one.
@(private = "file")
id_of :: proc(value: json.Value) -> string {
	#partial switch given in value {
	case json.Integer, json.String:
		marshalled, _ := json.marshal(given, allocator = context.temp_allocator)
		return string(marshalled)
	}
	return ""
}

// The JSON parser recurses, and running out of stack is the one thing that would end this process, and the session with it. No editor's message comes near this.
@(private = "file")
nested_too_deep :: proc(body: string) -> bool {
	depth := 0
	in_string := false
	for i := 0; i < len(body); i += 1 {
		switch body[i] {
		case '\\':
			if in_string do i += 1
		case '"':
			in_string = !in_string
		case '[', '{':
			if !in_string do depth += 1
			if depth > LSP_MAX_DEPTH do return true
		case ']', '}':
			if !in_string do depth -= 1
		}
	}
	return false
}

@(private = "file")
handle_message :: proc(body: string) {
	if nested_too_deep(body) {
		send_error("null", LSP_PARSE_ERROR, "that's nested too deeply to be a message")
		return
	}
	message, err := json.parse_string(body, .JSON, true)
	if err != nil {
		send_error("null", LSP_PARSE_ERROR, fmt.tprintf("that isn't JSON: %v", err))
		return
	}
	if _, is_object := message.(json.Object); !is_object {
		send_error("null", LSP_INVALID_REQUEST, "a message is an object")
		return
	}
	method := field_text(message, "method")
	id := id_of(field(message, "id"))
	if method == "" {
		if id == "" do send_error("null", LSP_INVALID_REQUEST, "a message has a method")
		return // otherwise it's an answer, and nothing's been asked
	}
	if method == "exit" {
		server.exit_code = server.shut_down ? 0 : 1
		server.done = true
		return
	}
	if method == "initialize" {
		if server.initialized {
			send_error(id, LSP_INVALID_REQUEST, "it's already been initialized")
		} else if id != "" {
			server.initialized = true
			// Positions are always UTF-16, the one encoding the protocol requires every client to accept, so no `positionEncoding` is negotiated.
			legend, _ := json.marshal(TOKEN_KINDS)
			send(reply_text(id, strings.concatenate({`{"capabilities":{"textDocumentSync":{"openClose":true,"change":2,"save":{"includeText":false}},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{"triggerCharacters":["."]},"documentSymbolProvider":true,"documentFormattingProvider":true,"renameProvider":{"prepareProvider":true},"codeActionProvider":{"codeActionKinds":["quickfix"]},"semanticTokensProvider":{"full":true,"legend":{"tokenTypes":`, string(legend), `,"tokenModifiers":[]}}},"serverInfo":{"name":"sloppy"}}`})))
		}
		return
	}
	if !server.initialized {
		if id != "" do send_error(id, LSP_NOT_INITIALIZED, "`initialize` has to come first")
		return
	}
	if server.shut_down {
		if id != "" do send_error(id, LSP_INVALID_REQUEST, "this is shutting down")
		return
	}
	params := field(message, "params")
	switch method {
	case "shutdown":
		stop_all_jobs()
		server.shut_down = true
		send(reply_text(id, "null"))
	case "textDocument/didOpen": did_open(params)
	case "textDocument/didChange": did_change(params)
	case "textDocument/didSave", "workspace/didChangeWatchedFiles":
		// A file on disk has changed, so files that import it may have new diagnostics.
		for _, doc in server.docs do want_check(doc, 0)
	case "textDocument/didClose": did_close(params)
	case "$/cancelRequest": cancel(params)
	case "textDocument/definition": ask(.Definition, id, params)
	case "textDocument/references": ask(.References, id, params)
	case "textDocument/hover": ask(.Hover, id, params)
	case "textDocument/completion": ask(.Completion, id, params)
	case "textDocument/documentSymbol": ask(.Symbols, id, params)
	case "textDocument/semanticTokens/full": ask(.Tokens, id, params)
	case "textDocument/prepareRename": ask(.Prepare_Rename, id, params)
	case "textDocument/rename": ask(.Rename, id, params)
	case "textDocument/formatting": ask(.Format, id, params)
	case "textDocument/codeAction": ask(.Code_Action, id, params)
	case:
		if id != "" do send_error(id, LSP_METHOD_NOT_FOUND, fmt.tprintf("`%s` isn't something this does", method))
	}
}

// Only files can be checked, so only `file:` URIs are handled. An unsaved `untitled:` buffer gets no answers.
@(private = "file")
path_of_uri :: proc(uri: string) -> (string, bool) {
	if !strings.has_prefix(uri, "file://") do return "", false
	rest := uri[len("file://"):]
	if slash := strings.index_byte(rest, '/'); slash > 0 do rest = rest[slash:] // `file://localhost/...`
	b := strings.builder_make()
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == '%' && i + 2 < len(rest) {
			if value, ok := strconv.parse_int(rest[i + 1:i + 3], 16); ok {
				strings.write_byte(&b, u8(value))
				i += 2
				continue
			}
		}
		strings.write_byte(&b, rest[i])
	}
	return strings.to_string(b), true
}

@(private = "file")
open_doc :: proc(uri: string) -> ^Doc {
	path, is_file := path_of_uri(uri)
	if !is_file do return nil
	return server.docs[path]
}

@(private = "file")
did_open :: proc(params: json.Value) {
	uri := field_text(params, "textDocument", "uri")
	path, is_file := path_of_uri(uri)
	if !is_file do return
	context.allocator = server.heap
	doc := server.docs[path]
	if doc == nil {
		doc = new(Doc)
		doc.path = strings.clone(path)
		doc.uri = strings.clone(uri)
		doc.reported = make([dynamic]string)
		server.docs[doc.path] = doc
	}
	delete(doc.text)
	doc.text = strings.clone(field_text(params, "textDocument", "text"))
	doc.version = field_int(params, "textDocument", "version")
	want_check(doc, 0)
}

@(private = "file")
want_check :: proc(doc: ^Doc, after: time.Duration) {
	stop_check(doc)
	doc.check_wanted = true
	doc.check_at = time.tick_add(time.tick_now(), after)
}

@(private = "file")
stop_check :: proc(doc: ^Doc) {
	for job in server.jobs {
		if job.kind == .Check && job.path == doc.path {
			forget_job(job)
			break
		}
	}
}

@(private = "file")
did_change :: proc(params: json.Value) {
	doc := open_doc(field_text(params, "textDocument", "uri"))
	if doc == nil do return
	changes, _ := field(params, "contentChanges").(json.Array)
	for change in changes {
		text := field_text(change, "text")
		from, to := 0, len(doc.text)
		if _, has_range := field(change, "range").(json.Object); has_range {
			index := make_text(doc.text)
			from = offset_of_position(&index, field_int(change, "range", "start", "line"), field_int(change, "range", "start", "character"))
			to = max(from, offset_of_position(&index, field_int(change, "range", "end", "line"), field_int(change, "range", "end", "character")))
		}
		changed := strings.concatenate({doc.text[:from], text, doc.text[to:]}, server.heap)
		delete(doc.text, server.heap)
		doc.text = changed
	}
	doc.version = field_int(params, "textDocument", "version")
	// Any answer on its way might be about what just changed, and its positions may be stale.
	for i := len(server.jobs) - 1; i >= 0; i -= 1 {
		job := server.jobs[i]
		if job.kind != .Check {
			send_error(job.id, LSP_CONTENT_MODIFIED, "the file changed")
			forget_job(job)
		}
	}
	want_check(doc, LSP_DEBOUNCE)
}

@(private = "file")
did_close :: proc(params: json.Value) {
	doc := open_doc(field_text(params, "textDocument", "uri"))
	if doc == nil do return
	stop_check(doc)
	delete_key(&server.docs, doc.path)
	set_reported(doc, nil)
	publish_nothing(doc.uri)
	delete(doc.reported)
	delete(doc.text, server.heap)
	delete(doc.uri, server.heap)
	delete(doc.path, server.heap)
	free(doc, server.heap)
}

// A file that no check mentions any more has nothing wrong with it now.
@(private = "file")
set_reported :: proc(doc: ^Doc, now: []string) {
	for old in doc.reported {
		if slice.contains(now, old) do continue
		held := false
		for _, other in server.docs do held = held || (other != doc && slice.contains(other.reported[:], old))
		if !held do publish_nothing(old)
	}
	for old in doc.reported do delete(old, server.heap)
	clear(&doc.reported)
	for uri in now do append(&doc.reported, strings.clone(uri, server.heap))
}

@(private = "file")
cancel :: proc(params: json.Value) {
	id := id_of(field(params, "id"))
	for job in server.jobs {
		if job.id == id && id != "" {
			send_error(job.id, LSP_CANCELLED, "cancelled")
			forget_job(job)
			return
		}
	}
}

@(private = "file")
ask :: proc(kind: Job_Kind, id: string, params: json.Value) {
	if id == "" do return
	uri := field_text(params, "textDocument", "uri")
	path, is_file := path_of_uri(uri)
	if !is_file {
		send(reply_text(id, "null"))
		return
	}
	context.allocator = server.heap
	job := new_job(kind, path, uri)
	job.id = strings.clone(id)
	job.from_line = field_int(params, "position", "line")
	job.from = field_int(params, "position", "character")
	if kind == .Code_Action {
		job.from_line = field_int(params, "range", "start", "line")
		job.from = field_int(params, "range", "start", "character")
		job.to_line = field_int(params, "range", "end", "line")
		job.to = field_int(params, "range", "end", "character")
	}
	job.new_name = strings.clone(field_text(params, "newName"))
	with_declaration, _ := field(params, "context", "includeDeclaration").(json.Boolean)
	job.with_declaration = bool(with_declaration)
}

@(private = "file")
new_job :: proc(kind: Job_Kind, path, uri: string) -> ^Job {
	context.allocator = server.heap
	job := new(Job)
	job.kind = kind
	job.path = strings.clone(path)
	job.uri = strings.clone(uri)
	job.output = make([dynamic]u8)
	append(&server.jobs, job)
	return job
}

@(private = "file")
free_job :: proc(job: ^Job) {
	context.allocator = server.heap
	delete(job.id)
	delete(job.path)
	delete(job.uri)
	delete(job.new_name)
	delete(job.output)
	free(job)
}

// Kills it if it's running. It's never read again, so whatever else it would have written doesn't matter.
@(private = "file")
forget_job :: proc(job: ^Job) {
	if job.pid != 0 {
		posix.kill(job.pid, .SIGKILL)
		posix.close(job.fd)
		append(&server.finished, job.pid)
	}
	if at, found := slice.linear_search(server.jobs[:], job); found do ordered_remove(&server.jobs, at)
	free_job(job)
}

@(private = "file")
stop_all_jobs :: proc() {
	for len(server.jobs) > 0 {
		job := server.jobs[0]
		if job.kind != .Check do send_error(job.id, LSP_REQUEST_FAILED, "this is shutting down")
		forget_job(job)
	}
	for _, doc in server.docs do doc.check_wanted = false
}

// A pid stays reserved until its process is waited for, so a job's pid can't belong to another process by the time it's killed.
@(private = "file")
wait_for_finished :: proc() {
	for i := len(server.finished) - 1; i >= 0; i -= 1 {
		got := posix.waitpid(server.finished[i], nil, {.NOHANG})
		if got != 0 do unordered_remove(&server.finished, i)
	}
}

@(private = "file")
start_what_is_due :: proc() {
	now := time.tick_now()
	for _, doc in server.docs {
		if !doc.check_wanted || time.tick_diff(doc.check_at, now) < 0 do continue
		doc.check_wanted = false
		new_job(.Check, doc.path, doc.uri)
	}
	running := 0
	for job in server.jobs do if job.pid != 0 do running += 1
	for i := 0; i < len(server.jobs) && running < LSP_MAX_FORKS; {
		job := server.jobs[i]
		if job.pid != 0 {
			i += 1
		} else if start_job(job) {
			running += 1
			i += 1
		} else {
			job_failed(job, "can't start another process")
		}
	}
}

// Whatever happened to it happened to it alone.
@(private = "file")
job_failed :: proc(job: ^Job, why: string) {
	if job.kind == .Check {
		send_notification("window/logMessage", fmt.tprintf(`{{"type":1,"message":%s}}`, quoted(why)))
	} else {
		send_error(job.id, LSP_INTERNAL_ERROR, why)
	}
	forget_job(job)
}

@(private = "file")
start_job :: proc(job: ^Job) -> bool {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return false
	parent := posix.getpid()
	pid := posix.fork()
	if pid == 0 do answer_and_exit(job, fds[1], parent)
	posix.close(fds[1])
	if pid < 0 {
		posix.close(fds[0])
		return false
	}
	job.pid, job.fd = pid, fds[0]
	return true
}

@(private = "file")
read_job :: proc(job: ^Job) {
	buffer: [65536]u8
	got := posix.read(job.fd, raw_data(buffer[:]), len(buffer))
	if got < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do return
	if got > 0 {
		append(&job.output, ..buffer[:got])
		return
	}
	// Only the end marker is waited for, since the fork might have started something that keeps holding the pipe.
	text := string(job.output[:])
	if !strings.has_suffix(text, LSP_DONE) {
		// It said why on stderr, if it could.
		job_failed(job, fmt.tprintf("the compiler stopped before it finished %v on %s", job.kind, job.path))
		return
	}
	text = text[:len(text) - len(LSP_DONE)]
	if job.kind == .Check {
		newline := strings.index_byte(text, '\n')
		if doc := server.docs[job.path]; doc != nil {
			reported := strings.split(text[:newline], "\t")
			if len(reported) == 1 && reported[0] == "" do reported = nil
			set_reported(doc, reported)
		}
		text = text[newline + 1:]
	}
	append(&server.output, ..transmute([]u8)text)
	forget_job(job)
}

@(private = "file")
framed :: proc(body: string) -> string {
	return fmt.aprintf("Content-Length: %d\r\n\r\n%s", len(body), body)
}

@(private = "file")
send :: proc(body: string) {
	append(&server.output, ..transmute([]u8)framed(body))
}

@(private = "file")
reply_text :: proc(id, result: string) -> string {
	return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, id, result)
}

@(private = "file")
error_text :: proc(id: string, code: int, message: string) -> string {
	return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":%s}}}}`, id, code, quoted(message))
}

@(private = "file")
notification_text :: proc(method, params: string) -> string {
	return fmt.aprintf(`{{"jsonrpc":"2.0","method":"%s","params":%s}}`, method, params)
}

@(private = "file")
send_error :: proc(id: string, code: int, message: string) {
	send(error_text(id, code, message))
}

@(private = "file")
send_notification :: proc(method, params: string) {
	send(notification_text(method, params))
}

@(private = "file")
publish_nothing :: proc(uri: string) {
	send_notification("textDocument/publishDiagnostics", fmt.tprintf(`{{"uri":%s,"diagnostics":[]}}`, quoted(uri)))
}

@(private = "file")
flush_output :: proc() {
	for server.sent < len(server.output) {
		left := server.output[server.sent:]
		got := posix.write(1, raw_data(left), uint(len(left)))
		if got < 0 {
			if posix.errno() == .EINTR do continue
			if posix.errno() != .EAGAIN {
				server.exit_code = 1
				server.done = true
				clear(&server.output)
				server.sent = 0
			}
			return
		}
		server.sent += int(got)
	}
	clear(&server.output)
	server.sent = 0
}

// As a JSON string. A file might not be valid UTF-8, and a message must be.
@(private = "file")
quoted :: proc(text: string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '"')
	for r in text {
		switch r {
		case '"': strings.write_string(&b, `\"`)
		case '\\': strings.write_string(&b, `\\`)
		case '\n': strings.write_string(&b, `\n`)
		case '\r': strings.write_string(&b, `\r`)
		case '\t': strings.write_string(&b, `\t`)
		case 0 ..< 0x20, 0x7F: fmt.sbprintf(&b, `\u%04x`, int(r))
		case: strings.write_rune(&b, r)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
uri_text :: proc(path: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "file://")
	for i in 0 ..< len(path) {
		ch := path[i]
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '.', '_', '~':
			strings.write_byte(&b, ch)
		case:
			fmt.sbprintf(&b, "%%%02X", ch)
		}
	}
	return strings.to_string(b)
}

// A file and where its lines start, both as the editor counts them (it breaks lines on `\r` too) and as the compiler does.
@(private = "file")
Text :: struct {
	text:           string,
	lines:          []int,
	compiler_lines: []int,
}

@(private = "file")
make_text :: proc(text: string) -> Text {
	lines := make([dynamic]int)
	compiler_lines := make([dynamic]int)
	append(&lines, 0)
	append(&compiler_lines, 0)
	for i in 0 ..< len(text) {
		switch text[i] {
		case '\n':
			append(&lines, i + 1)
			append(&compiler_lines, i + 1)
		case '\r':
			if i + 1 == len(text) || text[i + 1] != '\n' do append(&lines, i + 1)
		}
	}
	return Text{text, lines[:], compiler_lines[:]}
}

@(private = "file")
is_continuation :: proc(b: u8) -> bool {
	return b & 0xC0 == 0x80
}

// How many units this character takes in the editor's count.
@(private = "file")
units_of :: proc(lead: u8) -> int {
	return lead >= 0xF0 ? 2 : 1
}

@(private = "file")
line_end_of :: proc(index: ^Text, line: int) -> int {
	end := line + 1 < len(index.lines) ? index.lines[line + 1] : len(index.text)
	if end > index.lines[line] && index.text[end - 1] == '\n' do end -= 1
	if end > index.lines[line] && index.text[end - 1] == '\r' do end -= 1
	return end
}

// The offset of the editor's position. As the protocol says, past the end of a line means its end, and inside a surrogate pair means the start of that character.
@(private = "file")
offset_of_position :: proc(index: ^Text, line, character: int) -> int {
	if line < 0 do return 0
	if line >= len(index.lines) do return len(index.text)
	i := index.lines[line]
	end := line_end_of(index, line)
	units := 0
	for i < end {
		size := 1
		for i + size < end && is_continuation(index.text[i + size]) do size += 1
		width := units_of(index.text[i])
		if units + width > character do break
		units += width
		i += size
	}
	return i
}

@(private = "file")
position_of_offset :: proc(index: ^Text, offset: int) -> (line, character: int) {
	at := clamp(offset, 0, len(index.text))
	line, _ = slice.binary_search(index.lines, at)
	if line == len(index.lines) || index.lines[line] != at do line -= 1
	for i in index.lines[line] ..< min(at, line_end_of(index, line)) {
		if !is_continuation(index.text[i]) do character += units_of(index.text[i])
	}
	return line, character
}

// The offset of a compiler line and column, which count from 1, the column in characters.
@(private = "file")
offset_of_place :: proc(index: ^Text, line, column: int) -> int {
	if line < 1 do return 0
	if line > len(index.compiler_lines) do return len(index.text)
	i := index.compiler_lines[line - 1]
	for _ in 1 ..< max(column, 1) {
		if i >= len(index.text) || index.text[i] == '\n' do break
		i += 1
		for i < len(index.text) && is_continuation(index.text[i]) do i += 1
	}
	return i
}

@(private = "file")
place_of_offset :: proc(index: ^Text, offset: int) -> (line, column: int) {
	at := clamp(offset, 0, len(index.text))
	line, _ = slice.binary_search(index.compiler_lines, at)
	if line == len(index.compiler_lines) || index.compiler_lines[line] != at do line -= 1
	column = 1
	for i in index.compiler_lines[line] ..< at {
		if !is_continuation(index.text[i]) do column += 1
	}
	return line + 1, column
}

// The rest is only for a fork, which has its own copy of everything and a short life, so nothing here is freed.

@(private = "file")
fork_texts: map[string]^Text
@(private = "file")
fork_docs: map[string]^Doc // by whole path, since the editor's URI for a file might go through a link

@(private = "file")
whole_path :: proc(path: string) -> string {
	whole, err := absolute_path(path, context.allocator)
	return err == nil ? whole : path
}

@(private = "file")
answer_and_exit :: proc(job: ^Job, out: posix.FD, parent: posix.pid_t) -> ! {
	when ODIN_OS == .Linux do prctl(PR_SET_PDEATHSIG, c.ulong(posix.Signal.SIGKILL))
	if posix.getppid() != parent do _exit(1)
	for other in server.jobs do if other.pid != 0 do posix.close(other.fd)
	posix.close(server.wake[0])
	posix.close(server.wake[1])
	nothing := posix.open("/dev/null", {})
	posix.dup2(nothing, 0)
	posix.dup2(out, 1) // so nothing the compiler prints can get into the stream to the editor
	plain := posix.sigaction_t{sa_handler = auto_cast posix.SIG_DFL}
	for sig in ([?]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, .SIGCHLD, .SIGPIPE}) do posix.sigaction(sig, &plain, nil)
	posix.alarm(LSP_FORK_SECONDS)
	memory := posix.rlimit{LSP_FORK_MEMORY, LSP_FORK_MEMORY}
	posix.setrlimit(.AS, &memory)

	// One answer and out, so what it allocates is handed out in order and never freed, as in a batch command.
	bump: Bump
	context.allocator = bump_allocator(&bump)
	context.temp_allocator = context.allocator
	machine = true
	for _, doc in server.docs {
		whole := whole_path(doc.path)
		source_overrides[whole] = doc.text
		fork_docs[whole] = doc
	}

	answer := job.kind == .Check ? answer_check(job) : answer_request(job)
	text := strings.concatenate({answer, LSP_DONE})
	sent := 0
	for sent < len(text) {
		left := text[sent:]
		got := posix.write(out, raw_data(left), uint(len(left)))
		if got <= 0 do _exit(1)
		sent += int(got)
	}
	_exit(0)
}

@(private = "file")
uri_of :: proc(path: string) -> string {
	if doc, open := fork_docs[path]; open do return doc.uri
	return uri_text(path)
}

@(private = "file")
text_of :: proc(path: string) -> ^Text {
	whole := whole_path(path)
	if known, seen := fork_texts[whole]; seen do return known
	text: string
	if given, is_given := source_overrides[whole]; is_given {
		text = given
	} else if data, err := os.read_entire_file(whole, context.allocator); err == nil {
		text = string(data)
	}
	made := new(Text)
	made^ = make_text(text)
	fork_texts[whole] = made
	return made
}

@(private = "file")
range_text :: proc(index: ^Text, from, to: int) -> string {
	from_line, from_character := position_of_offset(index, from)
	to_line, to_character := position_of_offset(index, to)
	return fmt.aprintf(`{{"start":{{"line":%d,"character":%d}},"end":{{"line":%d,"character":%d}}}}`, from_line, from_character, to_line, to_character)
}

// The first line is every file with something wrong, and after that come the messages themselves.
@(private = "file")
answer_check :: proc(job: ^Job) -> string {
	Found :: struct {
		path:  string,
		items: [dynamic]string,
	}
	found := make([dynamic]Found)
	file: ^Source_File
	if strings.has_suffix(job.path, ".slop") do file = checked_program_of(job.path)
	// `sloppy lint`'s findings, as warnings, only once there are no errors: half-typed code is full of things not used yet.
	if file != nil && !program_has_errors(file) do lint_program(file)
	add :: proc(found: ^[dynamic]Found, source: ^Source_File, d: Diagnostic) {
		path, item := diagnostic_text(source, d)
		list: ^Found
		for &candidate in found do if candidate.path == path do list = &candidate
		if list == nil {
			append(found, Found{path = path})
			list = &found[len(found) - 1]
		}
		append(&list.items, item)
	}
	if file != nil {
		for source in files_with_errors(file) {
			format_diagnostics(source) // which puts them in order
			for d in source.diagnostics do add(&found, source, d)
		}
		// What `build` can't make yet, as `check` warns of it: a warning, as a lint finding is.
		for said in not_built_found() {
			warning := Diagnostic{pos = said.pos, end = said.end, message = said.message, help = said.help, lint = NOT_BUILT_CODE}
			add(&found, said.file, warning)
		}
	}
	// The file asked about always gets an answer, so its old errors go away.
	own := whole_path(job.path)
	has_own := false
	for f in found do has_own = has_own || f.path == own
	if !has_own do append(&found, Found{path = own})

	head := make([dynamic]string)
	messages := strings.builder_make()
	for f in found {
		if len(f.items) > 0 do append(&head, uri_of(f.path))
		version := ""
		if doc, open := fork_docs[f.path]; open do version = fmt.aprintf(`"version":%d,`, doc.version)
		params := fmt.aprintf(`{{"uri":%s,%s"diagnostics":[%s]}}`, quoted(uri_of(f.path)), version, strings.join(f.items[:], ","))
		strings.write_string(&messages, framed(notification_text("textDocument/publishDiagnostics", params)))
	}
	return fmt.aprintf("%s\n%s", strings.join(head[:], "\t"), strings.to_string(messages))
}

@(private = "file")
diagnostic_text :: proc(source: ^Source_File, d: Diagnostic) -> (path, text: string) {
	path = shown_file(path_key(source, d.pos.offset))
	index := text_of(path)
	start := part_start(source, d.pos.offset)
	from := d.pos.offset - start
	message := d.help != "" ? fmt.aprintf("%s\nhelp: %s", d.message, d.help) : d.message
	code := d.lint != "" ? d.lint : error_code(d.message, d.help)
	coded := code != "" ? fmt.aprintf(`"code":"%s",`, code) : ""
	// The other places it's about, as where a name was first declared.
	related := make([dynamic]string)
	for r in d.related {
		in_file := related_file(source, r)
		at := shown_file(path_key(in_file, r.pos.offset))
		r_from := r.pos.offset - part_start(in_file, r.pos.offset)
		append(&related, fmt.aprintf(`{{"location":{{"uri":%s,"range":%s}},"message":%s}}`, quoted(uri_of(at)), range_text(text_of(at), r_from, r_from + max(r.end - r.pos.offset, 1)), quoted(r.label)))
	}
	also := len(related) > 0 ? fmt.aprintf(`,"relatedInformation":[%s]`, strings.join(related[:], ",")) : ""
	return path, fmt.aprintf(`{{"range":%s,"severity":%d,%s"source":"sloppy","message":%s%s}}`, range_text(index, from, from + max(d.end - d.pos.offset, 1)), d.lint != "" ? 2 : 1, coded, quoted(message), also)
}

@(private = "file")
answer_request :: proc(job: ^Job) -> string {
	index := text_of(job.path)
	offset := offset_of_position(index, job.from_line, job.from)
	line, column := place_of_offset(index, offset)
	place := fmt.aprintf("%s:%d:%d", job.path, line, column)
	result := ""
	refusal := ""
	lines: []string
	switch job.kind {
	case .Check:
	case .Definition:
		lines, _ = query_answer_lines("definition", place)
		result = definition_result(lines)
	case .References:
		lines, _ = query_answer_lines("references", place)
		result = references_result(lines, job.with_declaration)
	case .Hover:
		lines, _ = query_answer_lines("hover", place)
		result = hover_result(lines)
	case .Completion:
		lines, _ = query_answer_lines("complete", place)
		result = completion_result(lines, index, offset)
	case .Symbols:
		lines, _ = query_answer_lines("symbols", job.path)
		result = symbols_result(lines, index)
	case .Tokens:
		result = literal_tokens_result(job.path, index)
	case .Prepare_Rename:
		lines, _ = query_answer_lines("prepare-rename", place)
		result, refusal = prepare_rename_result(lines)
	case .Rename:
		lines, _ = query_answer_lines("rename", place, job.new_name)
		result, refusal = rename_result(lines)
	case .Format:
		result = format_result(job, index)
	case .Code_Action:
		result = code_action_result(job, index, offset)
	}
	return framed(refusal != "" ? error_text(job.id, LSP_REQUEST_FAILED, refusal) : reply_text(job.id, result))
}

// A provider can colour only bytes of a written piece. Collect before lowering
// replaces the literal. Nested literals and generic instances can arrive out
// of order, or more than once.
@(private = "file")
Highlight :: struct {start, end, kind: int}
@(private = "file")
highlight_path: string
@(private = "file")
highlights: [dynamic]Highlight

@(private = "file")
literal_tokens_result :: proc(path: string, index: ^Text) -> string {
	if !strings.has_suffix(path, ".slop") do return `{"data":[]}`
	highlight_path = whole_path(path)
	receive_literal_tokens = proc(file: ^Source_File, expr: ^Expr, encoded: string) {
		if path_key(file, expr.pos.offset) != highlight_path do return
		tokens: [][4]int
		if json.unmarshal(transmute([]u8)encoded, &tokens, .JSON) != nil do return
		base := part_start(file, expr.pos.offset)
		for token in tokens {
			kind := token[3]
			if kind < 0 || kind >= len(TOKEN_KINDS) do continue
			start, end, ok := literal_range(expr, token[0], token[1], token[2])
			if ok do append(&highlights, Highlight{start-base, end-base, kind})
		}
	}
	checked_program_of(path)
	slice.stable_sort_by(highlights[:], proc(a, b: Highlight) -> bool {return a.start < b.start})
	// The wire counts UTF-16 units relative to the previous token's start.
	// Count each gap once even on a long line with many tokens.
	width :: proc(text: string) -> (n: int) {
		for i in 0 ..< len(text) do if !is_continuation(text[i]) do n += units_of(text[i])
		return
	}
	data := make([dynamic]int, 0, 5*len(highlights))
	previous_line, previous_start, past := 0, 0, 0
	for h in highlights {
		if h.start < past || h.end > len(index.text) do continue
		line, _ := slice.binary_search(index.lines, h.start)
		if line == len(index.lines) || index.lines[line] != h.start do line -= 1
		if h.end > line_end_of(index, line) do continue
		from := line == previous_line ? previous_start : index.lines[line]
		append(&data, line-previous_line, width(index.text[from:h.start]), width(index.text[h.start:h.end]), h.kind, 0)
		previous_line, previous_start, past = line, h.start, h.end
	}
	encoded, _ := json.marshal(data[:])
	return fmt.aprintf(`{{"data":%s}}`, string(encoded))
}

// `--machine` fields, before they're joined onto one line.
@(private = "file")
fields_of :: proc(line: string) -> []string {
	fields := strings.split(line, "\t")
	for &f in fields {
		if strings.index_byte(f, '\\') < 0 do continue
		b := strings.builder_make()
		for i := 0; i < len(f); i += 1 {
			if f[i] != '\\' || i + 1 == len(f) {
				strings.write_byte(&b, f[i])
				continue
			}
			i += 1
			switch f[i] {
			case 't': strings.write_byte(&b, '\t')
			case 'n': strings.write_byte(&b, '\n')
			case 'r': strings.write_byte(&b, '\r')
			case: strings.write_byte(&b, f[i])
			}
		}
		f = strings.to_string(b)
	}
	return fields
}

@(private = "file")
number :: proc(text: string) -> int {
	n, _ := strconv.parse_int(text, 10)
	return n
}

// The range of `path, line, column, length`, as in a whole answer.
@(private = "file")
place_range :: proc(fields: []string) -> string {
	index := text_of(fields[0])
	from := offset_of_place(index, number(fields[1]), number(fields[2]))
	return range_text(index, from, from + number(fields[3]))
}

@(private = "file")
definition_result :: proc(lines: []string) -> string {
	locations := make([dynamic]string)
	for line in lines {
		fields := fields_of(line)
		if (fields[0] == "definition" || fields[0] == "c") && len(fields) >= 5 {
			append(&locations, fmt.aprintf(`{{"uri":%s,"range":%s}}`, quoted(uri_of(whole_path(fields[1]))), place_range(fields[1:])))
		}
	}
	if len(locations) == 0 do return "null"
	return fmt.aprintf("[%s]", strings.join(locations[:], ","))
}

@(private = "file")
references_result :: proc(lines: []string, with_declaration: bool) -> string {
	locations := make([dynamic]string)
	for line in lines {
		fields := fields_of(line)
		if fields[0] != "reference" || len(fields) < 6 do continue
		if fields[5] == "definition" && !with_declaration do continue
		append(&locations, fmt.aprintf(`{{"uri":%s,"range":%s}}`, quoted(uri_of(whole_path(fields[1]))), place_range(fields[1:])))
	}
	return fmt.aprintf("[%s]", strings.join(locations[:], ","))
}

@(private = "file")
hover_result :: proc(lines: []string) -> string {
	if len(lines) == 0 do return "null"
	fields := fields_of(lines[0])
	if fields[0] != "hover" || len(fields) < 5 do return "null"
	text := fmt.aprintf("```sloppy\n%s\n```", fields[3])
	if fields[4] != "" do text = fmt.aprintf("%s\n\n%s", text, fields[4])
	return fmt.aprintf(`{{"contents":{{"kind":"markdown","value":%s}}}}`, quoted(text))
}

// The editor puts each in place of the word being typed, and narrows the list as more is typed. `sortText` keeps them in the order they came in, since an editor
// would otherwise sort them by name. A long list leaves out each one's comment: nobody reads them there, and they're most of its size.
@(private = "file")
completion_result :: proc(lines: []string, index: ^Text, offset: int) -> string {
	// A package's path has a `/` in it, as `std/http`, which an editor doesn't count as part of a word, so it's given the whole path being typed to replace.
	path_from, path_to := offset, offset
	text := index.text
	for path_from > 0 && (is_word_char(text[path_from - 1]) || text[path_from - 1] == '/') do path_from -= 1
	for path_to < len(text) && (is_word_char(text[path_to]) || text[path_to] == '/') do path_to += 1
	line_start := path_from
	for line_start > 0 && text[line_start - 1] != '\n' do line_start -= 1
	in_import := strings.has_prefix(strings.trim_left(text[line_start:path_from], " \t"), "import ")
	kind_of :: proc(kind: string) -> int {
		switch kind {
		case "method": return 2
		case "function": return 3
		case "field": return 5
		case "local": return 6
		case "package": return 9
		case "keyword": return 14
		case "variant": return 20
		case "constant": return 21
		case "type": return 22
		case "type-parameter": return 25
		}
		return 1
	}
	b := strings.builder_make()
	strings.write_string(&b, "[")
	count := 0
	for line in lines {
		fields := fields_of(line)
		if fields[0] != "complete" || len(fields) < 5 do continue
		if count > 0 do strings.write_string(&b, ",")
		fmt.sbprintf(&b, `{{"label":%s,"kind":%d,"sortText":"%05d"`, quoted(fields[2]), kind_of(fields[1]), count)
		if fields[3] != "" do fmt.sbprintf(&b, `,"detail":%s`, quoted(fields[3]))
		if fields[4] != "" && len(lines) <= 200 do fmt.sbprintf(&b, `,"documentation":%s`, quoted(fields[4]))
		if in_import && fields[1] == "package" do fmt.sbprintf(&b, `,"filterText":%s,"textEdit":{{"range":%s,"newText":%s}}`, quoted(fields[2]), range_text(index, path_from, path_to), quoted(fields[2]))
		strings.write_string(&b, "}")
		count += 1
	}
	strings.write_string(&b, "]")
	return strings.to_string(b)
}

@(private = "file")
symbols_result :: proc(lines: []string, index: ^Text) -> string {
	Row :: struct {
		kind:     int,
		name:     string,
		from, to: int,
		depth:    int,
	}
	rows := make([dynamic]Row)
	for line in lines {
		fields := fields_of(line)
		if fields[0] != "symbol" || len(fields) < 7 do continue
		kind := 13 // a variable, for anything that doesn't say
		switch fields[1] {
		case "type": kind = 5
		case "field": kind = 8
		case "variant": kind = 22
		case "interface": kind = 11
		case "method": kind = 6
		case "function", "component", "test": kind = 12
		case "constant": kind = 14
		case "schema": kind = 3
		}
		from := offset_of_place(index, number(fields[3]), number(fields[4]))
		append(&rows, Row{kind, fields[2], from, from + number(fields[5]), number(fields[6])})
	}
	// As one tree, where each symbol's range covers its children, which is how an outline knows what the cursor is in.
	write :: proc(b: ^strings.Builder, rows: []Row, at: ^int, depth: int, index: ^Text) {
		first := true
		for at^ < len(rows) && rows[at^].depth >= depth {
			row := rows[at^]
			at^ += 1
			if !first do strings.write_byte(b, ',')
			first = false
			inner := strings.builder_make()
			end := row.to
			inside := at^
			write(&inner, rows, at, row.depth + 1, index)
			for r in rows[inside:at^] do end = max(end, r.to)
			fmt.sbprintf(b, `{{"name":%s,"kind":%d,"range":%s,"selectionRange":%s,"children":[%s]}}`, quoted(row.name), row.kind, range_text(index, row.from, end), range_text(index, row.from, row.to), strings.to_string(inner))
		}
	}
	b := strings.builder_make()
	strings.write_byte(&b, '[')
	at := 0
	write(&b, rows[:], &at, 0, index)
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

@(private = "file")
prepare_rename_result :: proc(lines: []string) -> (result, refusal: string) {
	if len(lines) == 0 do return "null", ""
	fields := fields_of(lines[0])
	if fields[0] == "refused" && len(fields) >= 3 do return "", refusal_text(fields)
	if fields[0] != "prepare-rename" || len(fields) < 6 do return "null", ""
	return fmt.aprintf(`{{"range":%s,"placeholder":%s}}`, place_range(fields[1:]), quoted(fields[5])), ""
}

@(private = "file")
refusal_text :: proc(fields: []string) -> string {
	return fields[2] != "" ? fmt.aprintf("%s. %s", fields[1], fields[2]) : fields[1]
}

@(private = "file")
rename_result :: proc(lines: []string) -> (result, refusal: string) {
	Change :: struct {
		uri:   string,
		edits: [dynamic]string,
	}
	changes := make([dynamic]Change)
	for line in lines {
		fields := fields_of(line)
		if fields[0] == "refused" && len(fields) >= 3 do return "", refusal_text(fields)
		if fields[0] != "edit" || len(fields) < 6 do continue
		uri := uri_of(whole_path(fields[1]))
		change: ^Change
		for &candidate in changes do if candidate.uri == uri do change = &candidate
		if change == nil {
			append(&changes, Change{uri = uri})
			change = &changes[len(changes) - 1]
		}
		append(&change.edits, fmt.aprintf(`{{"range":%s,"newText":%s}}`, place_range(fields[1:]), quoted(fields[5])))
	}
	parts := make([dynamic]string)
	for change in changes do append(&parts, fmt.aprintf(`%s:[%s]`, quoted(change.uri), strings.join(change.edits[:], ",")))
	return fmt.aprintf(`{{"changes":{{%s}}}}`, strings.join(parts[:], ",")), ""
}

// One style with no options, so the editor's tab settings are ignored. A file with a syntax error is left as it is; its diagnostics already say why.
@(private = "file")
format_result :: proc(job: ^Job, index: ^Text) -> string {
	file := new(Source_File)
	file.path = job.path
	file.text = index.text
	out, ok := format_file(file)
	if !ok do return "null"
	if out == index.text do return "[]"
	return fmt.aprintf(`[{{"range":%s,"newText":%s}}]`, range_text(index, 0, len(index.text)), quoted(out))
}

// What `sloppy fix` would do, one action at a time. It's worked out again rather than remembered, since the last check might be of an older version of the file.
@(private = "file")
code_action_result :: proc(job: ^Job, index: ^Text, from: int) -> string {
	to := max(from, offset_of_position(index, job.to_line, job.to))
	actions := make([dynamic]string)
	// A rename is offered with a name in mind, and worked out after the checked program has been looked at, since working it out checks programs of its own.
	Rename :: struct {
		place, name, item: string,
	}
	renames := make([dynamic]Rename)
	file := checked_program_of(job.path)
	if file != nil && !program_has_errors(file) do lint_program(file)
	if file != nil {
		wanted := whole_path(job.path)
		for source in files_with_errors(file) {
			format_diagnostics(source)
			for d in source.diagnostics {
				if !d.fix.has && !d.rename.has do continue
				path, item := diagnostic_text(source, d)
				if path != wanted do continue
				start := part_start(source, d.pos.offset)
				d_from, d_to := d.pos.offset - start, d.end - start
				if d_to < from || d_from > to do continue
				if d.rename.has {
					line, column := place_of_offset(index, d.rename.from - start)
					append(&renames, Rename{fmt.aprintf("%s:%d:%d", job.path, line, column), d.rename.text, item})
					continue
				}
				edit := fmt.aprintf(`{{"range":%s,"newText":%s}}`, range_text(index, d.fix.from - start, d.fix.to - start), quoted(d.fix.text))
				title := d.help != "" ? d.help : d.message
				append(&actions, fmt.aprintf(`{{"title":%s,"kind":"quickfix","isPreferred":true,"diagnostics":[%s],"edit":{{"changes":{{%s:[%s]}}}}}}`, quoted(title), item, quoted(job.uri), edit))
			}
		}
	}
	for r in renames {
		lines, _ := query_answer_lines("rename", r.place, r.name)
		edit, refusal := rename_result(lines)
		if refusal != "" do continue
		title := fmt.aprintf("Rename to `%s` in %s", r.name, job.path[strings.last_index_byte(job.path, '/') + 1:])
		append(&actions, fmt.aprintf(`{{"title":%s,"kind":"quickfix","diagnostics":[%s],"edit":%s}}`, quoted(title), r.item, edit))
	}
	return fmt.aprintf("[%s]", strings.join(actions[:], ","))
}
