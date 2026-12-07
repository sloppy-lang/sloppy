package sloppy

import "core:hash"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// What the compiler writes into a test program built for a watcher that skips the tests an edit can't have changed. test_select.odin is the watcher's side,
// and explains how it works.

COVER_SLOTS :: 65536

// Whether this build is for a watcher to choose tests from, as set by `SLOPPY_TEST_SELECT`, which names the directory its records are kept in.
test_cover: bool

// Each function that has a byte, by its C name, and which byte. Two can share one, and then a change to either counts for both.
cover_functions: map[string]int

// What `generate_c` made of them: see `cover_hashes`.
test_cover_hashes: []u64

// Whether this build is for `sloppy test --since`, which needs to know what each byte's function is: see test_since.odin. Each function has a byte of
// its own then, and those someone wrote are kept in `cover_places`.
test_since: bool

// The pass for `--since` that makes every function someone wrote, called or not, for what it is at a commit and as it is now.
since_everything: bool

Cover_Place :: struct {
	file: string,
	line: int,
	what: string, // as `fn Order.cancel`, `step "a customer"` or `closure in fn refund`
}

// Each function someone wrote, by its C name, in a build for `--since`.
cover_places: map[string]Cover_Place

// What the last build for `--since` made: a number for each function that changes if it does, and which function has each byte.
since_hashes: map[string]u64
since_slot_names: map[int]string

// Functions made for one someone wrote, as a query's, a rule's or what reads JSON, by C name. They're part of what that function is, and have no number of
// their own: see `function_hashes`.
since_parts: map[string]bool

// For each function someone wrote, a number for the text of its head, as what its defaults are is in the calls to it and not in its own C.
since_headers: map[string]u64

// Generic functions someone wrote, which only have C for the types they're made for: those nothing made are compared by their text.
since_generics: [dynamic]^Fn_Info

// The repository the program is in, as it's named here and as its real path, which `--since` takes out of what it compares, as the copy at a commit is
// somewhere else. Empty outside a build for `--since`.
since_top_dir, since_top_real: string

// What a `--since` report calls a function, if someone wrote it, and otherwise nothing. What the compiler brings, as the SQL prelude, is in a file
// named `<...>`, and nobody wrote that.
since_shown :: proc(f: ^Fn_Info) -> string {
	if f.decl.body == nil || f.decl.is_generated || f.decl.written_at != nil || f.library != "" || (f.pkg != nil && f.pkg.lib != nil) do return ""
	if f.pkg != nil && f.pkg.file != nil && strings.has_prefix(path_at(f.pkg.file, f.decl.pos.offset), "<") do return ""
	if f.decl.shown_as != "" do return f.decl.shown_as
	if f.decl.is_fixture || f.decl.fixture_host do return strings.concatenate({"fixture ", f.name})
	if f.owner != nil do return strings.concatenate({"fn ", f.owner.name, ".", f.name})
	// An interface's default, which is one function however many types take it.
	if f.default_of != nil do return strings.concatenate({"fn ", f.default_of.name, ".", f.name})
	return strings.concatenate({"fn ", f.name})
}

// Whether a function is made by the compiler for code someone wrote, as a query's function is.
since_made_for_users :: proc(f: ^Fn_Info) -> bool {
	if !f.decl.is_generated && f.decl.written_at == nil do return false
	if f.library != "" || f.pkg == nil || f.pkg.lib != nil || f.pkg.file == nil do return false
	return !strings.has_prefix(path_at(f.pkg.file, f.decl.pos.offset), "<")
}

