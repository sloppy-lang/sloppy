#!/usr/bin/env bash
# The Dockerfile in the repository's root, for real: builds its image, builds servers with the Dockerfile samples on the site's install page, runs each in what they end with, and asks it from
# outside. Needs Docker, curl and openssl, and starts a throwaway PostgreSQL. With `--suite` it also runs the compiler's own tests in the image, on musl, which takes a while.
set -u
guard_seconds=4800
. "$(dirname "$0")/tests/guard.sh"
cd "$(dirname "$0")"
suite=${1:-}
ulimit -c 0
mkdir -p build
work=$(mktemp -d "$PWD/build/alpine.XXXXXX")
name=sloppy-alpine-test-$$
build_image=$name:build
containers=()
images=()
test_area="alpine"
docker_quietly() { docker "$@" >/dev/null 2>&1; }
clean_up() {
    for c in "${containers[@]+"${containers[@]}"}"; do docker_quietly rm -f "$c"; done
    for i in "${images[@]+"${images[@]}"}"; do docker_quietly image rm "$i"; done
    docker_quietly network rm "$name"
    docker_quietly volume rm "$name"
    rm -rf "$work"
}
trap clean_up EXIT

expect() { # what, what it should be, what it is
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: wanted [$2], got [$3]"; fi
}

# The Dockerfiles below are the install page's samples, so it has to have them before anything is built.
samples=../site/src/content/docs/install.mdx
[ "$(grep -c '^```dockerfile$' "$samples")" -ge 2 ] || { echo "$samples should have two \`\`\`dockerfile samples, one FROM scratch and one FROM alpine" >&2; exit 1; }
# SLOPPY_IMAGE names an image that's already built, to try one made another way.
if [ -n "${SLOPPY_IMAGE:-}" ]; then docker tag "$SLOPPY_IMAGE" "$build_image" || exit 1
else docker build --quiet --target build -t "$build_image" .. >/dev/null || exit 1; fi
images+=("$build_image")
echo "build image: $(docker image inspect --format '{{.Size}}' "$build_image") bytes"

# The samples are the ones on the install page, in order, so what it says is what's tested here.
sample() { # which one, counting from 1
    awk -v want="$1" '/^```dockerfile$/ { n++; inside = n == want; next } /^```$/ { inside = 0 } inside { print }' "$samples" | sed "s|sloppy-build:0|$build_image|"
}
SCRATCH=1
ALPINE=2
built=0

image_for() { # a program in tests/image, a sample, and anything to add to that sample. Sets `image`.
    built=$((built + 1))
    local dir=$work/image-$built
    image=$name:$1-$built
    mkdir -p "$dir"
    cp "tests/image/$1.slop" "$dir/app.slop"
    { sample "$2"; printf '%s\n' "${3:-}"; } >"$dir/Dockerfile"
    docker build --quiet -t "$image" "$dir" >/dev/null || exit 1
    images+=("$image")
}

start() { # a container's short name, then what goes to `docker run`.
    local container=$name-$1
    shift
    containers+=("$container")
    docker run --memory 512m --cpus 2 -d --name "$container" "$@" >/dev/null
}
port_of() { # or 0 if it's gone, since asking with no port at all would ask whatever's on this machine's port 80
    local port
    port=$(docker port "$name-$1" "$2/tcp" | head -1 | sed 's/.*://')
    echo "${port:-0}"
}
ask() { # keeps at it while the server is starting, and says what it got
    curl -sS --retry 40 --retry-delay 0 --retry-all-errors --retry-max-time 20 --max-time 20 "$@" 2>&1
}
# A server has to go on SIGTERM alone, as PID 1, which the kernel only lets it do because it has a handler.
stop_clean() { # a container's short name, and how many seconds it can have
    local from=$SECONDS
    docker stop -t 30 "$name-$1" >/dev/null
    local took=$((SECONDS - from)) code
    code=$(docker inspect --format '{{.State.ExitCode}}' "$name-$1")
    expect "$1 exits cleanly on SIGTERM" 0 "$code"
    if [ "$took" -le "$2" ]; then pass "$1 stopped in $took s"; else fail "$1 took $took s to stop, and it should be at most $2"; fi
}
size_of() { docker image inspect --format '{{.Size}}' "$1"; }

