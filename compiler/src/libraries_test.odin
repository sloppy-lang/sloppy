#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:log"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// Every piece of C, and every file, that a build writes into the cache is hashed into the cache's name, so changing one can't reuse an object built from the old.
@(test)
everything_in_the_cache_is_in_its_name :: proc(t: ^testing.T) {
	written := written_to_the_cache()
	defer delete(written)
	hashes := BUILT_IN_HASHES
	zstd_hashes := ZSTD_HASHES
	brotli_hashes := BROTLI_HASHES
	// The runtime is several files in one, and those are all it is.
	rest := RUNTIME_C
	for part in RUNTIME_PARTS {
		at := strings.index(rest, part)
		if !testing.expect(t, at >= 0, "a part of the runtime isn't in it") do return
		between := strings.trim_space(rest[:at])
		testing.expectf(t, between == "" || strings.has_prefix(between, "#line ") && !strings.contains(between, "\n"), "in the runtime, but not in RUNTIME_PARTS: %q", between[:min(len(between), 200)])
		rest = rest[at + len(part):]
	}
	testing.expect(t, rest == "", "the runtime ends with something that isn't in RUNTIME_PARTS")
	for text in written {
		if text == "" do continue
		hashed := hash.fnv64a(transmute([]u8)text)
		testing.expectf(t, slice.contains(hashes[:], hashed) || slice.contains(zstd_hashes[:], hashed) || slice.contains(brotli_hashes[:], hashed),"built in and written to the cache, but not in BUILT_IN_HASHES: %q", text[:min(len(text), 200)])
	}
}

// Every piece of C, and every file, that a build writes into the cache.
written_to_the_cache :: proc() -> (written: [dynamic]string) {
	for part in RUNTIME_PARTS do append(&written, part) // which is all RUNTIME_C is made of
	append(&written, RUNTIME_H, RUNTIME_PG_H, RUNTIME_SQLITE_H, RUNTIME_DB_H, RUNTIME_VECTOR_H, TASKS_LIB.c, TASKS_LIB.h, UNICODE_LIB.c, UNICODE_LIB.h)
	for lib in LIBRARIES do append(&written, lib.c, lib.h, lib.sqlite_c, lib.postgres_c)
	append(&written, TLS_LIB.c, FETCH_TLS_LIB.c, NET_TLS_LIB.c, CRYPTO_OPENSSL_LIB.c, CRYPTO_ARGON2_LIB.c, TLS_CLIENT_H, KTLS_H, FETCH_H2_C, HTTP_H2_LIB.c, H2_C, H2_H, HPACK_C, HPACK_H)
	append(&written, WEBSOCKET_H, SHA1_H, CRC32_H, DIAL_H, CLAY_H, NANOSVG_H, NANOSVGRAST_H, LAYER_SHELL_XML)
	for font in GOOEY_FONTS do append(&written, font[1])
	append(&written, ZSTD_ENC_LIB.c, SQLITE_DECIMAL_C)
	for files in ([][][2]string{ZSTD_HEADERS, ZSTD_DECODER_C, ZSTD_ENCODER_C}) do for file in files do append(&written, file[1])
	append(&written, BROTLI_DICTIONARY_GZ)
	for files in ([][][2]string{BROTLI_HEADERS, BROTLI_DECODER_C}) do for file in files do append(&written, file[1])
	return
}

