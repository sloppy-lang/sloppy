#!/usr/bin/env bash
# `import std/container` on real Docker. It starts containers and removes them, and isn't part of test.sh, as nothing else there needs Docker: tests/container is what's always run.
guard_seconds=300
. "$(dirname "$0")/tests/guard.sh"
cd "$(dirname "$0")" || exit 1
test_area="containers, for real"
ulimit -c 0
if ! docker version >/dev/null 2>&1; then skip_all "test_containers: no Docker"; fi
sloppy=$PWD/build/sloppy
work=$PWD/build/real_containers
rm -rf "$work"
mkdir -p "$work"
export CONTAINER_IDS=$work/ids
: >"$CONTAINER_IDS"

is_gone() { [ -z "$(docker ps -aq --no-trunc --filter "id=$1")" ]; }
all_gone() {
    local id
    while read -r id; do is_gone "$id" || return 1; done <"$CONTAINER_IDS"
}
within() { # seconds, then a command to keep trying
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.2
    done
}

cat >"$work/works.slop" <<'EOF'
import std/container
import std/collections { Map }
import std/sql { Db }
import std/fs
import std/env

fn noted(id: string) {
  let _ = fs.append(env.get("CONTAINER_IDS") ?? "/dev/null", "${id}\n")
}

fixture database(lifetime: .Run): container.Postgres {
  if !container.available() { skip "no Docker here" }
  let pg = try container.postgres(memory: "256m", cpus: 1.0)
  defer pg.stop()
  noted(pg.container.id)
  try pg.createDatabase("made_here")
  provide pg
}

test "connects to it" {
  let pg = try use(database)
  let db = try Db.connect(pg.url(database: "made_here"))
  let answer = try db.sql { select 40 + 2 as n }
  assert answer == 42
}

test "it's the same one, with its limits" {
  let pg = try use(database)
  let done = try pg.container.exec(["cat", "/sys/fs/cgroup/memory.max"])
  assert done.stdout.trim() == "268435456"
}

test "a port" {
  let c = try container.start("postgres:17-alpine", ports: [5432], env: Map.empty<string, string>().put("POSTGRES_PASSWORD", "x"), wait: .Port(5432), memory: "256m", cpus: 0.5)
  defer c.stop()
  noted(c.id)
  assert try c.port(5432) > 0
}

test "a line in its logs" {
  let c = try container.start("postgres:17-alpine", env: Map.empty<string, string>().put("POSTGRES_PASSWORD", "x"), wait: .Log("ready to accept connections"), memory: "256m", cpus: 0.5)
  defer c.stop()
  noted(c.id)
  assert (try c.logs()).contains("ready to accept connections")
}
EOF
SLOPPY_CHECK_LEAKS=1 "$sloppy" test --sanitize "$work/works.slop" >"$work/out" 2>&1
code=$?
is "a real server, for a whole run" 0 "$code"
[ "$code" = 0 ] || cat "$work/out"
check "what was started is gone" all_gone

# `import std/s3` against a real MinIO, with none of this machine's AWS settings.
: >"$CONTAINER_IDS"
env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN -u AWS_REGION -u AWS_DEFAULT_REGION -u AWS_PROFILE \
    SLOPPY_CHECK_LEAKS=1 "$sloppy" test --sanitize tests/s3/minio.slop >"$work/out" 2>&1
code=$?
is "s3 against MinIO" 0 "$code"
[ "$code" = 0 ] || cat "$work/out"
check "and MinIO is gone" all_gone

# A golden database, set up once, and a copy of it for each test, on a server that keeps its data in memory.
cat >"$work/copies.slop" <<'EOF'
import std/container
import std/sql { Db, DbError }
import std/fs
import std/env

schema {
  create table thing (id bigint generated always as identity primary key, name text not null);
}

