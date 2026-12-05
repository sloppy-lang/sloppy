#!/usr/bin/env python3
"""Writes compiler/sql/sqlite_catalog.txt, in the same format as pg17_catalog.txt.

PostgreSQL's catalog is dumped from a server, but SQLite's functions don't declare any types, so this one is written
by hand from https://sqlite.org/lang_corefunc.html, lang_aggfunc.html, lang_datefunc.html, lang_mathfunc.html,
json1.html and windowfunctions.html. SQLite has four storage types, which are `int8`, `float8`, `text` and `bytea`
here, plus `bool` because it's how a condition reads.

A function marked strict gives NULL only from a NULL argument. Anything that can find nothing, such as `date('nope')`
or `json_extract`, isn't strict, so what comes out is `T?`. The rule is the same as PostgreSQL's: not-NULL is a claim.
"""
import pathlib

NUMERIC = ["int8", "float8"]
out = []


def type_(name, category, preferred=0, kind="b"):
    out.append(f"T\t{name}\t{category}\t{preferred}\t-\t{kind}\t-")


def fn(name, args, ret, strict=0, kind="f", variadic=0, set_=0, out_names="", out_types=""):
    out.append(f"F\t{name}\t{','.join(args)}\t{ret}\t{set_}\t{strict}\t{kind}\t{variadic}\t{out_names}\t{out_types}\t0\t")


def op(name, left, right, result, strict=1):
    out.append(f"O\t{name}\t{left or '-'}\t{right}\t{result}\t{strict}")


def cast(source, target, kind):
    out.append(f"C\t{source}\t{target}\t{kind}")


type_("int8", "N")
type_("float8", "N", preferred=1)
type_("text", "S", preferred=1)
type_("bytea", "U")
type_("bool", "B", preferred=1)
for pseudo in ["any", "anyelement"]:
    type_(pseudo, "P", kind="p")

cast("int8", "float8", "i")
# A condition is 0 or 1 in SQLite, so these are the same thing.
cast("bool", "int8", "i")
cast("int8", "bool", "i")
for source in ["int8", "float8", "bool", "bytea"]:
    cast(source, "text", "a")
for target in ["int8", "float8", "bytea"]:
    cast("text", target, "e")
cast("float8", "int8", "a")

# Comparing different storage classes is legal SQLite, and is false rather than an error, so it's refused here on purpose.
for t in ["int8", "float8", "text", "bytea", "bool"]:
    for name in ["=", "<>", "<", "<=", ">", ">="]:
        op(name, t, t, "bool")
for name in ["+", "-", "*"]:
    op(name, "int8", "int8", "int8")
    op(name, "float8", "float8", "float8")
# Dividing by zero is NULL in SQLite, not an error.
for name in ["/", "%"]:
    op(name, "int8", "int8", "int8", strict=0)
    op(name, "float8", "float8", "float8", strict=0)
for name in ["&", "|", "<<", ">>"]:
    op(name, "int8", "int8", "int8")
op("-", None, "int8", "int8")
op("-", None, "float8", "float8")
op("+", None, "int8", "int8")
op("+", None, "float8", "float8")
op("~", None, "int8", "int8")
# `||` works on anything, and PostgreSQL's grammar turns `like` and friends into these.
for left in ["text", "int8", "float8"]:
    for right in ["text", "int8", "float8"]:
        op("||", left, right, "text")
for name in ["~~", "!~~"]:
    op(name, "text", "text", "bool")
# `match` is read as `ilike`, since SQLite has no such thing. Its left side can be a whole table.
for left in ["text", "any", "record"]:
    op("~~*", left, "text", "bool")
    op("!~~*", left, "text", "bool")
# `->>` gives whatever's there as its natural type, and text is what every value can be read as.
for name in ["->", "->>"]:
    op(name, "text", "text", "text", strict=0)
    op(name, "text", "int8", "text", strict=0)

