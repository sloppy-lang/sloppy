package sloppy

// Where in the program something is, as a panic or a report says it. Apart from codegen.odin so it outlives the C generator.

import "core:strings"

where_text :: proc(pos: Pos) -> string {
	if g.no_text do return ""
	if gf.fc != nil && gf.fc.callers_place do return "sl_at"
	at := gf.written_at != nil ? gf.written_at^ : pos
	return position_string(source_location(gf.file, at))
}

source_location :: proc(file: ^Source_File, at: Pos) -> string {
	return c_string(tprintf("%s:%d", path_at(file, at.offset), at.line))
}

// C text that says where something is. In a debug build it's a separate string, named after the function, so the function's C doesn't
// say what line it's on, and a line added above it doesn't change it.
position_string :: proc(text: string) -> string {
	if !positions_apart || gf.fc == nil do return text
	if name, ok := gf.fc.wheres[text]; ok do return name
	was := lab_ask_begin(&g)
	name := aprintf("%s_at%d", gf.fc.name, len(gf.fc.wheres))
	sbprintf(&g.protos, "static const char %s[] = %s;\n", name, text)
	gf.fc.wheres[strings.clone(text)] = name
	if lab_ask_end(&g, was) do lab_ask_where(&g, text, name)
	return name
}
