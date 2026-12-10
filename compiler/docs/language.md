# Sloppy on one page

Sloppy compiles to C through this one binary. It needs `clang`, or `SLOPPY_CC=gcc`, and no runtime. SQLite, PostgreSQL, TLS and Gooey also need `pkg-config` and their development packages. `sloppy doc` lists what's there to use, and `sloppy doc NAME` shows any of it with its signature and comment. `sloppy help run` lists a command's flags.

```sh
sloppy check app.slop     # everything but running the C compiler: the fastest way to find out
sloppy run app.slop a b   # compile and run, with arguments
sloppy test app.slop      # its `test` blocks
sloppy run --watch app.slop   # again on each change, like `test --watch`: a server keeps its port, and clients only wait
sloppy fmt app.slop       # the one style. `sloppy lint app.slop` flags what checks but likely wasn't meant
```

A directory is a package: all its `.slop` files, sharing what they declare.

- A project is marked by a `sloppy.scoop` at its top, which can be empty. `import` paths start in its `src` directory, or the one `source: "lib"` names (`source: "."` for the top itself). The program's `main` goes in `src` itself and each package in a directory under it, and `sloppy run .` at the top runs it.
- `deps: { editor: "../editor" }` in it names another project, and `import editor/highlight` is one of its packages. That project must set `name: "editor"` and `exports: ["highlight"]` in its own `sloppy.scoop`, and exports nothing until it does.
- One in a git repository is `editor: { git: "https://example.org/someone/editor", rev: "<a whole commit SHA>" }`. `sloppy install` copies it into `vendor/`, and a build reads only that.

```slop
import std/time { PlainDate }

type UserId(int) // a type of one value: `UserId(1)` makes one and `id.value` gets it back, or only `id.n` after `type UserId(n: int)`. `alias Owner = UserId` is another name
type User = { id: UserId, name: string, nickname: string? }
type Order =
  | Draft { user: UserId }
  | Paid { user: UserId, cents: int }
  | Cancelled

fn User.shown(self): string {
  return self.nickname ?? self.name
}

fn cents(order: Order): int {
  return match order {
    Order.Paid { cents, user: _ } => cents
    _ => 0
  }
}

fn parseAge(text: string): Result<int> {
  let age = text.toInt() else { return Err(Error("`${text}` isn't a number")) }
  if age < 0 { return Err(Error("too young")) }
  return Ok(age)
}

test "ages" {
  assert parseAge("41") == Ok(41)
  assert parseAge("x").isErr()
}

fn main(args: List<string>): Result<void> {
  let user = User { id: UserId(1), name: "Ada", nickname: None }
  let age = try parseAge(args.first() ?? "41")
  let day = try PlainDate.parse("2026-11-03")
  print("${user.shown()} is ${age} on ${day}")
  print("${cents(Order.Paid { user: user.id, cents: 250 })}")
  return Ok()
}
```

## Not in Sloppy, and what to write

The compiler reports these too, where they're written.

