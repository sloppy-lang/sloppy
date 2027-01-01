#+build !wasi
package sloppy

// The mistakes in an `extern` block, said by a build at the declaration, in the compiler's words. Each wrong program's errors are each a line of what's said, once, and are all of
// them, and a right one runs, and `check` says what the build does. Nothing said names the C compiler or its flags.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
Extern_Said :: struct {
	name, main: string,
	files:      [][2]string,
	run:        bool,
	frees:      bool, // run again sanitized, with what's left at the end said, as a handle that nothing dropped is
	release:    bool, // run again as a release build
	wants:      []string, // each a whole line of what's said, or what a run prints
}

@(private = "file")
externs_said :: proc(t: ^testing.T, group: string, cases: []Extern_Said) {
	for c in cases {
		dir := fmt.tprintf("build/extern_said_%s_%s", group, c.name)
		files := make([dynamic][2]string, context.temp_allocator)
		append(&files, [2]string{"main.slop", c.main})
		append(&files, ..c.files)
		write_program(t, dir, files[:])
		code, output := sloppy_in(dir, c.run ? "run" : "build", "main.slop")
		// `check` says what `build` does, before anything's built.
		checked, said := sloppy_in(dir, "check", "main.slop")
		if c.frees {
			sanitized, printed := sloppy_with_env(dir, {"SLOPPY_CHECK_LEAKS=1"}, "run", "--sanitize", "main.slop")
			testing.expectf(t, sanitized == 0 && printed == c.wants[0], "%s runs sanitized and leaves nothing: exit %d:\n%s", c.name, sanitized, printed)
		}
		if c.release {
			released, printed := sloppy_in(dir, "run", "--release", "main.slop")
			testing.expectf(t, released == 0 && printed == c.wants[0], "%s runs as a release build: exit %d:\n%s", c.name, released, printed)
		}
		_ = os.remove_all(dir)
		if c.run {
			testing.expectf(t, code == 0 && output == c.wants[0], "%s runs: exit %d:\n%s", c.name, code, output)
			testing.expectf(t, checked == 0 && !strings.contains(said, "error"), "%s checks: exit %d:\n%s", c.name, checked, said)
			continue
		}
		testing.expectf(t, code == 1, "%s is refused: exit %d:\n%s", c.name, code, output)
		testing.expectf(t, checked == 1, "%s doesn't check: exit %d:\n%s", c.name, checked, said)
		errors := 0
		for want in c.wants do if strings.contains(want, ": error: ") do errors += 1
		for by in ([][2]string{{"build", output}, {"check", said}}) {
			lines := strings.split_lines(by[1], context.temp_allocator)
			for want in c.wants {
				times := 0
				for line in lines do if line == want do times += 1
				// A help can be the same for two of them.
				testing.expectf(t, times == 1 || times > 1 && strings.has_prefix(want, "  help: "), "%s's %s says once\n%s\nand it said:\n%s", c.name, by[0], want, by[1])
			}
			// And nothing of what's right: each that's wrong is in `wants`.
			made := 0
			for line in lines do if strings.contains(line, ": error: ") do made += 1
			testing.expectf(t, made == errors, "%s's %s says %d errors, and there are %d:\n%s", c.name, by[0], made, errors, by[1])
		}
		for never in ([]string{"clang", "gcc", "--backend", "sl_extern", "SLOPPY_", "_Static_assert", "can't lower", "isn't supported yet"}) {
			testing.expectf(t, !strings.contains(output, never), "%s says nothing of `%s`:\n%s", c.name, never, output)
		}
	}
}

@(test)
a_checked_extern_is_compared_with_its_header :: proc(t: ^testing.T) {
	externs_said(t, "box", {
		{name = "box_right", run = true, main = "extern \"box.h\" checked {\n  const LIMIT: cint\n  const MASK: cuint\n  type Box = \"box_t\"\n  fn box_size(name: string, room: out clong): culong\n  fn box_open(n: cint): Box?\n}\nfn main() {\n  let (size, room) = box_size(\"a\")\n  print(\"${LIMIT} ${MASK} ${size} ${room} ${box_open(1).isNone()}\")\n}\n",
		 files = {{"box.h", "#define LIMIT 10\n#define MASK 0x80000000u\ntypedef void *box_t;\nstatic inline unsigned long box_size(const char *name, long *room) { *room = 4; return 2; }\nstatic inline box_t box_open(int n) { return 0; }\n"}},
		 wants = {"10 2147483648 2 4 true\n"}},
		{name = "box_wrong", run = false, main = "extern \"box.h\" checked {\n  const LIMIT: int\n  type Box = \"char *\"\n  fn box_size(name: string, room: out i32): int\n  fn box_open(n: cint): Box?\n}\nfn main() {\n  let (size, room) = box_size(\"a\")\n  print(\"${LIMIT} ${size} ${room} ${box_open(1).isNone()}\")\n}\n",
		 files = {{"box.h", "#define LIMIT 10\n#define MASK 0x80000000u\ntypedef void *box_t;\nstatic inline unsigned long box_size(const char *name, long *room) { *room = 4; return 2; }\nstatic inline box_t box_open(int n) { return 0; }\n"}},
		 wants = {"main.slop:2:16: error: `LIMIT` is `int` in box.h, and this declares `int`, which is `int64_t` in C", "  help: Write `cint` for it, C's `int`.", "main.slop:4:29: error: `box_size` takes `long *` for `room` in box.h:4, and this `out i32` gives it an `int32_t *`", "  help: Write `out clong` for it, C's `long`.", "main.slop:4:45: error: `box_size` returns `unsigned long` in box.h:4, and this declares `int`, which is `int64_t` in C", "  help: Write `culong` for it, C's `unsigned long`.", "main.slop:5:25: error: `box_open` returns `box_t`, which is `void *` in box.h:5, and this declares `Box?`, which is `char *` in C"}},
		{name = "box_unchecked", run = true, main = "extern \"box.h\" {\n  const LIMIT: int\n  type Box = \"char *\"\n  fn box_size(name: string, room: out clong): int\n  fn box_open(n: cint): Box?\n}\nfn main() {\n  let (size, room) = box_size(\"a\")\n  print(\"${LIMIT} ${size} ${room} ${box_open(1).isNone()}\")\n}\n",
		 files = {{"box.h", "#define LIMIT 10\n#define MASK 0x80000000u\ntypedef void *box_t;\nstatic inline unsigned long box_size(const char *name, long *room) { *room = 4; return 2; }\nstatic inline box_t box_open(int n) { return 0; }\n"}},
		 wants = {"10 2 4 true\n"}},
		// A handle a checked block's call gives back that isn't optional, from a `void *` typedef, and dropped by C's own function.
		{name = "box_handle", run = true, frees = true, main = "extern \"box.h\" checked {\n  type Box = \"box_t\" drops box_close\n  fn box_new(n: cint): Box\n  fn box_get(b: Box): cint\n}\nfn main() {\n  let b = box_new(7)\n  print(\"${box_get(b)}\")\n}\n",
		 files = {{"box.h", "#include <stdlib.h>\ntypedef void *box_t;\nstatic inline box_t box_new(int n) { int *p = malloc(sizeof(int)); *p = n; return p; }\nstatic inline int box_get(box_t b) { return *(int *)b; }\nstatic inline void box_close(box_t b) { free(b); }\n"}},
		 wants = {"7\n"}},
		{name = "box_wrong_out", run = false, main = "extern \"box.h\" {\n  const LIMIT: int\n  type Box = \"char *\"\n  fn box_size(name: string, room: out i32): int\n  fn box_open(n: cint): Box?\n}\nfn main() {\n  let (size, room) = box_size(\"a\")\n  print(\"${LIMIT} ${size} ${room} ${box_open(1).isNone()}\")\n}\n",
		 files = {{"box.h", "#define LIMIT 10\n#define MASK 0x80000000u\ntypedef void *box_t;\nstatic inline unsigned long box_size(const char *name, long *room) { *room = 4; return 2; }\nstatic inline box_t box_open(int n) { return 0; }\n"}},
		 wants = {"main.slop:4:29: error: `box_size` takes `long *` for `room` in box.h:4, and this `out i32` gives it an `int32_t *`", "  help: Write `out clong` for it, C's `long`."}},
	})
}

