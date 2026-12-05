#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// `sloppy install`: copies each dependency in a git repository into `vendor`, at the commit the manifest names, with their own dependencies beside them, and
// records what it put there. It's the only command that starts `git` or uses the network. What it fetches is someone else's, so nothing in it runs and
// nothing in it is trusted: there's no checkout, only a commit fetched into a bare repository, its tree listed, and each file's bytes read out and written
// by this code. sloppy-dev's DESIGN.md, "Projects and dependencies" has the reasons.

INSTALL_LIMIT_FLAG :: "--max-mb"
// How big one repository can get, downloaded or unpacked, before it's refused. A library is source, and this is far more than any needs.
INSTALL_DEFAULT_MB :: 512
INSTALL_MAX_FILES :: 50_000
// Long enough for a slow host, short enough that one that never answers gets noticed.
GIT_SECONDS :: 120
GIT_FETCH_SECONDS :: 900

// One library the program needs, and who asked for it.
@(private = "file")
Want :: struct {
	source:  Git_Source,
	tag:     string, // what the manifest that asked calls the commit, if it says. Nothing checks it, so it's only ever shown
	chain:   string, // `app -> kit -> icons`, by the name each project gives the next
	by_root: bool, // the program's own project names it, so its `rev` wins
	entry:   ^Vendored,
	fresh:   bool, // fetched this time, and still in the temporary directory
}

@(private = "file")
Install :: struct {
	root, vendor, tmp: string,
	record:  ^Vendor_Record,
	wants:   [dynamic]^Want, // in the order first asked for, which puts those nearest the program first
	by_key:  map[string]^Want,
	by_name: map[string]^Want,
	repos:   map[string]string, // the bare repository each URL is fetched into
	fetched: map[string]bool, // by URL and commit
	locals:  map[string]bool, // the local projects already read
	limit_mb: int,
	trees:   int,
	failed:  bool,
}

@(private = "file")
install_fail :: proc(inst: ^Install, format: string, args: ..any) {
	fmt.eprint("sloppy: ")
	fmt.eprintfln(format, ..args)
	inst.failed = true
}

run_install :: proc(args: []string) -> int {
	update := false
	names := make([dynamic]string)
	inst := Install{limit_mb = INSTALL_DEFAULT_MB}
	for i := 0; i < len(args); i += 1 {
		switch {
		case args[i] == "--update":
			update = true
		case args[i] == INSTALL_LIMIT_FLAG:
			i += 1
			if i >= len(args) do usage()
			mb, ok := strconv.parse_int(args[i])
			if !ok || mb < 1 do usage()
			inst.limit_mb = mb
		case strings.has_prefix(args[i], "-") || !update:
			usage()
		case:
			append(&names, args[i])
		}
	}
	inst.root = find_project_root(".")
	if inst.root == "" {
		fmt.eprintfln("sloppy: there's no `sloppy.scoop` here or above, so there's no project to install anything into.")
		return 1
	}
	inst.vendor, _ = filepath.join({inst.root, VENDOR_DIR}, context.allocator)
	inst.tmp = fmt.aprintf("%s/.install-%d", inst.vendor, os.get_pid())
	// And `vendor` itself, if this made it and put nothing there.
	defer os.remove(inst.vendor)
	defer os.remove_all(inst.tmp)

	// Every `git` this starts inherits these. A write past the limit fails with an error instead of killing the process, a prompt fails instead of waiting for
	// someone, and only protocols that just fetch are allowed, whatever a URL says.
	limit := posix.rlimit{}
	posix.getrlimit(.FSIZE, &limit)
	limit.rlim_cur = min(posix.rlim_t(inst.limit_mb) << 20, limit.rlim_max)
	posix.setrlimit(.FSIZE, &limit)
	posix.signal(.SIGXFSZ, auto_cast posix.SIG_IGN)
	posix.setenv("GIT_TERMINAL_PROMPT", "0", true)
	posix.setenv("GIT_ALLOW_PROTOCOL", "file:git:http:https:ssh", true)
	posix.setenv("LC_ALL", "C", true)
	for name in ([]cstring{"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE"}) do posix.unsetenv(name)

	if update && !update_revs(&inst, names[:]) do return 1

	inst.record = read_vendor_record(inst.vendor)
	walk_manifest(&inst, inst.root, nil, filepath.base(inst.root), true)
	for i := 0; i < len(inst.wants) && !inst.failed; i += 1 do resolve(&inst, inst.wants[i])
	if inst.failed do return 1
	return finish(&inst)
}