# Nothing at all in the image.
image_for plain "$SCRATCH"
plain=$image
size=$(size_of "$plain")
echo "plain server, FROM scratch: $size bytes"
# 144000 since the watchdog: its thread, and the static libc that starts one, are a page. 160000 since 2026-11-19 (154848 then): hearing a stop
# through the scheduler, refusals answered as problem+json, and the check that refuses writes from other sites. 164000 since 2026-11-29 (163072 then, a page
# over 158976): a channel keeping an item for the receiver it wakes, and kept stacks giving their pages back. 174976 since 2026-11-30, raised as much as
# hello_world_stays_small's glibc limit, not measured here: a panic for a route that one added before it already takes, and a `detail` on the parser's 400s. 190720 since 2026-12-21
# (186632 then), a page over: the kit builds it rather than gcc, which made 167312 of it then, and clang 195640.
if [ "$size" -le 190720 ]; then pass "a plain server is small"; else fail "a plain server is $size bytes, and it should be at most 190720"; fi
start plain -p 127.0.0.1::8080 "$plain"
expect "plain, as nobody, with no /etc/passwd" "hello" "$(ask "http://127.0.0.1:$(port_of plain 8080)/")"
stop_clean plain 5

# The image has no C library to link with but the kit's, so a build is static without being asked.
dynamic_dir=$work/dynamic
mkdir -p "$dynamic_dir"
cp tests/image/plain.slop "$dynamic_dir/app.slop"
sample "$SCRATCH" | sed 's/ --static//' >"$dynamic_dir/Dockerfile"
docker build --quiet -t "$name:dynamic" "$dynamic_dir" >/dev/null || exit 1
images+=("$name:dynamic")
start dynamic -p 127.0.0.1::8080 "$name:dynamic"
expect "built without --static, with nothing around it" "hello" "$(ask "http://127.0.0.1:$(port_of dynamic 8080)/")"
stop_clean dynamic 5
# And what would show that the ones above aren't: a program of the C library's own image, with nothing around it.
printf 'FROM %s AS from\nFROM scratch\nCOPY --from=from /bin/busybox /app\nENTRYPOINT ["/app", "true"]\n' "$build_image" >"$dynamic_dir/Dockerfile"
docker build --quiet -t "$name:shared" "$dynamic_dir" >/dev/null || exit 1
images+=("$name:shared")
containers+=("$name-shared")
if docker run --name "$name-shared" "$name:shared" >/dev/null 2>&1; then fail "a program that isn't static shouldn't run with nothing around it"; else pass "a program that isn't static can't run with nothing around it, so the ones above are"; fi

# What the image has nothing of the system's for: a package's own C, with the headers of a library the kit has; PostgreSQL's parser; Argon2id, which
# takes OpenSSL 3.2 or newer; and a program run as it's built and tested. None of it asks for the network.
in_image() { # what to run in tests/image/own_c, where what it writes stays in the container
    docker run --rm --network none --memory 4g --memory-swap 4g --cpus 4 -v "$PWD/tests/image/own_c:/given:ro" "$build_image" sh -c "cp -r /given/. . && $1" 2>&1
}
expect "a package's own C, which uses SQLite, and Argon2id and PostgreSQL's parser" $'15 digits, SQLite 3\ntrue\nselect 1 parses: true, selec 1: false' "$(in_image 'sloppy run main.slop')"
expect "the same with --release" $'15 digits, SQLite 3\ntrue\nselect 1 parses: true, selec 1: false' "$(in_image 'sloppy build --release -o app main.slop && ./app')"
expect "sloppy test, with a simulated one" "2 passed, 0 failed" "$(in_image 'sloppy test main_test.slop' | tail -1)"
glibc=$(docker run --rm "$build_image" uname -m)-linux-gnu
if [ "$glibc" = x86_64-linux-gnu ]; then
    expect "a native release with the kit's C libraries" $'15 digits, SQLite 3\ntrue\nselect 1 parses: true, selec 1: false' "$(in_image 'sloppy run --backend native --release main.slop')"
    expect "and its simulated tests" "2 passed, 0 failed" "$(in_image 'sloppy test --backend native --release main_test.slop' | tail -1)"
else
    expect "a native debug build with the kit's C libraries" $'15 digits, SQLite 3\ntrue\nselect 1 parses: true, selec 1: false' "$(in_image 'sloppy run --backend native main.slop')"
    expect "and its simulated tests" "2 passed, 0 failed" "$(in_image 'sloppy test --backend native main_test.slop' | tail -1)"
