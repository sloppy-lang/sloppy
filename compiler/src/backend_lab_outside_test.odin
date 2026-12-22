#+build linux
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

// A check that isn't written as C has to be refused wherever the C compiler would have complained, or it would say nothing of a wrong `extern`.
@(test)
lab_outside_checks_refuse :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	shared := cc_prepare(`
typedef long int64_t; typedef int int32_t; typedef unsigned char uint8_t;
typedef struct Db Db; typedef struct Other Other;
int64_t whole(int64_t a); int narrow(int a); void nothing(void); _Bool truth(Db *d);
const char *text(const char *s); char *made(void); void let_go(void *p); void two(void *p, int n);
int64_t fills(int64_t *out); int64_t fills_unsigned(unsigned long *out);
int64_t reads(const uint8_t *p); int64_t writes(uint8_t *p);
Db *opens(void); const Db *lends(void); int64_t more(int64_t a, ...); int64_t old();
Db incomplete(Db value);
double long amount(void); long double price(void); void consume(int *);
__attribute__((weak)) int64_t maybe(void);
int64_t behind(int64_t a);
#define behind(a) narrow(a)
#define alias whole
#define nested alias
#define expression (whole)
`, nil)
	if !testing.expect(t, shared != nil) do return
	Case :: struct {ask: string, yes: bool}
	cases := [?]Case{
		{"whole\tint64_t\t\tTint64_t", true},
		{"whole\tint64_t\t\tTint32_t", true}, // nothing is lost
		{"whole\tint32_t\t\tTint64_t", false},
		{"whole\tint64_t\t", false},
		{"whole\tint64_t\t\tTint64_t\tTint64_t", false},
		{"whole\tint64_t\t\tTDb *", false},
		{"whole\tvoid\t\tTint64_t", false},
		{"narrow\tint32_t\t\tTint32_t", true},
		{"narrow\tint32_t\t\tTint64_t", false},
		{"nothing\tvoid\t", true},
		{"nothing\tint64_t\t", false},
		{"truth\t_Bool\t\tTDb *", true},
		{"truth\tint32_t\t\tTDb *", false},
		{"truth\t_Bool\t\tTOther *", false},
		{"truth\t_Bool\t\tTconst Db *", false},
		{"text\tconst char *|char *\t\tTchar *", true},
		{"text\tchar *\t\tTchar *", false},
		{"made\tconst char *|char *\tlet_go", true},
		{"made\tconst char *|char *\ttwo", false},
		{"made\tconst char *|char *\tnowhere", false},
		{"fills\tint64_t\t\tSint64_t *", true},
		{"fills\tint64_t\t\tSint32_t *", false},
		{"fills_unsigned\tint64_t\t\tSint64_t *", false},
		{"reads\tint64_t\t\tBunsigned char *", true},
		{"writes\tint64_t\t\tBunsigned char *", false},
		{"writes\tint64_t\t\tTunsigned char *", true},
		{"opens\tDb *|const Db *\t", true},
		{"lends\tDb *|const Db *\t", true},
		{"lends\tDb *\t", false},
		{"opens\tOther *|const Other *\t", false},
		{"more\tint64_t\t\tTint64_t\tTint32_t", true},
		{"more\tint64_t\t", false},
		{"old\tint64_t\t", false},
		{"maybe\tint64_t\t", false},
		{"behind\tint64_t\t\tTint64_t", false},
		{"nowhere\tint64_t\t", false},
		{"whole\tNowhere *\t\tTint64_t", false},
		{"whole\tint64_t\t\tTint64_t extra", false},
		{"incomplete\tDb\t\tWDb", false},
		{"amount\tdouble\t", false},
		{"price\tdouble\t", false},
		{"consume\tvoid\t\tTint (*)", false},
		{"alias\tint64_t\t\tTint64_t", true},
		{"alias\tint32_t\t\tTint64_t", false},
		{"nested\tint64_t\t\tTint64_t", false},
		{"expression\tint64_t\t\tTint64_t", false},
		{"whole", false},
	}
	// One after another, as one that's refused mustn't change what the next is told, and the other way round.
	reader: ^CC
	for c in cases do testing.expectf(t, cc_outside_check(&reader, shared, c.ask) == c.yes, "%q", c.ask)
	#reverse for c in cases do testing.expectf(t, cc_outside_check(&reader, shared, c.ask) == c.yes, "the other way: %q", c.ask)
}

// No calls reach these declarations. They still need to be checked, and a
// header edit must invalidate the answer even with the same program and cache.
// goes with the C path: the checks left to the C compiler. extern_said_test.odin has what a strict build says of a declaration nothing calls.
@(test)
lab_checks_unused_user_externs :: proc(t: ^testing.T) {
	if !lab_forward_native_supported() do return
	old, early, apart, layout, shared := lab_enabled, lab_early, positions_apart, c_layout, cc_early
	defer lab_enabled, lab_early, positions_apart, c_layout, cc_early = old, early, apart, layout, shared
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	os.set_env("SLOPPY_SPLIT_BYTES", "300")
	lab_enabled, lab_early, positions_apart = true, true, true
	dir :: "build/lab_user_checks"
	defer os.remove_all(dir)
	write_program(t, dir, {{"main.slop", `extern "api.h" checked {
  fn whole(x: int): int
  fn other(x: int): int
  const LIMIT: cint
  type Handle = "int inline *"
  fn consume(h: Handle)
}
fn main() { print("ok") }
`}})
	file := load_file(dir + "/main.slop")
	check_program(file)
	if !testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file)) do return
	source := generate_c(file, .Program)
	testing.expect(t, !strings.contains(source, "sl_extern_check_"))
	checks := c_layout.outside[:]
	header :: "typedef long int64_t;\n#define LIMIT 4\nint64_t whole(int64_t);\nvoid consume(int *);\n"
	for other, i in ([]string{"int64_t other(int64_t);", "int other(int64_t);", "#define other(x) whole(x)", "int64_t other(int64_t);"}) {
		left := lab_outside_settle(nil, checks, strings.concatenate({header, other}), dir)
		text := outside_text(left)
		testing.expect(t, strings.contains(text, "LIMIT") && !strings.contains(text, "(void)whole("))
		testing.expect(t, strings.contains(text, "(void)consume("))
		testing.expect(t, strings.contains(text, "(void)other(") == (i == 1 || i == 2))
		if i == 1 do testing.expect(t, strings.contains(text, "#line 3 ") && strings.contains(text, "main.slop"))
	}
	// Without a readable header no declaration can be discharged.
	text := outside_text(lab_outside_settle(nil, checks, "", dir))
	testing.expect(t, strings.contains(text, "(void)whole(") && strings.contains(text, "(void)other("))
}