// The `#if` and `#elif` lines of `c`, each with the lines a backslash continues it onto, that ask a feature-test macro such as `__has_feature(...)` and whether it's
// defined in the same expression. A preprocessor reads the whole expression whatever `defined` says, so where the macro isn't defined, as `__has_feature` isn't in
// gcc before 14, the call is a syntax error and the file doesn't compile. It's asked in an `#if` of its own instead.
features_asked_unguarded :: proc(c: string, allocator := context.allocator) -> []string {
	FEATURE_TESTS :: [?]string{"__has_feature", "__has_extension", "__has_builtin", "__has_attribute", "__has_c_attribute", "__has_cpp_attribute", "__has_include", "__has_include_next", "__has_warning"}
	found := make([dynamic]string, allocator)
	rest := c
	for rest != "" {
		line, _ := strings.split_lines_iterator(&rest)
		whole := line
		for strings.has_suffix(whole, "\\") && rest != "" {
			next, _ := strings.split_lines_iterator(&rest)
			whole = strings.concatenate({whole[:len(whole) - 1], " ", next}, context.temp_allocator)
		}
		directive := strings.trim_left_space(strings.trim_prefix(strings.trim_left_space(whole), "#"))
		if !strings.has_prefix(directive, "if") && !strings.has_prefix(directive, "elif") do continue
		squeezed, _ := strings.remove_all(directive, " ", context.temp_allocator)
		for name in FEATURE_TESTS {
			// `__has_include(` is in `__has_include_next(` too, and the other way around isn't, so each is looked for with what comes after it.
			if !strings.contains(squeezed, strings.concatenate({name, "("}, context.temp_allocator)) do continue
			if strings.contains(squeezed, strings.concatenate({"defined(", name, ")"}, context.temp_allocator)) || strings.contains(directive, strings.concatenate({"defined ", name}, context.temp_allocator)) {
				append(&found, strings.clone(whole, allocator))
				break
			}
		}
	}
	return found[:]
}

// The runtime's C, and the libraries', ask a feature-test macro in an `#if` of its own, so an older gcc reads it. gcc 13 has no `__has_feature`, and `#if !(defined(__has_feature) && __has_feature(address_sanitizer))` in sloppy.c failed every build with it.
// This reads the text, as no compiler here can be made to lack the macro: `-U` doesn't remove a built-in one.
@(test)
the_runtime_and_libraries_ask_a_feature_in_an_if_of_its_own :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	written := written_to_the_cache()
	for text in written {
		for line in features_asked_unguarded(text) do testing.expectf(t, false, "a feature asked where it may not be defined, which an older gcc can't read: %s", line)
	}
	// And that it finds them, on one line and over two, and lets through one asked in an `#if` of its own, or behind `__clang__`.
	found := features_asked_unguarded("#if !defined(__SANITIZE_ADDRESS__) && !(defined(__has_feature) && __has_feature(address_sanitizer))\n#endif\n#  elif defined __has_builtin && \\\n  __has_builtin(__builtin_expect)\n#if defined(__has_include)\n#if __has_include(<linux/tls.h>)\n#endif\n#endif\n#ifdef __clang__\n#if __has_warning(\"-Wreturn-mismatch\")\n#endif\n#endif\n")
	testing.expectf(t, len(found) == 2 && strings.contains(found[0], "address_sanitizer") && strings.contains(found[1], "__builtin_expect"), "%v", found)
}

// The lines of `c` that call the system for a stream socket, where the runtime's `sl_io_` call of the same name, in tasks.h, is what's wanted: that one place is
// what a simulated test's network stands behind. What's let through is a comment, the socket a restarting server is handed by `sloppy run --watch`, which is
// another process's, and datagrams. `read`, `write` and `close` are too common to look for, as they're right for a pipe.
calls_around_sl_io :: proc(c: string, allocator := context.allocator) -> []string {
	SOCKET_CALLS :: [?]string{"socket", "bind", "listen", "accept", "accept4", "connect", "recv", "recvmsg", "send", "sendmsg", "sendfile", "shutdown", "getsockopt", "getsockname", "getpeername"}
	around := make([dynamic]string, allocator)
	rest := c
	for number := 1; rest != ""; number += 1 {
		line, _ := strings.split_lines_iterator(&rest)
		code := strings.trim_left_space(line)
		if strings.has_prefix(code, "/*") || strings.has_prefix(code, "*") do continue
		if strings.contains(line, "watcher") || strings.contains(line, "sendto") || strings.contains(line, "recvfrom") do continue
		calls: for at := 0; at < len(line); at += 1 {
			if at > 0 {
				before := line[at - 1]
				if before == '_' || before == '.' || before == '>' || (before >= '0' && before <= '9') || (before | 0x20 >= 'a' && before | 0x20 <= 'z') do continue
			}
			for name in SOCKET_CALLS {
				if strings.has_prefix(line[at:], name) && strings.has_prefix(line[at + len(name):], "(") {
					append(&around, fmt.aprintf("%d: %s", number, line, allocator = allocator))
					break calls
				}
			}
		}
	}
	return around[:]
}

