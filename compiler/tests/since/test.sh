#!/usr/bin/env bash
# `sloppy test --since REV` from outside, on git repositories made here: which changed functions it says no test ran, what isn't a change, what it says
# when it can't compare, the tests a second run leaves, and that neither the working tree nor the index is touched.
guard_seconds=400
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="since"
ulimit -c 0
sloppy=$PWD/build/sloppy
work=$PWD/build/since_run
rm -rf "$work"
mkdir -p "$work/tmp"
export TMPDIR=$work/tmp
# Its own cache, as that's where the program at a commit and the records are kept, and its own git identity, with no one's settings.
export XDG_CACHE_HOME=$work/cache
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.com GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES=$work
out=$work/out

# Not in a repository, and a commit that isn't there, are said before anything is built.
mkdir -p "$work/nogit"
printf 'fn one(): int { return 1 }\ntest "one" { assert one() == 1 }\n' >"$work/nogit/a.slop"
(cd "$work/nogit" && "$sloppy" test --since master a.slop) >"$out" 2>&1
is "outside git: it fails" 1 "$?"
check "outside git: and says so, before running anything" sh -c "grep -q \"isn't in a git repository\" '$out' && ! grep -q '^ok' '$out'"

repo=$work/repo
mkdir -p "$repo/src/shop" "$repo/src/app"
cd "$repo" || exit 1
git init -q -b master .
printf 'source: "src"\n' >sloppy.scoop
write_shop() { # a line for the top, refund's body, total's body, cancel's body, then what's after the tests
    cat >src/shop/shop.slop <<EOF
$1
import std/fs
import std/gherkin

pub type Order = { id: int, total: int }

pub fn total(o: Order): int { return $3 }
pub fn refund(o: Order): int { return $2 }
fn Order.cancel(self): Order { return Order { id: self.id, total: $4 } }
pub fn twice<T>(x: T, f: fn(T): T): T { return f(f(x)) }
pub fn port(): int { return 5432 }
$5

mutable type Cart = { var n: int }
fixture cart(): Cart { provide Cart { n: 0 } }
step "an order of {n}" (cart: Cart, n: int) { cart.n = total(Order { id: 1, total: n }) }
step "it comes to {n}" (cart: Cart, n: int) { assert cart.n == n }
step "a step no scenario uses" (cart: Cart) { cart.n = 1 }

test "a total" { assert total(Order { id: 1, total: 5 }) == 5 }
test "twice" { assert twice(1, (x) => x + 1) == 3 }
test "reads a file" { assert fs.exists("sloppy.scoop") }
EOF
}
cat >src/shop/orders.feature <<'EOF'
Feature: Orders
  Scenario: One order
    Given an order of 4
    Then it comes to 4
EOF
cat >src/app/app.slop <<'EOF'
import shop

fixture server(lifetime: .Run): int {
  provide shop.port()
}

test "app: the server" { assert try use(server) == 5432 }
EOF
write_shop "" "0 - o.total" "o.total" 0 'pub fn gone(): int { return 1 }'
git add -A
git commit -qm first
git tag first

# A run without `--since` keeps nothing for it.
"$sloppy" test >"$out" 2>&1
is "a plain run passes" 0 "$?"
check "and keeps nothing for --since" test ! -e "$XDG_CACHE_HOME/sloppy/since"

"$sloppy" test --since master >"$out" 2>&1
is "nothing changed: it passes" 0 "$?"
check "and says so" grep -qx "no function has changed since master" "$out"
# The app imports the shop, so the program at the commit is checked once, for both.
is "a package another imports isn't checked again" 1 "$(find "$XDG_CACHE_HOME/sloppy/since" -name '*.fns' | wc -l)"

# A comment that moves every line isn't a change, nor is a function that's gone. A function that's new is.
is "the working tree is clean before the edit" "" "$(git status --porcelain)"
before_index=$(sha256sum <.git/index)
write_shop "// a line at the top" "0 - o.total - 1" "o.total + 0" 1 'pub fn fresh(): int { return 3 }'
sed -i 's/cart.n = 1 }/cart.n = 2 }/' src/shop/shop.slop
"$sloppy" test --since master >"$out" 2>&1
is "changes: the tests pass, so it passes" 0 "$?"
is "changes: what wasn't run, by file and line" "changed since master and not run by any test:
  src/shop/shop.slop:8   fn refund
  src/shop/shop.slop:9   fn Order.cancel
  src/shop/shop.slop:12  fn fresh
  src/shop/shop.slop:18  step \"a step no scenario uses\"
