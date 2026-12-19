#+build !wasi
package sloppy

import "core:os"
import "core:strconv"
import "core:sync"
import "core:thread"

@(private = "file")
Lab_IR_Worker :: struct {
	p:       ^Lab_IR_Program,
	jobs:    []Lab_IR_Job,
	bodies:  ^map[string]^Lab_Function,
	made:    ^map[string]bool,
	next:    ^int,
	using lab: Lab_Worker, // its arena; it lowers no function, so it keeps the `gf` it's started with
	worker:  ^thread.Thread,
}

LAB_IR_HELPER_CHUNK :: 16

// Builds the helpers of named calls, in order: see lab_ir_resolve.
lab_ir_helpers :: proc(p: ^Lab_IR_Program, jobs: []Lab_IR_Job, bodies: ^map[string]^Lab_Function, made: ^map[string]bool,
                       entries: ^[dynamic]Lab_Function, parts: ^[dynamic][]Lab_Function, writer: ^Lab_Writing) -> string {
	threads := min(os.get_processor_core_count() - 1, 7, len(jobs) / 256)
	// SLOPPY_LAB_HELPER_THREADS=N builds on N threads however few helpers there are, to measure it or to test it on small programs.
	if n, ok := strconv.parse_int(os.get_env("SLOPPY_LAB_HELPER_THREADS", context.temp_allocator)); ok do threads = min(n, len(jobs))
	// Off the main thread, a literal that isn't there yet is the first one for now: see lab_data_id.
	if len(p.gen.lab_data) == 0 do threads = 0
	if threads <= 0 {
		p.helpers = {len(jobs), 0, 0}
		for &j in jobs {
			if why := lab_ir_helper(p, &j, bodies^, made, entries); why != "" do return why
		}
		return ""
	}
	next := 0
	workers := make([]Lab_IR_Worker, threads, context.temp_allocator)
	run :: proc(w: ^Lab_IR_Worker) {
		context = lab_worker_context(&w.lab)
		for {
			from := sync.atomic_add(w.next, LAB_IR_HELPER_CHUNK)
			if from >= len(w.jobs) do break
			for &j in w.jobs[from:min(from + LAB_IR_HELPER_CHUNK, len(w.jobs))] {
				if j.serial do continue
				context.user_ptr = &j.spec
				j.err = lab_ir_helper(w.p, &j, w.bodies^, nil, &j.made)
				j.ran = true
			}
		}
	}
	for &w in workers {
		w = {p = p, jobs = jobs, bodies = bodies, made = made, next = &next}
		w.worker = start_thread(&w, run)
	}
	for &w in workers {
		thread.join(w.worker)
		thread.destroy(w.worker)
	}
	// What's built from here on is on this thread, after what's been read from the bodies' code is all read: the writer can pack it.
	for &j in jobs do if !j.ran || j.spec.tainted do lab_ir_job_placed(&j)
	if writer != nil && writer.worker != nil do sync.one_shot_event_signal(&writer.ready)
	p.helpers = {len(jobs), 0, 0}
	for &j in jobs {
		if j.ran do p.helpers[1] += 1
		if j.ran && j.spec.tainted do p.helpers[2] += 1
		if !j.ran || j.spec.tainted {
			if why := lab_ir_helper(p, &j, bodies^, made, entries); why != "" do return why
			continue
		}
		if j.err != "" do return j.err
		if parts != nil do append(parts, j.made[:])
		else do append(entries, ..j.made[:])
		append(&p.traces, ..j.spec.traces[:])
		append(&p.shares, ..j.spec.shares[:])
		append(&p.const_data, ..j.spec.const_data[:])
	}
	return ""
}
