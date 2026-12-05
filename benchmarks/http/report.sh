#!/usr/bin/env bash
# Turns results/*.tsv into Markdown tables: the median of the runs, and the range they covered.
cd "$(dirname "$0")"
results=${RESULTS:-results}
tsv=$results/runs.tsv

median_awk='
function median(values, n,    i, j, tmp) {
    for (i = 2; i <= n; i++) {
        tmp = values[i]
        for (j = i - 1; j >= 1 && values[j] > tmp; j--) values[j + 1] = values[j]
        values[j + 1] = tmp
    }
    return n % 2 ? values[(n + 1) / 2] : (values[n / 2] + values[n / 2 + 1]) / 2
}
function pick(key, column, out,    n, i, parts) {
    n = split(data[key, column], parts, " ")
    for (i = 1; i <= n; i++) out[i] = parts[i] + 0
    return n
}'

# Fastest first at each connection count.
table() {
    local cores=$1 route=$2
    echo
    local label="one core"
    [ "$cores" = 16-19 ] && label="four cores"
    [ "$cores" = 16-17 ] && label="two cores, load on six"
    [ "$cores" = 20-23 ] && label="four cores on one CCD"
    echo "**\`$route\`, $label**"
    echo
    echo "| Server | Connections | Req/s (median) | Range across runs | p50 | p99 | p99.9 | Peak RSS | Errors |"
    echo "|---|---:|---:|---:|---:|---:|---:|---:|---:|"
    awk -F'\t' -v cores="$cores" -v route="$route" "$median_awk"'
    NR == 1 {next}
    $2 == cores && $3 == route {
        key = $1 SUBSEP $4
        if (!(key in seen)) {seen[key] = 1; order[++count] = key}
        data[key, "rps"] = data[key, "rps"] " " $6
        data[key, "p50"] = data[key, "p50"] " " $7
        data[key, "p99"] = data[key, "p99"] " " $9
        data[key, "p999"] = data[key, "p999"] " " $10
        data[key, "rss"] = data[key, "rss"] " " $14
        errors[key] += $12 + $13
    }
    function ms(us) { return us >= 1000 ? sprintf("%.1f ms", us / 1000) : sprintf("%.0f µs", us) }
    END {
        for (i = 1; i <= count; i++) {
            key = order[i]
            split(key, parts, SUBSEP)
            n = pick(key, "rps", v)
            lo = v[1]; hi = v[1]
            for (j = 1; j <= n; j++) { if (v[j] < lo) lo = v[j]; if (v[j] > hi) hi = v[j] }
            rps = median(v, n)
            n = pick(key, "p50", v); p50 = median(v, n)
            n = pick(key, "p99", v); p99 = median(v, n)
            n = pick(key, "p999", v); p999 = median(v, n)
            n = pick(key, "rss", v); rss = median(v, n)
            printf "| %s | %d | %d | %d–%d | %s | %s | %s | %.1f MiB | %d |\n", parts[1], parts[2], rps, lo, hi, ms(p50), ms(p99), ms(p999), rss / 1024, errors[key]
        }
    }' "$tsv" | sort -t'|' -k3,3n -k4,4nr
}

# Whichever routes this run measured, so that a run with all of them still gets all of them.
routes_on() { awk -F'\t' -v cores="$1" 'NR > 1 && $2 == cores && !seen[$3]++ {print $3}' "$tsv"; }

for route in $(routes_on 16); do table 16 "$route"; done
echo
echo "### Two cores, with six for the load generator"
for route in $(routes_on 16-17); do table 16-17 "$route"; done
echo
echo "### Four cores, split across the CCDs"
for route in $(routes_on 16-19); do table 16-19 "$route"; done
echo
echo "### Four cores on one CCD, with the load generator on the other cores"
for route in $(routes_on 20-23); do table 20-23 "$route"; done

echo
echo "### Startup, exec to first answer"
echo
echo "| Server | Median | Fastest | Slowest |"
echo "|---|---:|---:|---:|"
awk -F'\t' "$median_awk"'
NR == 1 {next}
{ if (!($1 in seen)) {seen[$1] = 1; order[++count] = $1}; data[$1, "ms"] = data[$1, "ms"] " " $3 }
END {
    for (i = 1; i <= count; i++) {
        n = pick(order[i], "ms", v)
        lo = v[1]; hi = v[1]
        for (j = 1; j <= n; j++) { if (v[j] < lo) lo = v[j]; if (v[j] > hi) hi = v[j] }
        printf "%.1f| %s | %.1f ms | %.1f ms | %.1f ms |\n", median(v, n), order[i], median(v, n), lo, hi
    }
}' "$results/startup.tsv" | sort -n | cut -d'|' -f2- | sed 's/^/|/'

