#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// What `sloppy lint --machine` finds in a program, as `rule line` for each finding, and all it wrote.
@(private = "file")
lint_of :: proc(name, text: string) -> (found: string, code: int, output: string) {
	dir := fmt.aprintf("build/lint/%s", name)
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(fmt.aprintf("%s/case.slop", dir), text)
	code, output = sloppy_in(dir, "lint", "--machine", "case.slop")
	said := make([dynamic]string)
	for row in strings.split_lines(output) {
		fields := strings.split(row, "\t")
		if len(fields) >= 8 && fields[0] == "lint" do append(&said, fmt.aprintf("%s %s", fields[7], fields[2]))
	}
	return strings.join(said[:], ", "), code, output
}

@(test)
lint_finds_what_was_most_likely_not_meant :: proc(t: ^testing.T) {
	Case :: struct {
		name, text, found: string,
	}
	cases := []Case {
		{"unused", "import std/time\nimport std/json { Value }\n\ntype Unused = { a: int }\ntype Kept = { a: int }\nalias Same = Kept\nfn Kept.twice(self): int { return self.a * 2 }\nlet NEVER = 3\nlet READ = 4\n\nfn nobody(): int {\n  return 1\n}\n\nfn again(n: int): int {\n  return if n > 0 { again(n - 1) } else { 0 }\n}\n\nfn main() {\n  print(\"${Same { a: READ }.twice()}\")\n}\n", "unused-import 1, unused-import 2, unused 4, unused 8, unused 11, unused 15"},
		// An interface method's default is a body as any other: what's wrong in it is found, and what only it calls is used.
		{"defaults", "import std/json\n\ninterface Named {\n  fn name(self): string\n  fn loud(self, times: int): string {\n    var out = \"\"\n    for _ in 0..times { out = \"${out}${shout(self.name())}\" }\n    if out == out { return out }\n    return out\n  }\n  fn sent(self): string { return json.encode(self) }\n}\n\nfn shout(text: string): string { return text.upper() }\nfn never(): int { return 1 }\ntype Cat: Named = { lives: int }\nfn Cat.name(self) { return \"cat\" }\n\nfn main() {\n  print(Cat { lives: 9 }.loud(2))\n}\n", "same-operands 8, unused 15"},
		{"listed", "import std/time { PlainDate, Instant }\nimport std/json\n\nfn main() {\n  print(\"${PlainDate.of(2026, 1, 2).isOk()} ${json.encode(1)}\")\n}\n", "unused-import 1"},
		{"unreachable", "fn second(): string {\n  panic(\"no\")\n  return \"\"\n}\n\nfn main() {\n  for i in 0..3 {\n    if i == 1 { continue }\n    print(\"${i} ${second()}\")\n  }\n}\n", "unreachable 3"},
		{"var", "fn main() {\n  var fixed = 1\n  var moved = 1\n  moved += fixed\n  var caught = 0\n  let add = () => { caught += 1 }\n  add()\n  print(\"${moved} ${caught}\")\n}\n", "var-never-changed 2"},
		{"same", "fn main(args: List<string>) {\n  var n = args.length\n  n = n\n  let x = 1.5\n  if n == n { print(\"a\") }\n  if x != x { print(\"not a number\") }\n  if n > 1 && n > 1 { print(\"b\") }\n  if args.length == args.length { print(\"c\") }\n  if args.first() == args.first() { print(\"calls may differ\") }\n  if 1 == 1 { print(\"d\") }\n  n += 1\n}\n", "self-assign 3, same-operands 5, same-operands 7, same-operands 8"},
		{"ifs", "fn main(args: List<string>) {\n  let n = args.length\n  if true { print(\"a\") }\n  if n > 1 { print(\"b\") } else if n > 2 { print(\"c\") } else if n > 1 { print(\"d\") }\n  if n > 2 { print(\"e\") } else { print(\"e\") }\n  if n > 3 { print(\"f\") } else { print(\"g\") }\n  if n > 5 { }\n  if n > 6 {\n    // nothing to do for these\n  }\n  while false { print(\"h\") }\n  while true { break }\n}\n", "constant-condition 3, same-condition 4, same-branches 5, empty-if 7, constant-condition 11, loop-once 12"},
		{"bools", "fn main(args: List<string>) {\n  let ok = args.isEmpty()\n  let maybe: bool? = if ok { None } else { true }\n  if ok == true { print(\"a\") }\n  if false != ok { print(\"b\") }\n  if maybe == true { print(\"asks something\") }\n  print(\"${!!ok}\")\n}\n", "bool-compare 4, bool-compare 5, double-not 7"},
		{"loops", "fn first(names: List<string>): string {\n  for name in names {\n    return name\n  }\n  return \"\"\n}\n\nfn main(args: List<string>) {\n  for arg in args {\n    if arg == \"\" { continue }\n    print(arg)\n    break\n  }\n  for arg in args {\n    if arg == \"x\" { break }\n    print(first(args))\n  }\n}\n", "loop-once 2"},
		// A route written after one whose `:name` takes every path it does, on one chain of calls: not for another method, another length, a `:name`
		// of its own, or a part the earlier one writes out.
		{"routes", "import std/http\n\nfn main() {\n  let _ = http.app()\n    .get(\"/users/:id\", _ => \"one\")\n    .post(\"/users/me\", _ => \"other method\")\n    .get(\"/users/me\", _ => \"never\")\n    .get(\"/users/:id/posts\", _ => \"longer\")\n    .route(\"GET\", \"/:kind/me\", _ => \"wider\")\n    .get(\"/users/me/posts\", _ => \"never either\")\n  let _ = http.api().group(\"g\", prefix: \"/g\", routes: g => g.get(\"/:id\", _ => Ok(1)).get(\"/me\", _ => Ok(2)))\n  let _ = http.app().get(\"/a/me\", _ => \"first\").get(\"/a/:id\", _ => \"fine\")\n}\n", "route-never-runs 7, route-never-runs 10, route-never-runs 11"},
		{"atom", "import std/tasks { Atom }\n\nfn main() {\n  let seen = Atom.new(0)\n  seen.set(seen.get() + 1)\n  seen.set(5)\n  let other = Atom.new(0)\n  other.set(seen.get())\n  seen.update(now => now + 1)\n  print(\"${seen.get()} ${other.get()}\")\n}\n", "atom-get-set 5"},
		// What the prelude has behind an import counts as that import's: `fs` and what's under it, and a listed name.
		{"prelude-imports", "import std/fs\nimport std/env\nimport std/tasks { Atom, Cancel }\nimport std/io\n\npub fn size(info: fs.Info): int { return info.size }\n\nfn main() {\n  io.stdout.write(\"${Atom.new(1).get()}\")\n}\n", "unused-import 2, unused-import 3"},
		// What's generated for a type, a `where` and a `StringTemplate` argument is nobody's to change.
		{"generated", "import std/log\n\ntype Age(int) where self >= 0\ntype Sample: Marshal = { shade: Shade = .Light, on: bool = true }\ntype Shade: Marshal = | Light | Dark\n\nfn main() {\n  let logger = log.Logger(\"x\")\n  let sample = Sample {}\n  logger.info(\"${Age(3).value} ${sample.on} ${sample.shade == .Dark}\")\n}\n", ""},
		// `self.value` in the rule of a type that gave what it holds no name, where `self` already means that, and a rule's `self.name` that
		// the type's own method takes from what it holds. A name the type gave carries meaning, so `self.years` is left.
		{"held", "type Age(years: int) where self.years >= 0 && self < 200\ntype Password(text: string) where self.text.length >= 8 && self.length() < 100 && !self.isEmpty()\ntype Plain(int) where self.value > 0 && self.value.toString() != \"\"\n\nfn Password.length(self): int { return self.text.length }\n\nfn main() {\n  let age = Age(41)\n  print(\"${age.years} ${Plain(1).value} ${Password(\"long enough\").length()}\")\n}\n", "rule-own-member 2, rule-self 3"},
		// A program's own `__` names are linted as any other.
		{"underscored", "import std/json as __j\n\nfn __neverCalled(): int { return 1 }\ntype __NeverUsed = { a: int }\n\nfn main() {\n  print(\"x\")\n}\n", "unused-import 1, unused 3, unused 4"},
		{"tests", "fn double(n: int): int { return n * 2 }\n\ntest fn helper(): int { return 2 }\n\ntest \"doubles\" {\n  var got = double(helper())\n  assert got == 4\n}\n", "var-never-changed 6"},
		// A pair's currency filtered to one value or a few with no index that starts with it, but not where an index serves the rest of the `where`.
		// A moment's date in one zone, which a range of it would find by its index, but not each row's own zone, a moment with no index, or one whose date has an index.
		{"date-range", "import std/sql { Db }\nimport std/time { PlainDate }\n\nschema {\n  create table orders (id int primary key, due_at timestamptz not null, due_zone text not null, placed_at timestamptz not null);\n  create index orders_due on orders (due_at);\n  create table days (id int primary key, at timestamptz not null);\n  create index days_at on days (((at at time zone 'Europe/Oslo')::date));\n}\n\nfn main() {\n  let db = Db.connect(\"\").expect(\"connect\")\n  let day = PlainDate.parse(\"2026-03-29\").expect(\"a date\")\n  print(\"${db.sql { select id from orders where (due_at at time zone 'Europe/Oslo')::date = ${day} }.expect(\"one\")}\")\n  print(\"${db.sql { select id from orders where (due_at at time zone 'Europe/Oslo')::date between ${day} and '2026-04-05' }.expect(\"some\")}\")\n  print(\"${db.sql { select id from orders where (due_at at time zone due_zone)::date = ${day} }.expect(\"own\")}\")\n  print(\"${db.sql { select id from orders where (placed_at at time zone 'Europe/Oslo')::date = ${day} }.expect(\"no index\")}\")\n  print(\"${db.sql { select id from days where (at at time zone 'Europe/Oslo')::date = ${day} }.expect(\"its own\")}\")\n}\n", "date-without-range 14, date-without-range 15"},
		// A pair's currency, or zone, that neither a key to `money_currency` nor a check that asks `sloppy_currency_places` or `sloppy_is_zone` of it
		// keeps to what the program can read. Not on an enum or a view, and on SQLite only the key.
		{"currency-guard", "import std/money { Money }\nimport std/time { ZonedDateTime }\n\nschema {\n  create type ccy as enum ('NOK', 'EUR');\n  create table orders (id int primary key, total_amount numeric(19, 4) not null, total_currency char(3) not null,\n    check (sloppy_currency_places(total_currency) is not null and min_scale(total_amount) <= sloppy_currency_places(total_currency)));\n  create table bare (id int primary key, total_amount numeric(19, 4), total_currency text);\n  create table keyed (id int primary key, price_amount numeric(19, 4) not null, price_currency smallint not null references money_currency (number));\n  create table numbered (id int primary key, price_amount numeric(19, 4) not null, price_currency smallint not null);\n  create table labelled (id int primary key, price_amount numeric(19, 4) not null, price_currency ccy not null);\n  create table trips (id int primary key, leave_at timestamptz not null, leave_zone text not null check (sloppy_is_zone(leave_zone)), back_at timestamptz not null, back_zone text not null);\n  create view seen as select id, total_amount, total_currency from bare;\n}\n\ncolumn orders.total: Money\ncolumn bare.total: Money\ncolumn keyed.price: Money\ncolumn numbered.price: Money\ncolumn labelled.price: Money\ncolumn trips.leave: ZonedDateTime\ncolumn trips.back: ZonedDateTime\ncolumn seen.total: Money\n\nfn main() {}\n", "currency-without-guard 17, currency-without-guard 19, zone-without-guard 22"},
		{"currency-guard-sqlite", "import std/money { Money }\n\nschema sqlite {\n  create table orders (id integer primary key, total_amount text(19, 4) collate decimal not null, total_currency text not null references money_currency (code));\n  create table bare (id integer primary key, total_amount text(19, 4) collate decimal not null, total_currency integer not null);\n}\n\ncolumn orders.total: Money\ncolumn bare.total: Money\n\nfn main() {}\n", "currency-without-guard 9"},
		// A zone's key, which a key to `time_zone` keeps to what the program can read, on both engines, as a key to its name does for the name.
		{"zone-key-guard", "import std/time { ZonedDateTime }\n\nschema {\n  create table keyed (id int primary key, leave_at timestamptz not null, leave_zone smallint not null references time_zone (key));\n  create table bare (id int primary key, leave_at timestamptz not null, leave_zone smallint not null);\n  create table named (id int primary key, leave_at timestamptz not null, leave_zone text not null references time_zone (name));\n}\n\ncolumn keyed.leave: ZonedDateTime\ncolumn bare.leave: ZonedDateTime\ncolumn named.leave: ZonedDateTime\n\nfn main() {}\n", "zone-without-guard 10"},
		{"zone-key-guard-sqlite", "import std/time { ZonedDateTime }\n\nschema sqlite {\n  create table keyed (id integer primary key, leave_at text not null, leave_zone integer not null references time_zone (key));\n  create table bare (id integer primary key, leave_at text not null, leave_zone integer not null);\n  create table named (id integer primary key, leave_at text not null, leave_zone text not null);\n}\n\ncolumn keyed.leave: ZonedDateTime\ncolumn bare.leave: ZonedDateTime\ncolumn named.leave: ZonedDateTime\n\nfn main() {}\n", "zone-without-guard 10"},
		// A column that can't hold every value its type's rule lets by, where one is written: tests/lint has the rest.
		{"rule-wider-than-column", "import std/sql { Db, DbError }\n\nschema {\n  create table notes (id int primary key, code varchar(5));\n}\n\ntype Code(string) where self.length <= 10\n\ncolumn notes.code: Code\n\nfn put(db: Db, code: Code): Result<int, DbError> {\n  return db.sql { update notes set code = ${code} }\n}\n\nfn main() {\n  let db = Db.connect(\"\").expect(\"connect\")\n  print(\"${put(db, Code(\"abc\")).isOk()}\")\n}\n", "rule-wider-than-column 12"},
		{"currency-index","import std/sql { Db }\nimport std/money { Money }\n\nschema sqlite {\n  create table orders (id integer primary key, customer integer not null, total_amount text(19, 4) collate decimal not null, total_currency text not null references money_currency (code));\n  create index orders_customer on orders (customer);\n  create table plans (id integer primary key, price_amount text(19, 4) collate decimal not null, price_currency text not null references money_currency (code));\n  create index plans_price on plans (price_currency, price_amount);\n}\n\ncolumn orders.total: Money\ncolumn plans.price: Money\n\nfn main() {\n  let db = Db.open(\":memory:\").expect(\"open\")\n  print(\"${db.sql { select id from orders where total_currency = 'NOK' }.expect(\"one\")}\")\n  print(\"${db.sql { select id from orders where customer = 1 and total_currency = 'NOK' }.expect(\"served\")}\")\n  print(\"${db.sql { select id from plans where price_currency = 'NOK' }.expect(\"indexed\")}\")\n  print(\"${db.sql { select o.id from plans p join orders o on o.total_currency = p.price_currency where o.total_currency in ('NOK', 'EUR') }.expect(\"some\")}\")\n}\n", "currency-without-index 16, currency-without-index 19"},
		// A violation of one kind never has the name of a constraint of another, compared with its `constraint` or with the name a pattern binds it to.
		// A key a row can break with another that's checked first, or may be, is said to be that one: a guard should answer both, unless the
		// package names the other, anywhere in it. An index on an expression SQLite checks first; a partial one; and on PostgreSQL either order.
		{"constraint-overlap", "import std/sql { Db, UniqueViolation }\n\nschema sqlite {\n  create table users (id integer primary key, email text not null unique);\n}\n\nschema sqlite {\n  create unique index users_lower on users (lower(email)) where id > 0;\n}\n\nfn add(db: Db): string {\n  return match db.sql { insert into users (email) values ('a') } {\n    Ok(_) => \"ok\"\n    Err(v: UniqueViolation) if v.constraint == Db.sql { unique users (email) } => \"taken\"\n    Err(_) => \"other\"\n  }\n}\n\nfn main() {\n  let db = Db.open(\":memory:\").expect(\"opens\")\n  print(add(db))\n}\n", "constraint-overlap 14"},
		{"constraint-overlap-answered", "import std/sql { Db, UniqueViolation }\n\nschema sqlite {\n  create table users (id integer primary key, email text not null unique);\n  create unique index users_lower on users (lower(email)) where id > 0;\n}\n\nfn lower(): string { return Db.sql { unique users users_lower } }\n\nfn add(db: Db): string {\n  return match db.sql { insert into users (email) values ('a') } {\n    Ok(_) => \"ok\"\n    Err(v: UniqueViolation) if v.constraint == Db.sql { unique users (email) } || v.constraint == lower() => \"taken\"\n    Err(_) => \"other\"\n  }\n}\n\nfn main() {\n  let db = Db.open(\":memory:\").expect(\"opens\")\n  print(add(db))\n}\n", ""},
		// Outside a function: a constant, a default argument and a test.
		{"constraint-overlap-outside", "import std/sql { Db }\n\nschema sqlite {\n  create table t (a text, b text, unique (a), unique (a, b));\n}\n\nlet top = Db.sql { unique t (a) }\n\nfn given(k: string = Db.sql { unique t (a) }): string { return k }\n\ntest \"named\" {\n  assert Db.sql { unique t (a) } == \"t.a\"\n}\n\nfn main() { print(\"${top}${given()}\") }\n", "constraint-overlap 7, constraint-overlap 9, constraint-overlap 12"},
		// One the program can't name: the report says no guard can answer it.
		{"constraint-overlap-tested", "import std/sql { Db }\n\nschema sqlite {\n  create table t (a text, b text, unique (a), unique (a, b));\n}\n\nfn main() { print(Db.sql { unique t (a) }) }\n\ntest \"named\" {\n  assert Db.sql { unique t (a, b) } == \"t.a, t.b\"\n}\n", "constraint-overlap 7"},
		{"constraint-overlap-unnamed", "import std/sql { Db }\n\nschema {\n  create table t (email text, name text, unique (email) include (name), unique (email, name));\n}\n\nfn main() { print(Db.sql { unique t (email) }) }\n", "constraint-overlap 7"},
		{"constraint-overlap-partial", "import std/sql { Db }\n\nschema sqlite {\n  create table t (a int, b int, unique (a, b));\n  create unique index live on t (a) where b > 0;\n}\n\nfn main() { print(Db.sql { unique t (a, b) }) }\n", "constraint-overlap 8"},
		{"constraint-overlap-postgres", "import std/sql { Db }\n\nschema {\n  create table t (a int, b int, unique (a), unique (a, b));\n}\n\nfn main() { print(Db.sql { unique t (a) }) }\n", "constraint-overlap 7"},
		{"constraint-kind", "import std/sql { Db, DbError, UniqueViolation, CheckViolation }\n\nschema sqlite {\n  create table users (id integer primary key, email text not null unique, age int constraint adult check (age >= 18));\n}\n\nfn add(db: Db): Result<int, DbError | UniqueViolation | CheckViolation> {\n  return db.sql { insert into users (email, age) values ('a', 20) }\n}\n\nfn main() {\n  let db = Db.open(\":memory:\").expect(\"opens\")\n  match add(db) {\n    Ok(_) => print(\"ok\")\n    Err(v: UniqueViolation) if v.constraint == Db.sql { check users adult } => print(\"a\")\n    Err(UniqueViolation { constraint, .. }) if constraint != Db.sql { check users adult } => print(\"b\")\n    Err(UniqueViolation { constraint: said, .. }) if said == Db.sql { unique users (email) } => print(\"c\")\n    Err(v: CheckViolation) if Db.sql { check users adult } == v.constraint => print(\"d\")\n    Err(_) => print(\"e\")\n  }\n}\n", "constraint-kind 15, constraint-kind 16"},
		// `Db.sql { unique users (email) }` uses the `Db` its file imports, as its receiver is that type.
		{"constraint-name-uses-db", "import std/sql { Db }\n\nschema sqlite {\n  create table users (id integer primary key, email text not null unique);\n}\n\nfn main() {\n  print(Db.sql { unique users (email) })\n}\n", ""},
		{"constraint-name-uses-package", "import std/sql as t\n\nschema sqlite {\n  create table users (id integer primary key, email text not null unique);\n}\n\nfn main() {\n  print(t.Db.sql { unique users (email) })\n}\n", ""},
	}
	for item in cases {
		found, code, output := lint_of(item.name, item.text)
		testing.expectf(t, found == item.found, "%s: wanted `%s`, and got `%s`:\n%s", item.name, item.found, found, output)
		testing.expectf(t, code == (item.found == "" ? 0 : 1), "%s: exit code %d", item.name, code)
	}
}