// The network libraries reach a stream socket only through `sl_io_`.
@(test)
the_network_libraries_only_reach_a_socket_through_sl_io :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	network: [dynamic][2]string
	append(&network, [2]string{"http_tls.c", TLS_LIB.c}, {"h2.c", H2_C}, {"fetch_tls.c", FETCH_TLS_LIB.c}, {"fetch_h2.c", FETCH_H2_C}, {"http_h2.c", HTTP_H2_LIB.c}, {"sl_net_tls.c", NET_TLS_LIB.c}, {"tls_client.h", TLS_CLIENT_H}, {"sl_dial.h", DIAL_H})
	for lib in LIBRARIES {
		if lib.name == "http" || lib.name == "fetch" || lib.name == "net" do append(&network, [2]string{fmt.tprintf("%s.c", lib.c_name), lib.c})
	}
	testing.expect_value(t, len(network), 11)
	for each in network {
		testing.expect(t, len(each[1]) > 0)
		for line in calls_around_sl_io(each[1]) do testing.expectf(t, false, "lib/%s:%s goes to the system, and wants the sl_io call of the same name", each[0], line)
	}

	// And that it finds one.
	found := calls_around_sl_io("int fd = socket(AF_INET, SOCK_STREAM, 0);\n/* send(x) */\n  * recv(x)\nx->send(a); s.recv(b); sl_io_send(c);\nsendto(fd, b);\n\tif (accept4(fd, 0, 0, 0) < 0) return;\n")
	testing.expect_value(t, len(found), 2)
	if len(found) == 2 {
		testing.expect_value(t, found[0], "1: int fd = socket(AF_INET, SOCK_STREAM, 0);")
		testing.expect_value(t, found[1], "6: \tif (accept4(fd, 0, 0, 0) < 0) return;")
	}
}

