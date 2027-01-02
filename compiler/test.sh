#!/usr/bin/env bash
# Runs the compiler's tests: the samples, the deliberate mistakes, and broken code that mustn't crash it.
#
#   ./test.sh               everything but the apps (APPS below) and the steps whose programs are what they were when they last passed (tests/unchanged.sh), and
#                           it goes on past a failure to report them all
#   ./test.sh --all         everything, those steps and the apps too
#   ./test.sh --changed [BASE]   the steps what changed since BASE touches, committed or not, the apps among them: see CHANGED below. BASE is where this branch left master unless given
#   ./test.sh --quick       about a minute, for while changing something: no broken-code sweeps, servers or apps, and no timed programs. It does say whether the
#                           compiler still compiles for WebAssembly
#   ./test.sh --only a,b    just those compiler tests, by name
#   ./test.sh --lanes a,b   just those lanes, of those in LANES below without `_lane`, and `sweeps`: the Nightly runs a few on each of its machines
#   ./test.sh --which PATH...    nothing run: each path and a step it would run, a line each, or `all`; with no paths, each step and its directory
#
# All but the last two write build/test-results/junit.xml, with a suite for each step and a test for each check. A script that can't run here exits with 77, which shows as SKIP.
# A step that fails runs again once the rest have ended, by itself, and if it passes then it's listed and the run hasn't failed: see `run_failed_again`.
#
# Anything else is passed to `odin test`.
set -uo pipefail
cd "$(dirname "$0")"
which=false
[ "${1:-}" = --which ] && which=true

# These run many sanitized programs. A hard limit means a runaway one gets killed, instead of pushing the desktop into swap.
if $which; then
	:
elif [ -z "${SLOPPY_TEST_CAPPED:-}" ] && command -v systemd-run >/dev/null && systemd-run --user --scope --quiet -p MemoryMax=16G -p MemorySwapMax=0 true 2>/dev/null; then
	# Named, as a scope that this runs in already, made by `systemd-run --scope`, has the name this process's number would give the new one.
	exec systemd-run --user --scope --quiet --unit="sloppy-test-$$-$(date +%s%N)" -p MemoryMax=16G -p MemorySwapMax=0 env SLOPPY_TEST_CAPPED=1 "$PWD/test.sh" "$@"
elif [ -z "${SLOPPY_TEST_CAPPED:-}" ]; then
	echo "note: no memory limit on this run, because systemd-run can't reach a user session. Under env -i, wrap it yourself and set SLOPPY_TEST_CAPPED=1." >&2
fi
# Most of what a program here costs to build is LLVM, and what it wrote is kept by what it was made from, so a run pays only for what a change changed. That
# takes a cache of the tests' own: in the one your builds use, which stays under a gigabyte, each run pushed out what the last one had written. All else in
# that is here too, by a link, as the steps' tools look there for what's theirs: zig, node, fontconfig.
if ! $which && [ -z "${SLOPPY_TEST_CACHE:-}" ]; then
	yours=${XDG_CACHE_HOME:-${HOME:-$PWD/build}/.cache}
	export SLOPPY_TEST_CACHE=$yours/sloppy-tests
	mkdir -p "$SLOPPY_TEST_CACHE/sloppy"
	find "$yours" -mindepth 1 -maxdepth 1 ! -name 'sloppy*' -exec ln -sfn -t "$SLOPPY_TEST_CACHE" {} +
	# A build that added to it doesn't look through it all for what to remove either, as a run does that once, in `prune_cache`.
	export XDG_CACHE_HOME=$SLOPPY_TEST_CACHE LAB_LLVM_PRUNE=0
fi
# One at a time on a machine, but for --quick and --only, which are short. Two take each other's cores, and then what has a time to finish in fails in both. The
# wait is before the guard, whose time limit is for the run. The copy of this script above the guard has the turn, and what a run starts can't keep it.
if ! $which && [[ " $* " != *" --quick "* && " $* " != *" --only "* ]] && command -v flock >/dev/null; then
	if [ -z "${SLOPPY_TEST_TURN:-}" ]; then
		exec 8>>"$SLOPPY_TEST_CACHE/turn"
		flock --nonblock 8 || { echo "waiting for the run in $(cat "$SLOPPY_TEST_CACHE/turn")"; flock 8; }
		echo "$PWD, which started at $(date +%H:%M)" >"$SLOPPY_TEST_CACHE/turn"
		export SLOPPY_TEST_TURN=1
	else
		exec 8>&-
	fi
fi
# Not until now, because the step above needs the session. See that file for what this does: it clears what could reach the real desktop, gives this run a time
# limit, and fails it if anything it started is still alive at the end.
if ! $which; then
	guard_script=$PWD/test.sh
	guard_seconds=3000
	. tests/guard.sh
fi
quick=false
only=""
lanes_chosen=""
all=false
changed=false
base=""
which_paths=()
passed_on=()
while [ $# -gt 0 ]; do
	case $1 in
	--quick) quick=true ;;
	--all) all=true ;;
	--only)
		only=$2
		shift
		;;
	--lanes)
		lanes_chosen=$2
		shift
		;;
	--changed)
		changed=true
		if [ $# -gt 1 ] && [ "${2#-}" = "$2" ]; then
			base=$2
			shift
		fi
		;;
	--which)
		shift
		which_paths=("$@")
		break
		;;
	*) passed_on+=("$1") ;;
	esac
	shift
done

