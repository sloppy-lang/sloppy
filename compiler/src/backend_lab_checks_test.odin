#+build linux
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// No check of a call into other C is taken that clang wouldn't take: each of these types passed for each, and given back for each, in every form
// `extern_checks` writes. What's refused that clang takes only has clang read the checks, but the common ones are to be taken.
@(test)
checks_taken_are_ones_clang_takes :: proc(t: ^testing.T) {
	when ODIN_ARCH != .amd64 do return
	else {
		cc_plugin = os.get_env("SLOPPY_LAB_PLUGIN", context.allocator)
		if cc_plugin == "" do return
		temp := os.get_env("TMPDIR", context.allocator)
		work := fmt.aprintf("%s/sloppy-lab-checks-%d", temp != "" ? temp : "/tmp", os.get_pid())
		if !testing.expect(t, os.make_directory(work) == nil) do return
		defer os.remove_all(work)
		HEAD :: `#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <sys/types.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
typedef struct Thing Thing; typedef struct Thing *ThingRef; typedef const struct Thing *ThingView;
struct Other { int a; }; typedef struct Other Other; typedef const Other FixedOther;
typedef struct { int a; } Unnamed; typedef union { int a; float b; } Either;
typedef enum { RED, GREEN } Colour; enum Signed { LESS = -1, MORE }; typedef enum Signed Signed;
typedef int (*Back)(void *, int); typedef int (*BackConst)(const void *, int); typedef void Run(int);
typedef const char *Text; typedef char *const Held; typedef volatile int Ticks; typedef int Three[3]; typedef const int FixedThree[3];
typedef _Atomic(int) Shared; typedef int Aligned __attribute__((aligned(16))); typedef int Pair4 __attribute__((vector_size(16)));
`
		TYPES :: []string {
			"char", "signed char", "unsigned char", "bool", "short", "uint16_t", "int", "unsigned", "long", "unsigned long", "long long", "unsigned long long", "int8_t", "int64_t", "uint64_t",
			"size_t", "ssize_t", "float", "double", "long double", "__int128", "Colour", "Signed", "enum Signed", "wchar_t", "char *", "const char *", "char const *", "volatile char *", "const volatile char *",
			"signed char *", "uint8_t *", "const uint8_t *", "bool *", "int *", "const int *", "unsigned *", "long *", "long long *", "int64_t *", "uint64_t *", "size_t *", "Colour *", "float *", "double *",
			"void *", "const void *", "volatile void *", "void **", "const void **", "char **", "const char **", "const char *const *", "char *const *", "char *restrict *", "Text", "Text *", "Held", "Held *", "Ticks", "Ticks *",
			"Thing *", "const Thing *", "struct Thing *", "ThingRef", "ThingView", "const ThingRef", "Thing **", "ThingView *", "Other", "Other *", "FixedOther", "FixedOther *", "struct Other", "Unnamed", "Unnamed *", "Either", "Either *",
			"Back", "BackConst", "Back *", "Run *", "int (*)(void *, int)", "int (*)(void *, long)", "int (*)()", "Three *", "FixedThree *", "Three", "int (*)[3]", "int (*)[4]", "Shared", "Shared *", "Aligned", "Aligned *", "Pair4", "FILE *",
		}
		named :: proc(type, name: string) -> string {
			if at := strings.index(type, "(*)"); at >= 0 do return fmt.aprintf("%s(*%s)%s", type[:at], name, type[at+3:])
			return fmt.aprintf("%s %s", type, name)
		}
		head := strings.builder_make()
		strings.write_string(&head, HEAD)
		units := make([dynamic]string)
		whole := strings.builder_make()
		add :: proc(units: ^[dynamic]string, whole: ^strings.Builder, settings, text: string) {
			n := len(units)
			placed, _ := strings.replace_all(text, "@", fmt.aprintf("#line %d \"case\"\n", n + 1))
			placed, _ = strings.replace_all(placed, "~", fmt.aprintf("%d", n))
			unit := fmt.aprintf("#pragma GCC diagnostic push\n%s%s%s#pragma GCC diagnostic pop\n", STRICT_CALL, settings, placed)
			append(units, unit)
			strings.write_string(whole, unit)
		}
		LOOSE :: "#pragma GCC diagnostic ignored \"-Wpointer-sign\"\n"
		SIGNS :: "#pragma GCC diagnostic ignored \"-Wimplicit-function-declaration\"\n#pragma GCC diagnostic error \"-Wpointer-sign\"\n"
		for p, i in TYPES {
			fmt.sbprintf(&head, "void takes_%d(%s); int takes_more_%d(%s, ...); extern void drops_%d(%s);\n", i, named(p, "x"), i, named(p, "x"), i, named(p, "x"))
			gives := p != "Three" && !strings.contains(p, "(*)")
			if gives do fmt.sbprintf(&head, "%s gives_%d(void);\n", p, i)
			add(&units, &whole, SIGNS, fmt.aprintf("@static inline void sl_extern_signs_~(void *sl_freed) {{\n@(void)takes_%d(0);\n@}}\n", i))
			for a in TYPES {
				if a == "Three" || a == "FixedThree" do continue
				param := named(a, "sl_a0")
				add(&units, &whole, LOOSE, fmt.aprintf("@static inline void sl_extern_check_~(%s, void *sl_freed) {{\n@(void)takes_%d(sl_a0);\n@}}\n", param, i))
				add(&units, &whole, SIGNS, fmt.aprintf("@static inline void sl_extern_signs_~(%s, void *sl_freed) {{\n@(void)takes_more_%d(sl_a0);\n@}}\n", param, i))
				if strings.contains(a, "*") {
					for cast_ in ([]string{"void *", "const void *"}) do add(&units, &whole, SIGNS, fmt.aprintf("@static inline void sl_extern_signs_~(%s, void *sl_freed) {{\n@(void)takes_%d((%s)sl_a0);\n@}}\n", param, i, cast_))
				}
				add(&units, &whole, QUIET_CALL, fmt.aprintf("@static inline void sl_extern_check_~(%s) {{\n@typedef __typeof__(drops_%d(sl_a0)) sl_extern_returned;\n@_Static_assert(__builtin_types_compatible_p(__typeof__(&drops_%d), sl_extern_returned (*)(%s)), \"no\");\n@_Static_assert(_Generic((sl_extern_returned *)0, void *: 1, int *: 1, default: 0), \"no\");\n@}}\n", param, i, i, a))
				if gives do add(&units, &whole, QUIET_CALL, fmt.aprintf("@static inline void sl_extern_returns_~(void *sl_freed) {{\n@typedef __typeof__(gives_%d()) sl_extern_returned;\n@_Static_assert(__builtin_types_compatible_p(sl_extern_returned, %s), \"no\"); enum {{ sl_extern_said = _Generic(*(sl_extern_returned *)0, %s: 1) }};\n@}}\n", i, a, a))
			}
		}
		// And calls with another number of arguments, or of what isn't a function.
		strings.write_string(&head, "void two(int, int); extern void (*held)(int); void old(); int again(int); int again(int x); __attribute__((unavailable)) int gone(int);\n")
		for call in ([]string{"two(sl_a0)", "two(sl_a0, sl_a0)", "two(sl_a0, sl_a0, sl_a0)", "held(sl_a0)", "old(sl_a0)", "missing(sl_a0)", "again(sl_a0)", "gone(sl_a0)"}) {
			add(&units, &whole, "", fmt.aprintf("@static inline void sl_extern_check_~(int sl_a0, void *sl_freed) {{\n@(void)%s;\n@}}\n", call))
		}
		run :: proc(command: ..string) -> (string, string, bool) {
			runs := run_children({command}, capture = true, timeout_seconds = 120)
			return string(runs[0].stdout), string(runs[0].stderr), runs[0].code == 0 && runs[0].cant_start == ""
		}
		head_path, whole_path := fmt.aprintf("%s/head.c", work), fmt.aprintf("%s/whole.c", work)
		write_atomic(head_path, strings.to_string(head))
		write_atomic(whole_path, strings.to_string(head), strings.to_string(whole))
		includes, said, read := run("clang", "-std=gnu11", "-w", "-D_GNU_SOURCE", "-E", "-dD", "-P", head_path)
		if !testing.expectf(t, read, "%s", said) do return
		_, said, _ = run("clang", "-std=gnu11", "-D_GNU_SOURCE", "-fsyntax-only", "-ferror-limit=0", "-fno-caret-diagnostics", whole_path)
		wrong := make([]string, len(units))
		rest := said
		for line in strings.split_lines_iterator(&rest) {
			if !strings.has_prefix(line, "case:") {
				testing.expectf(t, !strings.contains(line, ": error:"), "%s", line)
				continue
			}
			number := 0
			for ch in line[len("case:"):] {
				if ch < '0' || ch > '9' do break
				number = number*10 + int(ch - '0')
			}
			if strings.contains(line, "error:") && number >= 1 && number <= len(units) do wrong[number-1] = line
		}
		source := CC_Source{includes = includes, dir = work}
		source.find = proc(data: rawptr, name: string, nth: int) -> (text: string, decl: int, ok: bool) {return}
		source.state = proc(data: rawptr, name: string) -> u64 {return 0}
		why := cc_compile(&source, make([]string, len(units)), units[:])
		taken, right, missed := 0, 0, 0
		for reason, i in why {
			if wrong[i] == "" do right += 1
			if reason == "" {
				taken += 1
				testing.expectf(t, wrong[i] == "", "taken, and clang says %s\n%s", wrong[i], units[i][strings.index(units[i], "#line"):])
			} else if wrong[i] == "" {
				missed += 1
				if os.get_env("SLOPPY_LAB_CC_SAY", context.allocator) == "1" do fmt.printfln("missed: %s: %s", reason, units[i][strings.index(units[i], "#line"):])
			}
		}
		fmt.printfln("checks of calls into C: %d, clang takes %d, and %d of those are taken here", len(units), right, taken)
		testing.expect(t, right > 1000 && taken*10 >= right*6 && right < len(units))
	}
}
