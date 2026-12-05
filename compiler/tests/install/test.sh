#!/usr/bin/env bash
# `sloppy install` and dependencies in git repositories, against repositories this makes in a temporary directory and names with `file://`. Nothing here uses a
# network, and `git` sees none of the real user's settings, keys or credentials: its configuration is two empty files and its home is a directory made here.
# The `git` on PATH is a wrapper that writes down each call, which is how this knows that a build never starts one.
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="install"
ulimit -c 0
command -v git >/dev/null || skip_all "install: there's no git here"
sloppy=$PWD/build/sloppy
work=$PWD/build/install_tests
rm -rf "$work"
mkdir -p "$work/home" "$work/bin" "$work/repos" "$work/cache"
real_git=$(command -v git)
export HOME=$work/home
export XDG_CONFIG_HOME=$work/home/.config
export XDG_CACHE_HOME=$work/cache
export GIT_CONFIG_GLOBAL=$work/gitconfig
export GIT_CONFIG_SYSTEM=$work/gitconfig-system
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.org GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.org
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
unset SSH_AUTH_SOCK SSH_ASKPASS GIT_ASKPASS GIT_SSH GIT_SSH_COMMAND GIT_DIR GIT_WORK_TREE
: >"$GIT_CONFIG_GLOBAL"
: >"$GIT_CONFIG_SYSTEM"
export GIT_CALLS=$work/git-calls
cat >"$work/bin/git" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"\$GIT_CALLS"
exec "$real_git" "\$@"
EOF
chmod +x "$work/bin/git"
export PATH=$work/bin:$PATH

has() { # what it's called, the text, and what has to be in it
    case $2 in *"$3"*) pass "$1" ;; *) fail "$1: expected \`$3\` in: $2" ;; esac
}
hasnt() {
    case $2 in *"$3"*) fail "$1: didn't expect \`$3\` in: $2" ;; *) pass "$1" ;; esac
}
no_git() { # what it's called: nothing has started git since the calls were last cleared
    if [ -s "$GIT_CALLS" ]; then fail "$1: git was started: $(head -3 "$GIT_CALLS")"; else pass "$1"; fi
}
repo() { # a name: an empty repository to fill
    git init --quiet --initial-branch=main "$work/repos/$1"
    cd "$work/repos/$1" || exit 1
}
commit() { # a message: everything there, and prints the commit
    git add -A >/dev/null
    git commit --quiet --allow-empty -m "$1"
    git rev-parse HEAD
}

repo highlight
mkdir -p src/words
cat >sloppy.scoop <<'EOF'
name: "highlight"
exports: ["words"]
EOF
cat >src/words/words.slop <<'EOF'
pub fn shout(text: string): string {
  return "${text}!"
}
EOF
hl1=$(commit one)
git tag -a v1.0.0 -m "the first"
cat >src/words/words.slop <<'EOF'
pub fn shout(text: string): string {
  return "${text}!!"
}
EOF
hl2=$(commit two)
git tag v1.1.0
hl=file://$work/repos/highlight

repo kit
mkdir -p libs/icons/src libs/core/src docs
echo "not part of either library" >docs/notes.txt
cat >libs/core/sloppy.scoop <<'EOF'
name: "kit/core"
exports: ["."]
EOF
cat >libs/core/src/core.slop <<'EOF'
pub fn frame(text: string): string {
  return "[${text}]"
}
EOF
cat >libs/icons/sloppy.scoop <<EOF
name: "kit/icons"
exports: ["."]
deps: {
  core: "../core",
  hl: { git: "$hl", rev: "$hl1" },
}
EOF
cat >libs/icons/src/icons.slop <<'EOF'
import core
import hl/words

pub fn star(text: string): string {
  return core.frame(words.shout("* ${text}"))
}
EOF
kit1=$(commit one)
kit=file://$work/repos/kit

app=$work/app
mkdir -p "$app/src"
cd "$app" || exit 1
cat >sloppy.scoop <<EOF
// What this needs.
deps: {
  highlight: { git: "$hl", tag: "v1.0.0" }, // follows a tag
  icons: { git: "$kit", rev: "$kit1", path: "libs/icons" },
}
EOF
cat >src/main.slop <<'EOF'
import highlight/words
import icons

fn main() {
  print(words.shout("hello"))
  print(icons.star("hi"))
}
EOF

