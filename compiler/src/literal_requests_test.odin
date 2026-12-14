#+build !wasi
package sloppy

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

// Send the compiler's actual types to a Sloppy program. Keep the experimental
// wire types in the probe until a successful answer can also be lowered.
@(test)
literal_request_round_trip :: proc(t: ^testing.T) {
	source :: `import std/html { Html }

type ID(string)
type ProductCard = { tags: List<int>, related: List<ProductCard> }
type CardData = { product: ProductCard? }
type Custom: Marshal<string> = { tags: List<string> }
fn Custom.marshal(self): string { return "" }
fn Custom.unmarshal(raw: string): Result<Custom> { return Err(Error(raw)) }
fn id(): ID { panic("a build must not run this") }
fn markup(): Html { panic("nor this") }

let QUERY = """
    query {
      product(id: ${id()}) {
        na\u{6d}e ø
      }
    }
    """
let PAGE = "${markup()}${"text"}"
let COMPUTED = "not syntax".upper()
let BLOCK = html.fragment {
  query {
    product(id: ${id()}) {
      name ø
    }
  }
}
fn main() {}
`
	collect :: proc(t: ^testing.T, text: string) -> (b: Literal_Batch, file: ^Source_File) {
		file = new(Source_File)
		file.path, file.text = "shop.slop", text
		check_program(file)
		testing.expectf(t, len(file.diagnostics) == 0, "%s", format_diagnostics(file))
		decls := c.root.ast.consts
		card := named_type(c.root.types["CardData"], nil)
		// The existing HTML path already made the argument a closure. Read
		// the block as written, checking the holes with no expected type.
		block := reparse_expr(file, decls[3].value).v.(Call).args[0].value
		for part in block.v.(String_Lit).parts do check_expr(part, nil)
		testing.expectf(t, len(file.diagnostics) == 0, "%s", format_diagnostics(file))
		testing.expect(t, add_literal(&b, file, block, card))
		for _ in 1 ..< 1000 do testing.expect(t, add_literal(&b, file, decls[0].value, card))
		testing.expect(t, add_literal(&b, file, decls[1].value, named_type(c.root.types["Custom"], nil)))
		testing.expect(t, add_literal(&b, file, decls[2].value))
		return
	}
	b, file := collect(t, source)
	data, err := json.marshal(b.wire)
	testing.expect(t, err == nil)
	testing.expect_value(t, strings.count(string(data), `"ProductCard"`), 1)
	testing.expect(t, !strings.contains(string(data), "id()") && !strings.contains(string(data), "not syntax"))
	dir :: "build/literal_request"
	write_program(t, dir, {{"request.json", string(data)}, {"probe.slop", `import std/fs
import std/json

type Field = { name: string, key: string, ref: int }
type Definition = {
  name: string, owner: string, kind: string, arguments: List<int>,
  variants: List<int>, fields: List<Field>, custom: bool, opaque: bool,
}
type Request = { pieces: List<string>, holes: List<int>, requested: int }
type Batch = { requests: List<Request>, definitions: List<Definition> }
type Problem = { request: int, kind: string, index: int, start: int, end: int, field: string, message: string }

fn main(): Result<void> {
  let b = try json.decode<Batch>(try fs.readText("request.json")).context("reading the batch")
  let defs = b.definitions
  let q = b.requests[999]
  let optional = defs[defs[q.requested].fields[0].ref]
  let product = optional.arguments[0]
  let fields = defs[product].fields
  let tags = defs[fields[0].ref]
  let page = b.requests[1000]
  let computed = b.requests[1001]
  if q != b.requests[0] || optional.kind != "Optional" || tags.kind != "List" || defs[tags.arguments[0]].name != "int"
    || defs[fields[1].ref].arguments[0] != product || defs[q.holes[0]].name != "ID"
    || !defs[page.requested].custom || defs[page.holes[0]].owner != "std/html"
    || defs[page.holes[1]].name != "string" || computed.pieces != ["", ""] || computed.holes.length != 1 {
    return Err(Error("the definitions or holes are wrong"))
  }
  let start = q.pieces[1].indexOf("name") else { return Err(Error("missing selection")) }
  print(json.encode([
    Problem { request: 999, kind: "field", index: product, field: "tags", start: 0, end: 0, message: "expected strings" },
    Problem { request: 999, kind: "hole", index: 0, field: "", start: 0, end: 0, message: "at the ID" },
    Problem { request: 999, kind: "piece", index: 1, field: "", start, end: start + 3, message: "at the escape" },
  ]))
  return Ok()
}
`}})
	code, output := sloppy_in(dir, "run", "--limited", "probe.slop")
	testing.expectf(t, code == 0, "checker: %s", output)
	if code != 0 do return
	problems: []Literal_Problem
	testing.expectf(t, json.unmarshal(transmute([]u8)output, &problems, .JSON) == nil && len(problems) == 3, "answer: %s", output)
	if len(problems) != 3 do return
	for p in problems do testing.expect(t, literal_problem(&b, p))
	testing.expect_value(t, len(file.diagnostics), 3)
	want := []string{"tags", "id()", `na\u{6d}`}
	for d, i in file.diagnostics do if i < len(want) do testing.expect_value(t, file.text[d.pos.offset:d.end], want[i])
	at_block := problems[2]
	at_block.request = 0
	testing.expect(t, literal_problem(&b, at_block))
	last := file.diagnostics[len(file.diagnostics) - 1]
	testing.expect_value(t, file.text[last.pos.offset:last.end], "nam")

	// Reuse the response after changing indentation, line endings and the
	// expression's spelling. A change to the nested list item must miss.
	shifted, _ := strings.replace_all(source, "${id()}", "${  id()  }")
	shifted, _ = strings.replace_all(shifted, "\n  ", "\n    ")
	crlf, _ := strings.replace_all(shifted, "\n", "\r\n")
	again, moved := collect(t, strings.concatenate({"\n", crlf}))
	same, _ := json.marshal(again.wire)
	testing.expect(t, string(data) == string(same))
	testing.expect(t, literal_problem(&again, problems[2]))
	d := moved.diagnostics[0]
	testing.expect_value(t, moved.text[d.pos.offset:d.end], `na\u{6d}`)
	testing.expect_value(t, d.pos.line, file.diagnostics[2].pos.line + 1)
	bad := problems[2]
	bad.start, bad.end = bad.start + 5, bad.start + 6 // half of `ø`
	testing.expect(t, !literal_problem(&again, bad))
	bad.index = -1
	testing.expect(t, !literal_problem(&again, bad))
	changed, _ := strings.replace_all(source, "List<int>", "List<string>")
	other, _ := collect(t, changed)
	different, _ := json.marshal(other.wire)
	testing.expect(t, string(data) != string(different))
	_ = os.remove_all(dir)
}
