# What gdb needs to show a Sloppy program as its source has it: values as the language writes them, and frames by their names in the source.
# A `-g` build carries this in its `.debug_gdb_scripts` section, followed by a call to `sloppy_load` with that program's types and functions,
# so there's nothing to install. A type is known by the name its debug information gives it: C's in a build from C (`sl_T12`), and the
# source's in a strict build (`Order`, `List<Line>`), which lays its values out as C does and names their parts the same. gdb runs it when it loads the program, if the program is on its `auto-load safe-path`; `sloppy debug` sees to that.
import datetime
import re
import sys

import gdb
from gdb.FrameDecorator import FrameDecorator

SLOPPY_TYPES = {}  # a C type's name: its kind, what the source calls it, and what else that kind needs
SLOPPY_FUNCTIONS = {}  # a C function's name: what the source calls it
SLOPPY_SQUEEZED = {}  # a type's name without its spaces: the name the table has
SLOPPY_PASSING = []  # how the names of the frames that only pass a call on start, in a strict build
SLOPPY_ITEMS = 8  # how much of a list, map or set is written out
SLOPPY_CHILDREN = 1000  # and how many of them are given as parts, for an editor to open
SLOPPY_TEXT = 200  # and of a string, in bytes


def sloppy_key(name):
    # A type's name as the table has it. gdb writes a name with `<` in it as C++ would, `Map<string, List<int> >`, so it's found again
    # without its spaces.
    if name is None or name in SLOPPY_TYPES:
        return name
    return SLOPPY_SQUEEZED.get(name.replace(" ", ""), name)


def sloppy_struct_name(type):
    # What a struct is called, whether that's a typedef or its tag.
    if type.name:
        return sloppy_key(type.name)
    stripped = type.strip_typedefs()
    return sloppy_key(stripped.name or stripped.tag)


def sloppy_fields(value):
    return [f for f in value.type.strip_typedefs().fields() if f.name not in ("h", "sl_root")]


def sloppy_field_name(name):
    return name[2:] if name.startswith("f_") else name


def sloppy_text(string):
    # An `SlString`, as the bytes it holds.
    length = int(string["len"])
    if length < 0 or length > 1 << 40:
        raise gdb.MemoryError("not a string yet")
    shown = min(length, SLOPPY_TEXT)
    data = bytes(gdb.selected_inferior().read_memory(string["bytes"], shown)) if shown > 0 else b""
    return data, length


def sloppy_quoted(string):
    data, length = sloppy_text(string)
    text = data.decode("utf-8", "replace").replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t").replace("\r", "\\r")
    return '"%s"%s' % (text, "" if length <= SLOPPY_TEXT else "..(%d bytes)" % length)


def sloppy_duration(nanos):
    for unit, size in (("s", 1000000000), ("ms", 1000000), ("us", 1000), ("ns", 1)):
        if nanos % size == 0 or unit == "s" and abs(nanos) >= size:
            return "%s%s" % (("%f" % (nanos / size)).rstrip("0").rstrip("."), unit)