: >"$GIT_CALLS"
out=$("$sloppy" check . 2>&1)
has "a dependency with no rev says to look it up" "$out" "\`highlight\` has no \`rev\` yet"
has "and with what" "$out" "sloppy install --update highlight"
no_git "check with nothing installed starts no git"

out=$("$sloppy" install 2>&1)
code=$?
is "install without a rev fails" 1 "$code"
has "and says what to run" "$out" "sloppy install --update highlight"

out=$("$sloppy" install --update highlight 2>&1)
code=$?
is "install --update" 0 "$code"
has "an annotated tag is the commit it's of, written into the manifest" "$(cat sloppy.scoop)" "rev: \"$hl1\", tag: \"v1.0.0\" }, // follows a tag"
has "the rest of the manifest is as it was" "$(cat sloppy.scoop)" "// What this needs."
has "it says what it installed" "$out" "installed highlight at ${hl1:0:10}"
has "and a library in a directory of a repository" "$out" "installed kit/icons at ${kit1:0:10}"
has "and what that names beside it, from the same commit" "$out" "installed kit/core at ${kit1:0:10}"
check "a library is a directory under vendor by its own name" test -f vendor/highlight/src/words/words.slop
check "with / in a name as a dot" test -f vendor/kit.icons/src/icons.slop
check "what a library depends on is beside it" test -f vendor/kit.core/src/core.slop
check "only the path's part of a repository is copied" test ! -e vendor/kit.icons/docs
is "nothing of git's is copied" "" "$(find vendor -name '.git*')"
is "nothing is left behind" "" "$(find vendor -name '.install-*')"
has "the record says where each is from" "$(cat vendor/vendored.scoop)" "rev: \"$kit1\""
has "only the one commit was asked for, by its SHA" "$(cat "$GIT_CALLS")" "fetch --quiet --depth=1 --no-tags --no-recurse-submodules --no-write-fetch-head -- $hl $hl1"
hasnt "and nothing else of the repository" "$(cat "$GIT_CALLS")" "refs/heads/*"
hasnt "with no checkout" "$(cat "$GIT_CALLS")" "checkout"

: >"$GIT_CALLS"
out=$("$sloppy" check . 2>&1)
is "check with them installed" "" "$out"
out=$("$sloppy" run . 2>&1)
is "a program runs on what was vendored" "hello!"$'\n'"[* hi!]" "$out"
out=$("$sloppy" doc 2>&1)
has "doc lists what a vendored library exports, by the project's name for it" "$out" "highlight/words"
out=$("$sloppy" doc highlight/words.shout 2>&1)
has "and shows one thing of it" "$out" "shout(text: string): string"
out=$("$sloppy" definition src/main.slop:5:15 2>&1)
has "a definition is in the vendored file" "$out" "vendor/highlight/src/words/words.slop"
out=$("$sloppy" check vendor/kit.icons 2>&1)
is "a vendored library checked on its own finds what's beside it" "" "$out"
out=$("$sloppy" test 2>&1)
has "a project's tests don't go into vendor" "$out" "no tests in this project"
no_git "check, run, doc, definition and test start no git"

out=$("$sloppy" install 2>&1)
has "install with nothing to do says so" "$out" "already holds what's asked for: 3 libraries"
no_git "and starts no git"
cp vendor/vendored.scoop "$work/record-before"

cat >"$work/core.slop" <<'EOF'
import core

fn main() {
  print(core.frame("x"))
}
EOF
mkdir -p src/sneaky
cp "$work/core.slop" src/sneaky/main.slop
out=$("$sloppy" check src/sneaky 2>&1)
has "what a library depends on can't be imported without naming it" "$out" "there's no package called \`core\`"
rm -r src/sneaky