// What nothing has used for a while goes from the cache, and what a build holds stays, however old: see cache.odin.
@(test)
the_cache_keeps_what_is_used :: proc(t: ^testing.T) {
	root :: "build/cache_prune"
	base :: root + "/sloppy"
	_ = os.remove_all(root)
	month_ago := time.time_add(time.now(), -30 * 24 * time.Hour)
	made :: proc(path: string, at: time.Time, is_dir := true) {
		if is_dir do _ = make_directories(path)
		else do _ = os.write_entire_file(path, "x")
		_ = os.change_times(path, at, at)
	}
	made(base + "/0123abcd/programs/a-1", month_ago)
	made(base + "/0123abcd/programs", month_ago)
	made(base + "/0123abcd", month_ago) // a compiler's, unused for a month
	testing.expect(t, hold_cache_dir(base + "/4567") == nil) // one a build holds, as this test does now
	made(base + "/4567/programs/gone-1", month_ago)
	testing.expect(t, hold_cache_dir(base + "/4567/programs/held-2") == nil)
	_ = os.change_times(base + "/4567/programs/held-2", month_ago, month_ago)
	made(base + "/4567/programs/used-3", time.now())
	made(base + "/4567/programs/used-3/.lock", time.now(), false) // which no build holds now
	// What a build that was killed was writing, under a name of its own, goes once it's a day old, from what's used and kept too; what's finished stays.
	made(base + "/4567/programs/used-3/used-0123456789abcdef.o", month_ago, false)
	made(base + "/4567/programs/used-3/used-0123456789abcdef.o.4242.tmp", month_ago, false)
	made(base + "/4567/programs/used-3/used-0123456789abcdef.o.4242.tmp.d", month_ago, false)
	made(base + "/4567/programs/used-3/used-fedcba9876543210.o.4243.tmp", time.now(), false) // a build's now
	_ = os.change_times(base + "/4567/programs/used-3", time.now(), time.now())
	made(base + "/4567/sloppy.o.4242.tmp", time.time_add(time.now(), -25 * time.Hour), false)
	made(base + "/4567/sloppy.o.4243.tmp", time.now(), false)
	_ = os.change_times(base + "/4567", month_ago, month_ago)
	made(base + "/mapper/fedc", time.now())
	made(base + "/mapper/fedc/reads.told.4242.tmp", month_ago, false)
	made(base + "/mapper/fedc/reads", month_ago, false)
	made(base + "/mapper/fedc/.lock", time.now(), false)
	_ = os.change_times(base + "/mapper/fedc", time.now(), time.now())
	// Each preparation is in a directory named for a hash, in a folder for how it was compiled, which is in another for a target. Beside it is the lock
	// of whoever makes it, and what that needs meanwhile.
	GONE :: "0123456789abcdef01234567"
	HELD :: "123456789abcdef012345678"
	USED :: "23456789abcdef0123456789"
	made(base + "/prepared-c/plain/" + GONE, month_ago)
	made(base + "/prepared-c/plain/." + GONE + ".lock", month_ago, false)
	made(base + "/prepared-c/plain/.prepare-a1B2c3", month_ago)
	made(base + "/prepared-c/.headers-0123456789abcdef", month_ago)
	making := hold_exclusively(base + "/prepared-c/plain/." + HELD + ".lock")
	defer let_go(making)
	_ = os.change_times(base + "/prepared-c/plain/." + HELD + ".lock", month_ago, month_ago)
	testing.expect(t, hold_cache_dir(base + "/prepared-c/plain/" + HELD) == nil)
	_ = os.change_times(base + "/prepared-c/plain/" + HELD, month_ago, month_ago)
	made(base + "/prepared-c/x86_64-linux-musl/plain/" + USED, time.now())
	made(base + "/prepared-c/x86_64-linux-musl/plain/" + USED + "/.lock", time.now(), false)
	_ = os.change_times(base + "/prepared-c/x86_64-linux-musl/plain", month_ago, month_ago)
	made(base + "/macros/" + GONE + ".a", month_ago, false) // from before each was in a directory
	made(base + "/macros/" + USED, time.now())
	made(base + "/macros/" + USED + "/.lock", time.now(), false)
	made(base + "/strict-objects", time.now())
	made(base + "/strict-objects/gone.o", month_ago, false)
	made(base + "/strict-objects/used.o", time.now(), false)
	made(base + "/kit", time.now())
	made(base + "/kit/0123", month_ago, false)
	made(base + "/kit/4567", time.now(), false)
	made(base + "/loops-1", month_ago)
	testing.expect(t, hold_cache_dir(base + "/loops-2") == nil)
	_ = os.change_times(base + "/loops-2", month_ago, month_ago)
	made(base + "/since/0123", month_ago)
	made(base + "/since/records", time.now())
	made(base + "/since/records/0123.ran", month_ago, false)
	made(base + "/since/records/4567.ran", time.now(), false)
	made(base + "/since/records/.lock", time.now(), false)
	_ = os.change_times(base + "/since/records", time.now(), time.now())
	made(base + "/89ab", time.now()) // from before there were locks, used today
	made(base + "/rule-runner", time.now())
	made(base + "/rule-runner/aaaa", month_ago, false)
	made(base + "/rule-runner/bbbb", time.now(), false)
	made(base + "/source-1", month_ago)
	// A nested library's text, in a directory for each part of its name before the last, and what a killed write of it left there.
	made(base + "/source-2/nest/http", time.now())
	made(base + "/source-2/nest/http/deep.slop", month_ago, false)
	made(base + "/source-2/nest/http/deep.slop.4242.tmp", month_ago, false)
	_ = os.change_times(base + "/source-2", time.now(), time.now())
	made(base + "/notes.txt", month_ago, false) // not the cache's
	code, output := sloppy_in(".", "__prune", base, "14")
	testing.expectf(t, code == 0 && output == "", "exit %d:\n%s", code, output)
	for gone in ([]string {
		"0123abcd", "4567/programs/gone-1", "rule-runner/aaaa", "source-1", "prepared-c/plain/" + GONE, "prepared-c/plain/." + GONE + ".lock", "prepared-c/plain/.prepare-a1B2c3",
		"prepared-c/.headers-0123456789abcdef", "macros/" + GONE + ".a", "strict-objects/gone.o", "kit/0123", "loops-1", "since/0123", "since/records/0123.ran",
	}) {
		testing.expectf(t, !path_exists(fmt.tprintf("%s/%s", base, gone)), "%s wasn't pruned", gone)
	}
	for kept in ([]string {
		"4567", "4567/programs/held-2", "4567/programs/used-3", "89ab", "rule-runner/bbbb", "notes.txt", "prepared-c/plain/" + HELD, "prepared-c/plain/." + HELD + ".lock",
		"prepared-c/x86_64-linux-musl/plain/" + USED, "macros/" + USED, "strict-objects/used.o", "kit/4567", "loops-2", "since/records/4567.ran",
	}) {
		testing.expectf(t, path_exists(fmt.tprintf("%s/%s", base, kept)), "%s was pruned", kept)
	}
	for gone in ([]string{"4567/programs/used-3/used-0123456789abcdef.o.4242.tmp", "4567/programs/used-3/used-0123456789abcdef.o.4242.tmp.d", "4567/sloppy.o.4242.tmp", "mapper/fedc/reads.told.4242.tmp", "source-2/nest/http/deep.slop.4242.tmp"}) {
		testing.expectf(t, !path_exists(fmt.tprintf("%s/%s", base, gone)), "%s, left by a build that was killed, wasn't pruned", gone)
	}
	for kept in ([]string{"4567/programs/used-3/used-0123456789abcdef.o", "4567/programs/used-3/used-fedcba9876543210.o.4243.tmp", "4567/sloppy.o.4243.tmp", "mapper/fedc/reads", "source-2/nest/http/deep.slop"}) {
		testing.expectf(t, path_exists(fmt.tprintf("%s/%s", base, kept)), "%s was pruned", kept)
	}
	for name in ([]string{"x.c", "x.tmp", ".1.tmp", "x.1a.tmp", "x.c.tmp"}) do testing.expectf(t, !is_private_name(name), "%s was taken for a private name", name)

	// A run that goes on with what's in `records` keeps all of it.
	testing.expect(t, hold_cache_dir(base + "/since/records") == nil)
	made(base + "/since/records/89ab.ran", month_ago, false)
	code, output = sloppy_in(".", "__prune", base, "14")
	testing.expectf(t, code == 0 && path_exists(base + "/since/records/89ab.ran"), "records in use were pruned: exit %d:\n%s", code, output)

	// `clean` takes what nothing holds, however new, but not a directory with no lock from the last hour, which a compiler from before there were locks could be using.
	here, _ := os.get_working_directory(context.allocator)
	sloppy := fmt.tprintf("%s/build/sloppy", here)
	env := []string{fmt.tprintf("PATH=%s", os.get_env("PATH", context.temp_allocator)), fmt.tprintf("XDG_CACHE_HOME=%s/%s", here, root)}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {sloppy, "clean"}, env = env})
	testing.expectf(t, state.exit_code == 0 && strings.has_prefix(string(stdout), "removed ") && strings.contains(string(stdout), "and left 6 directories that builds running now are using"), "exit %d:\n%s%s", state.exit_code, stdout, stderr)
	for gone in ([]string {
		"4567/programs/used-3", "rule-runner/bbbb", "mapper/fedc", "prepared-c/x86_64-linux-musl/plain/" + USED, "macros/" + USED, "strict-objects/used.o", "kit/4567",
	}) {
		testing.expectf(t, !path_exists(fmt.tprintf("%s/%s", base, gone)), "%s wasn't cleaned", gone)
	}
	for kept in ([]string {
		"4567", "4567/programs/held-2", "89ab", "prepared-c/plain/" + HELD, "prepared-c/plain/." + HELD + ".lock", "loops-2", "since/records/89ab.ran", "since/records/4567.ran",
	}) {
		testing.expectf(t, path_exists(fmt.tprintf("%s/%s", base, kept)), "%s was cleaned", kept)
	}

	// A build prunes once a day, beside itself, so it's waited for here.
	_ = os.write_entire_file(root + "/hello.slop", "fn main() {\n  print(\"hi\")\n}\n")
	made(base + "/pruned", time.time_add(time.now(), -48 * time.Hour), false)
	made(base + "/cdef", month_ago)
	state, stdout, stderr, _ = exec_through_signals(os.Process_Desc{command = {sloppy, "build", "-o", root + "/hello", root + "/hello.slop"}, env = env})
	testing.expectf(t, state.exit_code == 0, "exit %d:\n%s%s", state.exit_code, stdout, stderr)
	for _ in 0 ..< 200 {
		if !path_exists(base + "/cdef") do break
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, !path_exists(base + "/cdef"), "a build a day after the last pruning didn't prune")
	info, _ := os.stat(base + "/pruned", context.temp_allocator)
	testing.expect(t, time.since(info.modification_time) < time.Hour, "and it didn't say when it had")
	_ = os.remove_all(root)
}

