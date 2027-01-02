#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

USAGE :: `usage: sloppy check [--time] [--machine] [--stdin-as FILE] PATH
       sloppy run [--watch] [--release] [--sanitize] [--tsan] [--backend NAME] [--time] PATH [ARGS...]
       sloppy test [--only TEXT] [--layer NAME]... [--tag NAME]... [--watch] [--timeout SECONDS] [--jobs N] [--report WHERE]... [FLAGS] [PATH]
       sloppy build [--release] [--static] [--no-packed-relocs] [-g] [--sanitize] [--time] [--target TRIPLE] [--backend NAME] [-o OUT] PATH
       sloppy debug PATH [ARGS...] | --pid PID | --remote HOST:PORT FILE
       sloppy emit-ll --c-sigs FILE [--tests] PATH
       sloppy loops [--std] [--machine] PATH
       sloppy layout [--deep] [--machine] PATH TYPE
       sloppy fmt [--check] [PATH | -]
       sloppy lint [--machine] [PATH]
       sloppy fix [--only CODE] [PATH]
       sloppy doc [--machine] [NAME]
       sloppy reference
       sloppy definition|references|hover|complete [--machine] [--stdin-as FILE] FILE:LINE:COLUMN
       sloppy rename [--machine] [--stdin-as FILE] FILE:LINE:COLUMN NEW_NAME
       sloppy symbols [--machine] [--stdin-as FILE] FILE
       sloppy facts sql [--check FILE] PATH [DATABASE]
       sloppy library-files [--machine]
       sloppy lsp
       sloppy sql pull SOURCE | verify PATH [NAME=]SOURCE...
       sloppy install [--update [NAME...]] [--max-mb N]
       sloppy clean
       sloppy version
PATH is a .slop file, or a directory whose .slop files are one program.
Without one, test, fmt, lint and fix cover the whole project, from the sloppy.scoop here or above. fmt's PATH can be any directory, and - is stdin.
test's PATH can end in /... for every project in or under a directory, as in "sloppy test apps/..." or "sloppy test ./...".
Run "sloppy help COMMAND" or "sloppy COMMAND --help" for what one command does, with a line for each of its flags.
New to it? The compiler holds its own documentation, and needs nothing else to read it:
  sloppy reference         the language on one page: read this first
  sloppy doc               what's there to use
  sloppy doc NAME          one package or thing, with its signature and comment: time, time.Instant, string.slice`

Options :: struct {
	lab_plugin: string,
	release:   bool,
	sanitize:  bool,
	tsan:      bool, // ThreadSanitizer: a build of its own, since it can't be combined with the others
	static:    bool,
	unpacked:  bool, // `--no-packed-relocs`: a release build's relative relocations as they were before glibc 2.36, for a machine with an older one
	symbols:   bool, // full debug information, for a debugger. A debug build has line tables anyway, and a stripped release build nothing
	show_time: bool,
	output:    string,
	tests:     bool,
	timeout:   int, // for each package's tests, in seconds; 0 means no limit
	timeout_given: bool, // set explicitly; the default makes room for the tests' own timeouts
	jobs:      int, // the most processes a package's tests are split across
}

// Long enough for what anything here takes, under a sanitizer on a busy machine, and short enough that a hang gets noticed.
DEFAULT_TEST_TIMEOUT_SECONDS :: 120

// `run` keeps its executable out of the source directory. Serialize
// publication through exec, when the program lock closes automatically.
ir_run_path :: proc(path, runtime: string, options: Options) -> string {
	base := cache_dir()
	whole, err := absolute_path(path, context.allocator)
	if base == "" || err != nil {
		fmt.eprintln("IR-only run: can't locate the program or its cache")
		os.exit(1)
	}
	cache := fmt.aprintf("%s/%x", base, cache_key("ir-only", runtime, "\x00", options.lab_plugin))
	name := program_name(path)
	dir := fmt.aprintf("%s/programs/%s-%x", cache, name, hash.fnv64a(transmute([]u8)whole))
	if hold_cache_dir(cache) != nil || hold_cache_dir(dir) != nil || hold_program_dir(dir) < 0 {
		fmt.eprintfln("IR-only run: can't lock %s", dir)
		os.exit(1)
	}
	return fmt.aprintf("%s/%s%s%s", dir, name, options.release ? "-release" : "", options.tsan ? "-tsan" : options.sanitize ? "-asan" : "")
}

run_built :: proc(binary: string, args: []string) {
	if watch_inputs_fd >= 0 {
		tell_watcher_built(binary)
		return
	}
	// The package maker's time limit starts after building, and survives exec.
	if program_limited do posix.alarm(LIMITED_SECONDS)
	os.exit(become_program(binary, args))
}

