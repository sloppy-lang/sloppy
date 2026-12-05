#!/usr/bin/env python3
"""Grades the analyzer against real SQLite, by running every query on empty and seeded tables.

SQLite has no Describe, so what's compared is what actually comes back. Each value's storage class has to be readable as the
claimed type, a claimed NOT NULL can't be NULL, and row counts have to fit. A pass only means nothing here disagreed.

  compare_sqlite.py shop [--show CLASS]     the hand-written corpus in corpus/sqlite
  compare_sqlite.py sqlc DIR                sqlc's SQLite test cases, which nobody wrote for this

Uses the system's SQLite through Python, which isn't the copy linked into the compiler.
"""
import collections, hashlib, json, os, pathlib, re, sqlite3, subprocess, sys, tempfile

HERE = pathlib.Path(__file__).parent
INFER = HERE / "build/infer"

def split_statements(text):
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
        elif c in "'\"":
            i += 1
            while i < n and text[i] != c: i += 1
        elif c == ";":
            out.append(text[start:i])
            start = i + 1
        i += 1
    if text[start:].strip(): out.append(text[start:])
    return [s for s in out if re.sub(r"--[^\n]*", "", s).strip()]

def connect(schema_text):
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.execute("pragma foreign_keys = on")
    db.executescript(schema_text)
    return db

def analyze(schema, queries):
    if not queries: return []
    r = subprocess.run([str(INFER), "--sqlite", str(schema)], input="\0".join(queries).encode(), capture_output=True)
    if r.returncode != 0:
        return [{"crash": r.returncode, "stderr": r.stderr.decode(errors="replace")[-400:]} for _ in queries]
    lines = r.stdout.decode(errors="replace").splitlines()
    while len(lines) < len(queries): lines.append('{"crash":1}')
    return [json.loads(l) for l in lines[:len(queries)]]

def to_engine(q):
    return re.sub(r"\$(\d+)", r"?\1", q)

SAMPLES = {"int8": [1, 2, 0], "float8": [1.5, 0.0, 100.0], "text": ["a", "ada@x", "%", "[1,2]"], "bool": [1, 0, 1], "bytea": [b"\x01", b"", b"\xff"]}

def sample(params, which):
    out = []
    for p in params:
        out.append(None if p["nullable"] and which == 2 else SAMPLES.get(p["base"], SAMPLES["text"])[which % 3])
    return out

def readable(value, base):
    """Whether the generated decoder would take this value."""
    if value is None: return True
    if base == "int8": return isinstance(value, int)
    if base == "float8": return isinstance(value, (int, float))
    if base == "bool": return isinstance(value, int)
    if base == "bytea": return isinstance(value, bytes)
    return True # anything can be read as text

def run(db, query, params, column_count):
    """Rows, inside a savepoint that's undone."""
    db.execute("savepoint oracle")
    try:
        cur = db.execute(query, params)
        rows = cur.fetchall() if cur.description else []
        real_columns = len(cur.description) if cur.description else 0
        return {"rows": rows, "columns": real_columns, "ran": True}
    except sqlite3.Error as e:
        return {"error": str(e), "ran": False}
    finally:
        db.execute("rollback to oracle")
        db.execute("release oracle")

def seed_generically(db):
    """One row of NULLs wherever they're allowed, then two full ones, for schemas nobody wrote for this."""
    db.execute("pragma foreign_keys = off")
    tables = [r[0] for r in db.execute("select name from pragma_table_list where schema = 'main' and type = 'table' and name not like 'sqlite_%'")]
    for table in tables:
        cols = db.execute(f"select name, type, \"notnull\", dflt_value, pk, hidden from pragma_table_xinfo('{table}')").fetchall()
        for row in range(3):
            names, values = [], []
            for name, typ, notnull, default, pk, hidden in cols:
                if hidden in (1, 2, 3): continue
                if row == 0 and not notnull and not pk:
                    names.append(f'"{name}"'); values.append(None); continue
                upper = typ.upper()
                if "INT" in upper or "BOOL" in upper: v = row + 1
                elif any(x in upper for x in ("REAL", "FLOA", "DOUB", "NUMERIC", "DECIMAL")): v = row + 0.5
                elif "BLOB" in upper: v = bytes([row])
                else: v = f"v{row}"
                names.append(f'"{name}"'); values.append(v)
            try:
                if names: db.execute(f"insert into \"{table}\" ({', '.join(names)}) values ({', '.join('?' * len(values))})", values)
            except sqlite3.Error:
                pass
    db.execute("pragma foreign_keys = on")