// Reads a project's `deps`: a local directory is read in turn for what it needs fetched, and anything in a repository is wanted. `origin` is where this project
// was fetched from, if it was; a directory it names is looked up there.
@(private = "file")
walk_manifest :: proc(inst: ^Install, dir: string, origin: ^Git_Source, chain: string, is_root: bool) {
	marker, _ := filepath.join({dir, "sloppy.scoop"}, context.allocator)
	data, err := os.read_entire_file(marker, context.allocator)
	// A directory without one is for `check` to report, where it's named.
	if err != nil do return
	file := new(Source_File)
	file.path, file.text = shown_path(marker), string(data)
	if origin != nil do file.path = fmt.aprintf("%s at %s, in %s", origin.git, origin.rev[:10], origin.path == "." ? "sloppy.scoop" : fmt.tprintf("%s/sloppy.scoop", origin.path))
	manifest := read_manifest(file)
	if len(file.diagnostics) > 0 {
		fmt.eprint(format_diagnostics(file))
		inst.failed = true
		return
	}
	for dep in manifest.deps {
		link := fmt.aprintf("%s -> %s", chain, dep.name)
		if !dep.is_git && origin == nil {
			whole := dep.dir.text
			if !filepath.is_abs(whole) do whole, _ = filepath.join({dir, whole}, context.allocator)
			real, real_err := absolute_path(whole, context.allocator)
			if real_err != nil || real in inst.locals do continue
			inst.locals[real] = true
			walk_manifest(inst, real, nil, link, false)
			continue
		}
		if dep.is_git && dep.rev.text == "" {
			if is_root do install_fail(inst, "`%s` has no `rev` yet. Run `sloppy %s --update %s`, which asks the repository which commit that is and writes it into `sloppy.scoop`.", dep.name, INSTALL_COMMAND, dep.name)
			else do install_fail(inst, "`%s` has no `rev`, in %s, so there's no saying which commit it means. That's for whoever keeps that library to write.", link, file.path)
			continue
		}
		source, why := dep_source(origin, dep)
		if why != "" {
			install_fail(inst, "%s, for `%s`: %s", file.path, link, why)
			continue
		}
		want(inst, source, link, is_root, dep.is_git ? dep.tag.text : "")
	}
}

@(private = "file")
want :: proc(inst: ^Install, source: Git_Source, chain: string, by_root: bool, tag: string) {
	key := vendor_key(source.git, source.path)
	if had, known := inst.by_key[key]; known {
		if had.source.rev == source.rev do return
		if had.by_root && !by_root {
			fmt.printfln("`%s` asks for %s at %s, and this project's own `deps` says %s, as `%s`, which is what's used", chain, shown_source(source), shown_commit(source.rev, tag), shown_commit(had.source.rev, had.tag), had.chain)
			return
		}
		install_fail(inst, "two commits of one library: `%s` asks for %s at %s, and `%s` asks for it at %s. Name the library in this project's own `deps` with the `rev` to use, which overrides both, or make the two agree. A program has one version of each library.%s", had.chain, shown_source(source), shown_commit(had.source.rev, had.tag), chain, shown_commit(source.rev, tag), likely_choice(had^, Want{source = source, tag = tag, chain = chain}))
		return
	}
	w := new(Want)
	w.source, w.tag, w.chain, w.by_root = source, tag, chain, by_root
	inst.by_key[key] = w
	append(&inst.wants, w)
}