// Where the other key can't be named, naming it can't end the report, and it doesn't ask that.
@(test)
an_overlap_that_cant_be_named_says_so :: proc(t: ^testing.T) {
	_, _, output := lint_of("constraint-overlap-unnamed-words", "import std/sql { Db }\n\nschema {\n  create table t (email text, name text, unique (email) include (name), unique (email, name));\n}\n\nfn main() { print(Db.sql { unique t (email) }) }\n")
	testing.expectf(t, strings.contains(output, "`t_email_name_key1` can't be named, so no guard can answer it\tMatch the violation without comparing its `constraint`"), "%s", output)
}

@(test)
lint_says_it_as_an_error_is_said :: proc(t: ^testing.T) {
	dir := "build/lint/said"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(fmt.aprintf("%s/case.slop", dir), "import std/time\n\nfn main() {\n  var ok = true\n  if ok == false { print(\"a\") }\n}\n")
	code, output := sloppy_in(dir, "lint", "case.slop")
	testing.expectf(t, code == 1, "exit code %d", code)
	testing.expectf(t, strings.contains(output, "case.slop:1:8: lint: nothing in this file uses `time`\n  import std/time\n         ^^^^^^^^\n  help: Take the import out.\n"), "for a person:\n%s", output)
	testing.expectf(t, strings.has_suffix(output, "3 things to look at\n"), "how many:\n%s", output)
	_, output = sloppy_in(dir, "lint", "--machine", "case.slop")
	// The rule goes where an error's code goes, and the fix follows it, as byte offsets from the start of the file.
	testing.expectf(t, strings.contains(output, "/case.slop\t1\t8\t8\tnothing in this file uses `time`\tTake the import out.\tunused-import\t0:16:\t\n"), "an import's line goes:\n%s", output)
	testing.expectf(t, strings.contains(output, "\tvar-never-changed\t31:34:let\t\n"), "`var` becomes `let`:\n%s", output)
	testing.expectf(t, strings.contains(output, "\tWrite `!ok`.\tbool-compare\t50:61:!ok\t\n"), "a comparison becomes what it asks:\n%s", output)
}