// A lock can be pruned while someone waits for it. They get the one that's made in its place, so two never hold it at once.
@(test)
a_lock_thats_pruned_is_made_again :: proc(t: ^testing.T) {
	path :: "build/pruned_lock"
	first := hold_exclusively(path)
	second: posix.FD = -1
	waiting := thread.create_and_start_with_poly_data(&second, proc(second: ^posix.FD) {second^ = hold_exclusively(path)})
	time.sleep(200 * time.Millisecond)
	testing.expect(t, os.remove(path) == nil)
	let_go(first)
	thread.join(waiting)
	thread.destroy(waiting)
	held, there: posix.stat_t
	testing.expect(t, posix.fstat(second, &held) == .OK && posix.stat(path, &there) == .OK && held.st_ino == there.st_ino, "what's held isn't what the next to ask would wait for")
	let_go(second)
	_ = os.remove(path)
}

// Libraries written only with what a package of a program's own can write, so a user's package can do what they do: no `$` name from the prelude or
// another library, which a program's file can't spell. Each one's text is read as a program's file would be, where such a name is an error.
// tests/openapi/test.sh also builds a server with `openapi` and `jsonschema` copied into a project as packages of its own, and gets the same document. A
// nested one's copy is in a directory for each part of its name, `queue/admin/admin.slop`, as a project's nested package's is: see
// `a_nested_library_is_what_a_users_nested_package_would_be`.
@(test)
libraries_written_as_a_users_package :: proc(t: ^testing.T) {
	AS_A_USER_WOULD :: []string{"openapi", "jsonschema"}
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	for name in AS_A_USER_WOULD {
		found := false
		for lib in LIBRARIES {
			if lib.name != name do continue
			found = true
			file := new(Source_File)
			file.path = fmt.tprintf("%s/%s.slop", name, last_segment(name))
			file.text = lib.slop
			_ = tokenize(file, lib.slop)
			for d in file.diagnostics do testing.expectf(t, false, "%s.slop is to be written as a user's package would be, and line %d says: %s", name, d.pos.line, d.message)
		}
		testing.expectf(t, found, "there's no library called %s", name)
	}
}