@(private = "file")
shown_source :: proc(source: Git_Source) -> string {
	return source.path == "." ? source.git : fmt.aprintf("`%s` of %s", source.path, source.git)
}

@(private = "file")
shown_commit :: proc(rev, tag: string) -> string {
	return tag == "" ? rev[:10] : fmt.aprintf("%s (tag `%s`)", rev[:10], tag)
}

// `v1.4.2` or `1.4.2` as its three numbers. Anything more, such as `-rc.1`, isn't one, as there's no saying a pre-release suits anybody.
@(private = "file")
tag_version :: proc(tag: string) -> (version: [3]int, ok: bool) {
	parts := strings.split(strings.trim_prefix(tag, "v"), ".", context.temp_allocator)
	if len(parts) != 3 do return
	for part, i in parts {
		for ch in part do if ch < '0' || ch > '9' do return
		version[i] = strconv.parse_int(part, 10) or_return
	}
	return version, true
}

// When two libraries ask for different commits and both manifests call theirs a version, the line that names the newer, if a library written against the
// older should still work with it: the same major version, and under 1.0.0 the same minor. It's a guess from names nobody checked, so a person still writes it.
@(private = "file")
likely_choice :: proc(a, b: Want) -> string {
	va, a_ok := tag_version(a.tag)
	vb, b_ok := tag_version(b.tag)
	if !a_ok || !b_ok || va == vb || va[0] != vb[0] || (va[0] == 0 && va[1] != vb[1]) do return ""
	newer := b
	if va[1] > vb[1] || (va[1] == vb[1] && va[2] > vb[2]) do newer = a
	name := newer.chain[strings.last_index(newer.chain, " -> ") + len(" -> "):]
	path := newer.source.path == "." ? "" : fmt.aprintf(", path: \"%s\"", newer.source.path)
	return fmt.aprintf(" By their tags these are the same major version, so the newer is likely to suit both: `%s: {{ git: \"%s\", rev: \"%s\", tag: \"%s\"%s }}`.", name, newer.source.git, newer.source.rev, newer.tag, path)
}

// What's already in `vendor` is kept when it's the wanted commit and unchanged since installing, so an install with nothing to do starts no `git`.
@(private = "file")
resolve :: proc(inst: ^Install, w: ^Want) {
	usable := inst.record != nil && !inst.record.broken
	held := usable ? find_vendored(inst.record, w.source.git, w.source.path) : nil
	if held != nil && held.rev == w.source.rev && vendored_problem(held) == "" {
		w.entry = held
	} else {
		w.entry = fetch_tree(inst, w)
		w.fresh = true
	}
	if w.entry == nil do return
	if other, taken := inst.by_name[w.entry.name]; taken {
		install_fail(inst, "`%s` and `%s` are both a library called `%s`, from %s and %s. A program has one of each, as its name is what its packages are known by.", other.chain, w.chain, w.entry.name, shown_source(other.source), shown_source(w.source))
		return
	}
	inst.by_name[w.entry.name] = w
	walk_manifest(inst, w.entry.dir, &w.source, w.chain, false)
}

