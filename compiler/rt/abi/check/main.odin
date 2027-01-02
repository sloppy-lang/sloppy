// Prints C that compiles only if runtime/sloppy.h and runtime/tasks.h lay things out as `abi` does. rt/check.sh compiles it.
package check

import "core:fmt"
import "core:reflect"
import "core:strings"

import abi ".."

Unknown :: struct {}

Field :: struct {
	ours, theirs: string,
}

main :: proc() {
	fmt.println("#include <stddef.h>\n#include \"sloppy.h\"\n#include \"tasks.h\"")
	same(abi.Object, "SlObj", {"refs", "rc"}, {"flags", "flags"}, {"size_class", "size_class"}, {"next_dead", "next_dead"}, {"drop", "drop"})
	same(abi.String, "SlString", {"object", "h"}, {"len", "len"}, {"bytes", "bytes"})
	same(abi.Bytes, "SlBytes", {"data", "data"}, {"len", "len"})
	same(abi.Closure, "SlClosure", {"object", "h"}, {"fn", "fn"})
	same(abi.Handle, "SlHandle", {"object", "h"}, {"handle", "handle"})
	same(abi.Showing, "SlShowing", {"value", "value"}, {"outer", "outer"})
	same(abi.Builder, "SlBuilder", {"bytes", "bytes"}, {"len", "len"}, {"cap", "cap"}, {"showing", "showing"}, {"small", "small"})
	same(abi.String_List, "SlStringList", {"object", "h"}, {"length", "length"}, {"cap", "cap"}, {"items", "items"})
	same(abi.File_Result, "SlFileResult", {"text", "text"}, {"error", "error"})
	same(abi.Cycle_Type, "SlCycleType", {"drop", "drop"}, {"trace", "trace"}, {"name", "name"}, {"root", "root"})
	same(abi.Share_Type, "SlShareType", {"drop", "drop"}, {"trace", "trace"}, {"refuse", "refuse"})
	same(abi.Share_Work, "SlShareWork", {"items", "items"}, {"len", "len"}, {"cap", "cap"})
	same(abi.Defer, "SlDefer", {"unwinding", "unwinding"}, {"panic", "panic"})
	same(abi.Scope(Unknown, Unknown, Unknown), "SlScope", {"object", "h"}, {"owner", "owner"}, {"first", "first"}, {"active", "active"}, {"cancelled", "cancelled"}, {"ended", "ended"},
		{"interrupted_owner", "interrupted_owner"}, {"left", "left"}, {"panic", "panic"}, {"remotes", "remotes"}, {"on_end", "on_end"})
	same(abi.Channel(Unknown), "SlChan", {"object", "h"}, {"items", "items"}, {"capacity", "capacity"}, {"count", "count"}, {"head", "head"}, {"item_size", "item_size"},
		{"closed", "closed"}, {"promised", "promised"}, {"senders", "senders"}, {"senders_tail", "senders_tail"}, {"receivers", "receivers"},
		{"receivers_tail", "receivers_tail"})
	same(abi.Cancel(Unknown), "SlCancel", {"object", "h"}, {"deadline", "deadline_ns"}, {"state", "state"}, {"runs", "runs"})

	flag("SL_SHARED", .Shared)
	flag("SL_IMMORTAL", .Immortal)
	flag("SL_WEAK", .Weak)
	flag("SL_WAITED_ON", .Waited_On)
	flag("SL_LEAF", .Leaf)
	number("SL_LIST_INSIDE", abi.LIST_INSIDE)
	number("SL_ENTRY_DEAD >> 63", abi.ENTRY_DEAD >> 63)
	number("SL_TABLE_BLOCK", abi.TABLE_BLOCK)
	number("SL_TABLE_RUN", abi.TABLE_RUN)
	number("SL_TABLE_SMALL", abi.TABLE_SMALL)
	number("SL_TABLE_KEYED", abi.TABLE_KEYED)
	choice(abi.Sort_Key, "SL_SORT_INT", "SL_SORT_FLOAT", "SL_SORT_STRING")
	choice(abi.Write_How, "SL_WRITE_OVER", "SL_WRITE_CREATE", "SL_WRITE_APPEND")
	choice(abi.Unwinding, "SL_UNWIND_NONE", "SL_UNWIND_CANCEL", "SL_UNWIND_PANIC")
	choice(abi.Scope_End, "SL_SCOPE_ENDED", "SL_SCOPE_LATE", "SL_SCOPE_TASK_PANICKED")
	choice(abi.Cancel_State, "SL_CANCEL_LIVE", "SL_CANCEL_CANCELLED", "SL_CANCEL_TIMED_OUT")
	choice(abi.Fd_Wait, "SL_FD_READY", "SL_FD_TIMEOUT", "SL_FD_CANCELLED")
	choice(abi.Fd_Wait, "SL_READY", "SL_TIMED_OUT", "SL_CANCELLED")
	number("SL_TO_READ", transmute(i32)abi.Fd_Fors{.Read})
	number("SL_TO_WRITE", transmute(i32)abi.Fd_Fors{.Write})
	number("SL_ANYWAY", transmute(i32)abi.Fd_Fors{.Anyway})
}

same :: proc($T: typeid, name: string, fields: ..Field) {
	fmt.printfln("_Static_assert(sizeof(%s) == %d && _Alignof(%s) == %d, \"%s's size\");", name, size_of(T), name, align_of(T), name)
	for f in fields {
		found := reflect.struct_field_by_name(T, f.ours)
		at, size := found.offset, found.type == nil ? 0 : found.type.size
		if found.type == nil { // one that `using` brings in
			at, size = inside(T, f.ours)
		}
		fmt.printfln("_Static_assert(offsetof(%s, %s) == %d && sizeof(((%s *)0)->%s) == %d, \"%s.%s\");", name, f.theirs, at, name, f.theirs, size, name, f.theirs)
	}
}

inside :: proc(T: typeid, name: string) -> (at: uintptr, size: int) {
	for f in reflect.struct_fields_zipped(T) {
		if f.name == name do return f.offset, f.type.size
		if f.is_using {
			if within, found := inside(f.type.id, name); found != 0 do return f.offset + within, found
		}
	}
	return
}

flag :: proc(name: string, f: abi.Flag) {
	number(name, transmute(u16)abi.Flags{f})
}

number :: proc(name: string, value: $T) {
	fmt.printfln("_Static_assert((%s) == %d, \"%s\");", name, value, name)
}

choice :: proc($T: typeid, names: ..string) {
	for v, i in reflect.enum_field_values(T) do number(names[i], i64(v))
	if len(names) != len(reflect.enum_field_values(T)) do fmt.printfln("#error %s has another number of values", strings.to_lower(names[0]))
}