def grade(name, schema_path, schema_text, seed, queries, tally, examples):
    claims = analyze(schema_path, queries)
    empty, seeded = connect(schema_text), connect(schema_text)
    if seed is None:
        seed_generically(seeded)
    else:
        seeded.executescript(seed)
    for i, q in enumerate(queries):
        claim = claims[i]
        def note(cls, detail=""):
            tally[cls] += 1
            examples[cls].append((name, q.strip(), detail))
        if "crash" in claim:
            note("CRASH", str(claim)); continue
        tally["queries"] += 1
        text = to_engine(q)
        refused = bool(claim.get("errors"))
        try:
            empty.execute("explain " + text, [None] * 64 if False else [])
            prepared = True
        except sqlite3.ProgrammingError:
            prepared = True # it wanted parameters, so it parsed
        except sqlite3.Error as e:
            prepared = False
            why = str(e)
        if refused and not prepared: note("both_refuse", claim["errors"][0]["message"] + " || " + why); continue
        if not prepared: note("false_accept", why); continue
        if refused:
            message = claim["errors"][0]["message"]
            note("refused_on_purpose" if "has no default, so this insert" in message or "`on conflict`" in message else "refused", message + " :: " + claim["errors"][0]["help"])
            continue
        if claim.get("kind") == "Utility": note("utility"); continue
        note("agree_accept")
        columns, params = claim["columns"], claim["params"]
        ran = False
        saw_null = [False] * len(columns)
        got_rows = False
        for db in (empty, seeded):
            for which in range(3 if params else 1):
                r = run(db, text, sample(params, which), len(columns))
                if not r["ran"]:
                    note("run_errors", r["error"])
                    # A constraint it broke has to be in the statement's error type, or a program can't handle it by name.
                    for words, kind in (("UNIQUE constraint", "Unique"), ("FOREIGN KEY constraint", "Foreign_Key"), ("CHECK constraint", "Check"), ("NOT NULL constraint", "Not_Null")):
                        if words in r["error"] and not any(v.startswith(kind + ":") for v in claim.get("violations") or []):
                            note("missing_violation", f"{r['error']}, claimed {claim.get('violations')}")
                    continue
                ran = True
                if r["columns"] != len(columns):
                    note("wrong_columns", f"claimed {len(columns)}, got {r['columns']}")
                    continue
                rows = r["rows"]
                if rows: got_rows = True
                card = claim["cardinality"]
                if len(rows) > 1 and card in ("Optional", "One"): note("UNSOUND_ROWS", f"claimed {card}, got {len(rows)} rows")
                if len(rows) == 0 and card == "One": note("UNSOUND_ROWS", "claimed One, got none")
                for row in rows:
                    for c, (column, value) in enumerate(zip(columns, row)):
                        if value is None:
                            saw_null[c] = True
                            if not column["nullable"]: note("UNSOUND_NULL", f"{column['name']} claimed NOT NULL")
                        elif not readable(value, column["base"]):
                            note("wrong_types", f"{column['name']} claimed {column['base']}, got {type(value).__name__} {value!r}"[:160])
        tally["ran" if ran else "never_ran"] += 1
        if got_rows: tally["returned_rows"] += 1
        elif columns: tally["never_returned_rows"] += 1
        for c, column in enumerate(columns):
            tally["columns"] += 1
            tally["nullable_columns" if column["nullable"] else "not_null_columns"] += 1
            if column["nullable"] and ran and not saw_null[c]: tally["nullable_never_seen"] += 1
        tally["card_" + claim["cardinality"]] += 1

