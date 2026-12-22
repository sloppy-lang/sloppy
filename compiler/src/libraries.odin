package sloppy

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"

import sql "../sql"

// What `import` can name. A library is a .slop file, plus optional C (compiled once at -O2) and pkg-config packages.
Library :: struct {
	// What `import std/NAME` writes. One that belongs to another library is under that one's name, as `queue/admin` would be the queue's admin routes, and
	// its entry comes right after that one's. It isn't part of it: it's a package of its own, called `admin` where it's imported, as a project's
	// `ops/admin` would be, and importing either brings nothing of the other. `library_names_are_paths` in nested_libraries_test.odin holds every name to this.
	name:   string,
	slop:   string,
	// For a library with SQL: appended to `slop` for the engine the program uses. It runs on the program's `Db`.
	sqlite, postgres: string,
	// Appended to `slop` in a program that already uses PostgreSQL. Unlike `postgres`, importing this doesn't make a program use SQL, so what's here is
	// what a `Db` makes possible, and a program without one pays nothing for it.
	beside_postgres: string,
	// The same for a program whose `Db` is SQLite's, which gets this and not `beside_postgres`: for a library whose tables are an extra, as `session`'s store in
	// the program's own database is.
	beside_sqlite: string,
	// Appended to `slop` in a program that also imports another library. Declaring something again replaces it, and `previous(...)` in the new one calls the
	// old one. So what only that combination needs costs other programs nothing, which a branch couldn't promise for a field or a parameter.
	with:   []With,
	// The C file and header are `c_name`.c and .h in the cache. The cache is on the include path ahead of the system's, so a
	// name like `time` would replace libc's <time.h>.
	c_name: string,
	c, h:   string,
	pkgs:   []string,
	// For a library with SQL: C for the engine the program uses, built beside `c` as `c_name`_sqlite.c or _postgres.c, with that engine's packages. So a
	// program links one engine's part and the libraries it needs.
	sqlite_c, postgres_c:       string,
	sqlite_pkgs, postgres_pkgs: []string,
	// Written against the scheduler: it's only built if the program reaches tasks, and it runs on a task's stack. Its `extern`
	// functions take the runtime's types: strings are `SlString *`, lent going in and owned coming out, so text with NUL bytes survives.
	on_tasks: bool,
	// Strings passed as with `on_tasks`, in a library that doesn't need the scheduler.
	lends_strings: bool,
	// A C function `main` calls as it ends, for whatever the library is still holding.
	at_end: string,
	// The library its types are shown as part of, which gives them under the same names: `httpstatus.Status` is `http.Status` in a message and
	// in `sloppy doc`, which documents it there. For what two libraries share that can't be in either, as one imports the other. Only other
	// libraries import one of these: to a program it isn't a library, and nothing lists it. See `importable`.
	shown_as: string,
	// Libraries whose C this one's C calls. A library's C is only built into a program that calls it, so this is what says another's has to
	// be there too, when nothing in the program calls that one.
	c_needs: []string,
	extra:  proc(cc: C_Compiler, pkg_flags: []string) -> []string, // anything else to build first; returns objects to link
}

With :: struct {
	library, slop: string,
}

// Layer-shell surfaces are Wayland's, so only Linux builds them.
when ODIN_OS == .Linux {
	GOOEY_PKGS := []string{"sdl3", "sdl3-ttf", "wayland-client"}
} else {
	GOOEY_PKGS := []string{"sdl3", "sdl3-ttf"}
}

