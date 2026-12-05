// A program running in the page: one linked module, in a worker of its own that's ended when the program is, or when someone
// presses Stop, which is the only way to stop one that never gives way. It has WASI over a file system that's only in memory and
// starts empty, and no sockets, processes or threads.
//
// Tasks are compiler/runtime/tasks.c's SL_WASM_JSPI, on JavaScript Promise Integration. Whatever enters the module is wrapped in
// `WebAssembly.promising`, so it runs on a stack of its own that an import wrapped in `WebAssembly.Suspending` can suspend:
//
//   _start           the program, on the first stack, which is `main`'s task
//   sl_wasm_start    a new task, on a new stack
//   sloppy.switch    a task giving way to another: its stack is suspended until some task switches back to it
//   poll_oneoff      a sleep, which is how the scheduler waits when no task can run: a timer, so the worker isn't held
//
// A file of tests is a program too, and what `sloppy test` gives it other processes for is done here with other instances of the
// same module, in this worker. Each has its own memory, arguments and tasks, so it's a process so far as the program can tell, and
// they share the one file system, as processes do: a test can copy the file a fixture made. They take turns, as only one thing runs
// in a worker at a time, which they can because whatever one of them waits for suspends it:
//
//   sloppy.fixture   a test asking for a fixture of the whole run. This is the broker, which compiler/src/test_broker.odin is natively:
//                    the first to ask for one starts its host, the module again as `--fixture KEY`, and everyone who asks is told
//                    what that host said, or that it ended without saying
//   sloppy.tell      a host saying what it provides, which natively is a line on descriptor 3
//   sloppy.over      a host asking whether the run has ended, which natively is its standard input closing: it ends then, so its
//                    `defer`s run after the last test
//   sloppy.timed     a test with a timeout, which natively runs in a fork: the module again as `--timed TEST`, given up on when its
//                    time is up, which leaves it suspended for good
import { ConsoleStdout, Directory, File, OpenFile, PreopenDirectory, WASI, WASIProcExit, wasi as defs, type Inode } from "@bjorn3/browser_wasi_shim";
import "./files";

export type Ran = { out: string } | { exit: number; ms: number } | { full: true };

// Not in TypeScript's own types yet.
const { Suspending, promising } = WebAssembly as unknown as {
  Suspending: new (wait: (...args: never[]) => Promise<unknown>) => WebAssembly.ImportValue;
  promising: (enter: Function) => (...args: unknown[]) => Promise<unknown>;
};

// What a program may print before it's ended, as Stop would end it: one that prints for ever would otherwise fill the page.
const MOST = 1 << 20;
// How long a fixture of the whole run has to end, once the run is over, as the native broker gives it.
const TO_END = 10_000;

const decoder = new TextDecoder();
const encoder = new TextEncoder();
let held = "";
let sent = 0;
let said = 0;

function flush() {
  if (held !== "") self.postMessage({ out: held } satisfies Ran);
  held = "";
  said = performance.now();
}

// Both streams as one, in the order they were written. Sent on every so often, as a program that never waits never lets a timer run.
function write(bytes: Uint8Array) {
  if (sent >= MOST) return;
  held += decoder.decode(bytes.subarray(0, MOST - sent), { stream: true });
  sent += bytes.length;
  if (sent >= MOST || performance.now() - said >= 30) flush();
  if (sent >= MOST) self.postMessage({ full: true } satisfies Ran);
}

// One instance of the module. `exit` is how it ended, `end` tells it the run is over, and `kill` leaves it where it is for good.
type Process = { exit: Promise<number>; end(): void; kill(): void };
// A fixture of the whole run: its host, what that said, and who's waiting to hear.
type Host = { key: string; process: Process; answer?: string; waiting: ((answer: string) => void)[] };

const never = new Promise<never>(() => {});
const within = (ms: number) => {
  let timer!: ReturnType<typeof setTimeout>;
  const late = new Promise<"late">(late => (timer = setTimeout(() => late("late"), ms)));
  return { late, clear: () => clearTimeout(timer) };
};

