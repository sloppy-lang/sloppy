#+build !wasi
package sloppy

// What a test reads of a checked program in place of its C, where it can't be built as a user's is, as the test gives the compiler libraries or a
// prelude of its own: what a strict build lowers it to, as text.

import "core:os"
import "core:strings"
import "core:testing"

// Lowers a checked program as a strict build does, and gives every function it reaches and its data. Not `ok` where that can't be: `why` says, and what a
// build would say of the program is with its files. Where in the source each part came from is left out, and names that end in a number or a hash are
// numbered as they come, as both follow the place of things: two programs that do the same in the same order have the same text. With `library_errors`, a
// mistake in a library is let through, for a test that cuts something out of the prelude which a library the program doesn't reach has a use for.
lowered :: proc(file: ^Source_File, library_errors := false) -> (text: string, tasks: bool, why: string) {
	strict := ir_only_build
	ir_only_build = true
	defer ir_only_build = strict
	// From where a build's passes start: the marks its walk came to.
	walk_concrete(file)
	p: Lab_IR_Program
	start := Lab_IR_Start{walked = true}
	why = lab_ir_program(file, &p, nil, &start)
	defer if p.gen != nil do p.gen^ = {}
	say_gen_errors()
	if len(file.diagnostics) > 0 || !library_errors && program_has_errors(file) {
		said := make([dynamic]string)
		for source in files_with_errors(file) do append(&said, format_diagnostics(source))
		why = strings.concatenate(said[:])
	}
	if why != "" do return
	for &f in p.module.functions {
		f.line = 0
		for &op in f.code do op.line = 0
		// A debugger's name for it, which is what the source calls it.
		f.file = f.display
	}
	return lowered_names(lab_json(p.module)), p.module.tasks, ""
}

// The text with each name that ends in a number or a hash numbered in the order they first come.
@(private = "file")
lowered_names :: proc(text: string) -> string {
	is_word :: proc(c: u8) -> bool {return c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'}
	numbered := make(map[string]int)
	b := strings.builder_make()
	for i := 0; i < len(text); {
		if !is_word(text[i]) {
			strings.write_byte(&b, text[i])
			i += 1
			continue
		}
		from := i
		for i < len(text) && is_word(text[i]) do i += 1
		word := text[from:i]
		named := false
		for c in transmute([]u8)word do named ||= c >= '0' && c <= '9' || c >= 'A' && c <= 'Z'
		// A number alone is a value, and what a program calls a thing is in quotes with nothing of the compiler's before it.
		if !named || !strings.contains_rune(word, '_') || word[0] >= '0' && word[0] <= '9' {
			strings.write_string(&b, word)
			continue
		}
		if word not_in numbered do numbered[word] = len(numbered)
		strings.write_string(&b, "name#")
		strings.write_int(&b, numbered[word])
	}
	return strings.to_string(b)
}

// Builds a checked program strictly in this process, where only it knows the program's libraries, runs it and gives what it printed. What's wrong
// otherwise is the test's failure, and gives nothing.
built_and_run :: proc(t: ^testing.T, file: ^Source_File, output: string) -> string {
	strict := ir_only_build
	ir_only_build = true
	defer ir_only_build = strict
	kit, writer := kit_for_rules()
	if !testing.expect(t, kit != "", "there's no kit in build/kit: kit/build.sh makes it") do return ""
	walk_concrete(file)
	why := lab_ir_build(file, kit, writer, output, false, false)
	if !testing.expectf(t, why == "", "%s isn't built: %s", file.path, why) do return ""
	state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = {output}})
	testing.expectf(t, err == nil && state.exit_code == 0, "%s ran: %v %d\n%s", output, err, state.exit_code, string(stderr))
	return string(stdout)
}
