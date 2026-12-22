#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:thread"
import "core:time"

USAGE :: `usage: sloppy check [--time] [--machine] [--stdin-as FILE] PATH
       sloppy run [--watch] [--release] [--sanitize] [--tsan] [--backend NAME] [--time] PATH [ARGS...]
       sloppy test [--only TEXT] [--layer NAME]... [--tag NAME]... [--watch] [--timeout SECONDS] [--jobs N] [--report WHERE]... [FLAGS] [PATH]
       sloppy build [--release] [--static] [--no-packed-relocs] [-g] [--sanitize] [--time] [--target TRIPLE] [--backend NAME] [-o OUT] PATH
       sloppy debug PATH [ARGS...] | --pid PID | --remote HOST:PORT FILE
       sloppy emit-c [--tests] PATH
       sloppy emit-ll --c-sigs FILE [--tests] PATH
       sloppy loops [--std] [--machine] PATH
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
	lab_emitter, lab_plugin: string,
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
	rules:     bool, // the program of a program's rules, which is other C than the program's and so is kept apart from it: see `rule_runner.odin`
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
	bump: Bump
	batch := command != "lsp" && command != "__test-broker" && command != "clean" && !slice.contains(args, "--watch")
	context.allocator = batch ? bump_allocator(&bump) : context.allocator
	context.temp_allocator = batch ? context.allocator : context.temp_allocator
	if command == "emit-ll" do os.exit(run_emit_ll(args[1:]))
	if command == "__page-facts" do os.exit(run_page_facts(args[1:]))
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
	keep_listings = batch && (is_query_command(command) || slice.contains([]string{"check", "build", "run", "test", "emit-c", "debug", "loops", "lint"}, command))
	if command == "help" do run_help(args[1:])
	if command == "--help" || command == "-h" do show_help()
	if help := command_help(command); help != nil && asks_for_help(command, args[1:]) {
		print_command_help(help)
		os.exit(0)
	}
	if command == "fmt" do os.exit(run_fmt(args[1:]))
	if command == "doc" do os.exit(run_doc(args[1:]))
	if command == "reference" do os.exit(run_reference())
	if command == "fix" do os.exit(run_fix(args[1:]))
	if command == "lint" do os.exit(run_lint(args[1:]))
	if command == "version" || command == "--version" do show_version()
	if command == "clean" do os.exit(run_clean(args[1:]))
	if is_query_command(command) do os.exit(run_query(command, args[1:]))
	if command == "lsp" do os.exit(run_lsp(args[1:]))
	if command == "__test-broker" do os.exit(run_test_broker(args[1:]))
	if command == "test" {
		for arg, i in args[1:] {
			if arg == "..." || strings.has_suffix(arg, "/...") do os.exit(run_tests_below(args, i + 1))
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
	emit_tests := false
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
			if i >= len(args) do command_needs(command, "`--backend` needs `native`, `llvm` or `c` after it")
			backend = backend_named(command, args[i])
			i += 1
		case "--machine": machine = true
		case "--tests":
			if command != "emit-c" do no_such_flag(command, arg)
			emit_tests = true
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
	// What's reported is the release build's loops, and each says where it came from as it would for a debugger: LLVM's, strictly.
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
	// A strict build sanitizes and writes `-g` through the LLVM writer (see backend_lab_sanitize.odin), and a watcher gives its child those flags.
	// Another target and `--static` are strict with the kit's runtime for them: see choose_backend.
	lab_supported := LAB_HOST && (ODIN_ARCH == .amd64 || ir_only_build) && (cross_target == "" || lab_target.triple != "") &&
	                 (!options.release || ir_only_build) && (!options.symbols || ir_only_build) && (!options.sanitize && !options.tsan || ir_only_build) && (!options.static || lab_static)
	// As stock: `--tsan` is a build of its own, and wins over `--sanitize`.
	if ir_only_build do lab_sanitizer = options.tsan ? "thread" : options.sanitize ? "address" : ""
	// `--backend c` is the C generator alone, and the kit's backends write with the kit's writer.
	if backend != .C && (ir_only_build || command == "build" && !program_limited) {
		if backend == .Default do options.lab_emitter = os.get_env("SLOPPY_LAB_EMITTER", context.allocator)
		options.lab_plugin = backend_plugin
		if ir_only_build && (!lab_supported || options.lab_plugin == "" || options.lab_emitter != "") {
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
	if path == "" && command == "test" do os.exit(run_project_tests(options))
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
	// A sanitized build has lines even with --release, as stock's does (-g1), for its reports.
	lab_line_tables = ir_only_build && (!options.release || options.symbols || lab_sanitizer != "")
	lab_frame_names = lab_line_tables && (ir_only_symbols || options.release || lab_sanitizer != "")
	lab_unpacked = options.unpacked
	// A program built to run leaves its tests out, and so the scenarios of its `.feature` files.
	features_bound = command == "check" || command == "test" || emit_tests
	features_required = command == "test"

	lab_stage_on, lab_stage_at = ir_runtime != "" && options.show_time, time.tick_now()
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
	case "emit-c", "build", "run", "test", "debug", "loops":
		check_program(file)
		if lab_supported && options.lab_emitter == "" do rule_plugin = options.lab_plugin
		if ir_runtime != "" {
			// As a build through C does, once a day: a strict build is the default, and without this nothing would ever prune the cache.
			// A cache that isn't there yet has nothing to prune, and the stamp couldn't be written in it.
			if base := cache_dir(); base != "" && path_is_dir(base) do prune_cache_if_due(base)
			lab_stage("check")
			lab_ir_rules(file)
			lab_stage("rules")
			if remembered := passes_path_of(path); remembered != "" && os.get_env("SLOPPY_LAB_IN_TURN", context.temp_allocator) != "1" {
				lab_ir_passes_path = fmt.aprintf("%s-strict", remembered)
			}
			// What's wrong in what it reaches, which no lowering says. A test program starts from its tests, as stock's does. A build that
			// starts its passes where the last one did walks without the codecs, and leaves the walk with them to its copy: see
			// `lab_ir_walks_cheaply`.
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
			if command == "test" {
				test_cover = test_since || os.get_env("SLOPPY_TEST_SELECT", context.temp_allocator) != ""
				run_test_program(file, path, lab_ir_test_build(file, path, ir_runtime, options), options)
			}
			output := options.output
			if output == "" {
				output = command == "run" || command == "debug" ? ir_run_path(path, ir_runtime, options) : fmt.aprintf("./%s", program_name(path))
				// As the C path says it, before the linker would.
				if command == "build" && path_is_dir(output) {
					fmt.eprintfln("sloppy: can't write %s: there's a directory with that name. Say where it should go with `-o`.", output)
					os.exit(1)
				}
			}
			if err := lab_ir_build(file, ir_runtime, options.lab_plugin, output, options.show_time, options.release); err != "" {
				// The program's own mistakes in its C imports, said as the checker's are.
				if err == LAB_IR_REPORTED || program_has_errors(file) do stop_on_errors(file)
				fmt.eprintln(backend_problem("IR-only build", err))
				os.exit(1)
			}
			if command == "run" do run_built(output, program_args)
			else if command == "debug" do os.exit(debug_program(output, program_args))
			else if command == "loops" do os.exit(report_loops(loops_ir_text))
			else if options.output == "" do fmt.println(output)
			return
		}
		refuse_c_path(command)
		run_pending_rules(file)
		if command == "test" do note_rerun_inputs(path)
		write_watch_inputs(path)
		stop_on_errors(file)
		// `emit-c` prints C for people to read, so it keeps each position inline where it's used.
		positions_apart = !options.release && command != "emit-c"
		debug_lines = options.symbols
		// As `strip` in `compile`.
		merge_closures = options.release && !options.symbols && !options.sanitize && !options.tsan
		if command == "test" && since_identities_out != "" do since_write_identities(file, since_identities_out)
		test_cover = command == "test" && (test_since || os.get_env("SLOPPY_TEST_SELECT", context.temp_allocator) != "")
		if command == "build" && !program_limited {
			if options.lab_emitter != "" && options.lab_plugin != "" {
				fmt.eprintln("choose either SLOPPY_LAB_EMITTER or SLOPPY_LAB_PLUGIN")
				os.exit(1)
			}
			if (options.lab_emitter != "" || options.lab_plugin != "") && !lab_supported {
				fmt.eprintln("the backend lab requires an ordinary Linux x86-64 debug build")
				os.exit(1)
			}
		}
		lab_enabled = options.lab_emitter != "" || options.lab_plugin != ""
		lab_early = options.lab_plugin != "" && os.get_env("SLOPPY_LAB_LATE", context.temp_allocator) != "1"
		lab_gaps = lab_enabled && os.get_env("SLOPPY_LAB_GAPS", context.temp_allocator) == "1"
		if options.lab_plugin != "" && os.get_env("SLOPPY_LAB_IN_TURN", context.temp_allocator) != "1" do passes_path = passes_path_of(path)
		if options.lab_plugin != "" {
			switch os.get_env("SLOPPY_LAB_KEEP", context.temp_allocator) {
			case "off":
			case "check": lab_keep, lab_kept_path = .Check, fmt.aprintf("%s-check", lab_kept_path_of(path))
			case: lab_keep, lab_kept_path = .Reuse, lab_kept_path_of(path)
			}
		}
		c_source := generate_c(file, command == "test" || emit_tests ? .Tests : .Program)
		lab_enabled, lab_early, lab_gaps = false, false, false
		passes_path = ""
		lab_keep, lab_kept_path = .Off, ""
		ask_instance_rules(file)
		stop_on_errors(file)
		if options.show_time do fmt.eprintfln("checked and generated in %v", time.tick_since(started))
		if command == "emit-c" {
			fmt.print(c_source)
			return
		}
		compile_started := time.tick_now()
		// As `go build` does: `srv.slop` becomes `./srv`.
		built_here := command == "build" && options.output == ""
		if built_here {
			options.output = fmt.aprintf("./%s", program_name(path))
			if path_is_dir(options.output) {
				fmt.eprintfln("sloppy: can't write %s: there's a directory with that name. Say where it should go with `-o`.", options.output)
				os.exit(1)
			}
		}
		enter_phase(.C_Compiler)
		binary := compile(path, c_source, options)
		lab_saving_wait()
		enter_phase(.Other)
		if options.show_time {
			fmt.eprintfln("compiled in %v", time.tick_since(compile_started))
			if c_files_total > 0 do fmt.eprintfln("  %d of %d C files compiled, and the rest kept from before", c_files_compiled, c_files_total)
			if linked_total > 0 do fmt.eprintfln("  %d of %d linked C files compiled, and the rest kept from before", linked_compiled, linked_total)
			print_phases()
		}
		if built_here do fmt.println(options.output)
		if command == "build" do return
		if command == "loops" do os.exit(report_loops(c_source))
		if command == "run" {
			run_built(binary, program_args)
			return
		}
		if command == "debug" do os.exit(debug_program(binary, program_args))
		run_test_program(file, path, binary, options)
	case:
		usage()
	}
	if options.show_time {
		fmt.eprintfln("%v", time.tick_since(started))
		print_phases()
	}
	say_not_built()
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
	// Stock's program is built for `--machine`. The strict one is told, as a pair, as its other arguments are.
	if machine && ir_only_build do append(&chosen, "--machine", "1")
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
		code := run_test_shards(path, chosen[:], options)
		os.exit(since_finish(path, run_fixtures_ended(code), options))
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
		os.exit(since_finish(path, 124, options))
	}
	os.exit(since_finish(path, run.code, options))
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

// With _GNU_SOURCE, clang spends about half its frontend time on glibc's math.h for a tiny program.
// Match only the plain preamble: an extern or library header can rely on math.h, as can the
// generated C for float remainder and decimal conversion. Keep the newline for debug locations.
DEBUG_HEADERS :: "#include <math.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include \"sloppy.h\"\n"
DEBUG_ENDS :: "#define SL_LIBRARY_ENDS() do { } while (0)\n\n"

single_debug_source :: proc(source, source_dir: string) -> string {
	if source[:c_layout.includes_end] != DEBUG_HEADERS + DEBUG_ENDS || strings.contains(source, "fmod") || strings.contains(source, "isfinite") do return source
	if len(c.user_ast.links) > 0 do return source
	for pkg in c.packages do if pkg.ast == nil || len(pkg.ast.links) > 0 do return source
	if !plain_debug_headers(source_dir, "") do return source
	return source[len("#include <math.h>"):]
}

plain_debug_headers :: proc(source_dir, allowed: string) -> bool {
	if os.get_env("CPATH", context.temp_allocator) != "" || os.get_env("C_INCLUDE_PATH", context.temp_allocator) != "" || len(c.libraries) > 0 do return false
	// -I can also shadow indirect includes, e.g. string.h includes strings.h
	// under _GNU_SOURCE. Don't try to enumerate libc's top-level headers.
	entries, err := read_directory(source_dir, context.temp_allocator)
	if err != nil do return false
	for e in entries {
		if strings.has_suffix(e.name, ".h") && e.name != allowed do return false
		switch e.name {
		case "bits", "sys", "gnu", "linux", "asm", "asm-generic": return false
		}
	}
	return !path_exists(fmt.tprintf("%s/sloppy.h", root_package_dir()))
}

// Generated code is compiled on its own; the runtime is built once at -O2, so even -O0 programs get a fast one. `--release` compiles the runtime in with the
// program instead, which takes longer and is bigger, but the two can then inline into each other.
compile :: proc(path, c_source: string, options: Options) -> string {
	if ir_only_build {
		fmt.eprintln("IR-only build: attempted to invoke the C compiler")
		os.exit(1)
	}
	cc := os.get_env("SLOPPY_CC", context.allocator)
	wasm := wasm_target()
	if wasm {
		if cc == "" do cc = wasi_clang()
		// `getpid` is how SQL connections tell they were made before a fork. WASI never forks, so libc's stand-in, which returns 42, is enough.
		// The regex and gzip libraries leave a parse with `longjmp`, which WASM only has through exception handling. This is the legacy proposal's,
		// which browsers and Node run and Asyncify can rewrite: Asyncify crashes on the newer one's `try_table`, and wasmtime only runs that one.
		cc = strings.concatenate({cc, " --target=wasm32-wasip1 -D_WASI_EMULATED_GETPID -mllvm -wasm-enable-sjlj"})
	} else if cross_target != "" {
		if cc == "" || !strings.contains(cc, "zig") do cc = zig_cc()
		cc = strings.concatenate({cc, " -target ", cross_target})
	} else if cc == "" {
		cc = "clang"
	}
	cc_words := strings.fields(cc)
	if !on_path(cc_words[0]) && !(strings.contains_rune(cc_words[0], '/') && path_exists(cc_words[0])) {
		if os.get_env("SLOPPY_CC", context.temp_allocator) == "" do fmt.eprintln("sloppy: there's no `clang` on the PATH to compile the program's C with. Install clang, or set SLOPPY_CC to another C compiler, as in `SLOPPY_CC=gcc`.")
		else do fmt.eprintfln("sloppy: SLOPPY_CC says to compile with `%s`, and there's no such program. Install it, or set SLOPPY_CC to a C compiler that's there.", cc_words[0])
		os.exit(1)
	}

	// Only a test program with a `sim test` gets a runtime and libraries with the simulation, and the socket calls that go through it. So it has its own, as a
	// sanitized build does, and every other program is built from exactly what it was.
	simulated := false
	if options.tests {
		for test in c.user_ast.tests do simulated = simulated || test.is_sim
	}
	base := cache_dir()
	if base == "" {
		fmt.eprintln("sloppy: there's nowhere to keep what's compiled, as neither HOME nor XDG_CACHE_HOME is set. Set XDG_CACHE_HOME to a directory for it.")
		os.exit(1)
	}
	cache := fmt.aprintf("%s/%x", base, cache_key(cc, options.sanitize ? "s" : "", options.tsan ? "t" : "", options.symbols ? "g" : "", simulated ? "sim" : "", SECTION_FLAGS[0], SECTION_FLAGS[1]))
	if cross_target != "" do cache = fmt.aprintf("%s-%s", cache, cross_target) // objects for one target are no use for another
	if err := hold_cache_dir(cache); err != nil {
		fmt.eprintfln("sloppy: can't create %s: %s", cache, os.error_string(err))
		os.exit(1)
	}
	prune_cache_if_due(base)

	sanitize_flags: []string = options.sanitize ? {"-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-fno-sanitize-recover=undefined"} : {}
	if options.tsan do sanitize_flags = {"-fsanitize=thread", "-fno-omit-frame-pointer"}
	// `zig cc` turns on UBSan by default in debug builds. Generated code already checks what the language promises.
	if !options.sanitize && !options.tsan && strings.contains(cc, "zig") do sanitize_flags = {"-fno-sanitize=undefined"}
	if simulated {
		with_simulation := make([dynamic]string)
		append(&with_simulation, ..sanitize_flags)
		append(&with_simulation, "-DSL_SIM")
		sanitize_flags = with_simulation[:]
	}

	// A build for a debugger has its own runtime and libraries, without debugging information, so that stepping stays in what someone wrote.
	cc_info := C_Compiler{cache, cc_words, sanitize_flags, options.symbols ? "-g0" : "-g"}
	// A package maker (`run`) or a literal checker can use a cheaper
	// runtime and Unicode library on a cold check. SQL's indexer can spend
	// seconds in the runtime, so it gets the optimised one, as applications do.
	mapper_build := program_limited && strings.contains(path, MAPPER_DIR) && !options.release && !options.symbols && !options.sanitize && !options.tsan
	fast_mapper := mapper_build && (options.output == "" || strings.contains(path, LITERAL_DIR))
	plain_mapper := fast_mapper
	if plain_mapper {
		for pkg in c.packages {
			if len(pkg.ast.includes) > 0 || len(pkg.ast.links) > 0 || pkg.lib != nil && pkg.lib.c_name != "" do plain_mapper = false
		}
	}
	write_once(fmt.aprintf("%s/sloppy.h", cache), RUNTIME_H)
	// A check alone needn't put SQL and decimal headers in the cache.
	// With any C of the provider's own, even a transitive include can need them.
	if !plain_mapper {
		write_once(fmt.aprintf("%s/sloppy_pg.h", cache), RUNTIME_PG_H)
		write_once(fmt.aprintf("%s/sloppy_sqlite.h", cache), RUNTIME_SQLITE_H)
		write_once(fmt.aprintf("%s/sloppy_db.h", cache), RUNTIME_DB_H)
	}
	if !plain_mapper || program_uses_decimal() do write_once(fmt.aprintf("%s/sl_decimal.h", cache), RUNTIME_DECIMAL_H)
	// The runtime's and `http`'s, and nothing a program includes.
	write_once(fmt.aprintf("%s/sloppy_vector.h", cache), RUNTIME_VECTOR_H)
	write_included_headers(cache)
	runtime_src := fmt.aprintf("%s/sloppy.c", cache)
	write_once(runtime_src, RUNTIME_C)
	runtime_obj := fmt.aprintf("%s/sloppy.o", cache)
	if !options.release do runtime_obj = compile_once(cc_info, runtime_src, runtime_obj, {"-fwrapv", "-DSL_TRACE"}, fast_mapper)

	// Headers and helpers are found next to the source. `link` adds a C file, a library, or `pkg:name` for pkg-config. A directory's
	// files are all directly in it, so its paths mean the same whichever file wrote them.
	// Both are whole and cleaned, so `build src` and `build /x/src` are one program with one set of objects. A path through a symbolic link is
	// another path, and so another program, as nothing resolves links here.
	whole := path
	if !filepath.is_abs(whole) {
		cwd, _ := os.get_working_directory(context.allocator)
		whole = fmt.aprintf("%s/%s", cwd, whole)
	}
	whole, _ = filepath.clean(whole)
	source_dir := path_is_dir(path) ? whole : filepath.dir(whole)

	// What's built for each program is in a directory of its own, so what nothing has built for a while can go: see cache.odin.
	name := program_name(path)
	source_hash := hash.fnv64a(transmute([]u8)strings.concatenate({whole, options.tests ? "\x00test" : "", options.rules ? "\x00rules" : ""}))
	program_dir := fmt.aprintf("%s/programs/%s-%x", cache, name, source_hash)
	if err := hold_cache_dir(program_dir); err != nil {
		fmt.eprintfln("sloppy: can't create %s: %s", program_dir, os.error_string(err))
		os.exit(1)
	}
	// Another build of this program, as another check making the same package, waits until this one's binary is in place: see `hold_program_dir`.
	building := hold_program_dir(program_dir)
	generated := fmt.aprintf("%s/%s%s.c", program_dir, name, options.release ? "-release" : "")
	c_program_dir, c_program_name = program_dir, name
	// Stripping loses nothing a panic says: it names its file and line from `sl_where`, in the program's own text.
	strip := mapper_build || options.release && !options.symbols && !options.sanitize && !options.tsan
	// A debug build's C is split into files compiled at once. A small release build's stays one file, so everything can inline into
	// everything else. A big one's is split too where clang and lld can link it as ThinLTO: each file is then optimised on its own core
	// and still inlines the others' functions and the runtime's, which is one of the files. As one file, a program of dbui's size took
	// a core nearly two minutes.
	files := c_file_count(c_source, options.release)
	c_source := c_source
	write_checks :: proc(source: string, checks: []Outside_Check) -> string {
		return strings.concatenate({source[:c_layout.tail], outside_text(checks), source[c_layout.tail:]})
	}
	if len(c_layout.outside) > 0 && (files <= 1 || !c_layout.lab || options.release) {
		c_source = write_checks(c_source, c_layout.outside[:])
		clear(&c_layout.outside)
	}
	// Even a small maker can compile alongside the runtime. The last
	// file is only positions; give a checker two files of code, not one.
	// Leave the split alone for a provider with C of its own: a header
	// may have static state that shouldn't be copied into a second file.
	if plain_mapper && files <= 2 do files += 1
	// A rules program with one code file and an empty positions file is
	// cheaper built as one translation unit: no empty C job, and one clang
	// invocation instead of separate compile and link runs.
	// Native rules need the splitter for hidden symbols and omitted bodies.
	if options.rules && options.lab_plugin != "" do files = max(files, 2)
	else if options.rules && files == 2 && c_split_size() == 0 do files = 1
	thin := options.release && files > 1 && links_thin(cc, options)
	if options.release && !thin do files = 1
	if thin {
		runtime_flags := make([dynamic]string)
		append(&runtime_flags, "-fwrapv", "-flto=thin")
		if !strip do append(&runtime_flags, "-DSL_TRACE")
		if program_uses_tasks() do append(&runtime_flags, "-fstack-clash-protection")
		else do append(&runtime_flags, "-DSLOPPY_NO_TASKS")
		if strip do append(&runtime_flags, "-g0", "-fno-asynchronous-unwind-tables")
		runtime_obj = fmt.aprintf("%s/sloppy-thin%s%s.o", cache, strip ? "-stripped" : "", program_uses_tasks() ? "" : "-no-tasks")
		compile_once(cc_info, runtime_src, runtime_obj, runtime_flags[:])
	}
	shim: Lab_Small_Import
	entry_source := ""
	if files == 1 {
		// Unused C still changes what gcc inlines in the rest of the file: with the atomic writes and temporary files in it, a plain server's code grew 320 bytes.
		if options.release do write_atomic(generated, program_uses_tasks() ? "" : "#define SLOPPY_NO_TASKS\n", program_uses_atomic_or_temp() ? "" : "#define SL_NO_ATOMIC_OR_TEMP\n", runtime_include_line("sloppy.c"), c_source)
		else if ODIN_OS == .Linux && cc == "clang" && !options.symbols && len(sanitize_flags) == 0 {
			source := single_debug_source(c_source, source_dir)
			// Only the form without math.h passed the plain preamble,
			// library, link and header shadowing checks above.
			plain_debug := len(source) < len(c_source)
			if !plain_debug && options.lab_plugin != "" {
				shim = lab_small_import(c_source, source_dir)
			}
			// The closed native entry only inspects this source in memory.
			// Wait for that decision before publishing a C translation unit.
			if options.lab_plugin != "" && (plain_debug || shim.name != "") {
				entry_source = source
			} else do write_atomic(generated, source)
		} else do write_atomic(generated, c_source)
	}
	binary := options.output != "" ? options.output : fmt.aprintf("%s/%s%s", program_dir, name, options.release ? "-release" : "")
	link_args := make([dynamic]string)
	entry_object := ""
	split: ^C_Split
	writing: Lab_Writing
	direct: map[string]Lab_Direct // what writing's bodies do themselves
	if options.lab_emitter != "" || options.lab_plugin != "" {
		// A rules helper can share the application's name. Keep its dump
		// and object distinct when enumerating the program cache for replay.
		stem := options.rules ? "lab-rules" : "lab"
		input, object := "in-memory", fmt.aprintf("%s/%s.o", program_dir, stem)
		module, lowered, total := lab_module()
		os.remove(object)
		dump := os.get_env("SLOPPY_LAB_DUMP", context.temp_allocator) == "1"
		if options.lab_emitter != "" || dump {
			input = fmt.aprintf("%s/%s.json", program_dir, stem)
			write_atomic(input, lab_json(module))
		}
		if options.lab_plugin != "" {
			if len(module.functions) != 0 {
				// Only the single-file plain driver below can still read the instructions.
				small := entry_source != ""
				// The rest of a big build only needs the names of what it writes.
				beside := files > 1 && !options.release && len(c_source) >= SPLIT_BYTES &&
				          context.allocator.procedure == bump_allocator(nil).procedure && os.get_processor_core_count() > 1
				if files > 1 do direct = lab_use_direct()
				module.direct = &direct
				writing.module, writing.plugin = module, options.lab_plugin
				writing.show_time, writing.consume_code = options.show_time, !small
				// A dump is for writing its object again and comparing the two, so there's one.
				lab_write(&writing, object, one_object = dump, beside = beside)
				if !beside do lab_written(&writing)
				append(&link_args, ..writing.objects)
				if small && lowered == total && len(c_source) <= SPLIT_BYTES &&
				   os.get_env("SLOPPY_CC", context.temp_allocator) == "" && os.get_env("CCC_OVERRIDE_OPTIONS", context.temp_allocator) == "" {
					entry := lab_small_object(module, c_source, shim)
					if len(entry) != 0 && lab_plain_driver() {
						if shim.name != "" do append(&link_args, lab_import_object(shim, cache, source_dir, program_dir))
						entry_object = fmt.aprintf("%s/entry.o", program_dir)
						write_atomic(entry_object, string(entry))
					}
				}
			}
		} else {
			if !exec_c({options.lab_emitter, input, object}) do os.exit(1)
			append(&link_args, object)
		}
		if files > 1 && c_layout.lab {
			before := enter_phase(.Split)
			when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
				cc_includes, cc_dir, cc_plugin = "", program_dir, options.lab_plugin
				if options.lab_plugin != "" && !options.sanitize && !options.symbols {
					flags := make([dynamic]string)
					append(&flags, fmt.aprintf("-iquote%s", root_package_dir()), fmt.aprintf("-I%s", cache), fmt.aprintf("-I%s", source_dir))
					add_flags :: proc(flags: ^[dynamic]string, ast: ^File_AST) {
						for link in ast.links do if strings.has_prefix(link.path, "pkg:") && link.path != "pkg:sqlite3" {
							for arg in pkg_config({link.path[4:]}, pkg_config_needs(link.path[4:])) do if strings.has_prefix(arg, "-I") || strings.has_prefix(arg, "-D") do append(flags, arg)
						}
					}
					add_flags(&flags, c.user_ast)
					for pkg in c.packages do if pkg.lib == nil && pkg != c.root do add_flags(&flags, pkg.ast)
					// build_library writes these too, but not before this reads them.
					if program_uses_tasks() do write_once(fmt.aprintf("%s/tasks.h", cache), TASKS_LIB.h)
					for lib in c.libraries do if lib.lib.h != "" do write_once(fmt.aprintf("%s/%s.h", cache, lib.lib.c_name), lib.lib.h)
					cc_includes = cc_read_includes(cc_info, c_source[:c_layout.includes_end], flags[:])
				}
			}
			when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
				lab_drivers = cc_includes != "" ? lab_drivers_source(c_source[:c_layout.includes_end]) : ""
				left := lab_outside_settle(c_layout.cuts[:], c_layout.outside[:], cc_includes, program_dir)
				if len(left) > 0 do c_source = write_checks(c_source, left)
				if lab_drivers != "" {
					flags := make([dynamic]string)
					for pkg in c.packages do if pkg.lib == nil do for link in pkg.ast.links do if link.path == "pkg:libpq" || link.path == "pkg:sqlite3" {
						for arg in pkg_config({link.path[4:]}, pkg_config_needs(link.path[4:])) do if strings.has_prefix(arg, "-I") || strings.has_prefix(arg, "-D") do append(&flags, arg)
					}
					append(&link_args, lab_drivers_object(cc_info, flags[:]))
				}
				if os.get_env("SLOPPY_LAB_CC", context.temp_allocator) == "off" do cc_includes = ""
			}
			split = split_c(c_source, files)
			when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
				append(&link_args, ..cc_objects)
				if options.show_time && cc_counts[1] > 0 do fmt.eprintfln("backend lab: %d of %d units of the C left compiled here, with %d of %d objects from before", cc_counts[0], cc_counts[1], cc_reused, len(cc_objects))
				cc_includes, cc_objects, cc_counts = "", nil, {} // a rule's program can be split before the one it's for
			}
			positions := split.lab_positions
			if len(positions) > 0 || len(c_layout.lab_places) > 0 {
				path := fmt.aprintf("%s/lab-places.o", program_dir)
				write_atomic(path, string(lab_adapter_object(nil, nil, nil, positions = positions, places = c_layout.lab_places)))
				append(&link_args, path)
			}
			enter_phase(before)
		}
		if lab_shared_refs() {
			assert(files > 1)
			refs := "#include \"sloppy.h\"\n#include <stdlib.h>\n#pragma GCC visibility push(hidden)\n" +
			        LAB_REFS + LAB_REF_LISTS + LAB_REF_ENVS + LAB_HELD_MAKERS + LAB_REF_UPDATES + LAB_REF_RELEASES
			if program_uses_tasks() do refs = strings.concatenate({refs, LAB_REF_UNWIND})
			append(&link_args, lab_runtime_object(cc_info, "refs", refs))
		}
		if len(c_layout.lab_literals) + len(c_layout.lab_c_strings) + len(c_layout.lab_units) > 0 {
			assert(files > 1)
			path := fmt.aprintf("%s/lab-literals.o", program_dir)
			write_atomic(path, string(lab_adapter_object(nil, module.data, nil, c_names = c_layout.lab_literals,
			                                     c_strings = c_layout.lab_c_strings, units = c_layout.lab_units)))
			append(&link_args, path)
		}
		counts: []Lab_Count_Entry
		if split != nil do counts = split.lab_counts[:]
		// The small functions between conventions are IR too, but for a few
		// that pass on arguments nobody counted.
		memory := make([dynamic]Lab_Function)
		left := lab_makers()
		callbacks := make([dynamic]Lab_Callback_Entry)
		if options.lab_plugin != "" && files > 1 {
			append(&memory, ..lab_memory())
			if split != nil do append(&memory, ..split.lab_memory[:])
			left = lab_entries(&memory, left, lab_walks(), lab_updates(), counts, lab_stores(), lab_indices())
			append(&callbacks, ..lab_callbacks())
			append(&callbacks, ..lab_propagations())
			for cb in callbacks do append(&memory, lab_callback_entry_of(cb))
			if split != nil do for a in split.lab_adapted do append(&memory, lab_adapted_entry_of(a))
			} else if options.lab_emitter != "" && files > 1 {
			fmt.eprintln("backend lab: a program this big needs SLOPPY_LAB_PLUGIN, as its small functions are IR for a plugin to write")
			os.exit(1)
		}
		if len(left) > 0 {
			assert(files > 1)
			path := fmt.aprintf("%s/makers.o", program_dir)
			write_atomic(path, string(lab_maker_object(left)))
			append(&link_args, path)
		}
		if split != nil && len(split.lab_data) > 0 {
			path := fmt.aprintf("%s/lab-constants.o", program_dir)
			write_atomic(path, string(lab_data_object(split.lab_data[:])))
			append(&link_args, path)
		}
		if len(memory) > 0 {
			assert(files > 1 && options.lab_plugin != "")
			path := fmt.aprintf("%s/lab-memory.o", program_dir)
			lab_write_memory(memory[:], options.lab_plugin, path)
			append(&link_args, path)
			if options.show_time do fmt.eprintfln("backend lab: %d functions made from layouts", len(memory))
			// The program's types, and what's claimed about them, for clang to read.
			if os.get_env("SLOPPY_LAB_LAYOUTS", context.temp_allocator) == "check" {
				claims := fmt.aprintf("%s/lab-layouts.c", program_dir)
				write_atomic(claims, c_source[:c_layout.protos], lab_layout_claims())
				if !exec_c({"clang", "-std=gnu11", "-w", "-D_GNU_SOURCE", "-fsyntax-only", fmt.aprintf("-I%s", cache), fmt.aprintf("-I%s", source_dir), fmt.aprintf("-iquote%s", root_package_dir()), claims}) do os.exit(1)
			}
		}
		if len(c_layout.lab_shares) > 0 {
			assert(files > 1)
			path := fmt.aprintf("%s/lab-shares.o", program_dir)
			write_atomic(path, string(lab_adapter_object(nil, nil, nil, shares = c_layout.lab_shares)))
			append(&link_args, path)
		}
		if forwards := lab_forwards(); len(forwards) > 0 {
			assert(files > 1)
			entries := make([dynamic]Lab_Callback_Entry, 0, len(forwards))
			for f in forwards {
				append(&entries, Lab_Callback_Entry{name = f.symbol, target = f.target,
				                                    unit = f.kind == .Zero_U8, u32 = f.kind == .Zero_U32})
			}
			path := fmt.aprintf("%s/lab-callbacks.o", program_dir)
			write_atomic(path, string(lab_adapter_object(nil, nil, nil, callbacks = entries[:])))
			append(&link_args, path)
		}
		if fields := lab_field_object(); len(fields) > 0 {
			assert(files > 1)
			path := fmt.aprintf("%s/lab-fields.o", program_dir)
			write_atomic(path, string(fields))
			append(&link_args, path)
		}
		// The positions bucket is already in lab-places.o. Give the single
		// surviving C file to the linker driver, as with unsplit rules above.
		if options.rules && files == 2 && split != nil && len(split.files) == 2 &&
		   len(split.lab_positions) == len(split.files[1]) && c_split_size() == 0 {
			write_atomic(generated, part_text(split, 0))
			files = 1
		}
		if options.show_time {
			fmt.eprintfln("backend lab: %d of %d function bodies; %s", lowered, total, input)
			if bodies, lambdas, direct := lab_lambda_counts(); lambdas > 0 {
				fmt.eprintfln("backend lab: %d of %d lambda bodies; %d direct entries", bodies, lambdas, direct)
			}
			if lab_skipped() == 0 {
				replaced, total_bytes, wrappers := lab_body_bytes()
				fmt.eprintfln("backend lab: %d of %d C body bytes replaced by %d wrapper bytes", replaced, total_bytes, wrappers)
			}
		}
	}
	if entry_source != "" {
		if entry_object == "" || os.get_env("SLOPPY_LAB_DUMP", context.temp_allocator) == "1" {
			write_atomic(generated, entry_source)
		} else {
			os.remove(generated) // an earlier edit may have needed the C fallback
		}
	}
	// `link` is relative to the package that says it, and two packages naming the same thing only get it once. Every C file goes before every
	// library, whatever order the lines are in: with `--as-needed`, or a static build's archives, the linker keeps only what's wanted by then.
	linked := make(map[string]bool)
	link_libs := make([dynamic]string)
	linked_c := make(map[string]Linked_C) // what each linked C file's entry in `link_args` stands for, until it's compiled
	add_links :: proc(c_files, libs: ^[dynamic]string, linked: ^map[string]bool, compiled: ^map[string]Linked_C, ast: ^File_AST, dir: string) {
		for link in ast.links {
			c_file := ""
			if strings.has_suffix(link.path, ".c") || strings.has_suffix(link.path, ".h") do c_file, _ = filepath.clean(fmt.aprintf("%s/%s", dir, link.path), context.allocator)
			// The checker has said that one file isn't linked with two sets of defines, so the file alone says which it is.
			key := c_file != "" ? c_file : link.path
			if key in linked do continue
			linked[key] = true
			switch {
			case c_file != "":
				append(c_files, c_file)
				compiled[c_file] = Linked_C{dir, link.defines}
			case strings.has_suffix(link.path, ".o") || strings.has_suffix(link.path, ".a"):
				// An object or an archive someone built, given to the linker as it is.
				whole, _ := filepath.clean(fmt.aprintf("%s/%s", dir, link.path), context.allocator)
				append(libs, whole)
			case link.path == "pkg:sqlite3" && wasm_target():
				append(libs, WASM_SQLITE_MARK) // compiled from source below, as there's no system one to link
			case strings.has_prefix(link.path, "pkg:"):
				append(libs, ..pkg_config({link.path[4:]}, pkg_config_needs(link.path[4:])))
			case:
				append(libs, fmt.aprintf("-l%s", link.path))
			}
		}
	}
	add_links(&link_args, &link_libs, &linked, &linked_c, c.user_ast, source_dir)
	for pkg in c.packages {
		if pkg.lib == nil && pkg != c.root do add_links(&link_args, &link_libs, &linked, &linked_c, pkg.ast, pkg.dir)
	}
	// Each linked C file is compiled on its own and kept, as the libraries' own C is: see `compile_linked`.
	{
		flags := make([dynamic]string)
		// Its `#include "..."` finds the program's headers before the runtime's, as the program's own C does.
		append(&flags, "-fwrapv", fmt.aprintf("-iquote%s", root_package_dir()), fmt.aprintf("-I%s", source_dir))
		// A build for a debugger can step into it. Otherwise it's optimised, as the libraries' C is, since it's compiled again only when it changes. A stripped
		// one has no unwind tables, as the program's own C hasn't.
		if strip do append(&flags, "-g0", "-fno-asynchronous-unwind-tables")
		if options.symbols && !options.release do append(&flags, "-O0", "-g")
		else if !options.release && !strip do append(&flags, "-g1") // where each instruction came from, as the program's own C has
		if thin do append(&flags, "-flto=thin")
		// It runs on a task's small stack, as the program's own C does.
		if program_uses_tasks() && !wasm do append(&flags, "-fstack-clash-protection")
		// The same checks of UBSan as the program's split files leave out, so a sanitized run stops on the same things in both.
		if options.sanitize do append(&flags, "-fno-sanitize=alignment,null,pointer-overflow")
		// What pkg-config said a library's headers need.
		for arg in link_libs do if strings.has_prefix(arg, "-I") || strings.has_prefix(arg, "-D") do append(&flags, arg)
		for &arg in link_args do if one, is_c := linked_c[arg]; is_c do arg = compile_linked(cc_info, arg, one, source_dir, program_dir, flags[:])
	}
	// C can ask `sl_cancelled`. When C the program is built from does, the build has tasks.c's, which answers it (see SL_BLOCKING_C there), and a weak one
	// that says false, for a program without tasks. When none does, it has neither, and pays nothing.
	split_stem := fmt.aprintf("%s/%s%s", program_dir, name, thin ? "-thin" : "")
	asks := asks_cancelled(c_source, cache, source_dir, program_dir, split_stem)
	if asks do append(&link_args, cancelled_false(cc_info, cache))
	// lld links a debug build in half the time GNU ld takes, so it's used when it's there. A release build keeps the system's linker, unless it's ThinLTO.
	lld := thin
	when ODIN_OS == .Linux {
		if !options.release && !wasm && !strings.contains(cc, "zig") && finds_lld(cc_words) do lld = true
	}
	packed := packs_relocations(cc_info, options, lld)
	// GNU ld looks through an archive once, for what's wanted by then, so two that each need the other fail whichever comes first. In a group it goes
	// round them until nothing more is wanted. A shared library in one is still left out if nothing calls it. lld and zig's linker go round anyway,
	// and macOS's doesn't know the flags.
	grouped := ODIN_OS != .Darwin && !wasm && !lld && !strings.contains(cc, "zig")
	if grouped do append(&link_args, "-Wl,--start-group")
	append(&link_args, ..link_libs[:])
	if wasm {
		for arg, i in link_args {
			if arg != WASM_SQLITE_MARK do continue
			object, include := wasm_sqlite(cc_info)
			link_args[i] = object
			append(&link_args, include)
		}
	}
	// What `build.files` took in, in a C file of its own: see embedded.odin. Its object is kept by its text, which names each file by a hash of its bytes,
	// and this program's other ones are removed, so building a page again and again doesn't fill the cache.
	if embeds := len(program_embeds) > 0 ? embeds_c_text(program_embeds, embed_way(cc_info)) : ""; embeds != "" {
		stem := fmt.aprintf("%s-embed-", name)
		kept := fmt.aprintf("%s%016x", stem, hash.fnv64a(transmute([]u8)embeds))
		source := fmt.aprintf("%s/%s.c", program_dir, kept)
		if !path_exists(source) do write_atomic(source, embeds)
		object := fmt.aprintf("%s/%s.o", program_dir, kept)
		compile_once(cc_info, source, object, {})
		append(&link_args, object)
		if entries, err := os.read_all_directory_by_path(program_dir, context.temp_allocator); err == nil {
			for entry in entries {
				if strings.has_prefix(entry.name, stem) && !strings.has_prefix(entry.name, kept) do os.remove(entry.fullpath)
			}
		}
	}

	tasks_at, tasks_end := len(link_args), len(link_args)
	if program_uses_tasks() {
		if asks do write_once(fmt.aprintf("%s/tasks.h", cache), TASKS_LIB.h)
		append(&link_args, ..build_library(Loaded_Library{lib = asks ? &TASKS_BLOCKING_LIB : &TASKS_LIB}, cc_info))
		tasks_end = len(link_args)
	}
	if program_uses_unicode() do append(&link_args, ..build_library(Loaded_Library{lib = &UNICODE_LIB}, cc_info, for_mapper = fast_mapper))
	if c.sqlite_decimal do append(&link_args, sqlite_decimal_object(cc_info))
	for lib in c.libraries {
		if !program_reaches_library(lib.lib) do continue
		append(&link_args, ..build_library(lib, cc_info))
	}
	if program_uses_tls() do append(&link_args, ..build_library(Loaded_Library{lib = &TLS_LIB}, cc_info))
	if program_uses_fetch_tls() do append(&link_args, ..build_library(Loaded_Library{lib = &FETCH_TLS_LIB}, cc_info))
	if program_uses_net_tls() do append(&link_args, ..build_library(Loaded_Library{lib = &NET_TLS_LIB}, cc_info))
	if program_uses_openssl_crypto() do append(&link_args, ..build_library(Loaded_Library{lib = &CRYPTO_OPENSSL_LIB}, cc_info))
	if program_uses_argon2() {
		for arg in build_library(Loaded_Library{lib = &CRYPTO_ARGON2_LIB}, cc_info) do if !slice.contains(link_args[:], arg) do append(&link_args, arg)
	}
	// The client's and the server's halves share frames and header blocks, and an object linked twice would be every symbol twice.
	if program_uses_fetch_h2() {
		for arg in build_library(Loaded_Library{lib = &FETCH_H2_LIB}, cc_info) do if !slice.contains(link_args[:], arg) do append(&link_args, arg)
	}
	if program_uses_http_h2() {
		for arg in build_library(Loaded_Library{lib = &HTTP_H2_LIB}, cc_info) do if !slice.contains(link_args[:], arg) do append(&link_args, arg)
	}
	if program_uses_zstd_encoder() do append(&link_args, ..build_library(Loaded_Library{lib = &ZSTD_ENC_LIB}, cc_info))

	command := make([dynamic]string)
	append(&command, ..cc_words)
	// A debug build keeps where each instruction came from, for a backtrace, a sanitizer's report or a profiler; `-g` adds the rest, for a debugger.
	// `-g1` is that in both clang and gcc, while only clang knows `-gline-tables-only`.
	// A rules program is a build-time helper, and nothing it does reads its
	// own line tables; a backtrace still has its symbol names without them.
	debug_info := strip || options.rules ? "-g0" : (options.release || options.symbols ? "-g" : "-g1")
	if options.release && !strip && !thin do append(&command, "-DSL_TRACE") // the runtime's in this file, and has names to go by
	// Each file is optimised at link time. lld keeps its result for a file whose own code and inlined code are unchanged, so a build
	// after an edit only optimises what the edit reached. It drops the oldest past 1 GB.
	if thin do append(&command, "-flto=thin", "-fuse-ld=lld")
	// `sloppy loops` has every file optimised again, as what lld kept from before says nothing about its loops.
	if thin && loop_remarks == "" do append(&command, fmt.aprintf("-Wl,--thinlto-cache-dir=%s/thin", cache), "-Wl,--thinlto-cache-policy=cache_size_bytes=1g:cache_size=0%")
	else if thin do append(&command, fmt.aprintf("-Wl,--opt-remarks-filename,%s", loop_remarks), "-Wl,--opt-remarks-passes,loop-vectorize")
	else if loop_remarks != "" do append(&command, "-fsave-optimization-record", fmt.aprintf("-foptimization-record-file=%s", loop_remarks), "-foptimization-record-passes=loop-vectorize")
	// A header's small functions are compiled into the program's own C, and a debugger would step into those too.
	if options.symbols do append(&command, "-Dinline=inline __attribute__((nodebug))", "-gno-column-info")
	// Not `-w`, which would also silence what a `#pragma` in the program's C makes an error: a call with an `out`, and a `checked` block's
	// comparisons. sloppy.h turns the warnings off instead, and nothing shows them unless the build fails.
	// `#include "..."` looks through `-iquote` first, and `<...>` only through `-I`: the program's own headers are found first, and the runtime's in the cache.
	if entry_object == "" do append(&command, "-std=gnu11", debug_info, options.release ? "-O2" : "-O0", "-D_GNU_SOURCE", "-fwrapv", fmt.aprintf("-iquote%s", root_package_dir()), fmt.aprintf("-I%s", cache), fmt.aprintf("-I%s", source_dir))
	// The program's `main` is the first task's, and the runtime's own `main` is what every task's frames unwind to when it gives way: see tasks.c.
	if wasm && program_uses_tasks() do append(&command, "-Dmain=sl_program_main")
	if wasm {
		// wasm-ld drops what nothing uses by itself. Names are kept for `wasm-opt`, which is told a function by name, and stripped there.
		if options.release do append(&command, ..SECTION_FLAGS)
	} else if options.release || mapper_build {
		append(&command, ..SECTION_FLAGS)
		when ODIN_OS == .Darwin {
			append(&command, "-Wl,-dead_strip")
			if strip do append(&command, "-Wl,-x")
		} else {
			append(&command, "-Wl,--gc-sections", "-Wl,--as-needed")
			// A stripped program's unwind tables would only be for a debugger, which has nothing else to go on anyway.
			if strip do append(&command, "-s", "-fno-asynchronous-unwind-tables")
		}
	}
	// Not plain `-static`, which would lose the addresses that change with each run to save 480 bytes on a plain server, and 14% with OpenSSL in it.
	if options.static do append(&command, "-static-pie")
	if packed do append(&command, "-Wl,-z,pack-relative-relocs")
	append(&command, ..sanitize_flags)
	// A task's stack is small and has a guard below it, so a frame too big to touch every page could step over the guard.
	if program_uses_tasks() && !wasm do append(&command, "-fstack-clash-protection")
	if lld && !thin do append(&command, "-fuse-ld=lld")
	if entry_object != "" {
		append(&command, lab_small_runtime(cc_info), entry_object)
		if options.show_time do fmt.eprintln("backend lab: shared entry")
	}
	objects: []string
	if files > 1 {
		// Literal and SQL checkers reuse their executable. A package maker
		// runs through the compiler again on each input edit. Keep its
		// objects for small makers only, with the usual header checks.
		keep: Keep_Parts = .All
		if mapper_build do keep = plain_mapper && options.output == "" && len(c_source) <= SPLIT_BYTES ? .Objects : .None
		objects = compile_parts(command[:], link_args[:], c_source, split_stem, files, options.sanitize, thin, keep, split)
	} else {
		compile_queued(nil)
	}
	// C compiled for the first time can have read a header that asks, which only its list of what it read says. Then what answers is built now.
	if !asks && asks_cancelled_after(cache, split_stem) {
		answer_cancelled(&link_args, tasks_at, tasks_end, cc_info, cache)
		asks = true
	}
	// The program's C compiled as it's linked says what it read too, for the next build: see `asks_cancelled`.
	one_deps := fmt.aprintf("%s.one.d", split_stem)
	one_c := files == 1 && entry_object == ""
	if one_c do append(&command, "-MD", "-MF", one_deps, generated)
	lab_written(&writing)
	if files > 1 do append(&command, ..objects)
	if !options.release || thin do append(&command, runtime_obj)
	// Functions whose machine code came out the same are kept once, when nothing takes the address of any of them. Most are one generic function made
	// for types that are the same to the machine, as `map` over two kinds of object: 1 to 4% of a program that has many. A build that keeps its names
	// keeps every function, so a backtrace or a debugger names the right one. Only lld does it, so a release build too small to split, which links
	// with the system's linker, keeps them too.
	if thin && strip do append(&command, "-Wl,--icf=safe")
	link_at := len(command)
	unfinished := private_name(binary)
	ending := make([dynamic]string, context.temp_allocator)
	// `main`'s C stack is 64 KiB unless set (a native one is 8 MiB), and it overflows below address 0 silently.
	if wasm do append(&ending, "-lwasi-emulated-getpid", "-lsetjmp", "-Wl,-z,stack-size=8388608")
	append(&ending, "-lm")
	if grouped do append(&ending, "-Wl,--end-group")
	append(&ending, "-o", unfinished)
	append(&command, ..link_args[:])
	append(&command, ..ending[:])
	before_link := enter_phase(.Link)
	// C of the build's own that asks in a way nothing could read before it was compiled, as by a name it pastes together, is only found by the link
	// that fails for it. Then it's linked again, with what answers. A one-file build's list of what it read finds a header's next time.
	asked := false
	linked_ok := exec_c(command[:], asks ? nil : &asked, one_c ? one_deps : "", cache)
	if asked {
		answer_cancelled(&link_args, tasks_at, tasks_end, cc_info, cache)
		resize(&command, link_at)
		append(&command, ..link_args[:])
		append(&command, ..ending[:])
		linked_ok = exec_c(command[:])
	}
	if one_c {
		if paths := deps_of(one_deps, program_dir); paths != nil do deps_list_write(fmt.aprintf("%s.one.deps", split_stem), paths)
		os.remove(one_deps)
		if mapper_build do os.remove(generated)
	}
	enter_phase(before_link)
	for object in objects do os.remove(object)
	for object in linked_private do os.remove(object)
	if !linked_ok do os.exit(1)
	forget_linked(program_dir)
	if wasm && !wasm_finish(unfinished, options, strip) do os.exit(1)
	publish(unfinished, binary)
	let_go(building)
	return binary
}