// A package's path as it goes into names in C. One outside a project is named by its directory, and the package being built by its directory's name,
// which for the copy at a commit is somewhere else, so `--since` names both from the repository's top. Without `--since`, it's as it is.
since_package_id :: proc(pkg: ^Package) -> string {
	if !test_since do return pkg.path
	from_top :: proc(path: string) -> (string, bool) {
		for top in ([]string{since_top_dir, since_top_real}) {
			if top != "" && strings.has_prefix(path, top) && len(path) > len(top) && path[len(top)] == '/' do return path[len(top) + 1:], true
			if top != "" && path == top do return ".", true
		}
		return path, false
	}
	// Only where nothing imports it by a path of its own: a program with no project, or a project's source directory, named for the project's.
	if pkg == c.root && pkg.file != nil && (c.project == nil || pkg.path == filepath.base(c.project_root)) {
		if whole, err := absolute_path(pkg.file.path, context.temp_allocator); err == nil {
			if inside, ok := from_top(whole); ok do return strings.clone(inside)
		}
	}
	path, _ := from_top(pkg.path)
	return path
}

// C with where the repository is taken out, as a fixture's key has it.
since_without_top :: proc(text: string) -> string {
	out := text
	for top in ([]string{since_top_dir, since_top_real}) do if len(top) > 1 && strings.contains(out, top) do out, _ = strings.replace_all(out, top, "<top>")
	return out
}

// A number for the tokens of a function's text, without where they are: its head, up to its body, or with `whole`, all of it.
since_text_hash :: proc(f: ^Fn_Info, whole: bool) -> u64 {
	if f.pkg == nil || f.pkg.file == nil || f.decl.body == nil do return 0
	text := f.pkg.file.text
	start := f.decl.pos.offset
	end := whole ? f.decl.body.close.offset + 1 : f.decl.body.pos.offset
	if start < 0 || end > len(text) || start >= end do return 0
	scratch := new(Source_File)
	scratch.path = "<since>"
	sum: u64 = 0xcbf29ce484222325
	for token in tokenize(scratch, text[start:end]) do sum = (sum ~ hash.fnv64a(transmute([]u8)token.text)) * 0x100000001b3
	return sum
}

since_header_hash :: proc(f: ^Fn_Info) -> u64 {
	return since_text_hash(f, false)
}

// Asks for every function someone wrote that has one form, as if a test called it, so a function no test reaches is there to compare too. A generic one
// is kept, to be compared by its text if nothing makes it.
since_roots :: proc() {
	fns := make([dynamic]^Fn_Info, context.temp_allocator)
	for pkg in c.packages {
		if pkg.lib != nil || pkg.ast == nil do continue
		for _, f in pkg.fns do append(&fns, f)
		for _, info in pkg.types do for _, method in info.methods do append(&fns, method)
	}
	// In the order they're written, as what's generated first can decide what's numbered after it, such as two pieces of the same text.
	slice.sort_by(fns[:], proc(a, b: ^Fn_Info) -> bool {
		if a.pkg != b.pkg do return (a.pkg != nil ? since_package_id(a.pkg) : "") < (b.pkg != nil ? since_package_id(b.pkg) : "")
		return a.decl.pos.offset < b.decl.pos.offset
	})
	clear(&since_generics)
	for f in fns {
		if since_shown(f) == "" || f.decl.fixture_run do continue
		if len(f.tparams) > 0 || len(f.owner_params) > 0 || f.decl.reads_types {
			append(&since_generics, f)
			continue
		}
		if f.ret == nil do continue
		since_instance(f)
	}
}

// The first byte is for a test that can't be skipped, whatever its functions are.
cover_slot :: proc(name: string) -> int {
	return 1 + int(hash.fnv32a(transmute([]u8)name) % (COVER_SLOTS - 1))
}

