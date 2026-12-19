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

// `sloppy test --since REV`: the tests, then each function someone wrote that differs from the same program at REV and that no test entered. What a
// test entered is what a watcher records to choose tests by (test_select.odin), and what "differs" means is what a watcher's choice goes by too: a
// function's C, with what it mentions that has no byte of its own, without its source positions, so a comment or a moved line isn't a change. What's
// made for a function, as a query's function is, counts as part of it, and so does the text of its head, where its defaults are.
//
// Both sides are made the same way, each by this compiler run again as a child, once the tests are over: the program at REV from git, put in the cache
// without touching the working tree or the index, and the program as it is now. Each is generated with every function someone wrote, called or not,
// since a function no test reaches isn't in the test program at all, and that's the one most worth saying. A run of the tests can't do that itself, as
// a function nothing calls can fail to generate where a build would never look at it. A package another one imports is checked with it, so a
// project's run checks only the packages nothing has covered yet.
//
// The records are kept in the cache from one `--since` run to the next, so a second run after an edit runs only the tests it can have changed, as
// under a watcher, with what a run outside one can see differently said in `since_key`.

// What `--since` was given, and whether `--no-untested` makes a changed function no test ran a failure.
since_rev: string
since_strict: bool

// In the child that writes what each function is, the file to write.
since_identities_out: string

// In a strict build, what the test program linked, by its contents (`lab_kit_identity`): a kit prepared again can change what a test does
// without changing a function in it. Its path is left out, so a kit moved elsewhere is the same.
since_kit: string

// A project's run gives each package's run this file, to say what its tests entered, so the report is one for the whole project.
SINCE_REPORT :: "SLOPPY_SINCE_REPORT"
// Where a fixture of the whole run's host says what it ran.
SINCE_HOSTS :: "SLOPPY_SINCE_HOSTS"

Since_Fn :: struct {
	hash:  u64,
	place: Cover_Place,
}

// What one side of the comparison found: each function by C name, and the packages that were checked, from the repository's top.
@(private = "file")
Since_Side :: struct {
	fns:     map[string]Since_Fn,
	covered: map[string]bool,
}

// The child: generates the program with every function in it, and writes each one's number and place, then each generic function nothing made, by its
// text, and the packages it checked.
since_write_identities :: proc(file: ^Source_File, out: string) -> ! {
	test_since, test_cover, since_everything = true, true, true
	_ = generate_c(file, .Tests)
	since_write_found(file, out)
}

// What a pass with every function someone wrote in it found, by `since_hashes` and `cover_places`, written for `since_identities` to read. A strict
// build finds them from what it lowered: see `lab_cover_finish`.
since_write_found :: proc(file: ^Source_File, out: string) -> ! {
	b := strings.builder_make()
	if dir := since_relative(program_dir(file.path)); dir != "" do fmt.sbprintf(&b, "package\t%s\n", machine_text(dir))
	for pkg in c.packages {
		if pkg.lib != nil || pkg.dir == "" do continue
		if dir := since_relative(pkg.dir); dir != "" do fmt.sbprintf(&b, "package\t%s\n", machine_text(dir))
	}
	for name, number in since_hashes {
		place := cover_places[name] or_continue
		fmt.sbprintf(&b, "%x\t%s\t%s\t%d\t%s\n", (number ~ since_headers[name]) * 0x100000001b3, name, machine_text(place.file), place.line, machine_text(place.what))
	}
	for f in since_generics {
		if since_was_made(f) do continue
		name := fmt.tprintf("generic %s:%s.%s", since_package_id(f.pkg), f.owner != nil ? f.owner.name : "", f.name)
		fmt.sbprintf(&b, "%x\t%s\t%s\t%d\t%s\n", since_text_hash(f, true), machine_text(name), machine_text(path_at(f.pkg.file, f.decl.pos.offset)), f.decl.pos.line, machine_text(since_shown(f)))
	}
	write_atomic(out, strings.to_string(b))
	os.exit(0)
}