// Runs `git` to its end, with its output in files under the temporary directory, where the size limit covers it, never in memory or on the terminal.
// `stdin` is a file it reads. Returns true if it exited with 0, and otherwise what it said.
@(private = "file")
run_git :: proc(inst: ^Install, args: []string, stdin := "/dev/null", seconds := GIT_SECONDS) -> (ok: bool, said: string) {
	if !path_is_dir(inst.tmp) {
		if err := os.make_directory_all(inst.tmp); err != nil && err != .Exist {
			install_fail(inst, "can't create %s: %v", inst.tmp, err)
			return false, ""
		}
	}
	command := make([dynamic]string)
	// Whatever the user's configuration says: nothing of theirs or the repository's runs, nothing is unpacked into loose files, and no submodule is followed.
	append(&command, "git", "-c", "core.hooksPath=/dev/null", "-c", "fetch.unpackLimit=1", "-c", "transfer.unpackLimit=1", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "-c", "submodule.recurse=false", "-c", "fetch.recurseSubmodules=false")
	append(&command, ..args)
	out, out_err := os.open(git_out(inst), {.Write, .Create, .Trunc}, os.Permissions_Read_Write_All)
	errs, errs_err := os.open(git_err(inst), {.Write, .Create, .Trunc}, os.Permissions_Read_Write_All)
	input, input_err := os.open(stdin)
	if out_err != nil || errs_err != nil || input_err != nil {
		install_fail(inst, "can't open what `git` reads and writes, under %s", inst.tmp)
		return false, ""
	}
	// A child inherits this process's stdin, stdout and stderr, so they point at these files while it runs.
	saved := [3]posix.FD{posix.dup(0), posix.dup(1), posix.dup(2)}
	posix.dup2(posix.FD(os.fd(input)), 0)
	posix.dup2(posix.FD(os.fd(out)), 1)
	posix.dup2(posix.FD(os.fd(errs)), 2)
	run := run_child(command[:], timeout_seconds = seconds)
	for fd, i in saved {
		posix.dup2(fd, posix.FD(i))
		posix.close(fd)
	}
	os.close(out)
	os.close(errs)
	os.close(input)
	exit_if_told_to_stop()
	if run.cant_start != "" do return false, fmt.aprintf("can't run `git`: %s", run.cant_start)
	if run.timed_out do return false, fmt.aprintf("`git` hadn't finished after %d seconds, so it was stopped", seconds)
	if run.code == 0 do return true, ""
	text, _ := os.read_entire_file(git_err(inst), context.allocator)
	said = strings.trim_space(string(text))
	if len(said) > 2000 do said = said[:2000]
	if strings.contains(said, "File too large") do said = fmt.aprintf("it's more than the limit of %d MB, which `%s` raises\n%s", inst.limit_mb, INSTALL_LIMIT_FLAG, said)
	return false, said
}

@(private = "file")
git_out :: proc(inst: ^Install) -> string {
	return fmt.aprintf("%s/out", inst.tmp)
}

@(private = "file")
git_err :: proc(inst: ^Install) -> string {
	return fmt.aprintf("%s/err", inst.tmp)
}

// Fetches the commit into a bare repository of this run's own, with no hooks and no templates. Only that commit is asked for. A host that won't give a commit by
// its SHA is asked for its branches and tags instead, and the commit must be among them.
@(private = "file")
fetch_commit :: proc(inst: ^Install, source: Git_Source) -> (repo: string, ok: bool) {
	known: bool
	repo, known = inst.repos[source.git]
	if !known {
		repo = fmt.aprintf("%s/repo-%d", inst.tmp, len(inst.repos))
		if made, said := run_git(inst, {"init", "--quiet", "--bare", "--template=", repo}); !made {
			install_fail(inst, "can't make a repository to fetch into: %s", said)
			return "", false
		}
		inst.repos[source.git] = repo
	}
	key := vendor_key(source.git, source.rev)
	if key in inst.fetched do return repo, true
	fetched, said := run_git(inst, {"--git-dir", repo, "fetch", "--quiet", "--depth=1", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "--", source.git, source.rev}, seconds = GIT_FETCH_SECONDS)
	if !fetched && !strings.contains(said, "File too large") {
		fetched, said = run_git(inst, {"--git-dir", repo, "fetch", "--quiet", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "--", source.git, "+refs/heads/*:refs/fetched/heads/*", "+refs/tags/*:refs/fetched/tags/*"}, seconds = GIT_FETCH_SECONDS)
	}
	if !fetched {
		install_fail(inst, "can't fetch %s at %s: %s", source.git, source.rev[:10], said)
		return "", false
	}
	if there, _ := run_git(inst, {"--git-dir", repo, "cat-file", "-e", fmt.aprintf("%s^{{commit}}", source.rev)}); !there {
		install_fail(inst, "%s has no commit `%s`", source.git, source.rev)
		return "", false
	}
	inst.fetched[key] = true
	return repo, true
}

