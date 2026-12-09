package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `sloppy fix`, and what `--machine` tells an editor: each error's code, and what would fix it.

// A short code for an error, so a tool can tell errors apart without reading the message. Not every error has one: only the common ones do.
// What its help says tells apart a name that only an import is missing for.
error_code :: proc(message: string, help := "") -> string {
	starts :: strings.has_prefix
	has :: strings.contains
	switch {
	case (starts(message, "there's nothing called") || starts(message, "there's no type called")) && (has(help, "which this file doesn't import") || has(help, "doesn't list it") || has(help, "to use it on its own")): return "missing-import"
	case starts(message, "there's nothing called"): return "unknown-name"
	case starts(message, "there's no type called"): return "unknown-type"
	case has(message, "has no field or method called"), has(message, "has no variant or function called"), has(message, "has nothing public called"), has(message, "has no field called"), has(message, "has no variant called"): return "unknown-member"
	case starts(message, "there's no package called"): return "unknown-package"
	case has(message, "is declared here and in"): return "name-clash"
	case has(message, "so it has to be `pub`"): return "needs-pub"
	// `e.message()` where `message` is a field, as it is of an `Error`: `sloppy fix --only field-call` takes off the parentheses, and nothing else.
	case has(message, "is a field, so it has no parentheses"): return "field-call"
	case starts(message, "Sloppy has no"), has(message, "isn't written"), has(message, "doesn't go after a value"), has(message, "has no parentheses"), has(message, "has to be called"), has(message, "goes after"), has(message, "doesn't start with"), has(message, "written with"), has(message, "starts with the package"), has(message, "arrow is"): return "other-language"
	case has(message, "is never used"): return "unused-name"
	case has(message, "and nothing uses it"), has(message, "doesn't change what it's called on"): return "dropped-value"
	case has(message, "might be empty"): return "optional-not-handled"
	case has(message, "which might be an error"), has(message, "so it might have failed"): return "result-not-handled"
	case has(message, "expected `") && has(message, "but this is"), has(message, "needs both sides to match"), has(message, "needs numbers"), has(message, "can't be compared"): return "wrong-type"
	case has(message, "only declares"): return "undeclared-error"
	case has(message, "needs an explicit return type"): return "needs-return-type"
	case has(message, "without returning"), has(message, "needs a `return`"), has(message, "so it has to end with"): return "missing-return"
	case has(message, "doesn't handle"): return "match-not-exhaustive"
	case has(message, "can't be reassigned"), has(message, "can't change"): return "cant-change"
	case has(message, "captures"): return "captures-what-changes"
	case has(message, "needs a value for"), has(message, "argument"), has(message, "is passed by name"): return "wrong-arguments"
	case starts(message, "expected "): return "syntax"
	}
	return ""
}

// `from:to:text`, in bytes from the start of its file, or "".
machine_fix :: proc(source: ^Source_File, d: Diagnostic) -> string {
	// One that has to change other places with it is `sloppy fix`'s, as an editor applying this one alone would break them.
	if !d.fix.has || len(d.also) > 0 do return ""
	start := part_start(source, d.fix.from)
	return fmt.tprintf("%d:%d:%s", d.fix.from - start, d.fix.to - start, d.fix.text)
}

@(private = "file")
part_start :: proc(file: ^Source_File, offset: int) -> int {
	start := 0
	for part in file.parts {
		if part.start > offset do break
		start = part.start
	}
	return start
}

// Each file's text with every fix that doesn't overlap another. Files inside the compiler are never changed.
@(private = "file")
fixed_texts :: proc(file: ^Source_File) -> (texts: map[string]string, count: int) {
	texts = make(map[string]string)
	for source in files_with_errors(file) {
		for part in parts_of(source) {
			if strings.has_prefix(part.path, "<") do continue
			// What a scenario's test is made of is placed in its `.feature` file, mostly on whole lines and cells, where a fix's span isn't the code's.
			if part.not_sloppy do continue
			fixes := make([dynamic]Fix, context.temp_allocator)
			for d in source.diagnostics {
				if fix_only != "" && error_code(d.message, d.help) != fix_only do continue
				if d.fix.has && d.fix.from >= part.start && d.fix.to <= part.end && path_at(source, d.fix.from) == part.path do append(&fixes, d.fix)
				// What has to change with it, in this file or another of the package's, each applied in its own file.
				if d.fix.has do for also in d.also {
					if also.from >= part.start && also.to <= part.end && path_at(source, also.from) == part.path do append(&fixes, also)
				}
			}
			if len(fixes) == 0 do continue
			// At one place, what adds to the line goes before what starts a new one, so `import std/io` gets its ` { stdout }` before the
			// next import's line is put after it.
			slice.stable_sort_by(fixes[:], proc(a, b: Fix) -> bool {
				if a.from != b.from do return a.from < b.from
				return !strings.has_prefix(a.text, "\n") && strings.has_prefix(b.text, "\n")
			})
			b := strings.builder_make()
			at := part.start
			last: Fix
			for f in fixes {
				// Several errors can share one fix, as each use of a `var` that's narrower than it was does.
				if f.from < at || (last.has && f == last) do continue
				last = f
				strings.write_string(&b, source.text[at:f.from])
				strings.write_string(&b, f.text)
				at = f.to
				count += 1
			}
			strings.write_string(&b, source.text[at:part.end])
			texts[part.path] = strings.to_string(b)
		}
	}
	return texts, count
}