// The child's own: what it says goes to a file beside what it writes, as it runs beside others whose output is the run's.
since_identities_say_aside :: proc(out: string) {
	fd := posix.open(fmt.ctprintf("%s.err", out), {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 do return
	posix.dup2(fd, 2)
	posix.close(fd)
}

// The repository the child is told the program is in, as the copy at a commit is somewhere else.
since_set_top :: proc(top: string) {
	since_top_dir, since_top_real = top, real_path(top)
}

@(private = "file")
read_identities :: proc(path: string, into: ^Since_Side) -> bool {
	text, err := os.read_entire_file(path, context.allocator)
	if err != nil do return false
	rest := string(text)
	for line in strings.split_lines_iterator(&rest) {
		fields := strings.split(line, "\t")
		if len(fields) == 2 && fields[0] == "package" do into.covered[unescaped(fields[1])] = true
		if len(fields) != 5 do continue
		name := unescaped(fields[1])
		if name in into.fns do continue
		number, _ := strconv.parse_u64_of_base(fields[0], 16)
		at, _ := strconv.parse_int(fields[3])
		into.fns[name] = {number, {unescaped(fields[2]), at, unescaped(fields[4])}}
	}
	return true
}

@(private = "file")
git :: proc(args: ..string) -> (out: string, ok: bool) {
	command := make([dynamic]string)
	append(&command, "git")
	append(&command, ..args)
	run := run_child(command[:], capture = true)
	exit_if_told_to_stop()
	if run.cant_start != "" {
		fmt.eprintln("sloppy: `--since` asks git what changed, and there's no `git` on the PATH.")
		os.exit(1)
	}
	return strings.trim_right_space(string(run.stdout)), run.code == 0
}

real_path :: proc(path: string) -> string {
	real := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator))
	if real == nil {
		whole, err := absolute_path(path, context.allocator)
		return err == nil ? whole : path
	}
	defer posix.free(real)
	return strings.clone(string(real))
}

@(private = "file")
under :: proc(path, dir: string) -> bool {
	return path == dir || strings.has_prefix(path, dir) && (strings.has_suffix(dir, "/") || len(path) > len(dir) && path[len(dir)] == '/')
}

// A path from the repository's top, `.` for the top, or nothing for what isn't in it.
@(private = "file")
since_relative :: proc(path: string) -> string {
	real := real_path(path)
	for top in ([]string{since_top_real, since_top_dir}) {
		if top == "" || !under(real, top) do continue
		return real == top ? "." : strings.clone(real[len(top) + 1:])
	}
	return ""
}

// The directory `--since`'s own things go in: the programs at each commit asked for, what each function was there, and the records that choose tests.
// `prune_cache` removes what hasn't been used for a while, and `sloppy clean` all of it.
since_cache :: proc() -> string {
	base := cache_dir()
	if base == "" {
		fmt.eprintln("sloppy: `--since` keeps the program as it was in the cache, and there's no cache, as neither HOME nor XDG_CACHE_HOME is set.")
		os.exit(1)
	}
	dir := fmt.aprintf("%s/since", base)
	if err := make_directories(dir); err != nil {
		fmt.eprintfln("sloppy: can't create %s: %s", dir, os.error_string(err))
		os.exit(1)
	}
	return dir
}

program_dir :: proc(path: string) -> string {
	dir := path_is_dir(path) ? path : filepath.dir(path)
	return dir == "" ? "." : dir
}

// The commit `--since` names, found before anything runs.
@(private = "file")
since_sha: string

// Before anything is built: the repository, the commit, and that the program is in the repository, so a mistake in any is said at once.
since_find_commit :: proc(path: string) {
	dir := program_dir(path)
	found, in_git := git("-C", dir, "rev-parse", "--show-toplevel")
	if !in_git || found == "" {
		fmt.eprintfln("sloppy: `--since` compares with what git has, and `%s` isn't in a git repository.", dir)
		os.exit(1)
	}
	since_set_top(real_path(found))
	commit, known := git("-C", since_top_dir, "rev-parse", "--verify", "--quiet", "--end-of-options", strings.concatenate({since_rev, "^{commit}"}))
	if !known || commit == "" {
		fmt.eprintfln("sloppy: git has no commit `%s` in %s. `--since` takes a branch, a tag or a commit, as `--since master`.", since_rev, since_top_dir)
		os.exit(1)
	}
	since_sha = commit
	if real := real_path(path); !under(real, since_top_dir) {
		fmt.eprintfln("sloppy: `%s` is %s, which isn't in the repository at %s, so git can't say what it was at `%s`.", path, real, since_top_dir, since_rev)
		os.exit(1)
	}
}

