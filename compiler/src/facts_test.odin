package sloppy

import "core:strings"
import "core:testing"

@(test)
sql_facts_are_scoped_to_one_declaring_package :: proc(t: ^testing.T) {
	dir := "build/sql_facts"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", `import archive
schema {
  create table people (id bigint, org integer, primary key (org, id));
  create table post (tenant integer, author bigint, foreign key (tenant, author) references people);
}
schema "changes"
type PersonId(int)
column people.id: PersonId
fn main() { print(archive.label()) }
`},
		{"changes/001.sql", "alter table post add column title text;"},
		{"changes/002.sql", "alter table post alter column title type character varying(60);"},
		{"archive/data.slop", `schema sqlite {
  create table "Old.Post" ("PostId" integer primary key, missing integer references gone);
  create view pending as select id from gone;
}
pub fn label(): string { return "archive" }
`},
		{"multi/data.slop", "schema Shop {}\nschema Session sqlite {}\n"},
	})
	before, c1 := sloppy_in(dir, "emit-c", ".")
	code, pg := sloppy_in(dir, "facts", "sql", ".")
	testing.expectf(t, code == 0 && strings.has_prefix(pg, "facts\tsql\t1\t.\tDb\tpostgres\n"), "%s", pg)
	for line in ([]string{
		"column\t1\t1\tid\tid\tbigint\tint8\t1\t0\t0\tPersonId\n",
		"column\t2\t2\tauthor\tauthor\tbigint\tint8\t0\t0\t0\tPersonId\n",
		"column\t2\t3\ttitle\ttitle\tcharacter varying(60)\tvarchar\t",
		"part\t1\t1\torg\npart\t1\t2\tid\n",
		"pair\t2\t1\ttenant\torg\npair\t2\t2\tauthor\tid\nend\t2\t2\n",
	}) {
		testing.expectf(t, strings.contains(pg, line), "missing %q in:\n%s", line, pg)
	}
	_, again := sloppy_in(dir, "facts", "sql", ".", "Db")
	testing.expect(t, again == pg)
	after, c2 := sloppy_in(dir, "emit-c", ".")
	testing.expectf(t, before == 0 && after == 0 && c1 == c2, "ordinary C changed or failed: %d, %d", before, after)
	archive_code, archive := sloppy_in(dir, "facts", "sql", "archive")
	testing.expectf(t, archive_code == 0 && strings.contains(archive, "archive\tDb\tsqlite\nrelation\t1\tmain\tOld.Post\tpublic\told.post\ttable\tknown\n") &&
	                   strings.contains(archive, "pending\tview\tunknown\n") && strings.contains(archive, "PostId\tpostid\tINTEGER\tint8") &&
	                   strings.contains(archive, "public.gone\tunresolved\npair\t2\t1\tmissing\t\nend\t2\t2\n"), "%s", archive)
	for args in ([][]string{{"facts", "sql", "multi"}, {"facts", "sql", "multi", "Missing"}}) {
		status, message := sloppy_in(dir, ..args)
		testing.expectf(t, status == 2 && strings.contains(message, "Session, Shop") && !strings.contains(message, "facts\t"), "%s", message)
	}
	status, empty := sloppy_in(dir, "facts", "sql", "multi", "Shop")
	testing.expectf(t, status == 0 && empty == "facts\tsql\t1\tmulti\tShop\tpostgres\nend\t0\t0\n", "%s", empty)
}