fi
# A desktop app, which is for glibc and has SDL, SQLite and OpenSSL in it. Run with no display, on an Ubuntu with none of those and no libwayland-client, which
# a desktop has: the kit's, which has only the names in it, stands in.
window_dir=$work/window
mkdir -p "$window_dir"
cp tests/image/window.slop tests/image/window.replay "$window_dir/"
in_window() { docker run --rm --network none --memory 4g --memory-swap 4g --cpus 4 -v "$window_dir:/src" "$build_image" sh -c "$1" 2>&1; }
case $(in_window 'sloppy build --release -o app window.slop') in
    *"\`--target $glibc\`"*"can't be static"*) pass "a desktop app isn't built static, and it says what builds it" ;;
    *) fail "a desktop app without --target should be refused, with what builds it" ;;
esac
expect "a desktop app, built in the image" "" "$(in_window "sloppy build --release --target $glibc -o app window.slop && cp /usr/local/lib/sloppy/kit/$glibc/runtime/libwayland-client.so libwayland-client.so.0")"
[ ! -f "$window_dir/app" ] || echo "a desktop app, with SQLite and OpenSSL: $(wc -c <"$window_dir/app") bytes"
# Fetched first, or what Docker says of that is in what the app says.
docker_quietly image inspect ubuntu:24.04 || docker_quietly pull ubuntu:24.04 || exit 1
expect "and run on another Linux, with no display" $'click 1, a hash of 97\nclick 2, a hash of 97' \
    "$(docker run --rm --network none --memory 512m --cpus 2 -v "$window_dir:/w" -w /tmp -e HOME=/tmp -e LD_LIBRARY_PATH=/w -e GOOEY_HEADLESS=1 -e GOOEY_REPLAY=/w/window.replay -e GOOEY_SNAPSHOT_DIR=/w \
        ubuntu:24.04 timeout 60 /w/app 2>&1)"
# `run` and `test` take that target by themselves where the app can start, which release.yml tries. Here it can't.
case $(in_window 'sloppy run window.slop') in
    *"\`sloppy run\` does that by itself"*"takes libwayland-client"*) pass "a desktop app isn't run where it can't start, and it says what's missing" ;;
    *) fail "a desktop app with no libwayland-client should be refused, saying so" ;;
esac
if [ "$(head -c 4 "$window_dir/pressed.png" 2>/dev/null | tail -c 3)" = PNG ]; then pass "and it drew a picture"; else fail "the desktop app drew no picture"; fi
expect "there's no C compiler, linker or pkg-config of the system's" "" "$(in_image 'command -v cc gcc clang ld ld.lld pkg-config python3')"

# The other choice, with tools.
image_for plain "$ALPINE"
tooled=$image
echo "plain server, FROM alpine: $(size_of "$tooled") bytes"
start tooled -p 127.0.0.1::8080 "$tooled"
expect "plain, in the image with tools" "hello" "$(ask "http://127.0.0.1:$(port_of tooled 8080)/")"
expect "that image has a shell" "there is a shell" "$(docker exec "$name-tooled" sh -c 'echo there is a shell')"
stop_clean tooled 5

# More than one process, as PID 1 and what it forks.
image_for workers "$SCRATCH"
workers=$image
start workers -p 127.0.0.1::8080 "$workers"
expect "two workers" "hello" "$(ask "http://127.0.0.1:$(port_of workers 8080)/")"
stop_clean workers 7

# TLS, with what it needs mounted.
certs=$work/certs
mkdir -p "$certs"
database=$name-database
tls_name=$name-tls
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$certs/key.pem" -out "$certs/cert.pem" -days 2 -subj /CN=localhost -addext "subjectAltName=DNS:localhost,DNS:$database,DNS:$tls_name" 2>/dev/null || exit 1
chmod 644 "$certs/key.pem"
image_for tls "$SCRATCH"
tls=$image
echo "TLS server, FROM scratch: $(size_of "$tls") bytes"
start tls -p 127.0.0.1::8443 -v "$certs:/certs:ro" "$tls"
tls_port=$(port_of tls 8443)
expect "TLS, checked against its certificate" "hello over TLS" "$(ask --cacert "$certs/cert.pem" "https://localhost:$tls_port/")"
expect "TLS 1.3" "hello over TLS" "$(ask --tlsv1.3 --cacert "$certs/cert.pem" "https://localhost:$tls_port/")"

