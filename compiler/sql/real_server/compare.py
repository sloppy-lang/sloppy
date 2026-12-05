#!/usr/bin/env python3
"""Grades the analyzer against a real server. For every query it compares what the analyzer claims with what
PostgreSQL's Describe reports, then runs the query on empty and seeded tables, looking for a NULL or a row
count the analyzer ruled out.

  compare.py URL shop [--show CLASS]       the hand-written corpus in corpus/shop
  compare.py URL dba DIR...                real catalog queries, one per file
  compare.py URL sqlc DIR                  sqlc's end-to-end test cases, which nobody wrote for this

URL is a throwaway server: this creates and drops databases on it, and runs whatever the corpus says.
"""
import collections, hashlib, json, os, pathlib, re, subprocess, sys, tempfile

HERE = pathlib.Path(__file__).parent
INFER, ORACLE = HERE / "build/infer", HERE / "build/oracle"
url = sys.argv[1]

def db_url(name):
    return re.sub(r"/[^/]*$", "/" + name, url)

def psql(database_url, sql):
    return subprocess.run(["psql", database_url, "-X", "-q", "-v", "ON_ERROR_STOP=0", "-f", "-"], input=sql, capture_output=True, text=True)

def split_statements(text):
    """Splits on top-level semicolons, respecting strings, comments and dollar quotes."""
    out, start, i, n = [], 0, 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("--", i):
            i = text.find("\n", i)
            if i < 0: break
        elif text.startswith("/*", i):
            i = text.find("*/", i)
            if i < 0: break
            i += 2
            continue
        elif c == "'":
            i += 1
            while i < n:
                if text[i] == "'":
                    if text.startswith("''", i): i += 2; continue
                    break
                i += 1
        elif c == '"':
            i = text.find('"', i + 1)
            if i < 0: break
        elif c == "$":
            m = re.match(r"\$[A-Za-z_]*\$", text[i:])
            if m:
                close = text.find(m.group(0), i + len(m.group(0)))
                if close < 0: break
                i = close + len(m.group(0))
                continue
        elif c == ";":
            out.append(text[start:i])
            start = i + 1
        i += 1
    if text[start:].strip(): out.append(text[start:])
    return [s for s in out if strip_comments(s).strip()]

def strip_comments(s):
    return re.sub(r"/\*.*?\*/", "", re.sub(r"--[^\n]*", "", s), flags=re.S)

def run_tool(cmd, queries, extra=None):
    data = "\0".join(queries).encode()
    return subprocess.run(cmd, input=data, capture_output=True)

def analyze(schema_files, queries):
    if not queries: return []
    r = run_tool([str(INFER)] + [str(p) for p in schema_files], queries)
    if r.returncode != 0:
        return [{"crash": r.returncode, "stderr": r.stderr.decode(errors="replace")[-400:]} for _ in queries]
    lines = r.stdout.decode(errors="replace").splitlines()
    while len(lines) < len(queries): lines.append('{"crash":1}')
    return [json.loads(l) for l in lines[:len(queries)]]

def oracle(database_url, queries):
    if not queries: return []
    r = run_tool([str(ORACLE), database_url], queries)
    lines = r.stdout.decode(errors="replace").splitlines()
    out = []
    for i in range(len(queries)):
        try: out.append(json.loads(lines[i]))
        except Exception: out.append({"error": "oracle failed", "sqlstate": "oracle"})
    return out

def seed_generically(database_url):
    """Fills every table in a schema nobody wrote for this: one row of NULLs wherever they're allowed, and two full ones."""
    cols = subprocess.run(["psql", database_url, "-X", "-A", "-t", "-F", "\t", "-c", """
        select c.relname, n.nspname, a.attname, format_type(a.atttypid, a.atttypmod), t.typtype, a.attnotnull,
               a.atthasdef or a.attidentity <> '', a.attgenerated <> '', t.typname,
               (select e.enumlabel from pg_enum e where e.enumtypid = t.oid order by e.enumsortorder limit 1)
        from pg_attribute a join pg_class c on c.oid = a.attrelid join pg_namespace n on n.oid = c.relnamespace
        join pg_type t on t.oid = a.atttypid
        where c.relkind = 'r' and n.nspname not in ('pg_catalog', 'information_schema') and a.attnum > 0 and not a.attisdropped
        order by n.nspname, c.relname, a.attnum"""], capture_output=True, text=True).stdout
    tables = collections.defaultdict(list)
    for line in cols.split("\n"):
        f = line.split("\t")
        if len(f) >= 10: tables[(f[1], f[0])].append(f)
    def value(f, row):
        kind, typ, label = f[4], f[8], f[9]
        if kind == "e": return f"'{label}'"
        n = row + 1
        if typ in ("int2", "int4", "int8", "numeric", "float4", "float8", "oid"): return str(n)
        if typ == "bool": return "true"
        if typ == "uuid": return f"'00000000-0000-0000-0000-00000000000{n}'"
        if typ in ("timestamp", "timestamptz"): return f"'2026-01-0{n}'"
        if typ == "date": return f"'2026-01-0{n}'"
        if typ in ("json", "jsonb"): return "'{\"a\":1}'"
        if typ == "bytea": return "'\\x00'"
        if typ.startswith("_"): return "'{}'"
        if typ in ("inet", "cidr"): return f"'127.0.0.{n}'"
        return f"'v{n}'"
    statements = []
    for (schema, table), fields in tables.items():
        name = f'"{schema}"."{table}"'
        for row in range(3):
            names, values = [], []
            for f in fields:
                if f[7] == "t": continue
                notnull, hasdef = f[5] == "t", f[6] == "t"
                if row == 0 and not notnull:
                    names.append(f'"{f[2]}"'); values.append("null"); continue
                if row == 0 and hasdef: continue
                names.append(f'"{f[2]}"'); values.append(value(f, row))
            statements.append(f"insert into {name} ({', '.join(names)}) overriding system value values ({', '.join(values)});")
    # Twice, since a foreign key's target may come later in the list.
    psql(database_url, "\n".join(statements) * 2)

