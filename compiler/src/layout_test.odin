#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

@(test)
layout_of_a_users_type :: proc(t: ^testing.T) {
	dir := "build/layout_query"
	write_program(t, dir, {{"app.slop", `import std/collections { Map, Set }
import std/decimal { Decimal }

type Reading = { valid: bool, value: int, sensor: u8 }
type Sale<T> = { price: T, qty: int }
mutable type Node = { var next: Node?, value: int }
interface Meter { fn read(self): int }
type Event = | Idle | Sample { at: u8, meter: Meter }

fn count(s: Sale<Decimal>): int { return s.qty }
fn total(items: List<Reading>): int { return items.length }
`}})
	defer os.remove_all(dir)
	code, out := sloppy_in(dir, "layout", "app.slop", "Reading")
	testing.expectf(t, code == 0 && strings.contains(out, "40 bytes, aligned to 8, 14 bytes of padding, 48-byte allocation") &&
	                strings.contains(out, "17      7   padding") && strings.contains(out, "24      8   value: int"), "%s", out)
	code, out = sloppy_in(dir, "layout", "--machine", "--deep", ".", "Map<int, Sale<Decimal>>")
	for want in ([]string{"entries\tMap<int, Sale<Decimal>>\t24\t8\t16\t4\tinline\tpointer", "\tprice\tf_price\t16\t16\tholds", "\tqty\tf_qty\t32\t8\t-", "layout\tDecimal\t\tvalue\t16\t8"}) {
		testing.expectf(t, code == 0 && strings.contains(out, want), "wanted %s:\n%s", want, out)
	}
	code, out = sloppy_in(dir, "layout", "--machine", "--deep", "app.slop", "List<Node?>")
	testing.expectf(t, code == 0 && strings.contains(out, "items\tList<Node?>\t16\tinline\tNode?") &&
	                strings.count(out, "layout\tNode\t") == 1 && strings.contains(out, "\tnext\tf_next\t24\t16\tholds"), "%s", out)
	code, out = sloppy_in(dir, "layout", "--machine", "app.slop", "Set<int>")
	testing.expectf(t, code == 0 && strings.contains(out, "entries\tSet<int>\t24\t-1\t16\t4\tinline\t-"), "%s", out)
	code, out = sloppy_in(dir, "layout", "--machine", "app.slop", "Event")
	testing.expectf(t, code == 0 && strings.contains(out, "\t32\t16\tholds\tSample"), "%s", out)
	code, out = sloppy_in(dir, "layout", "app.slop", "Map<int, Reading>")
	testing.expectf(t, code == 0 && strings.contains(out, "8 entries (192 bytes), 16 index slots (64 bytes)"), "%s", out)
	for bad in ([]string{"Sale", "Sale<Missing>", "Reading extra", "List<", "int<Reading>"}) {
		code, out = sloppy_in(dir, "layout", "--machine", "app.slop", bad)
		testing.expectf(t, code == 1 && strings.has_prefix(out, "error\t<type>\t"), "%s: %s", bad, out)
	}
	for hover in ([][2]string{{"Reading", "14 bytes of padding"}, {"s.qty", "In `Sale<Decimal>`: 8 bytes at offset 32"},
	                         {"length", "In `List<Reading>`: 8 bytes at offset 16"},
	                         {"Sale<Decimal>", "40 bytes, aligned to 8"}, {"List<Reading>", "plus 8 bytes per slot"}}) {
		code, out = sloppy_in(dir, "hover", "--machine", place_in(dir, "app.slop", hover[0], 0, 2))
		testing.expectf(t, code == 0 && strings.contains(out, hover[1]), "%s", out)
	}
}

@(test)
layout_descriptions_are_opt_in :: proc(t: ^testing.T) {
	dir :: "build/layout_constants"
	defer os.remove_all(dir)
	types :: "type Reading = { sensorLabel: string }\ntype Other = { neverReported: bool }\n"
	main :: "fn main() { print(\"hello\") }\n"
	ask :: "import std/layout\n"
	write_program(t, dir, {
		{"plain.slop", types + main},
		{"unused.slop", ask + types + main + "fn report() { print(layout.of<Reading>().name) }\ntest \"size\" { assert layout.of<Reading>().size == 24 }\n"},
		{"asked.slop", ask + types + "fn main() { print(layout.of<Reading>().name) }\n"},
	})
	plain := built_program(t, dir + "/plain.slop")
	unused := built_program(t, dir + "/unused.slop")
	asked := built_program(t, dir + "/asked.slop")
	testing.expect(t, plain.ok && unused.ok && plain.made == unused.made)
	for program in ([]Built_Program{plain, unused, asked}) {
		testing.expect(t, !strings.contains(program.bytes, "neverReported"))
	}
	testing.expect(t, !strings.contains(unused.bytes, "sensorLabel") && strings.contains(asked.bytes, "sensorLabel"))
}