4 of 5 changed functions weren't run" "$(sed -n '/^changed since/,$p' "$out")"
is "the working tree is as it was, but for the edit" " M src/shop/shop.slop" "$(git status --porcelain)"
is "and the index wasn't touched" "$before_index" "$(sha256sum <.git/index)"

# A second run leaves the tests that would do the same again, and still says what they ran.
"$sloppy" test --since master >"$out" 2>&1
is "again: it passes" 0 "$?"
check "again: it leaves what's as it was" grep -qx "3 of 4 tests are as they were, with everything they use, and aren't run" "$out"
check "again: but reads a file, so that one's run" grep -qx "ok      reads a file" "$out"
check "again: and the report is the same" grep -qx "4 of 5 changed functions weren't run" "$out"

# A step a scenario runs, and what a fixture of the whole run calls in its host, count as run.
sed -i 's/cart.n = total(Order { id: 1, total: n })/cart.n = total(Order { id: 1, total: n + 0 })/; s/return 5432/return 5430 + 2/' src/shop/shop.slop
"$sloppy" test --since master --machine >"$out" 2>&1
is "--machine: it passes" 0 "$?"
is "--machine: a line for each, then a count" "untested	src/shop/shop.slop	8	fn refund
untested	src/shop/shop.slop	9	fn Order.cancel
untested	src/shop/shop.slop	12	fn fresh
untested	src/shop/shop.slop	18	step \"a step no scenario uses\"
since	master	7	4" "$(grep -E '^(untested|since)	' "$out")"
check "--machine: the summary is still there" grep -q "^summary	" "$out"

# Run again without the host: what it ran is remembered while it's the same.
"$sloppy" test --since master >"$out" 2>&1
check "the host's functions are remembered when its tests are left" grep -qx "4 of 7 changed functions weren't run" "$out"

# What changes with the terminal or the session doesn't count; anything else in the environment can change what a test does, so everything's run.
TERM=something-else SSH_TTY=/dev/pts/99 COLUMNS=7 "$sloppy" test --since master >"$out" 2>&1
check "another terminal leaves the tests as they were" grep -q "as they were" "$out"
SINCE_SOMETHING=else "$sloppy" test --since master >"$out" 2>&1
check "another environment runs every test" sh -c "! grep -q 'as they were' '$out' && grep -qx '4 of 7 changed functions weren.t run' '$out'"

# A host that no longer runs a function doesn't keep it counted: the fixture is what calls `port`, until it doesn't.
sed -i 's/provide shop.port()/provide 5432/' src/app/app.slop
"$sloppy" test --since master >"$out" 2>&1
check "a fixture that no longer calls a function: it's not run" grep -q "fn port" "$out"
"$sloppy" test --since master >"$out" 2>&1
check "and again, from what's kept, with its test left" sh -c "grep -q 'as they were' '$out' && grep -q 'fn port' '$out'"
sed -i 's/provide 5432/provide shop.port()/' src/app/app.slop

# A failing test is run again, whatever changed.
sed -i 's/test "a total" { assert total(Order { id: 1, total: 5 }) == 5 }/test "a total" { assert total(Order { id: 1, total: 5 }) == 6 }/' src/shop/shop.slop
"$sloppy" test --since master >"$out" 2>&1
is "a failing test: the run fails" 1 "$?"
echo "// a comment" >>src/shop/shop.slop
"$sloppy" test --since master >"$out" 2>&1
check "a failing test is run again after an edit that changes nothing" grep -qx "FAILED  a total" "$out"
sed -i 's/== 6 }/== 5 }/' src/shop/shop.slop

# CI: an untested change fails, and every test runs.
"$sloppy" test --since master --no-untested >"$out" 2>&1
is "--no-untested: it fails" 1 "$?"
check "--no-untested: and says why" grep -qx "sloppy: 4 functions changed since master weren't run by any test, and \`--no-untested\` makes that a failure." "$out"
check "--no-untested: every test runs" sh -c "! grep -q 'as they were' '$out'"