| You might write | Write |
|---|---|
| `null`, `nil`, `undefined`, `T??` | `None`, in a type written `T?`, and `Option<T?>` for one inside another |
| `throw`, `try { } catch` | `return Err(Error("why"))`, then `try f()` or `match` |
| `f()?`, `else \|e\| { }` | `try f()`, `else e { }` |
| `a ? b : c` | `if a { b } else { c }` |
| `s.length()`, `s.len()`, `xs.size()` | `s.length`, a field of strings, lists, maps, sets, `Bytes` and ranges |
| `a + b` on strings, `print(n)` | `"${a}${b}"`, `print("${n}")`. `print` takes a `string` |
| `async`, `await` | Nothing: any function can block without holding up other tasks |
| `go f()`, `spawn(f)` | `scope s { s.spawn(() => f()) }` |
| `class`, `struct`, `impl` | `type T = { a: int }`, and `fn T.method(self) { ... }` after it |
| `type Id = int`, `id.0`, `pair.0` | `type Id(int)` for a type of its own, read with `id.value`, or `alias Id = int` for another name for `int`. A tuple's part is `pair[0]`, with the number written out |
| `enum` | `type C = \| Red \| Blue`, written `C.Red`, or `.Red` where the type is known, such as after an earlier arm or item wrote `C.Red`. An enum with values is `type Level(rank: int, label: string) = \| Debug(10, "debug") \| Warn(30, "warn")`, read as `level.rank`, and `inline for v in variantsOf<Level>()` has `v.rank` and `v.value` |
| `new T(...)`, `T(a: 1)` | `T { a: 1 }`, with every field that has no default, as in `type T = { a: int, b: int = 2 }` |
| `x++`, `===` | `x += 1`, `==`, which compares by value |
| `for (;;)`, `for (let i = 0; i < n; i++)` | `while true { }`, `for i in 0..n { }`, which stops before `n`. `0..=n` includes it |
| `for x of xs` | `for x in xs`, or `for i, x in xs` with its position |
| `fn f() -> int`, `const X = 1` | `fn f(): int`, `let X = 1` |
| `{ "a": 1 }`, `{ a: 1 }` | `Map.empty().put("a", 1)`, `T { a: 1 }` |
| `import { x } from "y"`, `use y` | `import y { x }`, `import y` |
| `xs.push(1)` on a `List` | `xs = xs.add(1)`, or a `MutList`, whose `push` changes it in place |
| `fn(x) { return x }`, `\|x\| x` | `(x) => x`, `(x) => { return x }`, or `x => x` |
| a last expression that returns | `return`. Only closures and `match` arms return their last value |

## Which to use

| To | Write |
|---|---|
| Fail on purpose | `value.expect("why")`, or `panic("why")` |
| Use a default | `optional ?? other`, or `result ?? other`. `a ?? 0 == 0` is `(a ?? 0) == 0` |
| Give up early on an empty value | `let x = optional else { return ... }`, which works on a `Result` too. `else e { }` gets its error. `if let x = result` and `while let` bind its `Ok` |
| Pass an error on, or handle only a failure | `try f()`, with `.context("what was being done")` first if someone will read it, or `if let Err(e) = f() { ... }` |
| Name a constructor | `T.parse` when it can fail, returning a `Result`, and `T.new` when it can't |
| Look something up | `has` for keyed things (`Set`, `Map`, from `import std/collections`), `contains` for what's scanned (`List`, `string`) |
| Change something | In place: `MutList`, `MutMap`, `MutSet`, `MutBytes`, or a `mutable type` with `var` fields. A changed copy of a record: `value with { field: new }`. What a client may change or see is under Views and changes |
| Give a type a rule | `type Age(years: int) where self >= 0`. The rest is under Types with rules |
| Log something, or read a program's settings | Settings: `import std/config`, then `try config.load<App>("config/app.scoop", env: "SHOP")`. An existing file is also read at compile time, so a wrong key doesn't compile. `config.loadFrom` takes a path that isn't written out. Logs: `import std/log`, `let logger = log.Logger("orders")`, `logger.info("placed ${order.id}")`, and `SLOPPY_LOG=info,orders=debug` from outside. |
| Ask another server something, or describe yours | `import std/fetch`, `import std/http` and `import std/openapi`: see Servers and clients |
| Keep a secret out of output | `format.Redacted.new(x)` shows as `***`, and `.reveal()` returns the value. `import std/crypto` has password hashing, as `crypto.hashPassword(p)`, one-time codes, signatures, encryption and random bytes, and `uuid.Uuid.v7()` is a new ID |
| Hold something for a task | A top-level `let SPAN: tasks.TaskLocal<Span> = tasks.TaskLocal { name: "span" }`, then `SPAN.holding(span, () => ...)` and `SPAN.get()`, inherited by what it spawns |
| Point back without keeping alive | `tasks.Weak.new(node)`: `w.get()` is `None` once no other reference holds it. A cycle through something `mutable` is collected while the program waits, and `SLOPPY_CHECK_LEAKS=1` names any left at the end |
| Have C close what it returned | In `extern`, `type Conn drops conn_close` calls it at the last reference, or earlier, once |
| Call C with pointers, buffers or structs | In `extern`: `let (status, w) = f(x)`: `w: out cint`. `data: pointer Bytes, size: csize = lengthOf data` lends bytes, `pointer MutBytes` from `MutBytes.zeroed(n)`, in struct fields too. `type P = struct {x: f32, ..}` keeps C's rest. `type Off = int "off_t"`. `extern "x.h" checked` checks it. `link "x.h" defines ["X"]` compiles it |