// Every standard library checks where a program imports it, on either engine and with the libraries its add-ons go with, by the rules a user's package is
// held to: one with a type named as one of the prelude's fails here, and not only in a program that happens to import it.
@(test)
every_library_checks_as_a_users_package_would :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	root :: "build/every_library"
	_ = os.remove_all(root)
	_ = os.make_directory_all(root)
	imports: strings.Builder
	for lib in LIBRARIES do if importable(lib) do fmt.sbprintf(&imports, "import std/%s\n", lib.name)
	here, _ := os.get_working_directory(context.allocator)
	sloppy := fmt.tprintf("%s/build/sloppy", here)
	for engine in ([]string{"sqlite", "postgres"}) {
		path := fmt.tprintf("%s/every_%s.slop", root, engine)
		schema := engine == "sqlite" ? "schema sqlite {\n  create table t (id integer primary key) strict;\n}" : "schema {\n  create table t (id bigint primary key);\n}"
		_ = os.write_entire_file(path, fmt.tprintf("%s\n%s\n\nfn main() {{}}\n", strings.to_string(imports), schema))
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {sloppy, "check", path}})
		testing.expectf(t, state.exit_code == 0, "%s: exit %d:\n%s%s", path, state.exit_code, stdout, stderr)
	}
	_ = os.remove_all(root)
}