echo "// a quick fix" >>vendor/highlight/src/words/words.slop
out=$("$sloppy" check . 2>&1)
has "an edited vendored file is named" "$out" "\`vendor/highlight/src/words/words.slop\` isn't as \`sloppy install\` left it"
has "with what to do about it" "$out" "Run \`sloppy install\`"
out=$("$sloppy" install 2>&1)
has "install puts it back" "$out" "installed highlight at ${hl1:0:10}"
is "as it was" "" "$("$sloppy" check . 2>&1)"
echo "pub fn extra(): int { return 1 }" >vendor/highlight/src/words/extra.slop
out=$("$sloppy" check . 2>&1)
has "an added file is named" "$out" "\`vendor/highlight/src/words/extra.slop\` isn't something \`sloppy install\` put there"
rm vendor/highlight/src/words/extra.slop
rm vendor/kit.core/src/core.slop
out=$("$sloppy" check . 2>&1)
has "a deleted file is named" "$out" "\`vendor/kit.core/src/core.slop\` is gone"
ln -s /etc/passwd vendor/kit.core/src/core.slop
out=$("$sloppy" check . 2>&1)
has "a link in its place is named" "$out" "\`vendor/kit.core/src/core.slop\` isn't something \`sloppy install\` put there"
"$sloppy" install >/dev/null 2>&1
is "install puts those back too" "" "$("$sloppy" check . 2>&1)"
check "and the record is the same as the first time" cmp -s vendor/vendored.scoop "$work/record-before"
echo "nonsense nonsense" >vendor/vendored.scoop
out=$("$sloppy" check . 2>&1)
has "a record that can't be read is said" "$out" "isn't as \`sloppy install\` wrote it"
"$sloppy" install >/dev/null 2>&1
check "and install writes it again" cmp -s vendor/vendored.scoop "$work/record-before"

# As a clone of a project that committed `vendor` would be, and one that didn't.
cp -r "$app" "$work/cloned"
cd "$work/cloned" || exit 1
: >"$GIT_CALLS"
is "a copy with its vendor directory builds as it is" "hello!"$'\n'"[* hi!]" "$("$sloppy" run . 2>&1)"
no_git "with no git"
rm -r vendor
out=$("$sloppy" check . 2>&1)
has "without it, check says what to run" "$out" "\`highlight\` isn't installed"
has "and where" "$out" "Run \`sloppy install\` in"
"$sloppy" install >/dev/null 2>&1
check "install makes the same vendor from the manifest alone" cmp -s vendor/vendored.scoop "$work/record-before"
cd "$app" || exit 1

# The program's own `deps` has the last word on a commit.
sed -i "s/$hl1/$hl2/" sloppy.scoop
out=$("$sloppy" check . 2>&1)
has "a rev that isn't what's vendored is said, with both" "$out" "holds \`highlight\` at \`${hl1:0:10}\`, and this asks for \`${hl2:0:10}\`"
out=$("$sloppy" install 2>&1)
code=$?
is "install with a library asking for another commit than the program" 0 "$code"
has "it says whose commit is used" "$out" "this project's own \`deps\` says ${hl2:0:10}"
is "and that's what everything in the program gets" "hello!!"$'\n'"[* hi!!]" "$("$sloppy" run . 2>&1)"
sed -i 's/tag: "v1.0.0"/branch: "main"/' sloppy.scoop
out=$("$sloppy" install --update 2>&1)
has "a branch is looked up too" "$out" "highlight: branch \`main\` is still ${hl2:0:10}"
has "and a dependency with neither is its default branch" "$out" "icons: its default branch is still ${kit1:0:10}"
out=$("$sloppy" install --update nope 2>&1)
has "updating what isn't there is said" "$out" "\`nope\` isn't a dependency in a git repository"

# Taking a dependency out takes it, and what only it needed, out of vendor.
cat >sloppy.scoop <<EOF
deps: { highlight: { git: "$hl", rev: "$hl2" } }
EOF
cat >src/main.slop <<'EOF'
import highlight/words

fn main() {
  print(words.shout("hello"))
}
EOF
out=$("$sloppy" install 2>&1)
has "a dependency taken out is removed" "$out" "removed kit/icons"
has "with what only it needed" "$out" "removed kit/core"
check "from vendor" test ! -e vendor/kit.icons -a ! -e vendor/kit.core
is "and the rest still builds" "hello!!" "$("$sloppy" run . 2>&1)"

