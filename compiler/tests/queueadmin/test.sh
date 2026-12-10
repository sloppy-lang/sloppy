#!/usr/bin/env bash
# `std/queueadmin` as a package of a project's own, as a user's would be: the run tests that mount it build with it there and answer what their
# `// expect:` lines say, so the routes use nothing a user's package couldn't. See every_library_checks_as_a_users_package_would.
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
ulimit -c 0
set -u
cd "$(dirname "$0")" || exit 1
compiler=$(cd ../.. && pwd)
sloppy=$compiler/build/sloppy
out=$compiler/build/queueadmin_test
rm -rf "$out"
failed=0
for run in "$compiler/tests/run/queueadmin.slop" "$compiler/tests/run/queueadmin_limits.slop"; do
	test=$(basename "$run" .slop)
	own=$out/$test
	mkdir -p "$own/jobs"
	cp "$compiler/lib/queueadmin.slop" "$own/jobs/jobs.slop"
	echo 'source: "."' >"$own/sloppy.scoop"
	sed -e 's|^import std/queueadmin$|import jobs|' -e 's/queueadmin\./jobs./g' "$run" >"$own/main.slop"
	sed -n 's|.*// expect: \(.*\)$|\1|p' "$run" >"$own/expected"
	if "$sloppy" build -o "$own/main" "$own/main.slop" && timeout -k 5 60 "$own/main" >"$own/answered" && diff -u "$own/expected" "$own/answered"; then
		echo "ok: $test, with queueadmin as a project's own package, answers as with std/queueadmin"
	else
		echo "FAILED: $test, with queueadmin as a project's own package, didn't answer as with std/queueadmin"
		failed=1
	fi
done
exit $failed
