#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
COMPLETE_HEAD :: `import std/time

type Order =
  | Draft { user: int }
  | Paid { user: int, cents: int }
  | Cancelled

type Basket = { id: int, lines: List<string>, order: Order, note: string? }

// How many lines it has.
fn Basket.total(self): int {
  return self.lines.length
}

fn Basket.new(id: int): Basket {
  return Basket { id, lines: [], order: Order.Cancelled, note: None }
}

let LIMIT = 10

`

// What `sloppy complete` offers at `@@`, in an unsaved file that starts with `COMPLETE_HEAD`.
@(private = "file")
completions_at :: proc(text: string) -> (names: []string, output: string) {
	dir := "build/complete"
	_ = os.make_directory_all(dir)
	whole := strings.concatenate({COMPLETE_HEAD, text})
	at := strings.index(whole, "@@")
	assert(at >= 0, text)
	source := Source_File{text = whole}
	line, column := line_and_column(&source, at)
	whole = strings.concatenate({whole[:at], whole[at + 2:]})
	_, output = sloppy_with_input(dir, whole, "complete", "--machine", "--stdin-as", "case.slop", fmt.aprintf("case.slop:%d:%d", line, column))
	out := make([dynamic]string)
	for row in strings.split_lines(output) {
		fields := strings.split(row, "\t")
		if fields[0] == "complete" && len(fields) >= 3 do append(&out, fields[2])
	}
	return out[:], output
}