// A watched test program's own part in this: the bytes, what's written after each test, the tests it's told to skip, and what tells it a test looked at a file or
// started a process. A file in the system's temporary directory doesn't count, as a test's own scratch files are there, nor does one that `rerunOn` names.
TEST_COVER :: `#define SL_COVER_SLOTS 65536
static char *sl_cover_leaving;
static char *sl_cover_rerun; /* the project's root, then a pattern to a line */

static bool sl_cover_matches(const char *path, const char *pattern) {
  if (!*pattern) return !*path;
  const char *pattern_end = strchr(pattern, '/');
  size_t pattern_len = pattern_end ? (size_t)(pattern_end - pattern) : strlen(pattern);
  const char *pattern_rest = pattern_end ? pattern_end + 1 : pattern + pattern_len;
  if (pattern_len == 2 && pattern[0] == '*' && pattern[1] == '*') {
    for (const char *at = path;;) {
      if (sl_cover_matches(at, pattern_rest)) return true;
      if (!*at) return false;
      const char *next = strchr(at, '/');
      at = next ? next + 1 : at + strlen(at);
    }
  }
  if (!*path) return false;
  const char *path_end = strchr(path, '/');
  size_t path_len = path_end ? (size_t)(path_end - path) : strlen(path);
  char name[256], part[256];
  if (path_len >= sizeof name || pattern_len >= sizeof part) return false;
  memcpy(name, path, path_len);
  name[path_len] = 0;
  memcpy(part, pattern, pattern_len);
  part[pattern_len] = 0;
  return fnmatch(part, name, 0) == 0 && sl_cover_matches(path_end ? path_end + 1 : path + path_len, pattern_rest);
}

static bool sl_cover_under(const char *path, const char *dir) {
  size_t n = dir ? strlen(dir) : 0;
  while (n > 1 && dir[n - 1] == '/') n--;
  return n > 0 && strncmp(path, dir, n) == 0 && (path[n] == '/' || path[n] == 0);
}

static void sl_cover_reads(const char *path, int64_t len) {
  char whole[4096];
  size_t n = 0;
  if (!path || len <= 0 || len >= 2048) goto counts;
  if (path[0] != '/') {
    if (!getcwd(whole, 2000)) goto counts;
    n = strlen(whole);
    whole[n++] = '/';
  }
  memcpy(whole + n, path, (size_t)len);
  whole[n + (size_t)len] = 0;
  /* Without its "." and "..", as it's written, which is all a pattern can be matched against. */
  {
    char *out = whole, *in = whole;
    while (*in) {
      while (*in == '/') in++;
      char *part = in;
      while (*in && *in != '/') in++;
      size_t part_len = (size_t)(in - part);
      if (part_len == 0 || (part_len == 1 && part[0] == '.')) continue;
      if (part_len == 2 && part[0] == '.' && part[1] == '.') {
        while (out > whole && *--out != '/') {}
        continue;
      }
      *out++ = '/';
      memmove(out, part, part_len);
      out += part_len;
    }
    if (out == whole) *out++ = '/';
    *out = 0;
  }
  if (sl_cover_under(whole, getenv("TMPDIR")) || sl_cover_under(whole, "/tmp") || sl_cover_under(whole, "/dev")) return;
  if (sl_cover_rerun) {
    const char *root_end = strchr(sl_cover_rerun, '\n');
    size_t root_len = root_end ? (size_t)(root_end - sl_cover_rerun) : strlen(sl_cover_rerun);
    if (root_end && strncmp(whole, sl_cover_rerun, root_len) == 0 && whole[root_len] == '/') {
      const char *inside = whole + root_len + 1;
      for (const char *pattern = root_end + 1; *pattern;) {
        const char *end = strchr(pattern, '\n');
        size_t pattern_len = end ? (size_t)(end - pattern) : strlen(pattern);
        char one[1024];
        if (pattern_len < sizeof one) {
          memcpy(one, pattern, pattern_len);
          one[pattern_len] = 0;
          if (strpbrk(one, "*?[") ? sl_cover_matches(inside, one) : sl_cover_under(inside, one)) return;
        }
        pattern += pattern_len + (end ? 1 : 0);
      }
    }
  }
counts:
  sl_cover[0] = 1;
}

static void sl_cover_start(void) {
  static unsigned char unshared[SL_COVER_SLOTS];
  sl_cover = mmap(NULL, SL_COVER_SLOTS, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
  if (sl_cover == MAP_FAILED) sl_cover = unshared;
  const char *rerun = getenv("SLOPPY_TEST_RERUN_ON");
  if (rerun) sl_cover_rerun = strdup(rerun);
  sl_test_reads = sl_cover_reads;
}

static void sl_cover_leave(const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f) return;
  fseek(f, 0, SEEK_END);
  long size = ftell(f);
  rewind(f);
  char *text = size >= 0 ? malloc((size_t)size + 1) : NULL;
  if (text && fread(text, 1, (size_t)size, f) == (size_t)size) {
    text[size] = 0;
    sl_cover_leaving = text;
  }
  fclose(f);
}

static bool sl_cover_left(const char *name) {
  if (!sl_cover_leaving) return false;
  size_t n = strlen(name);
  for (const char *at = sl_cover_leaving; (at = strstr(at, name)); at++) {
    if (at > sl_cover_leaving && at[-1] == '\n' && at[n] == '\n') return true;
  }
  return false;
}

/* One line, written at once, as every copy of the program under --jobs adds its own to the same file. */
static void sl_cover_dump(const char *kind, const char *name, bool passed) {
  const char *to = getenv("SLOPPY_TEST_COVER");
  if (to && !strchr(name, '\n')) {
    size_t entered = 0;
    for (int i = 1; i < SL_COVER_SLOTS; i++) entered += sl_cover[i];
    size_t room = strlen(name) + 32 + 6 * entered, n = 0;
    char *line = malloc(room);
    if (line) {
      n = (size_t)snprintf(line, room, "%s\t%s\t", kind, passed && !sl_cover[0] ? "pass" : "run");
      for (int i = 1; i < SL_COVER_SLOTS; i++) if (sl_cover[i]) n += (size_t)snprintf(line + n, room - n, "%d ", i);
      n += (size_t)snprintf(line + n, room - n, "\t%s\n", name);
      int fd = open(to, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
      if (fd >= 0) {
        for (size_t done = 0; done < n;) {
          ssize_t wrote = write(fd, line + done, n - done);
          if (wrote <= 0) break;
          done += (size_t)wrote;
        }
        close(fd);
      }
      free(line);
    }
  }
  memset(sl_cover, 0, SL_COVER_SLOTS);
}

`