main :: proc() {
	args := os.args[1:]
	if len(args) < 1 do usage()
	command := args[0]
	// A run is one program whose allocations last about as long as the run, so nothing is freed until it exits. The server, the
	// watcher and a watcher's broker run as long as they're wanted, and free what they're done with, as does cleaning the cache, which can see a million files.
	bump := Bump{ahead = true}
	batch := command != "lsp" && command != "__test-broker" && command != "clean" && !slice.contains(args, "--watch")
	context.allocator = batch ? bump_allocator(&bump) : context.allocator
	context.temp_allocator = batch ? context.allocator : context.temp_allocator
	seen_start(args)
	if SEEN && command == SEEN_AGAIN_COMMAND do os.exit(run_seen_again(args[1:]))
	if SEEN && command == SEEN_ASK_COMMAND do os.exit(run_seen_ask(args[1:]))
	if command == "emit-ll" do os.exit(run_emit_ll(args[1:]))
	if command == "emit-c" {
		fmt.eprintln(NO_C_EMIT)
		os.exit(2)
	}
	if command == "__page-facts" do os.exit(run_page_facts(args[1:]))
	if command == KIT_RUNTIME_COMMAND do os.exit(run_kit_runtime(args[1:]))
	if command == KIT_COMMAND do os.exit(run_kit(args[1:]))
	if command == KIT_C_COMMAND do os.exit(run_kit_c(args[1:]))
	ir_runtime := os.get_env("SLOPPY_LAB_IR_ONLY", context.allocator)
	ir_only_build = ir_runtime != ""
	// The broker a test run starts for its fixtures builds nothing, and neither does what empties the cache or prunes it.
	if ir_only_build && command != "build" && command != "run" && command != "test" && command != "debug" && command != "__test-broker" && command != "clean" && command != "__prune" {
		fmt.eprintln("IR-only mode requires `build`, `run`, `test` or `debug`")
		os.exit(1)
	}
	// Colour is for a terminal: a pipe, a file or an editor gets plain text, as does anyone who set NO_COLOR. FORCE_COLOR turns it on, as it does in
	// `std/term`, for what reads it through a pipe and shows it on a terminal, as a dev stack does.
	// Set at all, it decides, as in the runtime's `sl_colors_for`: `0` and `false` turn it off.
	force := os.get_env("FORCE_COLOR", context.temp_allocator)
	colour_errors = bool(posix.isatty(2)) && os.get_env("NO_COLOR", context.temp_allocator) == "" && os.get_env("TERM", context.temp_allocator) != "dumb"
	if force != "" do colour_errors = force != "0" && force != "false"
	warn_if_stale()
	// Each reads what it's given once, and ends before anything there can change: see slop_files_in.
	keep_listings = batch && (is_query_command(command) || slice.contains([]string{"check", "build", "run", "test", "debug", "loops", "lint"}, command))
	if command == "help" do run_help(args[1:])
	if command == "--help" || command == "-h" do show_help()
	if help := command_help(command); help != nil && asks_for_help(command, args[1:]) {
		print_command_help(help)
		os.exit(0)
	}
	if command == "fmt" do os.exit(run_fmt(args[1:]))
	if command == "doc" do leave(run_doc(args[1:]))
	if command == "reference" do leave(run_reference())
	if command == "fix" do leave(run_fix(args[1:]))
	if command == "lint" do leave(run_lint(args[1:]))
	if command == "layout" do leave(run_layout(args[1:]))
	if command == "version" || command == "--version" do show_version()
	if command == "clean" do os.exit(run_clean(args[1:]))
	if is_query_command(command) do leave(run_query(command, args[1:]))
	if command == "lsp" do os.exit(run_lsp(args[1:]))
	if command == "__test-broker" do os.exit(run_test_broker(args[1:]))
	if command == "test" {
		for arg, i in args[1:] {
			if arg == "..." || strings.has_suffix(arg, "/...") {
				seen_never("it runs the tests of more than one program")
				os.exit(run_tests_below(args, i + 1))
			}
		}
	}
	if command == "sql" do os.exit(run_sql(args[1:]))
	if command == "facts" do os.exit(run_facts(args[1:]))
	if command == "debug" && len(args) > 1 && (args[1] == "--pid" || args[1] == "--remote") do os.exit(debug_running(args[1:]))
	if command == INSTALL_COMMAND do os.exit(run_install(args[1:]))
	if command != "parse" && command_help(command) == nil do no_such_command(command)
	options := Options{timeout = DEFAULT_TEST_TIMEOUT_SECONDS, jobs = 1}
	timeout_given := false
	jobs_given := false
	watch := false
	path := ""
	program_args: []string
	reports := make([dynamic]Report)
	events_file := ""
	i := 1
	for i < len(args) {
		arg := args[i]
		i += 1
		switch arg {
		case "--time": options.show_time = true
		case "--release": options.release = true
		case "--limited": program_limited = true
		case "--sanitize": options.sanitize = true
		case "--tsan": options.tsan = true
		case "--static": options.static = true
		case "--no-packed-relocs":
			// Only a binary that's copied elsewhere can meet an older glibc than the one it was linked with.
			if command != "build" do no_such_flag(command, arg)
			options.unpacked = true
		case "--target":
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			cross_target = args[i]
			i += 1
		case "-g": options.symbols = true
		case "--backend":
			if !backend_applies(command) do no_such_flag(command, arg)
			if i >= len(args) do command_needs(command, "`--backend` needs `native` or `llvm` after it")
			backend = backend_named(command, args[i])
			i += 1
		case "--machine": machine = true
		case "--std":
			if command != "loops" do no_such_flag(command, arg)
			lines_in_libraries = true
		case "--watch": watch = true
		case "--watch-inputs":
			if i >= len(args) do usage()
			fd, fd_ok := strconv.parse_int(args[i])
			if !fd_ok do usage()
			watch_inputs_fd = posix.FD(fd)
			i += 1
		case "--stdin-as":
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			set_stdin_as(args[i])
			i += 1
		case "--c-sigs":
			// The page's check, as the compiler for WebAssembly takes it: see check_with_c_sigs.
			if command != "check" do no_such_flag(command, arg)
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			if !check_with_c_sigs(args[i]) do os.exit(1)
			i += 1
		case "--only":
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			test_filter = args[i]
			i += 1
		case "--tag", "--except-tag":
			if command != "test" do no_such_flag(command, arg)
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a tag after it, as `%s smoke`", arg, arg))
			// `@smoke` and `smoke` are the one tag, as a scenario writes it with its `@`, and a tag is one word.
			tag := strings.trim_prefix(args[i], "@")
			if tag == "" || strings.index_any(tag, " \t\n@") >= 0 do command_needs(command, fmt.tprintf("`%s` takes one tag, a word with no spaces, as `%s smoke`, and not `%s`", arg, arg, args[i]))
			append(arg == "--tag" ? &test_tags : &test_except_tags, tag)
			i += 1
		case "--layer", "--test-file":
			if command != "test" do no_such_flag(command, arg)
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			append(arg == "--layer" ? &test_layers : &test_files, args[i])
			i += 1
		case "--timeout":
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			seconds, seconds_ok := strconv.parse_int(args[i])
			if !seconds_ok || seconds < 0 do command_needs(command, fmt.tprintf("`--timeout` is a number of seconds, or 0 for no limit, and not `%s`", args[i]))
			options.timeout = seconds
			timeout_given = true
			i += 1
		case "--jobs":
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			jobs, jobs_ok := strconv.parse_int(args[i])
			if !jobs_ok || jobs < 1 do command_needs(command, fmt.tprintf("`--jobs` is how many at once, 1 or more, and not `%s`", args[i]))
			options.jobs = jobs
			jobs_given = true
			i += 1
		case "--report":
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			report, report_ok := parse_report(args[i])
			if !report_ok {
				fmt.eprintfln("sloppy: `--report` takes `console`, `junit:FILE` or `command:WHAT TO RUN`, and not `%s`", args[i])
				os.exit(2)
			}
			append(&reports, report)
			i += 1
		case "--no-skips":
			if command != "test" do no_such_flag(command, arg)
			posix.setenv("SLOPPY_TEST_NO_SKIPS", "1", true)
		case "--since":
			if command != "test" do no_such_flag(command, arg)
			if i >= len(args) do command_needs(command, "`--since` needs what to compare with after it, as `--since master`")
			since_rev = args[i]
			i += 1
		case "--no-untested":
			if command != "test" do no_such_flag(command, arg)
			since_strict = true
		case "--since-identities":
			// What `--since` starts: see test_since.odin.
			if command != "test" || i >= len(args) do usage()
			since_identities_out = args[i]
			since_identities_say_aside(since_identities_out)
			i += 1
		case "--since-top":
			if command != "test" || i >= len(args) do usage()
			since_set_top(args[i])
			i += 1
		case "--update":
			// The test program reads it, and so does whatever a project's run starts.
			if command != "test" do no_such_flag(command, arg)
			posix.setenv("SLOPPY_SNAPSHOT_UPDATE", "1", true)
		case "--counters", "--bench":
			if command != "test" do no_such_flag(command, arg)
			if arg == "--counters" do test_counters = true
			else do test_bench = true
		case "--seeds", "--seed":
			// How many seeds each `sim test` runs with, or the one seed. The test program reads them, and so does whatever a project's run starts.
			if command != "test" do no_such_flag(command, arg)
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			number, number_ok := strconv.parse_u64(args[i])
			if !number_ok || (arg == "--seeds" && number == 0) do command_needs(command, fmt.tprintf("`%s` is a whole number%s, and not `%s`", arg, arg == "--seeds" ? " above 0" : "", args[i]))
			posix.setenv(arg == "--seed" ? "SLOPPY_SIM_SEED" : "SLOPPY_SIM_SEEDS", strings.clone_to_cstring(args[i]), true)
			i += 1
		case "--repeat":
			if command != "test" do no_such_flag(command, arg)
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			times, times_ok := strconv.parse_int(args[i])
			if !times_ok || times < 1 do command_needs(command, fmt.tprintf("`--repeat` is how many times to run each test, 1 or more, and not `%s`", args[i]))
			// The test program counts them in a C `int`.
			if times > int(max(i32)) do command_needs(command, fmt.tprintf("`--repeat` is at most %d, and not `%s`", max(i32), args[i]))
			test_repeat = times
			i += 1
		case "--events":
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			events_file = args[i]
			i += 1
		case "-o":
			if i >= len(args) do command_needs(command, fmt.tprintf("`%s` needs a value after it", arg))
			options.output = args[i]
			i += 1
		case:
			// A misspelt flag would otherwise be read as the path, and said not to exist.
			if len(arg) > 1 && arg[0] == '-' do no_such_flag(command, arg)
			path = arg
			program_args = args[i:]
			i = len(args)
		}
	}
	if (timeout_given || jobs_given) && command != "test" do no_such_flag(command, timeout_given ? "--timeout" : "--jobs")
	// Before anything starts another run of this compiler, which gets the same backend.
	backend_plugin := os.get_env("SLOPPY_LAB_PLUGIN", context.allocator)
	// What's reported is the release build's loops, and each says where it came from as it would for a debugger.
	if command == "loops" {
		if options.sanitize || options.tsan || options.static || cross_target != "" do usage()
		options.release, options.symbols = true, true
	}
	choose_backend(command, &options, watch, &ir_runtime, &backend_plugin)
	options.timeout_given = timeout_given
	// Benchmarks running at once would measure each other, and how long they take is what they're for.
	if test_bench && options.jobs > 1 {
		fmt.eprintln("sloppy: `--bench` runs one benchmark at a time, so that none of them measures the others, and doesn't go with `--jobs`.")
		os.exit(2)
	}
	// Each run of a test is a process of its own, which a benchmark's or a counter's measuring would leave out, and a watched run is for an edit's effect soon.
	if test_repeat > 1 && (test_bench || test_counters || watch) {
		clash := test_bench ? "--bench" : test_counters ? "--counters" : "--watch"
		why := test_bench ? "runs each `bench` many times already, and measures them in this process" : test_counters ? "counts what each test does in this process, and each run of one is a process of its own" : "runs each test once for each change"
		fmt.eprintfln("sloppy: `%s` %s, so it doesn't go with `--repeat`.", clash, why)
		os.exit(2)
	}
	if since_strict && since_rev == "" {
		fmt.eprintln("sloppy: `--no-untested` goes with `--since`, which says what to look for changes since, as `--since master --no-untested`.")
		os.exit(2)
	}
	if since_rev != "" && (watch || test_bench) {
		fmt.eprintfln("sloppy: `--since` is for a run of the tests, and doesn't go with `%s`%s.", watch ? "--watch" : "--bench", watch ? ", which already runs only what an edit affects" : "")
		os.exit(2)
	}
	// It reads what the program is made of, which is noted as it's read.
	test_since = since_rev != "" && command == "test" && path != ""
	if test_bench && !timeout_given do options.timeout, options.timeout_given = 0, true
	// A debug build's checks would be most of what's measured. Under a sanitizer it's a build for finding bugs, which is still asked for.
	if test_bench && !options.sanitize && !options.tsan do options.release = true
	if events_file != "" && len(reports) == 0 do usage()
	if len(test_layers) > 0 && path != "" {
		fmt.eprintfln("sloppy: `--layer` is a project's, so it's `sloppy test --layer %s` in the project, without `%s`. A path is one package, and all of its tests.", test_layers[0], path)
		os.exit(2)
	}
	// Reports asked for here replace the project's. An editor's `--machine`, a watched run and counting or benchmarks are for someone looking, and mustn't overwrite a report or start a command each time.
	if command == "test" && len(reports) == 0 && !machine && !watch && !test_counters && !test_bench && events_file == "" && watch_inputs_fd < 0 {
		for made in project_reports(path) do append(&reports, made)
	}
	if len(reports) > 0 {
		if command != "test" do usage()
		if machine || watch {
			fmt.eprintfln("sloppy: `--report` and `%s` don't go together: `%s` is for %s, and writes no reports.", machine ? "--machine" : "--watch", machine ? "--machine" : "--watch", machine ? "an editor" : "someone watching")
			os.exit(2)
		}
		seen_never("it writes a report")
		if events_file != "" do os.exit(report_events_from(reports[:], events_file))
		os.exit(run_with_reports(reports[:], args, path))
	}
	if options.static {
		// It's for a file to copy elsewhere, so it means nothing to `run` or `test`, and ASan can't link statically.
		if command != "build" || options.sanitize do usage()
		when ODIN_OS == .Darwin {
			fmt.eprintln("sloppy: macOS has no static libc, so `--static` is for Linux. It's meant for a container, as on Alpine, where musl's libc can be linked in.")
			os.exit(1)
		}
	}
	if cross_target != "" && !slice.contains(TARGETS, cross_target) do no_such_target(cross_target)
	if cross_target != "" && (command != "build" || options.sanitize || options.static) {
		fmt.eprintln("sloppy: `--target` is for `build`, and a sanitizer can't be built for somewhere else. A `-musl` target is static already, so it doesn't need `--static`.")
		os.exit(1)
	}
	static_link = options.static
	// Validate before starting the watcher or loading package makers.
	// A build sanitizes and writes `-g` through the LLVM writer (see backend_lab_sanitize.odin), and a watcher gives its child those flags.
	// Another target and `--static` are built with the kit's runtime for them: see choose_backend.
	if ir_only_build {
		// `--tsan` is a build of its own, and wins over `--sanitize`.
		lab_sanitizer = options.tsan ? "thread" : options.sanitize ? "address" : ""
		options.lab_plugin = backend_plugin
		if !LAB_HOST || cross_target != "" && lab_target.triple == "" || options.static && !lab_static || options.lab_plugin == "" {
			if backend != .Default do fmt.eprintfln("sloppy: %s can't build this combination of flags yet.", backend_said())
			else do fmt.eprintln("IR-only mode requires an ordinary Linux build and SLOPPY_LAB_PLUGIN")
			os.exit(1)
		}
	}
	kit_writer, kit_runtime = options.lab_plugin, ir_runtime
	// Only the runs of itself this starts below, for a project's packages, should inherit it.
	if path != "" && watch_inputs_fd >= 0 do posix.fcntl(watch_inputs_fd, .SETFD, posix.FD_CLOEXEC)
	// Only `run_entry` says where an entry was typed. One that's set already is from a run further up, and would be wrong for this one.
	posix.unsetenv("SLOPPY_FROM")
	check_entries = command == "check"
	if command == "run" && path != "" do path, program_args = run_entry(path, program_args)
	if path != "" do path = program_path(path)
	if since_rev != "" && command == "test" && since_identities_out == "" do since_find_commit(path != "" ? path : ".")
	if watch {
		if program_limited do command_needs(command, "`--watch` can't run a limited program")
		if (command != "run" && command != "test") || (command == "run" && path == "") || machine do usage()
		os.exit(run_watch(command, path, program_args, options))
	}
	if path == "" && command == "test" {
		seen_never("it runs the tests of more than one program")
		os.exit(run_project_tests(options))
	}
	if path == "" && command == "run" && list_run_entries() do os.exit(0)
	if path == "" do command_needs(command, fmt.tprintf("`%s` needs a PATH: a .slop file, or a directory whose .slop files are one program", command))
	if command != "run" && command != "debug" && len(program_args) > 0 do command_needs(command, fmt.tprintf("`%s` takes one PATH, and `%s` is another", command, program_args[0]))
	if command == "debug" do options.symbols = true
	if ir_only_build && options.symbols && !options.release {
		writer, why := lab_ir_symbols_writer(options.lab_plugin)
		if why != "" {
			fmt.eprintln(backend_problem("IR-only build", why))
			os.exit(1)
		}
		options.lab_plugin, ir_only_symbols = writer, true
	}
	if command == "loops" do options.output = start_loop_remarks()
	options.tests = command == "test"
	ir_only_release = ir_only_build && options.release
	// A sanitized build has lines even with --release, for its reports.
	lab_line_tables = ir_only_build && (!options.release || options.symbols || lab_sanitizer != "")
	lab_frame_names = lab_line_tables && (ir_only_symbols || options.release || lab_sanitizer != "")
	lab_unpacked = options.unpacked
	// A program built to run leaves its tests out, and so the scenarios of its `.feature` files.
	features_bound = command == "check" || command == "test"
	features_required = command == "test"

	lab_stage_on, lab_stage_at = ir_only_build && options.show_time, time.tick_now()
	file := load_file(path)
	lab_stage("load")
	started := time.tick_now()
	switch command {
	case "parse":
		parse_file(file)
	case "check":
		check_program(file)
		ask_rules_to_check(file)
		// What a build says of the program's `extern`s first, as it stops at them before it lowers anything.
		check_externs(file)
		if !program_has_errors(file) do check_as_built(file)
	case "build", "run", "test", "debug", "loops":
		check_program(file)
		// Once a day. A cache that isn't there yet has nothing to prune, and the stamp couldn't be written in it.
		if base := cache_dir(); base != "" && path_is_dir(base) do prune_cache_if_due(base)
		lab_stage("check")
		lab_ir_rules(file)
		lab_stage("rules")
		if remembered := passes_path_of(path); remembered != "" && os.get_env("SLOPPY_LAB_IN_TURN", context.temp_allocator) != "1" {
			lab_ir_passes_path = fmt.aprintf("%s-strict", remembered)
		}
		// What's wrong in what it reaches, which no lowering says. A test program starts from its tests. A build that starts its passes where
		// the last one did walks without the codecs, and leaves the walk with them to its copy: see `lab_ir_walks_cheaply`.
		lab_ir_walk_cheap = !program_has_errors(file) && lab_ir_walks_cheaply(command)
		if !program_has_errors(file) do walk_concrete(file, program = command != "test", tests = command == "test", codecs = !lab_ir_walk_cheap)
		if lab_ir_walk_cheap && program_has_errors(file) {
			fmt.eprintln(backend_problem("IR-only build", lab_ir_start_over("")))
			os.exit(1)
		}
		lab_stage("walk")
		if command == "test" do note_rerun_inputs(path)
		write_watch_inputs(path)
		stop_on_errors(file)
		kit_runs_gooey(command, options, &ir_runtime)
		if command == "test" {
			test_cover = test_since || os.get_env("SLOPPY_TEST_SELECT", context.temp_allocator) != ""
			binary := lab_ir_test_build(file, path, ir_runtime, options)
			seen_built(binary)
			run_test_program(file, path, binary, options)
		}
		output := options.output
		if output == "" {
			output = command == "run" || command == "debug" ? ir_run_path(path, ir_runtime, options) : fmt.aprintf("./%s", program_name(path))
			// Before the linker would say it.
			if command == "build" && path_is_dir(output) {
				fmt.eprintfln("sloppy: can't write %s: there's a directory with that name. Say where it should go with `-o`.", output)
				os.exit(1)
			}
		}
		output = seen_output(output)
		if err := lab_ir_build(file, ir_runtime, options.lab_plugin, output, options.show_time, options.release); err != "" {
			// The program's own mistakes in its C imports, said as the checker's are.
			if err == LAB_IR_REPORTED || program_has_errors(file) do stop_on_errors(file)
			fmt.eprintln(backend_problem("IR-only build", err))
			os.exit(1)
		}
		seen_built(output)
		if command == "run" do run_built(output, program_args)
		else if command == "debug" do os.exit(debug_program(output, program_args))
		else if command == "loops" do os.exit(report_loops(loops_ir_text))
		else if options.output == "" do fmt.println(output)
		return
	case:
		usage()
	}
	if options.show_time {
		fmt.eprintfln("%v", time.tick_since(started))
		print_phases()
	}
	stop_on_errors(file)
}

