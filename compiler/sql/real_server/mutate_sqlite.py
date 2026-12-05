#!/usr/bin/env python3
"""Puts bugs into a copy of the analyzer's SQLite side, one at a time, to check compare_sqlite.py would notice them.
Usage: mutate_sqlite.py WORK_DIR [SQLC_DIR] [PART_OF_A_NAME]. Runs one at a time, so it's safe to leave going."""
import pathlib, re, shutil, subprocess, sys

work = pathlib.Path(sys.argv[1])
sqlc = sys.argv[2] if len(sys.argv) > 2 else None
here = pathlib.Path(__file__).parent
root = here.parent.parent.parent

def F(name, args, ret, strict_from, strict_to):
    return (f"F\t{name}\t{args}\t{ret}\t0\t{strict_from}", f"F\t{name}\t{args}\t{ret}\t0\t{strict_to}")

BUGS = [
    ("left join doesn't make the far side nullable", "analyze.odin", 'case "JOIN_LEFT": mark(right)', 'case "JOIN_LEFT":'),
    ("any primary key is NOT NULL", "sqlite.odin", "(pk > 0 && (without_rowid[name] || strict[name]))", "pk > 0"),
    ("a bare column next to an aggregate is NOT NULL", "analyze.odin", "if a.cat.dialect == .SQLite && scope.saw_aggregate && !scope.has_group do bare_columns_can_be_null(a, field(body, \"targetList\"), cols[:])", ""),
    ("dividing by zero isn't NULL", "sqlite_catalog.txt", "O\t/\tint8\tint8\tint8\t0", "O\t/\tint8\tint8\tint8\t1"),
    ("modulo zero isn't NULL", "sqlite_catalog.txt", "O\t%\tint8\tint8\tint8\t0", "O\t%\tint8\tint8\tint8\t1"),
    ("unicode('') isn't NULL", "sqlite_catalog.txt", *F("unicode", "text", "int8", 0, 1)),
    ("date('nonsense') isn't NULL", "sqlite_catalog.txt", *F("date", "text", "text", 0, 1)),
    ("sqrt(-1) isn't NULL", "sqlite_catalog.txt", *F("sqrt", "float8", "float8", 0, 1)),
    ("quote gives a number", "sqlite_catalog.txt", "F\tquote\ttext\ttext\t", "F\tquote\ttext\tint8\t"),
    ("instr gives a blob", "sqlite_catalog.txt", "F\tinstr\ttext,text\tint8\t", "F\tinstr\ttext,text\tbytea\t"),
    ("real columns are integers", "sqlite.odin", 'strings.contains(upper, "REAL"), strings.contains(upper, "FLOA"), strings.contains(upper, "DOUB"): return "float8"', 'strings.contains(upper, "REAL"), strings.contains(upper, "FLOA"), strings.contains(upper, "DOUB"): return "int8"'),
    ("numeric columns are integers", "sqlite.odin", 'strings.contains(upper, "DECIMAL"): return "float8"', 'strings.contains(upper, "DECIMAL"): return "int8"'),
    ("text columns are integers", "sqlite.odin", 'strings.contains(upper, "TEXT"): return "text"', 'strings.contains(upper, "TEXT"): return "int8"'),
    ("casting to real gives an integer", "sqlite.odin", 'case "float4", "float8", "numeric": return "float8"', 'case "float4", "float8", "numeric": return "int8"'),
    ("a float literal is an integer", "analyze.odin", 'strings.contains_any(text, ".eE") ? "float8" : "int8"', '"int8"'),
    ("json_each's value is an integer", "sqlite_catalog.txt", "text,unknown,text,unknown,int8", "text,int8,text,unknown,int8"),
    ("iif with two arguments has a value", "analyze.odin", "nullable := len(args) == 2", "nullable := false"),
    ("ifnull is never NULL", "analyze.odin", "if !v.nullable do nullable = false\n	}\n	return Val{type = type, nullable = nullable,", "nullable = false\n	}\n	return Val{type = type, nullable = nullable,"),
    ("sum over nothing has a value", "resolve.odin", "	if always_a_value(fn.name) do return false\n", '	if always_a_value(fn.name) || fn.name == "sum" do return false\n'),
    ("`insert or ignore` always gives a row", "sqlite.odin", 'if action == "ignore" do mode = .Ignore', ""),
    ("a partial unique index pins a row", "sqlite.odin", "if cell_int(indexes, 1) != 0 do append(&r.other_unique, Key{cell(indexes, 0), index_columns(s, cell(indexes, 0))})\n			else do append(&index_names, cell(indexes, 0))", "append(&index_names, cell(indexes, 0))"),
    ("a partial unique index can't be broken", "sqlite.odin", "if cell_int(indexes, 1) != 0 do append(&r.other_unique, Key{cell(indexes, 0), index_columns(s, cell(indexes, 0))})\n", "if cell_int(indexes, 1) != 0 do continue\n"),
    ("an expression index can't be broken", "sqlite.odin", "if on_expression do append(&r.other_unique, Key{index, index_columns(s, index)})\n			else do append", "if !on_expression do append"),
    ("checks can't be broken", "sqlite.odin", "if definition, ok := definitions[name]; ok && has_check(definition) {", "if definition, ok := definitions[name]; ok && false && has_check(definition) {"),
    ("foreign keys can't be broken", "sqlite.odin", "if last_id >= 0 do finish(r, cat, target, on_delete, columns[:], targets[:])\n	}\n\n	// A view", "}\n\n	// A view"),
    ("`*` includes hidden columns", "analyze.odin", "		if c.hidden do return\n", ""),
    ("names keep their case", "sqlite.odin", "return strings.to_lower(name)", "return name"),
    ("`glob` isn't read", "sqlite.odin", 'copy(out[i:], "like")', "_ = i"),
    ("rowid doesn't exist", "analyze.odin", 'if a.cat.dialect == .SQLite && is_rowid_name(names[0]) do return Val{type = "int8", location = location}', ""),
]