// Share only the checked interface. Use the same warning settings as the
// application (compile_once's -w would turn off the checked comparisons).
lab_import_object :: proc(shim: Lab_Small_Import, cache, dir, program: string) -> string {
	seed := lab_import_seed(shim, dir)
	stem := aprintf("%s/lab-import-%016x", cache, text_hash(seed))
	d := C_Deps_Compile{
		seed = seed, stem = aprintf("%s-", stem), list = aprintf("%s.deps", stem),
		private = private_name(aprintf("%s.o", stem)), started = time.now(), cache = cache, program = program,
	}
	if paths := deps_list_read(d.list); len(paths) > 0 {
		object := aprintf("%s%016x.o", d.stem, text_hash(strings.concatenate({seed, deps_states(paths)}, context.temp_allocator)))
		if path_exists(object) do return object
	}
	source := aprintf("%s/.lab-import.c", program)
	write_atomic(source, shim.source)
	defer os.remove(source)
	d.depfile = aprintf("%s.d", d.private)
	if !exec_c({"clang", "-std=gnu11", "-g1", "-O0", "-D_GNU_SOURCE", "-fwrapv", aprintf("-iquote%s", dir),
	            aprintf("-I%s", cache), aprintf("-I%s", dir), "-MD", "-MF", d.depfile, "-c", source, "-o", d.private}) {
		os.remove(d.private)
		os.remove(d.depfile)
		os.exit(1)
	}
	finish_deps(&d)
	append(&linked_private, d.private)
	return d.private
}