// Runs a built test program, as `sloppy test PATH` does whichever way it was built, and exits with what the run comes to.
run_test_program :: proc(file: ^Source_File, path, binary: string, options: Options) -> ! {
	options := options
	set_sloppy_variable()
	set_test_dir(path)
	if !options.timeout_given {
		for test in c.user_ast.tests do options.timeout += int((test.timeout_ms + 999) / 1000)
		options.timeout *= max(test_repeat, 1)
	}
	name_test_run()
	// When the run is stopped, in milliseconds since 1970, so shrinking what `any` made stops in time to say what it found.
	if options.timeout > 0 do posix.setenv("SLOPPY_TEST_DEADLINE", strings.clone_to_cstring(fmt.tprintf("%d", time.now()._nsec / 1000000 + i64(options.timeout) * 1000)), true)
	// Before the broker, which the hosts it starts take where to say what they ran from.
	if test_since do since_prepare(path, options)
	if len(c.run_fixtures) > 0 do start_test_broker()
	// The program is told which of its tests to run, so it's the same program whichever they are.
	chosen := make([dynamic]string)
	append(&chosen, binary)
	if machine do append(&chosen, "--machine", "1")
	if test_filter != "" do append(&chosen, "--only", test_filter)
	for name in test_files do append(&chosen, "--file", name)
	for name in test_tags do append(&chosen, "--tag", name)
	for name in test_except_tags do append(&chosen, "--except-tag", name)
	if test_repeat > 1 do append(&chosen, "--repeat", fmt.aprintf("%d", test_repeat))
	if test_cover {
		leave, left, asked := select_tests(path, c.user_ast.tests[:], file)
		if leave != "" do append(&chosen, "--leave", leave)
		if left > 0 && !machine do fmt.printfln("%d of %d tests are as they were, with everything they use, and aren't run", left, asked)
	}
	if options.jobs > 1 {
		code := run_fixtures_ended(run_test_shards(path, chosen[:], options))
		if code == 0 do remove_test_program(binary)
		leave(since_finish(path, code, options))
	}
	run := run_child(chosen[:], timeout_seconds = options.timeout)
	exit_if_told_to_stop()
	run.code = run_fixtures_ended(run.code)
	if run.cant_start != "" {
		fmt.eprintfln("sloppy: can't run %s: %s", binary, run.cant_start)
		os.exit(1)
	}
	if run.timed_out {
		fmt.eprintfln("sloppy: the tests in %s didn't finish in %d second%s, so they were stopped. Give them longer with `--timeout`, or `--timeout 0` for no limit.", path, options.timeout, options.timeout == 1 ? "" : "s")
		leave(since_finish(path, 124, options))
	}
	if run.code == 0 do remove_test_program(binary)
	leave(since_finish(path, run.code, options))
}

