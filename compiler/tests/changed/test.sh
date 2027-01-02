#!/usr/bin/env bash
# test.sh's CHANGED, through `test.sh --which`: every step can be chosen by something other than "everything", what matches nothing runs
# everything, and a step whose scripts use a file in another step's directory is run when that file changes.
set -u
guard_seconds=120
. "$(dirname "$0")/../guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
compiler=$(cd "$here/../.." && pwd)
repo=$(cd "$compiler/.." && pwd)
cd "$repo" || exit 1

ask() { "$compiler/test.sh" --which "$@"; }
mapfile -t listed < <(ask)
[ "${#listed[@]}" -gt 50 ] || { fail "test.sh --which listed ${#listed[@]} steps"; finish_tests; }
declare -A dir_of=()
for line in "${listed[@]}"; do dir_of[${line%%$'\t'*}]=${line#*$'\t'}; done

# For each step, a file in its directory, and for each pattern in CHANGED, a path it matches.
candidates() {
	local name
	for name in "${!dir_of[@]}"; do
		[ -d "${dir_of[$name]}" ] && echo "${dir_of[$name]}/x"
		[ -f "${dir_of[$name]}" ] && echo "${dir_of[$name]}"
	done
	sed -n '/^CHANGED=(/,/^)/p' "$compiler/test.sh" | sed -n 's/^\t"\(.*\) = .*/\1/p' | tr ' ' '\n' | sed 's/\*/x/g'
}
unreached() { # each step no path chose, other than as everything
	local name
	declare -A chosen=()
	# shellcheck disable=SC2046
	while IFS=$'\t' read -r _ name; do chosen[$name]=1; done < <(ask $(candidates | sort -u) | grep -v $'\tall$')
	for name in "${!dir_of[@]}"; do [ -n "${chosen[$name]:-}" ] || echo "$name"; done
}
left=$(unreached)
[ -z "$left" ] && pass "each of ${#listed[@]} steps is chosen by some file, without running everything" || fail "chosen by nothing but everything: $left"
left=$(SLOPPY_CHANGED_DROP="compiler/sql/* compiler/src/sql_* compiler/src/prelude_sql* compiler/src/prelude_pg* compiler/src/prelude_sqlite* compiler/lib/sl_sql.* compiler/lib/sl_sqlite* compiler/lib/sl_pg.* compiler/lib/sl_pg_own.h" unreached)
case $left in *"SQL analyzer"*) pass "negative control: without the SQL line, nothing chooses the SQL analyzer" ;; *) fail "negative control: without the SQL line: $left" ;; esac

# What a plain run leaves out is steps by those names, or it would leave out nothing.
apps=$(sed -n 's/^APPS="|\(.*\)|"$/\1/p' "$compiler/test.sh" | tr '|' '\n')
unknown=""
while read -r app; do [ -n "${dir_of[$app]+set}" ] || unknown+=" $app"; done <<<"$apps"
[ -n "$apps" ] && [ -z "$unknown" ] && pass "each of the $(wc -l <<<"$apps") apps a plain run leaves out is a step" || fail "APPS names what isn't a step:$unknown"

runs() { # what it shows, `with` or `without`, the path, then what has to be among the steps it runs, or not, with `all` for everything
	local what=$1 how=$2 path=$3 got want wrong=""
	shift 3
	got=" $(ask "$path" | cut -f2 | tr '\n' ' ') "
	for want in "$@"; do
		if [[ $got == *" $want "* ]]; then [ "$how" = with ] || wrong+=" $want"; else [ "$how" = without ] || wrong+=" $want"; fi
	done
	[ -z "$wrong" ] && pass "$what" || fail "$what: $path runs$got, $how$wrong"
}
runs "a file nothing knows runs everything" with no/such/place.txt all
runs "a new file in compiler/lib that nothing loads runs everything" with compiler/lib/no_such_library.slop all
runs "test.sh itself runs everything" with compiler/test.sh all
runs "the compiler's core runs everything" with compiler/src/check.odin all
runs "the runtime runs everything" with compiler/rt/core/files.odin all
runs "fetch runs fetch, h2 and gRPC" with compiler/lib/fetch.c fetch h2 gRPC compiler
runs "fetch doesn't run an app that doesn't fetch" without compiler/lib/fetch.c window all
runs "the SQL analyzer runs its steps" with compiler/sql/analyze.odin "SQL analyzer" compiler "sql pull"
runs "the SQL analyzer doesn't run apps without a database" without compiler/sql/analyze.odin gallery window all
runs "the allocator runs each native package and the writers" with compiler/kit/codegen/scan.odin codegen x86-64 ARM64 writers compiler
runs "the optimizer runs the lab and its consumers" with compiler/opt/shape.odin optimizer "optimizer lab" "lab runner" codegen x86-64 ARM64 writers compiler
runs "Gooey runs every app" with compiler/lib/gooey.c gallery window compiler
runs "the gallery runs the gallery" with examples/gallery/gallery.slop gallery
runs "the gallery runs no other app" without examples/gallery/gallery.slop window all
runs "a library runs what imports it" with compiler/lib/dbus.slop D-Bus compiler
runs "a library doesn't run what doesn't import it" without compiler/lib/dbus.slop gallery zip all

# What a step's scripts name by `$here/../` or `$compiler/tests/` outside the step's own directory: `path step` a line.
references() {
	local name dir from file ref
	for name in "${!dir_of[@]}"; do
		dir=${dir_of[$name]}
		[ -n "$dir" ] || continue
		from=$dir
		[ -d "$dir" ] || from=${dir%/*}
		for file in $(find "$dir" -name '*.sh' -type f); do
			grep -oE '\$here/\.\./[A-Za-z0-9_./-]+|\$compiler/tests/[A-Za-z0-9_./-]+' "$file" | while read -r ref; do
				case $ref in
				\$compiler/*) ref=compiler/${ref#\$compiler/} ;;
				*) ref=$(realpath -m --relative-to="$repo" "$repo/$from/${ref#\$here/}") ;;
				esac
				case $ref in "$dir" | "$dir"/* | ../*) continue ;; esac
				# Only a file of the repo, or a directory with some, and not what a run makes.
				[ -n "$(git ls-files "$ref" 2>/dev/null | head -1)" ] && printf '%s\t%s\n' "$ref" "$name"
			done
		done
	done | sort -u
}
uncovered() {
	local ref name runs
	declare -A runs_for=()
	mapfile -t refs < <(references)
	# shellcheck disable=SC2046
	while IFS=$'\t' read -r ref name; do runs_for[$ref]+=" $name "; done < <(ask $(printf '%s\n' "${refs[@]}" | cut -f1 | sort -u))
	for line in "${refs[@]}"; do
		ref=${line%%$'\t'*} name=${line#*$'\t'}
		runs=${runs_for[$ref]:-}
		[[ $runs == *" all "* || $runs == *" $name "* ]] || echo "$name uses $ref"
	done
}
found=$(references | wc -l)
[ "$found" -gt 5 ] || fail "found only $found files a step's scripts use outside their own directory"
missing=$(uncovered)
[ -z "$missing" ] && pass "each of $found files a step's scripts use outside their directory runs that step" || fail "not run when what they use changes: $missing"
missing=$(SLOPPY_CHANGED_DROP="examples/gallery/tests/*" uncovered)
case $missing in *"D-Bus uses examples/gallery/tests/"*) pass "negative control: without gallery's line, D-Bus isn't run when gallery's tests change" ;; *) fail "negative control: without gallery's line: $missing" ;; esac

finish_tests
