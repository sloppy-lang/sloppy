#+build wasi
package sloppy

import "core:os"

// Calls from the rest of the compiler that mean nothing in WebAssembly, where there's no other program to start, no signal to stop on, no watcher to
// tell what was read and nothing that prunes a cache. processes.odin, watch.odin and cache.odin have the real ones.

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

// Nothing here can run a program, so whatever runs this is left a rule's questions to answer: see `rule_asks.odin`.
CAN_START_PROGRAMS :: false

Input_Kind :: enum {
	File,
	Dir,
	Tree,
	Matches,
}

note_input :: proc(kind: Input_Kind, path: string) -> (first_time: bool) {return false}
note_told_inputs :: proc(told: string, listed := true) {}
read_identity :: proc(path: string) -> string {return "-"}
read_link :: proc(path: string) -> (to: string, is_link: bool) {return "", false}
hold_cache_dir :: proc(dir: string) -> os.Error {return nil}
