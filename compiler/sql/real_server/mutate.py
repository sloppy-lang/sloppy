#!/usr/bin/env python3
"""Puts bugs into a copy of the analyzer, one at a time, to check compare.py would notice them.
Usage: mutate.py URL WORK_DIR [SQLC_DIR]. Each bug that passes unnoticed means the comparison can't be trusted there."""
import pathlib, re, shutil, subprocess, sys

url, work = sys.argv[1], pathlib.Path(sys.argv[2])
sqlc = sys.argv[3] if len(sys.argv) > 3 else None
here = pathlib.Path(__file__).parent
root = here.parent.parent.parent

BUGS = [
    ("left join doesn't make the far side nullable", "analyze.odin", 'case "JOIN_LEFT": mark(right)', 'case "JOIN_LEFT":'),
    ("full join doesn't make either side nullable", "analyze.odin", "		mark(left)\n		mark(right)\n", "		_ = left\n"),
    ("coalesce is never NULL", "analyze.odin", "if !v.nullable do nullable = false\n	}\n	return Val{type = type, nullable = nullable,", "nullable = false\n	}\n	return Val{type = type, nullable = nullable,"),
    ("every aggregate has a value", "resolve.odin", "if is_aggregate && !is_window {\n		if in_group", "if is_aggregate && !is_window {\n		if true do return false\n		if in_group"),
    ("a subquery always finds a row", "analyze.odin", "nullable = column.nullable || out.card != .One,", "nullable = column.nullable,"),
    ("case without else has a value", "analyze.odin", "	} else {\n		nullable = true\n	}\n	type := common_type(a, vals[:], location, \"CASE\"", "	}\n	type := common_type(a, vals[:], location, \"CASE\""),
    ("nullif is never NULL", "analyze.odin", "return Val{type = type, nullable = true, location = location}\n	case \"AEXPR_IN\":", "return Val{type = type, nullable = false, location = location}\n	case \"AEXPR_IN\":"),
    ("-> never finds nothing", "resolve.odin", 'case "->", "->>", "#>", "#>>", "@?", "@@":', 'case "@?", "@@":'),
    ("any `where` counts as ruling out NULL", "analyze.odin", 'if text_of(body, "nulltesttype") == "IS_NOT_NULL" do mark', "mark"),
    ("a grouping set's column stays non-NULL", "analyze.odin", "c.nullable, c.where_fact, c.on_fact = true, false, false", "_ = c"),
    ("any equality pins a row", "analyze.odin", "all_fixed := len(key.columns) > 0", "all_fixed := len(s.eqs) > 0\n				if all_fixed {\n					pinned[r] = true\n					grew = true\n					break\n				}"),
    ("limit makes one row", "analyze.odin", "case limited, at_most_one_row(scope):", "case has(body, \"limitCount\"), at_most_one_row(scope):"),
    ("aggregates ignore having", "analyze.odin", "card = has_having || has_offset || limited_to_zero(body) ? .Optional : .One", "card = .One"),
    ("a partial unique index counts as a key", "schema.odin", 'plain := !has(body, "whereClause")', "plain := true"),
    ("int4 + int8 is int4", "resolve.odin", "if !is_preferred(cat, current) && can_coerce(cat, current, other) && !can_coerce(cat, other, current) {\n			current = other\n		}", ""),
    ("not every operator is resolved by preference", "resolve.odin", "if base_of(cat, inputs[i]) == arg || is_preferred(cat, arg) do n += 1", "if base_of(cat, inputs[i]) == arg do n += 1"),
    ("a cast keeps the type it came from", "analyze.odin", "return Val{type = target, nullable = v.nullable, param = v.param,", "return Val{type = v.type == UNKNOWN ? target : v.type, nullable = v.nullable, param = v.param,"),
    ("a schema's rename is ignored", "schema.odin", 'if column := find_column(r, old_name); column != nil do column.name = new_name', '_ = old_name'),
    ("sum over nothing has a value", "resolve.odin", '	if always_a_value(fn.name) do return false\n', '	if always_a_value(fn.name) || fn.name == "sum" do return false\n'),
    ("exists can be NULL", "analyze.odin", 'case "EXISTS_SUBLINK":\n		return Val{type = "bool", location = location}', 'case "EXISTS_SUBLINK":\n		return Val{type = "text", location = location}'),
    ("an array's element type is lost", "analyze.odin", 'v = Val{type = e, nullable = true, elem_nullable = true, location = location}', 'v = Val{type = v.type, nullable = true, elem_nullable = true, location = location}'),
    ("an array element is never NULL", "analyze.odin", 'v = Val{type = e, nullable = true, elem_nullable = true, location = location}', 'v = Val{type = e, nullable = false, elem_nullable = true, location = location}'),
    ("a window's lag is never NULL", "resolve.odin", "if is_window || fn.kind == 'w' || fn.kind == 'a' do return true", "if is_window || fn.kind == 'w' || fn.kind == 'a' do return false"),
    ("a user function is never NULL", "resolve.odin", "if fn.user do return true", "if fn.user do return false"),
    ("select * forgets merged USING columns", "analyze.odin", "if !merged[c.name] do append(&joined.cols, c)\n	}\n	for c in right.cols {\n		if !merged[c.name] do append(&joined.cols, c)", "append(&joined.cols, c)\n	}\n	for c in right.cols {\n		append(&joined.cols, c)"),
]