// `exec`, for the C compiler's run that compiles what's left and links: a failure has what the compiler can say of it first. With `asked`, a link that
// fails only as C of the build's own calls `sl_cancelled` and nothing answers it says so there, and nothing else.
@(private = "file")
exec_c :: proc(command: []string, asked: ^bool = nil, one_deps := "", cache := "") -> bool {
	run := run_child(command, capture = true)
	exit_if_told_to_stop()
	if run.cant_start != "" {
		fmt.eprintfln("sloppy: can't run %s: %s", command[0], run.cant_start)
		return false
	}
	if run.code != 0 && asked != nil && cancelled_asked_by_own(string(run.stderr), one_deps, cache) {
		asked^ = true
		return false
	}
	if run.code != 0 do report_c_failure(command[0], string(run.stderr))
	return run.code == 0
}

// `sloppy build --target wasm32-wasi`, for WASI preview 1. A spike: see tasks.c's SL_WASM for what's there and what isn't.
wasm_target :: proc() -> bool {return strings.has_prefix(cross_target, "wasm32")}

// wasi-sdk's clang, which has WASI's libc as its sysroot. SLOPPY_CC can name another.
@(private = "file")
wasi_clang :: proc() -> string {
	sdk := os.get_env("WASI_SDK_PATH", context.allocator)
	if sdk == "" {
		fmt.eprintln("sloppy: `--target wasm32-wasi` builds with wasi-sdk's clang: set WASI_SDK_PATH to where it is, or SLOPPY_CC to a clang with a WASI sysroot.")
		os.exit(1)
	}
	return fmt.aprintf("%s/bin/clang", sdk)
}

