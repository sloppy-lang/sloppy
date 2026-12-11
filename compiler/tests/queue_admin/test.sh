#!/usr/bin/env bash
# `std/queue/admin` as a package of a project's own at `queue/admin`, as a user's would be: the run tests that mount it build with it there, changed
# only in their import, and answer what their `// expect:` lines say, so the routes use nothing a user's package couldn't. See
# every_library_checks_as_a_users_package_would.
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
ulimit -c 0
set -u
cd "$(dirname "$0")" || exit 1
compiler=$(cd ../.. && pwd)
sloppy=$compiler/build/sloppy
out=$compiler/build/queue_admin_test
rm -rf "$out"
failed=0
for run in "$compiler/tests/run/queue_admin.slop" "$compiler/tests/run/queue_admin_limits.slop"; do
	test=$(basename "$run" .slop)
	own=$out/$test
	mkdir -p "$own/queue/admin"
	cp "$compiler/lib/queue_admin.slop" "$own/queue/admin/admin.slop"
	echo 'source: "."' >"$own/sloppy.scoop"
	sed -e 's|^import std/queue/admin$|import queue/admin|' "$run" >"$own/main.slop"
	grep -q '^import queue/admin$' "$own/main.slop" || { echo "FAILED: $test doesn't import std/queue/admin as this changes it"; failed=1; continue; }
	sed -n 's|.*// expect: \(.*\)$|\1|p' "$run" >"$own/expected"
	if "$sloppy" build -o "$own/main" "$own/main.slop" && timeout -k 5 60 "$own/main" >"$own/answered" && diff -u "$own/expected" "$own/answered"; then
		echo "ok: $test, with queue/admin as a project's own package, answers as with std/queue/admin"
	else
		echo "FAILED: $test, with queue/admin as a project's own package, didn't answer as with std/queue/admin"
		failed=1
	fi
done
exit $failed