echo
echo "### Build time and size"
echo
echo "A clean build has no caches. A rebuild is after changing one string in the source, with the caches from a clean build."
echo
echo "| Server | Clean build | Rebuild | Size | Stripped | Note |"
echo "|---|---:|---:|---:|---:|---|"
awk -F'\t' 'function mib(b) { return b >= 1048576 ? sprintf("%.1f MiB", b / 1048576) : sprintf("%.0f KiB", b / 1024) }
NR > 1 {printf "| %s | %s | %s | %s | %s | %s |\n", $1, $2 == 0 ? "none" : sprintf("%.2f s", $2 / 1000), $3 == "-" ? "" : sprintf("%.2f s", $3 / 1000), mib($4), $5 == "-" ? "" : mib($5), $6}' "$results/build.tsv"

for route in $(routes_on 16); do
echo
echo "### Where one request's CPU time goes, on \`$route\`"
echo
echo "On \`$route\` with one core. User and system are each process's own time over the whole run, divided by the requests it answered, with the warm-up counted in at the measured rate. The rest is what's left of the core's busy time per request, and it's mostly softirq: the kernel's receive work for TCP over loopback, which runs on this core but isn't charged to any process. Near zero idle means the server, not the load generator, was the limit."
echo
echo "| Server | Connections | Req/s | Core idle | User µs | System µs | The rest, µs | Total µs |"
echo "|---|---:|---:|---:|---:|---:|---:|---:|"
awk -F'\t' -v total="${SECS:-8}" -v warmup="${WARMUP:-2}" -v route="$route" "$median_awk"'
NR == 1 || $2 != "16" || $3 != route {next}
{
    key = $1 SUBSEP $4
    if (!(key in seen)) {seen[key] = 1; order[++count] = key}
    data[key, "idle"] = data[key, "idle"] " " $17
    data[key, "user"] = data[key, "user"] " " $15
    data[key, "sys"] = data[key, "sys"] " " $16
    data[key, "rps"] = data[key, "rps"] " " $6
}
END {
    seconds = total + warmup
    for (i = 1; i <= count; i++) {
        split(order[i], parts, SUBSEP)
        n = pick(order[i], "idle", v); idle = median(v, n)
        n = pick(order[i], "user", v); user = median(v, n)
        n = pick(order[i], "sys", v); sys = median(v, n)
        n = pick(order[i], "rps", v); rps = median(v, n)
        requests = rps * seconds
        u = user * 1000 / requests
        s = sys * 1000 / requests
        busy = 1000000 / rps * (100 - idle) / 100
        printf "| %s | %d | %d | %d%% | %.2f | %.2f | %.2f | %.2f |\n", parts[1], parts[2], rps, idle, u, s, busy - u - s, busy
    }
}' "$tsv" | sort -t'|' -k3,3n -k4,4nr
done

echo
echo "### How busy the cores were, with more than one"
echo
echo "Idle time across the server's cores and across the load generator's, median across runs. **Where the server has idle time and the load generator doesn't, the load generator was the limit,** so that server's number is a floor."
echo
echo "| Server | Server cores | Route | Connections | Server cores idle | Load generator cores idle |"
echo "|---|---|---|---:|---:|---:|"
awk -F'\t' "$median_awk"'
NR == 1 || ($2 != "16-19" && $2 != "20-23" && $2 != "16-17") {next}
{
    key = $1 SUBSEP $2 SUBSEP $3 SUBSEP $4
    if (!(key in seen)) {seen[key] = 1; order[++count] = key}
    data[key, "idle"] = data[key, "idle"] " " $17
    data[key, "load"] = data[key, "load"] " " $19
}
END {
    for (i = 1; i <= count; i++) {
        split(order[i], parts, SUBSEP)
        n = pick(order[i], "idle", v); idle = median(v, n)
        n = pick(order[i], "load", v); load = median(v, n)
        printf "| %s | %s | %s | %d | %d%% | %d%% |\n", parts[1], parts[2], parts[3], parts[4], idle, load
    }
}' "$tsv" | sort -t'|' -k2,2 -k3,3 -k4,4 -k5,5n