// The program's projects at the commit, in a directory of the cache that's made once for each commit and set of projects: the projects it's made of
// now, each whole, since a package can be added or renamed since, or the program's own directory if it has no project. Read from a private index into
// a directory of its own, so neither the working tree nor the index is touched, and `export-ignore` leaves nothing out. A submodule is read from its
// own repository, when that has the commit; `unfollowed` beside the tree names those that couldn't be.
@(private = "file")
since_tree :: proc(path: string, projects: []string) -> (tree: string) {
	top, sha := since_top_dir, since_sha
	roots := make([dynamic]string)
	for root in projects {
		real := real_path(root)
		if under(real, top) do append(&roots, real == top ? "" : real[len(top) + 1:])
	}
	if len(roots) == 0 {
		real := real_path(program_dir(path))
		append(&roots, real == top ? "" : real[len(top) + 1:])
	}
	slice.sort(roots[:])
	// One inside another is part of it already.
	kept := make([dynamic]string)
	for root in roots {
		inside := false
		for outer in kept do inside = inside || outer == "" || under(root, outer)
		if !inside do append(&kept, root)
	}
	dir := fmt.aprintf("%s/%016x", since_cache(), hash.fnv64a(transmute([]u8)fmt.tprintf("%s\n%s\n%s", top, sha, strings.join(kept[:], "\n"))))
	tree = fmt.aprintf("%s/tree", dir)
	if path_is_dir(tree) {
		posix.utimes(strings.clone_to_cstring(dir), nil)
		return tree
	}
	make_directories(dir)
	unfinished := fmt.aprintf("%s/tree.%d.tmp", dir, posix.getpid())
	index := fmt.aprintf("%s/index.%d.tmp", dir, posix.getpid())
	given_up :: proc(unfinished, index, said: string) -> ! {
		posix.unsetenv("GIT_INDEX_FILE")
		os.remove_all(unfinished)
		os.remove(index)
		exit_if_told_to_stop()
		fmt.eprintln(said)
		os.exit(1)
	}
	checked :: proc(ok: bool, unfinished, index, said: string) {
		if told_to_stop() || !ok do given_up(unfinished, index, said)
	}
	os.remove_all(unfinished)
	os.remove(index)
	make_directories(unfinished)
	posix.setenv("GIT_INDEX_FILE", strings.clone_to_cstring(index), true)
	for root in kept {
		if root == "" {
			_, read := git("-C", top, "read-tree", sha)
			checked(read, unfinished, index, fmt.tprintf("sloppy: git couldn't read the tree of `%s` in %s", since_rev, top))
			continue
		}
		// A project that wasn't there at the commit isn't read, and its packages are all new.
		_, there := git("-C", top, "cat-file", "-e", fmt.tprintf("%s:%s", sha, root))
		checked(true, unfinished, index, "")
		if !there do continue
		_, read := git("-C", top, "read-tree", fmt.tprintf("--prefix=%s/", root), fmt.tprintf("%s:%s", sha, root))
		checked(read, unfinished, index, fmt.tprintf("sloppy: git couldn't read `%s` at `%s` in %s", root, since_rev, top))
	}
	_, written := git("-C", top, "checkout-index", "--all", fmt.tprintf("--prefix=%s/", unfinished))
	checked(written, unfinished, index, fmt.tprintf("sloppy: git couldn't write out the program at `%s` into %s", since_rev, unfinished))
	// Submodules are links to a commit of another repository, which `checkout-index` leaves out.
	unfollowed := make([dynamic]string)
	links, listed := git("-C", top, "ls-files", "--stage")
	checked(listed, unfinished, index, fmt.tprintf("sloppy: git couldn't list the program at `%s`", since_rev))
	for line in strings.split_lines(links) {
		if !strings.has_prefix(line, "160000 ") do continue
		fields := strings.fields(line[:strings.index_byte(line, '\t')])
		at := line[strings.index_byte(line, '\t') + 1:]
		if !since_submodule(fmt.tprintf("%s/%s", top, at), fields[1], fmt.tprintf("%s/%s", unfinished, at), fmt.tprintf("%s.sub", index)) do append(&unfollowed, at)
		checked(true, unfinished, index, "")
	}
	posix.unsetenv("GIT_INDEX_FILE")
	os.remove(index)
	write_atomic(fmt.tprintf("%s/unfollowed", dir), strings.join(unfollowed[:], "\n"))
	// Two runs at once can each make it, and the second to finish leaves the first's.
	if os.rename(unfinished, tree) != nil do os.remove_all(unfinished)
	return tree
}