// Once its tests have passed. It's as big as all they reach, and the next run links it again whatever's there, so a project's would only add up. One whose
// tests failed or were stopped stays to be looked at, until the next run puts its own in its place. It can't be another run's, as this process holds the
// program's directory until it ends: see hold_program_dir.
@(private = "file")
remove_test_program :: proc(binary: string) {
	if os.get_env("SLOPPY_TEST_KEEP_PROGRAM", context.temp_allocator) == "" do os.remove(binary)
}

// Ends the fixtures for the whole run, and gives the run's exit code: a failure if one of them failed while the tests were using it or as it ended, which it has said why.
@(private = "file")
run_fixtures_ended :: proc(code: int) -> int {
	if !stop_test_broker() || code != 0 do return code
	fmt.eprintln("sloppy: a fixture for the whole run failed, as it said above")
	return 1
}

// A package's tests split over `jobs` copies of its test program running at once. Each runs every `jobs`th of the chosen tests, so a slow stretch is split
// too. Each copy's report follows the one before it, then the totals.
@(private = "file")
run_test_shards :: proc(path: string, chosen: []string, options: Options) -> int {
	binary := chosen[0]
	commands := make([][]string, options.jobs)
	for &command, i in commands {
		shard := make([dynamic]string)
		append(&shard, ..chosen)
		append(&shard, "--shard", fmt.aprintf("%d/%d", i, options.jobs))
		command = shard[:]
	}
	runs := run_children(commands, capture = true, timeout_seconds = options.timeout)
	exit_if_told_to_stop()
	passed, failed, flaky, code, unfinished := 0, 0, 0, 0, 0
	for run in runs {
		if run.cant_start != "" {
			fmt.eprintfln("sloppy: can't run %s: %s", binary, run.cant_start)
			return 1
		}
		good, bad, unsure, summarized := test_summary(string(run.stdout))
		shown := string(run.stdout)
		if summarized do shown = shown[:strings.last_index_byte(strings.trim_right_space(shown), '\n') + 1]
		fmt.print(shown)
		fmt.eprint(string(run.stderr))
		passed += good
		failed += bad
		flaky += unsure
		if !summarized do unfinished = 1
		if run.timed_out do code = 124
		else if run.code != 0 && code == 0 do code = run.code
	}
	if machine do fmt.printfln("summary\t%d\t%d\t1\t%d%s", passed, failed, unfinished, test_repeat > 1 ? fmt.tprintf("\t%d", flaky) : "")
	else do fmt.println(say_totals(passed, failed, flaky))
	if code == 124 do fmt.eprintfln("sloppy: the tests in %s didn't finish in %d second%s, so they were stopped. Give them longer with `--timeout`, or `--timeout 0` for no limit.", path, options.timeout, options.timeout == 1 ? "" : "s")
	return code
}