// What never runs is said with what always leaves before it. After a `return` that's an error, so this is after a call that never returns.
@(test)
lint_says_what_leaves_before_what_never_runs :: proc(t: ^testing.T) {
	dir := "build/lint/leaves"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(fmt.aprintf("%s/case.slop", dir), "fn first(): int {\n  panic(\"no\")\n  print(\"never\")\n}\n\nfn main() {\n  print(\"${first()}\")\n}\n")
	code, output := sloppy_in(dir, "lint", "case.slop")
	testing.expectf(t, code == 1, "exit code %d", code)
	testing.expectf(t, strings.contains(output, "case.slop:3:3: lint: this never runs, as what's before it always leaves\n"), "what never runs:\n%s", output)
	testing.expectf(t, strings.contains(output, "  case.slop:2:3: what always leaves\n      panic(\"no\")\n      ^^^^^^^^^^^\n"), "what leaves:\n%s", output)
}

// A step that no scenario's line says is found as anything else nothing uses is, which needs the `.feature` files read. With no scenario
// beside the steps at all, that's said once, at the first.
@(test)
lint_finds_a_step_no_scenario_uses :: proc(t: ^testing.T) {
	steps := "import std/gherkin\n\nstep \"an empty cart\" {\n  assert true\n}\n\nstep \"a full cart\" {\n  assert true\n}\n\nstep \"a lost cart\" {\n  assert true\n}\n\nfn main() {}\n"
	dir := "build/lint/steps"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(fmt.aprintf("%s/case.slop", dir), steps)
	_ = os.write_entire_file(fmt.aprintf("%s/case.feature", dir), "Feature: Carts\n  Scenario: One\n    Given an empty cart\n")
	_ = os.write_entire_file(fmt.aprintf("%s/case.more.feature", dir), "Feature: More\n  Scenario: Two\n    Given an empty cart\n    Then a full cart\n")
	code, output := sloppy_in(dir, "lint", "--machine", "case.slop")
	said := make([dynamic]string)
	for row in strings.split_lines(output) {
		fields := strings.split(row, "\t")
		if len(fields) >= 8 && fields[0] == "lint" do append(&said, fmt.aprintf("%s %s %s", fields[7], fields[2], fields[5]))
	}
	testing.expectf(t, code == 1 && strings.join(said[:], ", ") == "unused 11 no scenario uses the step `a lost cart`", "exit code %d, found: %v\n%s", code, said, output)
	_ = os.remove(fmt.aprintf("%s/case.feature", dir))
	_ = os.remove(fmt.aprintf("%s/case.more.feature", dir))
	code, output = sloppy_in(dir, "lint", "case.slop")
	testing.expectf(t, code == 1 && strings.count(output, "lint:") == 1 && strings.contains(output, "case.slop:3:6: lint: no scenario uses these steps, as there's none in a `.feature` file beside them\n"), "exit code %d, once:\n%s", code, output)
}