// A submodule's commit out of its own repository, into `into`, with its own submodules. False when it isn't there to read.
@(private = "file")
since_submodule :: proc(repository, commit, into, index: string) -> bool {
	if !path_exists(fmt.tprintf("%s/.git", repository)) do return false
	if _, has := git("-C", repository, "cat-file", "-e", strings.concatenate({commit, "^{commit}"})); !has do return false
	saved := os.get_env("GIT_INDEX_FILE", context.allocator)
	defer posix.setenv("GIT_INDEX_FILE", strings.clone_to_cstring(saved), true)
	posix.setenv("GIT_INDEX_FILE", strings.clone_to_cstring(index), true)
	defer os.remove(index)
	if _, read := git("-C", repository, "read-tree", commit); !read do return false
	make_directories(into)
	if _, written := git("-C", repository, "checkout-index", "--all", fmt.tprintf("--prefix=%s/", into)); !written do return false
	links, _ := git("-C", repository, "ls-files", "--stage")
	all := true
	for line in strings.split_lines(links) {
		if !strings.has_prefix(line, "160000 ") do continue
		fields := strings.fields(line[:strings.index_byte(line, '\t')])
		at := line[strings.index_byte(line, '\t') + 1:]
		all = since_submodule(fmt.tprintf("%s/%s", repository, at), fields[1], fmt.tprintf("%s/%s", into, at), fmt.tprintf("%s.sub", index)) && all
	}
	return all
}

// The packages to compare, those that import the most first, as what one imports is checked with it and needn't be checked again.
@(private = "file")
by_imports :: proc(roots: []string) -> []string {
	Counted :: struct {
		dir:     string,
		imports: int,
	}
	counted := make([dynamic]Counted)
	for dir in roots {
		n := 0
		for file in slop_files_in(dir) {
			text, _ := os.read_entire_file(file, context.temp_allocator)
			rest := string(text)
			for line in strings.split_lines_iterator(&rest) do if strings.has_prefix(line, "import ") && !strings.has_prefix(line, "import std/") do n += 1
		}
		append(&counted, Counted{dir, n})
	}
	slice.stable_sort_by(counted[:], proc(a, b: Counted) -> bool {return a.imports > b.imports})
	out := make([]string, len(counted))
	for each, i in counted do out[i] = each.dir
	return out
}

// What each function someone wrote is, as it is now and at REV, for the packages in `roots` and what they import. Each side checks one package at a time,
// the next that nothing checked so far has covered, the two sides at once if `--jobs` allows. What's at REV is kept for that commit. A package that
// doesn't check at REV is said, and everything in it counts as changed, since it has nothing there.
@(private = "file")
since_identities :: proc(roots, projects: []string, options: Options, one_package: bool) -> (now, then: Since_Side) {
	now = {make(map[string]Since_Fn), make(map[string]bool)}
	then = {make(map[string]Since_Fn), make(map[string]bool)}
	tree := since_tree(roots[0], projects)
	unfollowed, _ := os.read_entire_file(fmt.tprintf("%s/unfollowed", filepath.dir(tree)), context.allocator)
	ordered := by_imports(roots)
	child :: proc(path, out, top: string, options: Options) -> []string {
		command := make([dynamic]string)
		append(&command, os.args[0], "test", "--since-identities", out, "--since-top", top)
		if options.release do append(&command, "--release")
		if options.symbols do append(&command, "-g")
		append(&command, path)
		return command[:]
	}
	said :: proc(out: string) -> string {
		text, _ := os.read_entire_file(fmt.tprintf("%s.err", out), context.allocator)
		os.remove(fmt.tprintf("%s.err", out))
		return string(text)
	}
	now_next, then_next := 0, 0
	for {
		commands := make([dynamic][]string)
		now_root, then_root, now_file, then_file := "", "", "", ""
		for now_next < len(ordered) && (since_relative(ordered[now_next]) in now.covered) do now_next += 1
		if now_next < len(ordered) {
			now_root = ordered[now_next]
			now_next += 1
			now_file = fmt.aprintf("%s/now.%d.%d.tmp", since_cache(), posix.getpid(), now_next)
			append(&commands, child(now_root, now_file, since_top_dir, options))
		}
		// At REV: what's kept is read as it's come to, and what's missing there is new.
		for then_root == "" && then_next < len(ordered) {
			inside := since_relative(ordered[then_next])
			then_next += 1
			at := inside == "." ? tree : fmt.tprintf("%s/%s", tree, inside)
			if inside in then.covered || !path_exists(at) do continue
			// A strict build says what a function is from what it lowered, and stock from its C, so each keeps its own.
			// And a strict build lowers with the facts of the kit's prepared C, so it's in the key too.
			key := fmt.tprintf("%s\n%s\n%v%v%s%s", inside, compiler_identity(), options.release, options.symbols, ir_only_build ? "\nstrict" : "", since_kit)
			file := fmt.aprintf("%s/%016x.fns", filepath.dir(tree), hash.fnv64a(transmute([]u8)key))
			if read_identities(file, &then) do continue
			if failed, err := os.read_entire_file(fmt.tprintf("%s.failed", file), context.allocator); err == nil {
				then.covered[inside] = true
				since_failed_at_rev(inside, at, string(failed), string(unfollowed))
				continue
			}
			then_root, then_file = at, file
			append(&commands, child(at, file, tree, options))
		}
		if len(commands) == 0 do break
		runs := run_children(commands[:], at_most = max(options.jobs, 1))
		// A stop leaves nothing kept that would say the program doesn't check.
		if told_to_stop() {
			if now_file != "" do os.remove(now_file)
			if then_file != "" do os.remove(then_file)
			exit_if_told_to_stop()
		}
		k := 0
		if now_root != "" {
			run := runs[k]
			k += 1
			text := said(now_file)
			if run.code != 0 || !read_identities(now_file, &now) {
				if one_package {
					fmt.eprintf("sloppy: can't tell which functions changed, as the program as it is now didn't generate:\n%s", text)
					os.exit(1)
				}
				// Its tests didn't build either, which its own run said.
				now.covered[since_relative(now_root)] = true
			}
			os.remove(now_file)
		}
		if then_root != "" {
			run := runs[k]
			text := said(then_file)
			inside := then_root == tree ? "." : then_root[len(tree) + 1:]
			if run.code == 0 && read_identities(then_file, &then) do continue
			then.covered[inside] = true
			// Only a child that ended by itself said the program doesn't check; one a signal ended is asked again next time.
			if run.code > 0 && run.code < 128 && !run.timed_out && len(unfollowed) == 0 do write_atomic(fmt.tprintf("%s.failed", then_file), text)
			if run.code >= 128 {
				fmt.eprintfln("sloppy: checking `%s` at `%s` was ended by signal %d, so everything in it counts as changed this time.", inside, since_rev, run.code - 128)
			} else {
				since_failed_at_rev(inside, then_root, text, string(unfollowed))
			}
		}
	}
	return
}

