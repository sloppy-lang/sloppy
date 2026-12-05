#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

// A cell read as a type made of itself, which a half-written `type Age(years: Age(...` is, is said to be one. Reading it went on until the stack ran
// out, which the sweep through broken steps found.
@(test)
a_cell_of_a_type_made_of_itself_is_said :: proc(t: ^testing.T) {
	dir :: "build/gherkin_itself"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	defer os.remove_all(dir)
	testing.expect(t, os.write_entire_file(dir + "/steps.slop", "import std/gherkin\n\ntype Age(years: Age(years: int)\ntype Customer = { name: string, age: Age }\n\nstep \"the customer is\" (c: Customer) { assert true }\n") == nil)
	testing.expect(t, os.write_entire_file(dir + "/a.feature", "Feature: F\n  Scenario: S\n    Given the customer is\n      | name | Ada |\n      | age  | 40  |\n") == nil)
	file := load_file(dir)
	check_program(file)
	text := format_diagnostics(file)
	testing.expectf(t, strings.contains(text, "a.feature:5:16: error: `40` can't be read as a type made of itself, and `age` takes an `Age`"), "%s", text)
}

// What's read from a `.feature` file has to be where it's written, so an error about a value can point at it.
@(test)
a_feature_is_read_with_its_places :: proc(t: ^testing.T) {
	text := `# a comment
@tagged @twice
Feature: Shop
  Words about it,
  on two lines.

  Background:
    Given an empty cart

  @one
  Scenario: Two lines
    When I add 3 of apple
    * the lines are
      | sku    | quantity |
      | a\|b   |          |
    Then it says
      """text
        indented
      \"\"\"
      """

  Scenario Outline: Many
    When I add <n> of apple
    @rows # a comment after tags
    Examples: small
      | n |
      | 1 |
      | 2 |
`
	f, mistakes := parse_feature(text)
	testing.expectf(t, len(mistakes) == 0, "%d mistakes, the first %v", len(mistakes), len(mistakes) > 0 ? mistakes[0].message : "")
	testing.expect_value(t, f.name, "Shop")
	// Tags are on what's under them, without their `@`, each where it's written.
	testing.expect(t, len(f.tags) == 2 && f.tags[0].name == "tagged" && f.tags[1].name == "twice" && text[f.tags[1].at:f.tags[1].end] == "@twice")
	if len(f.scenarios) == 2 {
		testing.expect(t, len(f.scenarios[0].tags) == 1 && f.scenarios[0].tags[0].name == "one")
		testing.expect(t, len(f.scenarios[1].tags) == 0 && len(f.scenarios[1].examples) == 1 && len(f.scenarios[1].examples[0].tags) == 1 && f.scenarios[1].examples[0].tags[0].name == "rows")
	}
	testing.expect(t, f.background != nil && len(f.background.steps) == 1)
	testing.expect_value(t, len(f.scenarios), 2)
	if len(f.scenarios) < 2 do return
	first := f.scenarios[0]
	testing.expect_value(t, first.name, "Two lines")
	testing.expect_value(t, len(first.steps), 3)
	if len(first.steps) < 3 do return
	when_step := first.steps[0]
	testing.expect_value(t, when_step.keyword, "When")
	testing.expect_value(t, when_step.text, "I add 3 of apple")
	testing.expect_value(t, text[when_step.text_at:when_step.text_at + len(when_step.text)], "I add 3 of apple")
	testing.expect_value(t, text[when_step.at:when_step.end], "When I add 3 of apple")
	table := first.steps[1].table
	testing.expect_value(t, first.steps[1].keyword, "*")
	testing.expect(t, table != nil && len(table.rows) == 2)
	if table == nil || len(table.rows) < 2 do return
	sku := table.rows[0][0]
	testing.expect_value(t, text[sku.at:sku.end], "sku")
	piped := table.rows[1][0]
	testing.expect_value(t, piped.text, "a|b")
	testing.expect(t, piped.escaped)
	empty := table.rows[1][1]
	testing.expect_value(t, empty.text, "")
	testing.expect(t, empty.end > empty.at, "an empty cell is the room between its bars, for an error to point at")
	doc := first.steps[2].doc
	testing.expect(t, doc != nil)
	if doc != nil do testing.expect_value(t, doc.text, "  indented\n\"\"\"")
	outline := f.scenarios[1]
	testing.expect(t, outline.outline && len(outline.examples) == 1)
	if len(outline.examples) == 1 {
		testing.expect_value(t, outline.examples[0].name, "small")
		testing.expect_value(t, len(outline.examples[0].table.rows), 3)
	}
}

