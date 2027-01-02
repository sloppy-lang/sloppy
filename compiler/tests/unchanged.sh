# Which of test.sh's steps needn't run again, as all they check is what it was when they last passed. test.sh brings this in, and runs here in compiler/.
#
# A step's checks are about the programs it builds, what the compiler says of them, and the step's own files. While a step runs, each run of the compiler leaves
# a note of what it was asked and what it answered (src/seen.odin), and if the step passes, the notes are kept. Next time, the same is asked first, which is
# only the building. Where every answer is the same, by a hash of each program, the step isn't run. It can have passed in any checkout on this machine.
#
# That takes a step whose checks are all about that, which are the ones here. The others always run: the compiler's own tests, and what tests a command, as
# `sloppy lsp`, `sloppy debug` or `sloppy test --watch`, where the compiler does more than build. So does what reads lines from a program's debug information,
# of which only the names of functions and types are compared. So does vector, which makes a kit. So do yaml and toml: while a program of theirs is built, a
# check of `config`'s reads its settings file, which the compiler doesn't see. A new step isn't here unless it's added.
UNCHANGED="|sim|generated inputs|csv|url|paths|system|random|xml|notify|semver|unicode|html|zip|tar|s3|HTTP errors|JSON arrays|multipart|chunked|bodies|h2|mail|sendfile|WebSocket|proto|workers|shutdown|parallel|log|decimal|money|xsd|cache|deflate|binary|zstd|brotli|drops|bytes|TLS|xml shapes|fetch|DNS|JWT|session|OIDC|crypto|term|D-Bus|"
# For as long as this. What else a step uses, as curl and OpenSSL, isn't looked at, and changes as the machine is updated.
UNCHANGED_DAYS=2

# What kit/build.sh can make a kit from, by its path from the repository's root, where this runs. That's all in compiler/'s directories but the tests, the docs
# and the compiler's own source, and of that, what makes a kit.
kit_files() {
	git ls-files -co --exclude-standard -- ':(glob)compiler/*/**' ':!compiler/tests' ':!compiler/docs' ':!compiler/src/*.odin'
	git ls-files -co --exclude-standard -- 'compiler/src/backend_kit_*.odin'
}

