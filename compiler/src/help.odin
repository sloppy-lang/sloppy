#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"

// `sloppy help CMD`, and `sloppy CMD --help`: what one command does, and a line for each of its flags. The global usage is only the list.
Command_Help :: struct {
	names: []string, // what it's run as; the query commands share one
	usage: string, // after `sloppy `
	does:  string,
	flags: [][2]string, // each flag as it's written, and what it does
}

COMMANDS := []Command_Help {
	{
		{"check"},
		"check [--machine] [--stdin-as FILE] [--time] [--backend NAME] PATH",
		"Checks a program without building it, and says what's wrong. PATH is a .slop file, or a directory whose .slop files are one program.",
		{
			{"--machine", "one line for each error, with tabs between its parts, for an editor or a script"},
			{"--stdin-as FILE", "reads FILE's text from stdin instead of from the disk, for changes not saved yet"},
			{"--time", "says how long checking took, and what it spent the time on"},
			{"--backend NAME", "taken, so a script can give `check` what it gives `build`, and changes nothing: checking is the same for every backend"},
		},
	},
	{
		{"run"},
		"run [--watch] [--release] [--sanitize] [--tsan] [--backend NAME] [--time] PATH [ARGS...]",
		"Builds a program and runs it, with ARGS as its arguments. What comes after PATH is the program's, so a flag goes before it. PATH can be a name in the `run` table of the project's sloppy.scoop, which runs that program in the project's root, from anywhere in the project. With no PATH, it lists them.",
		{
			{"--watch", "builds and starts it again each time a file it's made of changes; a server keeps its port"},
			{"--release", "optimized, as `build --release` is"},
			{"--sanitize", "with AddressSanitizer and UndefinedBehaviorSanitizer, which catch mistakes in memory and in C"},
			{"--tsan", "with ThreadSanitizer, which catches data races between threads"},
			{"--backend NAME", "what writes the machine code: `native` or `llvm`, as for `build`"},
			{"--time", "says how long each step took"},
		},
	},
	{
		{"test"},
		"test [FLAGS] [PATH]",
		"Runs the tests of a package. With no PATH, it runs every package in the project, from the sloppy.scoop here or above. PATH can end in /... for every project in or under a directory, as in `sloppy test ./...`.",
		{
			{"--only TEXT", "only the tests with TEXT in their names"},
			{"--layer NAME", "only the tests of that layer in the project's `layers`; can be given more than once, and not with PATH"},
			{"--tag NAME", "only the scenarios tagged `@NAME` in `.feature` files, and no test written by hand; given more than once, any of them"},
			{"--except-tag NAME", "leaves out the scenarios tagged `@NAME`; can be given more than once"},
			{"--watch", "runs again on each change, and after the first run, only the tests that what changed affects"},
			{"--timeout SECONDS", "how long a package's tests get before they're stopped: 120 by default, and 0 for as long as they take"},
			{"--jobs N", "shares each package's tests out over N copies of its test program at once"},
			{"--repeat N", "runs each test N times, each in a process of its own, and says how many of them failed: a test that fails some of them is flaky; not with --watch, --bench or --counters"},
			{"--report WHERE", "says how the run went, as `console`, `junit:FILE` or `command:WHAT TO RUN`; can be given more than once, and not with --machine or --watch"},
			{"--events FILE", "makes the reports from test events written to FILE, without running anything; needs --report"},
			{"--no-skips", "a `skip` fails, for a CI job that should run everything"},
			{"--since REV", "then lists each function changed since git's REV, as `master`, that no test ran; a second run runs only the tests an edit can have changed"},
			{"--no-untested", "with --since, a changed function no test ran fails the run, which then runs every test, for CI"},
			{"--update", "writes each snapshot that differs as it is now, to review as a diff"},
			{"--seeds N", "runs each `sim test` with N seeds"},
			{"--seed N", "runs each `sim test` with that one seed, as a failure says it"},
			{"--machine", "one line for each test, for an editor"},
			{"--counters", "after each test, what the CPU's counters saw while it ran: instructions a cycle, cache misses, L1 misses and branch misses"},
			{"--bench", "builds with LLVM and runs only the tests that call `bench`, each `bench` many times, for a second each, or SLOPPY_BENCH_MS: the time a run takes and its counters"},
			{"--release, --sanitize, --backend NAME, --time", "as for `run`"},
		},
	},
	{
		{"build"},
		"build [--release] [--static] [--no-packed-relocs] [-g] [--sanitize] [--target TRIPLE] [--backend NAME] [--time] [-o OUT] PATH",
		"Builds a program into one file, named after PATH and put here unless -o says otherwise.",
		{
			{"--release", "optimized, with no debug checks; built with glibc 2.36 or newer, it needs 2.36 or newer to start, as its relocations are packed"},
			{"--static", "with everything in the one file, libc too, so it needs nothing of the machine's but Linux itself, as in an empty container; Linux only"},
			{"--no-packed-relocs", "a release build that doesn't need glibc 2.36, for an older one, which refuses it with \"version `GLIBC_ABI_DT_RELR' not found\"; it's a little bigger"},
			{"-g", "with full debug information, for a debugger"},
			{"--sanitize", "with AddressSanitizer and UndefinedBehaviorSanitizer"},
			{"--target TRIPLE", "for another platform: x86_64-linux-musl, aarch64-linux-musl, x86_64-linux-gnu or aarch64-linux-gnu with the kit's runtime for it, which `kit/build.sh --target TRIPLE` prepares"},
			{"--backend NAME", "what writes the machine code: `native` or `llvm`. Both optimize with --release, `native` only for x86-64. Without --backend, SLOPPY_BACKEND chooses, then `native` for x86-64 debug builds and `llvm` otherwise. Use `llvm` for -g and sanitizers"},
			{"-o OUT", "where to write it"},
			{"--time", "says how long each step took"},
		},
	},
	{
		{"debug"},
		"debug PATH [ARGS...] | --pid PID | --remote HOST:PORT FILE",
		"Builds a program with -g and starts gdb on it, with ARGS as its arguments, or attaches gdb to a program already running.",
		{
			{"--pid PID", "a program that's running here, built with -g"},
			{"--remote HOST:PORT FILE", "a program running under gdbserver on another machine; FILE is the same build, here"},
			{"--backend NAME", "as for `build -g`: LLVM writes the machine code and debug information. For --release use `llvm`"},
		},
	},
	{
		{"layout"},
		"layout [--deep] [--machine] PATH TYPE",
		"Shows how a type is stored, including field offsets, padding and what a list or map keeps separately. Name a type as in the program, as `sloppy layout app.slop Reading` or `sloppy layout app.slop 'List<Reading>'`. No loop or main function is needed.",
		{
			{"--deep", "also show the types of fields, variant payloads and collection items, once each"},
			{"--machine", "one tab-separated line per layout, field and collection buffer"},
		},
	},
	{
		{"loops"},
		"loops [--std] [--machine] PATH",
		"Builds a program as `build --release` does, and says which of its loops the optimizer made work on several items at once, why it didn't for the others, and how what each loop reads is laid out in memory. It needs the kit's LLVM writer.",
		{
			{"--std", "the standard library's loops too, and those its calls bring into a line of yours"},
			{"--machine", "one line for each loop, reason, layout and field, with tabs between its parts"},
		},
	},
	{
		{"fmt"},
		"fmt [--check] [PATH | -]",
		"Formats each file in place, `.feature` files too. With no PATH, it formats the whole project. PATH can be any directory, and `-` formats Sloppy from stdin to stdout.",
		{{"--check", "only lists what isn't formatted, and exits with 1 if anything isn't"}},
	},
	{
		{"lint"},
		"lint [--machine] [PATH]",
		"Says what's unused, what can't run, and what's most likely not meant. With no PATH, it covers the whole project.",
		{{"--machine", "one line for each finding, as `check --machine` gives errors"}},
	},
	{
		{"fix"},
		"fix [--only CODE] [PATH]",
		"Makes the changes that errors suggest, and says what's left. With no PATH, it covers the whole project.",
		{{"--only CODE", "only errors with that code, as `check --machine` gives them; `sloppy fix --only` lists the codes"}},
	},
	{
		{"doc"},
		"doc [--machine] [NAME]",
		"What's there to use. With NAME, one package or one thing in it, with its signature and comment: `time`, `time.Instant`, `string.slice`.",
		{{"--machine", "one result to a line, with tabs between its parts"}},
	},
	{{"reference"}, "reference", "The language on one page. Read it first.", {}},
	{
		{"definition", "references", "hover", "complete"},
		"definition|references|hover|complete [--machine] [--stdin-as FILE] FILE:LINE:COLUMN",
		"What an editor asks about one place in a file: where a name is declared, where it's used, what it is, and what could be written there.",
		{
			{"--machine", "one result to a line, with tabs between its parts"},
			{"--stdin-as FILE", "reads FILE's text from stdin instead of from the disk, for changes not saved yet"},
		},
	},
	{
		{"rename"},
		"rename [--machine] [--stdin-as FILE] FILE:LINE:COLUMN NEW_NAME",
		"Says what renaming what's at that place would change, everywhere it's used. Nothing is written: an editor makes the changes.",
		{
			{"--machine", "one result to a line, with tabs between its parts"},
			{"--stdin-as FILE", "reads FILE's text from stdin instead of from the disk"},
		},
	},
	{
		{"symbols"},
		"symbols [--machine] [--stdin-as FILE] FILE",
		"Lists what a file declares, for an editor's outline.",
		{
			{"--machine", "one result to a line, with tabs between its parts"},
			{"--stdin-as FILE", "reads FILE's text from stdin instead of from the disk"},
		},
	},
	{{"library-files"}, "library-files [--machine]", "Writes out the standard libraries' source, for an editor to open, and says where it is.", {{"--machine", "one file to a line"}}},
	{{"lsp"}, "lsp", "A language server for an editor, on stdin and stdout.", {}},
	{
		{"facts"},
		"facts sql [--check FILE] PATH [DATABASE]",
		"Checks PATH and prints versioned, tab-separated facts about its own SQL schema after migrations. No connection is needed. Give the database name when there's more than one; an unnamed schema is Db.",
		{{"--check FILE", "compares FILE with the current facts instead of printing them; ignores CRLF vs LF line endings"}},
	},
	{
		{"sql"},
		"sql pull SOURCE | sql verify PATH [NAME=]SOURCE...",
		"SOURCE is a PostgreSQL URL or connection string, read with pg_dump, or a SQLite file. `pull` prints the database's schema as SQL, for a `schema` to read. `verify` checks each database PATH's package has against what's really there, and fails if anything differs. NAME is what its `schema` calls it, and can be left out when there's only one.",
		{},
	},
	{
		{"install"},
		"install [--update [NAME...]] [--max-mb N]",
		"Copies the project's dependencies that are in git repositories into vendor/, each at the commit its `rev` says. It's the only command that uses git, and with `sql` given a PostgreSQL server, the only one that uses a network.",
		{
			{"--update [NAME...]", "first asks each repository, or those named, which commit its tag or branch is now, and writes that into sloppy.scoop as `rev`"},
			{"--max-mb N", "the most a repository can take up, in MB: 512 by default"},
		},
	},
	{
		{"clean"},
		"clean",
		"Empties the cache, in $XDG_CACHE_HOME/sloppy or ~/.cache/sloppy, of all that no build running now is using. It's what makes building a program again quick, and what nothing has used for 14 days goes by itself: a build looks once a day.",
		{},
	},
	{{"version"}, "version", "Says which compiler this is.", {}},
	{{"help"}, "help [COMMAND]", "Lists the commands, or says what one does, with a line for each of its flags.", {}},
}