@(test)
an_extern_the_header_has_not_is_said :: proc(t: ^testing.T) {
	externs_said(t, "answer", {
		{name = "answer_undeclared", run = false, main = "extern \"answer.h\" {\n  fn answer(): cint\n  fn nowhere(): string\n}\nfn main() {\n  print(\"${answer()} ${nowhere()}\")\n}\n",
		 files = {{"answer.h", "static inline int answer(void) { return 42; }\n"}},
		 wants = {"main.slop:3:6: error: `nowhere` isn't declared in answer.h, so there's nothing to call", "  help: Check the name against answer.h, or declare it there."}},
		{name = "answer_wrong_return", run = false, main = "extern \"answer.h\" {\n  fn answer(): string\n}\nfn main() {\n  print(answer())\n}\n",
		 files = {{"answer.h", "static inline int answer(void) { return 42; }\n"}},
		 wants = {"main.slop:2:16: error: `answer` returns `int` in answer.h:1, and this declares `string`, which is `const char *` in C", "  help: Write `cint` for it, C's `int`."}},
	})
}

@(test)
a_checked_extern_holds_each_parameter :: proc(t: ^testing.T) {
	externs_said(t, "calls", {
		{name = "calls_right", run = true, main = "extern \"calls.h\" checked {\n  type Shade = int \"enum shade\"\n  type Narrow = int \"narrow_t\"\n  fn writes(room: pointer MutBytes)\n  fn reads(data: pointer Bytes): cint\n  fn ufill(x: out cuint)\n  fn narrow(n: cint): clong\n  fn vsum(n: cint): cint\n  fn TWICE(x: cint): cint\n  fn other(s: Shade): Shade\n  fn narrowed(n: Narrow): Narrow\n  fn many(a: string, b: string, c: string, d: string, e: string, f: string, g: string, h: pointer Bytes, i: pointer Bytes, j: pointer Bytes): cint\n}\nfn main() {\n  let room = MutBytes.zeroed(1)\n  writes(room)\n  let one = Bytes.new([1])\n  print(\"${room.at(0)} ${reads(one)} ${ufill()} ${narrow(4)} ${vsum(5)} ${TWICE(3)} ${other(0)} ${narrowed(65535)} ${many(\"a\", \"a\", \"a\", \"a\", \"a\", \"a\", \"a\", one, one, one)}\")\n}\n",
		 files = {{"calls.h", "enum shade { DARK, LIGHT };\ntypedef unsigned short narrow_t;\n#define TWICE(x) ((x) * 2)\nstatic inline void writes(char *room) { room[0] = 'w'; }\nstatic inline int reads(const char *data) { return data[0]; }\nstatic inline void ufill(unsigned int *x) { *x = 7; }\nstatic inline long narrow(int n) { return n; }\nstatic inline int vsum(int n, ...) { return n; }\nstatic inline enum shade other(enum shade s) { return s == DARK ? LIGHT : DARK; }\nstatic inline narrow_t narrowed(narrow_t n) { return n; }\nstatic inline int many(const char *a, char *b, const char *c, const char *d, const char *e, const char *f, const char *g, const void *h, const unsigned char *i, const signed char *j) { return a[0] + b[0] + c[0] + d[0] + e[0] + f[0] + g[0] + *(const char *)h + i[0] + j[0]; }\n"}},
		 wants = {"119 1 7 4 5 6 1 65535 682\n"}},
		{name = "calls_wrong", run = false, main = "extern \"calls.h\" checked {\n  fn writes(room: pointer Bytes)\n  fn ufill(x: out cint)\n  fn narrow(n: clong): clong\n  fn vsum(n: string): cint\n  fn TWICE(x: cint): clong\n  fn missing(x: cint)\n  fn reads(data: string): cint\n  type Wide = int \"double\"\n}\nfn main() {\n  writes(Bytes.new([1]))\n  print(\"${ufill()} ${narrow(4)} ${vsum(\"a\")} ${TWICE(3)} ${reads(\"a\")}\")\n  missing(1)\n}\n",
		 files = {{"calls.h", "enum shade { DARK, LIGHT };\ntypedef unsigned short narrow_t;\n#define TWICE(x) ((x) * 2)\nstatic inline void writes(char *room) { room[0] = 'w'; }\nstatic inline int reads(const char *data) { return data[0]; }\nstatic inline void ufill(unsigned int *x) { *x = 7; }\nstatic inline long narrow(int n) { return n; }\nstatic inline int vsum(int n, ...) { return n; }\nstatic inline enum shade other(enum shade s) { return s == DARK ? LIGHT : DARK; }\nstatic inline narrow_t narrowed(narrow_t n) { return n; }\nstatic inline int many(const char *a, char *b, const char *c, const char *d, const char *e, const char *f, const char *g, const void *h, const unsigned char *i, const signed char *j) { return a[0] + b[0] + c[0] + d[0] + e[0] + f[0] + g[0] + *(const char *)h + i[0] + j[0]; }\n"}},
		 wants = {"main.slop:2:13: error: `writes` takes `char *` for `room` in calls.h:4, so C may write through it, and a `Bytes` can't change", "  help: Write `pointer MutBytes` for it, and lend a `MutBytes`: `data.toMut()` copies a `Bytes` into one.", "main.slop:3:12: error: `ufill` takes `unsigned int *` for `x` in calls.h:6, and this `out cint` gives it an `int *`", "  help: Write `out cuint` for it, C's `unsigned int`.", "main.slop:4:13: error: `narrow` takes `int` for `n` in calls.h:7, and this declares `clong`", "  help: Write `cint` for it, C's `int`.", "main.slop:5:11: error: `vsum` takes `int` for `n` in calls.h:8, and this declares `string`, which is `char *` in C", "main.slop:6:22: error: `TWICE` is a macro in calls.h that gives `int`, and this declares `clong`, which is `long` in C", "main.slop:7:6: error: `missing` isn't declared in calls.h, so there's nothing to call", "  help: Check the name against calls.h, or declare it there.", "main.slop:9:8: error: `Wide` is a whole number here, and `double` isn't one in calls.h", "  help: A number type here is for a C type that's an integer or an `enum`. Write `float` where C has a `double`."}},
		{name = "calls_out_cint", run = false, main = "extern \"calls.h\" {\n  fn ufill(x: out cint)\n}\nfn main() {\n  print(debug(ufill()))\n}\n",
		 files = {{"calls.h", "enum shade { DARK, LIGHT };\ntypedef unsigned short narrow_t;\n#define TWICE(x) ((x) * 2)\nstatic inline void writes(char *room) { room[0] = 'w'; }\nstatic inline int reads(const char *data) { return data[0]; }\nstatic inline void ufill(unsigned int *x) { *x = 7; }\nstatic inline long narrow(int n) { return n; }\nstatic inline int vsum(int n, ...) { return n; }\nstatic inline enum shade other(enum shade s) { return s == DARK ? LIGHT : DARK; }\nstatic inline narrow_t narrowed(narrow_t n) { return n; }\nstatic inline int many(const char *a, char *b, const char *c, const char *d, const char *e, const char *f, const char *g, const void *h, const unsigned char *i, const signed char *j) { return a[0] + b[0] + c[0] + d[0] + e[0] + f[0] + g[0] + *(const char *)h + i[0] + j[0]; }\n"}},
		 wants = {"main.slop:2:12: error: `ufill` takes `unsigned int *` for `x` in calls.h:6, and this `out cint` gives it an `int *`", "  help: Write `out cuint` for it, C's `unsigned int`."}},
		{name = "calls_out_string", run = false, main = "extern \"calls.h\" {\n  fn ufill(x: out string)\n}\nfn main() {\n  print(debug(ufill()))\n}\n",
		 files = {{"calls.h", "enum shade { DARK, LIGHT };\ntypedef unsigned short narrow_t;\n#define TWICE(x) ((x) * 2)\nstatic inline void writes(char *room) { room[0] = 'w'; }\nstatic inline int reads(const char *data) { return data[0]; }\nstatic inline void ufill(unsigned int *x) { *x = 7; }\nstatic inline long narrow(int n) { return n; }\nstatic inline int vsum(int n, ...) { return n; }\nstatic inline enum shade other(enum shade s) { return s == DARK ? LIGHT : DARK; }\nstatic inline narrow_t narrowed(narrow_t n) { return n; }\nstatic inline int many(const char *a, char *b, const char *c, const char *d, const char *e, const char *f, const char *g, const void *h, const unsigned char *i, const signed char *j) { return a[0] + b[0] + c[0] + d[0] + e[0] + f[0] + g[0] + *(const char *)h + i[0] + j[0]; }\n"}},
		 wants = {"main.slop:2:12: error: `ufill` takes `unsigned int *` for `x` in calls.h:6, and this `out string` gives it a `const char **`"}},
		{name = "calls_out_cuint", run = true, main = "extern \"calls.h\" {\n  fn ufill(x: out cuint)\n}\nfn main() {\n  print(debug(ufill()))\n}\n",
		 files = {{"calls.h", "enum shade { DARK, LIGHT };\ntypedef unsigned short narrow_t;\n#define TWICE(x) ((x) * 2)\nstatic inline void writes(char *room) { room[0] = 'w'; }\nstatic inline int reads(const char *data) { return data[0]; }\nstatic inline void ufill(unsigned int *x) { *x = 7; }\nstatic inline long narrow(int n) { return n; }\nstatic inline int vsum(int n, ...) { return n; }\nstatic inline enum shade other(enum shade s) { return s == DARK ? LIGHT : DARK; }\nstatic inline narrow_t narrowed(narrow_t n) { return n; }\nstatic inline int many(const char *a, char *b, const char *c, const char *d, const char *e, const char *f, const char *g, const void *h, const unsigned char *i, const signed char *j) { return a[0] + b[0] + c[0] + d[0] + e[0] + f[0] + g[0] + *(const char *)h + i[0] + j[0]; }\n"}},
		 wants = {"7\n"}},
	})
}