// One library's files, written into a temporary directory from the commit, with nothing checked out. Anything that isn't a plain file with a plain name is
// refused by name, and the sizes are added up before a byte is read.
@(private = "file")
fetch_tree :: proc(inst: ^Install, w: ^Want) -> ^Vendored {
	source := w.source
	repo, ok := fetch_commit(inst, source)
	if !ok do return nil
	what := fmt.aprintf("%s at %s", shown_source(source), source.rev[:10])
	spec := source.path == "." ? fmt.aprintf("%s^{{tree}}", source.rev) : fmt.aprintf("%s:%s", source.rev, source.path)
	if listed, said := run_git(inst, {"--git-dir", repo, "ls-tree", "-r", "-z", "-l", spec}); !listed {
		install_fail(inst, "can't list %s, for `%s`: %s", what, w.chain, said)
		return nil
	}
	listing, _ := os.read_entire_file(git_out(inst), context.allocator)
	Blob :: struct {
		name, oid: string,
		size: int,
	}
	blobs := make([dynamic]Blob)
	oids := strings.builder_make()
	total := 0
	rest := string(listing)
	for record in strings.split_iterator(&rest, "\x00") {
		if record == "" do continue
		tab := strings.index_byte(record, '\t')
		words := strings.fields(record[:max(tab, 0)])
		if tab < 0 || len(words) != 4 {
			install_fail(inst, "`git` listed %s in a way this doesn't know", what)
			return nil
		}
		name := record[tab + 1:]
		switch {
		case words[1] == "commit":
			install_fail(inst, "%s has a submodule, %q, and those aren't fetched. A library has to hold what it needs, or name it in its `deps`.", what, name)
			return nil
		case words[0] == "120000":
			install_fail(inst, "%s has a link, %q, and those aren't copied, as one can point anywhere.", what, name)
			return nil
		case words[1] != "blob" || !is_commit_sha(words[2]):
			install_fail(inst, "%s has %q, which isn't a file", what, name)
			return nil
		case !is_tree_path(name):
			install_fail(inst, "%s has a file called %q, which can't be copied: a name can't have `..`, `.git`, `:`, `$`, a quote, a backslash or a control character in it.", what, name)
			return nil
		}
		size, sized := strconv.parse_int(words[3])
		if !sized || size < 0 do size = max(int) / 4
		total += size
		if len(blobs) >= INSTALL_MAX_FILES || total > inst.limit_mb << 20 {
			install_fail(inst, "%s is more than %d files or %d MB, which is the limit. `%s` raises the size.", what, INSTALL_MAX_FILES, inst.limit_mb, INSTALL_LIMIT_FLAG)
			return nil
		}
		append(&blobs, Blob{name, words[2], size})
		fmt.sbprintln(&oids, words[2])
	}
	if len(blobs) == 0 {
		install_fail(inst, "%s has no files", what)
		return nil
	}
	wanted := fmt.aprintf("%s/oids", inst.tmp)
	if err := os.write_entire_file(wanted, strings.to_string(oids)); err != nil {
		install_fail(inst, "can't write %s: %v", wanted, err)
		return nil
	}
	if read, said := run_git(inst, {"--git-dir", repo, "cat-file", "--batch"}, stdin = wanted); !read {
		install_fail(inst, "can't read the files of %s: %s", what, said)
		return nil
	}
	data, read_err := os.read_entire_file(git_out(inst), context.allocator)
	if read_err != nil {
		install_fail(inst, "can't read what `git` wrote: %v", read_err)
		return nil
	}
	entry := new(Vendored)
	entry.source = source
	entry.dir = fmt.aprintf("%s/tree-%d", inst.tmp, inst.trees)
	inst.trees += 1
	at := 0
	for blob in blobs {
		// `<oid> blob <size>`, a newline, the bytes, and a newline.
		header := fmt.tprintf("%s blob %d\n", blob.oid, blob.size)
		end := at + len(header) + blob.size
		if end >= len(data) || string(data[at:at + len(header)]) != header || data[end] != '\n' {
			install_fail(inst, "`git` didn't return %q of %s as it listed it", blob.name, what)
			return nil
		}
		content := data[at + len(header):end]
		at = end + 1
		whole, _ := filepath.join({entry.dir, blob.name}, context.allocator)
		os.make_directory_all(filepath.dir(whole))
		if err := os.write_entire_file(whole, content); err != nil {
			install_fail(inst, "can't write %s: %v", whole, err)
			return nil
		}
		entry.files[blob.name] = sha256_hex(content)
	}
	entry.checked = true

	marker, _ := filepath.join({entry.dir, "sloppy.scoop"}, context.allocator)
	text, marker_err := os.read_entire_file(marker, context.allocator)
	if marker_err != nil {
		install_fail(inst, "%s has no `sloppy.scoop`, so it isn't a Sloppy library. If the library is a directory inside the repository, say which with `path`.", what)
		return nil
	}
	file := new(Source_File)
	file.path, file.text = fmt.aprintf("%s, in sloppy.scoop", what), string(text)
	manifest := read_manifest(file)
	if len(file.diagnostics) > 0 {
		fmt.eprint(format_diagnostics(file))
		inst.failed = true
		return nil
	}
	named, said := manifest.name.?
	if !said {
		install_fail(inst, "%s has no `name` in its `sloppy.scoop`, so it isn't a library: that's what its packages are known by.", what)
		return nil
	}
	entry.name = named.text
	return entry
}