@(private = "file")
since_failed_at_rev :: proc(inside, at, said, unfollowed: string) {
	if len(unfollowed) > 0 {
		fmt.eprintfln("sloppy: `%s` didn't check at `%s`, and the program has a submodule `--since` can't follow there (%s), so everything in it counts as changed.", inside, since_rev, strings.join(strings.split_lines(unfollowed), ", "))
		return
	}
	if strings.contains(said, "sloppy install") {
		// What a commit's `sloppy.scoop` names is only what `sloppy install` fetched, and nothing here fetches it.
		fmt.eprintfln("sloppy: `%s` didn't check at `%s`, as it needs dependencies that weren't installed there, so everything in it counts as changed. `sloppy check %s` says which.", inside, since_rev, at)
		return
	}
	fmt.eprintfln("sloppy: `%s` doesn't check at `%s`, so everything in it counts as changed. `sloppy check %s` says why.", inside, since_rev, at)
}

// Records for choosing tests, kept for each package, as a watcher keeps them for its run. They hold only while everything a test can see but its code is
// as it was, which a watcher has for free, and this has to look at: see `since_key`.
@(private = "file")
since_stem: string

since_records_dir :: proc() -> string {
	dir := fmt.aprintf("%s/records", since_cache())
	make_directories(dir)
	posix.utimes(strings.clone_to_cstring(dir), nil)
	return dir
}

// What in the environment is left out of what a test's result can depend on: what changes with where a shell is or which terminal it's in, and what
// the compiler and the runs under it set for themselves. Anything else in the environment counts, as a test can read it.
SINCE_UNSEEN :: []string {
	"_", "PWD", "OLDPWD", "SHLVL", "TERM", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID", "COLUMNS", "LINES", "WINDOWID", "WINDOWPATH",
	"DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "XDG_SESSION_ID", "XDG_SESSION_TYPE", "XDG_SESSION_CLASS", "XDG_SEAT", "XDG_VTNR", "TMUX", "TMUX_PANE",
	"STY", "WINDOW", "VTE_VERSION", "GPG_TTY", "INVOCATION_ID", "JOURNAL_STREAM", "MANAGERPID", "SYSTEMD_EXEC_PID", "HYPRLAND_INSTANCE_SIGNATURE",
	"SWAYSOCK", "I3SOCK", "SECURITYSESSIONID",
	"SLOPPY_TEST_RUN", "SLOPPY_TEST_BROKER", "SLOPPY_TEST_COVER", "SLOPPY_TEST_SELECT", "SLOPPY_TEST_SELECT_ALL", "SLOPPY_TEST_RERUN_ON", "SLOPPY_TEST_STARTS",
	"SLOPPY_TEST_DIR", "SLOPPY_TEST_DEADLINE", SINCE_REPORT, SINCE_HOSTS,
}
SINCE_UNSEEN_PREFIXES :: []string{"SSH_", "KITTY_", "ALACRITTY_", "KONSOLE_", "WEZTERM_", "GHOSTTY_"}