def sloppy_instant(nanos):
    try:
        moment = datetime.datetime(1970, 1, 1) + datetime.timedelta(microseconds=nanos // 1000)
    except OverflowError:
        return "%dns" % nanos
    return moment.isoformat() + "Z"


def sloppy_distinct(name, value, depth):
    # A one-value type is just that value in memory, under a C typedef of its own.
    inner = value.cast(value.type.strip_typedefs())
    short = name.split("<")[0].split(".")[-1]
    if short == "Duration":
        return "Duration(%s)" % sloppy_duration(int(inner))
    if short == "Bytes":
        if int(inner) == 0:
            return "<moved, or not set yet>"
        data, length = sloppy_text(inner.dereference())
        return "<%d byte%s: %s%s>" % (length, "" if length == 1 else "s", " ".join("%02x" % b for b in data[:32]), "" if length <= 32 else " ..")
    return "%s(%s)" % (name, sloppy_show(inner, depth))


def sloppy_items(obj, limit=SLOPPY_ITEMS):
    # A list's items, a set's, or a map's keys and values, with how many there are in all.
    kind = SLOPPY_TYPES[sloppy_struct_name(obj.type)][0]
    count = int(obj["f_length"])
    if count < 0 or count > 1 << 40:
        raise gdb.MemoryError("not a collection yet")
    if kind == "list":
        return [(None, obj["items"][i]) for i in range(min(count, limit))], count
    found = []
    for i in range(min(int(obj["used"]), 1 << 16)):
        if len(found) >= min(count, limit):
            break
        entry = obj["entries"][i]
        if int(entry["hash"]) >> 63:  # removed, and not yet reused
            continue
        found.append((entry["k"], entry["v"]) if kind == "map" else (None, entry["k"]))
    return found, count


def sloppy_collection(obj, depth):
    kind = SLOPPY_TYPES[sloppy_struct_name(obj.type)][0]
    opens, closes = ("[", "]") if kind == "list" else ("{", "}")
    count = int(obj["f_length"])
    if depth > 0 and count > 0:
        return "%s..%d%s" % (opens, count, closes)
    items, count = sloppy_items(obj)
    shown = [sloppy_show(v, depth + 1) if k is None else "%s: %s" % (sloppy_show(k, depth + 1), sloppy_show(v, depth + 1)) for k, v in items]
    if count > len(items):
        shown.append("..%d more" % (count - len(items)))
    return opens + ", ".join(shown) + closes


def sloppy_payload(struct, depth):
    # A record's fields, or what a variant holds: by name in braces, or by place in parentheses.
    fields = sloppy_fields(struct)
    if not fields:
        return ""
    if fields[0].name.startswith("f_"):
        return " { %s }" % ", ".join("%s: %s" % (sloppy_field_name(f.name), sloppy_show(struct[f.name], depth + 1)) for f in fields)
    return "(%s)" % ", ".join(sloppy_show(struct[f.name], depth + 1) for f in fields)


def sloppy_record(obj, depth):
    name = SLOPPY_TYPES[sloppy_struct_name(obj.type)][1]
    short = name.split("<")[0].split(".")[-1]
    if short == "PlainDate":
        return "PlainDate(%04d-%02d-%02d)" % (int(obj["f_year"]), int(obj["f_month"]), int(obj["f_day"]))
    if short == "Instant":
        return "Instant(%s)" % sloppy_instant(int(obj["f_epochNanos"]))
    if depth > 2:
        return "%s {..}" % name
    return name + (sloppy_payload(obj, depth) or " {}")


def sloppy_variant(obj):
    # Which variant a union's value is, and the struct of what it holds, if it holds anything.
    kind, name, variants = SLOPPY_TYPES[sloppy_struct_name(obj.type)]
    tag = int(obj["tag"])
    if tag < 0 or tag >= len(variants):
        raise gdb.MemoryError("not a value of this type yet")
    held = None
    if any(f.name == "as" for f in obj.type.strip_typedefs().fields()):
        member = "v_f_" + variants[tag]
        if any(f.name == member for f in obj["as"].type.fields()):
            held = obj["as"][member]
    return variants[tag], held


def sloppy_union(obj, depth, by_value):
    name = SLOPPY_TYPES[sloppy_struct_name(obj.type)][1]
    variant, held = sloppy_variant(obj)
    # `Some(5)` and `Err("why")` are written bare, and a type's own variants after its name.
    shown = variant if by_value else "%s.%s" % (name.split("<")[0], variant)
    if held is None:
        return shown
    return shown + ("(..)" if depth > 2 else sloppy_payload(held, depth))


def sloppy_function_name(name):
    # What the source calls a C function: `total`, `Order.total`, or `closure in main`.
    if name in SLOPPY_FUNCTIONS:
        return SLOPPY_FUNCTIONS[name]
    if name.startswith("lambda_"):
        outer = name[len("lambda_"):]
        while True:
            outer, cut, number = outer.rpartition("_")
            if not cut or not number.isdigit():
                break
            if outer in SLOPPY_FUNCTIONS:
                return "closure in " + SLOPPY_FUNCTIONS[outer]
    if name.endswith("_lent") and name[:-5] in SLOPPY_FUNCTIONS:
        return SLOPPY_FUNCTIONS[name[:-5]]
    return None


def sloppy_closure(pointer):
    match = re.search(r"<(\w+)", str(pointer.dereference()["fn"]))
    named = sloppy_function_name(match.group(1)) if match else None
    return "fn (%s)" % named if named else "fn"


def sloppy_env(obj, depth):
    names = SLOPPY_TYPES[sloppy_struct_name(obj.type)][2]
    return "{ %s }" % ", ".join("%s: %s" % (name, sloppy_show(obj["sl_c%d" % i], depth + 1)) for i, name in enumerate(names)) if names else "{}"


def sloppy_object(obj, depth):
    # Something on the heap, by what kind of thing its type is.
    kind = SLOPPY_TYPES[sloppy_struct_name(obj.type)][0]
    if kind in ("list", "map", "set"):
        return sloppy_collection(obj, depth)
    if kind == "union":
        return sloppy_union(obj, depth, False)
    if kind == "option":
        return sloppy_union(obj, depth, True)
    if kind == "env":
        return sloppy_env(obj, depth)
    if kind == "box":
        return sloppy_show(obj["v"], depth)
    return sloppy_record(obj, depth)


def sloppy_kind(type):
    # How a value of this C type is shown, or None if it's gdb's to show: "distinct", "nullable", "string", "pointer", "closure" or "struct".
    if type.code == gdb.TYPE_CODE_TYPEDEF and sloppy_key(type.name) in SLOPPY_TYPES and SLOPPY_TYPES[sloppy_key(type.name)][0] in ("distinct", "nullable"):
        return SLOPPY_TYPES[sloppy_key(type.name)][0]
    stripped = type.strip_typedefs()
    if stripped.code == gdb.TYPE_CODE_PTR:
        target = sloppy_struct_name(stripped.target())
        if target == "SlString":
            return "string"
        if target == "SlClosure":
            return "closure"
        return "pointer" if target in SLOPPY_TYPES else None
    if stripped.code == gdb.TYPE_CODE_STRUCT:
        name = sloppy_struct_name(type)
        if name == "SlString":
            return "text"
        return "struct" if name in SLOPPY_TYPES else None
    return None


def sloppy_show(value, depth=0):
    # A value as the language would write it. What hasn't been set yet, or has been moved out of, can hold anything, so whatever can't be read says so.
    type = value.type
    kind = sloppy_kind(type)
    try:
        if kind == "distinct":
            return sloppy_distinct(SLOPPY_TYPES[sloppy_key(type.name)][1], value, depth)
        if kind == "nullable":  # an option of an object, as a strict build has it: the object's address, or null for None
            inner = value.cast(type.strip_typedefs())
            return "None" if int(inner) == 0 else "Some(%s)" % sloppy_show(value.cast(type.target()), depth)
        if kind in ("string", "closure", "pointer"):
            if int(value) == 0:
                return "<moved, or not set yet>"  # a last use moves a value out and leaves this behind; it's also what a local holds before its line has run
            if kind == "string":
                return sloppy_quoted(value.dereference())
            if kind == "closure":
                return sloppy_closure(value)
            return sloppy_object(value.dereference(), depth)
        if kind == "text":
            return sloppy_quoted(value)
        if kind == "struct":
            return sloppy_object(value, depth)
        stripped = type.strip_typedefs()
        if stripped.code == gdb.TYPE_CODE_BOOL:
            return "true" if bool(value) else "false"
        return value.format_string(raw=True)
    except (gdb.MemoryError, gdb.error, UnicodeError, OverflowError, ValueError):
        return "<unreadable: %s>" % value.format_string(raw=True)


def sloppy_children(value):
    # A value's parts, by name, for something that shows a tree of them, as an editor does.
    kind = sloppy_kind(value.type)
    try:
        if kind == "nullable":
            return [] if int(value.cast(value.type.strip_typedefs())) == 0 else [("0", value.cast(value.type.target()))]
        if kind in ("pointer", "string", "closure"):
            if kind != "pointer" or int(value) == 0:
                return []
            value = value.dereference()
        elif kind != "struct":
            return []
        entry = SLOPPY_TYPES[sloppy_struct_name(value.type)]
        if entry[0] in ("list", "set"):
            return [("[%d]" % i, item) for i, (_, item) in enumerate(sloppy_items(value, SLOPPY_CHILDREN)[0])]
        if entry[0] == "map":
            return [("[%s]" % sloppy_show(k, 3), v) for k, v in sloppy_items(value, SLOPPY_CHILDREN)[0]]
        if entry[0] in ("union", "option"):
            held = sloppy_variant(value)[1]
            return [] if held is None else [(sloppy_field_name(f.name) if f.name.startswith("f_") else f.name[len("sl_p"):], held[f.name]) for f in sloppy_fields(held)]
        if entry[0] == "env":
            return [(name, value["sl_c%d" % i]) for i, name in enumerate(entry[2])]
        if entry[0] == "box":
            return sloppy_children(value["v"])
        return [(sloppy_field_name(f.name), value[f.name]) for f in sloppy_fields(value)]
    except (gdb.MemoryError, gdb.error):
        return []


class SloppyExpanding(gdb.Parameter):
    """Whether a Sloppy value's parts are given to gdb as children, as well as written out on its one line.
An editor shows them as a tree, so it's on there. At a prompt they'd be printed twice, so there it's off."""

    set_doc = "Set whether Sloppy values have children"
    show_doc = "Show whether Sloppy values have children"

    def __init__(self):
        super().__init__("sloppy-children", gdb.COMMAND_DATA, gdb.PARAM_AUTO_BOOLEAN)
        self.value = None

    def on(self):
        return "gdb.dap" in sys.modules if self.value is None else self.value


class SloppyPrinter:
    def __init__(self, value):
        self.value = value

    def to_string(self):
        return sloppy_show(self.value)


class SloppyTreePrinter(SloppyPrinter):
    def children(self):
        return iter(sloppy_children(self.value))


def sloppy_lookup(value):
    if sloppy_kind(value.type) is None:
        return None
    return SloppyTreePrinter(value) if sloppy_expanding.on() and sloppy_children(value) else SloppyPrinter(value)


class SloppyPart(gdb.Function):
    """$sl(value, part, ...): a part of a Sloppy value, by its name or position in the source.
gdb's own expressions are C, where a record's field is `f_name` and a variant's is under `as`; this reaches one without knowing that:
$sl(order, "lines", 1, "sku") is `order.lines[1].sku`, $sl(ages, "ada") is what a Map has for "ada", and $sl(some, 0) is what a Some holds."""

    def __init__(self):
        super().__init__("sl")

    def invoke(self, value, *path):
        for part in path:
            text = str(int(part)) if part.type.strip_typedefs().code == gdb.TYPE_CODE_INT else part.string()
            for name, child in sloppy_children(value):
                if name in (text, "[%s]" % text, '["%s"]' % text):
                    value = child
                    break
            else:
                raise gdb.GdbError("%s has no part `%s`" % (sloppy_show(value, 1), text))
        return value


class SloppyFrame(FrameDecorator):
    def function(self):
        name = super().function()
        return sloppy_function_name(name) or name if isinstance(name, str) else name


class SloppyFrames:
    # A backtrace with the functions' names from the source, leaving out the frame that only passes a call on to the function of the same name,
    # and in a strict build those of the adapters a call through a closure goes by.
    def __init__(self):
        self.name = "sloppy"
        self.priority = 100
        self.enabled = True

    def filter(self, frames):
        inner = None
        for frame in frames:
            name = FrameDecorator(frame).function()
            if isinstance(name, str) and (inner == name + "_lent" or name.startswith(tuple(SLOPPY_PASSING))):
                continue
            inner = name if isinstance(name, str) else None
            yield SloppyFrame(frame)


def sloppy_load(types, functions, passing=()):
    SLOPPY_TYPES.update(types)
    SLOPPY_SQUEEZED.update((name.replace(" ", ""), name) for name in types)
    SLOPPY_FUNCTIONS.update(functions)
    SLOPPY_PASSING.extend(p for p in passing if p not in SLOPPY_PASSING)
    global sloppy_expanding
    if "sloppy_expanding" not in globals():
        sloppy_expanding = SloppyExpanding()
        gdb.frame_filters["sloppy"] = SloppyFrames()
        SloppyPart()
    where = gdb.current_objfile() or gdb
    if sloppy_lookup not in where.pretty_printers:
        where.pretty_printers.insert(0, sloppy_lookup)