@(private = "file")
WASM_SQLITE_MARK :: "\x00wasm-sqlite"

// SQLite's amalgamation compiled for WASM, and the `-I` that finds its header. SLOPPY_WASM_SQLITE is its `sqlite3.c`. It's built as if for threads,
// since wasi-libc's locks exist and do nothing, because a connection that says it has none never gives way in a call on a file (sloppy_sqlite.h).
@(private = "file")
wasm_sqlite :: proc(cc: C_Compiler) -> (object, include: string) {
	source := os.get_env("SLOPPY_WASM_SQLITE", context.allocator)
	if source == "" || !path_exists(source) {
		fmt.eprintln("sloppy: a program with a `schema` needs SQLite built for WASM: set SLOPPY_WASM_SQLITE to the amalgamation's sqlite3.c.")
		os.exit(1)
	}
	flags := []string{"-DSQLITE_THREADSAFE=2", "-DSQLITE_DQS=0", "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_OMIT_DEPRECATED", "-DSQLITE_DEFAULT_FOREIGN_KEYS=1", "-DSQLITE_ENABLE_MATH_FUNCTIONS", "-DSQLITE_OMIT_WAL", "-DSQLITE_OMIT_SHARED_CACHE"}
	object = fmt.aprintf("%s/sqlite3-wasm-%x.o", cc.cache, hash.fnv64a(transmute([]u8)strings.concatenate({source, "\x00", strings.join(flags, " ")})))
	compile_once(cc, source, object, flags)
	return object, fmt.aprintf("-I%s", filepath.dir(source))
}