// What else a test's result can depend on besides the functions it entered, and which is the same under a watcher from one run to the next: this
// compiler, how it was asked to build, the environment, and what's read that isn't source, which a watcher runs everything for when it changes.
@(private = "file")
since_key :: proc(options: Options) -> string {
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s\n%v %v %v %v\n%x\n", compiler_identity(), options.release, options.sanitize, options.tsan, options.symbols, since_inputs)
	if since_kit != "" do fmt.sbprintf(&b, "kit %s\n", since_kit)
	vars, _ := os.environ(context.allocator)
	slice.sort(vars)
	each: for v in vars {
		name := v[:max(strings.index_byte(v, '='), 0)]
		for unseen in SINCE_UNSEEN do if name == unseen do continue each
		// Where the kit is: what's in it is `since_kit`.
		if since_kit != "" && (name == "SLOPPY_LAB_IR_ONLY" || name == "SLOPPY_LAB_PLUGIN" || name == "SLOPPY_LAB_IR_PREPARED" || name == "SLOPPY_KIT") do continue
		for prefix in SINCE_UNSEEN_PREFIXES do if strings.has_prefix(name, prefix) do continue each
		fmt.sbprintf(&b, "%s\n", v)
	}
	return fmt.aprintf("%016x", hash.fnv64a(transmute([]u8)strings.to_string(b)))
}

// Before a package's tests run: where its records are, held for this run alone, and whether they can be used at all.
since_prepare :: proc(path: string, options: Options) {
	dir := since_records_dir()
	whole, err := absolute_path(path, context.allocator)
	if err != nil do whole = path
	since_stem = fmt.aprintf("%s/%016x", dir, hash.fnv64a(transmute([]u8)whole))
	// Two runs of one package at once would each rewrite what the other reads, so the second waits.
	hold_exclusively(fmt.tprintf("%s.lock", since_stem))
	key := since_key(options)
	key_path := fmt.aprintf("%s.key", since_stem)
	was, _ := os.read_entire_file(key_path, context.allocator)
	if string(was) != key || os.get_env("SLOPPY_TEST_SELECT_ALL", context.temp_allocator) != "" || since_strict {
		// CI never chooses, and `--no-untested` is for CI.
		posix.setenv("SLOPPY_TEST_SELECT_ALL", "1", true)
	}
	write_atomic(key_path, key)
	posix.setenv("SLOPPY_TEST_SELECT", strings.clone_to_cstring(dir), true)
	if os.get_env(SINCE_HOSTS, context.temp_allocator) == "" {
		hosts := fmt.aprintf("%s.hosts-now", since_stem)
		os.remove(hosts)
		posix.setenv(SINCE_HOSTS, strings.clone_to_cstring(hosts), true)
	}
}

// What this package's tests entered, by name, from its records, which have the tests this run left as well as those it ran.
@(private = "file")
since_entered :: proc() -> map[string]bool {
	entered := make(map[string]bool)
	text, err := os.read_entire_file(fmt.tprintf("%s.ran", since_stem), context.allocator)
	if err != nil do return entered
	rest := string(text)
	for line in strings.split_lines_iterator(&rest) {
		fields := strings.split_n(line, "\t", 4)
		if len(fields) != 4 do continue
		slots := fields[2]
		for word in strings.fields_iterator(&slots) {
			slot, _ := strconv.parse_int(word)
			if name, known := since_slot_names[slot]; known do entered[name] = true
		}
	}
	return entered
}

// After a package's tests. On its own it compares, says what changed and wasn't run, and gives the run's exit code; in a project's run it says what its
// tests entered, and the project's run does the rest.
since_finish :: proc(path: string, code: int, options: Options) -> int {
	if since_stem == "" do return code
	entered := since_entered()
	if report := os.get_env(SINCE_REPORT, context.temp_allocator); report != "" {
		b := strings.builder_make()
		fmt.sbprintf(&b, "package\t%s\n", machine_text(path))
		for root in c.projects do fmt.sbprintf(&b, "project\t%s\n", machine_text(root))
		for name in entered do fmt.sbprintf(&b, "ran\t%s\n", name)
		for name, number in since_hashes do fmt.sbprintf(&b, "hash\t%s\t%x\n", name, number)
		append_to(report, strings.to_string(b))
		return code
	}
	projects := make([dynamic]string)
	for root in c.projects do append(&projects, root)
	now, then := since_identities({path}, projects[:], options, true)
	return since_say(now, then, entered, since_hashes, nil, os.get_env(SINCE_HOSTS, context.allocator), fmt.tprintf("%s.hosts", since_stem), code)
}