@(test)
lint_leaves_a_program_that_doesnt_check_to_check :: proc(t: ^testing.T) {
	found, code, output := lint_of("broken", "import std/time\n\nfn main() {\n  print(nope)\n}\n")
	testing.expectf(t, found == "" && code == 1 && strings.has_prefix(output, "error\t"), "exit code %d, `%s`:\n%s", code, found, output)
}

@(test)
lint_with_no_path_is_every_package_of_the_project :: proc(t: ^testing.T) {
	dir := "build/lint/project"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(fmt.aprintf("%s/src/shapes", dir))
	_ = os.write_entire_file(fmt.aprintf("%s/sloppy.scoop", dir), "")
	_ = os.write_entire_file(fmt.aprintf("%s/src/main.slop", dir), "import shapes\nimport std/time\n\nfn main() {\n  print(\"${shapes.area(2)}\")\n}\n")
	_ = os.write_entire_file(fmt.aprintf("%s/src/shapes/shapes.slop", dir), "pub fn area(side: int): int {\n  var doubled = side * side\n  return doubled\n}\n\nfn spare() {}\n")
	code, output := sloppy_in(dir, "lint")
	testing.expectf(t, code == 1, "exit code %d", code)
	testing.expectf(t, strings.contains(output, "src/main.slop:2:8: lint: nothing in this file uses `time`") && strings.contains(output, "src/shapes/shapes.slop:2:7: lint: `doubled` is a `var`") && strings.contains(output, "src/shapes/shapes.slop:6:4: lint: nothing calls `spare`"), "each package's:\n%s", output)
	testing.expectf(t, strings.has_suffix(output, "3 things to look at\n") && strings.count(output, "to look at") == 1, "one count for all of it:\n%s", output)
	// A `pub` function nothing here calls is for whoever imports the package.
	testing.expectf(t, !strings.contains(output, "`area`"), "what's `pub`:\n%s", output)
	code, output = sloppy_in(dir, "lint", "--machine")
	testing.expectf(t, code == 1 && strings.count(output, "\n") == 3 && !strings.contains(output, "found\t"), "for an editor, exit code %d:\n%s", code, output)
}

