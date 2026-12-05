package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// A project's tests in layers, as its `sloppy.scoop` lists them: a test's layer is the one whose paths hold its file; nothing is inferred from what a test uses.
// A package can have files in two layers, so its test program is told which files' tests to run, and is the same program either way.

// `sloppy test --layer NAME`, once for each time it's given.
test_layers: [dynamic]string

// `--test-file NAME`, which a project run passes to a package's test program: run only the tests in these of the package's files.
test_files: [dynamic]string

// `--tag NAME`, once for each time it's given, and `--except-tag NAME`: which scenarios run, by their `@` tags. See `tags_choose`.
test_tags: [dynamic]string
test_except_tags: [dynamic]string

// Every tag the scenarios of the packages a project's run planned have, for saying what `--tag` names that none has.
planned_tags: map[string]bool

// Whether a path from the project's root is under a directory, or matches a pattern. In a pattern, `**` is any number of directories, including none, and `*` and `?`
// work as in a shell, within one name.
path_matches :: proc(path, pattern: string) -> bool {
	if pattern == "." do return true
	if strings.index_any(pattern, "*?[") < 0 do return path == pattern || (strings.has_prefix(path, pattern) && path[len(pattern)] == '/')
	parts_match :: proc(path, pattern: []string) -> bool {
		if len(pattern) == 0 do return len(path) == 0
		if pattern[0] == "**" {
			for skipped in 0 ..= len(path) do if parts_match(path[skipped:], pattern[1:]) do return true
			return false
		}
		if len(path) == 0 do return false
		matched, err := os.match(pattern[0], path[0]) // `filepath.match` is an alias for this, and isn't there on WASI
		return err == nil && matched && parts_match(path[1:], pattern[1:])
	}
	return parts_match(strings.split(path, "/", context.temp_allocator), strings.split(pattern, "/", context.temp_allocator))
}

// The directory a pattern's matches are all under: its leading parts that have nothing to match. A pattern with nothing to match comes back
// whole, and may be a directory or one file.
pattern_base :: proc(pattern: string) -> string {
	parts := strings.split(pattern, "/", context.temp_allocator)
	fixed := 0
	for fixed < len(parts) && strings.index_any(parts[fixed], "*?[") < 0 do fixed += 1
	// The first part has something to match, so matches can be anywhere under the root.
	if fixed == 0 do return "."
	return strings.join(parts[:fixed], "/", context.temp_allocator)
}

@(private = "file")
layers_holding :: proc(layers: []Test_Layer, path: string) -> []int {
	out := make([dynamic]int)
	each: for layer, at in layers {
		for pattern in layer.except do if path_matches(path, pattern) do continue each
		for pattern in layer.paths {
			if path_matches(path, pattern) {
				append(&out, at)
				break
			}
		}
	}
	return out[:]
}

// A package's part in a layer: its directory, and which of its files' tests belong to the layer, when that isn't all of them.
Layer_Package :: struct {
	dir:   string,
	files: []string,
}

Layer_Run :: struct {
	name:     string, // empty for a project without layers
	packages: [dynamic]Layer_Package,
}

@(private = "file")
from_root :: proc(root, path: string) -> string {
	whole, err := absolute_path(path, context.allocator)
	if err != nil do return path
	rel, rel_err := filepath.rel(root, whole, context.allocator)
	return rel_err == .None ? rel : path
}

