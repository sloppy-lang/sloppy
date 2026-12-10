#!/usr/bin/env bash
# The document of a server with routes of every kind, against the copy here, in a debug and a release build. To change the copy on purpose, and read what changed:
#
#     sloppy run tests/openapi/shop.slop tests/openapi/shop.json
#     sloppy run tests/openapi/described.slop tests/openapi/described.json
#
# That a client made from a document refuses a body that would be turned away, as client_body.slop says. Then what real tools make of it, if they're here. They're not needed: nothing is fetched, and what's missing says it was skipped. They're found on PATH or in
# SLOPPY_OPENAPI_TOOLS, a directory that `npm install @redocly/cli openapi-typescript typescript` was run in.
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
ulimit -c 0
set -u
cd "$(dirname "$0")" || exit 1
compiler=$(cd ../.. && pwd)
sloppy=$compiler/build/sloppy
out=$compiler/build/openapi_test
rm -rf "$out"
mkdir -p "$out"

failed=0
for mode in debug release; do
	flags=()
	[ "$mode" = release ] && flags=(--release)
	if ! "$sloppy" build "${flags[@]}" -o "$out/shop-$mode" shop.slop; then
		echo "FAILED: shop.slop didn't build in $mode"
		failed=1
		continue
	fi
	timeout -k 5 60 "$out/shop-$mode" "$out/shop-$mode.json" || failed=1
	if ! diff -u shop.json "$out/shop-$mode.json"; then
		echo "FAILED: the document in $mode isn't shop.json"
		failed=1
	fi
done
[ "$failed" -eq 0 ] && echo "ok: the document is shop.json, in debug and release"

# `openapi` and the `jsonschema` it's written with as packages of a project's own, as a user's would be: they build there, and make the same document. See
# libraries_written_as_a_users_package. A nested library goes where a project's nested package is, a directory for each part of its name and the file
# named for the last, as `own/queue/admin/admin.slop` for `std/queue/admin`, and is imported there as `queue/admin`.
mkdir -p "$out/own/openapi" "$out/own/jsonschema"
sed 's|^import std/jsonschema$|import jsonschema|' "$compiler/lib/openapi.slop" >"$out/own/openapi/openapi.slop"
cp "$compiler/lib/jsonschema.slop" "$out/own/jsonschema/jsonschema.slop"
echo 'source: "."' >"$out/own/sloppy.scoop"
sed 's|^import std/openapi$|import openapi|' shop.slop >"$out/own/shop.slop"
if "$sloppy" build -o "$out/own/shop" "$out/own/shop.slop" && timeout -k 5 60 "$out/own/shop" "$out/own/shop.json" && diff -u shop.json "$out/own/shop.json"; then
	echo "ok: openapi and jsonschema as a project's own packages made shop.json"
else
	echo "FAILED: openapi and jsonschema as a project's own packages didn't make shop.json"
	failed=1
fi

# Routes whose state takes a network to make, described without it, from a directory with nothing else in it.
if "$sloppy" build -o "$out/described" described.slop && (cd "$out" && timeout -k 5 60 ./described described-made.json) && diff -u described.json "$out/described-made.json"; then
	echo "ok: openapi.describe made described.json with no state"
else
	echo "FAILED: openapi.describe didn't make described.json"
	failed=1
fi

# A client's record without a property its schema requires isn't a body it takes.
"$sloppy" check client_body.slop >"$out/client_body.log" 2>&1
if [ $? -ne 0 ] && grep -q 'the argument `body`: expected `json.Value`, but this is `api.Shape`' "$out/client_body.log"; then
	echo "ok: a record without what its schema requires isn't a body"
else
	cat "$out/client_body.log"
	echo "FAILED: client_body.slop should be refused, as \`addShape\` takes a \`json.Value\`"
	failed=1
fi

tool() { # its name: prints where it is, if it's anywhere
	if [ -x "${SLOPPY_OPENAPI_TOOLS:-}/node_modules/.bin/$1" ]; then
		echo "$SLOPPY_OPENAPI_TOOLS/node_modules/.bin/$1"
	else
		command -v "$1"
	fi
}

if redocly=$(tool redocly); then
	if timeout -k 5 120 "$redocly" lint --extends=spec --format=stylish shop.json >"$out/redocly.log" 2>&1; then
		echo "ok: Redocly says shop.json is valid OpenAPI"
	else
		cat "$out/redocly.log"
		echo "FAILED: Redocly doesn't accept shop.json"
		failed=1
	fi
else
	skip "no \`redocly\`, so nothing has said shop.json is valid"
fi

if generator=$(tool openapi-typescript); then
	if timeout -k 5 120 "$generator" shop.json -o "$out/shop.d.ts" >"$out/generator.log" 2>&1; then
		echo "ok: openapi-typescript read shop.json"
		if tsc=$(tool tsc); then
			cp consumer.ts "$out/"
			if timeout -k 5 120 "$tsc" --noEmit --strict --skipLibCheck --target es2022 --module esnext --moduleResolution bundler "$out/consumer.ts"; then
				echo "ok: consumer.ts type-checks against what it generated"
			else
				echo "FAILED: consumer.ts doesn't type-check against what openapi-typescript generated"
				failed=1
			fi
		else
			skip "no \`tsc\`, so nothing has type-checked what openapi-typescript generated"
		fi
	else
		cat "$out/generator.log"
		echo "FAILED: openapi-typescript doesn't accept shop.json"
		failed=1
	fi
else
	skip "no \`openapi-typescript\`, so nothing has generated TypeScript from shop.json"
fi

exit $((failed > 0 ? 1 : 0))