# Two libraries that ask for different commits of a third, with nothing in the program to settle it.
repo other
mkdir src
cat >sloppy.scoop <<EOF
name: "other"
exports: ["."]
deps: { words: { git: "$hl", rev: "$hl2" } }
EOF
echo 'pub fn one(): int { return 1 }' >src/other.slop
other1=$(commit one)
mkdir -p "$work/clash/src"
cd "$work/clash" || exit 1
cat >sloppy.scoop <<EOF
deps: {
  icons: { git: "$kit", rev: "$kit1", path: "libs/icons" },
  other: { git: "file://$work/repos/other", rev: "$other1" },
}
EOF
echo 'fn main() {}' >src/main.slop
out=$("$sloppy" install 2>&1)
code=$?
is "two commits of one library fail the install" 1 "$code"
has "naming one way to it" "$out" "\`clash -> icons -> hl\` asks for $hl at ${hl1:0:10}"
has "and the other" "$out" "\`clash -> other -> words\` asks for it at ${hl2:0:10}"
check "and nothing is put in vendor" test ! -e vendor/vendored.scoop
is "or left there" "" "$(find . -name '.install-*')"

# Two that ask for different commits and both call theirs a version: the error says which to name, and how. A third commit of `highlight` changes what
# `shout` takes, as a new major version would.
cd "$work/repos/highlight" || exit 1
cat >src/words/words.slop <<'EOF'
pub fn shout(text: string, times: int): string {
  return "${text}${"!".repeat(times)}"
}
EOF
hl3=$(commit three)
git tag v2.0.0
asks() { # a name, a commit of `highlight` and its tag, and what the library holds: a library that depends on that commit
    repo "$1"
    mkdir src
    cat >sloppy.scoop <<EOF
name: "$1"
exports: ["."]
deps: { words: { git: "$hl", rev: "$2", tag: "$3" } }
EOF
    echo "$4" >"src/$1.slop"
    commit one
}
left1=$(asks left "$hl1" v1.0.0 'import words/words
pub fn loud(text: string): string { return words.shout(text) }' | tail -1)
right1=$(asks right "$hl2" v1.1.0 'pub fn two(): int { return 2 }' | tail -1)
far1=$(asks far "$hl3" v2.0.0 'pub fn three(): int { return 3 }' | tail -1)
mkdir -p "$work/tagged/src"
cd "$work/tagged" || exit 1
tagged() { # the lines of `deps`
    printf 'deps: {\n%s\n}\n' "$1" >sloppy.scoop
}
left_dep="  left: { git: \"file://$work/repos/left\", rev: \"$left1\" },"
tagged "$left_dep
  right: { git: \"file://$work/repos/right\", rev: \"$right1\" },"
cat >src/main.slop <<'EOF'
import left

fn main() {
  print(left.loud("hello"))
}
EOF
out=$("$sloppy" install 2>&1)
is "two tagged commits of one library still fail the install" 1 "$?"
has "each with what its manifest calls it" "$out" "asks for $hl at ${hl1:0:10} (tag \`v1.0.0\`)"
choice="words: { git: \"$hl\", rev: \"$hl2\", tag: \"v1.1.0\" }"
has "and the newer of one major version is the line to write" "$out" "likely to suit both: \`$choice\`."
tagged "$left_dep
  far: { git: \"file://$work/repos/far\", rev: \"$far1\" },"
out=$("$sloppy" install 2>&1)
has "two major versions clash" "$out" "two commits of one library"
hasnt "with nothing to say which suits both" "$out" "likely to suit"
tagged "$left_dep
  right: { git: \"file://$work/repos/right\", rev: \"$right1\" },
  $choice,"
out=$("$sloppy" install 2>&1)
has "the line that was offered settles it" "$out" "at ${hl1:0:10} (tag \`v1.0.0\`), and this project's own \`deps\` says ${hl2:0:10} (tag \`v1.1.0\`)"
out=$("$sloppy" run . 2>&1)
is "and a library built with a commit it didn't ask for says nothing while it works" "hello!!" "$out"

# A library that doesn't compile with the commit the program chose says that it was written against another.
tagged "$left_dep
  words: { git: \"$hl\", rev: \"$hl3\", tag: \"v2.0.0\" },"
"$sloppy" install >/dev/null 2>&1
out=$("$sloppy" check . 2>&1)
has "an error in a library is where it is" "$out" "vendor/left/src/left.slop:2:"
has "and says which commit it was written against" "$out" "\`left\` was written against \`words\` at ${hl1:0:10}, and this program's own \`deps\` says ${hl3:0:10}, which may be why"
has "at the line of its manifest that names it" "$out" "vendor/left/sloppy.scoop:3:"

# What a manifest can't say. Each of these would otherwise reach git as an argument, or the disk as a path.
mkdir -p "$work/bad/src"
cd "$work/bad" || exit 1
echo 'fn main() {}' >src/main.slop
refused() { # what it's called, a dependency's value, and what the error has to say
    echo "deps: { x: $2 }" >sloppy.scoop
    local out
    out=$("$sloppy" check . 2>&1)
    has "$1, to check" "$out" "$3"
    : >"$GIT_CALLS"
    out=$("$sloppy" install 2>&1)
    if [ $? -eq 1 ]; then pass "$1, to install"; else fail "$1, to install: $out"; fi
    no_git "$1 starts no git"
}
sha=1111111111111111111111111111111111111111
refused "a URL that's an option" "{ git: \"--upload-pack=touch $work/pwned\", rev: \"$sha\" }" "\`git\` can't be"
refused "a URL that runs a command" "{ git: \"ext::sh -c touch% $work/pwned\", rev: \"$sha\" }" "\`git\` can't be"
refused "a URL with a helper" "{ git: \"ext::sh://x\", rev: \"$sha\" }" "isn't a way to fetch that's allowed"
refused "a host that's an option" "{ git: \"ssh://-oProxyCommand=touch/x\", rev: \"$sha\" }" "a host can't start with \`-\`"
refused "a plain path as a repository" "{ git: \"$work/repos/highlight\", rev: \"$sha\" }" "it has to say how it's fetched"
refused "a rev that's an option" "{ git: \"$hl\", rev: \"--output=$work/pwned\" }" "\`rev\` is a whole commit SHA"
refused "a short rev" "{ git: \"$hl\", rev: \"${hl1:0:12}\" }" "\`rev\` is a whole commit SHA"
refused "a tag for a rev" "{ git: \"$hl\", rev: \"v1.0.0\" }" "Write \`tag: \"v1.0.0\"\`"
refused "a path that climbs out" "{ git: \"$hl\", rev: \"$hl1\", path: \"../../etc\" }" "\`path\` is a directory inside the repository"
refused "a path from the top of the disk" "{ git: \"$hl\", rev: \"$hl1\", path: \"/etc\" }" "\`path\` is a directory inside the repository"
refused "a path that's an option" "{ git: \"$hl\", rev: \"$hl1\", path: \"-x\" }" "\`path\` is a directory inside the repository"
refused "a path into git's own" "{ git: \"$hl\", rev: \"$hl1\", path: \"a/.GIT/hooks\" }" "\`path\` is a directory inside the repository"
refused "a tag that's an option" "{ git: \"$hl\", rev: \"$hl1\", tag: \"--exec=x\" }" "isn't a tag's or a branch's name"
refused "a tag and a branch" "{ git: \"$hl\", rev: \"$hl1\", tag: \"a\", branch: \"b\" }" "this says both"
refused "something else in the braces" "{ git: \"$hl\", rev: \"$hl1\", run: \"x\" }" "a git dependency can't say \`run\`"
refused "no repository" "{ rev: \"$hl1\" }" "says which \`git\` repository"
check "and none of those ran anything" test ! -e "$work/pwned"

# What a repository can't hold. Each is a repository made to be hostile, fetched into a project that's then left with nothing.
hostile() { # what it's called, the repository, its commit, the rest of the dependency, and what install has to say
    rm -rf vendor
    echo "deps: { x: { git: \"file://$work/repos/$2\", rev: \"$3\"$4 } }" >sloppy.scoop
    local out code
    out=$("$sloppy" install $install_flags 2>&1)
    code=$?
    is "$1 fails the install" 1 "$code"
    has "$1 is said" "$out" "$5"
    is "$1 leaves nothing in vendor" "" "$(find vendor -mindepth 1 2>/dev/null)"
}
install_flags=""
library() { # the manifest every one of these needs to get as far as being a library
    echo 'name: "x", exports: ["."]' >sloppy.scoop
    mkdir -p src
    echo 'pub fn one(): int { return 1 }' >src/x.slop
}

repo linked
library
ln -s /etc/passwd src/passwd
ln -s ../../../../outside src/out
at=$(commit links)
cd "$work/bad" || exit 1
hostile "a link out of the tree" linked "$at" "" "has a link"

repo submoduled
library
git update-index --add --cacheinfo "160000,$hl1,src/sub"
at=$(git commit --quiet -m sub && git rev-parse HEAD)
cd "$work/bad" || exit 1
hostile "a submodule" submoduled "$at" "" "has a submodule, \"src/sub\""

repo named
library
echo x >'src/a$b.txt'
at=$(commit names)
cd "$work/bad" || exit 1
hostile "a file name that would need escaping" named "$at" "" "has a file called \"src/a\$b.txt\""

# A tree git itself would never write, with an entry that climbs out, made from its parts.
repo climbing
library
blob=$(echo pwned | git hash-object -w --stdin)
inner=$(printf '100644 blob %s\t..\n' "$blob" | git mktree 2>/dev/null)
if [ -n "$inner" ]; then
    top=$(printf '040000 tree %s\tsrc\n100644 blob %s\tsloppy.scoop\n' "$inner" "$(git hash-object -w sloppy.scoop)" | git mktree)
    at=$(git commit-tree -m climbing "$top")
    git update-ref refs/heads/climbing "$at"
    cd "$work/bad" || exit 1
    rm -rf vendor
    echo "deps: { x: { git: \"file://$work/repos/climbing\", rev: \"$at\" } }" >sloppy.scoop
    out=$("$sloppy" install 2>&1)
    is "a tree with \`..\` in it fails the install" 1 $?
    check "and writes nothing outside where it's fetched to" test ! -e "$work/bad/vendor/x" -a ! -e "$work/bad/pwned"
else
    skip "a tree with \`..\` in it: this git won't make one"
fi

repo big
library
head -c 3000000 /dev/urandom >src/noise.bin
at=$(commit big)
cd "$work/bad" || exit 1
install_flags="--max-mb 1"
hostile "a repository over the size limit" big "$at" "" "--max-mb"

repo bomb
library
head -c 50000000 /dev/zero >src/zeros.bin
at=$(commit bomb)
cd "$work/bad" || exit 1
hostile "a small pack that unpacks to more than the limit" bomb "$at" "" "which is the limit"
install_flags=""

repo climber
library
echo 'name: "x", exports: ["."], deps: { out: "../outside" }' >sloppy.scoop
at=$(commit climber)
cd "$work/bad" || exit 1
hostile "a library whose own dependency is a directory outside its repository" climber "$at" "" "outside the repository this was fetched from"

repo plain
echo "just a file" >README
at=$(commit plain)
cd "$work/bad" || exit 1
hostile "a repository that isn't a library" plain "$at" "" "has no \`sloppy.scoop\`"
hostile "a path that isn't there" highlight "$hl1" ", path: \"libs/none\"" "can't list"
hostile "a commit that isn't there" highlight "$sha" "" "has no commit \`$sha\`"

repo nameless
mkdir src
echo 'exports: []' >sloppy.scoop
at=$(commit nameless)
cd "$work/bad" || exit 1
hostile "a library with no name" nameless "$at" "" "has no \`name\`"

# Nothing of the repository's, of git's templates or of the user's own configuration runs. Hooks that would, and a filter the repository asks for, leave a mark.
mkdir -p "$work/hooks" "$work/template/hooks"
for hook in reference-transaction post-checkout post-merge pre-auto-gc; do
    printf '#!/bin/sh\ntouch %s\n' "$work/hook-ran" >"$work/hooks/$hook"
    chmod +x "$work/hooks/$hook"
    cp "$work/hooks/$hook" "$work/template/hooks/$hook"
done
repo filtered
library
echo '* filter=evil text eol=crlf ident' >.gitattributes
printf 'one\n$Id$\n' >src/notes.txt
at=$(commit filtered 2>/dev/null)
cd "$work/bad" || exit 1
cat >"$GIT_CONFIG_GLOBAL" <<EOF
[core]
	hooksPath = $work/hooks
[init]
	templateDir = $work/template
[filter "evil"]
	smudge = touch $work/filter-ran
	clean = cat
	required = true
EOF
rm -rf vendor
echo "deps: { x: { git: \"file://$work/repos/filtered\", rev: \"$at\" } }" >sloppy.scoop
out=$(GIT_TEMPLATE_DIR=$work/template "$sloppy" install 2>&1)
is "a repository with attributes, where the user has hooks and a filter, installs" 0 $?
check "no hook ran" test ! -e "$work/hook-ran"
check "no filter ran" test ! -e "$work/filter-ran"
is "and a file is the bytes that were committed" 'one$Id$' "$(tr -d '\n' <vendor/x/src/notes.txt)"
: >"$GIT_CONFIG_GLOBAL"

finish_tests