// Over tests/lint, where each file, or directory that's a program, is named for the rule it tries. It says on a line what's found there with
// `// lint: TEXT`, which the finding's message or help has, and a place that findings relate with `// related: LABEL`, which their label has.
// Every finding of the rule is said there, everything said there is found, and each program checks: a lint never fails a build.
@(test)
lint_finds_what_its_programs_say :: proc(t: ^testing.T) {
	cwd, _ := os.get_working_directory(context.allocator)
	Mark :: struct {
		text:  string,
		found: bool,
	}
	marks :: proc(source, mark: string, into: ^map[string][dynamic]Mark) {
		text, read := os.read_entire_file(source, context.allocator)
		if read != nil do return
		for line, i in strings.split_lines(string(text)) {
			rest := line
			for {
				at := strings.index(rest, mark)
				if at < 0 do break
				rest = rest[at + len(mark):]
				said := rest
				if end := strings.index(said, " // "); end >= 0 do said = said[:end]
				key := fmt.aprintf("%s:%d", source, i + 1)
				if key not_in into do into[key] = make([dynamic]Mark)
				append(&into[key], Mark{text = strings.trim_space(said)})
			}
		}
	}
	// Each of a line's findings is said there, but a place can be what several findings relate.
	matched :: proc(wanted: ^map[string][dynamic]Mark, key, text: string, by_many: bool) -> (is_said: bool) {
		list, any_said := &wanted[key]
		if !any_said do return
		for &mark in list do if strings.contains(text, mark.text) && (by_many || !mark.found) {
			mark.found = true
			if !by_many do return true
			is_said = true
		}
		return
	}
	for path in list_slop(TESTS_DIR + "/lint") {
		dir, target := path, "."
		sources := make([dynamic]string)
		whole :: proc(cwd, path: string) -> string {return strings.has_prefix(path, "/") ? path : fmt.aprintf("%s/%s", cwd, path)}
		if os.is_dir(path) {
			for each in list_all_slop(path) do append(&sources, whole(cwd, each))
		} else {
			cut := strings.last_index_byte(path, '/')
			dir, target = path[:cut], path[cut + 1:]
			append(&sources, whole(cwd, path))
		}
		rule, _ := strings.replace_all(target == "." ? path[strings.last_index_byte(path, '/') + 1:] : target, "_", "-")
		lints, related := make(map[string][dynamic]Mark), make(map[string][dynamic]Mark)
		for source in sources {
			marks(source, "// lint: ", &lints)
			marks(source, "// related: ", &related)
		}
		// `check` says nothing of it, as a build doesn't.
		checked, said := sloppy_in(dir, "check", target)
		testing.expectf(t, checked == 0 && strings.trim_space(said) == "", "%s: `sloppy check` says:\n%s", path, said)
		_, output := sloppy_in(dir, "lint", "--machine", target)
		ours := false
		for row in strings.split_lines(output) {
			fields := strings.split(row, "\t")
			if len(fields) < 6 do continue
			key := fmt.aprintf("%s:%s", fields[1], fields[2])
			switch fields[0] {
			case "error":
				testing.expectf(t, false, "%s doesn't check: %s", key, fields[5])
			case "lint":
				ours = len(fields) >= 8 && strings.has_prefix(rule, fields[7])
				if ours do testing.expectf(t, matched(&lints, key, strings.concatenate({fields[5], " ", fields[6]}), by_many = false), "%s: found and not said there: %s %s", key, fields[5], fields[6])
			case "related":
				if ours do testing.expectf(t, matched(&related, key, fields[5], by_many = true), "%s: related and not said there: %s", key, fields[5])
			}
		}
		for key, list in lints do for mark in list do testing.expectf(t, mark.found, "%s: said and not found: %s", key, mark.text)
		for key, list in related do for mark in list do testing.expectf(t, mark.found, "%s: said to be related and isn't: %s", key, mark.text)
	}
}

