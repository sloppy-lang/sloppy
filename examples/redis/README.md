# Redis

A Redis client written with only `import std/net` and `import std/binary`. It speaks RESP2.

```ts
import redis

let r = try redis.connect("127.0.0.1", 6379)
try r.set("greeting", "hello", expires: Duration.seconds(60))
print(try r.getText("greeting") ?? "gone")

let replies = try r.pipeline([["INCR", "a"], ["INCR", "b"]])
```

Values are bytes. A command without a method goes through `r.call(["OBJECT", "ENCODING", "key"])`. A `Redis` stays with the task that made it, as a `net.Connection` does, so a server wants one task that owns it and a `Channel` to that task. Lengths a server sends are checked before anything is allocated for them.

## Using it

Another project depends on it with `deps: { redis: "../redis" }` in its `sloppy.scoop`, and writes `import redis/redis`. Here the package is `redis`, so `sloppy check redis` checks it.

## Testing it

`sloppy test tests` runs its tests against a real Redis, in a container a fixture starts, and against a server that sends replies no Redis should. It needs Docker. `test.sh` runs them under ASan and UBSan with leak checks.