// A module, or one with what it reads on standard input, which a program of rules is given its questions on, and the files beside it.
self.onmessage = async (event: MessageEvent<ArrayBuffer | { wasm: ArrayBuffer; stdin: string; files?: Record<string, string> }>) => {
  const given = event.data instanceof ArrayBuffer ? { wasm: event.data, stdin: "" } : event.data;
  const module = await WebAssembly.compile(given.wasm);
  const output = new ConsoleStdout(write);
  const root = new Map<string, Inode>([["tmp", new Directory(new Map())]]);
  // What's beside the program, where it runs: a file it reads by name.
  for (const [name, text] of Object.entries(given.files ?? {})) root.set(name, new File(encoder.encode(text)));

  const hosts = new Map<string, Host>();
  // In the order they answered, as they're ended the other way around: a later one may be using an earlier one.
  const answered: Host[] = [];

  function answer(host: Host, line: string) {
    if (host.answer !== undefined) return;
    host.answer = line;
    answered.push(host);
    for (const tell of host.waiting.splice(0)) tell(line);
  }

  function ask(key: string): Promise<string> {
    let host = hosts.get(key);
    if (host === undefined) {
      const made: Host = { key, waiting: [], process: start(["main", "--fixture", key], line => answer(made, line)) };
      made.process.exit.then(() => answer(made, "err\tthe process for this fixture ended before it said what it provides\n"));
      hosts.set(key, (host = made));
    }
    const { answer: line, waiting } = host;
    return line !== undefined ? Promise.resolve(line) : new Promise(tell => waiting.push(tell));
  }

  async function endHosts() {
    const end = async (host: Host) => {
      host.process.end();
      const time = within(TO_END);
      const how = await Promise.race([host.process.exit, time.late]);
      time.clear();
      if (how !== "late") return;
      write(encoder.encode(`sloppy: the fixture ${host.key} didn't end in 10 seconds, so it was stopped\n`));
      host.process.kill();
    };
    for (const host of hosts.values()) if (host.answer === undefined) await end(host);
    for (const host of answered.reverse()) await end(host);
  }

  function start(args: string[], told: (text: string) => void = () => {}, stdin = ""): Process {
    // The same directory as `/` and as `.`, so a file is found by its name alone, as beside a program it would be.
    const wasi = new WASI(args, [], [new OpenFile(new File(encoder.encode(stdin))), output, output, new PreopenDirectory("/", root), new PreopenDirectory(".", root)], { debug: false });
    let instance!: WebAssembly.Instance;
    const memory = () => (instance.exports.memory as WebAssembly.Memory).buffer;
    const text = (at: number, length: number) => decoder.decode(new Uint8Array(memory(), at, length));
    let over = false;
    let dead = false;
    // After anything that was waited for: one that was killed meanwhile never goes on.
    const alive = async () => {
      if (dead) await never;
    };

    // The first to end the program says how: `exit`, or a trap, from whichever task it was in.
    let ended!: (code: number) => void;
    const exit = new Promise<number>(end => (ended = end));
    const run = (entered: Promise<unknown>, after?: () => void) =>
      entered.then(after, error => {
        if (error instanceof WASIProcExit) return ended(error.code);
        // What a trap says, such as `unreachable`, which is what `abort` is, with the code a shell gives for an abort.
        write(encoder.encode(`${error instanceof Error ? error.message : error}\n`));
        ended(134);
      });

    // A suspended stack is a promise that hasn't been kept, by where its task's fiber is in memory.
    const parked = new Map<number, () => void>();
    let begin!: (fiber: number) => Promise<unknown>;
    const give = new Suspending(
      (from: number, to: number, fresh: number) =>
        new Promise<void>(resume => {
          parked.set(from, resume);
          // A task that has ended never comes back for its stack, and the next one may be given its memory: `fresh` is how the two are told
          // apart. A new one is started once this has returned, and not from inside it, where each would be a call deeper than the last.
          if (fresh) return queueMicrotask(() => run(begin(to)));
          const wake = parked.get(to)!;
          parked.delete(to);
          wake();
        }),
    );

    // Waiting for a clock is a sleep. Whether standard output can be written, which the runtime asks before it says a panic, or
    // standard input read, is answered at once: it can, as nothing here ever blocks.
    const sleep = new Suspending(async (subscriptions: number, events: number, count: number, happened: number) => {
      if (count === 0) return defs.ERRNO_INVAL;
      let view = new DataView(memory());
      let soonest = Infinity;
      let clock = 0n;
      const ready: { who: bigint; kind: number }[] = [];
      for (let at = subscriptions; at < subscriptions + count * 48; at += 48) {
        const kind = view.getUint8(at + 8);
        if (kind !== defs.EVENTTYPE_CLOCK) {
          ready.push({ who: view.getBigUint64(at, true), kind });
          continue;
        }
        const now = view.getUint32(at + 16, true) === defs.CLOCKID_REALTIME ? Date.now() : performance.now();
        const until = Number(view.getBigUint64(at + 24, true)) / 1e6;
        const wait = (view.getUint16(at + 40, true) & defs.SUBCLOCKFLAGS_SUBSCRIPTION_CLOCK_ABSTIME) !== 0 ? until - now : until;
        if (wait < soonest) [soonest, clock] = [wait, view.getBigUint64(at, true)];
      }
      if (ready.length === 0) {
        flush();
        await new Promise(wake => setTimeout(wake, Math.max(soonest, 0)));
        await alive();
        ready.push({ who: clock, kind: defs.EVENTTYPE_CLOCK });
        view = new DataView(memory());
      }
      for (const [nth, { who, kind }] of ready.entries()) {
        const at = events + nth * 32;
        new Uint8Array(view.buffer, at, 32).fill(0);
        view.setBigUint64(at, who, true);
        view.setUint8(at + 10, kind);
        if (kind !== defs.EVENTTYPE_CLOCK) view.setBigUint64(at + 16, 65536n, true);
      }
      view.setUint32(happened, ready.length, true);
      return defs.ERRNO_SUCCESS;
    });

    // As much of the answer as there's room for, and how long it is: one that didn't fit is asked for again.
    const fixture = new Suspending(async (key: number, line: number, room: number) => {
      const name = text(key, new Uint8Array(memory(), key).indexOf(0));
      const answer = encoder.encode(await ask(name));
      await alive();
      new Uint8Array(memory(), line, room).set(answer.subarray(0, room));
      return answer.length;
    });

    // 0 if the test passed, 1 if it failed, and 2 if it was still going when its time was up. `said` is what it skipped for, if it did.
    const timed = new Suspending(async (test: number, limit: number, said: number, room: number) => {
      let reason = "";
      // What's been printed so far is shown first, as a test that never gives way holds the worker until Stop.
      flush();
      const child = start(["main", "--timed", String(test)], why => (reason = why));
      const time = within(limit);
      const how = await Promise.race([child.exit, time.late]);
      time.clear();
      if (how === "late") child.kill();
      await alive();
      const bytes = encoder.encode(reason).subarray(0, room);
      const into = new Uint8Array(memory(), said, bytes.length + 1);
      into.set(bytes);
      into[bytes.length] = 0;
      return how === "late" ? 2 : how === 0 ? 0 : 1;
    });

    const sloppy = {
      switch: give,
      fixture,
      timed,
      tell: (at: number, length: number) => told(text(at, length)),
      over: () => Number(over),
    };
    WebAssembly.instantiate(module, { wasi_snapshot_preview1: { ...wasi.wasiImport, poll_oneoff: sleep }, sloppy }).then(
      made => {
        instance = made;
        wasi.inst = instance as never;
        if (instance.exports.sl_wasm_start !== undefined) begin = promising(instance.exports.sl_wasm_start as Function);
        run(promising(instance.exports._start as Function)(), () => ended(0));
      },
      error => {
        // A module the browser won't have, as one that needs what it hasn't got.
        write(encoder.encode(`${error instanceof Error ? error.message : error}\n`));
        ended(1);
      },
    );
    return { exit, end: () => void (over = true), kill: () => void (dead = true) };
  }

  const started = performance.now();
  const code = await start(["main"], undefined, given.stdin).exit;
  await endHosts();
  flush();
  self.postMessage({ exit: code, ms: Math.round(performance.now() - started) } satisfies Ran);
};