// The projects in or under a directory: each directory with a `sloppy.scoop`, which can have others below it. What a project was given, in `vendor`, isn't its own
// to test, and neither is what was built or what's hidden.
@(private = "file")
projects_under :: proc(dir: string) -> []string {
	out := make([dynamic]string)
	walk :: proc(out: ^[dynamic]string, dir: string) {
		marker, _ := filepath.join({dir, "sloppy.scoop"})
		if path_exists(marker) do append(out, dir)
		entries, err := read_directory(dir, context.allocator)
		if err != nil do return
		names := make([dynamic]string, 0, len(entries))
		for e in entries {
			if e.type == .Directory && !strings.has_prefix(e.name, ".") && e.name != "build" && e.name != "vendor" do append(&names, e.name)
		}
		slice.sort(names[:])
		for name in names {
			sub, _ := filepath.join({dir, name})
			walk(out, sub)
		}
	}
	walk(&out, dir)
	return out[:]
}

// `sloppy test apps/...`: every project in or under `apps`, each as `sloppy test` run in it with what else was asked for, one after another, as a project's
// tests can use a port or a file that another's do. `args[at]` is the path.
@(private = "file")
run_tests_below :: proc(args: []string, at: int) -> int {
	dir := strings.trim_suffix(strings.trim_suffix(args[at], "..."), "/")
	if dir == "" do dir = args[at] == "/..." ? "/" : "."
	as_machine := slice.contains(args, "--machine")
	if slice.contains(args, "--watch") {
		fmt.eprintfln("sloppy: `--watch` is for one project, and `%s` can be several. Run it in the one to watch.", args[at])
		return 2
	}
	if !path_is_dir(dir) {
		fmt.eprintfln("sloppy: `%s` isn't a directory, so there are no projects under it", dir)
		return 1
	}
	projects := projects_under(dir)
	if len(projects) == 0 {
		fmt.eprintfln("sloppy: there's no project in or under `%s`. A project is a directory with a `sloppy.scoop`, and one package is `sloppy test DIRECTORY`.", dir)
		return 1
	}
	// Each is run from inside it, so this compiler is named by where it is from anywhere.
	compiler := os.args[0]
	start, _ := os.get_working_directory(context.allocator)
	if strings.contains_rune(compiler, '/') && !filepath.is_abs(compiler) do compiler, _ = filepath.join({start, compiler})
	command := make([dynamic]string)
	append(&command, compiler)
	for arg, i in args {
		if i != at do append(&command, arg)
	}
	passed, failed, packages, unfinished, flaky := 0, 0, 0, 0, 0
	// As each project's run reads it: `--repeat 1` runs each test once, and says nothing of flaky ones.
	repeating := false
	for arg, i in args {
		if arg != "--repeat" || i + 1 >= len(args) do continue
		times, _ := strconv.parse_int(args[i + 1])
		repeating = times > 1
	}
	wrong := make([dynamic]string)
	// With `--only`, a project with no such test is left out, where on its own it would be a mistake, and it's only one here if none of them has one.
	NO_SUCH_TEST :: "sloppy: no test has `"
	left_out, no_such_test := 0, ""
	for project in projects {
		if posix.chdir(strings.clone_to_cstring(project)) != .OK {
			fmt.eprintfln("sloppy: can't go into `%s`", project)
			append(&wrong, project)
			continue
		}
		run := run_child(command[:], capture = true)
		posix.chdir(strings.clone_to_cstring(start))
		if run.cant_start != "" {
			fmt.eprintfln("sloppy: can't run %s: %s", command[0], run.cant_start)
			return 1
		}
		stdout := string(run.stdout)
		if run.code == 1 && strings.has_prefix(string(run.stderr), NO_SUCH_TEST) {
			left_out += 1
			no_such_test = string(run.stderr)
			continue
		}
		if as_machine {
			fmt.printfln("project\t%s", machine_text(project))
			for line in strings.split_lines(strings.trim_right(stdout, "\n")) {
				if strings.has_prefix(line, "summary\t") {
					// passed, failed, packages, how many of those didn't finish, and with `--repeat`, how many were flaky
					fields := strings.split(line, "\t")
					counts: [5]int
					for &count, i in counts {
						if i + 1 < len(fields) do count, _ = strconv.parse_int(fields[i + 1])
					}
					passed, failed, packages, unfinished, flaky = passed + counts[0], failed + counts[1], packages + counts[2], unfinished + counts[3], flaky + counts[4]
				} else if line != "" {
					fmt.println(line)
				}
			}
		} else {
			fmt.printfln("=== %s", project)
			fmt.print(stdout)
			// The totals are the last line, or with `--since`, the project's own before what it says.
			lines := strings.split_lines(strings.trim_right_space(stdout))
			#reverse for line, at in lines {
				words := strings.fields(line)
				totals := len(words) >= 4 && words[1] == "passed," && (at == len(lines) - 1 || len(words) >= 5 && words[4] == "in" || len(words) >= 7 && words[6] == "in")
				if !totals {
					if !slice.contains(args, "--since") do break
					continue
				}
				good, _ := strconv.parse_int(words[0])
				bad, _ := strconv.parse_int(words[2])
				unsure := 0
				if len(words) >= 6 && strings.trim_suffix(words[5], ",") == "flaky" do unsure, _ = strconv.parse_int(words[4])
				passed, failed, flaky = passed + good, failed + bad, flaky + unsure
				break
			}
		}
		fmt.eprint(string(run.stderr))
		exit_if_told_to_stop()
		if run.code != 0 do append(&wrong, project)
	}
	if left_out == len(projects) {
		fmt.eprint(no_such_test)
		return 1
	}
	if as_machine {
		fmt.printfln("summary\t%d\t%d\t%d\t%d%s", passed, failed, packages, unfinished, repeating ? fmt.tprintf("\t%d", flaky) : "")
	} else {
		tested := len(projects) - left_out
		totals := repeating ? fmt.tprintf("%d passed, %d failed, %d flaky", passed, failed, flaky) : fmt.tprintf("%d passed, %d failed", passed, failed)
		fmt.printfln("=== %s, in %d project%s", totals, tested, tested == 1 ? "" : "s")
		if len(wrong) > 0 do fmt.printfln("not right: %s", strings.join(wrong[:], ", "))
	}
	return len(wrong) > 0 ? 1 : 0
}