## Types with rules

`type Age(years: int) where self >= 0` is a type with a rule.

- `Age(3)` is written out, so it's checked at compile time, an invalid one doesn't compile, and it's an `Age`.
- `Age(n)` is checked at runtime, and is a `Result<Age, Refusal>`: `try Age(n)`, `Age(n).context("doing what")` for an `Error`, or `Age(n).expect("why")`.
- `Span { from: 1, to: n }` is the same; only what the rule reads has to be written out.
- A `with` checks again if it changes a field the rule reads.
- In the rule, `self` is the value it holds (`age.years` elsewhere), so a string's rule is `where self.contains("@")`. A record's is `where self.to >= self.from`.
- `where self >= 1 else "at least one seat"` is the `Refusal`'s message, which `json`, `cli`, `config` and servers show; without it, "this value isn't valid". A rule can call a function returning `string?`.
- `fn listen(comptime port: Port)` takes only what's written out, as `listen("8080")`, where the literal is a `Port`.
- `regex.of("[a-z]+")` is one, where `regex.compile(text)` returns a `Result`.

## Views and changes

- What a client may change: `type UpdateUser = changes User { name, nickname }` has a `FieldChange<T>` per field, `Keep` unless set as `.Set(x)`.
- `patch.applyTo(user)` gives the changed `User` or what's wrong, never panicking.
- A change is encoded as JSON Merge Patch, and `update users set ${patch} where ...` sends only what it sets.
- `type UserCard = view User { id, shown = label }` lists fields and methods taking only `self`; `UserCard.from(user)` makes one.
- One of a generic record declares its parameters: `type BoxOut<T> = view Box<T> { value }`.
- `body into User { id: 7, .. }` is `User`'s literal with `body`'s fields copied: each is copied or read; `..` takes defaults.

## Servers and clients

- `import std/fetch`, then `fetch.client().get(url)`, with `tls: fetch.systemCerts()` for `https://`. A status isn't a failure.
- To try again with jitter: `import std/resilience`, then `resilience.retry(resilience.backoff(Duration.millis(200), retries: 4), () => ...)`, which has a circuit breaker, a bulkhead and rate limiters too.
- For an API with another naming convention: `let github = json.format(casing: .SnakeCase)`, used as `github.decode<User>(text)`, `github.encode(value)` and `http.api(format: github)`, with `unionTag: "kind"` there for its unions.
- A token's signature is `import std/jwt`, sessions behind a cookie `import std/session`, and logging in through OpenID Connect `import std/oidc`.
- Mail: `import std/mail`, then `mail.client(host, security: .StartTls(mail.systemCerts())).send(message)`.
- OpenAPI: `http.api(collect: openapi.collector())`, then `openapi.document(api, title: "Shop", version: "1.0.0")`.
- A WebSocket is `.webSocket(path, (req, socket) => ...)` on a server and `client.webSocket(url) { socket => ... }` on a client.
- A server rejects a write from another site's page unless `.cors(["https://app.example.com"], credentials: true)` lists it, or `.crossOrigin(.Allow)` came first.
- `import std/html`: `html.fragment("<li>${name}</li>")` is an escaped `html.Html`, which goes into a page or another fragment as it is, and which a handler can return.

## What's different from what you'd assume