// Each mistake in how a `.feature` file is written is said once, where it is, and reading goes on after it.
@(test)
a_features_mistakes_are_each_said :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"Given a step\nFeature: F\n", "a `.feature` file starts with `Feature:`"},
		{"Feature: F\n  Given a step\n", "a step goes under a `Scenario:` or a `Background:`"},
		{"Feature: F\n  Scenario: S\n    Given x\n      | a | b |\n      | 1 |\n", "this row has 1 cell, and the table's first row has 2"},
		{"Feature: F\n  Scenario: S\n    Given x\n      | a | b\n", "a table's row ends with `|`"},
		{"Feature: F\n  Scenario: S\n    Given x\n      \"\"\"\n      never ends\n", "this doc string has no `\"\"\"` to end it"},
		{"Feature: F\n  Scenario: S\n    Given x\n  Examples:\n    | a |\n", "`Examples:` goes under a `Scenario Outline:`"},
		{"Feature: F\n  Scenario Outline: S\n    Given <a>\n", "and this one has none"},
		{"Feature: F\n  Scenario Outline: S\n    Given <b>\n  Examples:\n    | a |\n    | 1 |\n", "`<b>` isn't a column of the examples at line 4"},
		{"Feature: F\n  Scenario: S\n    Given x\n    and lowercase\n", "this line isn't a step"},
		{"Feature: F\nFeature: G\n", "a `.feature` file has one `Feature:`"},
		{"Feature: F\n  Scenario: S\n    | a |\n", "a table goes right under a step, or under `Examples:`"},
		{"Feature: F\n  Scenario: S\n    Given x\n  Background:\n    Given y\n", "a `Background:` goes before the first scenario"},
		{"Feature: F\n  Scenario: S\n    Given\n", "a step says something after `Given`"},
		{"Feature: F\n  Scenario: S\n    Given x\n      |\n", "this row has no cells"},
		{"Feature: F\n  Scenario: S\n    Given x\n      | a |\n      |\n", "this row has no cells"},
		{"Feature: F\n  Scenario Outline: S\n    Given x\n  Examples:\n    |\n", "this row has no cells"},
		{"@a b\nFeature: F\n", "`b` isn't a tag"},
		{"Feature: F\n  Scenario: S\n    @a\n    Given x\n", "these tags are on nothing"},
		{"Feature: F\n  @a\n  Background:\n    Given x\n", "these tags are on nothing"},
		{"Feature: F\n  Scenario: S\n    Given x\n  @a\n", "these tags are on nothing"},
	}
	for each in cases {
		_, mistakes := parse_feature(each[0])
		testing.expectf(t, len(mistakes) == 1, "%q: %d mistakes, and should have one", each[0], len(mistakes))
		if len(mistakes) == 0 do continue
		m := mistakes[0]
		testing.expectf(t, strings.contains(m.message, each[1]), "%q: said %q, and should say %q", each[0], m.message, each[1])
		testing.expectf(t, m.at >= 0 && m.at <= m.end && m.end <= len(each[0]), "%q: its place %d..%d isn't in the text", each[0], m.at, m.end)
	}
}

// A row with no cells is said where it's read, and never makes a table, so every table has a first row with a cell in it, which binding reads.
@(test)
a_table_always_has_a_cell :: proc(t: ^testing.T) {
	for text in ([]string{"Feature: F\n  Scenario: S\n    Given x\n      |\n", "Feature: F\n  Scenario: S\n    Given x\n      |\n      | a |\n", "Feature: F\n  Scenario Outline: S\n    Given <a>\n  Examples:\n    |\n    | a |\n"}) {
		f, _ := parse_feature(text)
		for s in f.scenarios {
			for step in s.steps do if step.table != nil do testing.expectf(t, len(step.table.rows) > 0 && len(step.table.rows[0]) > 0, "%q: a step's table has an empty first row", text)
			for e in s.examples do if e.table != nil do testing.expectf(t, len(e.table.rows) > 0 && len(e.table.rows[0]) > 0, "%q: an example's table has an empty first row", text)
		}
	}
}