# The client, from another empty image, finding that server by name. It has nothing to check a certificate against unless it's given something.
docker network create "$name" >/dev/null || exit 1
docker network connect "$name" "$name-tls"
binary_size() { # an image with a program at /app
    docker create --name "$name-size" "$1" >/dev/null && docker cp "$name-size:/app" "$work/app-size" >/dev/null 2>&1
    docker rm "$name-size" >/dev/null
    wc -c <"$work/app-size"
}
image_for fetch_plain "$SCRATCH"
fetch_plain=$image
echo "http:// client, static on musl: $(binary_size "$fetch_plain") bytes"
image_for fetch_tls "$SCRATCH"
fetch_tls=$image
echo "https:// client, static on musl: $(binary_size "$fetch_tls") bytes"
image_for jwt "$SCRATCH"
jwt_image=$image
echo "a program that checks a JWT, static on musl: $(binary_size "$jwt_image") bytes"
expect "a JWT's signature, checked in an empty image" ada "$(docker run --memory 512m --cpus 2 --rm --name "$name-jwt" "$jwt_image" "$(cat tests/jwt/keys/issuer.jwks)" "$(cat tests/jwt/keys/sample.token)" 2>&1)"
in_network() { docker run --memory 512m --cpus 2 --rm --name "$name-in-network" --network "$name" "$@" 2>&1; }
image_for plain "$SCRATCH"
plain_again=$image
start plain-for-fetch --network "$name" "$plain_again"
for _ in $(seq 1 100); do
    said=$(in_network "$fetch_plain" "http://$name-plain-for-fetch:8080/")
    [ "$said" = "200 hello" ] && break
    sleep 0.1
done
expect "a client on plain HTTP, by name, in an empty image" "200 hello" "$said"
docker stop -t 30 "$name-plain-for-fetch" >/dev/null
expect "a client with TLS, by name, given the certificate to trust" "200 hello over TLS" "$(in_network -v "$certs:/certs:ro" "$fetch_tls" "https://$tls_name:8443/" /certs/cert.pem)"
case $(in_network "$fetch_tls" "https://$tls_name:8443/") in
    *"no certificates"*) pass "the system's certificates aren't in an empty image, and it says so" ;;
    *) fail "the system's certificates, in an empty image" ;;
esac
image_for fetch_tls "$SCRATCH" "COPY --from=build /etc/ssl/cert.pem /etc/ssl/cert.pem"
with_system=$image
case $(in_network "$with_system" "https://$tls_name:8443/") in
    *"certificate"*) pass "with them copied in, a server they don't include is told no, for the right reason" ;;
    *) fail "the system's certificates, copied in" ;;
esac
stop_clean tls 5

# SQLite, on a file that stays between requests.
image_for sqlite "$SCRATCH"
sqlite=$image
echo "SQLite server, FROM scratch: $(size_of "$sqlite") bytes"
start sqlite -p 127.0.0.1::8080 --tmpfs /data:uid=65534 "$sqlite"
sqlite_port=$(port_of sqlite 8080)
expect "SQLite, the first time" "visit 1" "$(ask "http://127.0.0.1:$sqlite_port/")"
expect "SQLite, the second time" "visit 2" "$(ask "http://127.0.0.1:$sqlite_port/")"
stop_clean sqlite 5

# PostgreSQL, found by name through Docker's DNS, and first with TLS being its own idea and then checked.
containers+=("$database")
docker run --memory 1g --cpus 2 -d --name "$database" --network "$name" -e POSTGRES_PASSWORD=sloppy -v "$certs:/certs:ro" --entrypoint sh postgres:17-alpine -c \
    'cp /certs/key.pem /tmp/key.pem && chown postgres /tmp/key.pem && chmod 600 /tmp/key.pem && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/certs/cert.pem -c ssl_key_file=/tmp/key.pem' >/dev/null || exit 1
ready=
for _ in $(seq 1 120); do
    if docker exec "$database" psql -U postgres -h 127.0.0.1 -Atc 'create table visits (id bigserial primary key, path text not null)' >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 0.5