// `sloppy test` in a project: each package's tests, one package at a time, each in its own run of this compiler, since one run builds one program.
@(private = "file")
run_project_tests :: proc(options: Options) -> int {
	root := find_project_root(".")
	if root == "" {
		if below := projects_under("."); len(below) > 0 {
			fmt.eprintfln("sloppy: there's no `sloppy.scoop` here or above, so there's no one project to test. There %s below, in `%s`%s: `sloppy test ./...` tests %s.", len(below) == 1 ? "is one" : fmt.tprintf("are %d", len(below)), below[0], len(below) == 1 ? "" : " and beside it", len(below) == 1 ? "it" : "them all")
			return 1
		}
		fmt.eprintln("sloppy: there's no `sloppy.scoop` here or above, so there's no project to test. Name a file or directory.")
		return 1
	}
	flags := make([dynamic]string)
	append(&flags, os.args[0], "test")
	if options.release do append(&flags, "--release")
	if options.sanitize do append(&flags, "--sanitize")
	if options.tsan do append(&flags, "--tsan")
	if options.show_time do append(&flags, "--time")
	if machine do append(&flags, "--machine")
	if test_counters do append(&flags, "--counters")
	if test_bench do append(&flags, "--bench")
	if test_filter != "" do append(&flags, "--only", test_filter)
	for name in test_tags do append(&flags, "--tag", name)
	for name in test_except_tags do append(&flags, "--except-tag", name)
	if options.timeout_given do append(&flags, "--timeout", fmt.aprintf("%d", options.timeout))
	if options.jobs > 1 do append(&flags, "--jobs", fmt.aprintf("%d", options.jobs))
	if test_repeat > 1 do append(&flags, "--repeat", fmt.aprintf("%d", test_repeat))
	if watch_inputs_fd >= 0 do append(&flags, "--watch-inputs", fmt.aprintf("%d", watch_inputs_fd))
	// Each package says what changed in it and what ran, and what's said is for the whole project, so whether that fails the run is decided here.
	if since_rev != "" do append(&flags, "--since", since_rev)
	if since_strict do append(&flags, "--no-untested")

	package_dirs := package_dirs_under(shown_path(root))
	note_project_inputs(package_dirs)
	note_rerun_inputs(".")
	// If the manifest has something wrong, an editor hears it from each package's run, which reads it too.
	_, manifest, manifest_ok := project_test_section(".", loudly = !machine)
	if !manifest_ok && !machine do return 1
	watched := watch_inputs_fd >= 0
	layers, planned := plan_test_layers(root, manifest, package_dirs, watched)
	if !planned do return 1
	name_test_run()
	since_report := since_rev != "" ? since_project_begin() : ""
	if project_has_run_fixtures(package_dirs) do start_test_broker()
	defer stop_test_broker()

	passed, failed, flaky, unfinished := 0, 0, 0, 0
	ran := make(map[string]bool)
	blame := make([dynamic]string) // a line for each layer that something went wrong in
	each_layer: for layer, at in layers {
		layer_failed, layer_flaky := 0, 0
		blamed := make([dynamic]string)
		if machine && layer.name != "" && len(layer.packages) > 0 do fmt.printfln("layer\t%s", layer.name)
		for pkg in layer.packages {
			dir := pkg.dir
			ran[dir] = true
			command := make([dynamic]string)
			append(&command, ..flags[:])
			for name in pkg.files do append(&command, "--test-file", name)
			append(&command, dir)
			run := run_child(command[:], capture = true)
			if run.cant_start != "" {
				fmt.eprintfln("sloppy: can't run %s: %s", command[0], run.cant_start)
				return 1
			}
			stdout, stderr := run.stdout, run.stderr
			if machine {
				fmt.printfln("package\t%s", machine_text(dir))
				// Only this run prints a summary, at the end.
				for line in strings.split_lines(strings.trim_right(string(stdout), "\n")) {
					if line != "" && !strings.has_prefix(line, "summary\t") do fmt.println(line)
				}
			} else {
				if layer.name != "" do fmt.printfln("== %s: %s", layer.name, dir)
				else do fmt.printfln("== %s", dir)
				fmt.print(string(stdout))
			}
			fmt.eprint(string(stderr))
			exit_if_told_to_stop()
			good, bad, unsure, summarized := test_summary(string(stdout))
			passed += good
			failed += bad
			flaky += unsure
			layer_failed += bad
			layer_flaky += unsure
			didnt_finish := !summarized || run.code != 0 && bad + unsure == 0
			if didnt_finish do unfinished += 1
			if bad + unsure > 0 || didnt_finish do append(&blamed, dir)
		}
		if len(blamed) == 0 do continue
		if layer.name != "" {
			where_ := strings.join(blamed[:], ", ")
			wrong := layer_failed > 0 ? fmt.tprintf("%d failed", layer_failed) : ""
			if layer_flaky > 0 do wrong = fmt.tprintf("%s%s%d flaky", wrong, wrong != "" ? ", " : "", layer_flaky)
			append(&blame, wrong != "" ? fmt.aprintf("%s: %s (%s)", layer.name, wrong, where_) : fmt.aprintf("%s: didn't finish (%s)", layer.name, where_))
		}
		// Someone watching wants the first failure soon; CI wants all of them.
		if !watched do continue
		left := make([dynamic]string)
		for later in layers[at + 1:] do if len(later.packages) > 0 do append(&left, later.name)
		if len(left) > 0 && !machine do append(&blame, fmt.aprintf("%s wasn't run, as `%s` comes first", strings.join(left[:], ", "), layer.name))
		break each_layer
	}
	packages := len(ran)
	// Its hosts end first, since one can fail as it ends: a task of its scope panicked while tests had what it gave, and it's said why.
	fixture_failed := stop_test_broker()
	if fixture_failed && !machine do append(&blame, "a fixture for the whole run failed, as it said above")
	if machine do fmt.printfln("summary\t%d\t%d\t%d\t%d%s", passed, failed, packages, unfinished, test_repeat > 1 ? fmt.tprintf("\t%d", flaky) : "")
	if packages == 0 {
		if since_report != "" do os.remove(since_report)
		if test_filter == "" && len(test_tags) + len(test_except_tags) == 0 {
			if !machine do fmt.println(len(test_layers) > 0 ? "no tests in what was asked for" : "no tests in this project")
			return 0
		}
		// As for one package: what was asked for chose nothing, which is said with each thing asked, and fails.
		message, help := nothing_chosen(planned_tags)
		fmt.eprintfln("sloppy: %s.%s", message, help != "" ? fmt.tprintf(" %s", help) : "")
		return 1
	}
	if !machine {
		for line in blame do fmt.println(line)
		fmt.printf("%s, in %d package%s", say_totals(passed, failed, flaky), packages, packages == 1 ? "" : "s")
		if unfinished > 0 do fmt.printf(", and %d that didn't finish", unfinished)
		fmt.println()
	}
	code := failed > 0 || flaky > 0 || unfinished > 0 || fixture_failed ? 1 : 0
	if since_report != "" {
		dirs, _ := slice.map_keys(ran)
		return since_project_end(since_report, dirs, package_dirs, code, options)
	}
	return code
}

