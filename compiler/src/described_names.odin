package sloppy

// How a type or a package is named to whoever reads it, in documentation and messages. Apart from codegen.odin so they outlive the C
// generator.

import "core:slice"
import "core:strings"

// Whether a type can be written. Every record and union is generated for it, but only some can be: one that holds a function can't.
can_be_written :: proc(t: ^Type) -> bool {
	whole := t.kind == .Variant ? named_type(t.info, t.args) : t
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	return marshal_reason(whole, &seen, {.Write}) == ""
}

// What a type is called from outside the program: `time.Instant`, `Page<User>`, `(int, string)`. It's the same text for the same type, and
// different text for different ones, so `shape` keeps each named type under it.
described_name :: proc(t: ^Type) -> string {
	t := canon(t)
	if t.kind != .Named && t.kind != .Variant do return type_name(t)
	if t.info == option_info do return tprintf("%s?", described_name(t.args[0]))
	b := strings.builder_make(context.temp_allocator)
	if t.info.is_tuple {
		strings.write_byte(&b, '(')
		for a, i in t.args do sbprintf(&b, "%s%s", i == 0 ? "" : ", ", described_name(a))
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	}
	if qualifier := described_qualifier(t.info); qualifier != "" do sbprintf(&b, "%s.", qualifier)
	strings.write_string(&b, t.info.name)
	for a, i in t.args do sbprintf(&b, "%s%s", i == 0 ? "<" : ", ", described_name(a))
	if len(t.args) > 0 do strings.write_string(&b, ">")
	return strings.to_string(b)
}

// What a type's name starts with: its package's, as an import names it, `http` for what `http` shows as its own, or nothing for the program's
// own and the prelude's. Where two packages would be called the same, as `a/thing` and `b/thing` are, each is its whole path, but for one of the
// project being built beside a library's, which keeps its name: see `package_qualifier`. A prelude type a library names, as `shape.Rule`, is that
// library's where a program's own type has its name too.
@(private = "file")
described_qualifier :: proc(info: ^Named_Info) -> string {
	if info.is_prelude {
		if library := prelude_qualifier(info); library != "" do return library_written(library)
		if !needs_import(info) do return ""
		for pkg in c.packages do if pkg.lib == nil && info.name in pkg.types do return library_written(prelude_library(info.name))
		if c.root != nil && info.name in c.root.types do return library_written(prelude_library(info.name))
		return ""
	}
	return package_qualifier(info.pkg)
}

// Whether a package is of the project being built, the one whose `main` this is, and not a library's or a project's its `deps` name.
@(private = "file")
is_own_package :: proc(p: ^Package) -> bool {return p.lib == nil && p.project == c.project}

// A library's name as a type's name starts with it, as `http` for `httpstatus` or `shape` for the prelude's `Rule`: its whole path, as `std/http`,
// where the project being built has a package of that name, whose own it is.
@(private = "file")
library_written :: proc(library: string) -> string {
	for pkg in c.packages do if pkg != c.root && pkg.name == library && is_own_package(pkg) do return strings.concatenate({STD, library}, context.temp_allocator)
	return library
}

// What `nameOf` writes before the name of a type declared in this package: see `described_qualifier`. Where another package has its name, each
// is written by its path, and a standard library's as `std/queue/http` where a project's has its path too. One of the project being built beside
// only libraries' keeps its name, so adding a library never renames what the program's own are called, and the library's is written by its path,
// with `std/` where that's the name it keeps; unless a project in `deps` has a package whose path is that name, which nothing can be told from.
@(private = "file")
package_qualifier :: proc(p: ^Package) -> string {
	if p == nil || p == c.root do return ""
	if p.lib != nil && p.lib.shown_as != "" do return library_written(p.lib.shown_as)
	ours, theirs, same_path, unpathed := false, false, false, false
	for pkg in c.packages do if pkg != p && pkg != c.root && pkg.name == p.name {
		if is_own_package(pkg) do ours = true
		else do theirs = true
		if pkg.path == p.path do same_path = true
		if !is_own_package(pkg) && pkg.lib == nil && pkg.path == pkg.name do unpathed = true
	}
	if !ours && !theirs do return p.name
	if is_own_package(p) do return ours || unpathed ? p.path : p.name
	if same_path || ours && p.path == p.name do return import_path(p)
	return p.path
}

// `shape.ownPackages()`: what `nameOf` writes before the names of the types of the project being built, the one whose `main` this is, the main package's
// "" first. A standard library's packages aren't its, and neither are those of a project it names in `deps` or of a package a build function made,
// which is a project of its own.
own_packages :: proc() -> []string {
	names := make([dynamic]string, context.temp_allocator)
	append(&names, "")
	for pkg in c.packages {
		if pkg == c.root || pkg.lib != nil || pkg.project != c.project do continue
		if q := package_qualifier(pkg); !slice.contains(names[:], q) do append(&names, q)
	}
	return names[:]
}

// A declared type's own comment, as `sloppy doc` reads it, or nothing for a type nobody declared, as `int` or `A | B`. A variant is its union, as in `nameOf`.
type_doc :: proc(t: ^Type) -> string {
	if t.kind != .Named && t.kind != .Variant || t.info == nil do return ""
	info := t.info
	if info.pkg == nil || info.pkg.file == nil do return ""
	if info.type_decl == nil do return ""
	return comment_at(info.pkg.file.text, info.type_decl.pos.offset)
}

// The checker makes these declaration facts lazily. Both walks must
// choose the same generated method, or the same empty prelude answer.
declaration_fact :: proc(t: ^Type, name: string) -> ^Fn_Info {
	method, none := name == "ruleOf" ? "$rule" : "$literals", name == "ruleOf" ? "$noRule" : "$noLiterals"
	if (t.kind == .Named || t.kind == .Variant) && (!t.info.is_prelude || prelude_qualifier(t.info) != "") {
		make_fact_methods(t.info)
		if m, ok := t.info.methods[method]; ok && m.decl != nil && m.decl.is_generated do return m
	}
	return marshal_helper(none)
}

declared_interfaces :: proc(t: ^Type) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	if (t.kind == .Named || t.kind == .Variant) && t.info != nil {
		for target in t.info.conforms {
			// By its name alone, as `Marshal` for `Marshal<string>`.
			it := prune(target)
			if it.kind != .Named || it.info == nil do continue
			qualifier := described_qualifier(it.info)
			append(&names, qualifier == "" ? it.info.name : tprintf("%s.%s", qualifier, it.info.name))
		}
	}
	return names[:]
}