LIBRARIES := []Library {
	{
		name = "gooey",
		slop = #load("../lib/gooey.slop", string),
		c_name = "gooey",
		c = #load("../lib/gooey.c", string),
		h = #load("../lib/gooey.h", string),
		pkgs = GOOEY_PKGS,
		extra = build_gooey_extras,
	},
	{name = "math", slop = #load("../lib/math.slop", string)},
	// These name what the prelude declares: see `IMPORTED_NAMES`.
	{name = "collections", slop = #load("../lib/collections.slop", string)},
	{name = "fs", slop = #load("../lib/fs.slop", string)},
	{name = "env", slop = #load("../lib/env.slop", string)},
	{name = "program", slop = #load("../lib/program.slop", string)},
	{name = "io", slop = #load("../lib/io.slop", string)},
	{name = "tasks", slop = #load("../lib/tasks.slop", string)},
	{name = "test", slop = #load("../lib/test.slop", string)},
	{name = "uuid", slop = #load("../lib/uuid.slop", string)},
	{name = "json", slop = #load("../lib/json.slop", string)},
	{name = "html", slop = #load("../lib/html.slop", string), with = {{"build", #load("../lib/html_build.slop", string)}}},
	{name = "openapi", slop = #load("../lib/openapi.slop", string)},
	{
		name = "crypto",
		slop = #load("../lib/crypto.slop", string),
		c_name = "sl_crypto",
		c = #load("../lib/sl_crypto.c", string),
		h = #load("../lib/sl_crypto.h", string),
		lends_strings = true,
		extra = write_sha1_header,
	},
	// What a `schema` brings, by name, whose declarations are the SQL preludes': see `sql_package`.
	{name = "sql", slop = ""},
	{
		name = "dynamicsql",
		slop = #load("../lib/dynamicsql.slop", string),
		sqlite = #load("../lib/dynamicsql_sqlite.slop", string),
		postgres = #load("../lib/dynamicsql_postgres.slop", string),
		with = {{"otel", #load("../lib/dynamicsql_otel.slop", string)}},
		c_name = "sl_dynamicsql",
		c = #load("../lib/sl_dynamicsql.c", string),
		h = #load("../lib/sl_dynamicsql.h", string),
		sqlite_c = #load("../lib/sl_dynamicsql_sqlite.c", string),
		postgres_c = #load("../lib/sl_dynamicsql_postgres.c", string),
		sqlite_pkgs = {"sqlite3"},
		postgres_pkgs = {"libpq"},
		on_tasks = true,
	},
	{
		name = "pgparse",
		slop = #load("../lib/pgparse.slop", string),
		c_name = "sl_pgparse",
		c = #load("../lib/sl_pgparse.c", string),
		h = #load("../lib/sl_pgparse.h", string),
		lends_strings = true,
		at_end = "sl_pgparse_finish",
		extra = write_pg_query,
	},
	{name = "resilience", slop = #load("../lib/resilience.slop", string), with = {{"log", #load("../lib/resilience_log.slop", string)}, {"otel", #load("../lib/resilience_otel.slop", string)}}},
	{name = "cache", slop = #load("../lib/cache.slop", string), with = {{"otel", #load("../lib/cache_otel.slop", string)}}},
	{name = "httpstatus", slop = #load("../lib/httpstatus.slop", string), shown_as = "http"},
	{name = "config", slop = #load("../lib/config.slop", string), with = {{"yaml", #load("../lib/config_yaml.slop", string)}, {"toml", #load("../lib/config_toml.slop", string)}}},
	{name = "queue", slop = #load("../lib/queue.slop", string), sqlite = #load("../lib/queue_sqlite.slop", string), postgres = #load("../lib/queue_postgres.slop", string), with = {{"otel", #load("../lib/queue_otel.slop", string)}}},
	// Routes for looking at a queue, which a program adds to a group of its own. Only what `http` and `queue` give any package, as a package of a program's own could.
	{name = "queue/admin", slop = #load("../lib/queue_admin.slop", string)},
	{name = "notify", slop = #load("../lib/notify.slop", string), sqlite = #load("../lib/notify_sqlite.slop", string), postgres = #load("../lib/notify_postgres.slop", string), with = {{"otel", #load("../lib/notify_otel.slop", string)}, {"log", #load("../lib/notify_log.slop", string)}}},
	{
		name = "time",
		slop = #load("../lib/time.slop", string),
		// A zone's key, which only a program with a `Db` can have in a column.
		beside_postgres = sql.TIME_ZONES_SLOP,
		beside_sqlite = sql.TIME_ZONES_SLOP,
		c_name = "sl_time",
		c = #load("../lib/sl_time.c", string),
		h = #load("../lib/sl_time.h", string),
	},
	{
		name = "log",
		slop = #load("../lib/log.slop", string),
		c_name = "sl_log",
		c = #load("../lib/sl_log.c", string),
		h = #load("../lib/sl_log.h", string),
		lends_strings = true,
		at_end = "sl_log_finish",
	},
	{
		name = "http",
		slop = #load("../lib/http.slop", string),
		c_name = "http",
		c = #load("../lib/http.c", string),
		h = #load("../lib/http.h", string),
		with = {{"html", #load("../lib/http_html.slop", string)}, {"resilience", #load("../lib/http_resilience.slop", string)}, {"otel", #load("../lib/http_otel.slop", string)}, {"csv", #load("../lib/http_csv.slop", string)}, {"log", #load("../lib/http_log.slop", string)}, {"xml", #load("../lib/http_xml.slop", string)}, {"zstd", #load("../lib/http_zstd.slop", string)}, {"grpc", #load("../lib/http_grpc.slop", string)}},
		on_tasks = true,
		extra = write_websocket_header,
	},
	{
		name = "fetch",
		slop = #load("../lib/fetch.slop", string),
		c_name = "fetch",
		c = #load("../lib/fetch.c", string),
		h = #load("../lib/fetch.h", string),
		with = {{"otel", #load("../lib/fetch_otel.slop", string)}, {"zstd", #load("../lib/fetch_zstd.slop", string)}, {"brotli", #load("../lib/fetch_brotli.slop", string)}},
		on_tasks = true,
		extra = write_fetch_headers,
	},
	{
		name = "process",
		slop = #load("../lib/process.slop", string),
		c_name = "sl_process",
		c = #load("../lib/sl_process.c", string),
		h = #load("../lib/sl_process.h", string),
		on_tasks = true,
	},
	{
		name = "regex",
		slop = #load("../lib/regex.slop", string),
		c_name = "sl_regex",
		c = #load("../lib/sl_regex.c", string),
		h = #load("../lib/sl_regex.h", string),
		lends_strings = true,
	},
	{name = "cli", slop = #load("../lib/cli.slop", string)},
	{name = "term", slop = #load("../lib/term.slop", string), c_name = "sl_term", c = #load("../lib/sl_term.c", string), h = #load("../lib/sl_term.h", string), lends_strings = true},
	{name = "container", slop = #load("../lib/container.slop", string), beside_postgres = #load("../lib/container_postgres.slop", string)},
	{
		name = "gzip",
		slop = #load("../lib/gzip.slop", string),
		c_name = "sl_gzip",
		c = #load("../lib/sl_gzip.c", string),
		h = #load("../lib/sl_gzip.h", string),
		on_tasks = true,
		extra = write_crc32_header,
	},
	{
		name = "zstd",
		slop = #load("../lib/zstd.slop", string),
		c_name = "sl_zstd",
		c = #load("../lib/sl_zstd.c", string),
		h = #load("../lib/sl_zstd.h", string),
		on_tasks = true,
		extra = build_zstd_decoder,
	},
	{
		name = "brotli",
		slop = #load("../lib/brotli.slop", string),
		c_name = "sl_brotli",
		c = #load("../lib/sl_brotli.c", string),
		h = #load("../lib/sl_brotli.h", string),
		on_tasks = true,
		c_needs = {"gzip"},
		extra = build_brotli_decoder,
	},
	{
		name = "watch",
		slop = #load("../lib/watch.slop", string),
		c_name = "sl_watch",
		c = #load("../lib/sl_watch.c", string),
		h = #load("../lib/sl_watch.h", string),
		on_tasks = true,
	},
	{
		name = "net",
		slop = #load("../lib/net.slop", string),
		c_name = "sl_net",
		c = #load("../lib/sl_net.c", string),
		h = #load("../lib/sl_net.h", string),
		on_tasks = true,
		extra = write_dial_header,
	},
	{
		name = "mail",
		slop = #load("../lib/mail.slop", string),
		with = {{"otel", #load("../lib/mail_otel.slop", string)}, {"log", #load("../lib/mail_log.slop", string)}},
		c_name = "sl_mail",
		c = #load("../lib/sl_mail.c", string),
		h = #load("../lib/sl_mail.h", string),
		lends_strings = true,
	},
	{
		name = "binary",
		slop = #load("../lib/binary.slop", string),
		c_name = "sl_binary",
		c = #load("../lib/sl_binary.c", string),
		h = #load("../lib/sl_binary.h", string),
		lends_strings = true,
		extra = write_crc32_header,
	},
	{
		name = "dbus",
		slop = #load("../lib/dbus.slop", string),
		c_name = "sl_dbus",
		c = #load("../lib/sl_dbus.c", string),
		h = #load("../lib/sl_dbus.h", string),
		on_tasks = true,
	},
	{name = "csv", slop = #load("../lib/csv.slop", string)},
	{name = "xml", slop = #load("../lib/xml.slop", string) + #load("../lib/xml_shape.slop", string)},
	{name = "xsd", slop = #load("../lib/xsd.slop", string)},
	{name = "yaml", slop = #load("../lib/yaml.slop", string)},
	{name = "toml", slop = #load("../lib/toml.slop", string)},
	{name = "build", slop = #load("../lib/build.slop", string)},
	{name = "otel", slop =#load("../lib/otel.slop", string), with = {{"log", #load("../lib/otel_log.slop", string)}}},
	{name = "jwt", slop = #load("../lib/jwt.slop", string)},
	{name = "url", slop = #load("../lib/url.slop", string)},
	{name = "paths", slop = #load("../lib/paths.slop", string)},
	{name = "system", slop = #load("../lib/system.slop", string), c_name = "sl_system", c = #load("../lib/sl_system.c", string), h = #load("../lib/sl_system.h", string), lends_strings = true},
	{name = "random", slop = #load("../lib/random.slop", string), c_name = "sl_random", c = #load("../lib/sl_random.c", string), h = #load("../lib/sl_random.h", string)},
	{name = "archive", slop = #load("../lib/archive.slop", string), c_name = "sl_archive", c = #load("../lib/sl_archive.c", string), h = #load("../lib/sl_archive.h", string), lends_strings = true},
	{name = "zip", slop = #load("../lib/zip.slop", string)},
	{name = "tar", slop = #load("../lib/tar.slop", string), with = {{"zstd", #load("../lib/tar_zstd.slop", string)}}},
	{name = "semver", slop = #load("../lib/semver.slop", string)},
	{name = "gherkin", slop = #load("../lib/gherkin.slop", string)},
	{name = "proto", slop = #load("../lib/proto.slop", string) + PROTO_BUNDLED},
	// Its one `extern` is `http.h`'s `sl_http_named`, which takes and gives the runtime's strings, as `http`'s own do.
	{name = "grpc", slop = #load("../lib/grpc.slop", string), lends_strings = true},
	{name = "decimal", slop = #load("../lib/decimal.slop", string)},
	{name = "format", slop = #load("../lib/format.slop", string)},
	{name = "shape", slop = #load("../lib/shape.slop", string)},
	{name = "jsonschema", slop = #load("../lib/jsonschema.slop", string)},
	{name = "money", slop = #load("../lib/money.slop", string)},
	{name = "s3", slop = #load("../lib/s3.slop", string)},
	{name = "session", slop = #load("../lib/session.slop", string), beside_sqlite = #load("../lib/session_sqlite.slop", string), beside_postgres = #load("../lib/session_postgres.slop", string)},
	{name = "oidc", slop = #load("../lib/oidc.slop", string), with = {{"session", #load("../lib/oidc_session.slop", string)}, {"log", #load("../lib/oidc_log.slop", string)}}},
}

// Built like a library, but `import` can't name it: programs get it by reaching tasks.
TASKS_LIB := Library {
	c_name = "tasks",
	c = #load("../runtime/tasks.c", string),
	h = #load("../runtime/tasks.h", string),
	on_tasks = true,
}

// The same, for a program that calls a `blocking` C function, with what tells that C its task is cancelled: see SL_BLOCKING_C in tasks.c.
TASKS_BLOCKING_LIB := Library {
	c_name = "tasks_blocking",
	c = "#define SL_BLOCKING_C\n#line 1 \"tasks.c\"\n" + #load("../runtime/tasks.c", string),
	on_tasks = true, // its header is TASKS_LIB's, which the other libraries include as tasks.h
}

// Unicode's case mapping, `trim`, normalization, grapheme clusters and `Char` questions, for the prelude. It's built and linked only if a program reaches one of
// them, and a release build keeps only the tables what it calls needs. The header is the tables, generated by runtime/sl_unicode_gen.py.
UNICODE_LIB := Library {
	c_name = "sl_unicode",
	c = #load("../runtime/sl_unicode.c", string),
	h = #load("../runtime/sl_unicode.h", string),
}

// SQLite's decimal extension, built and linked only for a program whose SQLite schema has a decimal column. See `sl_sqlite_open`.
SQLITE_DECIMAL_C :: #load("../runtime/sl_sqlite_decimal.c", string)

// The part of `import std/http` that needs OpenSSL. It's built and linked only if a program reaches `http.tlsFiles`, so one that doesn't needs no OpenSSL at all.
TLS_LIB := Library {
	name = "http",
	c_name = "http_tls",
	c = #load("../lib/http_tls.c", string),
	pkgs = {"openssl"},
	on_tasks = true,
	extra = write_ktls_header,
}
TLS_ENTRY :: "sl_http_tls_load"

// The same for `import std/fetch`, reached by `fetch.systemCerts` and `fetch.caFile`, since a URL's scheme is only known once a program runs.
FETCH_TLS_LIB := Library {
	name = "fetch",
	c_name = "fetch_tls",
	c = #load("../lib/fetch_tls.c", string),
	pkgs = {"openssl"},
	on_tasks = true,
	extra = write_tls_client_header,
}
FETCH_TLS_ENTRY :: "sl_fetch_tls_config"

// The same for `import std/net`, reached by `net.systemCerts` and `net.caFile`. It and `fetch`'s each build their own copy of `tls_client.h`, so neither links the other.
NET_TLS_LIB := Library {
	name = "net",
	c_name = "sl_net_tls",
	c = #load("../lib/sl_net_tls.c", string),
	pkgs = {"openssl"},
	on_tasks = true,
	extra = write_tls_client_header,
}
NET_TLS_ENTRY :: "sl_net_tls_config"

// What a TLS client does with OpenSSL, for `fetch` and `net`.
TLS_CLIENT_H :: #load("../lib/tls_client.h", string)

@(private = "file")
write_tls_client_header :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_once(fmt.aprintf("%s/tls_client.h", cc.cache), TLS_CLIENT_H)
	return nil
}

// The kernel encrypting what a TLS server sends, which the server's BIO answers OpenSSL about.
KTLS_H :: #load("../lib/ktls.h", string)

@(private = "file")
write_ktls_header :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_once(fmt.aprintf("%s/ktls.h", cc.cache), KTLS_H)
	return nil
}

// HTTP/2 for `import std/fetch`, built and linked with TLS, or without it for a program that reaches `sl_fetch_h2_plain`, which only `fetch.http2()` leads to. So a plain
// client has none of it. `h2` and `hpack` know nothing of `fetch`, so the server uses them too.
FETCH_H2_C :: #load("../lib/fetch_h2.c", string)
FETCH_H2_LIB := Library {
	name = "fetch",
	c_name = "fetch_h2",
	c = FETCH_H2_C,
	on_tasks = true, // it runs on a task's stack and waits on the scheduler
	extra = build_h2_frames,
}
FETCH_H2_ENTRY :: "sl_fetch_h2_plain"

// Google's well-known types, from protobuf v29.3's src/google/protobuf with lib/protobuf/LICENSE, as raw strings after `import std/proto`'s own code, which reads
// them as the files an `import` names.
PROTO_BUNDLED ::
	"\nlet ANY_PROTO = ```\n" + #load("../lib/protobuf/google/protobuf/any.proto", string) + "```\n" +
	"\nlet DURATION_PROTO = ```\n" + #load("../lib/protobuf/google/protobuf/duration.proto", string) + "```\n" +
	"\nlet EMPTY_PROTO = ```\n" + #load("../lib/protobuf/google/protobuf/empty.proto", string) + "```\n" +
	"\nlet FIELD_MASK_PROTO = ```\n" + #load("../lib/protobuf/google/protobuf/field_mask.proto", string) + "```\n" +
	"\nlet STRUCT_PROTO = ```\n" + #load("../lib/protobuf/google/protobuf/struct.proto", string) + "```\n" +
	"\nlet TIMESTAMP_PROTO = ```\n" + #load("../lib/protobuf/google/protobuf/timestamp.proto", string) + "```\n" +
	"\nlet WRAPPERS_PROTO = ```\n" + #load("../lib/protobuf/google/protobuf/wrappers.proto", string) + "```\n"
H2_C :: #load("../lib/h2.c", string)
H2_H :: #load("../lib/h2.h", string)
HPACK_C :: #load("../lib/hpack.c", string)
HPACK_H :: #load("../lib/hpack.h", string)

// The frames and header blocks, for either end. A program with both ends links these once, as main.odin links each object once.
@(private = "file")
build_h2_frames :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_once(fmt.aprintf("%s/h2.h", cc.cache), H2_H)
	write_once(fmt.aprintf("%s/hpack.h", cc.cache), HPACK_H)
	objects := make([dynamic]string)
	for part in ([][2]string{{"h2", H2_C}, {"hpack", HPACK_C}}) {
		source := fmt.aprintf("%s/%s.c", cc.cache, part[0])
		write_once(source, part[1])
		object := fmt.aprintf("%s/%s.o", cc.cache, part[0])
		compile_once(cc, source, object, nil) // they don't know there's a scheduler
		append(&objects, object)
	}
	return objects[:]
}

// HTTP/2 for `import std/http`'s server, built and linked only if a program reaches `sl_http_h2_start`, which only `.http2()` leads to. So a server that doesn't ask
// for it has none of it, and needs nothing of `h2` and `hpack` either.
HTTP_H2_LIB := Library {
	name = "http",
	c_name = "http_h2",
	c = #load("../lib/http_h2.c", string),
	on_tasks = true,
	extra = build_h2_frames,
}
HTTP_H2_ENTRY :: "sl_http_h2_start"
HTTP_H2_TRAIL :: "sl_http_h2_trail" // which reaches it too, as only gRPC ends a stream with trailers

// The part of `import std/crypto` that's OpenSSL's: signatures, which `import std/jwt` checks with too, AES-GCM and Argon2id. A `crypto` extern whose C name starts with
// `CRYPTO_OPENSSL_PREFIX` reaches it, and its declarations are in `sl_crypto.h` with the rest. It needs libcrypto, not `openssl`, as there's no TLS in it. `on_tasks`
// is only for its flags: a handler calls this on a task's stack, but it doesn't need the scheduler.
CRYPTO_OPENSSL_LIB := Library {
	name = "crypto",
	c_name = "sl_crypto_openssl",
	c = #load("../lib/sl_crypto_openssl.c", string),
	pkgs = {"libcrypto"},
	on_tasks = true,
}
CRYPTO_OPENSSL_PREFIX :: "sl_openssl_"

// Argon2id, for `crypto`'s passwords, which OpenSSL has only from 3.2: built and linked only in a program that reaches a `crypto` extern whose C name starts with
// `CRYPTO_ARGON2_PREFIX`. So a program that signs or seals, and doesn't hash a password, builds with OpenSSL 3.0, and one that does says it needs 3.2.
CRYPTO_ARGON2_LIB := Library {
	name = "crypto",
	c_name = "sl_crypto_argon2",
	c = #load("../lib/sl_crypto_argon2.c", string),
	pkgs = {"libcrypto"},
	on_tasks = true,
}
CRYPTO_ARGON2_PREFIX :: "sl_openssl_argon2"

// A task's stack is small with a guard page below it, so a large frame that doesn't touch every page could step over the guard.
ON_TASKS_FLAGS := []string{"-fwrapv", "-fstack-clash-protection", "-DSLOPPY_USES_TASKS"}

// Each function and piece of data in its own section, so linking `--release` can drop what nothing reaches. A library's objects are shared by every kind of build, and
// this makes no difference to the others.
SECTION_FLAGS := []string{"-ffunction-sections", "-fdata-sections"}

CLAY_H := #load("../lib/clay.h", string)
// nanosvg, from memononen/nanosvg 239e102, for Gooey's SVG images, with its changes for Gooey marked `changed for Gooey`. Its licence is lib/nanosvg-LICENSE.txt.
NANOSVG_H := #load("../lib/nanosvg.h", string)
NANOSVGRAST_H := #load("../lib/nanosvgrast.h", string)
LAYER_SHELL_XML := #load("../lib/wlr-layer-shell-unstable-v1.xml", string)
GOOEY_FONTS := [][2]string {
	{"Geist-Regular.ttf", #load("../lib/Geist-Regular.ttf", string)},
	{"Geist-Medium.ttf", #load("../lib/Geist-Medium.ttf", string)},
	{"JetBrainsMonoNL-Regular.ttf", #load("../lib/JetBrainsMonoNL-Regular.ttf", string)},
	{"JetBrainsMonoNL-Medium.ttf", #load("../lib/JetBrainsMonoNL-Medium.ttf", string)},
}

Loaded_Library :: struct {
	lib: ^Library,
	ast: ^File_AST,
}

C_Compiler :: struct {
	cache:    string,
	words:    []string,
	sanitize: []string,
	debug_info: string, // `-g`, or `-g0` in a build for a debugger, so it has no runtime or library code to step into
}

// The libraries a program can import, which is all but those that are another's part.
importable :: proc(lib: Library) -> bool {return lib.shown_as == ""}

find_library :: proc(name: string) -> ^Library {
	for &lib in LIBRARIES {
		if lib.name == name do return &lib
	}
	return nil
}

// A library's `with` replaces what it declares again: of each function or type with the same name, the last one wins. In a replacing function, `previous(...)` calls the
// replaced one (with the same `self` if it's a method; it can be an `extern`), so that one stays, under a name nothing else can write. Only a library with a `with` goes
// through this, so everywhere else `previous` is an ordinary name.
keep_last_of_each :: proc(file: ^Source_File, ast: ^File_AST) {
	for d, i in ast.fns {
		if len(d.previous_calls) == 0 do continue
		replaced: ^Fn_Decl
		#reverse for before in ast.fns[:i] {
			if before.owner == d.owner && before.name == d.name {
				replaced = before
				break
			}
		}
		if replaced == nil {
			report(file, d.previous_calls[0].pos, d.previous_calls[0].end, fmt.tprintf("`previous` is what `%s` replaced, and nothing before it says that name", d.name))
			continue
		}
		if replaced.is_extern do replaced.c_name = replaced.name
		replaced.name = fmt.aprintf("$previous%d_%s", i, d.name)
		replaced.is_pub = false
		for callee in d.previous_calls {
			if d.owner == "" {
				callee.v = Ident{replaced.name}
				continue
			}
			base := new_clone(callee^)
			base.v = Ident{"self"}
			callee.v = Field_Expr{base, replaced.name, callee.pos, callee.end, nil}
		}
	}
	fns := make([dynamic]^Fn_Decl)
	next_fn: for d, i in ast.fns {
		for later in ast.fns[i + 1:] {
			if later.owner == d.owner && later.name == d.name do continue next_fn
		}
		append(&fns, d)
	}
	types := make([dynamic]^Type_Decl)
	next_type: for d, i in ast.types {
		for later in ast.types[i + 1:] {
			if later.name == d.name do continue next_type
		}
		append(&types, d)
	}
	ast.fns, ast.types = fns, types
}

// All of a library's source including every `with`, for readers that don't build it.
all_with :: proc(lib: Library, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, lib.slop)
	for each in lib.with do strings.write_string(&b, each.slop)
	return strings.to_string(b)
}

// Everything that ends up in the cache, hashed as the compiler is built. The cache is named after these, so a changed compiler can't reuse stale objects, and
// naming it reads none of the 10 MB. `everything_in_the_cache_is_in_its_name` checks nothing's left out.
BUILT_IN_HASHES :: [?]u64 {
	#load_hash("../runtime/sloppy.c", "fnv64a"),
	#load_hash("../runtime/cut.c", "fnv64a"), // the runtime's C ends with these two: see RUNTIME_C
	#load_hash("../runtime/cut_out.c", "fnv64a"),
	#load_hash("../runtime/sloppy.h", "fnv64a"),
	#load_hash("../runtime/sl_unicode.c", "fnv64a"),
	#load_hash("../runtime/sl_unicode.h", "fnv64a"),
	#load_hash("../runtime/sloppy_pg.h", "fnv64a"),
	#load_hash("../runtime/sloppy_sqlite.h", "fnv64a"),
	#load_hash("../runtime/sloppy_db.h", "fnv64a"),
	#load_hash("../runtime/sloppy_vector.h", "fnv64a"),
	#load_hash("../runtime/sl_decimal.h", "fnv64a"),
	#load_hash("../runtime/sl_sqlite_decimal.c", "fnv64a"),
	#load_hash("../runtime/tasks.c", "fnv64a"),
	#load_hash("../runtime/tasks.h", "fnv64a"),
	#load_hash("../lib/gooey.c", "fnv64a"),
	#load_hash("../lib/gooey.h", "fnv64a"),
	#load_hash("../lib/sl_crypto.c", "fnv64a"),
	#load_hash("../lib/sl_crypto.h", "fnv64a"),
	#load_hash("../lib/sl_dynamicsql.c", "fnv64a"),
	#load_hash("../lib/sl_dynamicsql.h", "fnv64a"),
	#load_hash("../lib/sl_dynamicsql_sqlite.c", "fnv64a"),
	#load_hash("../lib/sl_dynamicsql_postgres.c", "fnv64a"),
	#load_hash("../lib/sl_pgparse.c", "fnv64a"),
	#load_hash("../lib/sl_pgparse.h", "fnv64a"),
	#load_hash("../lib/sl_time.c", "fnv64a"),
	#load_hash("../lib/sl_time.h", "fnv64a"),
	#load_hash("../lib/sl_log.c", "fnv64a"),
	#load_hash("../lib/sl_log.h", "fnv64a"),
	#load_hash("../lib/sl_term.c", "fnv64a"),
	#load_hash("../lib/sl_term.h", "fnv64a"),
	#load_hash("../lib/http.c", "fnv64a"),
	#load_hash("../lib/http.h", "fnv64a"),
	#load_hash("../lib/fetch.c", "fnv64a"),
	#load_hash("../lib/fetch.h", "fnv64a"),
	#load_hash("../lib/sl_process.c", "fnv64a"),
	#load_hash("../lib/sl_process.h", "fnv64a"),
	#load_hash("../lib/sl_regex.c", "fnv64a"),
	#load_hash("../lib/sl_regex.h", "fnv64a"),
	#load_hash("../lib/sl_gzip.c", "fnv64a"),
	#load_hash("../lib/sl_gzip.h", "fnv64a"),
	#load_hash("../lib/sl_zstd.c", "fnv64a"),
	#load_hash("../lib/sl_zstd.h", "fnv64a"),
	#load_hash("../lib/sl_zstd_enc.c", "fnv64a"),
	#load_hash("../lib/sl_brotli.c", "fnv64a"),
	#load_hash("../lib/sl_brotli.h", "fnv64a"),
	#load_hash("../lib/sl_watch.c", "fnv64a"),
	#load_hash("../lib/sl_watch.h", "fnv64a"),
	#load_hash("../lib/sl_net.c", "fnv64a"),
	#load_hash("../lib/sl_net.h", "fnv64a"),
	#load_hash("../lib/sl_mail.c", "fnv64a"),
	#load_hash("../lib/sl_mail.h", "fnv64a"),
	#load_hash("../lib/sl_binary.c", "fnv64a"),
	#load_hash("../lib/sl_binary.h", "fnv64a"),
	#load_hash("../lib/sl_dbus.c", "fnv64a"),
	#load_hash("../lib/sl_dbus.h", "fnv64a"),
	#load_hash("../lib/sl_archive.c", "fnv64a"),
	#load_hash("../lib/sl_archive.h", "fnv64a"),
	#load_hash("../lib/sl_system.c", "fnv64a"),
	#load_hash("../lib/sl_system.h", "fnv64a"),
	#load_hash("../lib/sl_random.c", "fnv64a"),
	#load_hash("../lib/sl_random.h", "fnv64a"),
	#load_hash("../lib/http_tls.c", "fnv64a"),
	#load_hash("../lib/fetch_tls.c", "fnv64a"),
	#load_hash("../lib/sl_net_tls.c", "fnv64a"),
	#load_hash("../lib/tls_client.h", "fnv64a"),
	#load_hash("../lib/ktls.h", "fnv64a"),
	#load_hash("../lib/fetch_h2.c", "fnv64a"),
	#load_hash("../lib/http_h2.c", "fnv64a"),
	#load_hash("../lib/h2.c", "fnv64a"),
	#load_hash("../lib/h2.h", "fnv64a"),
	#load_hash("../lib/hpack.c", "fnv64a"),
	#load_hash("../lib/hpack.h", "fnv64a"),
	#load_hash("../lib/sl_crypto_openssl.c", "fnv64a"),
	#load_hash("../lib/sl_crypto_argon2.c", "fnv64a"),
	#load_hash("../lib/websocket.h", "fnv64a"),
	#load_hash("../lib/sl_dial.h", "fnv64a"),
	#load_hash("../lib/sl_sha1.h", "fnv64a"),
	#load_hash("../lib/sl_crc32.h", "fnv64a"),
	#load_hash("../lib/clay.h", "fnv64a"),
	#load_hash("../lib/nanosvg.h", "fnv64a"),
	#load_hash("../lib/nanosvgrast.h", "fnv64a"),
	#load_hash("../lib/wlr-layer-shell-unstable-v1.xml", "fnv64a"),
	#load_hash("../lib/Geist-Regular.ttf", "fnv64a"),
	#load_hash("../lib/Geist-Medium.ttf", "fnv64a"),
	#load_hash("../lib/JetBrainsMonoNL-Regular.ttf", "fnv64a"),
	#load_hash("../lib/JetBrainsMonoNL-Medium.ttf", "fnv64a"),
}

// The cache's name: what's built in, and how this build compiles it. Each hash is mixed in as fnv64a mixes a byte, so two that differ in one part always differ.
cache_key :: proc(how: ..string) -> u64 {
	key := u64(0xcbf29ce484222325)
	for part in BUILT_IN_HASHES do key = (key ~ part) * 0x100000001b3
	for part in ZSTD_HASHES do key = (key ~ part) * 0x100000001b3
	for part in BROTLI_HASHES do key = (key ~ part) * 0x100000001b3
	return (key ~ hash.fnv64a(transmute([]u8)strings.concatenate(how, context.temp_allocator))) * 0x100000001b3
}

// Several compilers can run at once, so a file in the cache only ever appears complete: it's made under a name private to this
// process, then renamed. If two race, the loser's identical file replaces the winner's, which is harmless.
private_name :: proc(path: string) -> string {
	return fmt.aprintf("%s.%d.tmp", path, os.get_pid())
}

publish :: proc(unfinished, path: string) {
	if err := os.rename(unfinished, path); err != nil {
		fmt.eprintfln("sloppy: can't rename %s to %s: %s", unfinished, path, os.error_string(err))
		os.exit(1)
	}
}

// The pieces are written one after another, so text that only needs something put in front of it isn't copied to do it.
write_atomic :: proc(path: string, pieces: ..string) {
	unfinished := private_name(path)
	if err := write_pieces(unfinished, pieces); err != nil {
		fmt.eprintfln("sloppy: can't write %s: %s", unfinished, os.error_string(err))
		os.exit(1)
	}
	publish(unfinished, path)
}

// As `write_atomic`, for a file that's no loss if it can't be written, as one for another compiler to read: says whether it was.
try_write_atomic :: proc(path: string, pieces: ..string) -> bool {
	unfinished := private_name(path)
	if write_pieces(unfinished, pieces) == nil && os.rename(unfinished, path) == nil do return true
	_ = os.remove(unfinished)
	return false
}

@(private = "file")
write_pieces :: proc(path: string, pieces: []string) -> os.Error {
	file := os.open(path, {.Write, .Create, .Trunc}, os.Permissions_Read_All + {.Write_User}) or_return
	_, err := os.write_strings(file, ..pieces)
	if closed := os.close(file); err == nil do err = closed
	return err
}

write_once :: proc(path, text: string) {
	if !path_exists(path) do write_atomic(path, text)
}

// The runtime and library compiles still to run. They're only queued, so they all run at once.
@(private = "file")
Queued_Compile :: struct {
	command:            []string,
	unfinished, object: string,
	deps:               ^C_Deps_Compile, // kept by what it read, and not published under `object`
}
@(private = "file")
queued_compiles: [dynamic]Queued_Compile

// `flags` are extra arguments for the C compiler. This only queues the compile; `compile_queued` runs it.
// A mapper can use a cheaper object until an application has built the optimised one.
compile_once :: proc(cc: C_Compiler, source, object: string, flags: []string, for_mapper := false) -> string {
	if path_exists(object) do return object
	object := object
	if for_mapper {
		object = fmt.aprintf("%s-mapper.o", strings.trim_suffix(object, ".o"))
		if path_exists(object) do return object
	}
	for queued in queued_compiles do if queued.object == object do return object
	unfinished := private_name(object)
	command := make([dynamic]string)
	append(&command, ..cc.words)
	append(&command, "-std=gnu11", "-w", for_mapper ? "-g0" : cc.debug_info, for_mapper ? "-O0" : "-O2", "-D_GNU_SOURCE", fmt.aprintf("-I%s", cc.cache))
	append(&command, ..SECTION_FLAGS)
	append(&command, ..cc.sanitize)
	append(&command, ..flags)
	append(&command, "-c", source, "-o", unfinished)
	append(&queued_compiles, Queued_Compile{command[:], unfinished, object, nil})
	return object
}

// As `compile_once`, for an object kept by what the C compiler read: see `C_Deps_Compile`. It's compiled to `deps.private`, which the build links.
compile_with_deps :: proc(cc: C_Compiler, source: string, flags: []string, deps: ^C_Deps_Compile) {
	command := make([dynamic]string)
	append(&command, ..cc.words)
	append(&command, "-std=gnu11", "-w", cc.debug_info, "-O2", "-D_GNU_SOURCE", fmt.aprintf("-I%s", cc.cache))
	append(&command, ..SECTION_FLAGS)
	append(&command, ..cc.sanitize)
	append(&command, ..flags)
	append(&command, "-MD", "-MF", deps.depfile, "-c", source, "-o", deps.private)
	append(&queued_compiles, Queued_Compile{command[:], deps.private, "", deps})
}

// Runs what's queued and `also` at once, no more at a time than there are cores. On an empty cache, the queue run one by one would be most of a build, as it's
// compiled at -O2. The queue goes first, as those take longest. Returns the runs of `also`. Whatever compiled is kept even if something else failed. A library that
// doesn't compile ends the build and deletes `made`, which is what `also` was making.
compile_queued :: proc(also: [][]string, made: []string = nil) -> []Child_Run {
	commands := make([dynamic][]string)
	for queued in queued_compiles do append(&commands, queued.command)
	append(&commands, ..also)
	runs := run_children(commands[:], capture = true, at_most = max(os.get_processor_core_count(), 1))
	exit_if_told_to_stop()
	failed := false
	for queued, i in queued_compiles {
		run := runs[i]
		if run.cant_start == "" && run.code == 0 {
			if queued.deps != nil do finish_deps(queued.deps)
			else do publish(queued.unfinished, queued.object)
			continue
		}
		failed = true
		os.remove(queued.unfinished)
		if queued.deps != nil do os.remove(queued.deps.depfile)
		if run.cant_start != "" do fmt.eprintfln("sloppy: can't run %s: %s", queued.command[0], run.cant_start)
		else do report_c_failure(queued.command[0], fmt.tprintf("%s%s", string(run.stdout), string(run.stderr)))
	}
	if failed {
		for path in made do os.remove(path)
		os.exit(1)
	}
	done := len(queued_compiles)
	clear(&queued_compiles)
	return runs[done:]
}

// Writes into the cache each library's header that the program's C includes, before any of it is compiled. A library's own is written as it's
// built, but another's extern block can name it, as `grpc`'s names `http.h`, and `grpc` has no C of its own, so it's included wherever it's
// imported, where `http` is only built in a program with tasks. A program without them, as one `grpc.client` runs to make a package, included
// a header nothing had written, unless another program had built `http` in the same cache.
write_included_headers :: proc(cache: string) {
	for loaded in c.libraries {
		if !program_reaches_library(loaded.lib) do continue
		for header in loaded.ast.includes {
			for &lib in LIBRARIES {
				if lib.h != "" && header == fmt.tprintf("%s.h", lib.c_name) do write_once(fmt.aprintf("%s/%s", cache, header), lib.h)
			}
		}
	}
}

// Builds what an imported library needs, and returns what to link.
build_library :: proc(lib: Loaded_Library, cc: C_Compiler, for_mapper := false) -> []string {
	info := lib.lib
	out := make([dynamic]string)
	link_flags: []string
	compile_flags := make([dynamic]string)
	// The part for the program's engine, chosen as `library_source` chooses its Sloppy.
	sqlite := c.sql_engine == "sqlite" && info.sqlite_c != ""
	engine, engine_c, engine_pkgs := sqlite ? "sqlite" : "postgres", sqlite ? info.sqlite_c : info.postgres_c, sqlite ? info.sqlite_pkgs : info.postgres_pkgs
	pkgs := make([dynamic]string)
	append(&pkgs, ..info.pkgs)
	if engine_c != "" do append(&pkgs, ..engine_pkgs)
	if len(pkgs) > 0 {
		link_flags = pkg_config(pkgs[:], fmt.tprintf("`import std/%s` needs %s", info.name, strings.join(pkgs[:], ", ")))
		for flag in link_flags {
			if strings.has_prefix(flag, "-I") || strings.has_prefix(flag, "-D") do append(&compile_flags, flag)
		}
	}
	extras: []string
	if info.extra != nil do extras = info.extra(cc, compile_flags[:])
	if info.h != "" do write_once(fmt.aprintf("%s/%s.h", cc.cache, info.c_name), info.h)
	if info.on_tasks do append(&compile_flags, ..ON_TASKS_FLAGS)
	parts := [][2]string{{info.c_name, info.c}, {fmt.aprintf("%s_%s", info.c_name, engine), engine_c}}
	for part in parts {
		if part[1] == "" do continue
		source := fmt.aprintf("%s/%s.c", cc.cache, part[0])
		write_once(source, part[1])
		object := fmt.aprintf("%s/%s.o", cc.cache, part[0])
		append(&out, compile_once(cc, source, object, compile_flags[:], for_mapper))
	}
	// After the library's own object, since an archive is only searched for what's wanted by that point.
	append(&out, ..extras)
	append(&out, ..link_flags)
	return out[:]
}

// The WebSocket code `http` and `fetch` share. Each includes it as a header, so both ends run the same code.
WEBSOCKET_H :: #load("../lib/websocket.h", string)

@(private = "file")
write_websocket_header :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_once(fmt.aprintf("%s/websocket.h", cc.cache), WEBSOCKET_H)
	return write_sha1_header(cc, flags)
}

// Looking up a name and connecting to it, which `fetch` and `net` both do. Each includes it as a header, so neither links the other.
DIAL_H :: #load("../lib/sl_dial.h", string)

@(private = "file")
write_dial_header :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_once(fmt.aprintf("%s/sl_dial.h", cc.cache), DIAL_H)
	return nil
}

// What `fetch` includes: the WebSocket code it shares with `http`, and the connecting it shares with `net`.
@(private = "file")
write_fetch_headers :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_dial_header(cc, flags)
	return write_websocket_header(cc, flags)
}

// SHA-1, which the WebSocket handshake and `crypto` both need. Each includes it as a header, so neither links the other.
SHA1_H :: #load("../lib/sl_sha1.h", string)

@(private = "file")
write_sha1_header :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_once(fmt.aprintf("%s/sl_sha1.h", cc.cache), SHA1_H)
	return nil
}

// CRC-32 and CRC-32C, which `gzip` and `binary` both need. Each includes it as a header, so neither links the other.
CRC32_H :: #load("../lib/sl_crc32.h", string)

@(private = "file")
write_crc32_header :: proc(cc: C_Compiler, flags: []string) -> []string {
	write_once(fmt.aprintf("%s/sl_crc32.h", cc.cache), CRC32_H)
	return nil
}

// libpg_query, as `sql/deps.sh` built it for the compiler, without debugging information. It's named by its contents, since the cache's own name doesn't
// take in something this size. A compiler built for another machine holds that machine's, which `release.sh` names.
PG_QUERY_A :: #load(#config(SLOPPY_PG_QUERY_A, "../sql/lib/libpg_query_runtime.a"), string)

@(private = "file")
write_pg_query :: proc(cc: C_Compiler, flags: []string) -> []string {
	if cross_target != "" {
		fmt.eprintfln("sloppy: `import std/pgparse` holds a library built for this machine, so `--target %s` can't link it. Build it on the target.", cross_target)
		os.exit(1)
	}
	archive := fmt.aprintf("%s/libpg_query-%x.a", cc.cache, u64(#hash(PG_QUERY_A, "fnv64a")))
	write_once(archive, PG_QUERY_A)
	out := make([]string, 1)
	out[0] = archive
	return out
}

// Gooey's other parts: Clay, the Wayland protocols and the fonts. Everything it needs ships in the compiler.
@(private = "file")
build_gooey_extras :: proc(cc: C_Compiler, flags: []string) -> []string {
	cache := cc.cache
	write_once(fmt.aprintf("%s/clay.h", cache), CLAY_H)
	clay_src := fmt.aprintf("%s/clay_impl.c", cache)
	// Clay's SIMD hash gives runs of one letter the same hash at unrelated lengths, and its table then takes them for the same text.
	write_once(clay_src, "#define CLAY_DISABLE_SIMD\n#define CLAY_IMPLEMENTATION\n#include \"clay.h\"\n")
	write_once(fmt.aprintf("%s/nanosvg.h", cache), NANOSVG_H)
	write_once(fmt.aprintf("%s/nanosvgrast.h", cache), NANOSVGRAST_H)
	nanosvg_src := fmt.aprintf("%s/nanosvg_impl.c", cache)
	write_once(nanosvg_src, "#define NANOSVG_IMPLEMENTATION\n#include \"nanosvg.h\"\n#define NANOSVGRAST_IMPLEMENTATION\n#include \"nanosvgrast.h\"\n")
	xml := fmt.aprintf("%s/layer-shell.xml", cache)
	write_once(xml, LAYER_SHELL_XML)

	// gooey.c embeds the fonts, so a program needs no other files at run time.
	for font in GOOEY_FONTS do write_once(fmt.aprintf("%s/%s", cache, font[0]), font[1])

	objects := make([dynamic]string)
	parts := make([dynamic][2]string)
	append(&parts, [2]string{clay_src, "clay"})
	append(&parts, [2]string{nanosvg_src, "nanosvg"})
	when ODIN_OS == .Linux {
	scan :: proc(kind, xml, output: string) {
		if path_exists(output) do return
		unfinished := private_name(output)
		if !exec({"wayland-scanner", kind, xml, unfinished}) do os.exit(1)
		publish(unfinished, output)
	}
	data_dir := run_child({"pkg-config", "--variable=pkgdatadir", "wayland-protocols"}, capture = true)
	exit_if_told_to_stop()
	xdg_xml := fmt.aprintf("%s/stable/xdg-shell/xdg-shell.xml", strings.trim_space(string(data_dir.stdout)))
	viewporter_xml := fmt.aprintf("%s/stable/viewporter/viewporter.xml", strings.trim_space(string(data_dir.stdout)))
	layer_code := fmt.aprintf("%s/layer-shell.c", cache)
	xdg_code := fmt.aprintf("%s/xdg-shell.c", cache)
	viewporter_code := fmt.aprintf("%s/viewporter.c", cache)
	scan("client-header", xml, fmt.aprintf("%s/wlr-layer-shell-client.h", cache))
	scan("private-code", xml, layer_code)
	scan("private-code", xdg_xml, xdg_code)
	scan("client-header", viewporter_xml, fmt.aprintf("%s/viewporter-client.h", cache))
	scan("private-code", viewporter_xml, viewporter_code)
	append(&parts, [2]string{layer_code, "layer-shell"}, [2]string{xdg_code, "xdg-shell"}, [2]string{viewporter_code, "viewporter"})
	}

	for part in parts {
		object := fmt.aprintf("%s/%s.o", cache, part[1])
		compile_once(cc, part[0], object, flags)
		append(&objects, object)
	}
	return objects[:]
}

// `sloppy build --static`, which also needs what each library needs.
static_link: bool

// The platform `sloppy build --target` builds for; empty for this machine.
cross_target: string

// A C compiler that can cross-compile with nothing but itself. Outside a project, `zig` may need its version given.
zig_cc :: proc() -> string {
	if run := run_child({"zig", "version"}, capture = true); run.cant_start == "" && run.code == 0 do return "zig cc"
	exit_if_told_to_stop()
	if run := run_child({"zig", "0.15.2", "version"}, capture = true); run.cant_start == "" && run.code == 0 do return "zig 0.15.2 cc"
	exit_if_told_to_stop()
	fmt.eprintln("sloppy: `--target` builds with `zig cc`, and there's no working `zig` on the PATH.")
	os.exit(1)
}

// The flags for these pkg-config packages. Exits with `complaint` if any are missing.
pkg_config :: proc(names: []string, complaint: string) -> []string {
	// Its answer describes this machine, and a program linked with it wouldn't be for the target, if it linked at all.
	if cross_target != "" {
		fmt.eprintfln("sloppy: %s, and only this machine's are known here, so `--target %s` can't link them. Build it on the target.", complaint, cross_target)
		os.exit(1)
	}
	command := make([dynamic]string)
	append(&command, "pkg-config", "--cflags", "--libs")
	if static_link do append(&command, "--static")
	append(&command, ..names)
	// A build can ask for the same ones twice, as a library's and as the program's `link`, and the answer doesn't change while it runs.
	asked := strings.join(command[:], " ")
	if answer, ok := pkg_config_answers[asked]; ok do return answer
	run := run_child(command[:], capture = true)
	exit_if_told_to_stop()
	if run.cant_start != "" {
		fmt.eprintfln("sloppy: %s, and there's no `pkg-config` to find %s with (%s). Install pkg-config, or pkgconf, which gives the same command.", complaint, len(names) == 1 ? "it" : "them", run.cant_start)
		os.exit(1)
	}
	if run.code != 0 {
		fmt.eprintfln("sloppy: %s:\n%s", complaint, string(run.stderr))
		os.exit(1)
	}
	if pkg_config_answers == nil do pkg_config_answers = make(map[string][]string, lasting_allocator())
	answer := strings.fields(string(run.stdout), lasting_allocator())
	for &field in answer do field = strings.clone(field, lasting_allocator())
	pkg_config_answers[strings.clone(asked, lasting_allocator())] = answer
	return answer
}

// Whether pkg-config is here and knows a package, for a question that can go without an answer.
pkg_config_knows :: proc(name: string) -> bool {
	asked := fmt.tprintf("pkg-config --exists %s", name)
	if answer, asked_before := pkg_config_answers[asked]; asked_before do return len(answer) > 0
	run := run_child({"pkg-config", "--exists", name}, capture = true)
	exit_if_told_to_stop()
	knows := run.cant_start == "" && run.code == 0
	if pkg_config_answers == nil do pkg_config_answers = make(map[string][]string, lasting_allocator())
	answer: []string
	if knows {
		answer = make([]string, 1, lasting_allocator())
		answer[0] = "yes"
	}
	pkg_config_answers[strings.clone(asked, lasting_allocator())] = answer
	return knows
}

// What pkg-config answered, for the run, in memory that outlives a test's allocator.
@(private = "file")
pkg_config_answers: map[string][]string

// What needs a pkg-config package a program links, for when it can't be found.
pkg_config_needs :: proc(name: string) -> string {
	switch name {
	case "sqlite3": return "a program with an SQLite database needs SQLite's C library, which pkg-config calls `sqlite3`"
	case "libpq": return "a program with a PostgreSQL database needs PostgreSQL's client library, which pkg-config calls `libpq`"
	case "libssl", "libcrypto": return fmt.tprintf("a program that uses OpenSSL and is linked with `--static` needs its static libraries, which pkg-config calls `%s`", name)
	}
	return fmt.tprintf("`link \"pkg:%s\"` needs `%s`", name, name)
}