# One package, shared out over two copies of its program.
SINCE_SOMETHING=jobs "$sloppy" test --since master --jobs 2 src/shop >"$out" 2>&1
is "--jobs: it passes" 0 "$?"
check "--jobs: every test ran, shared out" grep -qx "4 passed, 0 failed" "$out"
check "--jobs: the same report, for the one package" grep -qx "5 of 7 changed functions weren't run" "$out"

# What reports are asked for doesn't change what's said.
"$sloppy" test --since master --report console --report "junit:$work/junit.xml" >"$out" 2>&1
check "--report: the report is said as without it" grep -qx "4 of 7 changed functions weren't run" "$out"

# A commit where the program doesn't check: everything in it counts as changed.
cp src/shop/shop.slop "$work/kept.slop"
echo 'fn broken(): int { return "x" }' >>src/shop/shop.slop
git commit -qam broken
git tag broken
cp "$work/kept.slop" src/shop/shop.slop
"$sloppy" test --since broken src/shop >"$out" 2>&1
is "broken at the commit: the tests still decide" 0 "$?"
check "broken at the commit: it says so" grep -q "\`src/shop\` doesn't check at \`broken\`, so everything in it counts as changed" "$out"
check "broken at the commit: so everything counts" grep -q "fn port" "$out"

"$sloppy" test --since nope >"$out" 2>&1
is "no such commit: it fails" 1 "$?"
check "no such commit: and says so" grep -q "git has no commit \`nope\`" "$out"

# A package that doesn't build says nothing, and that's said.
printf 'test "b" { assert nothing() }\n' >src/app/broken.slop
"$sloppy" test --since first >"$out" 2>&1
check "a package that doesn't build is said to be unknown" grep -qx "what changed in src/app isn't known, as its tests didn't build" "$out"
rm src/app/broken.slop

# A file out of the repository by a link: git can't say what it was.
mkdir -p "$work/outside"
printf 'fn one(): int { return 1 }\ntest "one" { assert one() == 1 }\n' >"$work/outside/away.slop"
ln -s "$work/outside/away.slop" away.slop
"$sloppy" test --since master away.slop >"$out" 2>&1
is "a link out of the repository: it fails" 1 "$?"
check "a link out of the repository: and says so" grep -q "which isn't in the repository at" "$out"
rm away.slop

# A git that can't write the program out: nothing half written is kept.
mkdir -p "$work/bin"
real_git=$(command -v git)
printf '#!/bin/sh\ncase "$*" in *checkout-index*) echo "no room" >&2; exit 1 ;; esac\nexec %s "$@"\n' "$real_git" >"$work/bin/git"
chmod +x "$work/bin/git"
git commit -qam "after broken" --allow-empty
PATH=$work/bin:$PATH "$sloppy" test --since HEAD src/shop >"$out" 2>&1
is "a failed checkout: it fails" 1 "$?"
check "a failed checkout: and says so" grep -q "git couldn't write out the program at \`HEAD\`" "$out"
check "a failed checkout: and keeps nothing" sh -c "! find '$XDG_CACHE_HOME/sloppy/since' -newer '$work/bin/git' \\( -name tree -o -name 'tree.*' \\) | grep -q ."
"$sloppy" test --since HEAD src/shop >"$out" 2>&1
check "and with a git that works, it's read again" grep -qx "no function has changed since HEAD" "$out"

# Stopped while the program at a commit is checked: the next run checks it again, rather than keeping that it doesn't check. The run starts each check as it was
# started itself, by the name it was given, so here that's a script, where the check at the commit says it has started and then goes on until it's stopped.
mkdir -p src/big "$work/held"
printf 'pub fn g1(x: int): int { return x + 1 }\npub fn g2(x: int): int { return x + 2 }\ntest "big" { assert g1(1) == 2 }\n' >src/big/big.slop
git add -A
git commit -qm big
sed -i 's/return x + 2 }/return x + 2 + 0 }/' src/big/big.slop
cat >"$work/held/sloppy" <<EOF
#!/bin/sh
case "\$*" in *"--since-top $XDG_CACHE_HOME"*) : >"$work/held/started"; exec sleep 300 ;; esac
exec "$sloppy" "\$@"
EOF
chmod +x "$work/held/sloppy"
(exec -a "$work/held/sloppy" "$sloppy" test --since HEAD --jobs 2 src/big) >"$out" 2>&1 &
running=$!
for _ in $(seq 1 3000); do
    [ -e "$work/held/started" ] && break
    kill -0 "$running" 2>/dev/null || break
    sleep 0.02