// What `build --target` knows. No kit can hold a runtime for macOS or WebAssembly yet, which `choose_backend` says of them.
TARGETS :: []string{"aarch64-macos", "aarch64-linux-musl", "aarch64-linux-gnu", "x86_64-linux-musl", "x86_64-linux-gnu", "x86_64-macos", "wasm32-wasi"}

// A mistake on the command line: what's wrong, the nearest of `meant` if one is close, and where to read more. A short line, as the whole usage is twenty.
@(private = "file")
command_line_mistake :: proc(said, name: string, meant: []string, more: string) -> ! {
	close := closest_name(name, meant)
	fmt.eprintfln("sloppy: %s.%s %s", said, close != "" ? fmt.tprintf(" Did you mean `%s`?", close) : "", more)
	os.exit(2)
}

no_such_command :: proc(name: string) -> ! {
	names := make([dynamic]string, context.temp_allocator)
	for each in COMMANDS do append(&names, ..each.names)
	command_line_mistake(fmt.tprintf("there's no command called `%s`", name), name, names[:], "`sloppy help` lists them.")
}

// A flag the command doesn't have, which is often one it has, misspelt.
no_such_flag :: proc(command, flag: string) -> ! {
	flags := make([dynamic]string, context.temp_allocator)
	if help := command_help(command); help != nil {
		for each in help.flags {
			for written in strings.split(each[0], ", ", context.temp_allocator) do append(&flags, strings.fields(written, context.temp_allocator)[0])
		}
	}
	command_line_mistake(fmt.tprintf("`%s` has no flag `%s`", command, flag), flag, flags[:], fmt.tprintf("`sloppy help %s` lists its flags.", command))
}

