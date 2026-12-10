#!/usr/bin/env bash
# What the site's build stops at first when the library grows, checked without bun or node_modules: that src/shelves.ts has every package
# `sloppy doc` lists, and src/names.ts every type of the prelude, and neither has one that's gone. compiler/test.sh runs it, as the site's
# build only runs where someone builds the site.
#
#   tests/lists.sh                          with compiler/build/sloppy
#   SLOPPY=/path/to/sloppy tests/lists.sh   with another, as the build takes it
set -u
guard_seconds=60
. "$(dirname "$0")/../../compiler/tests/guard.sh"
site=$(cd "$(dirname "$0")/.." && pwd)
sloppy=${SLOPPY:-$site/../compiler/build/sloppy}
test_area="site lists"
[ -x "$sloppy" ] || skip_all "there's no compiler at $sloppy"
work=$site/.astro/tests/lists
rm -rf "$work"
mkdir -p "$work"

# As src/library.ts reads them: `Always there ... (`sloppy doc prelude`):` for each package that's always there, then a line for each library.
"$sloppy" doc >"$work/doc" || fail "\`sloppy doc\` ended with $?"
{
    sed -n 's/^\S.* (`sloppy doc \([a-z]*\)`):$/\1/p' "$work/doc"
    sed -n 's/^  \([A-Za-z0-9_/]*\): .*/\1/p' "$work/doc" | grep -vxE 'types|functions|methods on'
} | sort -u >"$work/packages"
# As src/names.ts makes the prelude's parts: what's a type or an interface, and what has something under it, as `fs` and `string` do. A type
# under `fs`, as `fs.Info`, and its methods are under `fs`.
"$sloppy" doc --machine prelude >"$work/machine" || fail "\`sloppy doc --machine prelude\` ended with $?"
awk -F'\t' '$1 == "doc" && $2 != "param" && $2 != "field" {
    name = $3
    if (index(name, ".")) { sub(/\..*$/, "", name); print name } else if ($2 == "type" || $2 == "interface") print name
}' "$work/machine" | sort -u >"$work/prelude"

# The quoted names in each `packages: [...]` and each `types: [...]` of the two lists.
sed -n '/^const written = \[/,/^\];/p' "$site/src/shelves.ts" | grep -o 'packages: \[[^]]*\]' | grep -o '"[^"]*"' | tr -d '"' | sort >"$work/shelved"
sed -n '/^const prelude = \[/,/^\];/p' "$site/src/names.ts" | grep -o 'types: \[[^]]*\]' | grep -o '"[^"]*"' | tr -d '"' | sort >"$work/placed"

compare() { # what's listed, what the compiler has, the file, and what they are
    local listed=$1 has=$2 file=$3 what=$4 missing extra twice
    [ -s "$has" ] || { fail "$file: the compiler's list of $what came out empty, so this no longer reads what \`sloppy doc\` prints"; return; }
    [ -s "$listed" ] || { fail "$file: no $what were read from it, so this no longer reads it"; return; }
    missing=$(comm -13 <(sort -u "$listed") "$has" | paste -sd, | sed 's/,/, /g')
    extra=$(comm -23 <(sort -u "$listed") "$has" | paste -sd, | sed 's/,/, /g')
    twice=$(uniq -d "$listed" | paste -sd, | sed 's/,/, /g')
    [ -z "$missing" ] || fail "$file is missing $what the compiler has: $missing"
    [ -z "$extra" ] || fail "$file has $what the compiler hasn't: $extra"
    [ -z "$twice" ] || fail "$file has these $what twice: $twice"
    [ -n "$missing$extra$twice" ] || pass "$file has all $(wc -l <"$has") $what"
}
compare "$work/shelved" "$work/packages" src/shelves.ts packages
compare "$work/placed" "$work/prelude" src/names.ts "prelude's types"
finish_tests