done
check "stopped while checking at the commit: that check had started" [ -e "$work/held/started" ]
kill -TERM "$running"
wait "$running"
is "stopped while checking at the commit: it ends as stopped" 143 "$?"
check "and keeps nothing that says it doesn't check" sh -c "! find '$XDG_CACHE_HOME/sloppy/since' -name '*.failed' -newer src/big/big.slop | grep -q ."
"$sloppy" test --since HEAD src/big >"$out" 2>&1
check "so the next run doesn't say it doesn't check" sh -c "! grep -q \"doesn't check\" '$out' && grep -q 'fn g2\$' '$out'"
git checkout -q -- src/big

# Only the functions someone wrote: a query's text is part of its function, a generic function nothing makes is compared by its text, and so is a
# function's head, with its defaults. A package with no tests that nothing imports is compared too. What the compiler brings isn't listed.
data=$work/data
mkdir -p "$data/src/store" "$data/src/tools"
cd "$data" || exit 1
git init -q -b master .
printf 'source: "src"\n' >sloppy.scoop
write_store() { # the query's bound, `wrap`'s list, `greet`'s default, then the schema's other column
    cat >src/store/store.slop <<EOF
import std/sql { Db }

schema sqlite {
  create table counts (n integer not null$4);
}

pub fn big(db: Db): int {
  let found = db.sql { select n from counts where n > $1 }
  return found.ok()?.length ?? 0
}

pub fn wrap<T>(x: T): List<T> { return $2 }

pub fn greet(name: string = "$3"): string { return name }

test "nothing" { assert 1 == 1 }
EOF
}
write_store 5 "[x]" a ""
printf 'pub fn tool(): int { return 1 }\n' >src/tools/tools.slop
git add -A
git commit -qm data
"$sloppy" test --since master >"$out" 2>&1
check "nothing changed in the store" grep -qx "no function has changed since master" "$out"
write_store 6 "[x, x]" b ", m integer"
printf 'pub fn tool(): int { return 2 }\n' >src/tools/tools.slop
"$sloppy" test --since master >"$out" 2>&1
is "what changed, though nothing in C says it" "changed since master and not run by any test:
  src/store/store.slop:7   fn big
  src/store/store.slop:12  fn wrap
  src/store/store.slop:14  fn greet
  src/tools/tools.slop:1   fn tool
4 of 4 changed functions weren't run" "$(sed -n '/^changed since/,$p' "$out")"

# A directory and a single file with no project: the copy at a commit is somewhere else, and that's no change.
plain=$work/plain
mkdir -p "$plain/prog"
cd "$plain" || exit 1
git init -q -b master .
printf 'fn one(): int { return 1 }\n' >prog/a.slop
printf 'fn two(): int { return one() + 1 }\ntest "two" { assert two() == 2 }\n' >prog/b.slop
printf 'fn alone(): int { return 3 }\ntest "alone" { assert alone() == 3 }\n' >single.slop
git add -A
git commit -qm plain
"$sloppy" test --since master --no-untested prog >"$out" 2>&1
is "a directory with no project: nothing changed" "0no function has changed since master" "$?$(tail -1 "$out")"
"$sloppy" test --since master --no-untested . >"$out" 2>&1
is "the repository's own directory, named for itself: nothing changed" "0no function has changed since master" "$?$(tail -1 "$out")"
"$sloppy" test --since master --no-untested single.slop >"$out" 2>&1
is "a single file: nothing changed" "0no function has changed since master" "$?$(tail -1 "$out")"