def score(out):
    bad = {}
    for line in out.split("\n"):
        m = re.match(r"(UNSOUND_NULL|UNSOUND_ROWS|wrong_types|wrong_columns|missing_violation|false_accept|refused|CRASH)\s+(\d+)", line)
        if m: bad[m.group(1)] = int(m.group(2))
    return bad

if work.exists(): shutil.rmtree(work)
(work / "compiler").mkdir(parents=True)
shutil.copytree(root / "compiler/sql", work / "compiler/sql", ignore=shutil.ignore_patterns("results", "build"))
copy = work / "compiler/sql/real_server"
source = work / "compiler/sql"

def build():
    return subprocess.run(["odin", "build", ".", "-out:build/infer", "-debug"], cwd=copy, capture_output=True, text=True)

modes = [["shop"]]
if sqlc: modes.append(["sqlc", sqlc])

def run_modes():
    total = {}
    for mode in modes:
        out = subprocess.run(["python3", str(copy / "compare_sqlite.py")] + mode, capture_output=True, text=True).stdout
        for k, v in score(out).items(): total[k] = total.get(k, 0) + v
    return total

assert build().returncode == 0
baseline = run_modes()
print("baseline:", baseline, flush=True)
caught = 0
only = sys.argv[3] if len(sys.argv) > 3 else None
for name, file, old, new in BUGS:
    if only and only not in name: continue
    path = source / file
    original = path.read_text()
    if old not in original:
        print(f"STALE     {name}", flush=True)
        continue
    path.write_text(original.replace(old, new, 1))
    built = build()
    if built.returncode != 0:
        print(f"NO BUILD  {name}: {built.stdout[:200]}{built.stderr[:200]}", flush=True)
        path.write_text(original)
        continue
    now = run_modes()
    diff = {k: now.get(k, 0) - baseline.get(k, 0) for k in set(now) | set(baseline) if now.get(k, 0) != baseline.get(k, 0)}
    if diff:
        caught += 1
        print(f"caught    {name}: {diff}", flush=True)
    else:
        print(f"MISSED    {name}", flush=True)
    path.write_text(original)
print(f"{caught} of {len(BUGS)} caught")