fixture server(lifetime: .Run): container.Postgres {
  let pg = try container.postgres(inMemory: true, memory: "512m", cpus: 1.0)
  defer pg.stop()
  let _ = fs.append(env.get("CONTAINER_IDS") ?? "/dev/null", "${pg.container.id}\n")
  provide pg
}

fixture golden(lifetime: .Run): string {
  let url = (try use(server)).url(database: "app")
  try container.freshDatabase(url)
  let db = try Db.connect(url)
  try db.migrate()
  let _ = try db.sql { insert into thing (name) values ('golden') }
  db.close()
  provide url
}

fixture database(lifetime: .Test): string {
  let url = try container.cloneDatabase(try use(golden))
  defer container.dropDatabase(url)
  provide url
}

fn names(db: Db): Result<string, DbError> {
  return Ok((try db.sql { select name from thing order by id }).join(" "))
}

test "a copy has what the golden one has, and what's added is its own" {
  let db = try Db.connect(try use(database))
  let _ = try db.sql { insert into thing (name) values ('one') }
  assert (try names(db)) == "golden one"
}

test "and so has the next, without what the last added" {
  let db = try Db.connect(try use(database))
  let _ = try db.sql { insert into thing (name) values ('two') }
  assert (try names(db)) == "golden two"
}

test "a copy that's dropped is gone, with someone connected, and dropping it again is fine" {
  let url = try container.cloneDatabase(try use(golden))
  let held = try Db.connect(url)
  assert (try names(held)) == "golden"
  container.dropDatabase(url)
  container.dropDatabase(url)
  assert Db.connect(url).isErr()
}

test "a fresh one replaces what was there" {
  let url = (try use(server)).url(database: "scratch")
  try container.freshDatabase(url)
  let db = try Db.connect(url)
  try db.migrate()
  let _ = try db.sql { insert into thing (name) values ('old') }
  try container.freshDatabase(url)
  let again = try Db.connect(url)
  try again.migrate()
  assert (try names(again)) == ""
}

test "what isn't a URL, or names no database, says so" {
  assert "${container.cloneDatabase("host=localhost dbname=app").err() ?? Error("")}".contains("isn't a URL")
  assert "${container.freshDatabase("postgres://localhost:5432/").err() ?? Error("")}".contains("names no database")
}

test "its data is in memory" {
  let pg = try use(server)
  let mounted = try pg.container.exec(["sh", "-c", "df -T /sloppy-data | tail -1"])
  assert mounted.stdout.contains("tmpfs")
  let settings = try pg.container.exec(["psql", "-U", "postgres", "-Atc", "show fsync; show data_directory"])
  assert settings.stdout.trim() == "off\n/sloppy-data"
}
EOF
: >"$CONTAINER_IDS"
SLOPPY_CHECK_LEAKS=1 "$sloppy" test --sanitize --jobs 2 "$work/copies.slop" >"$work/out" 2>&1
code=$?
is "a copy of a golden database for each test, two at a time" 0 "$code"
[ "$code" = 0 ] || cat "$work/out"
check "and its server is gone" all_gone

# What a run that was stopped left on a server that's kept, as `--watch` keeps one, goes at the next run's first copy. Another watcher's are left alone.
kept=$(docker run -d --memory 256m --cpus 1.0 -e POSTGRES_PASSWORD=sloppy -p 127.0.0.1::5432 postgres:17-alpine)
kept_port=$(docker port "$kept" 5432 | head -1 | sed 's/.*://')
# Twice, as the image starts a server to set itself up, stops it, and starts the real one.
within 60 docker exec "$kept" psql -h 127.0.0.1 -U postgres -c "select 1" >/dev/null 2>&1
docker exec "$kept" createdb -h 127.0.0.1 -U postgres app
docker exec "$kept" createdb -h 127.0.0.1 -U postgres app_copy_Zother_1_1_1
databases() { docker exec "$kept" psql -U postgres -Atc "select datname from pg_database where datname like 'app_copy_%' order by 1" | tr '\n' ' '; }
cat >"$work/left.slop" <<'EOF'
import std/container
import std/sql { Db }
import std/env