# A submodule is read from its own repository at the commit the program has.
sub=$work/sub
mkdir -p "$sub"
cd "$sub" || exit 1
git init -q -b master .
printf 'pub fn shared(): int { return 1 }\n' >shared.slop
git add -A
git commit -qm sub
cd "$repo" || exit 1
git -c protocol.file.allow=always submodule --quiet add "$sub" src/sub
printf 'import sub\ntest "app: shared" { assert sub.shared() == 1 }\n' >src/app/sub_test.slop
git add -A
git commit -qm "with a submodule"
"$sloppy" test --since HEAD src/app >"$out" 2>&1
check "a submodule: what it was is read" sh -c "! grep -q \"doesn't check\\|submodule\" '$out' && grep -qx 'no function has changed since HEAD' '$out'"
# One whose commit its repository doesn't have is said to be why, and isn't kept as not checking.
real_commit=$(git rev-parse HEAD:src/sub)
git update-index --cacheinfo "160000,0123456789abcdef0123456789abcdef01234567,src/sub"
git commit -qm "a submodule at a commit that isn't there"
git update-index --cacheinfo "160000,$real_commit,src/sub"
git commit -qm "and back"
"$sloppy" test --since HEAD~1 src/app >"$out" 2>&1
check "a submodule that can't be followed: it's said" grep -q "the program has a submodule \`--since\` can't follow there (src/sub)" "$out"
check "and not kept as not checking" sh -c "! find '$XDG_CACHE_HOME/sloppy/since' -name '*.failed' -newer src/app/sub_test.slop | grep -q ."

# Cleaning the cache while a run goes on takes nothing it uses: not the program at the commit, which git writes there, nor what each program is made of,
# nor the package's records. Here git cleans it first, whatever it's asked, and so does the C compiler, which the program at the commit needs for its C.
mkdir -p "$work/bin"
for tool in git clang; do
    cat >"$work/bin/$tool" <<EOF
#!/bin/sh
PATH=$PATH
[ ! -e "$work/cleaned" ] || "$sloppy" clean >>"$work/cleaned"
exec $tool "\$@"
EOF
    chmod +x "$work/bin/$tool"
done
cd "$plain" || exit 1
printf '#include <stdint.h>\nint64_t k(void);\n' >prog/k.h
printf '#include "k.h"\nint64_t k(void) { return 3; }\n' >prog/k.c
printf 'link "k.c"\n\nextern "k.h" {\n  fn k(): int\n}\n\ntest "k" { assert k() == 3 }\n' >prog/c.slop
git add -A
git commit -qm "with C"
printf '#include "k.h"\nint64_t k(void) { return 1 + 2; }\n' >prog/k.c
printf 'fn unused(): int { return 2 }\n' >>prog/a.slop
: >"$work/cleaned"
PATH=$work/bin:$PATH "$sloppy" test --since master prog >"$out" 2>&1
is "the cache cleaned meanwhile: it says what it would have" "0changed since master and not run by any test:
  prog/a.slop:2  fn unused
1 of 1 changed function wasn't run" "$?$(sed -n '/^changed since/,$p' "$out")"
check "and it was cleaned while in use" grep -q "that builds running now are using" "$work/cleaned"
rm "$work/cleaned"
PATH=$work/bin:$PATH "$sloppy" test --since master prog >"$out" 2>&1
check "and what that run kept is there for the next" grep -qx "2 of 2 tests are as they were, with everything they use, and aren't run" "$out"
cd "$repo" || exit 1

# What's kept for `--since` goes with `sloppy clean`, and what's old with the pruner.
mkdir -p "$XDG_CACHE_HOME/sloppy/since/0000000000000000"
touch -d '30 days ago' "$XDG_CACHE_HOME/sloppy/since/0000000000000000"
"$sloppy" __prune "$XDG_CACHE_HOME/sloppy" 14
check "the pruner removes a commit's copy that hasn't been used" test ! -e "$XDG_CACHE_HOME/sloppy/since/0000000000000000"
check "and leaves one that has" sh -c "find '$XDG_CACHE_HOME/sloppy/since' -maxdepth 2 -name tree | grep -q ."
"$sloppy" clean >/dev/null
is "sloppy clean removes the rest" "" "$(ls -A "$XDG_CACHE_HOME/sloppy/since" 2>/dev/null)"

rm -rf "$work"
finish_tests