// Everything has been fetched, so `vendor` changes now and not before: each new tree takes its place, what's no longer wanted is removed, and the record is written.
@(private = "file")
finish :: proc(inst: ^Install) -> int {
	usable := inst.record != nil && !inst.record.broken
	changed := inst.record != nil && inst.record.broken
	for w in inst.wants {
		if !w.fresh do continue
		changed = true
		final, _ := filepath.join({inst.vendor, vendored_dir_name(w.entry.name)}, context.allocator)
		os.remove_all(final)
		if err := os.rename(w.entry.dir, final); err != nil {
			install_fail(inst, "can't put %s in place: %v", final, err)
			return 1
		}
		w.entry.dir = final
		fmt.printfln("installed %s at %s, from %s", w.entry.name, w.source.rev[:10], shown_source(w.source))
	}
	if usable {
		for old in inst.record.entries {
			if old.name in inst.by_name do continue
			changed = true
			os.remove_all(old.dir)
			fmt.printfln("removed %s, which nothing asks for now", old.name)
		}
	}
	if !changed {
		if len(inst.wants) == 0 do fmt.println("nothing to install: no dependency here is in a git repository")
		else do fmt.printfln("`%s/` already holds what's asked for: %d librar%s", VENDOR_DIR, len(inst.wants), len(inst.wants) == 1 ? "y" : "ies")
		return 0
	}
	names := make([dynamic]string)
	for name in inst.by_name do append(&names, name)
	slice.sort(names[:])
	b := strings.builder_make()
	fmt.sbprintfln(&b, "// Written by `sloppy %s`, and read by every build: what each directory here holds, with a SHA-256 of each file.", INSTALL_COMMAND)
	fmt.sbprintfln(&b, "// Neither this nor those are for editing. Run `sloppy %s` again to put them back as `sloppy.scoop` says.", INSTALL_COMMAND)
	for name in names {
		entry := inst.by_name[name].entry
		fmt.sbprintfln(&b, "%q: {{", name)
		fmt.sbprintfln(&b, "  git: %q,", entry.git)
		fmt.sbprintfln(&b, "  rev: %q,", entry.rev)
		fmt.sbprintfln(&b, "  path: %q,", entry.path)
		fmt.sbprintln(&b, "  files: {")
		files := make([dynamic]string)
		for file in entry.files do append(&files, file)
		slice.sort(files[:])
		for file in files do fmt.sbprintfln(&b, "    %q: %q,", file, entry.files[file])
		fmt.sbprintln(&b, "  },")
		fmt.sbprintln(&b, "}")
	}
	os.make_directory_all(inst.vendor)
	record, _ := filepath.join({inst.vendor, VENDOR_RECORD}, context.allocator)
	write_atomic(record, strings.to_string(b))
	return 0
}