// SQLite's decimal extension, for a program whose SQLite schema has a decimal column. It needs only `sqlite3.h`: pkg-config's, or the amalgamation's for WASM.
@(private = "file")
sqlite_decimal_object :: proc(cc: C_Compiler) -> string {
	source := fmt.aprintf("%s/sl_sqlite_decimal.c", cc.cache)
	write_once(source, SQLITE_DECIMAL_C)
	flags := make([dynamic]string)
	if wasm_target() {
		_, include := wasm_sqlite(cc)
		append(&flags, include)
	} else {
		for flag in pkg_config({"sqlite3"}, pkg_config_needs("sqlite3")) do if strings.has_prefix(flag, "-I") || strings.has_prefix(flag, "-D") do append(&flags, flag)
	}
	object := fmt.aprintf("%s/sl_sqlite_decimal.o", cc.cache)
	compile_once(cc, source, object, flags[:])
	return object
}

// A program with tasks switches between them with Binaryen's Asyncify, which rewrites the linked module: every function that can reach a switch learns to
// unwind into a buffer and back. Only `sl_wasm_drive`, which every task unwinds to, is left alone. SLOPPY_WASM_OPT names `wasm-opt`.
@(private = "file")
wasm_finish :: proc(module: string, options: Options, strip: bool) -> bool {
	if !program_uses_tasks() do return true
	wasm_opt := os.get_env("SLOPPY_WASM_OPT", context.allocator)
	if wasm_opt == "" do wasm_opt = "wasm-opt"
	command := make([dynamic]string)
	append(&command, wasm_opt, module, "-o", module, "--asyncify", "--pass-arg=asyncify-imports@sl.none", "--pass-arg=asyncify-removelist@sl_wasm_drive")
	append(&command, options.release ? "-O2" : "-O1")
	if strip do append(&command, "--strip-debug", "--strip-producers")
	return exec(command[:])
}

