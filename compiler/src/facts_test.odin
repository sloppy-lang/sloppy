#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

@(test)
sql_facts_are_scoped_to_one_declaring_package :: proc(t: ^testing.T) {
	dir := "build/sql_facts"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\nname: \"shop\"\nexports: [\".\", \"archive\"]\n"},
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
		{"importer/main.slop", "import archive\nfn main() { print(archive.label()) }\n"},
	})
	// What a program is when it's built, before `facts` and after it: what it reads and writes of the project mustn't change what's built.
	before := built_program(t, dir)
	code, pg := sloppy_in(dir, "facts", "sql", ".")
	testing.expectf(t, code == 0 && strings.has_prefix(pg, "facts\tsql\t4\t.\tDb\tpostgres\t\t\tshop\nmigration\t1\t"), "%s", pg)
	for line in ([]string{
		"column\t1\t1\tid\tid\tbigint\tint8\tbigint\t1\t0\t\tPersonId\n",
		"column\t2\t2\tauthor\tauthor\tbigint\tint8\tbigint\t0\t0\t\tPersonId\n",
		"column\t2\t3\ttitle\ttitle\tcharacter varying(60)\tvarchar\tcharacter varying(60)\t",
		"part\t1\t1\torg\npart\t1\t2\tid\n",
		"pair\t2\t1\ttenant\torg\npair\t2\t2\tauthor\tid\nend\t2\t2\t3\t0\n",
	}) {
		testing.expectf(t, strings.contains(pg, line), "missing %q in:\n%s", line, pg)
	}
	_, again := sloppy_in(dir, "facts", "sql", ".", "Db")
	testing.expect(t, again == pg)
	after := built_program(t, dir)
	testing.expect(t, before.ok && after.ok && before.bytes == after.bytes, "the program built changed")
	archive_code, archive := sloppy_in(dir, "facts", "sql", "archive")
	testing.expectf(t, archive_code == 0 && strings.contains(archive, "archive\tDb\tsqlite\t\tarchive\tshop/archive\nmigration\t1\t") && strings.contains(archive, "relation\t1\tmain\tOld.Post\tpublic\told.post\ttable\tknown\t\n") &&
	                   strings.contains(archive, "pending\tview\tunknown\t\n") && strings.contains(archive, "PostId\tpostid\tINTEGER\tint8\t\t") &&
	                   strings.contains(archive, "public.gone\tunresolved\npair\t2\t1\tmissing\t\nend\t2\t2\t1\t0\n"), "%s", archive)
	imported, why := sloppy_in(dir, "facts", "sql", "importer")
	testing.expectf(t, imported == 2 && strings.contains(why, "declares no SQL schema"), "%s", why)
	for args in ([][]string{{"facts", "sql", "multi"}, {"facts", "sql", "multi", "Missing"}}) {
		status, message := sloppy_in(dir, ..args)
		testing.expectf(t, status == 2 && strings.contains(message, "Session, Shop") && !strings.contains(message, "facts\t"), "%s", message)
	}
	status, empty := sloppy_in(dir, "facts", "sql", "multi", "Shop")
	testing.expectf(t, status == 0 && empty == "facts\tsql\t4\tmulti\tShop\tpostgres\t\tmulti\t\nmigration\t1\tcbf29ce484222325\nend\t0\t0\t1\t0\n", "%s", empty)
}

@(test)
sql_facts_check_the_input_and_the_whole_file :: proc(t: ^testing.T) {
	dir :: "build/check_sql_facts"
	main :: "schema {\ncreate table logs (id int);\n}\nschema \"more.sql\"\n"
	more :: "alter table logs add column at timestamp\nwith time zone;\n"
	write_program(t, dir, {{"main.slop", main}, {"more.sql", more}})
	code, saved := sloppy_in(dir, "facts", "sql", ".")
	testing.expectf(t, code == 0, "%s", saved)
	check :: proc(t: ^testing.T, data: string, ok: bool) {
		testing.expect(t, os.write_entire_file(dir + "/saved.facts", data) == nil)
		status, text := sloppy_in(dir, "facts", "sql", "--check", "saved.facts", ".")
		if ok do testing.expectf(t, status == 0 && text == "", "%s", text)
		else do testing.expectf(t, status == 1 && strings.contains(text, "out of date"), "%s", text)
	}
	check(t, saved, true)
	check(t, saved[:len(saved) - 1], false)
	crlf :: proc(text: string) -> string {
		out, _ := strings.replace_all(text, "\n", "\r\n")
		return out
	}
	check(t, crlf(saved), true)
	testing.expect(t, os.write_entire_file(dir + "/main.slop", crlf(main)) == nil)
	testing.expect(t, os.write_entire_file(dir + "/more.sql", crlf(more)) == nil)
	check(t, saved, true)
	// Same tables and columns, but different scripts.
	testing.expect(t, os.write_entire_file(dir + "/more.sql", "-- changed\n" + more) == nil)
	check(t, saved, false)
	_, refreshed := sloppy_in(dir, "facts", "sql", ".")
	testing.expect(t, os.write_entire_file(dir + "/main.slop", "schema { create table logs (id int); }\nschema \"more.sql\"\n") == nil)
	check(t, refreshed, false)
	// Binding changes affect the output even when the migration ledger agrees.
	testing.expect(t, os.write_entire_file(dir + "/main.slop", main + "type LogId(int)\ncolumn logs.id: LogId\n") == nil)
	check(t, refreshed, false)
}

@(test)
sql_facts_distinguish_inheritance_from_partitioning :: proc(t: ^testing.T) {
	dir := "build/partition_facts"
	write_program(t, dir, {{"main.slop", `schema {
  create table base (id int primary key);
  create table derived (extra text) inherits (base);
  create table events (id serial, at timestamptz, note varchar(20), n int, amount decimal(10,2), ok bool,
    primary key (id, at)) partition by range (at);
  create table events_2026 partition of events default;
  create table modes (id bigint generated always as identity, ts timestamp(3), labels varchar(9)[]);
  alter table modes alter column id set generated by default;
}`}})
	code, facts := sloppy_in(dir, "facts", "sql", ".")
	testing.expectf(t, code == 0 && !strings.contains(facts, "\nkey\t2\t"), "%s", facts)
	for expected in ([]string{
		"derived\tpublic\tderived\ttable\tknown\t\n", "events_2026\ttable\tknown\t3\n",
		"primary\tbase_pkey\t0\tonly\n", "primary\tevents_pkey\t0\tall\n", "primary\tevents_2026_pkey\t0\tall\n",
		"serial\tint4\tinteger\t", "timestamptz\ttimestamptz\ttimestamp with time zone\t",
		"varchar(20)\tvarchar\tcharacter varying(20)\t", "\tn\tint\tint4\tinteger\t",
		"decimal(10,2)\tnumeric\tnumeric(10,2)\t", "bool\tbool\tboolean\t", "bigint\t1\t1\tby-default\t",
		"timestamp(3)\ttimestamp\ttimestamp(3) without time zone\t", "_varchar\tcharacter varying(9)[]\t",
	}) {
		testing.expectf(t, strings.contains(facts, expected), "missing %q in:\n%s", expected, facts)
	}
}