- **`return` is explicit.** `fn f(): int { 1 }` is an error. A closure and a `match` arm return their last value. `return` leaves the nearest `fn` or `=>`, so it can't go straight in `Box(gap: 8) { ... }`: write `Box(gap: 8, children: () => { ... })`. A trailing block is passed as the last parameter that's a function.
- **An unused value or name is an error.** Write `let _ = f()` to drop a value on purpose, and `_` for a name that's never read: `_x` is a name like any other. `xs.add(1)` alone is an error: it returns a new list. An unused import, function or type checks; `lint` reports it.
- **`T` and `T?` are different types.** A `T` is wrapped where a `T?` is expected, but a `T?` must be opened with `??`, `?.`, `if let`, `let ... else` or `match`. `"${optional}"` is an error too. `debug(x)` is anything as text, as in `Some("bob")`. `return 1` and `return None` make an `int?`, and so do two such branches. A `var`'s type covers everything assigned to it: `var s = Shape.Dot` and a later `s = .Circle(1.0)` make it a `Shape`.
- **`Result<T>` is `Result<T, Error>`.** `Error("why")` creates one and `e.message` reads it. `Ok()` holds nothing. `main` can return a `Result`: an `Err` prints the error and exits with 1.
- **No implicit conversions.** `float(n)` and `int(x)` convert only numbers, and panic if it doesn't fit. A whole number written where a float goes is that float: `x * 2`. `text.toInt()` is an `int?`; it and `n.toString()` take `radix:`.
- **Strings are bytes.** `.length`, `.slice` and `.indexOf` count bytes, and `.chars()` gets characters. A `Char` is `'a'`, and a `string` is always valid UTF-8. One in backquotes is raw, and keeps `\d` and `${` as written. `s[0]` is an error. Compared with a byte, `'+'` is a byte: `b == '+'`.
- **`match` is exhaustive** and an expression. `_ =>` is the rest, and an arm can be a bare `return`, `break` or `continue`.
  - A variant is `.Paid` or `Order.Paid`, and only `Some`, `None`, `Ok` and `Err` are bare. A pattern with fields names each, or ends with `..`: `.Refunded { cents, .. }`.
  - In a pattern, a lowercase name binds a new variable, and an uppercase constant compares with `==`. `'a'..='z'` and `1..=5` include both ends.
  - `s: Status =>` matches a value that's a `Status`, and covers the union members that are.
  - On a generic `T`, `n: int =>` checks which type `T` is, and needs a `_ =>` for the rest.
  - In a function, `match type T { int => ... }` branches on the type itself. An arm can be a type, `List` for any list, an interface or a bound such as `Arithmetic`, `has toWire`, `record`, `union` (`A | B` too), `interface` (any) or `_`. The first arm matching `T` is the body, with `T` as that type, or the call is an error.
- **A parameter with a default is passed by name,** as in `box("ok", width: 4)`. So is a literal `true` or `false`, as in `fetchMore(tab, all: true)`, unless it's the only parameter. A default that means "not given" is `T? = None`, never a `-1` someone could pass. Type arguments can be named too: `f<Body = NewUser>(...)` leaves the rest to inference, then to defaults (`fn f<Body = void>`).
- **`for` needs no parentheses and `if` needs braces.** A line break ends a statement, so `;` is only for two on one line. Inside `( )` and `[ ]` a line break never ends an expression, so `(a` and `+ b)` on the next line is one sum. A line there that starts with `(` or `[` is still a list's next item, not a call or an index. Outside them `a + b` can't break before `+`, but a chain can go on with `.` and a lowercase name on the next line (`.Done` or `.{ ... }` there is a value of its own), and `&&`, `||` and `??` can start one. Nothing can follow a `return` in its block, so its value goes on its line.
- **Overflow panics,** and so do dividing by zero and `xs[i]` out of range. `x = x +% 1` wraps, and `xs.get(i)` is a `T?`.
- **A plain `fn` can't capture anything mutable,** and `s.spawn` and HTTP handlers take a plain `fn`. Copy what it needs into a `let` of immutable data, pass values through a `Channel`, or share a value in an `Atom`: `let seen = tasks.Atom.new(0)`, `seen.update(n => n + 1)`, `seen.get()`. The function passed to `update` can't wait, and a process's threads and workers share one `Atom`. `mutable` on a `type`, `fn` or `interface` means it can hold changing state, so it stays on its task.
- **Everything is private to its package** unless it's declared `pub`. A `pub` function that returns a value declares its return type; anything else may omit it.
  - `opaque type Error(pub message: string)`: only `pub` lets other packages read what it holds, as for an `opaque` record's field.