// Where a name in `C_THAT_ASKS_OTHERS` was written wrong, `wait-in-transaction` would say nothing of what calls it, and nothing would tell.
@(test)
lint_knows_the_c_that_asks_others :: proc(t: ^testing.T) {
	for one in C_THAT_ASKS_OTHERS do testing.expectf(t, slice.contains(C_THAT_WAITS[:], one.name), "`%s` isn't on the list of C that waits", one.name)
}

// What two programs of a project find in a package they share is said once, for a person and for an editor, and counted once.
@(test)
lint_says_once_what_two_programs_find :: proc(t: ^testing.T) {
	dir := TESTS_DIR + "/lint/write_not_undone_packages"
	SAID :: "orders/orders.slop:28:15: lint: this can return `NoSuchOrder` after `follow` has written to the database, and nothing undoes that\n"
	code, output := sloppy_in(dir, "lint")
	testing.expectf(t, code == 1 && strings.count(output, SAID) == 1 && strings.has_suffix(output, "\n1 thing to look at\n"), "exit code %d:\n%s", code, output)
	code, output = sloppy_in(dir, "lint", "--machine")
	testing.expectf(t, code == 1 && strings.count(output, "lint\t") == 1 && strings.count(output, "related\t") == 2 && strings.count(output, "\n") == 3, "for an editor, exit code %d:\n%s", code, output)
	// Each finds it on its own.
	for program in ([]string{".", "seed"}) {
		code, output = sloppy_in(dir, "lint", program)
		testing.expectf(t, code == 1 && strings.count(output, SAID) == 1, "`%s`, exit code %d:\n%s", program, code, output)
	}
	// Nothing calls it in a program of the package alone, so it isn't known where it's called from.
	code, output = sloppy_in(dir, "lint", "orders")
	testing.expectf(t, code == 0 && output == "", "the package alone, exit code %d:\n%s", code, output)
}

// Every `.slop` file in a directory and the ones in it.
@(private = "file")
list_all_slop :: proc(dir: string) -> []string {
	found := make([dynamic]string)
	entries, _ := os.read_all_directory_by_path(dir, context.allocator)
	for e in entries {
		if e.type == .Directory {
			append(&found, ..list_all_slop(fmt.aprintf("%s/%s", dir, e.name)))
		} else if strings.has_suffix(e.name, ".slop") {
			append(&found, fmt.aprintf("%s/%s", dir, e.name))
		}
	}
	return found[:]
}
