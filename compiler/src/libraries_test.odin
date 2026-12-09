#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// Every piece of C, and every file, that a build writes into the cache is hashed into the cache's name, so changing one can't reuse an object built from the old.
@(test)
everything_in_the_cache_is_in_its_name :: proc(t: ^testing.T) {
	written: [dynamic]string
	defer delete(written)
	append(&written, RUNTIME_C, RUNTIME_H, RUNTIME_PG_H, RUNTIME_SQLITE_H, RUNTIME_DB_H, RUNTIME_VECTOR_H, TASKS_LIB.c, TASKS_LIB.h, UNICODE_LIB.c, UNICODE_LIB.h)
	for lib in LIBRARIES do append(&written, lib.c, lib.h, lib.sqlite_c, lib.postgres_c)
	append(&written, TLS_LIB.c, FETCH_TLS_LIB.c, NET_TLS_LIB.c, CRYPTO_OPENSSL_LIB.c, TLS_CLIENT_H, KTLS_H, FETCH_H2_C, HTTP_H2_LIB.c, H2_C, H2_H, HPACK_C, HPACK_H)
	append(&written, WEBSOCKET_H, SHA1_H, CRC32_H, DIAL_H, CLAY_H, NANOSVG_H, NANOSVGRAST_H, LAYER_SHELL_XML)
	for font in GOOEY_FONTS do append(&written, font[1])
	append(&written, ZSTD_ENC_LIB.c, SQLITE_DECIMAL_C)
	for files in ([][][2]string{ZSTD_HEADERS, ZSTD_DECODER_C, ZSTD_ENCODER_C}) do for file in files do append(&written, file[1])
	append(&written, BROTLI_DICTIONARY_GZ)
	for files in ([][][2]string{BROTLI_HEADERS, BROTLI_DECODER_C}) do for file in files do append(&written, file[1])
	hashes := BUILT_IN_HASHES
	zstd_hashes := ZSTD_HASHES
	brotli_hashes := BROTLI_HASHES
	for text in written {
		if text == "" do continue
		hashed := hash.fnv64a(transmute([]u8)text)
		testing.expectf(t, slice.contains(hashes[:], hashed) || slice.contains(zstd_hashes[:], hashed) || slice.contains(brotli_hashes[:], hashed),"built in and written to the cache, but not in BUILT_IN_HASHES: %q", text[:min(len(text), 200)])
	}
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
	_ = os.change_times(base + "/mapper/fedc", time.now(), time.now())
	made(base + "/89ab", time.now()) // from before there were locks, used today
	made(base + "/rule-runner", time.now())
	made(base + "/rule-runner/aaaa", month_ago, false)
	made(base + "/rule-runner/bbbb", time.now(), false)
	made(base + "/source-1", month_ago)
	made(base + "/notes.txt", month_ago, false) // not the cache's
	code, output := sloppy_in(".", "__prune", base, "14")
	testing.expectf(t, code == 0 && output == "", "exit %d:\n%s", code, output)
	for gone in ([]string{"0123abcd", "4567/programs/gone-1", "rule-runner/aaaa", "source-1"}) do testing.expectf(t, !path_exists(fmt.tprintf("%s/%s", base, gone)), "%s wasn't pruned", gone)
	for kept in ([]string{"4567", "4567/programs/held-2", "4567/programs/used-3", "89ab", "rule-runner/bbbb", "notes.txt"}) do testing.expectf(t, path_exists(fmt.tprintf("%s/%s", base, kept)), "%s was pruned", kept)
	for gone in ([]string{"4567/programs/used-3/used-0123456789abcdef.o.4242.tmp", "4567/programs/used-3/used-0123456789abcdef.o.4242.tmp.d", "4567/sloppy.o.4242.tmp", "mapper/fedc/reads.told.4242.tmp"}) {
		testing.expectf(t, !path_exists(fmt.tprintf("%s/%s", base, gone)), "%s, left by a build that was killed, wasn't pruned", gone)
	}
	for kept in ([]string{"4567/programs/used-3/used-0123456789abcdef.o", "4567/programs/used-3/used-fedcba9876543210.o.4243.tmp", "4567/sloppy.o.4243.tmp", "mapper/fedc/reads"}) {
		testing.expectf(t, path_exists(fmt.tprintf("%s/%s", base, kept)), "%s was pruned", kept)
	}
	for name in ([]string{"x.c", "x.tmp", ".1.tmp", "x.1a.tmp", "x.c.tmp"}) do testing.expectf(t, !is_private_name(name), "%s was taken for a private name", name)

	// `clean` takes what nothing holds, however new, but not a directory with no lock from the last hour, which a compiler from before there were locks could be using.
	here, _ := os.get_working_directory(context.allocator)
	sloppy := fmt.tprintf("%s/build/sloppy", here)
	env := []string{fmt.tprintf("PATH=%s", os.get_env("PATH", context.temp_allocator)), fmt.tprintf("XDG_CACHE_HOME=%s/%s", here, root)}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {sloppy, "clean"}, env = env})
	testing.expectf(t, state.exit_code == 0 && strings.has_prefix(string(stdout), "removed ") && strings.contains(string(stdout), "and left 3 directories that builds running now are using"), "exit %d:\n%s%s", state.exit_code, stdout, stderr)
	for gone in ([]string{"4567/programs/used-3", "rule-runner/bbbb"}) do testing.expectf(t, !path_exists(fmt.tprintf("%s/%s", base, gone)), "%s wasn't cleaned", gone)
	for kept in ([]string{"4567", "4567/programs/held-2", "89ab"}) do testing.expectf(t, path_exists(fmt.tprintf("%s/%s", base, kept)), "%s was cleaned", kept)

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

	// A program is the same program however its path is written, and so has one directory, and one set of objects.
	for written in ([]string{fmt.tprintf("%s/%s/hello.slop", here, root), root + "/./hello.slop", "build/../" + root + "/hello.slop"}) {
		state, stdout, stderr, _ = exec_through_signals(os.Process_Desc{command = {sloppy, "build", "-o", root + "/hello", written}, env = env})
		testing.expectf(t, state.exit_code == 0, "%s: exit %d:\n%s%s", written, state.exit_code, stdout, stderr)
	}
	programs := 0
	compilers, _ := os.read_all_directory_by_path(base, context.temp_allocator)
	for each in compilers {
		built, _ := os.read_all_directory_by_path(fmt.tprintf("%s/programs", each.fullpath), context.temp_allocator)
		for program in built do if strings.has_prefix(program.name, "hello-") do programs += 1
	}
	testing.expectf(t, programs == 1, "%d directories for one program", programs)

	// With nowhere to keep anything, it says so, and what to set.
	state, stdout, stderr, _ = exec_through_signals(os.Process_Desc{command = {sloppy, "build", "-o", root + "/hello", root + "/hello.slop"}, env = env[:1]})
	testing.expectf(t, state.exit_code == 1 && strings.contains(string(stderr), "neither HOME nor XDG_CACHE_HOME is set. Set XDG_CACHE_HOME"), "exit %d:\n%s%s", state.exit_code, stdout, stderr)
	_ = os.remove_all(root)
}

// Libraries written only with what a package of a program's own can write, so a user's package can do what they do: no `$` name from the prelude or
// another library, which a program's file can't spell. Each one's text is read as a program's file would be, where such a name is an error.
// tests/openapi/test.sh also builds a server with `openapi` and `jsonschema` copied into a project as packages of its own, and gets the same document.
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
			file.path = fmt.tprintf("%s/%s.slop", name, name)
			file.text = lib.slop
			_ = tokenize(file, lib.slop)
			for d in file.diagnostics do testing.expectf(t, false, "%s.slop is to be written as a user's package would be, and line %d says: %s", name, d.pos.line, d.message)
		}
		testing.expectf(t, found, "there's no library called %s", name)
	}
}