build_compiler() { # with these flags, and what it builds with
	odin build src -out:build/sloppy "$@" || return 1
	# What a build here builds with, as a user's does: the kit beside the compiler. This only builds what changed: under a second when nothing did,
	# about a minute from nothing. It says what's missing where it can't, and the tests build with `--release` and the sanitizers, which are llvm.so's.
	# Without a clang of its own where KIT_LLVM would give it one: tests watch the one on the PATH, and take it away. test_alpine.sh tries the kit's.
	KIT_CLANG=0 kit/build.sh >build/kit.log 2>&1 || { cat build/kit.log; return 1; }
	[ -e build/kit/llvm.so ] || { echo "the tests need the kit's llvm.so, which kit/build.sh builds where there's an llvm-config of clang's version (LLVM_CONFIG says which)" >&2; return 1; }
}

ODIN_TEST=(-define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false -debug)
# Most of a run is the compiler, in a process of its own or in the tests'. Optimised it takes two fifths of the time, which pays for the fifteen seconds it takes
# to build, where unoptimised is four. In separate modules, as one takes two minutes, and is only a fifth faster to run.
OPTIMISED=(-o:speed -use-separate-modules)

if [ -n "$only" ]; then
	mkdir -p build
	sql/deps.sh && build_compiler -debug || exit 1
	exec odin test src -out:build/tests_only "${ODIN_TEST[@]}" "-define:ODIN_TEST_NAMES=sloppy.${only//,/,sloppy.}" ${passed_on[@]+"${passed_on[@]}"}
fi

# One build is all of the compiler's tests, the sweeps too, and is told which to run and what to leave out (SLOPPY_TEST_TIER). It writes its report to file
# descriptor 9, which is a different file for each process that runs it.
build_tests() {
	odin build src -build-mode:test -out:build/tests "${ODIN_TEST[@]}" "${OPTIMISED[@]}" -define:ODIN_TEST_JSON_REPORT=/proc/self/fd/9 -define:ODIN_TEST_LOG_STATE_CHANGES=true ${passed_on[@]+"${passed_on[@]}"} >build/tests_build.log 2>&1
	echo $? >build/tests.built
}
tests_built() { # once `build_tests` is done, whether it went well
	# Not `wait`: the build is a sibling of what runs this, and not its child.
	until [ -s build/tests.built ]; do sleep 0.2; done
	[ "$(cat build/tests.built)" = 0 ]
}

. tests/unchanged.sh
report=()
failed=()
alone=false # whether what runs now is what failed, once more
# Each step's output goes to a log of its own, and a line says how it went as it finishes, so steps can run alongside each other without their output mixing.
step() { # what to call it, then what to run
	local name=$1 started=$SECONDS code log
	if $listing; then
		list_step "$@"
		return
	fi
	chose "$name" || return 0
	shift
	log="build/steps/${name//[ \/]/_}.log"
	# bash reads a script as it runs it, so a script that doesn't parse runs up to the mistake and can end as if all was well.
	if [[ $1 == *.sh ]] && ! bash -n "$1" >"$log" 2>&1; then
		code=1
	elif unchanged "$name" "$@"; then
		echo "SKIPPED it passed at $unchanged_since, with the same programs" >"$log"
		code=77
	else
		SLOPPY_TEST_EVENTS="$PWD/build/steps/${name//[ \/]/_}.events" run_noting "$name" "$log" "$@"
		code=$?
	fi
	printf '%5ds  %s\t%s\n' $((SECONDS - started)) "$name" "$code" >>build/steps/report
	case $code in
	0) echo "ok   $name, in $((SECONDS - started)) s" ;;
	77) echo "SKIP $name: $(grep -m1 '^SKIPPED' "$log" | cut -c9-)" ;;
	*) echo "FAIL $name, in $((SECONDS - started)) s: see $log" ;;
	esac
}

# What Odin's tests said, as what a script's say: `sloppy test --report` takes these.
odin_events() { # its JSON report, then the file for the events, then the log that says more
	[ -f "$1" ] || return 0
	awk -F'"' -v "log_file=$3" '/"success":/ { ok = /true/ } /"name":/ { print "test\t" (ok ? "pass\t" $4 "\t0\t" : "fail\t" $4 "\t0\tsee " log_file) }' "$1" >"$2"
}

# These only work out what a broken program means, on one core and with nothing timed, so they can go alongside what's below and take no time from it. Each has a
# process of its own, since what the checker knows is global, and the long ones are shared out over several, as they'd otherwise be the last thing to finish.
SWEEPS=(broken_code_does_not_crash broken_code_gets_answers_or_nothing_but_no_crash too_deep_is_one_error broken_features_do_not_crash)
SWEEP_SHARDS=(4 2 1 1) # so that all but the third, which is short, end together
sweep_pids=()
run_sweep() { # which sweep
	local out="build/sweep_$1" shard pids=() code=0 started
	tests_built || { cp build/tests_build.log "$out.log"; return 1; }
	started=$SECONDS
	: >"$out.log"
	for ((shard = 0; shard < SWEEP_SHARDS[$1]; shard++)); do
		SLOPPY_SWEEP_SHARD=$shard/${SWEEP_SHARDS[$1]} build/tests "-tests:sloppy.${SWEEPS[$1]}" >"${out}_$shard.log" 2>&1 9>/dev/null &
		pids+=($!)
	done
	for shard in "${pids[@]}"; do wait "$shard" || code=1; done
	echo $((SECONDS - started)) >"$out.seconds"
	return "$code"
}
tier=quick
$quick || tier=swept

