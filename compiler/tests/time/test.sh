#!/usr/bin/env bash
# Time's rules in queries: what each refusal in tests/err/sql_time.slop and sqlite_time.slop says to write instead, a zone the zone database hasn't got,
# and what `sloppy lint` says of a date that a range of moments would find, each with its help, as rules.expect has them.
set -u
guard_seconds=120
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
work=$PWD/build/time
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}

test_area="time"

# The errors' lines are tests/err's to check, and their help is here.
for f in tests/err/sql_time tests/err/sqlite_time tests/err/sql_zone_names tests/err/sql_zone_keys; do
    echo "# $f.slop"
    build/sloppy check --machine "$f.slop" 2>&1 | cut -f3,6,7
done >"$work/rules"
echo "# tests/time/dates.slop" >>"$work/rules"
build/sloppy lint --machine tests/time/dates.slop 2>&1 | cut -f3,6,7,8 >>"$work/rules"
check "each query time's rules refuse or lint says what to write instead" cmp -s tests/time/rules.expect "$work/rules"
if ! cmp -s tests/time/rules.expect "$work/rules"; then diff tests/time/rules.expect "$work/rules" | sed 's/^/  | /'; fi

# The list of zones in lib/time_zones.slop: each one's key is its line, as tests/time/zone_keys.txt holds, so a key that changed or went is caught.
# Its first SORTED_ZONES are in byte order, as `zoneKey` finds them by halving.
sed -n '/^let ZONE_NAMES = """$/,/^  """$/p' lib/time_zones.slop | sed '1d;$d' | awk '{ print NR " " $1 }' >"$work/keys"
check "each line of the list is one name" sh -c "! sed -n '/^let ZONE_NAMES = \"\"\"\$/,/^  \"\"\"\$/p' lib/time_zones.slop | sed '1d;\$d' | grep -qv '^  [A-Za-z0-9/_+-]*\$'"
check "every zone has the key tests/time/zone_keys.txt holds" cmp -s tests/time/zone_keys.txt "$work/keys"
if ! cmp -s tests/time/zone_keys.txt "$work/keys"; then diff tests/time/zone_keys.txt "$work/keys" | sed 's/^/  | /' | head -20; fi
sorted=$(sed -n 's/^let SORTED_ZONES = \([0-9]*\)$/\1/p' lib/time_zones.slop)
check "the first $sorted are in byte order" sh -c "head -n '$sorted' '$work/keys' | cut -d' ' -f2 | LC_ALL=C sort -c"

# And it has every zone the system's tzdata has, so a new one is caught at the next release. A name it has and the system hasn't is let be, as the
# system's can be older. tzdata.zi lists the zones and links; without it, as on Alpine, it's every file that starts with `TZif`.
zoneinfo=${TZDIR:-/usr/share/zoneinfo}
if [ -f "$zoneinfo/tzdata.zi" ]; then
    said="$(sed -n 's/^# version /tzdata /p' "$zoneinfo/tzdata.zi" | head -1)'s tzdata.zi"
    awk '$1 == "Z" { print $2 } $1 == "L" { print $3 }' "$zoneinfo/tzdata.zi" >"$work/system.all"
else
    said="the files in $zoneinfo"
    (cd "$zoneinfo" && find . -path ./posix -prune -o -path ./right -prune -o \( -type f -o -type l \) -print | sed 's|^\./||' |
        while read -r f; do [ "$(head -c4 "$f" 2>/dev/null)" = TZif ] && echo "$f"; done) >"$work/system.all"
fi
grep -vx 'posixrules\|localtime' "$work/system.all" | LC_ALL=C sort -u >"$work/system"
cut -d' ' -f2 "$work/keys" | LC_ALL=C sort >"$work/names"
LC_ALL=C comm -23 "$work/system" "$work/names" >"$work/new"
check "the system's zones are read from $said ($(wc -l <"$work/system") of them)" [ -s "$work/system" ] && check "and the list has every one" [ ! -s "$work/new" ]
if [ -s "$work/new" ]; then
    echo "  | Add each at the end of ZONE_NAMES in lib/time_zones.slop, and with its key at the end of tests/time/zone_keys.txt:"
    awk -v next_key="$(($(wc -l <"$work/keys") + 1))" '{ print "  |   " next_key " " $0; next_key++ }' "$work/new"
fi

# A zone's key in an integer column on SQLite, with a system zone the list hasn't got, whose key can't be written.
for flavour in sanitize release; do
    TZ=:Mars/Olympus SLOPPY_CHECK_LEAKS=1 build/sloppy test "--$flavour" tests/time/keys.slop >"$work/keys.out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/keys.out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/keys.out"; then
        pass "keys.slop, $flavour: $(tail -1 "$work/keys.out")"
    else
        fail "keys.slop, $flavour: exit code $code"
        grep -v '^ok ' "$work/keys.out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
done

# Havana's offsets and day starts from each kind of zone file: the system's, and the same made slim and made fat by zic where it's here, as a slim
# file's are from its rule. Each gives what havana.slop expects.
grep -o '// expect: .*' tests/time/havana.slop | sed 's|// expect: ||' >"$work/havana.want"
if build/sloppy build -o "$work/havana" tests/time/havana.slop >"$work/havana.build" 2>&1; then
    databases=("system:")
    if command -v zic >/dev/null && [ -f /usr/share/zoneinfo/tzdata.zi ]; then
        for kind in slim fat; do
            zic -b "$kind" -d "$work/$kind" /usr/share/zoneinfo/tzdata.zi 2>/dev/null && databases+=("$kind:$work/$kind")
        done
    else
        echo "  (no zic or tzdata.zi here, so not slim and fat files)"
    fi
    for entry in "${databases[@]}"; do
        dir=${entry#*:}
        if [ -n "$dir" ]; then TZDIR=$dir "$work/havana" >"$work/havana.got" 2>&1; else env -u TZDIR "$work/havana" >"$work/havana.got" 2>&1; fi
        check "Havana's changes and day starts from the ${entry%%:*} zone files" cmp -s "$work/havana.want" "$work/havana.got"
        if ! cmp -s "$work/havana.want" "$work/havana.got"; then diff "$work/havana.want" "$work/havana.got" | sed 's/^/  | /'; fi
    done
else
    fail "havana.slop builds"
    sed 's/^/  | /' "$work/havana.build"
fi

# Without TZ, the system's zone is where /etc/localtime leads, which is a syscall to find, so an offset in another zone looks for it at most once a second.
# Looking each time took ten times as long. With TZ it isn't looked for at all. The program counts its looks, as how long they take is the machine's to say.
if build/sloppy build --release -o "$work/lookups" tests/time/lookups.slop >"$work/lookups.build" 2>&1; then
    is "offsets in another zone, without TZ: /etc/localtime is looked at" "once a second at most" "$(env -u TZ "$work/lookups")"
    is "offsets in another zone, with TZ: /etc/localtime is looked at" "none" "$(TZ=Europe/Oslo "$work/lookups")"
else
    fail "lookups.slop builds"
    sed 's/^/  | /' "$work/lookups.build"
fi

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/time: $failures"
    exit 1
fi
echo "ok tests/time"