// A project's run: the files its packages and the hosts of its fixtures add to, made before any of them starts.
since_project_begin :: proc() -> string {
	dir := since_records_dir()
	report := fmt.aprintf("%s/report.%d.tmp", dir, posix.getpid())
	write_atomic(report, "")
	hosts := fmt.aprintf("%s/hosts-now.%d.tmp", dir, posix.getpid())
	os.remove(hosts)
	posix.setenv(SINCE_REPORT, strings.clone_to_cstring(report), true)
	posix.setenv(SINCE_HOSTS, strings.clone_to_cstring(hosts), true)
	return report
}

// Once every package has run and the fixtures for the whole run have ended: every package of the project compared, those without tests too, with what
// each package's tests entered. A package whose tests didn't build said nothing, and that's said.
since_project_end :: proc(report: string, ran: []string, all: []string, code: int, options: Options) -> int {
	defer os.remove(report)
	hosts := os.get_env(SINCE_HOSTS, context.allocator)
	entered := make(map[string]bool)
	hashes := make(map[string]u64)
	said := make(map[string]bool)
	// The projects the program is made of, which the copy at REV has to have: this one, and those the packages that built said they depend on.
	projects := make(map[string]bool)
	if root := find_project_root("."); root != "" do projects[root] = true
	if text, err := os.read_entire_file(report, context.allocator); err == nil {
		rest := string(text)
		for line in strings.split_lines_iterator(&rest) {
			fields := strings.split(line, "\t")
			switch {
			case len(fields) == 2 && fields[0] == "package": said[unescaped(fields[1])] = true
			case len(fields) == 2 && fields[0] == "project": projects[unescaped(fields[1])] = true
			case len(fields) == 2 && fields[0] == "ran": entered[fields[1]] = true
			case len(fields) == 3 && fields[0] == "hash":
				number, _ := strconv.parse_u64_of_base(fields[2], 16)
				hashes[fields[1]] = number
			}
		}
	}
	unknown := make([dynamic]string)
	for dir in ran do if dir not_in said do append(&unknown, dir)
	slice.sort(unknown[:])
	roots := make([dynamic]string)
	for dir in all do if len(slop_files_in(dir)) > 0 do append(&roots, dir)
	if len(roots) == 0 do return code
	project_list, _ := slice.map_keys(projects)
	now, then := since_identities(roots[:], project_list, options, false)
	root, _ := absolute_path(".", context.allocator)
	return since_say(now, then, entered, hashes, unknown[:], hosts, fmt.tprintf("%s/%016x.hosts", since_records_dir(), hash.fnv64a(transmute([]u8)root)), code)
}

@(private = "file")
append_to :: proc(path, text: string) {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.WRONLY, .APPEND, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 do return
	defer posix.close(fd)
	left := text
	for len(left) > 0 {
		wrote := posix.write(fd, raw_data(left), uint(len(left)))
		if wrote < 0 && posix.errno() == .EINTR do continue
		if wrote <= 0 do return
		left = left[wrote:]
	}
}

// What a fixture's host said it ran, by the fixture's key: its own function with its number, then each function it entered with theirs.
@(private = "file")
Hosted :: struct {
	host:    string,
	number:  u64,
	entered: map[string]u64,
}

@(private = "file")
read_hosted :: proc(path, prefix: string) -> map[string]Hosted {
	out := make(map[string]Hosted)
	text, err := os.read_entire_file(path, context.allocator)
	if err != nil do return out
	rest := string(text)
	name_and_number :: proc(word: string) -> (string, u64) {
		colon := strings.last_index_byte(word, ':')
		if colon < 0 do return word, 0
		number, _ := strconv.parse_u64_of_base(word[colon + 1:], 16)
		return word[:colon], number
	}
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, prefix) do continue
		fields := strings.split_n(line[len(prefix):], "\t", 3)
		if len(fields) != 3 do continue
		h := Hosted{entered = make(map[string]u64)}
		h.host, h.number = name_and_number(fields[1])
		words := fields[2]
		for word in strings.fields_iterator(&words) {
			name, number := name_and_number(word)
			h.entered[name] = number
		}
		out[fields[0]] = h
	}
	return out
}