// `--update`: asks each repository which commit a dependency's `tag` or `branch` (or with neither, its default branch) now points at, and writes it into `rev` in
// the project's `sloppy.scoop`, changing nothing else there.
@(private = "file")
update_revs :: proc(inst: ^Install, names: []string) -> bool {
	marker, _ := filepath.join({inst.root, "sloppy.scoop"}, context.allocator)
	file := new(Source_File)
	file.path, file.text = shown_path(marker), read_source(marker)
	manifest := read_manifest(file)
	if len(file.diagnostics) > 0 {
		fmt.eprint(format_diagnostics(file))
		return false
	}
	for name in names {
		found := false
		for dep in manifest.deps do found = found || (dep.name == name && dep.is_git)
		if !found {
			install_fail(inst, "`%s` isn't a dependency in a git repository, in %s, so there's nothing to look up", name, file.path)
			return false
		}
	}
	Change :: struct {
		from, to: int,
		text:     string,
	}
	changes := make([dynamic]Change)
	for dep in manifest.deps {
		if !dep.is_git || (len(names) > 0 && !slice.contains(names, dep.name)) do continue
		ref, asked := "HEAD", "its default branch"
		if dep.tag.text != "" do ref, asked = fmt.aprintf("refs/tags/%s", dep.tag.text), fmt.aprintf("tag `%s`", dep.tag.text)
		if dep.branch.text != "" do ref, asked = fmt.aprintf("refs/heads/%s", dep.branch.text), fmt.aprintf("branch `%s`", dep.branch.text)
		// An annotated tag is an object of its own; the commit it points at is listed with `^{}` after its name.
		peeled := fmt.aprintf("%s^{{}}", ref)
		if listed, said := run_git(inst, {"ls-remote", "--", dep.git.text, ref, peeled}); !listed {
			install_fail(inst, "can't ask %s what %s is: %s", dep.git.text, asked, said)
			return false
		}
		out, _ := os.read_entire_file(git_out(inst), context.allocator)
		sha := ""
		for line in strings.split_lines(string(out)) {
			tab := strings.index_byte(line, '\t')
			if tab < 0 do continue
			if line[tab + 1:] == peeled || (line[tab + 1:] == ref && sha == "") do sha = line[:tab]
		}
		if !is_commit_sha(sha) {
			install_fail(inst, "%s has no %s", dep.git.text, asked)
			return false
		}
		switch {
		case sha == dep.rev.text:
			fmt.printfln("%s: %s is still %s", dep.name, asked, sha[:10])
		case dep.rev.text == "":
			append(&changes, Change{dep.git.end, dep.git.end, fmt.aprintf(", rev: \"%s\"", sha)})
			fmt.printfln("%s: %s is %s", dep.name, asked, sha[:10])
		case:
			append(&changes, Change{dep.rev.pos.offset, dep.rev.end, fmt.aprintf("\"%s\"", sha)})
			fmt.printfln("%s: %s is %s, where it was %s", dep.name, asked, sha[:10], dep.rev.text[:10])
		}
	}
	if len(changes) == 0 do return true
	slice.sort_by(changes[:], proc(a, b: Change) -> bool { return a.from > b.from })
	text := file.text
	for change in changes do text = strings.concatenate({text[:change.from], change.text, text[change.to:]})
	write_atomic(marker, text)
	return true
}