- **`import` names the package,** and what's in it is qualified, as in `time.Instant`, unless the import lists it: `import std/time { Instant }`, or `import std/time.*` for all of it. Without `std/`, it's the project's package or a dependency's. A package is called by the last part of its path, `shelf` for `shelving/shelf`, and a nested one, a standard library's or a project's, isn't part of the one above it. Two imports one file would call by one name are an error at the second: `as` gives one another.
- **A type conforms to an interface only if it declares it:** `type Square: Shape = { side: float }`. Only having the methods is an error where it's used as one, but `compare` makes a type `Ord`, and `toString` `Shown`. A `pub` type's methods for public interfaces are `pub`.
  - A type that can't, as `int` or a library's, is listed by the interface's package: `interface Priced for int, string { ... }`.
  - A method with a body, `fn m(self): T {...}`, is a default for types that don't write it, seeing `self` only through the interface.
  - A type of one value that declares one gets each method it doesn't write from what it holds: `type Email(string): Shown` has the `string`'s `toString`. What it holds has to conform too, or have the methods if it can't declare it. A parameter or return of the type itself is unwrapped and wrapped: `type Quantity(int): Arithmetic` has `qty * 2`.
- **There's no reflection, inheritance or exceptions.** A panic ends the program, or only what's inside `tasks.catchPanic`.
- **A `StringTemplate` argument isn't evaluated first.** As with `&&`, `logger.debug("${expensive()}")` doesn't call `expensive()` if debug is off. `try` can't go in one. A `StringTemplate` can't be kept: call `.text()` or `.render()`, or pass it straight on.
- **Smaller things that are there:**
  - `x is .Paid` checks which variant something is, without binding anything.
  - `.{ a: 1 }` is a record typed by where it goes, as in `within: .{ role: .Row, name: "6" }`.
  - `if let a = x, a > 0 { }` takes several clauses, separated by commas, and so does `while`.
  - A bare `{ ... }` is an expression that evaluates to its last value.
  - `defer f()` runs when its block ends, however it ends, and the last one written runs first.
  - `import std/time as t` renames a package, a top-level `pub let shop = openapi.client("shop.json")` is a package generated at compile time, as is any `let` assigned a `build.PackageSource`, and `let Tally.START = 0` puts a constant on a type.
  - `(x: int): int => x` gives a closure's return type, and `Page<Job> { items: [] }` a literal's type arguments.
  - After `?.`, a field, a method and an index all evaluate to `None` on an empty value: `user?.tags[0]`.
  - A top-level `let` can call a function. If anything uses it, it runs once before `main`, after the ones it needs, and it holds only immutable data.
  - A type parameter `T` has `==` and `"${t}"` and nothing else unless it's bound by interfaces joined with `+`, as in `T: Ord + Shown`.
  - `fn largest<T: Ord>(a: T, b: T)` can use `<`, `T: Arithmetic` gives arithmetic and `0`, and `T: Shown` gives that interface's methods.
  - Whatever conforms to an interface can be held as one, a number too: `let xs: List<Shown> = [cat, 5]` boxes the `5`. Its values compare by identity: `xs.contains(5)` is false.

## On the wire

- A type can be encoded without declaring anything: `json.encode(order)` and `json.decode<Order>(text)` work for any record, union or type of one value whose fields can be.
- One holding a function, an `Atom`, a channel, a `mutable type` or an interface's value is an error where it's encoded or decoded, naming the path to the field. A value held as an `interface Sent: Marshal`, whose types must say `Marshal`, is encoded as what it holds, and can't be decoded.
- A view listing all its source's fields is decoded into it, one ending with `..` as itself, any other only encoded.
- An `opaque type`, or one with its own `marshal`, declares its encoded form, as in `Marshal<string>`.

## Reading types at compile time