// Whether a release build can be linked as ThinLTO: by clang itself, for this machine, with lld there to do it, and without a sanitizer,
// whose build isn't the one that ships. `SLOPPY_ONE_FILE` says not to, for comparing the two.
@(private = "file")
links_thin :: proc(cc: string, options: Options) -> bool {
	when ODIN_OS != .Linux do return false
	if cross_target != "" || options.sanitize || options.tsan || options.static do return false
	if os.get_env("SLOPPY_ONE_FILE", context.temp_allocator) != "" do return false
	return filepath.base(strings.fields(cc)[0]) == "clang" && finds_lld(strings.fields(cc, context.temp_allocator))
}

// Whether a release build's relative relocations are packed (`-z pack-relative-relocs`, DT_RELR). A position-independent program's pointers in
// constant data, as literal lists and records and every field path written out have, are each set as it starts, from 24 bytes saying where; packed,
// a run of up to 63 of them is 8. A program linked with glibc that way needs the version `GLIBC_ABI_DT_RELR`, which glibc has from 2.36, so an older
// one refuses to start it, saying that version wasn't found, rather than run it with those pointers wrong. One built with glibc 2.34 or newer needs
// 2.34 anyway, and most built with 2.38 or newer need 2.38, for `strtol`. A debug build, one for a debugger and a sanitized one are left as they
// were, as they're for this machine and it changes nothing they show. A cross build has none to pack: zig's linker doesn't take the flag, and a musl target is a static file that isn't
// position-independent. Neither does macOS's linker nor wasm-ld. `--no-packed-relocs` turns it off.
@(private = "file")
packs_relocations :: proc(cc: C_Compiler, options: Options, lld: bool) -> bool {
	when ODIN_OS != .Linux do return false
	if !options.release || options.symbols || options.sanitize || options.tsan || options.unpacked do return false
	if wasm_target() || cross_target != "" do return false
	return relocations_pack(cc, options.static, lld)
}

// A program whose constant data holds pointers, that prints `packed` through them.
@(private = "file")
RELOCATIONS_PROBE_C :: `#include <stdio.h>
static const char *const words[] = {"plain", "packed", "a", "run", "of", "pointers", "in", "constant", "data", "each", "set", "as", "it", "starts"};
const char *const *volatile sl_probe_words = words;
int main(void) { return puts(sl_probe_words[1]) == EOF; }
`

// Whether what links this build packs relocations so that the program starts, found once for each C compiler, linker and kind of build by linking
// a small program that way and running it, and kept in the cache. Neither GNU ld nor lld asks whether the libc being linked has `GLIBC_ABI_DT_RELR`:
// each makes the program need it all the same, so with a glibc older than 2.36 it wouldn't start even here, and one that starts shows the libc has
// it. Its file has to say it needs it too: without that, as with any libc but glibc, a loader older than the format would run it with its pointers
// unset. A static program sets its own as it starts, with its own libc's code, so it needs nothing, and runs anywhere it ran here. A linker that
// doesn't know the flag only warns, and its program has no `.relr.dyn`.
@(private = "file")
relocations_pack :: proc(cc: C_Compiler, static, lld: bool) -> bool {
	how := static ? "static" : lld ? "lld" : "ld"
	probe := hash.fnv64a(transmute([]u8)string(RELOCATIONS_PROBE_C))
	answer := fmt.aprintf("%s/packs-relocs-%s-%x", cc.cache, how, probe)
	if said, err := os.read_entire_file(answer, context.temp_allocator); err == nil do return string(said) == "packed"
	source := fmt.aprintf("%s/packs-relocs-%x.c", cc.cache, probe)
	write_once(source, RELOCATIONS_PROBE_C)
	binary := private_name(fmt.aprintf("%s/packs-relocs-%s", cc.cache, how))
	command := make([dynamic]string, context.temp_allocator)
	append(&command, ..cc.words)
	append(&command, "-O2", source, "-Wl,-z,pack-relative-relocs", "-o", binary)
	if static do append(&command, "-static-pie")
	if lld do append(&command, "-fuse-ld=lld")
	packs := false
	if linked := run_child(command[:], capture = true); linked.cant_start == "" && linked.code == 0 {
		ran := run_child({binary}, capture = true, timeout_seconds = 10)
		file, _ := os.read_entire_file(binary, context.temp_allocator)
		packs = ran.cant_start == "" && ran.code == 0 && string(ran.stdout) == "packed\n" && elf_section_size(file, ".relr.dyn") > 0
		packs = packs && (static || strings.contains(string(file), "GLIBC_ABI_DT_RELR\x00"))
	}
	exit_if_told_to_stop()
	os.remove(binary)
	try_write_atomic(answer, packs ? "packed" : "plain")
	return packs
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

// Whether the C compiler can link with lld, as `-fuse-ld=lld`: `ld.lld` is on the `PATH`, or the C compiler finds it where it looks for its own tools. clang looks
// beside itself, and Ubuntu's `lld-18` puts `ld.lld` beside `clang-18`, in /usr/lib/llvm-18/bin, with only `ld.lld-18` on the `PATH`. gcc names a tool it
// didn't find as it was asked, and finds lld on the `PATH`. A build asks once, and only runs the C compiler to ask where `ld.lld` isn't on the `PATH`.
finds_lld :: proc(cc_words: []string) -> bool {
	if on_path("ld.lld") do return true
	command := make([dynamic]string, context.temp_allocator)
	append(&command, ..cc_words)
	append(&command, "-print-prog-name=ld.lld")
	said := run_child(command[:], capture = true, timeout_seconds = 10)
	exit_if_told_to_stop() // or a signal that ended this would only make the answer no, and the build would go on
	found := strings.trim_space(string(said.stdout))
	return said.cant_start == "" && said.code == 0 && filepath.is_abs(found) && path_exists(found)
}

on_path :: proc(program: string) -> bool {
	for dir in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) {
		if dir != "" && path_exists(fmt.tprintf("%s/%s", dir, program)) do return true
	}
	return false
}