// What hosts ran, in this run or in an earlier one, by function, as this run's build numbers them: what a host said this time replaces what it said
// before, and what it said before counts only while its fixture and each function are as they were, as it would do the same again. A fixture that
// changed was run again, or its tests weren't run, and either way its record goes.
@(private = "file")
since_hosted :: proc(hosts_now, hosts_kept: string, hashes: map[string]u64) -> map[string]bool {
	ran := make(map[string]bool)
	now := read_hosted(hosts_now, "host\t")
	kept := read_hosted(hosts_kept, "")
	for key, h in now do kept[key] = h
	b := strings.builder_make()
	for key, h in kept {
		_, this_run := now[key]
		if !this_run && (h.number == 0 || hashes[h.host] != h.number) do continue
		fmt.sbprintf(&b, "%s\t%s:%x\t", key, h.host, h.number)
		for name, number in h.entered {
			fmt.sbprintf(&b, "%s:%x ", name, number)
			if this_run || hashes[name] == number do ran[name] = true
		}
		strings.write_byte(&b, '\n')
	}
	write_atomic(hosts_kept, strings.to_string(b))
	if hosts_now != "" do os.remove(hosts_now)
	return ran
}

@(private = "file")
place_before :: proc(a, b: Cover_Place) -> bool {
	if a.file != b.file do return a.file < b.file
	if a.line != b.line do return a.line < b.line
	return a.what < b.what
}

// The report as people read it, here or from `--machine`'s lines in a run with `--report`: what wasn't run, by file and line, and how many changed.
since_print :: proc(rev: string, untested: []Cover_Place, changed: int, unknown: []string) {
	slice.sort_by(untested, place_before)
	if changed == 0 && len(unknown) == 0 {
		fmt.printfln("no function has changed since %s", rev)
	} else if changed > 0 && len(untested) == 0 {
		if changed == 1 do fmt.printfln("the 1 function changed since %s was run by a test", rev)
		else do fmt.printfln("all %d functions changed since %s were run by a test", changed, rev)
	} else if changed > 0 {
		fmt.printfln("changed since %s and not run by any test:", rev)
		width := 0
		for p in untested do width = max(width, len(fmt.tprintf("%s:%d", p.file, p.line)))
		for p in untested {
			place := fmt.tprintf("%s:%d", p.file, p.line)
			fmt.printfln("  %s%*s  %s", place, width - len(place), "", p.what)
		}
		fmt.printfln("%d of %d changed function%s %s run", len(untested), changed, changed == 1 ? "" : "s", len(untested) == 1 ? "wasn't" : "weren't")
	}
	if len(unknown) > 0 do fmt.printfln("what changed in %s isn't known, as %s tests didn't build", strings.join(unknown, ", "), len(unknown) == 1 ? "its" : "their")
}

// Says which changed functions no test entered, as a list by file and a count, or a line for each in `--machine`. Gives the run's exit code.
@(private = "file")
since_say :: proc(now, then: Since_Side, entered: map[string]bool, hashes: map[string]u64, unknown: []string, hosts_now, hosts_kept: string, code: int) -> int {
	hosted := since_hosted(hosts_now, hosts_kept, hashes)
	// By place, as a generic function is a C function for each type it's made for. One counts as run if any of its changed forms was.
	Place :: struct {
		place: Cover_Place,
		ran:   bool,
	}
	places := make(map[string]^Place)
	for name, fn in now.fns {
		if was, there := then.fns[name]; there && was.hash == fn.hash do continue
		key := fmt.tprintf("%s\x00%d\x00%s", fn.place.file, fn.place.line, fn.place.what)
		p, seen := places[key]
		if !seen {
			p = new(Place)
			p.place = fn.place
			places[key] = p
		}
		p.ran = p.ran || entered[name] || hosted[name]
	}
	untested := make([dynamic]Cover_Place)
	for _, p in places do if !p.ran do append(&untested, p.place)
	slice.sort_by(untested[:], place_before)
	if machine {
		for dir in unknown do fmt.printfln("unknown\t%s", machine_text(dir))
		for p in untested do fmt.printfln("untested\t%s\t%d\t%s", machine_text(p.file), p.line, machine_text(p.what))
		fmt.printfln("since\t%s\t%d\t%d", machine_text(since_rev), len(places), len(untested))
	} else {
		since_print(since_rev, untested[:], len(places), unknown)
	}
	if since_strict && len(untested) > 0 && code == 0 {
		fmt.eprintfln("sloppy: %s changed since %s %s run by any test, and `--no-untested` makes that a failure.", len(untested) == 1 ? "1 function" : fmt.tprintf("%d functions", len(untested)), since_rev, len(untested) == 1 ? "wasn't" : "weren't")
		return 1
	}
	return code
}
