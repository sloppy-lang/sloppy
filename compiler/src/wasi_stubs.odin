#+build wasi
package sloppy

// Calls from the rest of the compiler that mean nothing in WebAssembly, where there's no other program to start, no signal to stop on and no watcher
// to tell what was read. processes.odin and watch.odin have the real ones.

Child_Run :: struct {
	code:       int,
	cant_start: string,
	timed_out:  bool,
	stdout:     []u8,
	stderr:     []u8,
}

@(private = "file")
NO_PROCESSES :: "WebAssembly can't start other programs"

run_child :: proc(command: []string, capture := false, timeout_seconds := 0, stdin := "") -> (run: Child_Run) {
	return Child_Run{cant_start = NO_PROCESSES}
}

run_children :: proc(commands: [][]string, capture := false, timeout_seconds := 0, at_most := 0, on_stdout: proc(data: []u8) = nil) -> []Child_Run {
	runs := make([]Child_Run, len(commands))
	for &run in runs do run.cant_start = NO_PROCESSES
	return runs
}

exit_if_told_to_stop :: proc() {}

// `sloppy loops` runs the C compiler, so it's never asked for here: see loops.odin.
loop_remarks: string

// Nothing here can run a program, so whatever runs this is left a rule's questions to answer: see `rule_asks.odin`.
CAN_START_PROGRAMS :: false

answer_rules_by_running :: proc(path, c_source: string, requests: []string) -> (answers: []Rule_Answer, ok: bool) {return nil, false}

Input_Kind :: enum {
	File,
	Dir,
	Tree,
	Matches,
}

watch_inputs_fd := -1

note_input :: proc(kind: Input_Kind, path: string) -> (first_time: bool) {return false}
read_identity :: proc(path: string) -> string {return "-"}
read_link :: proc(path: string) -> (to: string, is_link: bool) {return "", false}

saved_file_open :: proc(path: string) -> []u8 {return nil}
saved_file_add :: proc(path: string, size: int, was, head: []u8, pieces: ..[]u8) -> bool {return false}

// No fork for a speculative pass. Generate each pass in turn.
passes_path :: ""
passes_ahead :: proc() -> bool {return false}
kept_ahead :: proc(f: ^Fn_Info, key: string) {}
generate_ahead :: proc(file: ^Source_File) -> (text: string, tasks, ok: bool) {return}
remember_passes :: proc(tasks: bool) {}