// OpenSSL has Argon2id only from 3.2, and Ubuntu 24.04's is 3.0, where any program that signed or sealed didn't build, as Argon2id was in the same file. It's in
// a file of its own now, built only for a program that hashes or checks a password, which says what it needs. Each crypto file is compiled here with this OpenSSL's
// headers, and as with 3.0's: this OpenSSL's, with the names 3.2 added for Argon2id taken out after they're read, which their include guard then keeps out. Every
// one but Argon2id's compiles with both. Argon2id's stops with the older ones, and with this OpenSSL's it compiles where it's 3.2 or newer, as pkg-config says,
// and stops where it's older, as on Ubuntu 24.04, which the log says.
@(test)
only_argon2id_needs_openssl_3_2 :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	found, cflags, _, err := exec_through_signals(os.Process_Desc{command = {"pkg-config", "--cflags", "libcrypto"}})
	if err != nil || found.exit_code != 0 {
		testing.expectf(t, os.get_env("GITHUB_ACTIONS", context.temp_allocator) != "true", "pkg-config finds no libcrypto: %v", err)
		log.warnf("skipped: pkg-config finds no libcrypto, so OpenSSL's C can't be compiled here")
		return
	}
	_, said_version, _, _ := exec_through_signals(os.Process_Desc{command = {"pkg-config", "--modversion", "libcrypto"}})
	version := strings.trim_space(string(said_version))
	numbers := strings.split(version, ".")
	major, major_ok := strconv.parse_int(numbers[0])
	minor, minor_ok := strconv.parse_int(len(numbers) > 1 ? numbers[1] : "")
	if !major_ok || !minor_ok {
		testing.expectf(t, false, "pkg-config says libcrypto's version is %q", version)
		return
	}
	has_argon2id := major > 3 || major == 3 && minor >= 2
	others := make([dynamic]string)
	files, _ := os.read_all_directory_by_path("lib", context.allocator)
	for file in files do if strings.has_prefix(file.name, "sl_crypto") && strings.has_suffix(file.name, ".c") && file.name != "sl_crypto_argon2.c" do append(&others, file.name)
	slice.sort(others[:])
	testing.expectf(t, slice.contains(others[:], "sl_crypto_openssl.c"), "lib has no sl_crypto_openssl.c, only %v", others)
	cc := os.get_env("SLOPPY_CC", context.temp_allocator)
	if cc == "" do cc = "clang"
	dir := "build/argon2_headers"
	_ = os.make_directory_all(dir)
	compiles :: proc(cc, cflags, dir, file: string, older: bool) -> (bool, string) {
		wrapper := fmt.tprintf("%s/%s-%s", dir, older ? "older" : "this", file)
		taken_out := older ? "#include <openssl/core_names.h>\n#undef OSSL_KDF_PARAM_ARGON2_MEMCOST\n#undef OSSL_KDF_PARAM_ARGON2_LANES\n#undef OSSL_KDF_PARAM_ARGON2_VERSION\n#undef OSSL_KDF_PARAM_THREADS\n" : ""
		_ = os.write_entire_file(wrapper, fmt.tprintf("%s#include \"%s\"\n", taken_out, file))
		command := make([dynamic]string)
		append(&command, ..strings.fields(cc))
		append(&command, ..strings.fields(cflags))
		append(&command, "-fsyntax-only", "-std=gnu11", "-D_GNU_SOURCE", "-Iruntime", "-Ilib", wrapper)
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:]})
		return state.exit_code == 0, string(stderr)
	}
	NEEDS :: "are Argon2id, which OpenSSL has from 3.2"
	for file in others {
		ok, said := compiles(cc, string(cflags), dir, file, false)
		testing.expectf(t, ok, "%s doesn't compile with OpenSSL %s:\n%s", file, version, said)
		ok, said = compiles(cc, string(cflags), dir, file, true)
		testing.expectf(t, ok, "%s doesn't compile with OpenSSL 3.0's headers:\n%s", file, said)
	}
	ok, said := compiles(cc, string(cflags), dir, "sl_crypto_argon2.c", false)
	if has_argon2id {
		testing.expectf(t, ok, "sl_crypto_argon2.c doesn't compile with OpenSSL %s:\n%s", version, said)
	} else {
		testing.expectf(t, !ok && strings.contains(said, NEEDS), "sl_crypto_argon2.c with OpenSSL %s, older than 3.2, should stop and say what it needs:\n%s", version, said)
		log.warnf("not checked: that sl_crypto_argon2.c compiles with OpenSSL 3.2 or newer, as this one is %s, and it stops there, saying it needs 3.2, as it should", version)
	}
	ok, said = compiles(cc, string(cflags), dir, "sl_crypto_argon2.c", true)
	testing.expectf(t, !ok && strings.contains(said, NEEDS), "Argon2id with OpenSSL 3.0's headers should say what it needs:\n%s", said)
	_ = os.remove_all(dir)
}