- `inline for x in f(p)` loops over a value at compile time: it's unrolled for each call that writes out `p`, a `comptime` parameter. What it loops over can't name `self` or a local.
- In a function, `inline for i, f in fieldsOf<T>() { ... }` copies its block for each field of a record: `f.name` is a string, `f.get(x)` reads the field, `f` is its `FieldPath` and `i` its position.
- A path into an encoded value is `@Order.lines[i].quantity`, or `@.lines[i].quantity` where its type is expected, then methods, as `.under(...)`. It's checked for each type it's called with, and constant if each step is a field or `[2]`.
- `inline for v in variantsOf<U>()` does the same for each variant of a union: `v.of(x)` is `x` as that variant, or `None`. A variant's fields are `fieldsOf<V>()` in a function that takes one. Over `A | B`, each member is a variant, `v.name` its type's name, in order of those names.
- `inline for a in typeArgsOf<T>()` copies for each type argument, `a.Type`; `typeArgsOf<T, I>()` is what `T` gives interface `I`; `unionOf<T>()` is a variant's union. Fields also have `doc`, `defaultIsLiteral`, `readOnly`; variants `doc`, `isMember`. `shape.of<T>(types)` describes a type.
- A variant passed to a function with a `match type` or a `variantsOf` is its union there, through any generics: `kind(Shape.Dot)` and `wrap(Shape.Dot)` inspect a `Shape`. Only one whose type was inferred, as `let d = Shape.Dot`, is widened. One matched out (`v.of(x)`, a `match` arm, `if let`, `is`) or written as a type (`kind<Shape.Dot>()`, `Box<Shape.Dot>`, `x: Shape.Dot`) stays the variant.
- `T { inline for f in fieldsOf<T>() { f: value } }` creates a `T` one field at a time, with `f.Type` the field's type, and `let parts = (inline for f in fieldsOf<T>() { value })` keeps a value for each, read as `parts[i]` in a later `inline for i, f`. It's a `Result`, and a `var parts` takes `parts[i] = x`.

## Tests

- `test` declarations are left out of a program: `test pub fn`, `test type` and `test let` are only for tests and other `test` declarations, in that package or one that imports it.
- A failed `assert` shows each part's value. One in a `for` says which item failed and goes on to the next.
- `cases { ... }`, first in a test, is that loop as a table: the first row names the columns, each row under it is a case, cells split by `|`, and the rest of the test runs once per case. A column's type comes from its cells, as a list's does (`41` and `None` make an `int?`), or from its header, as in `want: int?`.
- `test "slow" (timeout: "30s") { ... }`, or `timeout: Duration.seconds(30)`, fails if it takes longer; later tests still run.
- `skip "why"` ends a test as neither passed nor failed.
- A ` ```slop ` fence in a comment is a test of that file, named after what the comment is on, and a mistake in it is reported at its line. An indented sample isn't read.
- After `import std/test`, `test.snapshot("name", text)` compares `text` with `snapshots/SOURCE/name.txt` beside the test. `sloppy test --update` rewrites the ones that differ.
- With `import std/gherkin`, `step "I add {n} of {sku}" (cart: Cart, n: int, sku: string) { ... }` is what a line of a `.feature` file beside it runs. Each line is bound to one step when the file is checked, and each scenario is a test.
- `sloppy test --bench` times `bench() { work }`.
- `fixture db(): Db { let it = try open(); defer it.close(); provide it }` is what a test gets with `let db = try use(db)`: one per test that asks, ended after it.
- `fixture db(lifetime: .Run): Db` is one for the whole run, in its own process, so what it provides must be `Marshal`.
- `sim test "name" { }` runs on 100 seeds, on a clock that moves only when no task can run, tasks ordered by the seed. Waits are free, failures give the seed, and `http`, `fetch` and `net` use the test's own network.
- In one, `test.any<T>()` is a value the seed picks, which a failure shrinks to the smallest still failing. `test pub fn T.any(c: test.Choices): T` defines how a `T` is generated.

## Tasks

```slop
fn main() {
  let results: Channel<int> = Channel.bounded(10)
  scope s {
    for n in 1..4 {
      s.spawn(() => results.send(n * n))
    }
    var sum = 0
    for _ in 1..4 {
      sum += results.recv() ?? 0
    }
    print("${sum}")
  }
}
```

- A scope waits for its tasks at its end, and leaving it early cancels them. `s.onEnd(f)` runs `f` before that wait, however the body is left, so `fn connect(s: Scope): Client` can close what it started.
- A task yields when it waits on a channel, a socket, `sleep`, `stdin`, a database, or `fs` and C functions declared `blocking fn`, which run on a thread pool. So only a loop that never waits holds up the rest, and after a second stderr says which task (`SLOPPY_WATCHDOG_MS`).
- `ch.recvWithin(Duration.millis(50))` and `resilience.withTimeout(Duration.seconds(5), f)` time out: everything that waits takes a `Duration`.
- `Task.all([() => a(), () => b()])` runs functions concurrently, returning every result, or the first `Err`, which cancels the rest.
- `tasks.Cancel.new()` stops one piece of work from anywhere with `c.run(() => ...)` and `c.cancel()`, without ending its task.
- `program.waitForStop()` lets a program handle SIGTERM and run its `defer`s. A server handles it itself: it waits its `stopDelay`, lets requests in progress finish, and returns from `listen`.
- `xs.parallelMap(x => work(x))` computes each item on other cores, for work that keeps a core busy. `let t = s.parallel(() => work())` starts one there, and `t.wait()` returns its result. Only immutable values and what's made to be shared, as an `Atom` or a `Channel`, can go there. Another core can come in between a `get` and a `set`, so use `update`.

## SQL

```slop
import std/sql { Db, DbError }