# Scalars, strict.
for name in ["lower", "upper", "btrim", "ltrim", "rtrim", "quote"]:
    fn(name, ["text"], "text", strict=1)
# The empty string has no first character.
fn("unicode", ["text"], "int8")
for name in ["btrim", "ltrim", "rtrim"]:
    fn(name, ["text", "text"], "text", strict=1)
fn("length", ["text"], "int8", strict=1)
fn("length", ["bytea"], "int8", strict=1)
fn("octet_length", ["text"], "int8", strict=1)
fn("abs", ["int8"], "int8", strict=1)
fn("abs", ["float8"], "float8", strict=1)
fn("round", ["float8"], "float8", strict=1)
fn("round", ["float8", "int8"], "float8", strict=1)
fn("sign", ["float8"], "int8") # NULL for what isn't a number
fn("substr", ["text", "int8"], "text", strict=1)
fn("substr", ["text", "int8", "int8"], "text", strict=1)
fn("substring", ["text", "int8"], "text", strict=1)
fn("substring", ["text", "int8", "int8"], "text", strict=1)
fn("replace", ["text", "text", "text"], "text", strict=1)
fn("instr", ["text", "text"], "int8", strict=1)
fn("hex", ["bytea"], "text")
fn("hex", ["text"], "text")
fn("unhex", ["text"], "bytea")
fn("unhex", ["text", "text"], "bytea")
fn("zeroblob", ["int8"], "bytea", strict=1)
fn("randomblob", ["int8"], "bytea", strict=1)
fn("like", ["text", "text"], "bool", strict=1)
fn("glob", ["text", "text"], "bool", strict=1)
fn("soundex", ["text"], "text", strict=1)

# Never NULL, whatever goes in. `resolve.odin` knows `random`, `format`, and `count` by name, and the rest are listed there.
fn("random", [], "int8")
fn("typeof", ["any"], "text")
fn("changes", [], "int8")
fn("total_changes", [], "int8")
fn("last_insert_rowid", [], "int8")
fn("sqlite_version", [], "text")
fn("printf", ["text", "any"], "text", variadic=1)
fn("printf", ["text"], "text")
fn("format", ["text", "any"], "text", variadic=1)
fn("format", ["text"], "text")
fn("concat", ["any"], "text", variadic=1)
fn("concat_ws", ["text", "any"], "text", variadic=1)
# Named these because PostgreSQL's grammar has its own idea of `char(...)`, `time(...)` and `json(...)`. See `for_parser`.
fn("cha_", ["int8"], "text", variadic=1)

# Two or more arguments: the smallest or largest, or NULL if any of them is.
for count in [2, 3, 4, 5]:
    fn("min", ["anyelement"] * count, "anyelement", strict=1)
    fn("max", ["anyelement"] * count, "anyelement", strict=1)

# Dates are text. A string that isn't a date gives NULL, so none of them are strict.
for name in ["date", "tim_", "datetime", "timediff"]:
    fn(name, ["text"], "text")
    fn(name, ["text", "text"], "text")
    fn(name, ["text", "text", "text"], "text")
    fn(name, ["text", "text", "text", "text"], "text")
fn("date", [], "text")
fn("tim_", [], "text")
fn("datetime", [], "text")
fn("julianday", ["text"], "float8")
fn("julianday", ["text", "text"], "float8")
fn("unixepoch", [], "int8")
fn("unixepoch", ["text"], "int8")
fn("unixepoch", ["text", "text"], "int8")
fn("strftime", ["text", "text"], "text")
fn("strftime", ["text", "text", "text"], "text")
fn("strftime", ["text", "text", "text", "text"], "text")

# Maths: a NaN comes back as NULL, so these aren't strict.
for name in ["acos", "acosh", "asin", "asinh", "atan", "atanh", "ceil", "ceiling", "cos", "cosh", "degrees", "exp", "floor", "ln", "log", "log10", "log2", "radians", "sin", "sinh", "sqrt", "tan", "tanh", "trunc"]:
    fn(name, ["float8"], "float8")