def report(tally, examples, show):
    keys = ["queries", "agree_accept", "both_refuse", "refused", "refused_on_purpose", "false_accept", "wrong_columns", "wrong_types", "missing_violation", "UNSOUND_NULL", "UNSOUND_ROWS", "CRASH", "ran", "never_ran", "run_errors", "returned_rows", "never_returned_rows", "columns", "not_null_columns", "nullable_columns", "nullable_never_seen", "card_Many", "card_Optional", "card_One", "card_Count", "utility", "schemas"]
    for k in keys:
        if tally[k]: print(f"{k:22}{tally[k]}")
    for cls in show:
        print(f"\n--- {cls} ({len(examples[cls])})")
        seen = set()
        for name, q, detail in examples[cls]:
            key = (q, detail)
            if key in seen: continue
            seen.add(key)
            if len(seen) > int(os.environ.get("LIMIT", "60")): break
            print(f"[{name}] {' '.join(q.split())[:170]}\n     {' '.join(detail.split())[:230]}")

SQLC_ARG = re.compile(r"sqlc\.(arg|narg)\(\s*'?\"?([A-Za-z_0-9]+)'?\"?\s*\)|(?<![:\w@$])[@:$]([A-Za-z_][A-Za-z_0-9]*)")

def number_sqlc_args(q):
    """sqlc's `?`, `?1` and named arguments, as the `$n` the analyzer takes."""
    q = re.sub(r"/\*.*?\*/", "", re.sub(r"--[^\n]*", "", q), flags=re.S)
    q = re.sub(r"\?(\d+)", r"$\1", q)
    used = [int(n) for n in re.findall(r"\$(\d+)", q)]
    next_n = [max(used, default=0)]
    def plain(_):
        next_n[0] += 1
        return f"${next_n[0]}"
    out, i = [], 0
    for part in re.split(r"('(?:[^']|'')*')", q):
        out.append(part if part.startswith("'") else re.sub(r"\?", plain, part))
    q = "".join(out)
    names = {}
    def named(m):
        name = m.group(2) or m.group(3)
        if name not in names:
            next_n[0] += 1
            names[name] = next_n[0]
        return f"${names[name]}"
    return SQLC_ARG.sub(named, q)

def run_sqlc(root, show):
    tally, examples = collections.Counter(), collections.defaultdict(list)
    seen = set()
    cases = sorted(p.parent for p in pathlib.Path(root).rglob("query.sql") if "sqlite" in str(p))
    for case in cases:
        schema = case / "schema.sql"
        if not schema.exists():
            continue
        schema_text, query_text = schema.read_text(errors="replace"), (case / "query.sql").read_text(errors="replace")
        digest = hashlib.sha1((schema_text + "\0" + query_text).encode()).hexdigest()
        if digest in seen: continue
        seen.add(digest)
        queries = [number_sqlc_args(q) for q in split_statements(query_text) if "sqlc.embed" not in q and "sqlc.slice" not in q]
        if not queries: continue
        try:
            connect(schema_text)
        except sqlite3.Error as e:
            tally["schemas_refused"] += 1
            continue
        tally["schemas"] += 1
        grade(str(case.relative_to(root)), schema, schema_text, None, queries, tally, examples)
    report(tally, examples, show)

def run_shop(show):
    d = HERE / "corpus/sqlite"
    tally, examples = collections.Counter(), collections.defaultdict(list)
    grade("shop", d / "schema.sql", (d / "schema.sql").read_text(), (d / "seed.sql").read_text(), split_statements((d / "query.sql").read_text()), tally, examples)
    report(tally, examples, show)

args = sys.argv[1:]
show = []
if "--show" in args:
    i = args.index("--show")
    show = args[i + 1].split(",")
    args = args[:i]
if args[0] == "shop": run_shop(show)
elif args[0] == "sqlc": run_sqlc(args[1], show)