@(test)
a_name_c_or_the_compiler_keeps_is_said :: proc(t: ^testing.T) {
	externs_said(t, "kept", {
		{name = "kept_names", run = false, main = "extern \"kept.h\" checked {\n  fn sl_width(a: cint): cint\n  fn fn_width(a: cint): cint\n  fn lab_width(a: cint): cint\n  fn _width(a: cint): cint\n  fn width_t(a: cint): cint\n  fn width(a: cint): cint\n}\nfn main() {\n  print(\"${sl_width(1)} ${fn_width(1)} ${lab_width(1)} ${_width(1)} ${width_t(1)} ${width(1)}\")\n}\n",
		 files = {{"kept.h", "static inline int sl_width(int a) { return a; }\nstatic inline int fn_width(int a) { return a; }\nstatic inline int lab_width(int a) { return a; }\nstatic inline int _width(int a) { return a; }\nstatic inline int width_t(int a) { return a; }\nstatic inline int width(int a) { return a; }\n"}},
		 wants = {"main.slop:2:6: error: `sl_width` can't be declared here: C names that start with `sl_`, `fn_` or `lab_` are the runtime's and the compiler's own", "main.slop:3:6: error: `fn_width` can't be declared here: C names that start with `sl_`, `fn_` or `lab_` are the runtime's and the compiler's own", "main.slop:4:6: error: `lab_width` can't be declared here: C names that start with `sl_`, `fn_` or `lab_` are the runtime's and the compiler's own", "main.slop:5:6: error: `_width` can't be declared here: C keeps names that start with `_` or end in `_t` for itself", "main.slop:6:6: error: `width_t` can't be declared here: C keeps names that start with `_` or end in `_t` for itself", "  help: Call it from a `static inline` function with another name, in a header of your own, and declare that one."}},
	})
}

@(test)
the_wrong_externs_are_each_said :: proc(t: ^testing.T) {
	externs_said(t, "two", {
		{name = "two_wrong", run = false, main = "extern \"two.h\" checked {\n  type Thing = \"thing_t *\" drops takes_number\n  fn first(n: clong): cint\n  fn thing_new(): Thing?\n  fn second(x: out cint): clong\n}\nfn main() {\n  let (a, b) = second()\n  print(\"${first(1)} ${a} ${b} ${thing_new().isSome()}\")\n}\n",
		 files = {{"two.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline long first(int n) { return n; }\nstatic inline unsigned second(unsigned *x) { *x = 1; return 2; }\n"}},
		 wants = {"main.slop:2:34: error: `Thing` drops with `takes_number`, which takes `int` in two.h:4, and a `Thing` is `thing_t *`", "  help: What drops a `Thing` takes one `thing_t *` and returns nothing or a number.", "main.slop:3:12: error: `first` takes `int` for `n` in two.h:5, and this declares `clong`", "  help: Write `cint` for it, C's `int`.", "main.slop:3:23: error: `first` returns `long` in two.h:5, and this declares `cint`", "  help: Write `clong` for it, C's `long`.", "main.slop:5:13: error: `second` takes `unsigned int *` for `x` in two.h:6, and this `out cint` gives it an `int *`", "  help: Write `out cuint` for it, C's `unsigned int`.", "main.slop:5:27: error: `second` returns `unsigned int` in two.h:6, and this declares `clong`", "  help: Write `cuint` for it, C's `unsigned int`."}},
	})
}

@(test)
a_checked_struct_is_compared_with_its_header :: proc(t: ^testing.T) {
	externs_said(t, "cell", {
		{name = "cell_right", run = true, main = "extern \"cell.h\" checked {\n  type Cell = struct {\n    x: f32\n    n: clong\n    grid: cint[3]\n  }\n  fn cell_make(x: f32): Cell\n  fn cell_sum(c: pointer Cell): clong\n}\nfn main() {\n  let cell = cell_make(1.5)\n  print(\"${cell.x} ${cell.n} ${cell.grid} ${cell_sum(cell)}\")\n}\n",
		 files = {{"cell.h", "typedef struct { float x; long n; int grid[3]; char *note; const int fixed; } Cell;\nstatic inline Cell cell_make(float x) { return (Cell){x, 7, {1, 2, 3}, 0}; }\nstatic inline long cell_sum(const Cell *c) { return c->n + c->grid[0] + c->grid[1] + c->grid[2]; }\n"}},
		 wants = {"1.5 7 [1, 2, 3] 13\n"}},
		{name = "cell_wrong", run = false, main = "extern \"cell.h\" checked {\n  type Cell = struct {\n    x: float\n    n: cint\n    gone: cint\n    grid: cint[4]\n  }\n  fn cell_make(x: f32): Cell\n  fn cell_sum(c: pointer Cell): clong\n}\nfn main() {\n  let cell = cell_make(1.5)\n  print(\"${cell.x} ${cell.n} ${cell.grid} ${cell_sum(cell)}\")\n}\n",
		 files = {{"cell.h", "typedef struct { float x; long n; int grid[3]; char *note; const int fixed; } Cell;\nstatic inline Cell cell_make(float x) { return (Cell){x, 7, {1, 2, 3}, 0}; }\nstatic inline long cell_sum(const Cell *c) { return c->n + c->grid[0] + c->grid[1] + c->grid[2]; }\n"}},
		 wants = {"main.slop:3:5: error: `x` of `Cell` is `float` in cell.h:1, and this declares `float`, which is `double` in C", "  help: Write `f32` for it, C's `float`.", "main.slop:4:5: error: `n` of `Cell` is `long` in cell.h:1, and this declares `cint`", "  help: Write `clong` for it, C's `long`.", "main.slop:5:5: error: `Cell` in cell.h:1 has no field `gone`", "  help: Check the name against cell.h.", "main.slop:6:5: error: `grid` of `Cell` is an array of 3 in cell.h:1, and this declares 4"}},
		{name = "cell_unchecked", run = true, main = "extern \"cell.h\" {\n  type Cell = struct {\n    x: f32\n    n: int\n    grid: cint[3]\n  }\n  fn cell_make(x: f32): Cell\n  fn cell_sum(c: pointer Cell): clong\n}\nfn main() {\n  let cell = cell_make(1.5)\n  print(\"${cell.x} ${cell.n} ${cell.grid} ${cell_sum(cell)}\")\n}\n",
		 files = {{"cell.h", "typedef struct { float x; long n; int grid[3]; char *note; const int fixed; } Cell;\nstatic inline Cell cell_make(float x) { return (Cell){x, 7, {1, 2, 3}, 0}; }\nstatic inline long cell_sum(const Cell *c) { return c->n + c->grid[0] + c->grid[1] + c->grid[2]; }\n"}},
		 wants = {"1.5 7 [1, 2, 3] 13\n"}},
		{name = "cell_unchecked_wrong", run = false, main = "extern \"cell.h\" {\n  type Cell = struct {\n    x: float\n    n: cint\n    fixed: cint\n    grid: cint[4]\n  }\n  fn cell_make(x: f32): Cell\n  fn cell_sum(c: pointer Cell): clong\n}\nfn main() {\n  let cell = cell_make(1.5)\n  print(\"${cell.x} ${cell.n} ${cell.grid} ${cell_sum(cell)}\")\n}\n",
		 files = {{"cell.h", "typedef struct { float x; long n; int grid[3]; char *note; const int fixed; } Cell;\nstatic inline Cell cell_make(float x) { return (Cell){x, 7, {1, 2, 3}, 0}; }\nstatic inline long cell_sum(const Cell *c) { return c->n + c->grid[0] + c->grid[1] + c->grid[2]; }\n"}},
		 wants = {"main.slop:3:5: error: `x` of `Cell` is `float` in cell.h:1, and this declares `float`, which is `double` in C, which isn't its size or kind of number, so it would be copied wrong", "  help: Write `f32` for it, C's `float`.", "main.slop:4:5: error: `n` of `Cell` is `long` in cell.h:1, and this declares `cint`, which isn't its size or kind of number, so it would be copied wrong", "  help: Write `clong` for it, C's `long`.", "main.slop:5:5: error: `fixed` of `Cell` is `const` in cell.h:1, so nothing can be copied into it", "  help: Leave it out of the declaration, and C has it as zero.", "main.slop:6:5: error: `grid` of `Cell` is an array of 3 in cell.h:1, and this declares 4"}},
	})
}