// A C file, or a header that's a whole library, as `link` names it: its package's directory, and what it defines.
@(private = "file")
Linked_C :: struct {
	dir:     string,
	defines: []string,
}

// Whether C the program is built from asks `sl_cancelled`: its `extern` headers and what they include, and its linked C and what that read, as the last
// build's lists of what each file read have it, and each library's C, std's as any other's. The runtime's own headers, which declare it, are in the cache
// and don't count. A library that's linked as it was built, a `.a` or one pkg-config names, isn't read: its call has nothing to link to, unless something
// else asks, and then it's told the same.
@(private = "file")
asks_cancelled :: proc(c_source, cache, source_dir, program_dir, split_stem: string) -> bool {
	if linked_asks do return true
	for lib in c.libraries {
		if !program_reaches_library(lib.lib) do continue
		for text in ([]string{lib.lib.c, lib.lib.h, lib.lib.sqlite_c, lib.lib.postgres_c}) do if strings.contains(text, "sl_cancelled") do return true
	}
	dirs := make([dynamic]string, context.temp_allocator)
	append(&dirs, root_package_dir(), cache, source_dir)
	for pkg in c.packages do if pkg.lib == nil && pkg.dir != "" do append(&dirs, pkg.dir)
	seen := make(map[string]bool, context.temp_allocator)
	reached := make([dynamic]C_Include, context.temp_allocator)
	c_includes(fmt.tprintf("%s/part.c", program_dir), c_source[:c_layout.includes_end], dirs[:], &seen, &reached)
	paths := make([dynamic]string, context.temp_allocator)
	for file in reached do if file.found do append(&paths, file.path)
	append(&paths, ..deps_list_read(fmt.tprintf("%s.deps", split_stem)))
	append(&paths, ..deps_list_read(fmt.tprintf("%s.one.deps", split_stem)))
	return mentions_in_files(paths[:], cache, "sl_cancelled")
}

// The same, from what the files compiled now read.
@(private = "file")
asks_cancelled_after :: proc(cache, split_stem: string) -> bool {
	paths := make([dynamic]string, context.temp_allocator)
	append(&paths, ..deps_list_read(fmt.tprintf("%s.deps", split_stem)))
	for d in linked_kept do append(&paths, ..deps_list_read(d.list))
	return mentions_in_files(paths[:], cache, "sl_cancelled")
}

// What answers `sl_cancelled`, put into what's linked: tasks.c built with it in place of the one without, and the weak one for a program without tasks.
@(private = "file")
answer_cancelled :: proc(link_args: ^[dynamic]string, tasks_at, tasks_end: int, cc_info: C_Compiler, cache: string) {
	object := cancelled_false(cc_info, cache)
	if tasks_end > tasks_at {
		write_once(fmt.aprintf("%s/tasks.h", cache), TASKS_LIB.h)
		told := build_library(Loaded_Library{lib = &TASKS_BLOCKING_LIB}, cc_info)
		rest := slice.clone(link_args[tasks_end:], context.temp_allocator)
		resize(link_args, tasks_at)
		append(link_args, ..told)
		append(link_args, ..rest)
	}
	append(link_args, object)
	compile_queued(nil)
}

// A `sl_cancelled` that says false, which tasks.c's replaces where it's linked.
@(private = "file")
cancelled_false :: proc(cc: C_Compiler, cache: string) -> string {
	source := fmt.aprintf("%s/sl_cancelled_false.c", cache)
	write_once(source, "#include <stdbool.h>\n__attribute__((weak)) bool sl_cancelled(void) { return false; }\n")
	object := fmt.aprintf("%s/sl_cancelled_false.o", cache)
	compile_once(cc, source, object, {})
	return object
}

// What builds kept of this program's linked C that none has used for a day: an object for older text, another set of defines or flags, or a file that's no
// longer linked. What this build used is marked used now, by its time, as a debug and a release build of a program share its directory and each keeps
// its own, and either may not be built for a while. A file a build is still writing has a name of its own, and goes after a day too if it never ended.
@(private = "file")
forget_linked :: proc(program_dir: string) {
	used := make(map[string]bool, context.temp_allocator)
	for d in linked_kept {
		used[d.object] = true
		used[d.list] = true
		used[fmt.tprintf("%s.c", strings.trim_suffix(d.list, ".deps"))] = true
	}
	now := time.now()
	for path in used do _ = os.change_times(path, now, now)
	entries, err := os.read_all_directory_by_path(program_dir, context.temp_allocator)
	if err != nil do return
	for entry in entries {
		if !strings.has_prefix(entry.name, "linked-") || entry.fullpath in used do continue
		if time.since(entry.modification_time) > 24 * time.Hour do os.remove(entry.fullpath)
	}
}

// Whether a linked C file, or what it reaches, asks `sl_cancelled`, for `asks_cancelled`.
@(private = "file")
linked_asks: bool

// How many of the C files `link` names were compiled, and how many there were, for `--time`.
@(private = "file")
linked_compiled, linked_total: int

// What this build links of them, under names of its own, removed once it's linked; and the names they're kept under, which `forget_linked` leaves.
@(private = "file")
linked_private: [dynamic]string
@(private = "file")
linked_kept: [dynamic]^C_Deps_Compile

// A C file that `link` names, compiled on its own and quietly, as the libraries' own C is, and kept in the program's directory, by what the C compiler read
// to compile it: see `C_Deps_Compile`. Its flags name the list of what it read, so another set of defines is another object. The C compiler and the build's
// kind name the cache's directory already. Its warnings aren't shown: it's most often someone else's C, and what C makes an error by default still is one.
@(private = "file")
compile_linked :: proc(cc: C_Compiler, source: string, one: Linked_C, source_dir, program_dir: string, common: []string) -> string {
	linked_total += 1
	package_dir := one.dir
	flags := make([dynamic]string, context.temp_allocator)
	// A package's C finds its package's headers first, then the program's.
	if package_dir != root_package_dir() do append(&flags, fmt.aprintf("-iquote%s", package_dir))
	append(&flags, ..common)
	for define in one.defines do append(&flags, fmt.aprintf("-D%s", define))
	settings := strings.builder_make(context.temp_allocator)
	for word in cc.words do sbprintf(&settings, "%s\x00", word)
	for flag in flags do sbprintf(&settings, "%s\x00", flag)
	sbprintf(&settings, "%s\x00", source)
	// What `#include "..."` reaches, as the watcher finds it, which also has where a header isn't yet and would be found first.
	seed := strings.builder_make()
	sbprintf(&seed, "%s\x00%s\x00", source, file_state(source))
	if text, err := os.read_entire_file(source, context.temp_allocator); err == nil {
		dirs := make([dynamic]string, context.temp_allocator)
		append(&dirs, package_dir)
		for dir in ([]string{cc.cache, source_dir}) do if !slice.contains(dirs[:], dir) do append(&dirs, dir)
		for flag in flags {
			dir := strings.has_prefix(flag, "-iquote") ? flag[len("-iquote"):] : strings.has_prefix(flag, "-I") ? flag[2:] : ""
			if dir != "" && !slice.contains(dirs[:], dir) do append(&dirs, dir)
		}
		seen := make(map[string]bool, context.temp_allocator)
		seen[source] = true
		reached := make([dynamic]C_Include, context.temp_allocator)
		c_includes(source, string(text), dirs[:], &seen, &reached)
		// The cache's own headers are the compiler's, and one a library writes later in the build isn't a change.
		for file in reached do if !strings.has_prefix(file.path, cc.cache) do sbprintf(&seed, "%s\x00%s\x00", file.path, file.found ? file_state(file.path) : "missing")
		paths := make([dynamic]string, context.temp_allocator)
		append(&paths, source)
		for file in reached do if file.found do append(&paths, file.path)
		linked_asks ||= mentions_in_files(paths[:], cc.cache, "sl_cancelled")
	}
	name := fmt.aprintf("%s/linked-%s-%016x", program_dir, filepath.stem(source), xxhash.XXH3_64(transmute([]u8)strings.to_string(settings)))
	d := new(C_Deps_Compile)
	d^ = C_Deps_Compile {
		seed    = strings.to_string(seed),
		stem    = fmt.aprintf("%s-", name),
		list    = fmt.aprintf("%s.deps", name),
		private = private_name(fmt.aprintf("%s.o", name)),
		started = time.now(),
		cache   = cc.cache,
		program = program_dir,
	}
	d.depfile = fmt.aprintf("%s.d", d.private)
	append(&linked_private, d.private)
	append(&linked_kept, d)
	os.remove(d.private)
	if paths := deps_list_read(d.list); len(paths) > 0 {
		linked_asks ||= mentions_in_files(paths, cc.cache, "sl_cancelled")
		kept := fmt.aprintf("%s%016x.o", d.stem, xxhash.XXH3_64(transmute([]u8)strings.concatenate({d.seed, deps_states(paths)}, context.temp_allocator)))
		if os.link(kept, d.private) == nil {
			d.object = kept
			return d.private
		}
	}
	linked_compiled += 1
	// A header with defines is compiled as C, through a file that includes it, as a `.h` would be taken for one to include. A file that isn't there is the C
	// compiler's to say so.
	compiled := source
	if strings.has_suffix(source, ".h") {
		compiled = fmt.aprintf("%s.c", name)
		write_once(compiled, fmt.tprintf("#include \"%s\"\n", source))
	}
	compile_with_deps(cc, compiled, flags[:], d)
	return d.private
}

