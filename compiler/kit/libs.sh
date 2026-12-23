#!/usr/bin/env bash
# Builds the libraries besides the C library that a program for TRIPLE can link, OpenSSL, SQLite, libpq and libpg_query, as static ones from
# pinned sources, into build/cross/TRIPLE/libs, and says where that is. `KIT_LIBS=1 kit/build.sh --target TRIPLE` runs it, for a kit whose
# `--target TRIPLE` builds programs with TLS, a database or PostgreSQL's parser.
#
#   kit/libs.sh x86_64-linux-musl        or aarch64, or -linux-gnu for a desktop app's (kit/gooey.sh), on any Linux machine
#
# A static program has these in it, so a fix to OpenSSL reaches one only when it's built again with a kit that has the fix: change the version and
# its SHA-256 here, and release. OpenSSL is 3.5, which gets fixes until April 2030, and libpq is from PostgreSQL 17, as libpg_query is. SQLite's and
# libpg_query's versions are sql/deps.sh's, the ones the compiler checks queries with.
#
# It needs zig 0.15.2 as KIT_ZIG, or ZIG, or on the PATH; and curl, make, perl, bison, flex, bzip2 and unzip. About two minutes on eight cores. What's
# there already is only built again when a version, zig's or this script changes.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
OPENSSL=3.5.10
OPENSSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
OPENSSL_URL=https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL/openssl-$OPENSSL.tar.gz
POSTGRES=17.12
POSTGRES_SHA256=9cf136a703d8ee2f83465c43be4e9e8e7930c82b0bfba13be7e2537be769ac55
POSTGRES_URL=https://ftp.postgresql.org/pub/source/v$POSTGRES/postgresql-$POSTGRES.tar.bz2

triple=${1:?"kit/libs.sh TRIPLE: x86_64 or aarch64, -linux-musl or -linux-gnu"}
case "$triple" in
x86_64-linux-musl | x86_64-linux-gnu) openssl_target=linux-x86_64 ;;
aarch64-linux-musl | aarch64-linux-gnu) openssl_target=linux-aarch64 ;;
*) echo "kit/libs.sh: $triple isn't x86_64 or aarch64, -linux-musl or -linux-gnu" >&2; exit 1 ;;
esac
zig=${KIT_ZIG:-${ZIG:-zig}}
zig_version=$($zig version) || { echo "kit/libs.sh: there's no working zig. KIT_ZIG names it, or ZIG" >&2; exit 1; }
for tool in curl make perl bison flex bzip2 unzip; do
	command -v "$tool" >/dev/null || { echo "kit/libs.sh: it needs $tool" >&2; exit 1; }
done

out=$PWD/build/cross/$triple/libs
tag="$(cat kit/libs.sh sql/deps.sh | sha256sum | cut -d' ' -f1) zig $zig_version"
if [ "$(cat "$out/.tag" 2>/dev/null)" = "$tag" ]; then
	echo "$out"
	exit 0
fi
mkdir -p build/cross/"$triple"
work=$(mktemp -d "$PWD/build/cross/$triple/.libs.XXXXXX")
trap 'rm -rf "$work"' EXIT
jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
mkdir -p "$work/new/lib" "$work/new/include" "$work/new/licenses"
# Each function in a section of its own, so a program holds only what it reaches. zig checks for undefined behavior where it isn't told not to.
# A glibc one is for the glibc kit/prepare.py names in TARGETS.
case "$triple" in *-gnu) zig_target=$triple.2.31 ;; *) zig_target=$triple ;; esac
export CC="$zig cc -target $zig_target" AR="$zig ar" RANLIB="$zig ranlib"
flags="-O2 -g0 -ffunction-sections -fdata-sections -fstack-protector-strong -fno-sanitize=undefined"
# What a library says of when it was built is the same each time.
export SOURCE_DATE_EPOCH=1767225600

fetch() { # a URL, where it goes and its SHA-256
	# A server can be away for a moment.
	curl -fsSL --retry 5 --retry-connrefused -o "$2" "$1" || { echo "kit/libs.sh: couldn't fetch $1" >&2; exit 1; }
	local got
	got=$(sha256sum "$2" | cut -d' ' -f1)
	[ "$got" = "$3" ] || { echo "kit/libs.sh: $1 isn't what was pinned: its SHA-256 is $got" >&2; exit 1; }
}

