#!/usr/bin/env python3
"""Dumps what the analyzer needs to know about built-in PostgreSQL from a real server, so nobody has to
curate a list of functions by hand. Usage: gen_catalog.py 'postgres://...' > compiler/sql/pg17_catalog.txt

One tab-separated row per line, starting with what kind of row it is:
  T name category preferred element kind base          a type; `element` is an array's, `base` a domain's
  F name args ret retset strict kind variadic outnames outtypes defaults argnames
  O name left right result strict
  C from to context                                    a cast: i(mplicit), a(ssignment) or e(xplicit)
  R schema relation kind
  A schema relation column type notnull                a column of a system catalog or view
"""
import subprocess, sys

url = sys.argv[1]

def rows(sql):
    out = subprocess.run(["psql", url, "-X", "-A", "-t", "-F", "\t", "-c", sql],
                         check=True, capture_output=True, text=True).stdout
    return [line for line in out.split("\n") if line]

QUERIES = [
    ("T", """
      select t.typname, t.typcategory, t.typispreferred::int,
             coalesce(e.typname, '-'), t.typtype, coalesce(b.typname, '-')
      from pg_type t
      left join pg_type e on e.oid = t.typelem and t.typcategory = 'A'
      left join pg_type b on b.oid = t.typbasetype
      where t.typnamespace in ('pg_catalog'::regnamespace, 'information_schema'::regnamespace)
        and t.typtype <> 'c' or t.typname = 'record'
      order by 1"""),
    # Only what can be called. `prorettype` of a procedure is void, and internal support functions take `internal`.
    ("F", """
      select p.proname,
             coalesce((select string_agg(t.typname, ',' order by a.ord)
                       from unnest(p.proargtypes::oid[]) with ordinality a(oid, ord)
                       join pg_type t on t.oid = a.oid), ''),
             r.typname, p.proretset::int, p.proisstrict::int, p.prokind, (p.provariadic <> 0)::int,
             coalesce((select string_agg(n, ',' order by o)
                       from unnest(p.proargmodes, p.proargnames) with ordinality m(mode, n, o)
                       where mode in ('o', 't', 'b')), ''),
             coalesce((select string_agg(t.typname, ',' order by o)
                       from unnest(p.proargmodes, p.proallargtypes) with ordinality m(mode, ty, o)
                       join pg_type t on t.oid = m.ty
                       where mode in ('o', 't', 'b')), ''),
             p.pronargdefaults,
             coalesce((select string_agg(n, ',' order by o)
                       from unnest(coalesce(p.proargmodes, array_fill('i'::"char", array[coalesce(array_length(p.proargnames, 1), 0)])), p.proargnames) with ordinality m(mode, n, o)
                       where mode in ('i', 'b', 'v')), '')
      from pg_proc p
      join pg_type r on r.oid = p.prorettype
      where p.pronamespace in ('pg_catalog'::regnamespace, 'information_schema'::regnamespace)
        and not ('internal'::regtype = any (p.proargtypes::oid[]))
        and r.typname <> 'internal'
      order by 1, 2"""),
    ("O", """
      select o.oprname, coalesce(l.typname, '-'), r.typname, t.typname, p.proisstrict::int
      from pg_operator o
      left join pg_type l on l.oid = o.oprleft
      join pg_type r on r.oid = o.oprright
      join pg_type t on t.oid = o.oprresult
      join pg_proc p on p.oid = o.oprcode
      order by 1, 2, 3"""),
    ("C", """
      select s.typname, t.typname, c.castcontext
      from pg_cast c
      join pg_type s on s.oid = c.castsource
      join pg_type t on t.oid = c.casttarget
      order by 1, 2"""),
    ("R", """
      select n.nspname, c.relname, c.relkind
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
      where n.nspname in ('pg_catalog', 'information_schema') and c.relkind in ('r', 'v', 'm')
      order by 1, 2"""),
    ("A", """
      select n.nspname, c.relname, a.attname, t.typname, (a.attnotnull and c.relkind = 'r')::int
      from pg_attribute a
      join pg_class c on c.oid = a.attrelid
      join pg_namespace n on n.oid = c.relnamespace
      join pg_type t on t.oid = a.atttypid
      where n.nspname in ('pg_catalog', 'information_schema') and c.relkind in ('r', 'v', 'm')
        and a.attnum > 0 and not a.attisdropped
      order by 1, 2, a.attnum"""),
]

for tag, sql in QUERIES:
    for row in rows(sql):
        print(f"{tag}\t{row}")