schema sqlite {
  create table users (id integer primary key, name text not null);
}

fn names(db: Db, least: int): Result<List<string>, DbError> {
  let rows = try db.sql {
    select id, name from users where id >= ${least}
  }
  return Ok(rows.map(row => row.name))
}

fn main(): Result<void, DbError> {
  let db = try Db.open(":memory:")
  try db.migrate()
  try db.sql { insert into users (name) values ('Ada') }
  print((try names(db, 1)).join(", "))
  return Ok()
}
```

- Queries are checked against the `schema` at compile time, and a row's type comes from it.
- A query that can match many rows returns a list. One on the primary key or a `unique` column, or with `limit 1`, returns one row or `None`, and an aggregate with no `group by` returns the value. A row of one column is that column's value.
- `column users.id: UserId`, after the `schema`, reads and writes a column as a type of one value.
- `db.sql<User> { ... }` reads each row into a record of the program's, by field name, and an `int4` column goes into an `int` field.
- Parameters are only `${value}`: nothing to quote.
- Many rows are one statement: `insert into items (sku, qty) values ${items}` takes records, matched by field name, or tuples, as in `${skus.map(s => (s, 0))}`. `in (${skus})` takes a list's values. `with r(sku, qty) as (values ${changes})` makes a list of rows a table, for an update or a join, and where its columns are used determines their types.
- Postgres is `schema { ... }` with `Db.connect(url)`, and `sloppy doc sql` shows both.
- `Db`, `Pool`, `DbError` and the rest come from `import std/sql`, which a `schema` and a query don't need. `Db` is one type per engine, so a library takes yours.
- `schema Orders "db/orders"` names a separate database, on either engine. `Orders.connect(url)` returns an `Orders`, a query on one is checked against that schema, and an `Orders` is a `Db` to anything that takes one. With `pub schema Orders`, a package that imports it can query one too.
- `db.migrate()` applies the migrations of the package that calls it, on either engine, and records them by package in `sloppy_migrations`.
- JSON a query builds is typed: `coalesce(json_agg(json_build_object('title', p.title)), '[]') as posts` is a `List<{ title: string }>`, and `::text` keeps it as text. `column posts.meta: Meta` reads a JSON column as a `Marshal` type, and a row that doesn't fit fails the query.
- `sloppy sql pull` prints a database's schema as SQL, and `sloppy sql verify` how it differs from its `schema`.
- A `Db` closes once the last reference to it is dropped, which rolls back any transaction it left open, so `db.close()` only closes it sooner.
- `db.transaction(() => { ... })` commits on `Ok`, rolls back on `Err` or a panic, and is a savepoint inside another.
- `db.sql { ... }.stream(fetch: 500)` reads many rows as they come, with `while let row = try rows.next()`, and `.timeout(d)` cancels a slow query.
- A server takes connections from `Pool.new(s, () => Db.connect(url), max: 20)`, a `Pool<Db>`, with `pool.use(db => ...)`. It reports whether it can serve with `.health("/readyz", checks: [http.check("db", () => pool.check())])`, or only whether it's up with `.health("/livez")`.
- `import std/queue` is background jobs in the same database.

{{GENERATED}}