# As Alpine builds it, but for what a static program can't use: its modules, which are loaded, and with them the legacy provider.
openssl() {
	fetch "$OPENSSL_URL" "$work/openssl.tar.gz" "$OPENSSL_SHA256"
	tar -xzf "$work/openssl.tar.gz" -C "$work"
	cd "$work/openssl-$OPENSSL"
	./Configure "$openssl_target" --prefix=/usr --libdir=lib --openssldir=/etc/ssl enable-ktls \
		no-shared no-dso no-module no-engine no-legacy no-apps no-docs no-tests \
		no-async no-comp no-ec2m no-idea no-mdc2 no-rc5 no-seed no-ssl3 no-weak-ssl-ciphers no-zlib $flags
	make -j"$jobs" build_generated
	make -j"$jobs" libssl.a libcrypto.a
	cp libssl.a libcrypto.a "$work/new/lib/"
	mkdir "$work/new/include/openssl"
	cp include/openssl/*.h "$work/new/include/openssl/"
	cp LICENSE.txt "$work/new/licenses/OpenSSL.txt"
}

# libpq alone, with OpenSSL. libpgcommon_shlib.a and libpgport_shlib.a are the parts of PostgreSQL's own it calls.
postgres() {
	fetch "$POSTGRES_URL" "$work/postgres.tar.bz2" "$POSTGRES_SHA256"
	tar -xjf "$work/postgres.tar.bz2" -C "$work"
	cd "$work/postgresql-$POSTGRES"
	# A program for the target can't always run here, so it's told as much by --host, and builds nothing of its own to run.
	./configure --build="$(uname -m)-linux-gnu" --host="$triple" --prefix=/usr --with-openssl --without-readline --without-icu --without-zlib \
		CFLAGS="$flags" CPPFLAGS="-I$work/new/include" LDFLAGS="-L$work/new/lib"
	make -j"$jobs" -C src/backend generated-headers
	make -j"$jobs" -C src/common libpgcommon_shlib.a
	make -j"$jobs" -C src/port libpgport_shlib.a
	make -j"$jobs" -C src/interfaces/libpq libpq.a
	cp src/common/libpgcommon_shlib.a src/port/libpgport_shlib.a src/interfaces/libpq/libpq.a "$work/new/lib/"
	cp src/interfaces/libpq/libpq-fe.h src/interfaces/libpq/libpq-events.h src/include/postgres_ext.h src/include/pg_config_ext.h "$work/new/include/"
	cp COPYRIGHT "$work/new/licenses/PostgreSQL.txt"
}

# With what distributions build it with, which a program's own SQL may count on.
sqlite() {
	local source
	source=$(sql/deps.sh amalgamation | tail -1)
	# shellcheck disable=SC2086 # they're words
	$CC $flags -w -c "$source/sqlite3.c" -o "$work/sqlite3.o" -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_ENABLE_DBSTAT_VTAB \
		-DSQLITE_ENABLE_FTS3 -DSQLITE_ENABLE_FTS3_PARENTHESIS -DSQLITE_ENABLE_FTS4 -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_GEOPOLY -DSQLITE_ENABLE_MATH_FUNCTIONS \
		-DSQLITE_ENABLE_PREUPDATE_HOOK -DSQLITE_ENABLE_RTREE -DSQLITE_ENABLE_SESSION -DSQLITE_ENABLE_UNLOCK_NOTIFY -DSQLITE_SECURE_DELETE -DSQLITE_SOUNDEX \
		-DSQLITE_USE_URI -DSQLITE_MAX_VARIABLE_NUMBER=250000 -DSQLITE_OMIT_LOAD_EXTENSION -DHAVE_USLEEP=1
	$AR rcs "$work/new/lib/libsqlite3.a" "$work/sqlite3.o"
	cp "$source/sqlite3.h" "$source/sqlite3ext.h" "$work/new/include/"
}

pg_query() {
	ZIG=$zig sql/deps.sh cross "$zig_target"
	cp "build/cross/$zig_target/libpg_query.a" "$work/new/lib/"
}

pids=() names=()
start() { # what, then what to run, all of which goes on alongside the rest, with its output kept for where it fails
	(set -e; "$@") >"$work/$1.log" 2>&1 &
	pids+=($!) names+=("$1")
}
start sqlite
start pg_query
start openssl
failed=
finish() {
	for i in "${!pids[@]}"; do
		wait "${pids[$i]}" || { tail -30 "$work/${names[$i]}.log" >&2; echo "kit/libs.sh: building ${names[$i]} for $triple failed, as above" >&2; failed=1; }
	done
	[ -z "$failed" ] || exit 1
	pids=() names=()
}
finish
start postgres # which is linked with OpenSSL, to see what it has
finish

echo "$tag" >"$work/new/.tag"
rm -rf "$out"
mv "$work/new" "$out"
echo "built OpenSSL $OPENSSL, libpq $POSTGRES, SQLite and libpg_query for $triple" >&2
echo "$out"