// How many of the last build's C files were compiled, and how many it had, for `--time`.
@(private = "file")
c_files_compiled, c_files_total: int

@(private = "file")
Keep_Parts :: enum {All, Objects, None}

// Compiles each file of a debug build's C at once. A file whose C, flags and headers are unchanged keeps its object, named for a hash of
// them, so an edit only compiles the files it changed. What's linked is a hard link to each object, named for this process, so another
// compiler building the same program can remove what it no longer uses without pulling it from under this one.
@(private = "file")
compile_parts :: proc(command, link_args: []string, c_source, stem: string, files: int, sanitize, release: bool, keep: Keep_Parts, prepared: ^C_Split) -> []string {
	before_split := enter_phase(.Split)
	parts := prepared
	if parts == nil do parts = split_c(c_source, files, release)
	flags := make([dynamic]string)
	append(&flags, ..command)
	// What pkg-config said a library's headers need, without what's only for linking.
	for arg in link_args do if strings.has_prefix(arg, "-") && !strings.has_prefix(arg, "-l") && !strings.has_prefix(arg, "-L") && !strings.has_prefix(arg, "-Wl,") do append(&flags, arg)
	// The canary's load is something clang's fast instruction selector can't do, which sends that block through the slow one, and generated code checks
	// its own bounds. What a program links of its own keeps it.
	if !release do append(&flags, "-fno-stack-protector") // a release build keeps it, as its one file did
	// UBSan's alignment, null and pointer-arithmetic checks are most of its cost here, and half of a sanitized build's: generated code only reaches
	// memory the runtime allocated, so it's aligned, and a null dereference still stops the program with ASan's report.
	if sanitize do append(&flags, "-fno-sanitize=alignment,null,pointer-overflow")

	// What every file's object depends on besides its own C: the flags, every file the C compiler read for the files compiled last, as each one's
	// `-MD` listed them (see `C_Deps_Compile`), and every header its includes reach, as `c_includes` finds them, beside the file and through each `-I`.
	// Through each package's directory too, as the watcher looks there, so a build it starts for a change there doesn't keep what it should compile again.
	started := time.now()
	shared := strings.builder_make()
	for flag in flags do sbprintf(&shared, "%s\x00", flag)
	dirs := make([dynamic]string, context.temp_allocator)
	for flag in flags {
		dir := strings.has_prefix(flag, "-iquote") ? flag[len("-iquote"):] : strings.has_prefix(flag, "-I") ? flag[2:] : ""
		if dir != "" && !slice.contains(dirs[:], dir) do append(&dirs, dir)
	}
	for pkg in c.packages do if pkg.lib == nil && pkg.dir != "" && !slice.contains(dirs[:], pkg.dir) do append(&dirs, pkg.dir)
	seen := make(map[string]bool, context.temp_allocator)
	reached := make([dynamic]C_Include, context.temp_allocator)
	c_includes(fmt.tprintf("%s/part.c", filepath.dir(stem)), c_source[:c_layout.includes_end], dirs[:], &seen, &reached)
	// The cache's own headers are the compiler's, and one a library writes later in the build isn't a change.
	cache := filepath.dir(filepath.dir(filepath.dir(stem)))
	for file in reached do if !strings.has_prefix(file.path, cache) do sbprintf(&shared, "%s\x00%s\x00", file.path, file.found ? file_state(file.path) : "missing")
	list := fmt.aprintf("%s.deps", stem)
	read := deps_list_read(list)
	shared_hash := xxhash.XXH3_64(transmute([]u8)strings.concatenate({strings.to_string(shared), deps_states(read)}, context.temp_allocator))
	// Keep the last bucket in the splitter (it distinguishes code from
	// positions when selecting declarations), but need no C job for ELF.
	count := len(parts.files)
	if c_layout.lab && len(parts.lab_positions) == len(parts.files[count-1]) do count -= 1
	objects := make([]string, count)
	kept := make(map[string]bool, context.temp_allocator)
	commands := make([dynamic][]string)
	compiling := make([dynamic]int)
	Part_Job :: struct {index, bytes: int}
	order := make([dynamic]Part_Job, context.temp_allocator)
	part := strings.builder_make()
	for i in 0 ..< len(objects) {
		key := part_key(parts, i, shared_hash)
		name := fmt.aprintf("%s-%016x", stem, key)
		// Parts with nothing in them are the same text, and so the same object, which is compiled and linked once: ThinLTO refuses a file given twice.
		if filepath.base(name) in kept do continue
		kept[filepath.base(name)] = true
		objects[i] = private_name(fmt.aprintf("%s.o", name))
		if os.link(fmt.tprintf("%s.o", name), objects[i]) == nil do continue
		// Kept beside its object, as that's what its debugging information and a sanitizer's reports point at.
		source := fmt.aprintf("%s.c", name)
		text := part_text(parts, i, scratch = &part)
		write_atomic(source, text)
		if c_layout.lab do append(&order, Part_Job{len(commands), len(text)})
		one := make([dynamic]string)
		append(&one, ..flags[:])
		append(&one, "-MD", "-MF", fmt.aprintf("%s.d", objects[i]), "-c", source, "-o", objects[i])
		append(&commands, one[:])
		append(&compiling, i)
	}
	c_files_compiled, c_files_total = len(commands), len(objects)
	enter_phase(before_split)
	// Counting the libraries an empty cache still has to compile, no more at once than there are cores: each clang takes a few hundred MB, and there can be twice that many files.
	// A single large fallback body can leave one compiler running after
	// the other cores have drained the queue. Start larger units first,
	// but keep diagnostics, retries, publication and link order unchanged.
	runs: []Child_Run
	if len(order) > max(os.get_processor_core_count(), 1) {
		slice.stable_sort_by(order[:], proc(a, b: Part_Job) -> bool {return a.bytes > b.bytes})
		jobs := make([][]string, len(order), context.temp_allocator)
		for job, i in order do jobs[i] = commands[job.index]
		runs = make([]Child_Run, len(order))
		for run, i in compile_queued(jobs, objects) do runs[order[i].index] = run
	} else {
		runs = compile_queued(commands[:], objects)
	}
	// A file gets only the name of a struct its code doesn't reach into, as the generator decides: see `needs_of`. If it missed a way in,
	// the C compiler says so, and that file is compiled again with every type in full, as all were before. The compiler's own tests run
	// with a `-debug` build, which stops here instead, so what was missed is found.
	when !ODIN_DEBUG {
		again := make([dynamic][]string, context.temp_allocator)
		which := make([dynamic]int, context.temp_allocator)
		for run, j in runs {
			if run.cant_start != "" || run.code == 0 || !strings.contains(string(run.stderr), "incomplete") do continue
			command := commands[j]
			write_atomic(command[len(command) - 3], part_text(parts, compiling[j], true, &part))
			append(&again, command)
			append(&which, j)
		}
		if len(again) > 0 {
			for run, k in compile_queued(again[:], nil) do runs[which[k]] = run
		}
	}
	for run, j in runs {
		if run.cant_start != "" || run.code != 0 {
			for object in objects do if object != "" do os.remove(object)
			for i in compiling do os.remove(fmt.tprintf("%s.d", objects[i]))
			if run.cant_start != "" do fmt.eprintfln("sloppy: can't run %s: %s", commands[j][0], run.cant_start)
			else do report_c_failure(commands[j][0], string(run.stderr))
			os.exit(1)
		}
	}
	// What the files compiled now read. If that isn't what the list had, as on a first build, they're kept by the names it gives, which the next build
	// will look for; the files kept from before are compiled again then. None is kept if a file changed while it was read. When only some were
	// compiled, what the rest read last time is still on the list: without it, two sets of files that read different headers would each change
	// the list the other's objects are named by, and each build would compile one set again.
	if len(compiling) > 0 {
		program_dir := filepath.dir(stem)
		paths := make([dynamic]string, context.temp_allocator)
		for i in compiling {
			depfile := fmt.tprintf("%s.d", objects[i])
			append(&paths, ..deps_of(depfile, program_dir))
			os.remove(depfile)
		}
		if len(compiling) < len(kept) do append(&paths, ..read)
		slice.sort(paths[:])
		now := slice.unique(paths[:])
		moved := deps_moved(now, started, filepath.dir(filepath.dir(program_dir))) // the cache is above its programs
		if !slice.equal(now, read) && !moved {
			deps_list_write(list, now)
			shared_hash = xxhash.XXH3_64(transmute([]u8)strings.concatenate({strings.to_string(shared), deps_states(now)}, context.temp_allocator))
		}
		for i in compiling {
			if moved || keep == .None do continue
			// Only a build with debug information needs the C beside its object.
			name := fmt.tprintf("%s-%016x", stem, part_key(parts, i, shared_hash))
			kept[filepath.base(name)] = true
			was := strings.trim_suffix(objects[i], fmt.tprintf(".o.%d.tmp", os.get_pid()))
			if keep == .All && was != name do _ = os.link(fmt.tprintf("%s.c", was), fmt.tprintf("%s.c", name))
			_ = os.link(objects[i], fmt.tprintf("%s.o", name))
		}
	}
	// Removes what this program's earlier builds kept and this one didn't use.
	if entries, err := os.read_all_directory_by_path(filepath.dir(stem), context.temp_allocator); err == nil {
		prefix := fmt.tprintf("%s-", filepath.base(stem))
		for entry in entries {
			name := entry.name
			if !strings.has_prefix(name, prefix) || !(strings.has_suffix(name, ".o") || strings.has_suffix(name, ".c")) do continue
			if len(name) != len(prefix) + 16 + 2 do continue
			if (keep == .All || keep == .Objects && strings.has_suffix(name, ".o")) && name[:len(name) - 2] in kept do continue
			os.remove(entry.fullpath)
		}
	}
	once := make([dynamic]string, 0, len(objects))
	for object in objects do if object != "" do append(&once, object)
	return once[:]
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