# These can't use threads, since what the checker knows is global, so they're shared out by name over a few processes. None of them write where another reads or writes.
# A quick run has the machine to itself, so it can have more of them; a full one shares its cores with the lanes and the sweeps. Each process takes a few
# hundred MB at most, so either count fits the suite's memory limit.
COMPILER_SHARDS=$($quick && echo 12 || echo 6)
compiler_test_names() {
	grep -h -A1 '^@(test)' src/*_test.odin | sed -n 's/^\([a-z_0-9]*\) :: proc.*/\1/p'
}
# A part gets tests by how long each took last time (build/test_times, which each run leaves), so the parts end together: by position, one part once had two
# thirds of the work.
compiler_tests() {
	local lists=() pids=() code=0 i
	tests_built || { cat build/tests_build.log; return 1; }
	if $alone; then
		failed_compiler_tests
		return
	fi
	mapfile -t lists < <(compiler_test_names | awk -v parts="$COMPILER_SHARDS" '
		FILENAME != "-" { took[$2] = $1; next }
		{ names[++count] = $1; if (!($1 in took)) took[$1] = 1 }
		END {
			# The longest first, each to the part with the least so far.
			for (i = 1; i <= count; i++) for (j = i + 1; j <= count; j++) if (took[names[j]] > took[names[i]]) { held = names[i]; names[i] = names[j]; names[j] = held }
			for (i = 1; i <= count; i++) {
				least = 0
				for (part = 1; part < parts; part++) if (sum[part] < sum[least]) least = part
				sum[least] += took[names[i]] + 0.05
				list[least] = list[least] (list[least] == "" ? "" : ",") "sloppy." names[i]
			}
			for (part = 0; part < parts; part++) if (list[part] != "") print list[part]
		}' "$( [ -f build/test_times ] && echo build/test_times || echo /dev/null )" -)
	rm -f build/tests_[0-9]*.log build/steps/compiler_[0-9]*.json
	for i in "${!lists[@]}"; do
		SLOPPY_TEST_TIER=$tier build/tests "-tests:${lists[$i]}" >"build/tests_$i.log" 2>&1 9>"build/steps/compiler_$i.json" &
		pids+=($!)
	done
	for pid in "${pids[@]}"; do wait "$pid" || code=1; done
	# How long each took, for next time: from when the runner said it started to when it said how it ended.
	cat build/tests_[0-9]*.log | awk '
		match($0, /\[[0-9-]+ [0-9:]+\] Test #[0-9]+ sloppy\.[a-z_0-9]+ changed state to [A-Za-z]+/) {
			split(substr($0, RSTART + 12, 8), at, ":")
			now = at[1] * 3600 + at[2] * 60 + at[3]
			name = $0; sub(/.* sloppy\./, "", name); sub(/ changed state.*/, "", name)
			if ($0 ~ /to Running/) started[name] = now
			else if (name in started) { took = now - started[name]; if (took < 0) took += 86400; print took "\t" name }
		}' >build/test_times.new && [ -s build/test_times.new ] && mv build/test_times.new build/test_times
	for i in "${!lists[@]}"; do grep -v ' changed state to ' "build/tests_$i.log"; done | tee build/tests.log
	for i in "${!lists[@]}"; do cat "build/steps/compiler_$i.json"; done >build/steps/compiler.json
	return "$code"
}

# The tests of our optimizer, the native writer and the lab that makes random programs for them. ASan makes them take three times as long, so --quick leaves it out, and with
# musl clang has none.
optimizer_tests() { # their folder, then what to call what's built and its report
	local sanitize=()
	if [ "$1" = opt/lab/runner ] && [ "$(uname -m)" != x86_64 ]; then echo "SKIPPED the runner's tests use x86-64 instructions"; return 77; fi
	if ! $quick && echo 'int main(void) { return 0; }' | clang -fsanitize=address -x c - -o "build/$2_asan" 2>/dev/null && "build/$2_asan"; then sanitize=(-sanitize:address); fi
	odin test "$1" "-out:build/$2_tests" "${ODIN_TEST[@]}" ${sanitize[@]+"${sanitize[@]}"} "-define:ODIN_TEST_JSON_REPORT=$PWD/build/steps/$2.json"
}

# Lanes at once, and one step at a time in each. What counts frames has a lane of its own, and what waits on signals, leases and idle time has two: a
# step shares a core with nothing of its own kind in its lane, and there are more cores than lanes. The compiler's tests have one, the libraries that
# only build and run programs, with nothing timed, have two, and what talks over sockets has three, none of which depend on timing finer than a second,
# with some of those libraries where there's room. Each lane's steps come to about the same, five minutes or less on a busy machine, as the longest
# lane is how long the run takes: the compiler's tests and every library were one lane of ten minutes, which was all the run waited for.
compiler_lane() {
	step "SQL analyzer" odin test sql -out:build/sql_tests "${ODIN_TEST[@]}" "-define:ODIN_TEST_JSON_REPORT=$PWD/build/steps/SQL_analyzer.json"
	step "runtime" rt/test.sh $($quick && echo --quick)
	step "optimizer" optimizer_tests opt optimizer
	step "optimizer lab" optimizer_tests opt/lab optimizer_lab
	step "lab runner" optimizer_tests opt/lab/runner lab_runner
	step "codegen" optimizer_tests kit/codegen codegen
	step "x86-64" optimizer_tests kit/x86_64 x86-64
	step "compiler" compiler_tests
	step "site lists" ../site/tests/lists.sh
	step "wasm check" odin check src -target:wasi_wasm32
}
formats_lane() {
	step "paths" tests/paths/test.sh
	step "system" tests/system/test.sh
	step "random" tests/random/test.sh
	step "decimal" tests/decimal/test.sh
	step "money" tests/money/test.sh
	step "time" tests/time/test.sh
	step "xml" tests/xml/test.sh
	step "xsd" tests/xsd/test.sh
	step "yaml" tests/yaml/test.sh
	step "toml" tests/toml/test.sh
	step "cache" tests/cache/test.sh
	step "notify" tests/notify/test.sh
	step "deflate" tests/deflate/test.sh
	step "binary" tests/binary/test.sh
	step "semver" tests/semver/test.sh
	step "gherkin" tests/gherkin/test.sh
	step "unicode" tests/unicode/test.sh
	step "html" tests/html/test.sh
}
archives_lane() {
	step "zip" tests/zip/test.sh
	step "tar" tests/tar/test.sh
	step "zstd" tests/zstd/test.sh
	step "brotli" tests/brotli/test.sh
	step "s3" tests/s3/test.sh
	step "drops" tests/drops/test.sh
	step "package C" tests/package_c/test.sh
	step "bytes" tests/bytes/test.sh
	step "counters" tests/counters/test.sh
	step "loops" tests/loops/test.sh
	step "HTTP errors" tests/http_errors/test.sh
}
sockets_lane() {
	step "TLS" tests/tls/test.sh
	step "SSE" tests/sse/test.sh
	step "JSON arrays" tests/json_array/test.sh
	step "multipart" tests/multipart/test.sh
	step "chunked" tests/chunked/test.sh
	step "bodies" tests/bodies/test.sh
	step "h2" tests/h2/test.sh
	step "gRPC" tests/grpc/test.sh
	step "mail" tests/mail/test.sh
	step "xml shapes" tests/xml/shape.sh
}
fetch_lane() {
	step "fetch" tests/fetch/test.sh
	step "OpenAPI" tests/openapi/test.sh
	step "queue/admin as a user's package" tests/queue_admin/test.sh
	step "DNS" tests/dns/test.sh
	# What else tests the compiler: in the compiler's lane, every run waited for it.
	step "LSP" tests/lsp/test.sh
	step "debug" tests/debug/test.sh
	step "VS Code grammar" ../editors/vscode/tests/test.sh build/vscode_grammar
	step "crash" tests/crash/test.sh
	step "sim" tests/sim/test.sh
	step "generated inputs" tests/generated_inputs/test.sh
	step "chat" ../examples/chat/test.sh
	step "mutate.sh" tests/mutate_test.sh
	step "lib.sh" tests/lib_test.sh
	step "changed" tests/changed/test.sh
	step "writers" tests/writers/test.sh
	step "turns" tests/turns/test.sh
	step "unchanged" tests/unchanged/test.sh
	step "container" tests/container/test.sh
	step "install" tests/install/test.sh
	step "csv" tests/csv/test.sh
	step "url" tests/url/test.sh
}
network_lane() {
	step "net" tests/net/test.sh
	step "sendfile" tests/sendfile/test.sh
	step "WebSocket" tests/websocket/test.sh
	step "proto" tests/proto/test.sh
	step "vector" tests/vector/test.sh
}
services_lane() {
	step "otel" tests/otel/test.sh
	step "JWT" tests/jwt/test.sh
	step "session" tests/session/test.sh
	step "OIDC" tests/oidc_library/test.sh
	step "crypto" tests/crypto/test.sh
	step "sql pull" tests/sql_pull/test.sh
	step "cross" tests/cross/test.sh
	step "wasm" tests/wasm/test.sh
}
waiting_lane() {
	step "processes" tests/processes/test.sh
	step "workers" tests/workers/test.sh
	step "shutdown" tests/shutdown/test.sh
	step "parallel" tests/parallel/test.sh
	step "log" tests/log/test.sh
	step "term" tests/term/test.sh
	step "D-Bus" tests/dbus/test.sh
	step "fixtures" tests/fixtures/test.sh
	step "layers" tests/layers/test.sh
	step "select" tests/select/test.sh
	step "since" tests/since/test.sh
	step "snapshots" tests/snapshots/test.sh
	step "repeat" tests/repeat/test.sh
	step "FIFOs" tests/fifo/test.sh
	step "stall" tests/stall/test.sh
}
watching_lane() {
	step "watch" tests/watch/test.sh
}
# One lane, as each app runs its own cases several at a time.
apps_lane() {
	step "gallery" ../examples/gallery/test.sh
	step "window" ../examples/window/test.sh
}
LANES=(compiler_lane formats_lane archives_lane sockets_lane fetch_lane network_lane services_lane waiting_lane watching_lane apps_lane)
# Whether a lane, by its name without `_lane`, or `sweeps`, is one --lanes chose, which with no --lanes they all are.
lane_on() {
	[ -z "$lanes_chosen" ] || [[ ",$lanes_chosen," == *",$1,"* ]]
}
for name in ${lanes_chosen//,/ }; do
	[ "$name" = sweeps ] || [[ " ${LANES[*]} " == *" ${name}_lane "* ]] || { echo "test.sh: --lanes names \`$name\`, which isn't sweeps or one of: ${LANES[*]//_lane/}" >&2; exit 2; }
done

# What `--changed` runs for a file that changed, by its path from the repo's root: the first line here whose pattern matches it, as `case`
# matches, where `*` crosses directories. `all` is every step, `none` is none, and `uses NAME` is every step whose programs import NAME or
# import a library that does, or for `uses sql`, have a database. A file that matches no line:
# - in the directory of a step's script runs that step, and for an example the compiler's tests, which format and check some, and the
#   steps that use it, for one others import as desktop is;
# - in compiler/lib runs the compiler's tests, site lists and the steps that use the library it's part of, as src/libraries.odin loads it or
#   the library links it;
# - anywhere else runs everything.
# tests/changed checks that every step can be chosen, and that a script reaching into another step's directory has a line here.
CHANGED=(
	"compiler/rt/*_test.odin compiler/rt/*test.sh compiler/rt/*check.* compiler/rt/abi/check/* compiler/kit/prepare/*_test.odin = runtime"
	"compiler/test.sh compiler/tests/guard.sh compiler/tests/lib.sh compiler/runtime/* compiler/rt/* = all"
	"compiler/src/lsp* compiler/src/complete* = compiler, LSP"
	"compiler/src/debug* = compiler, debug"
	"compiler/src/gherkin* compiler/tests/ok/gherkin/* compiler/lib/gherkin.slop = compiler, sweeps, site lists, gherkin"
	"compiler/src/watch* = compiler, watch"
	"compiler/src/install* compiler/src/vendor* = compiler, install"
	"compiler/src/format* compiler/src/fix* compiler/src/lint* compiler/src/habits* compiler/src/doc* compiler/src/help* = compiler, LSP"
	"compiler/tests/run/queue_admin* compiler/tests/queue_admin/* compiler/lib/queue_admin.slop = compiler, sweeps, site lists, queue/admin as a user's package"
	"compiler/src/*_test.odin compiler/tests/ok/* compiler/tests/err/* compiler/tests/run/* compiler/tests/waits/* compiler/tests/projects/* compiler/tests/habits/* = compiler, sweeps"
	"compiler/sql/* compiler/src/sql_* compiler/src/prelude_sql* compiler/src/prelude_pg* compiler/src/prelude_sqlite* compiler/lib/sl_sql.* compiler/lib/sl_sqlite* compiler/lib/sl_pg.* compiler/lib/sl_pg_own.h = SQL analyzer, compiler, sql pull, uses sql"
	"compiler/src/* = all"
	"compiler/opt/* = optimizer, optimizer lab, lab runner, codegen, x86-64, writers, compiler"
	"compiler/tests/opt/* = optimizer"
	"compiler/kit/codegen/* = codegen, x86-64, writers, compiler"
	"compiler/kit/x86_64/* compiler/kit/elf/* = x86-64, writers, compiler"
	"compiler/lib/fetch* = compiler, site lists, fetch, h2, gRPC, uses fetch"
	"compiler/lib/*.ttf compiler/lib/*OFL.txt compiler/lib/*-LICENSE* compiler/lib/wlr-layer-shell* = compiler, uses gooey"
	"compiler/lib/protobuf/* = compiler, uses proto, uses grpc"
	"compiler/lib/brotli/* = compiler, uses brotli"
	"compiler/lib/zstd/* = compiler, uses zstd"
	"compiler/tests/idle.sh = watch, processes, SSE, WebSocket"
	"compiler/tests/target_kit.sh = cross, vector"
	"compiler/tests/mutate.sh = mutate.sh"
	"compiler/tests/dbus/* = D-Bus"
	"examples/gallery/tests/* = gallery, D-Bus"
	"editors/vscode/* = VS Code grammar"
	"site/* = site lists"
	"compiler/docs/* compiler/tests/samples/* CONTRIBUTING.md = compiler"
	"README.md AGENTS.md benchmarks/* compiler/sql/real_server/* = none"
)

# Every step and where its files are, from the lanes, which `step` only lists while `listing` is set.
listing=false
steps=()
declare -A step_dir=()
list_step() { # what `step` was given
	steps+=("$1")
	local path
	case ${2:-} in
	*.sh)
		path=$(realpath -m --relative-to=.. "$2")
		# A script beside others in tests/ is only itself.
		[ "${path%/*}" = compiler/tests ] || path=${path%/*}
		step_dir[$1]=$path
		;;
	esac
}
list_steps() {
	local lane
	listing=true
	for lane in "${LANES[@]}"; do "$lane"; done
	listing=false
	steps+=(sweeps)
}

# What the files under each path import, one name after another: a step's directory, a library's files, an example. `sql` stands for a
# database, which is opened, as `import std/sql` only names its types. A step's scripts write programs in strings, so there any `import` counts, and elsewhere only one that
# starts a line, and nothing in a comment. A nested path counts as itself and as its first part, `queue/admin` and `queue`, as a library nested
# under another's is one of its own and a project's nested package was counted by its first part.
declare -A imports=()
imports_in() { # how: `anywhere` or `lines`, then paths from the repo's root
	local how=$1
	shift
	if [ "$how" = lines ]; then
		(cd .. && grep -rhv '^[[:space:]]*//' "$@" 2>/dev/null) | grep -oE '^[[:space:]]*import (std/)?[a-z][a-z0-9_/]*|Db\.(connect|open)\(|Pool\.new\('
	else
		(cd .. && grep -rhoE '(^|[^A-Za-z0-9_])import (std/)?[a-z][a-z0-9_/]*|Db\.(connect|open)\(|Pool\.new\(' "$@" 2>/dev/null)
	fi | sed -E '/import std\/sql$/d; s|.*import (std/)?||; s|/$||; s/^(Db|Pool)\..*/sql/; s|^([^/]+)/.+$|&\n\1|' | sort -u | tr '\n' ' '
}
# Which library each of compiler/lib's files is part of, by what LIBRARIES in src/libraries.odin loads, and by what that links and its C
# includes: `file library` a line, then `with` for a file that's only there in a program that imports another library too, as cache_otel.slop
# is for otel. It's part of both, and what it imports isn't what the first library imports.
library_files() {
	awk 'function named(file, lib, pattern,   path, line, more, name) { # prints a file, and the C and headers it names
		path = "lib/" file
		if ((file, lib) in seen || (more = (getline line < path)) < 0) return
		seen[file, lib] = 1
		if (file !~ /\.slop$/) print file, lib
		for (; more > 0; more = (getline line < path)) if (line ~ pattern) {
			split(line, name, "\"")
			named(name[2], lib, "^ *# *include \"")
		}
		close(path)
	}
	/^LIBRARIES :=/ { on = 1 } on && /^}/ { exit } on {
		if (match($0, /name = "[a-z0-9_\/]+"/)) lib = substr($0, RSTART + 8, RLENGTH - 9)
		line = $0
		while (match(line, /\{"[a-z0-9_\/]+", #load\("\.\.\/lib\/[^"]+"/)) {
			split(substr(line, RSTART, RLENGTH), parts, "\"")
			file = substr(parts[4], 8)
			print file, lib, "with"
			print file, parts[2], "with"
			with[file] = 1
			named(file, lib, "^(link|extern) \"")
			line = substr(line, RSTART + RLENGTH)
		}
		line = $0
		while (match(line, /#load\("\.\.\/lib\/[^"]+"/)) {
			file = substr(line, RSTART + 14, RLENGTH - 15)
			if (!(file in with)) print file, lib
			if (!(file in with) && file ~ /\.slop$/) named(file, lib, "^(link|extern) \"")
			line = substr(line, RSTART + RLENGTH)
		}
	}' src/libraries.odin
}
declare -A library_of=() # a file in compiler/lib -> the libraries it's part of
scan_imports() {
	local name file lib with dir
	declare -A files=()
	while read -r file lib with; do
		library_of[$file]="${library_of[$file]:-}$lib "
		[ -n "$with" ] || files[$lib]="${files[$lib]:-} compiler/lib/$file"
	done < <(library_files)
	for lib in "${!files[@]}"; do
		# shellcheck disable=SC2086
		imports["library $lib"]=$(imports_in lines ${files[$lib]})
	done
	# An example can be imported, as desktop is. One with a library's name, as otel has, is counted as the library, which runs more.
	for dir in ../examples/*/; do
		name=${dir%/}
		name=${name##*/}
		[ -n "${imports["library $name"]+set}" ] || imports["library $name"]=$(imports_in lines "examples/$name")
	done
	for name in "${steps[@]}"; do
		[ -n "${step_dir[$name]:-}" ] && imports[$name]=$(imports_in anywhere "${step_dir[$name]}")
	done
}
uses() { # a name: prints the steps whose programs import it, or import a library or an example that does
	local names=" $1 " more=true key name
	while $more; do
		more=false
		for key in "${!imports[@]}"; do
			[[ $key == "library "* ]] || continue
			name=${key#library }
			[[ $names == *" $name "* ]] && continue
			for imported in ${imports[$key]}; do
				if [[ $names == *" $imported "* ]]; then
					names+="$name "
					more=true
					break
				fi
			done
		done
	done
	for name in "${steps[@]}"; do
		for imported in ${imports[$name]:-}; do
			if [[ $names == *" $imported "* ]]; then
				echo "$name"
				break
			fi
		done
	done
}

# Reads changed paths, one a line, and sets `chosen` to `|step|step|`, or to `all`. Prints why each was chosen.
chosen=all
choose() {
	local path line pattern targets target name rule found why=()
	local -a patterns
	declare -A seen=()
	chosen="|"
	while IFS= read -r path; do
		[ -n "$path" ] || continue
		targets="" rule=""
		for line in "${CHANGED[@]}"; do
			[ "${line% = *}" = "${SLOPPY_CHANGED_DROP:-}" ] && continue # for tests/changed's negative control
			read -ra patterns <<<"${line% = *}"
			for pattern in "${patterns[@]}"; do
				# shellcheck disable=SC2053
				if [[ $path == $pattern ]]; then
					targets=${line#* = } rule="matches $pattern"
					break 2
				fi
			done
		done
		if [ -z "$rule" ]; then
			for name in "${steps[@]}"; do
				[ -n "${step_dir[$name]:-}" ] || continue
				if [ "$path" = "${step_dir[$name]}" ] || [[ $path == "${step_dir[$name]}/"* ]]; then
					targets+="${targets:+, }$name" rule="in its directory"
					case ${step_dir[$name]} in examples/*) targets+=", uses ${step_dir[$name]#examples/}, compiler" ;; esac
				fi
			done
		fi
		if [ -z "$rule" ] && [[ $path == compiler/lib/* ]] && [ -n "${library_of[${path#compiler/lib/}]:-}" ]; then
			targets="compiler, site lists" rule="a library's file"
			for name in ${library_of[${path#compiler/lib/}]}; do targets+=", uses $name"; done
		fi
		[ -n "$rule" ] || targets=all rule="matches no line in CHANGED"
		while IFS= read -r target; do
			case $target in
			none) ;;
			all)
				chosen=all
				echo "everything: $path $rule"
				return
				;;
			"uses "*)
				while IFS= read -r name; do
					[ -n "${seen[$name]:-}" ] && continue
					seen[$name]=1
					chosen+="$name|"
					why+=("$(printf '  %-16s %s, which uses %s' "$name" "$path" "${target#uses }")")
				done < <(uses "${target#uses }")
				;;
			*)
				found=false
				for name in "${steps[@]}"; do [ "$name" = "$target" ] && found=true; done
				$found || { echo "test.sh: CHANGED names \`$target\`, which isn't a step" >&2; exit 2; }
				[ -n "${seen[$target]:-}" ] && continue
				seen[$target]=1
				chosen+="$target|"
				why+=("$(printf '  %-16s %s, %s' "$target" "$path" "$rule")")
				;;
			esac
		done < <(sed 's/, /\n/g' <<<"$targets")
	done
	# What the compiler's tests are for can also stop it compiling for WebAssembly, which takes no time to ask.
	if [ -n "${seen[compiler]:-}" ]; then
		chosen+="wasm check|"
		why+=("$(printf '  %-16s %s' "wasm check" "the compiler's tests run")")
	fi
	echo "$(( ${#why[@]} )) of ${#steps[@]} steps:"
	[ "${#why[@]}" -gt 0 ] && printf '%s\n' "${why[@]}"
}
# The apps' own tests, which take tens of seconds each and touch only what they're made of: a plain run leaves them out. `--all` runs them,
# and so does `--changed` when what changed touches them, which a change to Gooey, the runtime or the compiler's core does.
APPS="|gallery|window|"
chose() { # a step's name: whether it runs
	if [ "$chosen" = all ]; then
		$all || $changed || [[ $APPS != *"|$1|"* ]]
	else
		[[ $chosen == *"|$1|"* ]]
	fi
}

if $which; then
	list_steps
	if [ "${#which_paths[@]}" = 0 ]; then
		for name in "${steps[@]}"; do printf '%s\t%s\n' "$name" "${step_dir[$name]:-}"; done
		exit 0
	fi
	scan_imports
	# One path at a time, for tests/changed.
	for path in "${which_paths[@]}"; do
		choose <<<"$path" >/dev/null
		if [ "$chosen" = all ]; then printf '%s\tall\n' "$path"; else tr '|' '\n' <<<"$chosen" | awk -v path="$path" 'NF { print path "\t" $0 }'; fi
	done
	exit 0
fi
if $changed; then
	list_steps
	scan_imports
	base=${base:-$(git merge-base HEAD master)} || exit 1
	echo "--changed since $(git rev-parse --short "$base"):"
	# What's committed since, what isn't, and new files, with a rename as both of its names.
	choose < <({
		git diff --name-only --no-renames "$base" --
		git ls-files --others --exclude-standard --full-name ..
	} | sort -u)
	echo
fi

if ! $all && ! $changed && ! $quick; then
	apps=${APPS#|}
	apps=${apps%|}
	echo "Without the apps, which --all runs too: ${apps//|/, }"
fi

# A step can fail because the machine was busy, and not because of what it tests: it waited for something that came a second later. So what failed runs again once
# nothing else here does, a step at a time. One that passes then hasn't failed, and is listed with what it said the first time, as it could still be wrong.
# When more than these few fail, of the steps or of the compiler's tests, it isn't that, and they'd take as long again.
FAILED_AGAIN_AT_MOST=5
passed_alone=()
# The compiler's tests that didn't pass, by name, which are more than failed where one ended its process.
compiler_tests_left() {
	compiler_test_names | grep -vxFf <(awk -F'"' '/"success":/ { ok = /true/ } /"name":/ && ok { print $4 }' build/steps/compiler.json 2>/dev/null)
}
# Those, in one process. The report has how each went last.
failed_compiler_tests() {
	local names code
	names=$(compiler_tests_left | sed 's/^/sloppy./' | paste -sd,)
	awk '/"success":/ { said = $0 } /"name":/ && said ~ /true/ { print said "\n" $0 }' build/steps/compiler.json >build/steps/compiler.passed
	SLOPPY_TEST_TIER=$tier build/tests "-tests:$names" 2>&1 9>build/steps/compiler.json | grep -v ' changed state to ' | tee build/tests.log
	code=${PIPESTATUS[0]}
	cat build/steps/compiler.passed >>build/steps/compiler.json
	return "$code"
}
run_failed_again() {
	local failures=() names=() name id lane left
	mapfile -t failures < <(awk -F'\t' '$2 != 0 && $2 != 77 { sub(/^ *[0-9]+s  /, "", $1); print $1 }' build/steps/report)
	[ "${#failures[@]}" -le "$FAILED_AGAIN_AT_MOST" ] || return 0
	for name in "${failures[@]}"; do
		if [ "$name" = compiler ]; then
			left=$(compiler_tests_left | wc -l)
			[ "$left" -gt 0 ] && [ "$left" -le "$FAILED_AGAIN_AT_MOST" ] || continue
			compiler_tests_left >build/steps/compiler.again
		fi
		names+=("$name")
	done
	[ "${#names[@]}" -gt 0 ] || return 0
	echo "What failed, once more with nothing beside it:"
	alone=true
	chosen="|"
	for name in "${names[@]}"; do
		id=${name//[ \/]/_}
		chosen+="$name|"
		mv "build/steps/$id.log" "build/steps/$id.first.log"
		rm -f "build/steps/$id.events"
	done
	mv build/steps/report build/steps/report.first
	: >build/steps/report
	for lane in "${LANES[@]}"; do ("$lane"); done
	# How each went last, so one that somehow didn't run again still failed.
	awk -F'\t' '{ name = $1; sub(/^ *[0-9]+s  /, "", name) } FILENAME == ARGV[1] { again[name]; next } !(name in again)' build/steps/report build/steps/report.first >build/steps/report.last
	cat build/steps/report >>build/steps/report.last
	mv build/steps/report.last build/steps/report
	for name in "${names[@]}"; do
		grep -qxE " *[0-9]+s  $name"$'\t0' build/steps/report || continue
		[ "$name" != compiler ] || name+=" ($(paste -sd, build/steps/compiler.again | sed 's/,/, /g'))"
		passed_alone+=("$name")
	done
}

# What's kept from run to run in the tests' cache: what one used in the last two days, and of what LLVM wrote, which is most of it, the last four gigabytes used.
prune_cache() {
	build/sloppy __prune "$SLOPPY_TEST_CACHE/sloppy" 2
	find "$SLOPPY_TEST_CACHE/sloppy/strict-objects" -name '*.o' -printf '%T@ %s %p\n' 2>/dev/null | sort -rn |
		awk -v most=$((4 << 30)) '{ kept += $2 } kept > most { print $3 }' | xargs -r rm -f
	prune_passes
}

mkdir -p build/steps
rm -f build/steps/* build/tests.log build/tests.built build/sweep_*
: >build/steps/report
sweeping=false
if ! $quick && chose sweeps && lane_on sweeps; then sweeping=true; fi
sql/deps.sh || exit 1
# Beside the compiler's own build, and only where something runs it.
building=""
if $sweeping || { chose compiler && lane_on compiler; }; then
	build_tests &
	building=$!
fi
build_compiler "${OPTIMISED[@]}" -debug || { wait; exit 1; }
prune_cache
if $sweeping; then
	for s in "${!SWEEPS[@]}"; do
		run_sweep "$s" &
		sweep_pids+=($!)
	done
fi
lane_pids=()
for lane in "${LANES[@]}"; do
	# A quick run is the compiler's lane alone, and the apps' waits for the rest.
	{ [ "$lane" = compiler_lane ] || ! $quick; } && [ "$lane" != apps_lane ] && lane_on "${lane%_lane}" || continue
	"$lane" &
	lane_pids+=($!)
done
for pid in "${lane_pids[@]}" $building; do wait "$pid"; done
sweep_codes=()
if $sweeping; then
	for i in "${!SWEEPS[@]}"; do
		wait "${sweep_pids[$i]}"
		sweep_codes[i]=$?
	done
fi
# Once nothing else here is running, as some of what they check has to be on time to 20 ms, and beside the rest it was late.
if ! $quick && lane_on apps; then (apps_lane); fi
run_failed_again

while IFS=$'\t' read -r line code; do
	report+=("$line")
	[ "$code" -eq 0 ] || [ "$code" -eq 77 ] || failed+=("${line#*s  }")
done <build/steps/report
# By name, as a panic in one can take others with it, and saying "compiler" hides how many there were.
while read -r name; do failed+=("$name"); done < <(sed -n 's/^ - sloppy\.\([A-Za-z0-9_]*\).*/\1/p' build/tests.log 2>/dev/null)
grep -E '^(ran|compared|checked|formatted|mistakes|habits|fixes|library surface|Finished)' build/tests.log 2>/dev/null

if $sweeping; then
	# What each part of a sweep counted adds up.
	for i in "${!SWEEPS[@]}"; do
		code=${sweep_codes[$i]}
		sweep=${SWEEPS[$i]}
		cat "build/sweep_${i}_"*.log 2>/dev/null | grep -E '^(survived|asked) ' | awk '{ total += $2; $2 = "N"; said = $0 } END { if (said != "") { sub(/ N /, " " total " ", said); print said } }'
		if [ "$code" -ne 0 ]; then
			cat "build/sweep_$i.log" "build/sweep_${i}_"*.log 2>/dev/null | grep -v ' changed state to '
			failed+=("$sweep")
		fi
		printf '%5ds  %s\t%s\n' "$(cat "build/sweep_$i.seconds" 2>/dev/null || echo 0)" "$sweep" "$code" >>build/steps/report
	done
fi

# One report of everything that ran, with a suite for each step, and each script's checks as its tests. A step that said nothing about its checks is one test.
odin_events build/steps/compiler.json build/steps/compiler.events build/tests.log
for name in SQL_analyzer optimizer optimizer_lab lab_runner codegen x86-64; do odin_events "build/steps/$name.json" "build/steps/$name.events" "build/steps/$name.log"; done
while IFS=$'\t' read -r line code; do
	name=${line#*s  }
	events="build/steps/${name//[ \/]/_}.events"
	printf 'package\t%s\n' "$name"
	[ -f "$events" ] && cat "$events"
	[ "$code" -eq 0 ] && [ -f "${events%.events}.first.log" ] && printf 'test\tskip\tfailed beside the other steps, and passed alone\t0\tsee %s\n' "${events%.events}.first.log"
	if [ "$code" -ne 0 ] && [ "$code" -ne 77 ] && ! grep -qs $'^test\tfail\t' "$events"; then
		printf 'test\tfail\t%s: exit code %s\t0\tsee build/steps/%s.log\n' "$name" "$code" "${name//[ \/]/_}"
	elif [ ! -s "$events" ]; then
		[ "$code" -eq 77 ] && printf 'test\tskip\t%s\t0\t%s\n' "$name" "$(grep -m1 '^SKIPPED' "${events%.events}.log" | cut -c9-)"
		[ "$code" -eq 0 ] && printf 'test\tpass\t%s\t0\t\n' "$name"
	fi
done <build/steps/report >build/steps/all.events
build/sloppy test --report junit:build/test-results/junit.xml --events build/steps/all.events
# The end of what each failed step said, and what failed above that, apart from the compiler's tests, whose output was shown as they ran.
for f in "${failed[@]}"; do
	log="build/steps/${f//[ \/]/_}.log"
	[ -f "$log" ] && [ "$f" != compiler ] && { echo; echo "== $f"; head -n -60 "$log" | grep '^FAILED'; tail -60 "$log"; }
done

echo
printf '%s\n' "${report[@]}"
printf '%5ds  in all\n' "$SECONDS"
left_out=$(grep -l '^SKIPPED it passed at ' build/steps/*.log 2>/dev/null | wc -l)
[ "$left_out" = 0 ] || echo "Left out, as their programs are what they were when they last passed: $left_out of those, each with a SKIP above. --all runs them too."
if [ "${#passed_alone[@]}" -gt 0 ]; then
	said="Failed beside the other steps, and passed alone: $(printf '%s, ' "${passed_alone[@]}" | sed 's/, $//')"
	echo "$said. What each said the first time is in build/steps/NAME.first.log."
	[ -z "${GITHUB_ACTIONS:-}" ] || echo "::warning::$said"
fi
if [ "${#failed[@]}" -gt 0 ]; then
	echo
	echo "FAILED: ${failed[*]}"
	exit 1
fi