@(test)
a_drop_no_block_declares_is_held_to_the_header :: proc(t: ^testing.T) {
	externs_said(t, "thing", {
		{name = "thing_drops_free", run = true, frees = true, main = "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops free\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"true true\n"}},
		{name = "thing_drops_thing_close", run = true, frees = true, main = "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops thing_close\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"true true\n"}},
		{name = "thing_unchecked_free", run = true, frees = true, main = "extern \"thing.h\" {\n  type Thing = \"thing_t *\" drops free\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"true true\n"}},
		{name = "thing_drops_takes_number", run = false, main = "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops takes_number\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"main.slop:2:34: error: `Thing` drops with `takes_number`, which takes `int` in thing.h:6, and a `Thing` is `thing_t *`", "  help: What drops a `Thing` takes one `thing_t *` and returns nothing or a number."}},
		{name = "thing_drops_takes_other", run = false, main = "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops takes_other\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"main.slop:2:34: error: `Thing` drops with `takes_other`, which takes `other_t *` in thing.h:7, and a `Thing` is `thing_t *`", "  help: What drops a `Thing` takes one `thing_t *` and returns nothing or a number."}},
		{name = "thing_drops_takes_two", run = false, main = "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops takes_two\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"main.slop:2:34: error: `Thing` drops with `takes_two`, and in thing.h:8 that takes 2 parameters, more than the one `Thing`, so there's nothing to pass it for the rest", "  help: Write a small C helper that takes one and calls `takes_two` with the rest, and drop with that."}},
		{name = "thing_drops_gone", run = false, main = "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops thing_gone\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"main.slop:2:34: error: `Thing` drops with `thing_gone`, which no `extern` block here declares, and thing.h doesn't declare either", "  help: Check the name against thing.h, or declare what drops a `Thing` in the block."}},
		{name = "thing_drops_gone_unchecked", run = false, main = "extern \"thing.h\" {\n  type Thing = \"thing_t *\" drops thing_gone\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"main.slop:2:34: error: `Thing` drops with `thing_gone`, which no `extern` block here declares, and thing.h doesn't declare either", "  help: Check the name against thing.h, or declare what drops a `Thing` in the block."}},
		{name = "thing_macro_declared", run = true, frees = true, main = "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops THING_FREE\n  type Other = \"other_t *\" drops free\n  fn THING_FREE(thing: Thing)\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"true true\n"}},
		{name = "thing_macro_undeclared", run = false, main = "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops THING_FREE\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n",
		 files = {{"thing.h", "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"}},
		 wants = {"main.slop:2:34: error: `Thing` drops with `THING_FREE`, which isn't a function in thing.h: it's a macro, which has no type a `checked` block can ask about", "  help: Declare it in the block, as `fn THING_FREE(value: Thing)`."}},
	})
}

@(test)
a_struct_kept_whole_is_held_to_the_header :: proc(t: ^testing.T) {
	externs_said(t, "cfg", {
		{name = "cfg_right", run = true, main = "extern \"cfg.h\" checked {\n  type Config = struct \"cfg_t\" { seen: clong, .. }\n  fn cfg_set(c: inout Config, width: u32)\n  fn cfg_width(c: pointer Config): u32\n}\n\nfn other(n: int): int {\n  return n + 1\n}\n\nfn main() {\n  let c = cfg_set(Config { seen: other(1) }, 640)\n  print(\"width after set: ${cfg_width(c)}, seen ${c.seen}\")\n}\n",
		 files = {{"cfg.h", "#include <stdint.h>\ntypedef struct { struct { uint32_t width; } private_impl; long seen; } cfg_t;\ntypedef struct dec_s dec_t;\nstatic inline void cfg_set(cfg_t *c, uint32_t width) { c->private_impl.width = width; c->seen += 1; }\nstatic inline uint32_t cfg_width(const cfg_t *c) { return c->private_impl.width; }\nstatic inline void dec_reset(dec_t *d) { (void)d; }\n"}},
		 wants = {"width after set: 640, seen 3\n"}},
		{name = "cfg_wrong", run = false, main = "extern \"cfg.h\" checked {\n  type Config = struct \"cfg_t\" { seen: cint, gone: cint, .. }\n  fn cfg_set(c: inout Config, width: u32)\n  fn cfg_width(c: pointer Config): u32\n}\n\nfn other(n: int): int {\n  return n + 1\n}\n\nfn main() {\n  let c = cfg_set(Config { seen: other(1), gone: 0 }, 640)\n  print(\"width after set: ${cfg_width(c)}, seen ${c.seen}\")\n}\n",
		 files = {{"cfg.h", "#include <stdint.h>\ntypedef struct { struct { uint32_t width; } private_impl; long seen; } cfg_t;\ntypedef struct dec_s dec_t;\nstatic inline void cfg_set(cfg_t *c, uint32_t width) { c->private_impl.width = width; c->seen += 1; }\nstatic inline uint32_t cfg_width(const cfg_t *c) { return c->private_impl.width; }\nstatic inline void dec_reset(dec_t *d) { (void)d; }\n"}},
		 wants = {"main.slop:2:34: error: `seen` of `Config` is `long` in cfg.h:2, and this declares `cint`", "  help: Write `clong` for it, C's `long`.", "main.slop:2:46: error: `cfg_t` in cfg.h:2 has no field `gone`", "  help: Check the name against cfg.h."}},
		{name = "cfg_incomplete", run = false, main = "extern \"cfg.h\" checked {\n  type Decoder = struct \"dec_t\" { .. }\n  fn dec_reset(d: inout Decoder)\n}\nfn main() {\n  let d = dec_reset(Decoder {})\n  print(debug(d))\n}\n",
		 files = {{"cfg.h", "#include <stdint.h>\ntypedef struct { struct { uint32_t width; } private_impl; long seen; } cfg_t;\ntypedef struct dec_s dec_t;\nstatic inline void cfg_set(cfg_t *c, uint32_t width) { c->private_impl.width = width; c->seen += 1; }\nstatic inline uint32_t cfg_width(const cfg_t *c) { return c->private_impl.width; }\nstatic inline void dec_reset(dec_t *d) { (void)d; }\n"}},
		 wants = {"main.slop:2:8: error: `Decoder` keeps C's `dec_t` whole, with `..`, and cfg.h only names that type: it doesn't say what's in it or how big it is", "  help: Make it an opaque type, `type Decoder = \"dec_t *\"`, which C allocates and C's own functions read and set."}},
	})
}

@(test)
a_drop_no_block_declares_says_what_is_wrong :: proc(t: ^testing.T) {
	externs_said(t, "d", {
		{name = "d_thing_free_int_checked", run = true, frees = true, main = "extern \"d.h\" checked {\n  type T = \"thing *\" drops thing_free_int\n  fn thing_new(): T?\n  fn thing_n(t: T): cint\n}\nfn main() {\n  let t = thing_new() else { return }\n  print(\"${thing_n(t)}\")\n}\n",
		 files = {{"d.h", "#include <stdlib.h>\ntypedef struct thing { int n; } thing;\nstatic inline thing *thing_new(void) { return calloc(1, sizeof(thing)); }\nstatic inline int thing_n(const thing *t) { return t->n; }\nstatic inline void thing_free2(thing *t, int flags) { (void)flags; free(t); }\nstatic inline thing *thing_free_ret(thing *t) { free(t); return NULL; }\nstatic inline int thing_free_int(thing *t) { free(t); return 0; }\nvoid thing_free_missing(thing *t);\n#define thing_free_macro(t) free(t)\n"}},
		 wants = {"0\n"}},
		{name = "d_thing_free_macro", run = true, frees = true, main = "extern \"d.h\" {\n  type T = \"thing *\" drops thing_free_macro\n  fn thing_new(): T?\n  fn thing_n(t: T): cint\n}\nfn main() {\n  let t = thing_new() else { return }\n  print(\"${thing_n(t)}\")\n}\n",
		 files = {{"d.h", "#include <stdlib.h>\ntypedef struct thing { int n; } thing;\nstatic inline thing *thing_new(void) { return calloc(1, sizeof(thing)); }\nstatic inline int thing_n(const thing *t) { return t->n; }\nstatic inline void thing_free2(thing *t, int flags) { (void)flags; free(t); }\nstatic inline thing *thing_free_ret(thing *t) { free(t); return NULL; }\nstatic inline int thing_free_int(thing *t) { free(t); return 0; }\nvoid thing_free_missing(thing *t);\n#define thing_free_macro(t) free(t)\n"}},
		 wants = {"0\n"}},
		{name = "d_thing_free2", run = false, main = "extern \"d.h\" {\n  type T = \"thing *\" drops thing_free2\n  fn thing_new(): T?\n  fn thing_n(t: T): cint\n}\nfn main() {\n  let t = thing_new() else { return }\n  print(\"${thing_n(t)}\")\n}\n",
		 files = {{"d.h", "#include <stdlib.h>\ntypedef struct thing { int n; } thing;\nstatic inline thing *thing_new(void) { return calloc(1, sizeof(thing)); }\nstatic inline int thing_n(const thing *t) { return t->n; }\nstatic inline void thing_free2(thing *t, int flags) { (void)flags; free(t); }\nstatic inline thing *thing_free_ret(thing *t) { free(t); return NULL; }\nstatic inline int thing_free_int(thing *t) { free(t); return 0; }\nvoid thing_free_missing(thing *t);\n#define thing_free_macro(t) free(t)\n"}},
		 wants = {"main.slop:2:28: error: `T` drops with `thing_free2`, and in d.h:5 that takes 2 parameters, more than the one `T`, so there's nothing to pass it for the rest", "  help: Write a small C helper that takes one and calls `thing_free2` with the rest, and drop with that."}},
		{name = "d_thing_free2_checked", run = false, main = "extern \"d.h\" checked {\n  type T = \"thing *\" drops thing_free2\n  fn thing_new(): T?\n  fn thing_n(t: T): cint\n}\nfn main() {\n  let t = thing_new() else { return }\n  print(\"${thing_n(t)}\")\n}\n",
		 files = {{"d.h", "#include <stdlib.h>\ntypedef struct thing { int n; } thing;\nstatic inline thing *thing_new(void) { return calloc(1, sizeof(thing)); }\nstatic inline int thing_n(const thing *t) { return t->n; }\nstatic inline void thing_free2(thing *t, int flags) { (void)flags; free(t); }\nstatic inline thing *thing_free_ret(thing *t) { free(t); return NULL; }\nstatic inline int thing_free_int(thing *t) { free(t); return 0; }\nvoid thing_free_missing(thing *t);\n#define thing_free_macro(t) free(t)\n"}},
		 wants = {"main.slop:2:28: error: `T` drops with `thing_free2`, and in d.h:5 that takes 2 parameters, more than the one `T`, so there's nothing to pass it for the rest", "  help: Write a small C helper that takes one and calls `thing_free2` with the rest, and drop with that."}},
		{name = "d_thing_free_macro_checked", run = false, main = "extern \"d.h\" checked {\n  type T = \"thing *\" drops thing_free_macro\n  fn thing_new(): T?\n  fn thing_n(t: T): cint\n}\nfn main() {\n  let t = thing_new() else { return }\n  print(\"${thing_n(t)}\")\n}\n",
		 files = {{"d.h", "#include <stdlib.h>\ntypedef struct thing { int n; } thing;\nstatic inline thing *thing_new(void) { return calloc(1, sizeof(thing)); }\nstatic inline int thing_n(const thing *t) { return t->n; }\nstatic inline void thing_free2(thing *t, int flags) { (void)flags; free(t); }\nstatic inline thing *thing_free_ret(thing *t) { free(t); return NULL; }\nstatic inline int thing_free_int(thing *t) { free(t); return 0; }\nvoid thing_free_missing(thing *t);\n#define thing_free_macro(t) free(t)\n"}},
		 wants = {"main.slop:2:28: error: `T` drops with `thing_free_macro`, which isn't a function in d.h: it's a macro, which has no type a `checked` block can ask about", "  help: Declare it in the block, as `fn thing_free_macro(value: T)`."}},
		{name = "d_thing_free_missing", run = false, main = "extern \"d.h\" {\n  type T = \"thing *\" drops thing_free_missing\n  fn thing_new(): T?\n  fn thing_n(t: T): cint\n}\nfn main() {\n  let t = thing_new() else { return }\n  print(\"${thing_n(t)}\")\n}\n",
		 files = {{"d.h", "#include <stdlib.h>\ntypedef struct thing { int n; } thing;\nstatic inline thing *thing_new(void) { return calloc(1, sizeof(thing)); }\nstatic inline int thing_n(const thing *t) { return t->n; }\nstatic inline void thing_free2(thing *t, int flags) { (void)flags; free(t); }\nstatic inline thing *thing_free_ret(thing *t) { free(t); return NULL; }\nstatic inline int thing_free_int(thing *t) { free(t); return 0; }\nvoid thing_free_missing(thing *t);\n#define thing_free_macro(t) free(t)\n"}},
		 wants = {"main.slop:2:28: error: `T` drops with `thing_free_missing`, which d.h:8 declares and nothing that's linked defines", "  help: `link` the C file or the library that has it."}},
		{name = "d_thing_free_ret_checked", run = false, main = "extern \"d.h\" checked {\n  type T = \"thing *\" drops thing_free_ret\n  fn thing_new(): T?\n  fn thing_n(t: T): cint\n}\nfn main() {\n  let t = thing_new() else { return }\n  print(\"${thing_n(t)}\")\n}\n",
		 files = {{"d.h", "#include <stdlib.h>\ntypedef struct thing { int n; } thing;\nstatic inline thing *thing_new(void) { return calloc(1, sizeof(thing)); }\nstatic inline int thing_n(const thing *t) { return t->n; }\nstatic inline void thing_free2(thing *t, int flags) { (void)flags; free(t); }\nstatic inline thing *thing_free_ret(thing *t) { free(t); return NULL; }\nstatic inline int thing_free_int(thing *t) { free(t); return 0; }\nvoid thing_free_missing(thing *t);\n#define thing_free_macro(t) free(t)\n"}},
		 wants = {"main.slop:2:28: error: `thing_free_ret` can't drop a `T`: in d.h:6 it returns `thing *`, and what a drop returns is thrown away, so a pointer it returned would never be freed", "  help: Write a small C helper that calls `thing_free_ret` and returns nothing, and drop with that."}},
	})
}

@(test)
a_struct_kept_whole_is_aligned_as_a_record_is :: proc(t: ^testing.T) {
	externs_said(t, "al", {
		// Aligned to 16, as a record is, it's kept, and C gets it where it can be: `vec_hidden` counts how far off it is.
		{name = "al_fits", run = true, release = true, main = "extern \"al.h\" {\n  type Vec = struct \"vec_t\" { x: i32, .. }\n  fn vec_fill(a: out Vec, v: cint)\n  fn vec_hidden(a: pointer Vec): cint\n}\nfn main() {\n  let kept: MutList<Vec> = MutList.empty()\n  for i in 0..9 { kept.push(vec_fill(i)) }\n  var sum = 0\n  for v in kept { sum += vec_hidden(v) + int(v.x) }\n  print(\"${sum}\")\n}\n",
		 files = {{"al.h", "#include <stdint.h>\n#include <stdalign.h>\ntypedef struct { alignas(64) int32_t x; int32_t hidden; } line_t;\ntypedef struct { alignas(16) int32_t x; int32_t hidden; } vec_t;\nstatic inline void line_fill(line_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int line_hidden(const line_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(line_t)); }\nstatic inline void vec_fill(vec_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int vec_hidden(const vec_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(vec_t)); }\n"}},
		 wants = {"108\n"}},
		{name = "al_fits_checked", run = true, release = true, main = "extern \"al.h\" checked {\n  type Vec = struct \"vec_t\" { x: i32, .. }\n  fn vec_fill(a: out Vec, v: cint)\n  fn vec_hidden(a: pointer Vec): cint\n}\nfn main() {\n  let kept: MutList<Vec> = MutList.empty()\n  for i in 0..9 { kept.push(vec_fill(i)) }\n  var sum = 0\n  for v in kept { sum += vec_hidden(v) + int(v.x) }\n  print(\"${sum}\")\n}\n",
		 files = {{"al.h", "#include <stdint.h>\n#include <stdalign.h>\ntypedef struct { alignas(64) int32_t x; int32_t hidden; } line_t;\ntypedef struct { alignas(16) int32_t x; int32_t hidden; } vec_t;\nstatic inline void line_fill(line_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int line_hidden(const line_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(line_t)); }\nstatic inline void vec_fill(vec_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int vec_hidden(const vec_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(vec_t)); }\n"}},
		 wants = {"108\n"}},
		{name = "al_over", run = false, main = "extern \"al.h\" {\n  type Line = struct \"line_t\" { x: i32, .. }\n  fn line_fill(a: out Line, v: cint)\n  fn line_hidden(a: pointer Line): cint\n}\nfn main() {\n  let kept: MutList<Line> = MutList.empty()\n  for i in 0..9 { kept.push(line_fill(i)) }\n  var sum = 0\n  for v in kept { sum += line_hidden(v) + int(v.x) }\n  print(\"${sum}\")\n}\n",
		 files = {{"al.h", "#include <stdint.h>\n#include <stdalign.h>\ntypedef struct { alignas(64) int32_t x; int32_t hidden; } line_t;\ntypedef struct { alignas(16) int32_t x; int32_t hidden; } vec_t;\nstatic inline void line_fill(line_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int line_hidden(const line_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(line_t)); }\nstatic inline void vec_fill(vec_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int vec_hidden(const vec_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(vec_t)); }\n"}},
		 wants = {"main.slop:2:8: error: al.h:3 aligns `line_t`, which `Line` keeps whole with `..`, to 64 bytes, more than a record here is aligned to, so C would get one at an address it can't be at", "  help: Make it an opaque type, `type Line = \"line_t *\"`, which C allocates where it has to be, with `drops` naming what frees one."}},
		{name = "al_over_checked", run = false, main = "extern \"al.h\" checked {\n  type Line = struct \"line_t\" { x: i32, .. }\n  fn line_fill(a: out Line, v: cint)\n  fn line_hidden(a: pointer Line): cint\n}\nfn main() {\n  let kept: MutList<Line> = MutList.empty()\n  for i in 0..9 { kept.push(line_fill(i)) }\n  var sum = 0\n  for v in kept { sum += line_hidden(v) + int(v.x) }\n  print(\"${sum}\")\n}\n",
		 files = {{"al.h", "#include <stdint.h>\n#include <stdalign.h>\ntypedef struct { alignas(64) int32_t x; int32_t hidden; } line_t;\ntypedef struct { alignas(16) int32_t x; int32_t hidden; } vec_t;\nstatic inline void line_fill(line_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int line_hidden(const line_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(line_t)); }\nstatic inline void vec_fill(vec_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int vec_hidden(const vec_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(vec_t)); }\n"}},
		 wants = {"main.slop:2:8: error: al.h:3 aligns `line_t`, which `Line` keeps whole with `..`, to 64 bytes, more than a record here is aligned to, so C would get one at an address it can't be at", "  help: Make it an opaque type, `type Line = \"line_t *\"`, which C allocates where it has to be, with `drops` naming what frees one."}},
	})
}

@(test)
what_a_struct_keeps_whole_is_a_struct :: proc(t: ^testing.T) {
	externs_said(t, "k", {
		{name = "k_union_whole", run = true, main = "extern \"k.h\" {\n  type U = struct \"un_t\" { .. }\n  fn un_set(u: inout U, i: cint)\n  fn un_get(u: pointer U): cint\n}\nfn main() {\n  print(\"${un_get(un_set(U {}, 7))}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"7\n"}},
		{name = "k_union_field", run = false, main = "extern \"k.h\" {\n  type U = struct \"un_t\" { i: cint, .. }\n  fn un_get(u: pointer U): cint\n}\nfn main() {\n  print(\"${un_get(U { i: 7 })}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `un_t` is a union in k.h:4, whose members share their bytes, so the fields `U` names would be written over each other", "  help: Name none and keep it whole, `struct \"un_t\" { .. }`, and read and set it through C's own functions."}},
		{name = "k_whole_int", run = false, main = "extern \"k.h\" {\n  type I = struct \"int\" { .. }\n  fn int_get(i: I): cint\n}\nfn main() {\n  print(\"${int_get(I {})}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `int` isn't a struct in k.h: it's a number, so `I` can't be one", "  help: A number has a type of its own here, as `type I = int \"int\"`."}},
		{name = "k_whole_enum", run = false, main = "extern \"k.h\" {\n  type E = struct \"en_t\" { .. }\n  fn en_get(e: E): cint\n}\nfn main() {\n  print(\"${en_get(E {})}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `en_t` isn't a struct in k.h: it's `unsigned int`, so `E` can't be one", "  help: A number has a type of its own here, as `type E = int \"en_t\"`."}},
		{name = "k_whole_pointer", run = false, main = "extern \"k.h\" {\n  type P = struct \"thing *\" { .. }\n  fn thing_get(t: P): cint\n}\nfn main() {\n  print(\"${thing_get(P {})}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `thing *` isn't a struct in k.h: it's a pointer, so `P` can't be one that's copied whole", "  help: A pointer is an opaque type here, as `type P = \"thing *\"`."}},
		{name = "k_whole_array", run = false, main = "extern \"k.h\" {\n  type A = struct \"arr_t\" { .. }\n  fn arr_set(a: inout A)\n}\nfn main() {\n  print(\"${debug(arr_set(A {}))}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `A` keeps C's `arr_t` whole, with `..`, and k.h makes that type an array: C passes one as a pointer to its first item, never by value", "  help: Declare the struct it's an array of, by that struct's own name in C, as `type A = struct \"...\" { .. }`. Passed as `pointer`, `out` or `inout`, it's what C's functions take."}},
		{name = "k_union_whole_checked", run = true, main = "extern \"k.h\" checked {\n  type U = struct \"un_t\" { .. }\n  fn un_set(u: inout U, i: cint)\n  fn un_get(u: pointer U): cint\n}\nfn main() {\n  print(\"${un_get(un_set(U {}, 7))}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"7\n"}},
		{name = "k_union_field_checked", run = false, main = "extern \"k.h\" checked {\n  type U = struct \"un_t\" { i: cint, .. }\n  fn un_get(u: pointer U): cint\n}\nfn main() {\n  print(\"${un_get(U { i: 7 })}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `un_t` is a union in k.h:4, whose members share their bytes, so the fields `U` names would be written over each other", "  help: Name none and keep it whole, `struct \"un_t\" { .. }`, and read and set it through C's own functions."}},
		{name = "k_whole_int_checked", run = false, main = "extern \"k.h\" checked {\n  type I = struct \"int\" { .. }\n  fn int_get(i: I): cint\n}\nfn main() {\n  print(\"${int_get(I {})}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `int` isn't a struct in k.h: it's a number, so `I` can't be one", "  help: A number has a type of its own here, as `type I = int \"int\"`."}},
		{name = "k_whole_enum_checked", run = false, main = "extern \"k.h\" checked {\n  type E = struct \"en_t\" { .. }\n  fn en_get(e: E): cint\n}\nfn main() {\n  print(\"${en_get(E {})}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `en_t` isn't a struct in k.h: it's `unsigned int`, so `E` can't be one", "  help: A number has a type of its own here, as `type E = int \"en_t\"`."}},
		{name = "k_whole_pointer_checked", run = false, main = "extern \"k.h\" checked {\n  type P = struct \"thing *\" { .. }\n  fn thing_get(t: P): cint\n}\nfn main() {\n  print(\"${thing_get(P {})}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `thing *` isn't a struct in k.h: it's a pointer, so `P` can't be one that's copied whole", "  help: A pointer is an opaque type here, as `type P = \"thing *\"`."}},
		{name = "k_whole_array_checked", run = false, main = "extern \"k.h\" checked {\n  type A = struct \"arr_t\" { .. }\n  fn arr_set(a: inout A)\n}\nfn main() {\n  print(\"${debug(arr_set(A {}))}\")\n}\n",
		 files = {{"k.h", "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"}},
		 wants = {"main.slop:2:8: error: `A` keeps C's `arr_t` whole, with `..`, and k.h makes that type an array: C passes one as a pointer to its first item, never by value", "  help: Declare the struct it's an array of, by that struct's own name in C, as `type A = struct \"...\" { .. }`. Passed as `pointer`, `out` or `inout`, it's what C's functions take."}},
	})
}

// C that's given the program's own strings, and returns some, for the test below.
@(private = "file")
WHOLE_H :: "#include \"sloppy.h\"\nint64_t take(const SlString *text);\nSlString *make(void);\nconst SlString *lend(void);\nvoid left(SlString **text);\nvoid let_go(const char *text);\n"
@(private = "file")
WHOLE_C :: "#include \"lib.h\"\nint64_t take(const SlString *text) { return text->len; }\nSlString *make(void) { return sl_string_copy(\"made\", 4); }\nconst SlString *lend(void) { return NULL; }\nvoid left(SlString **text) { *text = NULL; }\nvoid let_go(const char *text) { (void)text; }\n"

@(test)
a_string_c_takes_whole_is_held_to_the_header :: proc(t: ^testing.T) {
	files := [][2]string{{"lib.h", WHOLE_H}, {"lib.c", WHOLE_C}}
	externs_said(t, "whole", {
		{name = "whole_unchecked", run = false, main = "link \"lib.c\"\nextern \"lib.h\" {\n  fn take(text: string): int\n  fn make(): string?\n}\nfn main() { }\n", files = files,
		 wants = {"main.slop:3:11: error: `take` takes `const SlString *` for `text` in lib.h:2, and only a `checked` block can pass one", "  help: Write `extern \"lib.h\" checked { ... }`. The whole block is then compared with the header.", "main.slop:4:14: error: `make` returns `SlString *` in lib.h:3, and only a `checked` block can take one"}},
		{name = "whole_wrong", run = false, main = "link \"lib.c\"\nextern \"lib.h\" checked {\n  fn take(text: int): int\n  fn make(): bool\n  fn lend(): string\n  fn left(text: out string)\n}\nfn main() { }\n", files = files,
		 wants = {"main.slop:3:11: error: `take` takes `const SlString *` for `text` in lib.h:2, and this declares `int`, which is `int64_t` in C", "main.slop:4:14: error: `make` returns `SlString *` in lib.h:3, and this declares `bool`", "  help: Write `string` for it, or `Bytes` if it isn't text.", "main.slop:5:14: error: `lend` returns `const SlString *` in lib.h:4, and the program needs one of its own", "  help: Return an `SlString *`. If C keeps it too, call `sl_retain` on it first.", "main.slop:6:11: error: `left` takes `SlString **` for `text` in lib.h:5, and this `out string` gives it a `const char **`", "  help: Return the string from the function instead. In an `out`, C can only leave a `char *`."}},
		{name = "whole_lent", run = false, main = "link \"lib.c\"\nextern \"lib.h\" checked {\n  fn take(text: pointer Bytes): int\n  fn make()\n}\nfn main() { }\n", files = files,
		 wants = {"main.slop:3:11: error: `take` takes `const SlString *` for `text` in lib.h:2, and this `pointer Bytes` gives it only the bytes", "  help: Write `Bytes`, without `pointer`.", "main.slop:4:6: error: `make` returns `SlString *` in lib.h:3, and this declares no result, so what it returns would be dropped", "  help: In a `checked` block what C returns is declared: write `: string`, C's `SlString *`."}},
		{name = "whole_blocking", run = false, main = "link \"lib.c\"\nextern \"lib.h\" checked {\n  blocking fn make(): string\n}\nfn main() { }\n", files = files,
		 wants = {"main.slop:3:23: error: `make` returns `SlString *` in lib.h:3, and a `blocking` function can't return one", "  help: Return a `char *`, and name what frees it, as in `string frees free`. A `blocking` function runs on a thread that can't make the program's strings."}},
		{name = "whole_blocking_bytes", run = false, main = "link \"lib.c\"\nextern \"lib.h\" checked {\n  blocking fn make(): Bytes?\n}\nfn main() { }\n", files = files,
		 wants = {"main.slop:3:23: error: `make` returns `SlString *` in lib.h:3, and a `blocking` function can't return one", "  help: Return an `SlBytes` from `sl_bytes_alloc`. A `blocking` function runs on a thread that can't make the program's `Bytes`."}},
		{name = "whole_frees", run = false, main = "link \"lib.c\"\nextern \"lib.h\" checked {\n  fn let_go(text: string)\n  fn make(): string frees let_go\n}\nfn main() { }\n", files = files,
		 wants = {"main.slop:4:27: error: `make` returns `SlString *` in lib.h:3, and `let_go` can't free one", "  help: Leave out `frees let_go`. The program lets go of this string itself."}},
		{name = "whole_macro", run = false, main = "extern \"mac.h\" checked {\n  fn MADE(): string\n}\nfn main() { print(MADE()) }\n", files = {{"mac.h", "#include \"sloppy.h\"\n#define MADE() sl_string_copy(\"made\", 4)\n"}},
		 wants = {"main.slop:2:14: error: `MADE` is a macro in mac.h that gives `struct SlString *`, and this declares `string`, which is `const char *` in C", "  help: Call it from a `static inline` function, in a header of your own, and declare that one. A macro has no types, so it can't return an `SlString *`."}},
	})
}

@(test)
a_lent_field_is_held_to_the_header :: proc(t: ^testing.T) {
	externs_said(t, "span", {
		{name = "span_right", run = true, main = "extern \"span.h\" checked {\n  type Span = struct \"span_t\" {\n    ptr: pointer MutBytes\n    len: csize = lengthOf ptr\n    at: clong\n  }\n  type View = struct \"view_t\" {\n    ptr: pointer Bytes\n    len: culonglong = lengthOf ptr\n  }\n  fn span_first(s: Span): cint\n  fn span_fill(s: inout Span)\n  fn view_first(v: View): cint\n}\nfn main() {\n  let room = MutBytes.zeroed(3)\n  let filled = span_fill(Span { ptr: room, at: 0 })\n  print(\"${span_first(filled)} ${filled.at} ${room.at(2)} ${view_first(View { ptr: room.freeze() })}\")\n}\n",
		 files = {{"span.h", "#include <stddef.h>\n#include <stdint.h>\ntypedef struct { uint8_t *ptr; size_t len; long at; } span_t;\ntypedef struct { const void *ptr; unsigned long long len; } view_t;\nstatic inline int span_first(span_t s) { return s.len > 0 ? s.ptr[0] : -1; }\nstatic inline void span_fill(span_t *s) { for (size_t i = 0; i < s->len; i++) s->ptr[i] = 9; s->at = (long)s->len; }\nstatic inline int view_first(view_t v) { return v.len > 0 ? *(const unsigned char *)v.ptr : -1; }\n"}},
		 wants = {"9 3 9 9\n"}},
		{name = "span_wrong", run = false, main = "extern \"span.h\" checked {\n  type Span = struct \"span_t\" {\n    ptr: pointer Bytes\n    len: culonglong = lengthOf ptr\n    at: clong\n  }\n  type View = struct \"view_t\" {\n    ptr: pointer Bytes\n    len: culonglong = lengthOf ptr\n  }\n  fn span_first(s: Span): cint\n  fn span_fill(s: inout Span)\n  fn view_first(v: View): cint\n}\nfn main() {\n  let room = MutBytes.zeroed(3)\n  let filled = span_fill(Span { ptr: room.freeze(), at: 0 })\n  print(\"${span_first(filled)} ${filled.at} ${filled.ptr.at(2)} ${view_first(View { ptr: room.freeze() })}\")\n}\n",
		 files = {{"span.h", "#include <stddef.h>\n#include <stdint.h>\ntypedef struct { uint8_t *ptr; size_t len; long at; } span_t;\ntypedef struct { const void *ptr; unsigned long long len; } view_t;\nstatic inline int span_first(span_t s) { return s.len > 0 ? s.ptr[0] : -1; }\nstatic inline void span_fill(span_t *s) { for (size_t i = 0; i < s->len; i++) s->ptr[i] = 9; s->at = (long)s->len; }\nstatic inline int view_first(view_t v) { return v.len > 0 ? *(const unsigned char *)v.ptr : -1; }\n"}},
		 wants = {"main.slop:3:5: error: `ptr` of `Span` is `uint8_t *`, which is `unsigned char *` in span.h:3, so C may write through it, and a `Bytes` can't change", "  help: Write `pointer MutBytes` for it, and lend a `MutBytes`: `data.toMut()` copies a `Bytes` into one.", "main.slop:4:5: error: `len` of `span_t` is `size_t`, which is `unsigned long` in span.h:3, and this declares `culonglong`", "  help: Write `csize` for it, C's `size_t`."}},
		{name = "span_unchecked", run = true, main = "extern \"span.h\" {\n  type Span = struct \"span_t\" {\n    ptr: pointer Bytes\n    len: culonglong = lengthOf ptr\n    at: clong\n  }\n  type View = struct \"view_t\" {\n    ptr: pointer Bytes\n    len: culonglong = lengthOf ptr\n  }\n  fn span_first(s: Span): cint\n  fn span_fill(s: inout Span)\n  fn view_first(v: View): cint\n}\nfn main() {\n  let room = MutBytes.zeroed(3)\n  let filled = span_fill(Span { ptr: room.freeze(), at: 0 })\n  print(\"${span_first(filled)} ${filled.at} ${filled.ptr.at(2)} ${view_first(View { ptr: room.freeze() })}\")\n}\n",
		 files = {{"span.h", "#include <stddef.h>\n#include <stdint.h>\ntypedef struct { uint8_t *ptr; size_t len; long at; } span_t;\ntypedef struct { const void *ptr; unsigned long long len; } view_t;\nstatic inline int span_first(span_t s) { return s.len > 0 ? s.ptr[0] : -1; }\nstatic inline void span_fill(span_t *s) { for (size_t i = 0; i < s->len; i++) s->ptr[i] = 9; s->at = (long)s->len; }\nstatic inline int view_first(view_t v) { return v.len > 0 ? *(const unsigned char *)v.ptr : -1; }\n"}},
		 wants = {"9 3 9 0\n"}},
		{name = "span_unchecked_wrong", run = false, main = "extern \"span.h\" {\n  type Span = struct \"span_t\" {\n    ptr: pointer Bytes\n    len: cint = lengthOf ptr\n    at: clong\n    gone: cint = lengthOf ptr\n  }\n  type View = struct \"view_t\" {\n    ptr: pointer Bytes\n    len: cint = lengthOf ptr\n  }\n  fn span_first(s: Span): cint\n  fn span_fill(s: inout Span)\n  fn view_first(v: View): cint\n}\nfn main() {\n  let room = MutBytes.zeroed(3)\n  let filled = span_fill(Span { ptr: room.freeze(), at: 0 })\n  print(\"${span_first(filled)} ${filled.at} ${filled.ptr.at(2)} ${view_first(View { ptr: room.freeze() })}\")\n}\n",
		 files = {{"span.h", "#include <stddef.h>\n#include <stdint.h>\ntypedef struct { uint8_t *ptr; size_t len; long at; } span_t;\ntypedef struct { const void *ptr; unsigned long long len; } view_t;\nstatic inline int span_first(span_t s) { return s.len > 0 ? s.ptr[0] : -1; }\nstatic inline void span_fill(span_t *s) { for (size_t i = 0; i < s->len; i++) s->ptr[i] = 9; s->at = (long)s->len; }\nstatic inline int view_first(view_t v) { return v.len > 0 ? *(const unsigned char *)v.ptr : -1; }\n"}},
		 wants = {"main.slop:4:5: error: `len` of `span_t` is `size_t`, which is `unsigned long` in span.h:3, and this declares `cint`, which isn't its size or kind of number, so it would be copied wrong", "  help: Write `csize` for it, C's `size_t`.", "main.slop:6:5: error: `span_t` in span.h:3 has no field `gone`", "  help: Check the name against span.h.", "main.slop:10:5: error: `len` of `view_t` is `unsigned long long` in span.h:4, and this declares `cint`, which isn't its size or kind of number, so it would be copied wrong", "  help: Write `culonglong` for it, C's `unsigned long long`."}},
		{name = "span_not_pointer", run = false, main = "extern \"span.h\" {\n  type Span = struct \"span_t\" {\n    at: pointer MutBytes\n  }\n  fn span_first(s: Span): cint\n}\nfn main() {\n  print(\"${span_first(Span { at: MutBytes.zeroed(1) })}\")\n}\n",
		 files = {{"span.h", "#include <stddef.h>\n#include <stdint.h>\ntypedef struct { uint8_t *ptr; size_t len; long at; } span_t;\ntypedef struct { const void *ptr; unsigned long long len; } view_t;\nstatic inline int span_first(span_t s) { return s.len > 0 ? s.ptr[0] : -1; }\nstatic inline void span_fill(span_t *s) { for (size_t i = 0; i < s->len; i++) s->ptr[i] = 9; s->at = (long)s->len; }\nstatic inline int view_first(view_t v) { return v.len > 0 ? *(const unsigned char *)v.ptr : -1; }\n"}},
		 wants = {"main.slop:3:5: error: `at` of `Span` is `long` in span.h:3, which isn't a pointer to bytes, so a buffer can't be lent to it, as this `pointer MutBytes` is", "  help: A buffer is lent to C's `uint8_t *`, `char *` or `void *`, `const` or not."}},
	})
}

@(test)
a_checked_macro_is_said_at_its_declaration :: proc(t: ^testing.T) {
	externs_said(t, "mac", {
		{name = "mac_wrong_result", run = false, main = "extern \"m.h\" checked {\n  fn TWICE(x: cint): string\n}\nfn main() {\n  print(TWICE(2))\n}\n",
		 files = {{"m.h", "#define TWICE(x) ((x) * 2)\n#define NAME(x) ((x) ? \"y\" : \"n\")\n"}},
		 wants = {"main.slop:2:22: error: `TWICE` is a macro in m.h that gives `int`, and this declares `string`, which is `const char *` in C", "  help: Write `cint` for it, C's `int`."}},
		{name = "mac_wrong_param", run = false, main = "extern \"m.h\" checked {\n  fn TWICE(x: string): cint\n}\nfn main() {\n  let a = \"a\"\n  print(\"${TWICE(a)}\")\n}\n",
		 files = {{"m.h", "#define TWICE(x) ((x) * 2)\n#define NAME(x) ((x) ? \"y\" : \"n\")\n"}},
		 wants = {"main.slop:2:6: error: `TWICE` is a macro in m.h, and what it expands to doesn't take what this declares", "  help: A macro has no types to compare: declare the C types its expansion takes and gives, as `cint` for an `int`."}},
		{name = "mac_no_result", run = false, main = "extern \"m.h\" checked {\n  fn NAME(x: cint)\n}\nfn main() {\n  NAME(1)\n}\n",
		 files = {{"m.h", "#define TWICE(x) ((x) * 2)\n#define NAME(x) ((x) ? \"y\" : \"n\")\n"}},
		 wants = {"main.slop:2:6: error: `NAME` is a macro in m.h that gives `char *`, and this declares no result", "  help: In a `checked` block what C gives back is declared: declare a result that's C's `char *`."}},
		// Each wrong one in a block is said, and not only the first.
		{name = "mac_three_wrong", run = false, main = "extern \"m.h\" checked {\n  fn TWICE(x: cint): string\n  fn NAME(x: cint)\n  fn THRICE(x: string): cint\n}\nfn main() {\n  print(TWICE(2))\n  NAME(1)\n  print(\"${THRICE(\"a\")}\")\n}\n",
		 files = {{"m.h", "#define TWICE(x) ((x) * 2)\n#define NAME(x) ((x) ? \"y\" : \"n\")\n#define THRICE(x) ((x) * 3)\n"}},
		 wants = {"main.slop:2:22: error: `TWICE` is a macro in m.h that gives `int`, and this declares `string`, which is `const char *` in C", "main.slop:3:6: error: `NAME` is a macro in m.h that gives `char *`, and this declares no result",
		          "main.slop:4:6: error: `THRICE` is a macro in m.h, and what it expands to doesn't take what this declares", "3 errors"}},
		{name = "mac_right", run = true, main = "extern \"m.h\" checked {\n  fn TWICE(x: cint): cint\n  fn NAME(x: cint): string\n}\nfn main() {\n  print(\"${TWICE(4)} ${NAME(1)}\")\n}\n",
		 files = {{"m.h", "#define TWICE(x) ((x) * 2)\n#define NAME(x) ((x) ? \"y\" : \"n\")\n"}},
		 wants = {"8 y\n"}},
	})
}
