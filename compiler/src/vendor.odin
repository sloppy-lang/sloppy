package sloppy

import chash "core:crypto/hash"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// To a build, a dependency in a git repository is a directory under `vendor` that `sloppy install` put there, plus a record of what it should hold. A build
// reads only those, so it never starts `git` and never needs the network. sloppy-dev's DESIGN.md, "Projects and dependencies", explains this shape.

// The names users see, each defined only here.
INSTALL_COMMAND :: "install"
VENDOR_DIR :: "vendor"
VENDOR_RECORD :: "vendored.scoop"

Git_Source :: struct {
	git:  string, // the repository's URL
	rev:  string, // the commit, in full
	path: string, // the library's directory in the repository, or `.` for the top
}

// One directory under `vendor`.
Vendored :: struct {
	name:    string, // the library's own name, which names the directory
	dir:     string, // its whole path
	using source: Git_Source,
	files:   map[string]string, // each file's SHA-256, by its path under `dir`
	checked: bool, // whether `problem` has been worked out
	problem: string, // what differs from what was installed, if anything
}

Vendor_Record :: struct {
	dir:     string, // the `vendor` directory
	entries: [dynamic]^Vendored,
	broken:  bool, // it exists but can't be read
}

vendor_key :: proc(git, path: string) -> string {
	return strings.concatenate({git, "\x00", path})
}

// A library's name can contain `/`, but its directory can't be inside another library's.
vendored_dir_name :: proc(name: string) -> string {
	flat, _ := strings.replace_all(name, "/", ".")
	return flat
}

find_vendored :: proc(record: ^Vendor_Record, git, path: string) -> ^Vendored {
	if record == nil do return nil
	for entry in record.entries do if entry.git == git && entry.path == path do return entry
	return nil
}

// The record `sloppy install` wrote in this `vendor` directory, or nil if there is none.
read_vendor_record :: proc(dir: string) -> ^Vendor_Record {
	path, _ := filepath.join({dir, VENDOR_RECORD}, context.allocator)
	note_input(.File, path)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil
	record := new(Vendor_Record)
	record.dir = dir
	file := new(Source_File)
	file.path, file.text = path, string(data)
	for field in parse_data_fields(file) {
		section, is_section := field.value.v.(Record_Lit)
		if !is_section {
			record.broken = true
			continue
		}
		entry := new(Vendored)
		entry.name = field.name
		entry.dir, _ = filepath.join({dir, vendored_dir_name(field.name)}, context.allocator)
		for inner in section.fields {
			if inner.name == "files" {
				files, is_files := inner.value.v.(Record_Lit)
				if !is_files {
					record.broken = true
					continue
				}
				for each in files.fields {
					if sum, ok := plain_directory(each.value); ok do entry.files[each.name] = sum.text
					else do record.broken = true
				}
				continue
			}
			value, ok := plain_directory(inner.value)
			switch {
			case !ok: record.broken = true
			case inner.name == "git": entry.git = value.text
			case inner.name == "rev": entry.rev = value.text
			case inner.name == "path": entry.path = value.text
			}
		}
		if entry.git == "" || entry.rev == "" || entry.path == "" || !is_project_name(entry.name) do record.broken = true
		append(&record.entries, entry)
	}
	if len(file.diagnostics) > 0 do record.broken = true
	return record
}

sha256_hex :: proc(data: []u8) -> string {
	digest := chash.hash_bytes(.SHA256, data, context.temp_allocator)
	b := strings.builder_make()
	for byte in digest do fmt.sbprintf(&b, "%02x", byte)
	return strings.to_string(b)
}