// `3 passed, 1 failed`, on the last line of what a test run printed, or its `summary` line. With `--repeat` it's `3 passed, 1 failed, 2 flaky`,
// and the summary line's sixth field.
@(private = "file")
test_summary :: proc(output: string) -> (passed, failed, flaky: int, ok: bool) {
	trimmed := strings.trim_right_space(output)
	last := trimmed[strings.last_index_byte(trimmed, '\n') + 1:]
	if machine {
		fields := strings.split(last, "\t")
		if len(fields) < 3 || fields[0] != "summary" do return 0, 0, 0, false
		good, good_ok := strconv.parse_int(fields[1])
		bad, bad_ok := strconv.parse_int(fields[2])
		unsure := 0
		if len(fields) >= 6 do unsure, _ = strconv.parse_int(fields[5])
		return good, bad, unsure, good_ok && bad_ok
	}
	words := strings.fields(last)
	repeated := len(words) == 6 && words[3] == "failed," && words[5] == "flaky"
	if (len(words) != 4 || words[3] != "failed") && !repeated || words[1] != "passed," do return 0, 0, 0, false
	good, good_ok := strconv.parse_int(words[0])
	bad, bad_ok := strconv.parse_int(words[2])
	unsure, unsure_ok := 0, true
	if repeated do unsure, unsure_ok = strconv.parse_int(words[4])
	return good, bad, unsure, good_ok && bad_ok && unsure_ok
}