def compare(infer_dir, mode_args):
    return subprocess.run(["python3", str(here / "compare.py"), url] + mode_args, capture_output=True, text=True, env={"PATH": subprocess.os.environ["PATH"], "SLOPPY_INFER": str(infer_dir)}).stdout

def score(out):
    bad = {}
    for line in out.split("\n"):
        m = re.match(r"(UNSOUND_NULL|UNSOUND_ROWS|wrong_types|wrong_names|wrong_params|false_accept|refused|CRASH)\s+(\d+)", line)
        if m: bad[m.group(1)] = int(m.group(2))
    return bad

if work.exists(): shutil.rmtree(work)
(work / "compiler").mkdir(parents=True)
shutil.copytree(root / "compiler/sql", work / "compiler/sql", ignore=shutil.ignore_patterns("results", "build"))
copy = work / "compiler/sql/real_server"
source = work / "compiler/sql"

def build():
    return subprocess.run(["odin", "build", ".", "-out:build/infer", "-debug"], cwd=copy, capture_output=True, text=True)

modes = [["shop"], ["dba", str(root.parent / "dbui/src/dba/sql"), str(root.parent / "postgres_dba/sql")]]
if sqlc: modes.append(["sqlc", sqlc])

def run_modes():
    total = {}
    for mode in modes:
        out = subprocess.run(["python3", str(copy / "compare.py"), url] + mode, capture_output=True, text=True).stdout
        for k, v in score(out).items(): total[k] = total.get(k, 0) + v
    return total

assert build().returncode == 0
baseline = run_modes()
print("baseline:", baseline)
caught = 0
for name, file, old, new in BUGS:
    path = source / file
    original = path.read_text()
    if old not in original:
        print(f"STALE     {name}")
        continue
    path.write_text(original.replace(old, new, 1))
    built = build()
    if built.returncode != 0:
        print(f"NO BUILD  {name}: {built.stdout[:200]}{built.stderr[:200]}")
        path.write_text(original)
        continue
    now = run_modes()
    diff = {k: now.get(k, 0) - baseline.get(k, 0) for k in set(now) | set(baseline) if now.get(k, 0) != baseline.get(k, 0)}
    if diff:
        caught += 1
        print(f"caught    {name}: {diff}")
    else:
        print(f"MISSED    {name}")
    path.write_text(original)
print(f"{caught} of {len(BUGS)} caught")