// Whether a vendored directory holds exactly what was installed; if not, the first difference, by name. Code that's right there invites an edit, and an edited
// copy isn't what its `rev` says.
vendored_problem :: proc(entry: ^Vendored) -> string {
	if entry.checked do return entry.problem
	entry.checked = true
	seen := 0
	walk :: proc(entry: ^Vendored, dir, under: string, seen: ^int) -> string {
		entries, err := read_directory(dir, context.allocator)
		if err != nil do return fmt.aprintf("`%s` can't be read", shown_path(dir))
		slice.sort_by(entries, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
		for e in entries {
			inner := under == "" ? e.name : strings.concatenate({under, "/", e.name})
			if e.type == .Directory {
				if why := walk(entry, e.fullpath, inner, seen); why != "" do return why
				continue
			}
			wanted, known := entry.files[inner]
			if !known || e.type != .Regular do return fmt.aprintf("`%s` isn't something `sloppy %s` put there", shown_path(e.fullpath), INSTALL_COMMAND)
			data, read_err := os.read_entire_file(e.fullpath, context.temp_allocator)
			if read_err != nil || sha256_hex(data) != wanted do return fmt.aprintf("`%s` isn't as `sloppy %s` left it", shown_path(e.fullpath), INSTALL_COMMAND)
			seen^ += 1
		}
		return ""
	}
	if !path_is_dir(entry.dir) {
		entry.problem = fmt.aprintf("`%s` is gone", shown_path(entry.dir))
		return entry.problem
	}
	entry.problem = walk(entry, entry.dir, "", &seen)
	if entry.problem == "" && seen != len(entry.files) {
		names := make([dynamic]string, context.temp_allocator)
		for name in entry.files do append(&names, name)
		slice.sort(names[:])
		for name in names {
			whole, _ := filepath.join({entry.dir, name}, context.temp_allocator)
			if !path_exists(whole) {
				entry.problem = fmt.aprintf("`%s` is gone", shown_path(whole))
				break
			}
		}
	}
	return entry.problem
}

// Where the program's vendored libraries are. A vendored library opened on its own, as an editor does after going to a definition, uses the `vendor` it was
// installed into, with its dependencies beside it.
@(private = "file")
vendor_dir_of :: proc(root: string) -> string {
	parent := filepath.dir(root)
	if filepath.base(parent) == VENDOR_DIR {
		record, _ := filepath.join({parent, VENDOR_RECORD}, context.temp_allocator)
		if path_exists(record) do return parent
	}
	dir, _ := filepath.join({root, VENDOR_DIR}, context.allocator)
	return dir
}

@(private = "file")
program_vendor :: proc() -> ^Vendor_Record {
	if !c.vendor_read {
		c.vendor_read = true
		c.vendor = read_vendor_record(vendor_dir_of(c.vendor_root))
	}
	return c.vendor
}

// This project's install record, if it's a directory under some program's `vendor`.
vendored_at :: proc(root: string) -> ^Vendored {
	if filepath.base(filepath.dir(root)) != VENDOR_DIR do return nil
	record := program_vendor()
	if record == nil || record.dir != filepath.dir(root) do return nil
	for entry in record.entries do if entry.dir == root do return entry
	return nil
}

// The repository, commit and directory a dependency means: what it says, or, for a directory named by a fetched library, that directory of the same
// repository at the same commit. Empty with `why` if the directory is outside that repository.
dep_source :: proc(origin: ^Git_Source, dep: Named_Dep) -> (source: Git_Source, why: string) {
	if dep.is_git do return Git_Source{dep.git.text, dep.rev.text, dep.path.text}, ""
	joined, _ := filepath.join({origin.path, dep.dir.text}, context.allocator)
	if filepath.is_abs(dep.dir.text) || joined == ".." || strings.has_prefix(joined, "../") || (joined != "." && !is_tree_path(joined)) {
		return {}, fmt.aprintf("`deps` names `%s`, which is outside the repository this was fetched from", dep.dir.text)
	}
	return Git_Source{origin.git, origin.rev, joined}, ""
}

// The vendored directory for a dependency in a git repository, after checking it's what the manifest asks for and what was installed. Any problem is reported
// where the dependency is written, with what to run.
vendored_dep :: proc(project: ^Project, file: ^Source_File, dep: Named_Dep) -> ^Vendored {
	if dep.is_git && dep.rev.text == "" {
		report(file, dep.pos, dep.end, fmt.tprintf("`%s` has no `rev` yet", dep.name), fmt.tprintf("Run `sloppy %s --update %s`, which asks the repository which commit that is and writes it here. A build only uses a commit that's written down.", INSTALL_COMMAND, dep.name))
		return nil
	}
	source, why := dep_source(project.origin, dep)
	if why != "" {
		report(file, dep.dir.pos, dep.dir.end, why, "Name another directory of that repository, or a repository with `git`.")
		return nil
	}
	record := program_vendor()
	run := fmt.tprintf("Run `sloppy %s` in `%s`, which fetches it into `%s/`. Nothing else fetches: `check`, `build`, `run` and `test` only read what's there.", INSTALL_COMMAND, shown_path(c.vendor_root), VENDOR_DIR)
	if record != nil && record.broken {
		report(file, dep.pos, dep.end, fmt.tprintf("`%s/%s` isn't as `sloppy %s` wrote it, so there's no saying what `%s/` holds", shown_path(record.dir), VENDOR_RECORD, INSTALL_COMMAND, VENDOR_DIR), fmt.tprintf("Run `sloppy %s` in `%s`, which writes it again.", INSTALL_COMMAND, shown_path(c.vendor_root)))
		return nil
	}
	entry := find_vendored(record, source.git, source.path)
	if entry == nil {
		report(file, dep.pos, dep.end, fmt.tprintf("`%s` isn't installed", dep.name), run)
		return nil
	}
	// A fetched library's manifest can't have changed since `install` read it, and the program's own project's pins win over what another asks for.
	pinned_here := project.origin == nil && (project.root == c.vendor_root || !c.root_git[vendor_key(source.git, source.path)])
	if pinned_here && entry.rev != source.rev {
		report(file, dep.pos, dep.end, fmt.tprintf("`%s` holds `%s` at `%s`, and this asks for `%s`", shown_path(entry.dir), entry.name, entry.rev[:10], source.rev[:10]), run)
		return nil
	}
	// The library may never have been built with this commit, so an error in it says so: see `format_diagnostics`.
	if !pinned_here && entry.rev != source.rev {
		at, end := dep.pos, dep.end
		if dep.is_git do at, end = dep.rev.pos, dep.rev.end
		name := project.name == "" ? filepath.base(project.root) : project.name
		append(&project.overridden, Related{at, end, fmt.aprintf("`%s` was written against `%s` at %s, and this program's own `deps` says %s, which may be why", name, dep.name, source.rev[:10], entry.rev[:10]), file})
	}
	if problem := vendored_problem(entry); problem != "" {
		report(file, dep.pos, dep.end, problem, fmt.tprintf("Run `sloppy %s` in `%s` to put it back. To keep a change, copy the library somewhere of your own and name that directory in `deps`.", INSTALL_COMMAND, shown_path(c.vendor_root)))
		return nil
	}
	return entry
}