// The totals of a run, said as a test program says them, with how many were flaky when tests were run more than once.
@(private = "file")
say_totals :: proc(passed, failed, flaky: int) -> string {
	return test_repeat > 1 ? fmt.tprintf("%d passed, %d failed, %d flaky", passed, failed, flaky) : fmt.tprintf("%d passed, %d failed", passed, failed)
}

// Which run of the tests this is, for anything a test leaves that outlasts it, such as a database copy on a server a `--watch` keeps: the next run can tell
// what isn't its own. The outermost `sloppy test` sets it, so a project's packages and a run's `--jobs` are all one run.
name_test_run :: proc() {
	if os.get_env("SLOPPY_TEST_RUN", context.temp_allocator) == "" do posix.setenv("SLOPPY_TEST_RUN", fmt.ctprintf("%d", posix.getpid()), true)
}

// What a program is called: `.` needs its real name, and the same relative path means something else in another directory.
@(private = "file")
program_name :: proc(path: string) -> string {
	whole := path
	if path_is_dir(path) && !filepath.is_abs(path) {
		cwd, _ := os.get_working_directory(context.allocator)
		whole = fmt.aprintf("%s/%s", cwd, path)
	}
	cleaned, _ := filepath.clean(whole)
	// Otherwise every project's program would be called `src`.
	if path_is_dir(cleaned) {
		root := find_project_root(cleaned)
		if root != "" && root != cleaned && project_source(root) == cleaned do return filepath.base(root)
	}
	return strings.trim_suffix(filepath.base(cleaned), ".slop")
}

// The size of the section of a 64-bit little-endian ELF file called `name`, from its section headers, or -1 if it has none.
elf_section_size :: proc(elf: []byte, name: string) -> int {
	read :: proc(b: []byte, at, size: int) -> (int, bool) {
		if at < 0 || at + size > len(b) do return 0, false
		n := 0
		for i := size - 1; i >= 0; i -= 1 do n = n << 8 | int(b[at + i])
		return n, true
	}
	if len(elf) < 64 || string(elf[:4]) != "\x7fELF" || elf[4] != 2 || elf[5] != 1 do return -1
	headers, _ := read(elf, 0x28, 8)
	size, _ := read(elf, 0x3A, 2)
	count, _ := read(elf, 0x3C, 2)
	names_index, _ := read(elf, 0x3E, 2)
	names, names_ok := read(elf, headers + names_index * size + 0x18, 8)
	if !names_ok || size < 0x28 do return -1
	for i in 0 ..< count {
		at := headers + i * size
		offset, offset_ok := read(elf, at, 4)
		bytes, bytes_ok := read(elf, at + 0x20, 8)
		start := names + offset
		if !offset_ok || !bytes_ok || start < 0 || start + len(name) + 1 > len(elf) do continue
		if string(elf[start:start + len(name)]) == name && elf[start + len(name)] == 0 do return bytes
	}
	return -1
}

on_path :: proc(program: string) -> bool {
	for dir in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) {
		if dir != "" && path_exists(fmt.tprintf("%s/%s", dir, program)) do return true
	}
	return false
}

// `sloppy run NAME`, for an entry in the `run` table of the nearest `sloppy.scoop`: its path, with its `args` before what was typed. It runs in the
// project's root, as a package manager's scripts do, so its paths are the project's, and SLOPPY_FROM says where it was typed. A word that could be a
// path is one: anything with a `/`, ending in `.slop`, or `.`. An entry wins over a file or directory of the same name, which `./NAME` still reaches.
run_entry :: proc(word: string, typed: []string) -> (path: string, args: []string) {
	if word == "." || word == ".." || strings.contains(word, "/") || strings.has_suffix(word, ".slop") do return word, typed
	root, manifest, ok := project_test_section(".", loudly = true)
	if !ok && root != "" do os.exit(1)
	for entry in manifest.entries {
		if entry.name != word do continue
		file := project_marker(root)
		if missing_entry(file, root, entry) {
			say_errors(file)
			os.exit(1)
		}
		here, _ := os.get_working_directory(context.allocator)
		if posix.chdir(strings.clone_to_cstring(root)) != .OK {
			fmt.eprintfln("sloppy: can't go to %s, the project's root, to run `%s`: %s", root, word, posix.strerror(posix.errno()))
			os.exit(1)
		}
		posix.setenv("SLOPPY_FROM", strings.clone_to_cstring(here), true)
		all := make([dynamic]string, 0, len(entry.args) + len(typed))
		append(&all, ..entry.args)
		append(&all, ..typed)
		return entry.path.text, all[:]
	}
	if path_exists(word) do return word, typed
	marker, _ := filepath.join({root, "sloppy.scoop"}, context.temp_allocator)
	if root == "" {
		fmt.eprintfln("sloppy: there's no `%s` here, and no `sloppy.scoop` above with a `%s` table to name it.", word, RUN_KEY)
	} else if len(manifest.entries) == 0 {
		fmt.eprintfln("sloppy: there's no `%s` here, and %s has no `%s` table to name it.", word, shown_path(marker), RUN_KEY)
	} else {
		names := make([dynamic]string, context.temp_allocator)
		for entry in manifest.entries do append(&names, entry.name)
		fmt.eprintfln("sloppy: there's no `%s` here, or in the `%s` table of %s, which has `%s`.", word, RUN_KEY, shown_path(marker), strings.join(names[:], "`, `", context.temp_allocator))
	}
	os.exit(1)
}
