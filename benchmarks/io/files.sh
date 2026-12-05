#!/usr/bin/env bash
# One build of files.slop against another, taking turns round by round, with each process's own times and switches and the load average beside them.
#   RUSAGE=path/to/rusage ./files.sh TREE ROUNDS name=binary...
#   clang -O2 rusage.c -o /tmp/b/rusage
#   RUSAGE=/tmp/b/rusage ./files.sh /tmp/b/tree 5 pool=/tmp/b/files-base quick=/tmp/b/files
# The tree is made on the first run, and every run after reads it from the page cache, so this is what asking costs and not what the disk does. On cores 16-21.
# A shape is how many tasks ask, and `hold` keeps another asleep beside one so that its calls can't be made the ordinary way where it is.
set -u -o pipefail
guard_seconds=1800
. "$(dirname "$0")/../../compiler/tests/guard.sh"
rusage=${RUSAGE:?where rusage is}
tree=$1
rounds=$2
shift 2
first=${1#*=}
"$first" "$tree" 1 1 >/dev/null || exit 1
printf 'build\tshape\tround\twall_ms\tsize_ns\tread_ns\tlist_us\tcalls_per_s\tuser_s\tsystem_s\tvoluntary_switches\tload_1m\n'
for round in $(seq 1 "$rounds"); do
    for shape in "1" "1 hold" "8" "64"; do
        for build in "$@"; do
            name=${build%%=*}
            binary=${build#*=}
            # shellcheck disable=SC2086
            out=$(taskset -c 16-21 "$rusage" "$binary" "$tree" ${shape%% *} 30 ${shape#* } 2>&1 | tr '\n' ' ')
            echo "$out" | awk -v name="$name" -v shape="$shape" -v round="$round" -v avg="$(cut -d' ' -f1 /proc/loadavg)" '{
                for (i = 1; i <= NF; i++) { split($i, kv, "="); v[kv[1]] = kv[2] }
                printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", name, shape, round, v["wall_ms"], v["size_ns"], v["read_ns"], v["list_us"], v["calls_per_s"], v["user_s"], v["system_s"], v["switches"], avg
            }'
        done
    done
done