@(test)
layout_keeps_opaque_fields_in_their_package :: proc(t: ^testing.T) {
	dir := "build/layout_opaque"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"lib/lib.slop", `import std/layout
pub opaque type Secret = { hidden: int }
pub opaque type Secrets(List<Secret>)
pub fn inside(): string { return layout.of<Secret>().fields[1].name }
`},
		{"main.slop", `import lib
import std/layout
type Wrapped(lib.Secret)
fn main() {
  let outside = layout.of<lib.Secret>()
  assert outside.size == 24 && outside.fields.isEmpty()
  assert layout.of<Wrapped>().fields.isEmpty()
  assert layout.of<lib.Secrets>().items == None
  print(lib.inside())
}
`},
	})
	defer os.remove_all(dir)
	code, out := sloppy_in(dir, "run", "--release", ".")
	testing.expectf(t, code == 0 && out == "hidden\n", "%s", out)
	code, out = sloppy_in(dir, "layout", "--machine", "--deep", ".", "Wrapped")
	testing.expectf(t, code == 0 && strings.count(out, "\n") == 1 && strings.contains(out, "\tobject\t24\t"), "%s", out)
}

@(test)
walk_an_immutable_map :: proc(t: ^testing.T) {
	dir := "build/map_walk"
	write_program(t, dir, {{"app.slop", `import std/collections { Map, MapEntry, MutMap }

type Row = { amount: int }
fn main() {
  var m = Map.empty<int, Row>().put(1, Row { amount: 10 }).put(2, Row { amount: 20 }).put(3, Row { amount: 30 }).remove(2)
  for i, e in m.entries() {
    m = m.put(4, Row { amount: 40 })
    if i == 0 { continue }
    print("${i} ${e.key} ${e.value.amount}")
  }
  for k in m.remove(4).keys() { print("${k}") }
  for x in m.values() { print("${x.amount}") }
  let saved: MutList<MapEntry<int, Row>> = MutList.empty()
  for e in m.entries() { saved.push(e) }
  print("${saved.freeze()[1].key}")
  let later: MutList<fn(): int> = MutList.empty()
  for e in m.entries() { later.push(() => e.value.amount) }
  for f in later.freeze() { print("${f()}") }
  for e in Map.empty<string, string>().put("a".upper(), "b".upper()).put("c", "d").entries() {
    print("${e.key}${e.value}")
    break
  }
  let mutableMap = MutMap.empty<int, string>()
  mutableMap.put(1, "one")
  mutableMap.put(2, "two")
  for e in mutableMap.entries() {
    mutableMap.put(2, "changed")
    print(e.value)
  }
}
`}})
	defer os.remove_all(dir)
	code, out := sloppy_in(dir, "run", "--release", "app.slop")
	testing.expectf(t, code == 0 && out == "1 3 30\n1\n3\n10\n30\n40\n3\n10\n30\n40\nAB\none\ntwo\n", "%s", out)
}

@(test)
map_walk_preserves_last_use :: proc(t: ^testing.T) {
	dir := "build/map_walk_weak"
	write_program(t, dir, {{"app.slop", `import std/tasks { Weak }
import std/collections { Map }

fn main() {
  let m = Map.empty<int, int>().put(1, 10)
  let w = Weak.new(m)
  for e in m.entries() { print("${e.value} ${w.get()?.length ?? 0}") }
  let v = "q".upper()
  let text = Weak.new(v)
  for k in Map.empty<int, string>().put(1, v).keys() { print("${k} ${text.get() ?? "none"}") }
}
`}})
	defer os.remove_all(dir)
	code, out := sloppy_in(dir, "run", "--release", "app.slop")
	testing.expectf(t, code == 0 && out == "10 0\n1 none\n", "%s", out)
}