# Every file a step's checks depend on, but for the compiler and what it has built in, by its path from the repository's root. That's what is in the directory
# of its script, and what those files name, whose files are looked through for names in turn. Of another step it's that step's whole directory, as what's named
# there can use what's beside it, and of any directory it's what is in it. A step that names any of the libraries' or the runtime's C builds it, so it has all of
# that, for what it includes. One that names something of the kit, or what makes one, has all that a kit can be made from, and not the kit's own files, as an
# object there can have the checkout's folder in it. All else in build/ is what the steps wrote.
step_files() { # the step's script
	local -A had=()
	local -a look=() named=() more=() used=()
	local from name path kit=false
	path=$(realpath --relative-to=.. "$1")
	more=("${path%/*}")
	while :; do
		look=()
		while IFS= read -r path; do
			[ -n "${had[$path]:-}" ] || look+=("$path")
			had[$path]=1
		done < <(cd .. && git ls-files -co --exclude-standard -- "${more[@]}")
		[ "${#look[@]}" -gt 0 ] || break
		printf '%s\n' "${look[@]}"
		# A name is from compiler/, where the scripts run, or from where it's written. One that follows a variable, as `$here/x`, can be from either, or from the
		# repository's root, and a directory of one name there is one the script made, as `$work/site`. What a comment names isn't used.
		named=()
		while IFS=$'\t' read -r from name; do
			case $name in
			/*) set -- "../$from$name" "${name#/}" "..$name" ;;
			*) set -- "$name" "../$from/$name" ;;
			esac
			for path; do
				if [ -f "$path" ] || { [ -d "$path" ] && [[ $name != /* || $name == /*/* ]]; }; then
					named+=("$path")
					break
				fi
			done
		done < <(cd .. && grep -oHIE '^[[:space:]]*(#|//).*|[$]?[A-Za-z0-9_.-]*(/[A-Za-z0-9_.-]+)+|[A-Za-z0-9_.-]+/[*$]' -- "${look[@]}" | awk '{
			at = index($0, ":")
			from = substr($0, 1, at - 1)
			name = substr($0, at + 1)
			sub(/\/[^\/]*$/, "", from)
			sub(/\/[*$]$/, "", name)
			sub(/^[$][A-Za-z0-9_]+/, "", name)
			if (name !~ /^[ \t]*(#|\/\/)/ && !had[from, name]++) print from "\t" name
		}')
		[ "${#named[@]}" -gt 0 ] || break
		more=()
		while IFS= read -r path; do
			case $path in
			. | .. | ../* | compiler | compiler/src | compiler/tests | compiler/build) ;; # only where something is
			compiler/kit/* | compiler/build/kit/*) kit=true ;;
			compiler/build/*) ;;
			compiler/lib/*.slop) used+=("$path") ;;
			compiler/lib | compiler/lib/* | compiler/runtime | compiler/runtime/*) used+=("$path" 'compiler/lib/*.[ch]' compiler/runtime) ;;
			compiler/tests/*/*)
				more+=("$path")
				name=${path#compiler/tests/}
				[ ! -f "tests/${name%%/*}/test.sh" ] || used+=("compiler/tests/${name%%/*}")
				;;
			compiler/tests/* | examples/*/*) more+=("$path") ;;
			*) used+=("$path") ;;
			esac
		done < <({ realpath --relative-to=.. "${named[@]}" && realpath -s --relative-to=.. "${named[@]}"; } | sort -u) # with links, and what they lead to
		[ "${#more[@]}" -gt 0 ] || break
	done
	[ "${#used[@]}" = 0 ] || (cd .. && git ls-files -co --exclude-standard -- "${used[@]}")
	! $kit || (cd .. && kit_files)
}

# What a pass is kept by: a hash of all a step's checks depend on but what the compiler answers.
step_key() { # what the step runs
	local name files look
	mapfile -t files < <(step_files "$1" | sort -u)
	{
		printf '%s\n' "$*" "$(uname -srm)"
		cat /etc/os-release 2>/dev/null # a container has this machine's kernel
		(cd .. && sha256sum -- "${files[@]}" 2>/dev/null)
		(cd .. && find "${files[@]}" -maxdepth 0 \( -type l -o -perm -u+x \) -printf '%p %y %l\n' 2>/dev/null) # which are links, and which can be run
		# What its scripts take from the environment where it's set, as how much to fuzz, but for what each run or checkout has its own of.
		while IFS= read -r name; do
			case $name in XDG_CACHE_HOME | SLOPPY_TEST_MARK | SLOPPY_TEST_EVENTS | SLOPPY_GUARDED) continue ;; esac
			[ -z "${!name+set}" ] || printf '%s=%s\n' "$name" "${!name}"
		done < <(cd .. && grep -hIoE '\$\{[A-Z][A-Z0-9_]*:?[-+=?]' -- "${files[@]}" 2>/dev/null | tr -d '${:+=?-' | sort -u)
		# What they look for before they use it, as they leave out what it's for where it isn't here.
		while IFS= read -r name; do
			read -ra look <<<"$name"
			echo "$name: $("${look[@]}" 2>/dev/null) $?"
		done < <(cd .. && grep -hIoE 'command -v [A-Za-z0-9_.+-]+|pkg-config --exists( [A-Za-z0-9_.+-]+)+' -- "${files[@]}" 2>/dev/null | sort -u)
		# The compiler's own part in running what it built: with which arguments and settings, for how long, and what it says of it.
		cat src/main.odin src/processes.odin src/test_broker.odin src/test_options.odin src/build_limits.odin
	} | sha256sum | cut -d' ' -f1
}

