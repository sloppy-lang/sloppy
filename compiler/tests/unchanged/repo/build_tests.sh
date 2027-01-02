#!/usr/bin/env bash
# For the compiler's tests: `-tests:sloppy.a,sloppy.b` says which. Each passes unless a file by its name in build/fails has how many more times it fails, or
# there's one for them all. What's reported is as Odin's test runner does it.
cd "$(dirname "$0")/.." || exit 1
echo "$1" >>build/asked
code=0
echo '"success": 1,' >&9
for name in $(tr ',' ' ' <<<"${1#-tests:}"); do
	name=${name#sloppy.}
	left=$(cat "build/fails/$name" 2>/dev/null || echo 0)
	if [ -e build/fails/all ] || [ "$left" -gt 0 ]; then
		echo $((left - 1)) >"build/fails/$name"
		printf '"success": false,\n"name": "%s"\n' "$name" >&9
		echo " - sloppy.$name	it failed"
		code=1
	else
		printf '"success": true,\n"name": "%s"\n' "$name" >&9
	fi
done
exit "$code"