// What a command or a flag needs and wasn't given, or was given wrong.
command_needs :: proc(command, what: string) -> ! {
	fmt.eprintfln("sloppy: %s. `sloppy help %s` says what it takes.", what, command)
	os.exit(2)
}

// A `--target` that isn't one of TARGETS.
no_such_target :: proc(target: string) -> ! {
	command_line_mistake(fmt.tprintf("`--target` is one of `%s`, and not `%s`", strings.join(TARGETS, "`, `", context.temp_allocator), target), target, TARGETS, "`sloppy help build` says more.")
}

// The help for one command, or nil.
command_help :: proc(name: string) -> ^Command_Help {
	for &each in COMMANDS {
		for n in each.names do if n == name do return &each
	}
	return nil
}

print_command_help :: proc(help: ^Command_Help) {
	fmt.printfln("usage: sloppy %s", help.usage)
	fmt.println(help.does)
	if len(help.flags) == 0 do return
	fmt.println()
	width := 0
	for flag in help.flags do width = max(width, len(flag[0]))
	for flag in help.flags do fmt.printfln("  %s%s  %s", flag[0], strings.repeat(" ", width - len(flag[0]), context.temp_allocator), flag[1])
}

// `sloppy help`, or `sloppy help CMD`.
run_help :: proc(args: []string) -> ! {
	if len(args) == 0 do show_help()
	help := command_help(args[0])
	if help == nil do no_such_command(args[0])
	print_command_help(help)
	os.exit(0)
}

// Whether `sloppy CMD ...` asks for help: `--help` or `-h` before anything that's the program's, which for `run` and `debug` is what comes after PATH.
asks_for_help :: proc(command: string, args: []string) -> bool {
	for arg in args {
		if arg == "--help" || arg == "-h" do return true
		if (command == "run" || command == "debug") && !strings.has_prefix(arg, "-") do return false
	}
	return false
}