test "copies" {
  let copy = try container.cloneDatabase(env.get("GOLDEN") ?? "")
  let db = try Db.connect(copy)
  assert (try db.sql { select 40 + 2 as n }) == 42
  db.close()
  if env.get("LEAVE") == None { container.dropDatabase(copy) }
}
EOF
export GOLDEN="postgres://postgres:sloppy@127.0.0.1:$kept_port/app"
LEAVE=1 SLOPPY_TEST_BROKER="$work/sloppy-test-Awatch/s" SLOPPY_TEST_RUN=1 "$sloppy" test "$work/left.slop" >"$work/out" 2>&1
is "a run that leaves its copy" 0 "$?"
check "which is named for its watcher and its run: $(databases)" sh -c "case '$(databases)' in 'app_copy_Awatch_1_'*' app_copy_Zother_1_1_1 ') true ;; *) false ;; esac"
SLOPPY_TEST_BROKER="$work/sloppy-test-Awatch/s" SLOPPY_TEST_RUN=2 "$sloppy" test "$work/left.slop" >"$work/out" 2>&1
is "the next run" 0 "$?"
check "drops the last one's, and its own at its end, and not another watcher's: $(databases)" [ "$(databases)" = "app_copy_Zother_1_1_1 " ]
docker rm -f "$kept" >/dev/null

# It's still there while the run is, and goes with the host when the run's killed.
cat >"$work/hang.slop" <<'EOF'
import std/container
import std/collections { Map }
import std/fs
import std/env

fixture database(lifetime: .Run): container.Container {
  let c = try container.start("postgres:17-alpine", env: Map.empty<string, string>().put("POSTGRES_PASSWORD", "x"), memory: "256m", cpus: 0.5)
  defer c.stop()
  let _ = fs.append(env.get("CONTAINER_IDS") ?? "/dev/null", "${c.id}\n")
  provide c
}

test "hangs" {
  let c = try use(database)
  print(c.id)
  sleep(Duration.seconds(600))
}
EOF
: >"$CONTAINER_IDS"
started() { [ -s "$CONTAINER_IDS" ]; }
setsid env --default-signal=INT,QUIT "$sloppy" test --timeout 0 "$work/hang.slop" >"$work/out" 2>&1 &
runner=$!
if within 60 started; then
    sleep 1
    check "it's going while the test is" sh -c "! docker ps -q --no-trunc --filter id=$(head -1 "$CONTAINER_IDS") | grep -vq ."
    kill -KILL "$runner"
    wait "$runner" 2>/dev/null
    check "kill -9 of the run removes it" within 30 all_gone
else
    fail "the hanging test never got going: $(cat "$work/out")"
    kill -KILL "$runner"
    wait "$runner" 2>/dev/null
fi

# One left behind by a program that's gone goes the next time one is started.
abandoned=$(docker run -d --memory 64m --cpus 0.5 --label "sloppy.owner=$(uname -n)|999999|never" postgres:17-alpine sleep 600)
abandoned_network=sloppy-abandoned-$$
docker network create --label "sloppy.owner=$(uname -n)|999999|never" "$abandoned_network" >/dev/null
cat >"$work/next.slop" <<'EOF'
import std/container

test "starts another" {
  let c = try container.start("postgres:17-alpine", command: ["sleep", "600"], memory: "64m", cpus: 0.5)
  c.stop()
}
EOF
"$sloppy" test "$work/next.slop" >"$work/out" 2>&1
is "starting another" 0 "$?"
check "and what was left behind has gone" is_gone "$abandoned"
is_gone "$abandoned" || docker rm -f "$abandoned" >/dev/null
check "and a network left behind too" sh -c "! docker network inspect $abandoned_network >/dev/null 2>&1"
docker network rm "$abandoned_network" >/dev/null 2>&1

rm -rf "$work"
finish_tests