def grade(queries, claims, describes, runs, tally, examples, name=""):
    """`runs` is a list of oracle results per data set; `describes` is the first of them."""
    for i, q in enumerate(queries):
        claim, real = claims[i], describes[i]
        def note(cls, detail=""):
            tally[cls] += 1
            examples[cls].append((name, q.strip(), detail))
        if "crash" in claim:
            note("CRASH", str(claim)); continue
        refused = bool(claim.get("errors"))
        server_refused = "error" in real
        tally["queries"] += 1
        if refused and server_refused: note("both_refuse", claim["errors"][0]["message"] + " || " + real["error"].strip()); continue
        if server_refused: note("false_accept", real["error"].strip()); continue
        if refused:
            m = claim["errors"][0]["message"]
            if "has no default, so this insert" in m: note("refused_on_purpose", m)
            else: note("refused", m)
            continue
        if claim.get("kind") == "Utility": note("utility"); continue
        note("agree_accept")
        columns, want = claim["columns"], real["columns"]
        if [c["name"] for c in columns] != [c["name"] for c in want]:
            note("wrong_names", f"{[c['name'] for c in columns]} vs {[c['name'] for c in want]}")
        elif [c["base"] for c in columns] != [c["type"] for c in want]:
            diff = [(c["name"], c["base"], w["type"]) for c, w in zip(columns, want) if c["base"] != w["type"]]
            note("wrong_types", str(diff))
        got_params = [p["base"] for p in claim["params"]]
        if got_params != real["params"]:
            note("wrong_params", f"{got_params} vs {real['params']}")
        # What actually came back.
        ran = False
        for run in runs:
            r = run[i]
            if not r.get("ran"): continue
            ran = True
            for c, saw in zip(columns, r.get("saw_null", [])):
                if saw and not c["nullable"]:
                    note("UNSOUND_NULL", f"{c['name']} claimed NOT NULL")
            card = claim["cardinality"]
            if r["max_rows"] > 1 and card in ("Optional", "One"):
                note("UNSOUND_ROWS", f"claimed {card}, got {r['max_rows']} rows")
            if r["min_rows"] == 0 and card == "One" and claim["kind"] == "Select":
                note("UNSOUND_ROWS", f"claimed One, got no rows")
        tally["ran" if ran else "never_ran"] += 1
        # A claim is only tested against rows that exist.
        if any(run[i].get("max_rows", 0) > 0 for run in runs): tally["returned_rows"] += 1
        elif columns: tally["never_returned_rows"] += 1
        for c in columns:
            tally["columns"] += 1
            tally["nullable_columns" if c["nullable"] else "not_null_columns"] += 1
        if ran:
            for c, flags in zip(columns, zip(*[run[i].get("saw_null", [False] * len(columns)) for run in runs if run[i].get("ran")])):
                if c["nullable"] and not any(flags): tally["nullable_never_seen"] += 1
        tally["card_" + claim["cardinality"]] += 1

def fresh_db(name):
    psql(url, f'drop database if exists "{name}"; create database "{name}";')
    return db_url(name)

def report(tally, examples, show):
    keys = ["queries", "agree_accept", "both_refuse", "refused", "refused_on_purpose", "false_accept", "wrong_names", "wrong_types", "wrong_params", "UNSOUND_NULL", "UNSOUND_ROWS", "CRASH", "ran", "never_ran", "returned_rows", "never_returned_rows", "columns", "not_null_columns", "nullable_columns", "nullable_never_seen", "card_Many", "card_Optional", "card_One", "card_Count", "utility", "schemas", "schemas_skipped"]
    for k in keys:
        if tally[k]: print(f"{k:22}{tally[k]}")
    for cls in show:
        print(f"\n--- {cls} ({len(examples[cls])})")
        for name, q, detail in examples[cls][:int(os.environ.get("LIMIT", "40"))]:
            print(f"[{name}] {' '.join(q.split())[:170]}\n     {' '.join(detail.split())[:230]}")