@(test)
completion_offers_what_the_checker_would_take :: proc(t: ^testing.T) {
	Case :: struct {
		text:  string,
		first: string, // the names it starts with
		all:   bool, // and that's all of them
	}
	cases := []Case {
		// What's on a value, before the rest of the line or block is written.
		{"fn a(basket: Basket) {\n  let n = basket.@@\n  print(\"${n}\")\n}\n", "id lines note order total", true},
		{"fn a(basket: Basket) {\n  let n = basket.to@@\n}\n", "total", true},
		{"fn a(basket: Basket) {\n  foo(basket.@@\n}\n", "id lines note order total", true},
		{"fn a(basket: Basket) {\n  if basket.@@\n}\n", "id lines note order total", true},
		{"fn a(basket: Basket) {\n  for line in basket.@@\n}\n", "id lines note order total", true},
		{"fn a(basket: Basket) {\n  print(\"${basket.@@}\")\n}\n", "id lines note order total", true},
		{"fn a(basket: Basket) {\n  let n = basket.total().@@\n}\n", "abs clamp max min toString", true},
		{"fn a(basket: Basket) {\n  let n = basket.lines.@@\n}\n", "length add all any", false},
		{"fn a(basket: Basket) {\n  let n = basket.note?.@@\n}\n", "length byteAt", false},
		// Inside a closure whose parameter's type comes from what it's passed to.
		{"fn a(xs: List<Basket>) {\n  let n = xs.filter(b => b.id > 0).map(b => b.@@)\n}\n", "id lines note order total", true},
		{"test \"it\" {\n  let b = Basket.new(1)\n  assert b.@@\n}\n", "id lines note order total", true},
		// What's on a type, and in a package.
		{"fn a() {\n  let n = Basket.@@\n}\n", "new", true},
		{"fn a() { let b = Basket { id: 1, lines: [], order: Order.@@, note: None } }\n", "Cancelled Draft Paid", true},
		{"fn a() {\n  let e = time.Dur@@\n}\n", "Duration", true},
		{"fn a() { let d: time.Plain@@ = 1 }\n", "PlainDate PlainDateTime PlainMonthDay PlainTime PlainYearMonth", true},
		{"import std/time { Plain@@ }\n", "PlainDate PlainDateTime PlainMonthDay PlainTime PlainYearMonth", true},
		// The types under a namespace of the prelude's, with its functions.
		{"import std/fs\nfn a() {\n  let k = fs.@@\n}\n", "Info Kind Progress Space", false},
		{"import std/fs\nfn a() { let i: fs.Pr@@ = 1 }\n", "Progress", true},
		// Variants where the type is known, and patterns.
		{"fn a() {\n  let o: Order = .@@\n}\n", "Cancelled Draft Paid", true},
		{"fn a(order: Order): string { return match order { Order.Pa@@ => \"x\", _ => \"y\" } }\n", "Paid", true},
		{"fn a(order: Order): string {\n  return match order {\n    @@\n  }\n}\n", "Cancelled Draft Paid", true},
		{"fn a(order: Order): string {\n  return match order {\n    .@@\n    _ => \"y\"\n  }\n}\n", "Cancelled Draft Paid", true},
		{"fn a(basket: Basket) {\n  if let Order.Paid { @@ } = basket.order { }\n}\n", "cents user", true},
		// What a type of one value holds, by its name if it has one. In its rule, `self.` offers the type's own first, then what it holds'.
		{"type Age(years: int)\nfn Age.next(self): Age { return Age(self.years + 1) }\nfn a(age: Age) {\n  let n = age.@@\n}\n", "years next", true},
		{"type Id(int)\nfn a(id: Id) {\n  let n = id.@@\n}\n", "value", true},
		{"type Email(text: string) where self.@@\nfn Email.domain(self): string { return self.text }\n", "text domain length byteAt", false},
		{"type Email(text: string) where self.do@@\nfn Email.domain(self): string { return self.text }\n", "domain", true},
		// A record's fields that aren't written yet.
		{"fn a() {\n  let later = Basket { id: 2, @@ }\n}\n", "lines note order", true},
		// Names: a block's own first, then the function's, then the package's, then what's imported and always there.
		{"fn a(basket: Basket) {\n  if basket.id > 0 {\n    let inner = 2\n    @@\n  }\n}\n", "inner basket Basket LIMIT Order a time", false},
		{"fn a(basket: Basket) {\n  let total = basket.total()\n  let n = total + @@\n  let after = 1\n}\n", "total basket Basket", false},
		{"fn a() {\n  print(LI@@)\n}\n", "LIMIT List", true},
		{"fn a(basket: Basket): Ba@@ {\n}\n", "Basket", true},
		// A `cases` table's columns are names in the rest of the test, and a cell is checked against what its header says.
		{"test \"it\" {\n  cases {\n    text | wanted\n    \"41\" | 41\n  }\n  assert text.toInt() == wa@@\n}\n", "wanted", true},
		{"test \"it\" {\n  cases {\n    text | wanted\n    \"41\" | 41\n  }\n  assert text.@@ == wanted\n}\n", "length byteAt", false},
		{"test \"it\" {\n  cases {\n    text | order: Order\n    \"41\" | .@@\n  }\n  assert text.length == 2 || order is .Cancelled\n}\n", "Cancelled Draft Paid", true},
		{"test \"it\" {\n  cases {\n    text | b: Bas@@\n    \"41\" | Basket.new(1)\n  }\n  assert text.length == b.id\n}\n", "Basket", true},
		// Where there's nothing to say.
		{"// a comment basket.@@\nfn a() {}\n", "", true},
		{"fn a() { let s = \"plain basket.@@\" }\n", "", true},
		{"fn a() {\n  let n = 1.@@\n}\n", "", true},
		{"fn a() {\n  let fresh@@ = 1\n}\n", "", true},
	}
	for item in cases {
		names, output := completions_at(item.text)
		wanted := strings.fields(item.first)
		ok := len(names) >= len(wanted) && (!item.all || len(names) == len(wanted))
		for name, i in wanted do ok = ok && i < len(names) && names[i] == name
		testing.expectf(t, ok, "%s\nwanted %s%s, and got:\n%s", item.text, item.first, item.all ? "" : " and more", output)
	}
}

// A step of an `@` path is a field of what the path is at, wherever it starts, and then the path's own methods, `toString` and `under`.
@(test)
completion_offers_the_steps_of_a_path :: proc(t: ^testing.T) {
	types := "import std/format { FieldPath, Located }\ntype Page<T> = { items: List<T>, total: int }\nfn take<R, T>(at: Located<R, T>) {}\nfn into(at: FieldPath<Page<Basket>, int>) {}\n"
	Case :: struct {
		text:  string,
		names: string,
	}
	cases := []Case {
		{"fn a() {\n  into(@.@@)\n}\n", "items total toString under"},
		{"fn a() {\n  take(@Page<Basket>.@@)\n}\n", "items total toString under"},
		{"fn a() {\n  take(@Page<Basket>.items[0].@@)\n}\n", "id lines note order toString under"},
		{"fn a() {\n  take(@Basket.order.@@)\n}\n", "cents type user toString under"},
		{"fn a() {\n  take(@Bas@@)\n}\n", "Basket"},
		{"fn a() {\n  take(@Basket.no@@)\n}\n", "note"},
	}
	for item in cases {
		names, output := completions_at(strings.concatenate({types, item.text}))
		testing.expectf(t, strings.join(names, " ") == item.names, "%s\nwanted %s, and got:\n%s", item.text, item.names, output)
		testing.expectf(t, !strings.contains(output, "error"), "with nothing said about what isn't written yet:\n%s", output)
	}
}