// A run of a project's tests, in order: each layer asked for, with its packages that have tests of that layer which `--only` keeps. A package that doesn't parse goes
// in the first layer any of its files could be in, as it's better to hear about that than to have its tests quietly go missing.
plan_test_layers :: proc(root: string, manifest: Manifest, package_dirs: []string, watched: bool) -> (runs: []Layer_Run, ok: bool) {
	layers := manifest.layers[:]
	if len(test_layers) > 0 && len(layers) == 0 {
		fmt.eprintln("sloppy: `--layer` is for a project that lists its layers, and this one's `sloppy.scoop` has no `test: { layers: [...] }`")
		return nil, false
	}
	names := make([dynamic]string, context.temp_allocator)
	for layer in layers do append(&names, fmt.tprintf("`%s`", layer.name))
	for asked in test_layers {
		known := false
		for layer in layers do known = known || layer.name == asked
		if known do continue
		fmt.eprintfln("sloppy: there's no layer `%s` in this project. It has %s.", asked, strings.join(names[:], ", ", context.temp_allocator))
		return nil, false
	}
	made := make([]Layer_Run, max(len(layers), 1))
	for layer, at in layers do made[at].name = layer.name
	ok = true
	for dir in package_dirs {
		paths := slop_files_in(dir)
		if len(paths) == 0 do continue
		file := load_files(dir, paths)
		ast := parse_file(file)
		broken := len(file.diagnostics) > 0
		// A package with steps has a test for each scenario of its `.feature` files, which are in layers as its other files are. Without one,
		// its own run says so.
		scenarios := make(map[string][]Scenario_Run, context.temp_allocator)
		if len(ast.steps) > 0 {
			used := make(map[string]int, context.temp_allocator)
			count := 0
			for path in feature_files_in(dir, "") {
				scenarios[path] = scenario_test_names(path, read_source(path), &used)
				count += len(scenarios[path])
				for run in scenarios[path] do for tag in run.tags do planned_tags[tag] = true
			}
			if count == 0 do broken = true
		}
		// A test written by hand has no tags, so it's chosen only where no `--tag` is given.
		by_hand := len(test_tags) == 0
		if len(layers) == 0 {
			wanted := broken
			for test in ast.tests do wanted = wanted || by_hand && strings.contains(test.name, test_filter)
			for _, runs in scenarios do for run in runs do wanted = wanted || strings.contains(run.name, test_filter) && tags_choose(run.tags)
			if wanted do append(&made[0].packages, Layer_Package{dir = dir})
			continue
		}
		// Which layer each file with tests is in, and whether `--only` keeps any of that file's tests.
		with_tests := make([dynamic]string, context.temp_allocator)
		wanted := make(map[string]bool, context.temp_allocator)
		for test in ast.tests {
			path := path_at(file, test.pos.offset)
			if path not_in wanted do append(&with_tests, path)
			wanted[path] = wanted[path] || by_hand && strings.contains(test.name, test_filter)
		}
		for path, runs in scenarios {
			if path not_in wanted do append(&with_tests, path)
			for run in runs do wanted[path] = wanted[path] || strings.contains(run.name, test_filter) && tags_choose(run.tags)
		}
		if broken {
			for path in paths {
				if path not_in wanted do append(&with_tests, path)
				wanted[path] = true
			}
		}
		in_layer := make([][dynamic]string, len(layers), context.temp_allocator)
		placed := 0
		for path in with_tests {
			holding := layers_holding(layers, from_root(root, path))
			if broken {
				// Only so its error is reported, once.
				if len(holding) > 0 && placed == 0 {
					append(&in_layer[holding[0]], path)
					placed += 1
				}
				continue
			}
			switch len(holding) {
			case 0:
				fmt.eprintfln("sloppy: %s has tests and is in no layer. A layer's `paths` in `sloppy.scoop` say which files are its own, and these are %s.", path, strings.join(names[:], ", ", context.temp_allocator))
				ok = false
			case 1:
				placed += 1
				if wanted[path] do append(&in_layer[holding[0]], path)
			case:
				fmt.eprintfln("sloppy: %s is in two layers, `%s` and `%s`, and a test is in one. One of them can leave it out with `except`.", path, layers[holding[0]].name, layers[holding[1]].name)
				ok = false
			}
		}
		if broken && placed == 0 do append(&in_layer[0], paths[0])
		for files, at in in_layer {
			if len(files) == 0 do continue
			// Given only when it leaves something out, so a package wholly in one layer runs as it always did.
			chosen: []string
			if !broken && len(files) < len(with_tests) {
				chosen = make([]string, len(files))
				for path, i in files do chosen[i] = filepath.base(path)
			}
			append(&made[at].packages, Layer_Package{dir = dir, files = chosen})
		}
	}
	if !ok do return nil, false
	kept := make([dynamic]Layer_Run)
	for run, at in made {
		if len(layers) > 0 {
			asked := len(test_layers) == 0
			for name in test_layers do asked = asked || name == run.name
			// A layer not meant for watching still runs when asked for by name.
			if !asked || (watched && len(test_layers) == 0 && !layers[at].watch) do continue
		}
		append(&kept, run)
	}
	return kept[:], true
}