# Runs a command in compiler/, with this checkout in the folder a pass was made in. A program has the whole paths of its files in it, so only one that's built in
# the same folder can be the same. Where that's another checkout's, or is gone, this one is mounted there, which only the command sees. That takes a user
# namespace, and where there can't be one this fails.
#
# Two steps run once in each checkout all the same. Only the compiler's own checkout, by the path it was built at, builds zip's tests, which use what's
# internal to the library. And log's sanitized programs have the path of the kit's sloppy.h in them, which std/log's C includes.
in_folder() { # the folder, then the command
	[ "$1" != "$(cd .. && pwd -P)" ] || { "${@:2}"; return; }
	unshare --user --map-current-user --keep-caps --mount bash -c '
		exec 9<..
		there=$1
		until [ -d "$there" ]; do there=$(dirname "$there"); done
		[ "$there" = "$1" ] || { mount -t tmpfs tmpfs "$there" && mkdir -p "$1"; } || exit
		mount --rbind /proc/self/fd/9 "$1" && cd "$1/compiler" && exec "${@:2}" 9<&-' - "$@"
}

# Whether a step is what it was when it last passed, which `unchanged_since` then says. `run_noting` takes the key this finds, and build/seen/NAME.differs says
# what wasn't the same.
unchanged() { # the step's name, then what it runs
	local id=${1//[ \/]/_} pass passes
	unchanged_since="" unchanged_key=""
	# One that failed in this run has to pass in it, and where it only does so alone, that isn't a pass to keep.
	! $alone && [[ $UNCHANGED == *"|$1|"* ]] && [ -n "${SLOPPY_TEST_CACHE:-}" ] || return 1
	rm -rf "build/seen/$id" "build/seen/$id.differs"
	mkdir -p "build/seen/$id"
	git rev-parse --git-dir >/dev/null 2>&1 || return 1 # which is what says what a step's files are
	unchanged_key=$(step_key "${@:2}")
	mapfile -t passes < <(ls -dt "$SLOPPY_TEST_CACHE/passed/$id/$unchanged_key"/*/ 2>/dev/null)
	! $all || return 1
	for pass in "${passes[@]}"; do
		in_folder "$(cat "$pass/folder")" build/sloppy __again 2 "build/seen/$id" "$pass" 2>>"build/seen/$id.differs" || continue
		unchanged_since=$(cat "$pass/when")
		return 0
	done
	return 1
}

# Runs a step, and keeps what the compiler was asked and answered if it passes.
run_noting() { # the step's name, its log, then what it runs
	local id=${1//[ \/]/_} log=$2 code seen passed
	[ -n "$unchanged_key" ] || { "${@:3}" >"$log" 2>&1; return; }
	seen=$PWD/build/seen/$id
	# Each run of the compiler compares its environment with this process's, for what the step's script set.
	SLOPPY_TEST_SEEN=$seen bash -c 'SLOPPY_TEST_SEEN_FROM=$$ exec "$@"' - "${@:3}" >"$log" 2>&1
	code=$?
	[ "$code" -eq 0 ] && [ ! -e "$seen/never" ] || return "$code"
	passed=$SLOPPY_TEST_CACHE/passed/$id/$unchanged_key
	echo "$(date '+%H:%M on %-d %B') in ${PWD%/compiler}" >"$seen/when"
	(cd .. && pwd -P) >"$seen/folder"
	mkdir -p "$passed"
	cp -r "$seen" "$passed/.$$" && mv "$passed/.$$" "$passed/$(date +%s%N)"
	return 0
}

# Called once a run, as what else the tests keep is pruned.
prune_passes() {
	[ -d "$SLOPPY_TEST_CACHE/passed" ] || return 0
	find "$SLOPPY_TEST_CACHE/passed" -mindepth 3 -maxdepth 3 -mmin +$((UNCHANGED_DAYS * 24 * 60)) -exec rm -rf {} +
	find "$SLOPPY_TEST_CACHE/passed" -mindepth 1 -type d -empty -delete
}
