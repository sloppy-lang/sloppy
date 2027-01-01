package sloppy

// These builtins have ordinary, concrete entry points.
lab_builtin_call :: proc(f: ^Fn_Info) -> bool {
	if f.library != "prelude" do return false
	if f.decl.body != nil {
		// Call these ordinary prelude bodies through their concrete entry.
		if f.owner == nil || !f.owner.is_prelude || !f.has_self || len(f.params) != 0 do return false
		switch f.owner.name {
		case "MutList": return f.name == "isEmpty" || f.name == "first" || f.name == "last"
		case "Map", "MutMap", "Set", "MutSet": return f.name == "isEmpty"
		}
		return false
	}
	if f.owner == nil {
		switch f.name {
		case "sleep": return len(f.params) == 1 && lab_duration(f.params[0].type)
		// The ordinary task entry takes the closure, catches only panic,
		// and leaves cancellation for the guard on the returned Result.
		case "catchPanic", "hashOf", "$shownDepth", "$wireOf": return len(f.params) == 1
		case "debug": return len(f.params) == 1 || len(f.params) == 5
		case "yield", "$parallelStart", "$parallelWait": return true
		case "$clockNanos", "$cancelNew", "$cancelCancel", "$cancelState", "$cancelDue",
		     "$cancelWatch", "$cancelUnwatch", "$cancelHeld": return true
		case "docOf", "interfacesOf", "ruleOf", "literalsOf", "ownPackages", "nameOfValue": return true
		case "$ruleCode", "$ruleMessage", "$ruleReads", "$ruleWritten", "$variantNames", "$ruleBound": return true
		case "$anyRefused", "$anySize", "$anyDraw", "$anyDrawAs", "$anyLabel", "$anyTelling", "$anyTell", "$anyGaveUp": return true
		// Discovery still records the mark and decides $marked on the
		// final pass. Use that concrete entry rather than guessing here.
		case "$mark", "$marked": return len(f.params) == 0
		case "snapshot": return f.pkg == c.prelude && len(f.params) == 2
		case "print", "exit", "$isShared", "$markShared", "$absent", "$isAbsent", "$isVoid", "$isType", "$marshal", "$unmarshal",
		     "$writeJson", "$writeJsonSpelled", "$readJson", "$readJsonSpelled": return true
		}
		return false
	}
	if f.owner == bytes_info do return lab_bytes_checked(f) || f.name == "toTextLossy" || f.name == "toText" || f.name == "join"
	if f.owner != nil && f.owner.is_prelude && f.owner.name == "MutBytes" do return lab_bytes_checked(f) || f.name == "freeze"
	if f.owner != nil && f.owner.is_prelude && f.owner.name == "Weak" do return f.name == "new" || f.name == "get"
	if f.owner == list_info do return f.name == "get" || f.name == "add" || f.name == "empty" || f.name == "toMut" || f.name == "sortedBy"
	if f.owner.name == "float" {
		switch f.name {
		case "floor", "ceil", "round", "bits", "bits32", "fromBits": return true
		}
		return lab_float_checked(f)
	}
	if !f.owner.is_prelude do return false
	switch f.owner.name {
	case "fs":
		// Keep the blocking pool and $run's yield and unwind
		// checks in the concrete builtin, including its job release.
		switch f.name {
		case "readText", "readBytes", "readAt", "writeText", "create", "append", "sync",
		     "list", "$entries", "exists", "isFile", "isDir", "realPath", "mtime", "size",
		     "rename", "remove", "mkdir", "$makeTemp", "$run": return true
		}
	case "env": return f.name == "get" || f.name == "$name"
	case "stdout": return f.name == "flush" || f.name == "write" // process.call flushes before lending the terminal
	case "stderr": return f.name == "print" || f.name == "write"
	case "program":
		switch f.name {
		case "stopping", "stop", "$stopSignal", "$waitForStop": return true
		}
	case "Scope": return f.name == "cancel"
	case "Map", "MutMap":
		switch f.name {
		case "empty", "put", "get", "has", "remove", "keys", "values", "entries": return true
		case "clear", "freeze": return f.owner.name == "MutMap"
		}
	case "Set", "MutSet":
		switch f.name {
		case "empty", "add", "has", "remove", "toList": return true
		case "freeze": return f.owner.name == "MutSet"
		}
	case "Channel":
		switch f.name {
		case "recv", "close", "$recvWithin", "$isClosed", "$send", "$sendIfOpen", "$trySend": return true
		}
	}
	return lab_mutlist_builtin(f)
}