def run_shop(show):
    d = HERE / "corpus/shop"
    queries = split_statements((d / "query.sql").read_text())
    tally, examples = collections.Counter(), collections.defaultdict(list)
    # Separate databases: a rolled-back insert still moves a sequence, which would shift every seeded ID.
    empty_db, seeded_db = fresh_db("shop_empty"), fresh_db("shop_seeded")
    for db in (empty_db, seeded_db):
        r = psql(db, (d / "schema.sql").read_text())
        if "ERROR" in r.stderr: sys.exit("the shop schema failed:\n" + r.stderr)
    r = psql(seeded_db, (d / "seed.sql").read_text())
    if "ERROR" in r.stderr: sys.exit("the shop seed failed:\n" + r.stderr)
    claims = analyze([d / "schema.sql"], queries)
    empty = oracle(empty_db, queries)
    seeded = oracle(seeded_db, queries)
    grade(queries, claims, empty, [empty, seeded], tally, examples, "shop")
    report(tally, examples, show)

def run_dba(dirs, show):
    queries = []
    for d in dirs:
        for p in sorted(pathlib.Path(d).glob("*.sql")):
            text = p.read_text(errors="replace")
            # Skip psql scripts: meta-commands aren't SQL.
            kept = [line for line in text.split("\n") if not line.lstrip().startswith("\\")]
            queries += [s for s in split_statements("\n".join(kept)) if not re.search(r":['\"]?[a-zA-Z_]+['\"]?\b(?!:)", re.sub(r"::|'[^']*'", "", s))]
    tally, examples = collections.Counter(), collections.defaultdict(list)
    db = fresh_db("dba")
    claims = analyze([], queries)
    real = oracle(db, queries)
    grade(queries, claims, real, [real], tally, examples, "dba")
    report(tally, examples, show)

SQLC_ARG = re.compile(r"sqlc\.(arg|narg)\(\s*'?\"?([A-Za-z_0-9]+)'?\"?\s*\)|(?<![:\w@])@([A-Za-z_][A-Za-z_0-9]*)")

def number_sqlc_args(q):
    """sqlc's named arguments become $n, starting after any it already numbers."""
    used = [int(n) for n in re.findall(r"\$(\d+)", q)]
    next_n = [max(used, default=0)]
    names = {}
    def sub(m):
        name = m.group(2) or m.group(3)
        if name not in names:
            next_n[0] += 1
            names[name] = next_n[0]
        return f"${names[name]}"
    return SQLC_ARG.sub(sub, q)

def run_sqlc(root, show):
    tally, examples = collections.Counter(), collections.defaultdict(list)
    seen = set()
    cases = sorted(p.parent for p in pathlib.Path(root).rglob("query.sql") if "postgresql" in str(p))
    for n, case in enumerate(cases):
        schema = case / "schema.sql"
        if not schema.exists():
            tally["schemas_skipped"] += 1
            continue
        schema_text, query_text = schema.read_text(errors="replace"), (case / "query.sql").read_text(errors="replace")
        # The same case is repeated for each driver, so count it once.
        digest = hashlib.sha1((schema_text + "\0" + query_text).encode()).hexdigest()
        if digest in seen: continue
        seen.add(digest)
        # Cases that depend on an extension, or sqlc's own macros, say nothing about this.
        queries = []
        for q in split_statements(query_text):
            if "sqlc.embed" in q or "sqlc.slice" in q: continue
            queries.append(number_sqlc_args(q))
        if not queries: continue
        tally["schemas"] += 1
        empty_db, seeded_db = fresh_db("sqlc_empty"), fresh_db("sqlc_seeded")
        psql(empty_db, schema_text)
        psql(seeded_db, schema_text)
        seed_generically(seeded_db)
        claims = analyze([schema], queries)
        empty = oracle(empty_db, queries)
        seeded = oracle(seeded_db, queries)
        grade(queries, claims, empty, [empty, seeded], tally, examples, str(case.relative_to(root)).replace("/postgresql", ""))
        if n % 100 == 0: print(f"... {n}/{len(cases)}", file=sys.stderr)
    report(tally, examples, show)

args = sys.argv[2:]
show = []
if "--show" in args:
    i = args.index("--show")
    show = args[i + 1].split(",")
    args = args[:i]
mode = args[0]
if mode == "shop": run_shop(show)
elif mode == "dba": run_dba(args[1:], show)
elif mode == "sqlc": run_sqlc(args[1], show)