@(test)
completion_says_what_each_is :: proc(t: ^testing.T) {
	_, output := completions_at("fn a(basket: Basket) {\n  let n = basket.@@\n}\n")
	testing.expectf(t, strings.contains(output, "complete\tfield\tlines\tList<string>\t\n"), "a field and its type:\n%s", output)
	testing.expectf(t, strings.contains(output, "complete\tmethod\ttotal\tfn Basket.total(self): int\tHow many lines it has.\n"), "a method, its signature and its comment:\n%s", output)
	_, output = completions_at("fn a() {\n  let o: Order = .@@\n}\n")
	testing.expectf(t, strings.contains(output, "complete\tvariant\tPaid\tOrder.Paid { user: int, cents: int }\t\n"), "a variant and what it holds:\n%s", output)
	_, output = completions_at("fn a(basket: Basket) {\n  let n = bas@@\n}\n")
	testing.expectf(t, strings.has_prefix(output, "complete\tlocal\tbasket\tBasket\t\ncomplete\ttype\tBasket\ttype Basket = "), "what's written as it's typed comes before what only differs by a capital:\n%s", output)
	_, output = completions_at("fn a() {}\n// @@\n")
	testing.expectf(t, strings.has_prefix(output, "none\t"), "nothing is an answer too:\n%s", output)
}

@(test)
completion_of_an_import_is_what_can_be_imported :: proc(t: ^testing.T) {
	names, output := completions_at("import @@\n")
	has := proc(names: []string, name: string) -> bool {
		for n in names do if n == name do return true
		return false
	}
	testing.expectf(t, has(names, "std/http") && has(names, "std/json") && !has(names, "http") && !has(names, "Basket"), "the libraries, under `std/`:\n%s", output)
	names, output = completions_at("import js@@\n")
	testing.expectf(t, len(names) == 2 && names[0] == "std/json" && names[1] == "std/jsonschema", "by how its name starts:\n%s", output)
	names, output = completions_at("import std/jsonsc@@\n")
	testing.expectf(t, len(names) == 1 && names[0] == "std/jsonschema", "by how its path starts:\n%s", output)
	names, output = completions_at("import ht@@\n")
	testing.expectf(t, len(names) == 2 && names[0] == "std/html" && names[1] == "std/http", "each that starts so:\n%s", output)
	// A project's own packages, by their paths, and never the one that's asking.
	dir := PROJECTS + "/query"
	_, output = sloppy_with_input(dir, "import s\n", "complete", "--machine", "--stdin-as", "main.slop", "main.slop:1:9")
	testing.expectf(t, strings.has_prefix(output, "complete\tpackage\tshapes\timport shapes\t\ncomplete\tpackage\tstore\t"), "a project's packages come first:\n%s", output)
}

// What the compiler and its libraries keep to themselves isn't offered, nor what an opaque type of theirs holds.
@(test)
completion_offers_nothing_internal :: proc(t: ^testing.T) {
	names, output := completions_at("fn a() {\n  let n = @@\n}\n")
	for name in names do testing.expectf(t, !is_internal_name(name), "offered `%s`:\n%s", name, output)
	testing.expectf(t, len(names) > 20, "and still offers what there is:\n%s", output)
	_, output = completions_at("fn a() {\n  let n: Tas@@\n}\n")
	testing.expectf(t, strings.contains(output, "complete\ttype\tTask\topaque type Task<T>\t"), "an opaque type by its name alone:\n%s", output)
	// A query's row has a name the compiler made, which can't be written.
	_, output = completions_at("import std/sql { Db }\n\nschema sqlite {\n  create table items (sku text, cents int not null);\n}\n\nfn b(db: Db): Result<void> {\n  let rows = try db.sql { select sku, cents from items }\n  let n = @@\n  return Ok()\n}\n")
	testing.expectf(t, strings.contains(output, "\trows\t") && !strings.contains(output, "Row_"), "a query's row type offered:\n%s", output)
}
