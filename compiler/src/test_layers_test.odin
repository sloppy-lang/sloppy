#+build !wasi
package sloppy

import "core:testing"

@(test)
a_layers_path_is_a_directory_or_a_pattern :: proc(t: ^testing.T) {
	Case :: struct {
		path, pattern: string,
		matches:       bool,
	}
	cases := []Case {
		{"src/app/app.slop", "src", true},
		{"src/app/app.slop", "src/app", true},
		{"src/app/app.slop", "src/app/app.slop", true},
		{"src/app/app.slop", ".", true},
		{"src/application/app.slop", "src/app", false}, // a whole name, not a prefix
		{"srcs/app.slop", "src", false},
		{"src/app_ui_test.slop", "src/**/*_ui_test.slop", true}, // `**` can be zero directories too
		{"src/a/b/app_ui_test.slop", "src/**/*_ui_test.slop", true},
		{"src/a/b/app_test.slop", "src/**/*_ui_test.slop", false},
		{"tests/a/app_ui_test.slop", "src/**/*_ui_test.slop", false},
		{"testdata/rows.csv", "testdata/**", true},
		{"testdata/deep/er/rows.csv", "testdata/**", true},
		{"testdata", "testdata/**", true},
		{"notes/a.txt", "notes/*.txt", true},
		{"notes/deep/a.txt", "notes/*.txt", false}, // `*` stays within one name
		{"notes/a.md", "notes/*.txt", false},
		{"a/b/c/d.png", "**/c/?.png", true},
		{"a/b/c/dd.png", "**/c/?.png", false},
	}
	for each in cases {
		testing.expectf(t, path_matches(each.path, each.pattern) == each.matches, "`%s` and `%s` should be %v", each.path, each.pattern, each.matches)
	}
	testing.expect_value(t, pattern_base("testdata/**"), "testdata")
	testing.expect_value(t, pattern_base("a/b/*.png"), "a/b")
	testing.expect_value(t, pattern_base("**/x"), ".")
	testing.expect_value(t, pattern_base("snapshots"), "snapshots")
}
