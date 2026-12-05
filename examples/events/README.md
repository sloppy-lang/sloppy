# events

Events on a queue in your own PostgreSQL. Any number of consumers read each one, each at its own pace. It's a library written in Sloppy, on PgQ's design: an event is a row, a tick is a snapshot, and a consumer's batch is what's visible in one tick but not the one before. Reading claims and updates nothing, so it costs no writes and leaves no dead rows. Rows go into one of three partitions, and each is emptied with `truncate` once every consumer is past it.

It's built on `import std/queue`. An event that fails becomes a queue job, with a copy of what was published, so the queue handles its retries, dead letters and cancelling. Work that should be done once, by whichever worker gets to it, is a job too, enqueued by a handler in the batch's own transaction. [`demo/main.slop`](demo/main.slop) does both: billing and shipping each see every order, and billing asks for a receipt to be sent.

```ts
import events
import std/resilience

type OrderPlaced: Marshal = { orderId: int, cents: int }

let ORDERS = events.Queue { name: "orders" }
let PLACED: events.Event<OrderPlaced> = events.Event { queue: "orders", name: "placed" }

// On your connection, in your transaction: consumers see it only if that commits. The key makes a second publish of the same order do nothing.
fn placeOrder(db: Db, id: int, cents: int): Result<void, DbError> {
  let _ = try events.publish(db, PLACED, OrderPlaced { orderId: id, cents }, key: "order ${id}", source: "shop")
  return Ok()
}

fn bill(db: Db, delivery: events.Delivery, order: OrderPlaced): Result<void, NotPriced | DbError> { ... }
fn ship(db: Db, delivery: events.Delivery, order: OrderPlaced): Result<void, DbError> { ... }

fn billRetry(e: NotPriced | DbError): resilience.RetryPolicy { ... }

// Each consumer has a name, which is where it's got to, and reads every event on its queue.
fn work(url: string): Result<void, DbError> {
  return events.worker(() => Db.connect(url))
    .consume(events.consumer(ORDERS, "billing").on(PLACED, bill, retry: billRetry))
    .consume(events.consumer(ORDERS, "shipping", ordered: true).on(PLACED, ship))
    .run()
}
```

## Using it

A project uses it with `deps: { events: "../events" }` in its `sloppy.scoop` and `import events/events`, and calls `events.install(db)` once at start. That runs the library's own `db.migrate()`, recorded under `events`, and `queue.install`'s, so it shares a database with the program's tables. Here the package is `src/events`, so `sloppy check src/events` checks it.

`cd examples/events && DATABASE_URL=... sloppy run demo` runs the demo. It stops after three orders.

## What it guarantees

- **Fan-out:** a consumer sees every event published on its queue after it subscribed, once each, in the order they were published. A worker subscribes its consumers as it starts. `consumer.subscribe(db)` does it sooner, as a deploy's migrations might.
- **Only what's committed, and none of it missed:** an event whose transaction takes its id before a tick and commits after it is in the next batch. A tick is taken when anything has been published or committed since the last one, or when a minute has passed.
- **A batch is one transaction:** the handlers' writes and the consumer's progress commit together. If a worker dies part way, the whole batch runs again. The consumer's row is locked while it runs, so two workers with the same consumer take turns.
- **A failure is one event's, and becomes a job:** each event has a savepoint. One that fails or panics is undone alone, and handed to `import std/queue` in the same transaction as a job in `events.retryQueue()`. Its first wait is the first in the handler's `retry` policy. A policy with no retries makes it a dead job at once. `consumer.dead(db)` lists the consumer's dead jobs, and `consumer.revive(db, id)` sends one back. `events.retryWorker(...)` is the queue's worker for them, and `worker.run()` runs it beside the consumers.
- **Unordered by default:** events after a failed one carry on. A consumer made with `ordered: true` waits behind it instead, until the job succeeds, dies or is cancelled. That orders what one consumer sees, not across consumers or queues.
- **A publisher's key:** `publish(..., key:, source:, tenant:)` publishes once per key, source and tenant, and returns the same id after that. `source`, `tenant` and `correlation` reach each handler in its `Delivery`. A duplicate still uses up an id from the sequence.
- **Many at once:** `publishAll(db, [PLACED.event(order, key: k), PAID.event(payment)])` publishes a list of any kinds in one statement, and returns each one's event id in order.
- **No dead rows:** partitions take turns, an hour each by default. A partition is truncated once every consumer is past everything that could be in it. The truncate waits at most a second for readers, and is tried again next round if that isn't enough.

## What it doesn't do

- **Handlers mustn't call out:** a batch's transaction is open while they run. Make anything slow or remote a job, enqueued in that transaction.
- **One worker at a time per consumer.** For parallel work, use jobs or more consumers.
- **A lagging consumer holds every partition:** all queues share the partitions, so one subscribed consumer that never runs stops them all being emptied. `consumer.unsubscribe(db)` forgets one that's gone.
- **A batch is held in memory:** a consumer that's far behind catches up a tick at a time.
- **A process that crashes in a handler,** rather than panics, rolls its batch back, and the next worker gets the same event again. Nothing counts that yet.
- **Latency is the tick and the poll,** a second each by default. There's no `LISTEN` yet.
- **Keys are kept for good:** nothing prunes `events_key` yet.

## Tests

`./test.sh` runs [`tests/main.slop`](tests/main.slop) and the demo under ASan and UBSan, each on its own database. It uses the server `DATABASE_URL` names, or a throwaway one in Docker. Each test runs on a copy of a database set up once, two at a time. `compiler/test_sql.sh` runs it too.
