#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

// codegen.odin, and the files what a strict build needs of the generator moved to out of it, which write C names as it does: what the tests
// below read for the names the generator writes.
@(private = "file")
generator_sources := [?]string {
	#load("codegen.odin", string), #load("assert_parts.odin", string), #load("build_limits.odin", string), #load("called_ways.odin", string),
	#load("call_facts.odin", string), #load("conversions.odin", string), #load("described_names.odin", string),
	#load("externs.odin", string), #load("gen_state.odin", string), #load("instances.odin", string), #load("literals.odin", string),
	#load("lowering_driver.odin", string), #load("lowering_support.odin", string), #load("marshal_targets.odin", string),
	#load("ownership.odin", string), #load("shown_values.odin", string), #load("source_positions.odin", string),
	#load("stable_ids.odin", string), #load("test_options.odin", string), #load("top_lets.odin", string), #load("types_canon.odin", string),
	#load("types_drops.odin", string), #load("types_layout.odin", string), #load("types_memory.odin", string),
	#load("types_tables.odin", string), #load("unasked_params.odin", string),
}

// Each prefix codegen.odin numbers a name of its own with is one an `extern` is refused: a local's, from `local_name("t")`, and the rest's,
// from a format such as `"show_%d"` or `", %s sl_a%d"`. So a new one can't be added and forgotten here.
// goes with the C path: the names it lists are the ones the generator writes.
@(test)
c_names_follow_the_generator :: proc(t: ^testing.T) {
	text := strings.concatenate(generator_sources[:], context.temp_allocator)
	listed :: proc(prefix: string) -> bool {
		for each in GENERATED_NUMBERED do if each == prefix do return true
		for each in GENERATED_GLOBALS do if each == prefix do return true
		return false
	}
	found := 0
	for at := 0; at < len(text); {
		i := strings.index(text[at:], "local_name(\"")
		if i < 0 do break
		at += i + len("local_name(\"")
		end := strings.index_byte(text[at:], '"')
		prefix := strings.concatenate({"sl_", text[at:at + end]}, context.temp_allocator)
		testing.expectf(t, listed(prefix), "codegen.odin names a local `%s` and a number, which GENERATED_NUMBERED doesn't list", prefix)
		found += 1
	}
	for at := 0; at < len(text); {
		i := strings.index(text[at:], "%d")
		if i < 0 do break
		from := at + i
		at = from + 2
		start := from
		for start > 0 && (text[start - 1] == '_' || (text[start - 1] >= 'a' && text[start - 1] <= 'z') || (text[start - 1] >= 'A' && text[start - 1] <= 'Z')) do start -= 1
		if start == from || start == 0 do continue
		// Wherever the name starts in the format, as `", %s sl_a%d"` has it: not after a digit or a `\`, as `0x%d` or `\t%d` isn't one.
		before := text[start - 1]
		if before == '\\' || (before >= '0' && before <= '9') do continue
		prefix := text[start:from]
		// After a `%s`, `%ssl_p%d` is a field of what the `%s` is, and `%s_at%d` is the end of a name the generator made already.
		if before == '%' {
			prefix = prefix[1:]
			if prefix == "" || prefix[0] == '_' do continue
		}
		testing.expectf(t, listed(prefix), "codegen.odin writes `%s` and a number as a name, which neither GENERATED_NUMBERED nor GENERATED_GLOBALS lists", prefix)
		found += 1
	}
	testing.expectf(t, found > 30, "the generator's names should be found, and %d were", found)
}

@(test)
generated_c_names_are_told_from_c_libraries :: proc(t: ^testing.T) {
	for name in ([]string{"sl_t1", "sl_a0", "sl_it12", "sl_p0", "out", "main", "env", "self", "sl_T43429152", "sl_D7", "sl_Box12", "fn_12_f_main", "lambda_fn_12_f_main_3", "show_2489528", "cmp_v8", "table_find_4", "Env_fn_9_f_x"}) {
		testing.expectf(t, is_generated_c_name(name), "`%s` is a name the generator gives", name)
	}
	// libm's Bessel functions, `y0` and `y1`, are why no local is `y` and a number.
	// Nor is a C library's name of a letter or two and a number, which a local's `sl_` keeps apart.
	for name in ([]string{"y0", "y1", "j0", "log10", "atan2", "sha256", "E2BIG", "Tj_init", "Tj", "test_case", "fnord", "outside", "t", "a", "showing", "T1x", "sqrt", "u8", "u32", "u64", "i32", "i64", "s32", "b64", "p256", "h2", "t0", "a0", "T1", "D7", "sl_t", "sl_x1"}) {
		testing.expectf(t, !is_generated_c_name(name), "`%s` isn't a name the generator gives", name)
	}
}

