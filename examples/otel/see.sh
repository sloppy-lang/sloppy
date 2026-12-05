#!/usr/bin/env bash
# Runs the example against a real OpenTelemetry Collector, in its own container on a loopback port, removed at the end. Needs Docker and curl. It uses the
# `sloppy` on the PATH, or else compiler/build/sloppy.
set -u
cd "$(dirname "$0")"
sloppy=$(command -v sloppy || echo ../../compiler/build/sloppy)
work=$(mktemp -d)
container=sloppy-otel-example-$$
app=
clean_up() {
    [ -n "$app" ] && kill "$app" 2>/dev/null && wait "$app" 2>/dev/null
    docker rm -f "$container" >/dev/null 2>&1
    rm -rf "$work"
}
trap clean_up EXIT

cat >"$work/config.yaml" <<'EOF'
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
exporters:
  debug:
    verbosity: detailed
service:
  pipelines:
    traces: { receivers: [otlp], exporters: [debug] }
    logs: { receivers: [otlp], exporters: [debug] }
    metrics: { receivers: [otlp], exporters: [debug] }
EOF
chmod -R a+rX "$work"
"$sloppy" build -o "$work/hello" main.slop || exit 1
docker run -d --name "$container" --memory 256m --cpus 1 -p 127.0.0.1::4318 -v "$work/config.yaml:/etc/otelcol-contrib/config.yaml:ro" otel/opentelemetry-collector-contrib:0.140.1 >/dev/null || exit 1
endpoint=http://$(docker port "$container" 4318/tcp | head -1)
until curl -fsS --noproxy '*' -o /dev/null --max-time 2 -H 'Content-Type: application/json' -d '{}' "$endpoint/v1/traces" 2>/dev/null; do sleep 0.2; done

PORT=${PORT:-18080} OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$work/hello" &
app=$!
for _ in $(seq 1 100); do
    curl -fsS --noproxy '*' -o /dev/null --max-time 1 "http://127.0.0.1:${PORT:-18080}/hello/there" 2>/dev/null && break
    sleep 0.1
done
curl -sS --noproxy '*' "http://127.0.0.1:${PORT:-18080}/hello/world"
# It sends what's left as it stops.
kill -TERM "$app"
wait "$app"
app=
sleep 0.5
echo
echo "What the collector was told:"
docker logs "$container" 2>&1 | grep -E '^(Span|LogRecord|Metric) #|^ *(Name|Trace ID|Parent ID|Body|-> (http|service|url|requestId))'