// The table's concrete instance supplies hashing, equality and drops. Check
// each slot independently; never derive a layout from its machine kind.
lab_table :: proc(t: ^Type) -> bool {
	if t.kind != .Named || !t.info.is_prelude || len(t.args) == 0 do return false
	// Typed table calls accept a double key through the float adapter.
	// Iteration and MapEntry projections still require a supported item.
	key := t.args[0]
	switch t.info.name {
	case "Map", "MutMap", "MapEntry":
		return len(t.args) == 2 && (lab_collection_item(key) != .Void || lab_string_wrapper(key) || t.info.name != "MapEntry" && lab_double_type(key)) &&
		       (lab_collection_item(t.args[1]) != .Void || t.info.name != "MapEntry" && lab_double_type(t.args[1]))
	case "SharedMap":
		return len(t.args) == 2 && lab_collection_item(key) != .Void && lab_collection_item(t.args[1]) != .Void
	case "Set", "MutSet":
		return len(t.args) == 1 && (lab_collection_item(key) != .Void || lab_double_type(key))
	}
	return false
}

lab_collection_item :: proc(t: ^Type) -> Lab_Kind {
	if lab_ref_option(t) do return .Obj
	// Strict IR passes an optional interface as its nullable box. The
	// collection keeps it inline, which only an adapter that knows that reads.
	if lab_interface_option(t) do return .Obj
	if lab_option_type(t) do return .Optional
	if lab_boxed_number(t) || lab_json_wrapper(t) || lab_json_box(t) || lab_result_inner(t) do return .Obj
	if lab_closure_type(t) && lab_result_closed(t) do return .Obj
	return lab_direct_item(t)
}

// Only direct scalar and heap representations. A union such as json.Value
// can contain this same collection: inspect its layout, never its payloads.
lab_direct_item :: proc(t: ^Type) -> Lab_Kind {
	item := prune(t)
	if lab_char_type(item) || lab_raw_pointer(item) do return .I64
	if lab_nominal_int(item) do return .I64
	// An `f32`, and a one-value type over one, is its bits in a word, as a float word is. Mixed with C, a plain one's collections are C's.
	if lab_f32_type(item) do return .I64
	if item.kind == .Prim && is_int_prim(item.prim) do return .I64
	if item.kind == .Never || item.kind == .Void do return .I64
	if lab_string_wrapper(item) do return .Str
	if item.kind == .Prim || item.kind == .Var do return lab_kind(item)
	if item.kind != .Named && item.kind != .Variant do return .Void
	if lab_kind(item) == .Obj do return .Obj
	return .Void
}

// A collection's own call that takes an item or a key as it's kept: one in a box of its own, as a `Result`, is lent in the box and copied
// by the call where it keeps it.
lab_keeping_builtin :: proc(f: ^Fn_Info) -> bool {
	if f.library != "prelude" || f.decl.body != nil || f.owner == nil || !f.owner.is_prelude || !f.has_self do return false
	switch f.owner.name {
	case "Map", "MutMap": return f.name == "put" || f.name == "get" || f.name == "has" || f.name == "remove"
	case "Set", "MutSet": return f.name == "add" || f.name == "has" || f.name == "remove"
	case "List": return f.name == "add"
	}
	return lab_mutlist_builtin(f)
}
