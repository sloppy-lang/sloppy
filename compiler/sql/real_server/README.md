# Checking the SQL analyzer against real servers

These scripts check what the analyzer in `compiler/sql/` says about a query against what a real database does with it.

- **PostgreSQL:** `compare.py` compares each query's columns and parameters with what a PostgreSQL 17 server's Describe reports. Then it runs the query on empty and seeded tables, looking for a NULL or a row count the analyzer ruled out.
- **SQLite:** `compare_sqlite.py` runs each query on empty and seeded tables with a few sample parameters. Each value that comes back has to be readable as the claimed type, a claimed NOT NULL can't be NULL, the row count has to fit, and any constraint a statement breaks has to be in its error type.
- **Injected bugs:** `mutate.py` and `mutate_sqlite.py` put bugs into a copy of the analyzer, such as a left join not making the far side nullable, and check that the comparison notices each one.

None of this is part of `test.sh`.

## Files

| File | What it does |
|---|---|
| `gen_catalog.py` | Regenerates PostgreSQL's catalog, `compiler/sql/pg17_catalog.txt`, from a real server |
| `gen_sqlite_catalog.py` | Writes SQLite's catalog, by hand, since SQLite's functions declare no types |
| `infer.odin` | Runs the analyzer on queries, for the comparison |
| `oracle.c` | Asks a real server about the same queries |
| `compare.py`, `compare_sqlite.py` | Compare the two |
| `mutate.py`, `mutate_sqlite.py` | Inject bugs into the analyzer |
| `corpus/shop/`, `corpus/sqlite/` | A schema, seed data meant to break wrong claims, and the queries |

## Run it

```sh
../deps.sh
docker run -d --rm --name sql-types -e POSTGRES_PASSWORD=sloppy -p 127.0.0.1:55517:5432 postgres:17-alpine
mkdir -p build
odin build . -out:build/infer -o:speed
clang -O1 oracle.c -lpq -o build/oracle

URL=postgres://postgres:sloppy@127.0.0.1:55517/postgres
python3 compare.py $URL shop
python3 compare.py $URL dba ../../../../dbui/src/dba/sql ../../../../postgres_dba/sql
git clone --depth 1 https://github.com/sqlc-dev/sqlc   # the corpus, in internal/endtoend/testdata
python3 compare.py $URL sqlc sqlc/internal/endtoend/testdata
python3 mutate.py $URL /some/scratch/dir

# SQLite needs no server.
python3 compare_sqlite.py shop
python3 compare_sqlite.py sqlc sqlc/internal/endtoend/testdata
python3 mutate_sqlite.py /some/scratch/dir sqlc/internal/endtoend/testdata
```

The comparison creates and drops databases, so point it only at a throwaway server.