for name in ["atan2", "log", "mod", "pow", "power"]:
    fn(name, ["float8", "float8"], "float8")
fn("pi", [], "float8")

# JSON, which is text here. What's inside has no declared type, so each read can find nothing.
fn("jso_", ["text"], "text", strict=1)
fn("jsonb", ["text"], "bytea", strict=1)
fn("json_arra_", ["any"], "text", variadic=1)
fn("json_arra_", [], "text")
fn("json_objec_", ["any"], "text", variadic=1)
fn("json_objec_", [], "text")
fn("json_array_length", ["text"], "int8")
fn("json_array_length", ["text", "text"], "int8")
fn("json_extract", ["text", "text"], "text", variadic=1)
fn("json_insert", ["text", "any"], "text", variadic=1)
fn("json_replace", ["text", "any"], "text", variadic=1)
fn("json_set", ["text", "any"], "text", variadic=1)
fn("json_remove", ["text", "text"], "text", variadic=1)
fn("json_patch", ["text", "text"], "text", strict=1)
fn("json_quote", ["any"], "text")
fn("json_type", ["text"], "text")
fn("json_type", ["text", "text"], "text")
fn("json_valid", ["text"], "bool")
fn("json_valid", ["text", "int8"], "bool")
EACH_NAMES = "key,value,type,atom,id,parent,fullkey,path"
# `value` and `atom` are whatever the JSON holds, so they compare with anything, and read as text.
EACH_TYPES = "text,unknown,text,unknown,int8,int8,text,text"
for name in ["json_each", "json_tree"]:
    fn(name, ["text"], "record", set_=1, out_names=EACH_NAMES, out_types=EACH_TYPES)
    fn(name, ["text", "text"], "record", set_=1, out_names=EACH_NAMES, out_types=EACH_TYPES)

# Aggregates. `count` has its no-argument form so `count(*)` resolves.
fn("count", [], "int8", kind="a")
fn("count", ["any"], "int8", kind="a")
fn("sum", ["int8"], "int8", kind="a")
fn("sum", ["float8"], "float8", kind="a")
fn("total", ["float8"], "float8", kind="a")
fn("avg", ["float8"], "float8", kind="a")
fn("min", ["anyelement"], "anyelement", kind="a")
fn("max", ["anyelement"], "anyelement", kind="a")
for name in ["group_concat", "string_agg"]:
    fn(name, ["text"], "text", kind="a")
    fn(name, ["text", "text"], "text", kind="a")
fn("json_group_array", ["any"], "text", kind="a")
fn("json_group_object", ["text", "any"], "text", kind="a")

# FTS5's, which all take the table.
fn("bm25", ["any"], "float8")
for count in range(1, 6):
    fn("bm25", ["any"] + ["float8"] * count, "float8")
fn("highlight", ["any", "int8", "text", "text"], "text")
fn("snippet", ["any", "int8", "text", "text", "text", "int8"], "text")

# Window functions.
for name in ["row_number", "rank", "dense_rank"]:
    fn(name, [], "int8", kind="w")
for name in ["percent_rank", "cume_dist"]:
    fn(name, [], "float8", kind="w")
fn("ntile", ["int8"], "int8", kind="w")
for name in ["first_value", "last_value"]:
    fn(name, ["anyelement"], "anyelement", kind="w")
fn("nth_value", ["anyelement", "int8"], "anyelement", kind="w")
for name in ["lag", "lead"]:
    fn(name, ["anyelement"], "anyelement", kind="w")
    fn(name, ["anyelement", "int8"], "anyelement", kind="w")
    fn(name, ["anyelement", "int8", "anyelement"], "anyelement", kind="w")

target = pathlib.Path(__file__).resolve().parent.parent.parent.parent / "compiler/sql/sqlite_catalog.txt"
target.write_text("\n".join(out) + "\n")
print(f"{len(out)} lines in {target}")