@(private = "file")
error_count :: proc(file: ^Source_File) -> int {
	total := 0
	for source in files_with_errors(file) do total += len(source.diagnostics)
	return total
}

// `--only CODE`: fix only errors with that code, as `--machine` gives it, for a program whose other mistakes are on purpose.
fix_only: string

// Applies every fix that has one answer, until nothing certain is left, and reports what remains. A round that doesn't leave fewer errors is undone.
// With no path, it fixes every package of the surrounding project, one after another, since each can change files another reads.
// Every code `error_code` gives, for `fix --only` to check what it's asked for against.
ERROR_CODES :: []string{"unknown-name", "unknown-type", "unknown-member", "unknown-package", "name-clash", "other-language", "unused-name", "dropped-value", "optional-not-handled", "result-not-handled", "wrong-type", "undeclared-error", "needs-return-type", "missing-return", "match-not-exhaustive", "cant-change", "captures-what-changes", "wrong-arguments", "syntax", "path", "dot-number", "missing-import", "needs-pub", "field-call"}

run_fix :: proc(args: []string) -> int {
	args := args
	if len(args) >= 1 && args[0] == "--only" {
		if len(args) < 2 || !slice.contains(ERROR_CODES, args[1]) {
			if len(args) >= 2 do fmt.eprintfln("sloppy: no error has the code `%s`.", args[1])
			fmt.eprintfln("`--only` takes one of `%s`.", strings.join(ERROR_CODES, "`, `", context.temp_allocator))
			return 2
		}
		fix_only = args[1]
		args = args[2:]
	}
	// What `fix_project` gives each package, which is that package alone even when it's the project's root.
	part := len(args) >= 1 && args[0] == "--part"
	if part do args = args[1:]
	if len(args) == 0 do return fix_project(".")
	if len(args) != 1 || strings.has_prefix(args[0], "-") {
		fmt.eprintln("usage: sloppy fix [--only CODE] [PATH]")
		return 2
	}
	path := args[0]
	// The project's own directory is the whole project, as no path is, and not only the package of the files beside its `sloppy.scoop`.
	if !part && path_is_dir(path) {
		whole, err := absolute_path(path, context.temp_allocator)
		if err == nil && find_project_root(path) == whole do return fix_project(path)
	}
	applied := 0
	for _ in 0 ..< 32 {
		file := load_file(path)
		check_program(file)
		// What only shows where a template is made for a type, once nothing else is wrong. Few of those have a fix, as most depend on the type.
		if !program_has_errors(file) do check_generated_code(file)
		before := error_count(file)
		texts, count := fixed_texts(file)
		if count == 0 do break
		originals := make(map[string]string)
		for changed, text in texts {
			originals[changed] = read_source(changed)
			write_fixed(changed, text)
		}
		again := load_file(path)
		check_program(again)
		if !program_has_errors(again) do check_generated_code(again)
		after := error_count(again)
		if after >= before {
			for changed, text in originals do write_fixed(changed, text)
			break
		}
		// No more than what's gone, as a fix can also make or uncover an error.
		applied += min(count, before - after)
	}
	if applied > 0 do fmt.printfln("fixed %d error%s", applied, applied == 1 ? "" : "s")
	file := load_file(path)
	check_program(file)
	run_pending_rules(file)
	if !program_has_errors(file) do check_generated_code(file)
	if !program_has_errors(file) {
		if applied == 0 do fmt.println("nothing to fix")
		return 0
	}
	count := 0
	for source in files_with_errors(file) {
		fmt.eprint(format_diagnostics(source))
		count += shown_count(source)
	}
	fmt.eprintfln("%d error%s left", count, count == 1 ? "" : "s")
	return 1
}

// Each package in its own process, as `sloppy lint` does; only packages with something to report are named. A package's tests are only
// checked with it, so this moves a whole project, tests and all, where fixing from its entry point wouldn't.
@(private = "file")
fix_project :: proc(from: string) -> int {
	root := find_project_root(from)
	if root == "" {
		fmt.eprintln("sloppy: there's no `sloppy.scoop` here or above, so say what to fix: `sloppy fix FILE`, or a directory that's a package.")
		return 2
	}
	code := 0
	said := false
	for target in project_package_paths(root) {
		exit_if_told_to_stop()
		command := fix_only != "" ? []string{os.args[0], "fix", "--only", fix_only, "--part", shown_path(target)} : []string{os.args[0], "fix", "--part", shown_path(target)}
		runs := run_children({command}, capture = true)
		run := runs[0]
		if run.cant_start != "" {
			fmt.eprintfln("sloppy: can't run %s: %s", os.args[0], run.cant_start)
			return 1
		}
		out := strings.trim_space(string(run.stdout))
		if run.code != 0 do code = 1
		if out == "nothing to fix" && len(run.stderr) == 0 do continue
		fmt.printfln("%s:", shown_path(target))
		if out != "" do fmt.println(out)
		fmt.eprint(string(run.stderr))
		said = true
	}
	if !said do fmt.println("nothing to fix")
	return code
}

@(private = "file")
write_fixed :: proc(path, text: string) {
	info, stat_err := os.stat(path, context.allocator)
	write_atomic(path, text)
	if stat_err == nil do _ = os.chmod(path, info.mode)
}

