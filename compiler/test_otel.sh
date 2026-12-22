#!/usr/bin/env bash
# What tests/otel/app.slop sends, against a real OpenTelemetry Collector in a container, on a loopback port Docker picks, under limits. It writes what it accepted to a file, and what's looked for is in there,
# as it read it. What tests/otel/test.sh does with a fake one is everything else. Not part of test.sh, because it needs Docker. tests/script_fixtures/otel_collector.slop starts it, and runs this again.
set -uo pipefail
guard_seconds=600
. "$(dirname "$0")/tests/guard.sh"
cd "$(dirname "$0")"
ulimit -c 0
if ! docker info >/dev/null 2>&1; then
    skip_all "test_otel: no Docker"
fi
mkdir -p build
if [ -z "${SLOPPY_UNDER_FIXTURE:-}" ]; then
    sql/deps.sh || exit 1
    odin build src -out:build/sloppy -debug || exit 1
    kit/build.sh >build/kit.log 2>&1 || { cat build/kit.log; exit 1; }
fi
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
work=${OTEL_REAL_WORK:-$PWD/build/otel-real-$$}
pids=()
cleanup() {
    for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null; done
    wait 2>/dev/null
}

if [ -z "${OTEL_REAL_WORK:-}" ]; then
    mkdir -p "$work/out"
    # It runs as its own user, which has to be able to write here.
    chmod 777 "$work/out"
    trap 'rm -rf "$work"' EXIT
    cat >"$work/config.yaml" <<'EOF'
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
exporters:
  file:
    path: /out/accepted.json
    flush_interval: 100ms
  debug:
    verbosity: basic
service:
  pipelines:
    traces:
      receivers: [otlp]
      exporters: [file, debug]
    logs:
      receivers: [otlp]
      exporters: [file, debug]
    metrics:
      receivers: [otlp]
      exporters: [file, debug]
EOF
    chmod 644 "$work/config.yaml"
    export OTEL_REAL_WORK=$work
    run_under_fixture build/sloppy tests/script_fixtures/otel_collector.slop "$@"
fi
trap cleanup EXIT

build/sloppy build --sanitize -o "$work/app" tests/otel/app.slop || exit 1

test_area="otel, for real"
accepted() { # what to call it, then what it wrote has to have
    if grep -qF -- "$2" "$work/out/accepted.json"; then pass "$1"; else fail "$1: \`$2\` isn't in what it wrote"; fi
}
stat_of() { sed -nE "s/.*Stats \{.*$2: ([0-9]+).*/\1/p" "$1"; }


"$work/app" basics >"$work/basics" 2>"$work/basics.err"
is "basics: it exits as usual" 0 "$?"
is "basics: nothing's lost" 0 "$(stat_of "$work/basics" dropped)"
is "basics: nothing failed" 0 "$(stat_of "$work/basics" failures)"
is "basics: all of it went" 14 "$(stat_of "$work/basics" exported)"

"$work/app" not-numbers >"$work/nan" 2>"$work/nan.err"
is "NaN: it exits as usual" 0 "$?"
is "NaN: nothing failed" 0 "$(stat_of "$work/nan" failures)"

rm -f "$work/jobs.db"*
"$work/app" jobs "$work/jobs.db" >"$work/jobs" 2>"$work/jobs.err"
is "jobs: it exits as usual" 0 "$?"
is "jobs: nothing's lost" 0 "$(stat_of "$work/jobs" dropped)"
is "jobs: nothing failed" 0 "$(stat_of "$work/jobs" failures)"

"$work/app" server >"$work/server" 2>"$work/server.err" &
pid=$!
pids+=("$pid")
for _ in $(seq 1 200); do
    grep -q '^port ' "$work/server" && break
    sleep 0.05
done
base=http://127.0.0.1:$(sed -n 's/^port //p' "$work/server")
is "server: a request" 200 "$(curl -sS --noproxy '*' --max-time 10 -o /dev/null -w '%{http_code}' -H 'X-Who: ada' -H 'traceparent: 00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01' "$base/users/7")"
is "server: and a panic" 500 "$(curl -sS --noproxy '*' --max-time 10 -o /dev/null -w '%{http_code}' "$base/boom")"
kill -TERM "$pid"
wait "$pid"
is "server: it stops as usual" 0 "$?"

# It writes these out as it goes, and a moment later than it says it accepted them.
for _ in $(seq 1 100); do
    grep -qF '"http.server.request.duration"' "$work/out/accepted.json" 2>/dev/null && break
    sleep 0.1
done
accepted "a span's name" '"name":"outer"'
accepted "its kind" '"kind":4'
accepted "and that it failed" '"message":"it went wrong"'
accepted "an attribute that's an int" '"key":"order.id","value":{"intValue":"7"}'
accepted "one that's a float" '"key":"ratio","value":{"doubleValue":1.5}'
accepted "one that's a bool" '"key":"ok","value":{"boolValue":true}'
accepted "one that's a list" '"arrayValue":{"values":[{"stringValue":"a"},{"stringValue":"b"}]}'
accepted "one that's a record" '"kvlistValue":{"values":['
accepted "who sent it" '"key":"service.name","value":{"stringValue":"basics"}'
accepted "a log record" '"severityText":"WARN","body":{"stringValue":"site oslo has 3 left"}'
accepted "a logger, as a scope" '"scope":{"name":"app"}'
accepted "a counter, with its total" '"name":"orders.placed","description":"How many","unit":"{order}","sum":{'
accepted "that it only goes up, as a total" '"aggregationTemporality":2,"isMonotonic":true'
accepted "a histogram" '"name":"orders.fast","histogram":{'
accepted "its counts" '"bucketCounts":["2","1","1"],"explicitBounds":[1,2]'
accepted "a gauge" '"name":"orders.depth","gauge":{'
accepted "a job, linked to what asked for it" '"links":[{"traceId":"'
accepted "the trace it was given" '"traceId":"0af7651916cd43dd8448eb211c80319c"'
accepted "the span it's under" '"parentSpanId":"b7ad6b7169203331"'
accepted "a metric of a server's" '"name":"http.server.request.duration"'
accepted "what a request was called" '"name":"GET /users/:id"'

# Anything it found wrong would be here. A span it had to throw away would be too, and it's nothing it could have got from a program it can't reach.
docker logs "$OTEL_CONTAINER" >"$work/its-log" 2>&1
if grep -E '"?(level"?[:=]"?)?(error|warn)|\berror\b' -i "$work/its-log" | grep -qv 'Everything is ready'; then
    fail "it didn't find anything wrong:"
    grep -iE 'error|warn' "$work/its-log" | head -10
else
    pass "it didn't find anything wrong, in $(wc -l <"$work/its-log") lines"
fi
if grep -iE 'error|warn|leaked|Sanitizer' "$work/basics.err" "$work/nan.err" "$work/jobs.err" "$work/server.err" | grep -vE 'panic: on purpose' | grep -q .; then
    fail "the programs didn't say anything was wrong"
    grep -iE 'error|warn|leaked|Sanitizer' "$work/basics.err" "$work/nan.err" "$work/jobs.err" "$work/server.err" | head -10
else
    pass "the programs didn't say anything was wrong"
fi

if [ "$failures" -gt 0 ]; then
    echo "$failures failed"
    exit 1
fi
echo "ok test_otel"
