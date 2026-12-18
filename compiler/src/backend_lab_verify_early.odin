package sloppy

import "core:slice"
import "core:strings"
import "core:thread"

// A strict build's bodies are verified on threads while resolution runs on the main one, which leaves them as they are: it only names
// what each call reaches (a call's symbol and instance), and body verification reads neither. Only a clean answer is used. Then
// lab_verify still checks the literals, the definitions and the call and getter tables in order, and skips the bodies; with any
// mistake, or anything else in the way, the writer verifies everything itself, so what's said is always the same.
Lab_Early_Verify :: struct {
	jobs:  [LAB_PARTS]Lab_Early_Job,
	count: int, // threads started; none when it isn't worth it or a body is out of bounds
	data:  []Lab_Data, // as the pass left it: resolution can add to the program's and move them
	done:  bool,
	clean: bool,
}

@(private = "file")
Lab_Early_Job :: struct {
	module:                Lab_Module,
	workspace, live_words: int,
	arena:                 Bump,
	worker:                ^thread.Thread,
	err:                   string,
}

// Starts verifying `module`'s bodies, unless there are too few to split, as lab_write would, or one is out of the bounds lab_verify
// checks before any body.
lab_verify_early_start :: proc(e: ^Lab_Early_Verify, module: Lab_Module) {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		buf: [LAB_PARTS - 1]int
		cuts := lab_cuts(module.functions, buf[:])
		if len(cuts) == 0 do return
		workspace, live_words: [LAB_PARTS]int
		side := 0
		for &f, i in module.functions {
			if len(f.code) == 0 || len(f.code) + len(f.params) > LAB_VERIFY_LIMIT || strings.index_byte(f.file, 0) >= 0 do return
			rows := 2
			for &op in f.code do if op.target != 0 do rows += 1
			rows = min(rows, len(f.code) + 1)
			for side < len(cuts) && i >= cuts[side] do side += 1
			workspace[side] = max(workspace[side], len(f.code) * rows)
			live_words[side] = max(live_words[side], lab_live_words(len(f.code)) * rows)
		}
		total, most := 0, 0
		for n in workspace do total, most = total + n, max(most, n)
		if total - most > 4_000_000 do return
		e.data = slice.clone(module.data)
		for &job, i in e.jobs[:len(cuts) + 1] {
			job.module, job.workspace, job.live_words = module, workspace[i], live_words[i]
			job.module.functions = lab_part(module.functions, cuts, i)
			job.module.data = e.data
			job.worker = thread.create_and_start_with_poly_data(&job, proc(job: ^Lab_Early_Job) {
				context.allocator = bump_allocator(&job.arena)
				context.temp_allocator = context.allocator
				job.err = lab_verify_range(job.module, job.workspace, job.live_words, identity = false)
			})
			e.count += 1
		}
	}
}

// Waits for the threads, once. Whether every body was verified and none had a mistake.
lab_verify_early_end :: proc(e: ^Lab_Early_Verify) -> bool {
	if e == nil || e.count == 0 do return false
	if !e.done {
		e.done, e.clean = true, true
		for &job in e.jobs[:e.count] {
			thread.join(job.worker)
			thread.destroy(job.worker)
			e.clean = e.clean && job.err == ""
		}
	}
	return e.clean
}
