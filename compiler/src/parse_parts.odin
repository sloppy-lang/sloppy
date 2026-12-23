package sloppy

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"

// A package of many files is most of what there is to parse, and each is read alone, so a big one's are read on several threads. Each file
// has a tree of its own, which `join_tree` puts after those before it as if one parser had read them all, and what's wrong in it, which is said in the
// same order. Where one file's tree depends on another's, what they read is dropped and the files are read in turn.

PARSE_WORKERS :: 8
parse_parts_from := 256 * 1024 // bytes: below this, starting threads takes about what it saves. A test makes it less

@(private = "file")
Part_Job :: struct {
	file:   Source_File, // a copy, so what one reports or notes isn't seen by another
	ast:    File_AST,
}

@(private = "file")
Parse_Worker :: struct {
	arena:  Bump, // holds its trees, so it lasts as long as they do
	thread: ^thread.Thread,
	jobs:   []Part_Job,
	next:   ^int,
}

// Nothing if the files are to be read in turn, and then `file` is as it was.
parse_parts :: proc(file: ^Source_File) -> ^File_AST {
	when ODIN_OS == .WASI do return nil
	if len(file.parts) < 2 || len(file.text) < parse_parts_from || context.allocator.procedure != bump_allocator(nil).procedure do return nil
	if len(file.diagnostics) > 0 || file.gave_up || len(file.samples) > 0 do return nil
	count := min(PARSE_WORKERS, os.get_processor_core_count(), len(file.parts))
	if count < 2 do return nil

	jobs := make([]Part_Job, len(file.parts))
	for &job in jobs {
		job.file = file^
		job.file.diagnostics, job.file.samples = nil, nil
	}
	next := 0
	read :: proc(w: ^Parse_Worker) {
		context.allocator = bump_allocator(&w.arena)
		context.temp_allocator = context.allocator
		scratch := make([dynamic]Token, runtime.default_allocator()) // as in `parse_file`
		defer delete(scratch)
		for {
			i := sync.atomic_add(w.next, 1)
			if i >= len(w.jobs) do return
			job := &w.jobs[i]
			if !job.file.parts[i].not_sloppy do parse_part(&job.file, job.file.parts[i], &job.ast, &scratch)
		}
	}
	workers := make([]Parse_Worker, count)
	for &w, i in workers {
		w.jobs, w.next = jobs, &next
		if i > 0 do w.thread = start_thread(&w, read)
	}
	read(&workers[0])
	for &w in workers[1:] {
		thread.join(w.thread)
		thread.destroy(w.thread)
	}

	with_steps := 0
	for &job in jobs {
		if job.file.gave_up do return nil // and then nothing's said of the files after it
		if len(job.ast.steps) > 0 do with_steps += 1
	}
	if with_steps > 1 do return nil // a step's name counts those before it with the same sentence
	ast := new(File_AST)
	for &job in jobs {
		append(&file.diagnostics, ..job.file.diagnostics[:])
		append(&file.samples, ..job.file.samples[:])
		join_tree(ast, &job.ast, file)
	}
	return ast
}

@(private = "file")
join_tree :: proc(ast, part: ^File_AST, file: ^Source_File) {
	append(&ast.imports, ..part.imports[:])
	append(&ast.types, ..part.types[:])
	append(&ast.interfaces, ..part.interfaces[:])
	append(&ast.fns, ..part.fns[:])
	append(&ast.tests, ..part.tests[:])
	append(&ast.steps, ..part.steps[:])
	append(&ast.consts, ..part.consts[:])
	for header in part.includes do add_once(&ast.includes, header)
	links: for link in part.links {
		for other in ast.links do if other.path == link.path && slice.equal(other.defines, link.defines) do continue links
		append(&ast.links, link)
	}
	// A query's number counts the package's queries, and its function is named for it.
	before := len(ast.sql.queries)
	if before > 0 do for q in part.sql.queries {
		q.id += before
		call := &q.call.v.(Call)
		call.callee.v = Ident{fmt.aprintf("$sql_%d", q.id)}
	}
	append(&ast.sql.queries, ..part.sql.queries[:])
	append(&ast.sql.schemas, ..part.sql.schemas[:])
	append(&ast.sql.bindings, ..part.sql.bindings[:])
	for name in part.sql.names do name.file = file
	append(&ast.sql.names, ..part.sql.names[:])
}
