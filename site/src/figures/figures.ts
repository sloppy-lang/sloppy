// Each figure's words and size: `title` names it, `says` is what it shows in words, for a screen reader, and `caption` goes under it. A
// drawing is `<id>.astro` beside this, drawn on a `width` by `height` grid, which is also its size on the page.

export type Figure = { width: number; height: number; title: string; says: string; caption: string };

export const figures: Record<string, Figure> = {
  "rule-build-or-run": {
    width: 680,
    height: 214,
    title: "When a rule is asked",
    says:
      "Two lanes. As the program is built, the compiler asks the rule of Age(41), which holds, so it's an Age, and of Age(200), which breaks it, so the program doesn't compile. As it runs, the program asks the rule of Age(n) and gets a Result<Age, Refusal>: Ok with an Age, or an Err with the Refusal that says why not.",
    caption: "A rule is asked when the program is built if the value is written out, and when it runs if it isn't.",
  },
  "scope-and-cancel": {
    width: 680,
    height: 256,
    title: "A scope cancelled early",
    says:
      "A timeline of cancel.slop with four lanes: main, quick, slow and slower. quick's send wakes main from found.recv(), main calls s.cancel(), and slow and slower stop in their sleep at once and run their defers. The scope's end waits until both have ended, and only then does main print after the scope.",
    caption: "Cancelling a scope stops each task at the next place it waits, and the scope ends once they all have.",
  },
  "parallel-map-cores": {
    width: 700,
    height: 376,
    title: "parallelMap across threads",
    says:
      "The task that calls xs.parallelMap(f) hands the items to three worker threads and is parked, while other tasks on its thread keep running. Each worker runs f on the next item as it's free, and each result goes back in its place, which wakes the caller. What can't change, an Atom, a Channel, a Cancel or a Pool can cross to the workers; a MutList, a Db or a Task can't, and a cancel stops at the thread's edge.",
    caption: "`parallelMap` shares the items out to a thread per core while the task that asked waits, and its other tasks go on.",
  },
  "fixture-lifetimes": {
    width: 700,
    height: 260,
    title: "Fixtures for the run and for each test",
    says:
      "Two processes. golden runs in a process of its own: it's set up when the first test asks for it, and ended when the run is over. Each of the three tests, in turn, gets a fresh db, which asks golden with use(golden), gets back a path rather than a Db, and copies the file; the copy is deleted when the test ends.",
    caption: "A run fixture is made once in its own process and hands out plain data; a test fixture is made and ended around each test that asks.",
  },
  "import-paths": {
    width: 680,
    height: 280,
    title: "Where an import looks",
    says:
      "An import's path goes one of three ways. One that starts with std/ is a standard library, as import std/time. One whose first part is a name in deps is that project's package, if its exports lists it, and a git dependency is read from vendor/, as import shelving/shelf. Anything else is a package of this project, in src/ or where source: says, as import catalog.",
    caption: "Where an import looks depends on how its path starts.",
  },
  "gooey-frame": {
    width: 700,
    height: 228,
    title: "The frames after a click",
    says:
      "Two lanes: what's on screen, and Gooey. Gooey is asleep until a click. In frame N the view runs, Button sees the click and count goes up by one, and nothing is drawn. Frame N+1 follows at once: the view runs again, the new count is laid out, only what changed is drawn, and the screen goes from Clicked 0 times to Clicked 1 times. Then Gooey sleeps.",
    caption: "Every frame runs the whole view; the frame after a click is the one that shows it.",
  },
  "query-types-at-build": {
    width: 700,
    height: 290,
    title: "A query's types, from build to run",
    says:
      "Three lanes: the compiler, the program and the database. The compiler, with no database, runs the migrations in its own SQLite or a PostgreSQL 17 catalog, column lines add types, and each db.sql becomes a function whose parameters and Result type come from the tables. Only when the program runs does it meet the database: db.migrate() applies what sloppy_migrations says is missing, and the query's function sends the SQL and its parameters and gets back typed rows.",
    caption: "A query is checked against the schema when the program is built, and only runs against a database when the program does.",
  },
  "moment-zone-columns": {
    width: 700,
    height: 228,
    title: "Time types and their columns",
    says:
      "A ZonedDateTime gives its Instant with .instant, and an Instant becomes one with toZonedDateTime(zone); a PlainDateTime does too, as a Result. An Instant is kept in one column: text in UTC on SQLite, such as 2026-11-03T08:00:00.000000Z, or timestamptz on PostgreSQL. A ZonedDateTime is two columns, the moment in leave_at and the zone in leave_zone, by name or by key. A PlainDateTime is a timestamp on PostgreSQL, with no zone.",
    caption: "A moment is stored on its own; the zone it was meant in is a second column.",
  },
  "pool-transaction-stream": {
    width: 700,
    height: 314,
    title: "A connection lent by a pool",
    says:
      "A task and a connection. pool.use lends the connection while its function runs. Inside, db.transaction puts it in a transaction, a nested one is a savepoint, and .stream() holds it, so another query fails with SL003 until the stream is read or closed. When use ends, a stream left open is closed, a transaction undone, and the connection is idle again, until idleTimeout or maxLifetime closes it; a stream kept past use fails with SL003 when it's read.",
    caption: "A connection is lent for the length of `use`, and nothing open in it outlives that.",
  },
  "request-path": {
    width: 700,
    height: 336,
    title: "A request's way to its handler",
    says:
      "A request goes through checks in order, each of which can refuse it: reading the head and body (431, 413 or 408), finding the route by path and method (404, or 405 with Allow), the cross-site check for methods other than GET, HEAD and OPTIONS (403), the guards in order (an Err, such as a 401), and reading Path, Query and Body (400 with every problem). Then the handler runs, and Ok is a 200, 201 or 204, an HttpError its own status, and any other Err or a panic a 500, with CORS headers added last.",
    caption: "A handler only runs once the route, its guards and its typed input have all said yes.",
  },
  "record-view-change": {
    width: 700,
    height: 324,
    title: "A record, its view and its change",
    says:
      "The User record in the middle, with its fields, its label method and its rule. Out: UserCard copies id and calls label, so UserCard.from(user) sends {\"id\":1,\"shown\":\"Ada\"}, and email is never sent. In: JSON Merge Patch such as {\"nickname\":\"Countess\"} is read as UpdateUser, which may set name, nickname and age; email is refused. patch.applyTo(user) makes a Result<User>, and {\"age\": -1} is an Err from the rule.",
    caption: "A view is what leaves a record and a change is what may come back to it; the record stays the one source.",
  },
  "streamed-answers": {
    width: 700,
    height: 420,
    title: "When a streamed answer commits",
    says:
      "Three lanes, each with the moment its status goes out. A .jsonArray holds items up to 64 KiB or a second, then sends 200 and the rest in chunks. An .eventStream sends nothing until its first send or comment, then 200 and the events, and the client going cancels the handler. A .webSocket is an ordinary GET until its first send or recv, then 101 and messages both ways. Before that moment an Err gets its usual answer; after it, an Err leaves an incomplete array, ends the stream, or closes the socket with 1011, and a line goes to stderr.",
    caption: "Until a streamed answer has sent its first part it can still fail like any other request; after that the status has gone.",
  },
  "job-life": {
    width: 700,
    height: 368,
    title: "The states of a job",
    says:
      "enqueue, in the caller's transaction, makes a pending row. A due job is claimed and is running, with a heartbeat every 30 s and a lease of 5 minutes. Ok makes it done, in the handler's transaction. An Err with retries left, or a lease that ran out, makes it pending again at a later run_at; with none left it's dead, which queue.dead lists and queue.retry puts back to pending. queue.cancel makes it cancelled, and queue.purge deletes done and cancelled rows.",
    caption: "A job is a row that moves from waiting to running to done, back to waiting when it fails, and to dead when it's out of retries.",
  },
};