// What `sloppy loops` says a loop calls is the name as written, from its C.
@(test)
c_field_names_read_back :: proc(t: ^testing.T) {
	for pair in ([][2]string{{"_c3_a9", "é"}, {"_uc3_ua9", "_c3_a9"}, {"__marshal", "$marshal"}, {"_u_umarshal", "__marshal"}, {"a_ub", "a_b"}, {"plain", "plain"}}) {
		testing.expectf(t, c_field_name(pair[0]) == pair[1], "`%s` is `%s`, not `%s`", pair[0], pair[1], c_field_name(pair[0]))
	}
}

// What the runtime's headers declare is read from them: every kind of name, and nothing they only use.
@(test)
runtime_c_names_are_what_the_headers_declare :: proc(t: ^testing.T) {
	names := runtime_c_names()
	for name in ([]string{"sl_buf_free", "SlString", "SlObj", "SL_ADD", "SL_IMMORTAL", "SL_UNWIND_PANIC", "sl_fd_io_hook", "sl_test_reads", "SlStdinRead", "SlTask", "sl_chan_send", "SlDecimal", "SlPgDb", "SlSqliteDb"}) {
		testing.expectf(t, name in names, "the runtime declares `%s`", name)
	}
	for name in ([]string{"int64_t", "msghdr", "sockaddr", "o", "fn", "arg", "block", "int", "__attribute__", "sl_mine", "malloc", "printf"}) {
		testing.expectf(t, !(name in names), "the runtime doesn't declare `%s`", name)
	}
	sample := `#define ONE 1
#define TWO(x) \
	((x) * 2)
/* static int commented(void); */
// int lined;
typedef struct Pair { int64_t left; int64_t right; } Pair;
enum Kind { KIND_A = (1 << 2), KIND_B, KIND_C = ONE };
typedef enum { SHADE_DARK, SHADE_LIGHT } Shade;
extern void (*hook)(int fd);
typedef int64_t (*Reader)(char *into, size_t room);
extern const char *names[3], *other;
struct timespec;
int64_t uses_system(const struct timespec *at, Pair p);
static inline enum Kind kind_of(int64_t n) { int64_t local = n; return local ? KIND_A : KIND_B; }
__attribute__((unused)) static int attributed(void);
extern const Pair weakly __attribute__((weak));
static pthread_once_t once = PTHREAD_ONCE_INIT, twice;
static int computed = COMPUTE(1);
#ifdef SAMPLE_INTERNAL
int hidden_inside(void);
#ifdef NESTED
int hidden_deeper(void);
#endif
#else
int shown_instead(void);
#endif
`
	got := make(map[string]bool, context.temp_allocator)
	declared_in_c(sample, &got)
	want := []string{"ONE", "TWO", "Pair", "KIND_A", "KIND_B", "KIND_C", "Kind", "SHADE_DARK", "SHADE_LIGHT", "Shade", "hook", "Reader", "names", "other", "uses_system", "kind_of", "attributed", "weakly", "once", "twice", "computed", "shown_instead"}
	for name in want do testing.expectf(t, name in got, "`%s` is declared", name)
	testing.expectf(t, len(got) == len(want), "only those are declared, and found %v", got)
	// As clang has them: a weak one with its attribute after its name, nothing an initializer uses, and nothing in http.h's part for http.c.
	headers := make(map[string]bool, context.temp_allocator)
	declared_in_c(#load("../lib/fetch.h", string), &headers)
	declared_in_c(#load("../lib/http.h", string), &headers)
	declared_in_c(RUNTIME_PG_H, &headers)
	for name in ([]string{"fetch_h2_alongside", "sl_http_header_ok", "sl_pg_tokens_lock", "sl_pg_hook_once"}) do testing.expectf(t, name in headers, "`%s` is declared", name)
	for name in ([]string{"PTHREAD_MUTEX_INITIALIZER", "PTHREAD_ONCE_INIT", "http_large_taker", "http_stopping"}) do testing.expectf(t, !(name in headers), "`%s` isn't declared where a program sees it", name)
}

// Every name the generator gives where an `extern`'s would meet it is refused: each declared at the top of the C of programs and test builds
// that between them reach each kind the generator writes, and each that looks like the runtime's in what codegen.odin writes, which has the
// test builds' kinds these programs don't ask for, as `--machine`'s and `--cover`'s. Each is the runtime's, a library header's, or listed in
// c_names.odin. A name with nothing like `sl_` in front, as `frames_for_core`, is only found in the programs' C.
// goes with the C path: the names it lists are the ones the generator writes.
@(test)
generated_c_is_all_listed :: proc(t: ^testing.T) {
	known := make(map[string]bool, context.temp_allocator)
	for name in runtime_c_names() do known[name] = true
	for lib in LIBRARIES do if lib.h != "" do declared_in_c(lib.h, &known)
	text := strings.concatenate(generator_sources[:], context.temp_allocator)
	is_part :: proc(ch: u8) -> bool {return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')}
	for i := 0; i < len(text); i += 1 {
		if strings.has_prefix(text[i:], "//") {
			for i < len(text) && text[i] != '\n' do i += 1
			continue
		}
		if text[i] == '\'' {
			i += text[i + 1] == '\\' ? 3 : 2
			continue
		}
		if text[i] != '"' && text[i] != '`' do continue
		quote := text[i]
		j := i + 1
		for j < len(text) && text[j] != quote {
			if quote == '"' && text[j] == '\\' do j += 1
			j += 1
		}
		literal := text[i + 1:min(j, len(text))]
		for k := 0; k < len(literal); {
			if !is_part(literal[k]) || (literal[k] >= '0' && literal[k] <= '9') {
				k += 1
				continue
			}
			from := k
			for k < len(literal) && is_part(literal[k]) do k += 1
			word := literal[from:k]
			// A piece of a name made with a format, as `sl_a` of `sl_a%d`, a header's name, as `sl_unicode.h`, and words of a comment.
			if from > 0 && (literal[from - 1] == '%' || literal[from - 1] == '\\') do continue
			if k < len(literal) && (literal[k] == '%' || strings.has_prefix(literal[k:], ".h")) do continue
			if !(strings.has_prefix(word, "sl_") || strings.has_prefix(word, "Sl") || strings.has_prefix(word, "SL_")) || word == "Sloppy" do continue
			// And what begins a numbered name, as `"sl_T"` that a distinct type's name is told by.
			begins := false
			for each in GENERATED_NUMBERED do begins ||= strings.has_prefix(each, word)
			for each in GENERATED_GLOBALS do begins ||= strings.has_prefix(each, word)
			if begins do continue
			testing.expectf(t, word in known || is_generated_c_name(word), "codegen.odin writes `%s`, which no runtime or library header declares and c_names.odin doesn't list", word)
		}
		i = j
	}
	Built :: struct {
		dir, file: string,
		tests:     bool,
	}
	for each in ([]Built{
		{"run", "log_sink.slop", false}, {"run", "decimal.slop", false}, {"run", "decimal_arithmetic.slop", false}, {"run", "blocking_extern.slop", false},
		{"run", "http_static_cache.slop", false}, {"run", "extern_out.slop", false}, {"run", "extern_struct.slop", false}, {"run", "task_local_alone.slop", false},
		{"run", "template.slop", false}, {"run", "notify_sqlite.slop", false}, {"run", "sqlite_decimal.slop", false}, {"run", "marshal_sets_tuples_bytes.slop", false},
		{"run", "crypto_pieces.slop", false}, {"generated_inputs", "timeouts.slop", true}, {"s3", "minio.slop", true}, {"tar", "tar.slop", true},
	}) {
		args := each.tests ? []string{"emit-c", "--tests", each.file} : []string{"emit-c", each.file}
		code, c := sloppy_in(strings.concatenate({TESTS_DIR, "/", each.dir}, context.temp_allocator), ..args)
		testing.expectf(t, code == 0, "%s/%s didn't build:\n%s", each.dir, each.file, c)
		names := make(map[string]bool, context.temp_allocator)
		declared_in_c(c, &names)
		for name in names do testing.expectf(t, name in known || is_generated_c_name(name), "the C of %s/%s declares `%s`, which no runtime or library header does and c_names.odin doesn't list", each.dir, each.file, name)
	}
}