// Where the table of each byte's function goes in a program built for `--since` with a fixture of the whole run, known only once everything's generated.
SINCE_NAMES_GO_HERE :: "/*since names*/"

// A fixture of the whole run is set up in a host of its own, whose bytes no test's record has. As it ends, it says what it ran by name, to the file
// `--since` gives it, so whichever package's program started it, the run knows which functions those were. The line has the fixture's key and its own
// function with its number, so what it says replaces what it said before, while that function is what it was.
SINCE_HOSTED :: `static const struct { int slot; const char *name; unsigned long long hash; } sl_since_names[] = {/*since names*/{0, NULL, 0}};

static void sl_cover_hosted(const char *key, const char *host) {
  const char *to = getenv("SLOPPY_SINCE_HOSTS");
  if (!to || strchr(key, '\n') || strchr(key, '\t')) return;
  unsigned long long host_hash = 0;
  size_t room = strlen(key) + strlen(host) + 40, n = 0;
  for (size_t i = 0; sl_since_names[i].name; i++) {
    if (strcmp(sl_since_names[i].name, host) == 0) host_hash = sl_since_names[i].hash;
    if (sl_cover[sl_since_names[i].slot]) room += strlen(sl_since_names[i].name) + 18;
  }
  char *line = malloc(room);
  if (!line) return;
  n = (size_t)snprintf(line, room, "host\t%s\t%s:%llx\t", key, host, host_hash);
  for (size_t i = 0; sl_since_names[i].name; i++) {
    if (sl_cover[sl_since_names[i].slot]) n += (size_t)snprintf(line + n, room - n, "%s:%llx ", sl_since_names[i].name, sl_since_names[i].hash);
  }
  n += (size_t)snprintf(line + n, room - n, "\n");
  int fd = open(to, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
  if (fd >= 0) {
    for (size_t done = 0; done < n;) {
      ssize_t wrote = write(fd, line + done, n - done);
      if (wrote <= 0) break;
      done += (size_t)wrote;
    }
    close(fd);
  }
  free(line);
}

`