done
[ -n "$ready" ] || fail "PostgreSQL never came up"
image_for postgres "$SCRATCH"
postgres=$image
echo "PostgreSQL server, FROM scratch: $(size_of "$postgres") bytes"
url=postgres://postgres:sloppy@$database:5432/postgres
start postgres --network "$name" -p 127.0.0.1::8080 -e "DATABASE_URL=$url" "$postgres"
postgres_port=$(port_of postgres 8080)
expect "PostgreSQL, by name, the first time" "visit 1" "$(ask "http://127.0.0.1:$postgres_port/")"
expect "PostgreSQL, the second time" "visit 2" "$(ask "http://127.0.0.1:$postgres_port/")"
stop_clean postgres 5
start checked --network "$name" -p 127.0.0.1::8080 -v "$certs:/certs:ro" -e "DATABASE_URL=$url?sslmode=verify-full&sslrootcert=/certs/cert.pem" "$postgres"
expect "PostgreSQL, with its certificate checked" "visit 3" "$(ask "http://127.0.0.1:$(port_of checked 8080)/")"
stop_clean checked 5
# No CA certificates in the image, so asking for the system's has to fail, which is what the docs say to copy them for.
start unchecked --network "$name" -p 127.0.0.1::8080 -e "DATABASE_URL=$url?sslmode=verify-full&sslrootcert=system" "$postgres"
unchecked=$(ask "http://127.0.0.1:$(port_of unchecked 8080)/")
case $unchecked in
    "visit "*) fail "with nothing to check a certificate against, that should have failed: $unchecked" ;;
    *) pass "there's nothing to check a certificate against unless it's copied in" ;;
esac
stop_clean unchecked 5

# The queue, as the docs promise: the job in hand gets `drain`, and goes back in line.
image_for queue "$SCRATCH"
queue=$image
echo "queue worker, FROM scratch: $(size_of "$queue") bytes"
docker volume create "$name" >/dev/null || exit 1
run_queue() {
    start "$1" --user 0 -v "$name:/data" "$queue"
    local seen=
    for _ in $(seq 1 100); do
        seen=$(docker logs "$name-$1" 2>&1)
        [ -n "$seen" ] && break
        sleep 0.1
    done
    expect "the queue runs its job, $2" "napping, attempt 0" "$seen"
    stop_clean "$1" 5
}
run_queue queue "the first time"
run_queue queue-again "again, uncharged, after being stopped"

# Time zones, which come from outside the binary.
image_for zones "$SCRATCH"
zones=$image
expect "no time zones in an empty image" "UTC
there's no time zone called \`Europe/Oslo\`" "$(docker run --memory 512m --cpus 2 --rm --name "$name-zones" "$zones" 2>&1)"
zone_line="COPY --from=build /usr/share/zoneinfo/Europe/Oslo /usr/share/zoneinfo/Europe/Oslo"
image_for zones "$SCRATCH" "$zone_line"
with_zone=$image
expect "a time zone copied in" "UTC
Oslo is at 7200" "$(docker run --memory 512m --cpus 2 --rm --name "$name-zones" "$with_zone" 2>&1)"
expect "and TZ can name it" "Europe/Oslo
Oslo is at 7200" "$(docker run --memory 512m --cpus 2 --rm --name "$name-zones" -e TZ=Europe/Oslo "$with_zone" 2>&1)"
image_for zones "$SCRATCH" "ENV TZDIR=/zones
COPY --from=build /usr/share/zoneinfo/Europe/Oslo /zones/Europe/Oslo"
elsewhere=$image
expect "TZDIR, which musl doesn't read itself" "UTC
Oslo is at 7200" "$(docker run --memory 512m --cpus 2 --rm --name "$name-zones" "$elsewhere" 2>&1)"

if [ "$suite" = --suite ]; then
    test_image=$name:test
    docker build --quiet --target test -t "$test_image" .. >/dev/null || exit 1
    images+=("$test_image")
    containers+=("$name-suite")
    # `--init` because tests look for processes to be gone, and something has to reap them. The memory is the limit ./test.sh sets itself.
    docker exec "$database" psql -U postgres -h 127.0.0.1 -qc 'create database suite' || exit 1
    docker run --cpus 4 --init --name "$name-suite" --network "$name" -e "DATABASE_URL=postgres://postgres:sloppy@$database:5432/suite" --memory 16g --memory-swap 16g --user sloppy -w /sloppy/compiler "$test_image" tests/image/suite.sh || fail "the compiler's tests on musl"
fi

if [ "$failures" -ne 0 ]; then
    echo "$failures failed"
    exit 1
fi
echo "all passed"
