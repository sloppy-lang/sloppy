// What the page asks of a compiler. Checking, types, hovers and formatting come from the compiler as WebAssembly, in a worker, where the
// site was built with one (`bun run wasm` copies it in). Running a program is in the page too where the site was built with a C
// toolchain as well (`bun run toolchain`) and the browser can switch stacks for WebAssembly, which tasks need: the compiler writes
// the program as C, build.ts compiles and links that, and program.ts runs it, each in a worker of its own. A file of tests is run the
// same way, as the program `sloppy test` would build. Otherwise only `astro dev` runs anything, with the native compiler, through the
// dev server. Without the WebAssembly compiler, `astro dev` asks the native one for everything.
import type { Built, Toolchain } from "./build";
import type { Ran } from "./program";
import type { Made, Pending } from "./worker";

// What a program has with it: the files beside it, by name, and the packages already made for it when the site was built.
export type With = { beside?: Record<string, string>; known?: Made[] };

// `file` is there when it's a file beside the program, as a `.feature` file whose line no step matches.
export type Problem = { line: number; column: number; length: number; message: string; help: string; file?: string };
export type Field = { name: string; type: string };
// A query in the program: `text` is a few words of it, `takes` its `${...}` values, and `gives` a row's fields, or `[{ name: "", type }]`
// for a query that gives one value.
export type Query = { text: string; line: number; takes: Field[]; gives: Field[] };
export type Table = { name: string; line: number; columns: { name: string; sql: string; type: string }[] };
export type Types = { queries: Query[]; tables: Table[] };
export type Answer = { problems: Problem[]; types?: Types; output?: string; exit?: number; ms?: number };

// How far a run has got, for the ones that are in the page.
export type Stage = { at: "fetching"; done: number; of: number } | { at: "compiling"; since: number } | { at: "running"; output: string };

declare const __SLOPPY_WASM__: boolean;
declare const __SLOPPY_TOOLCHAIN__: Toolchain | null;
const inPage = __SLOPPY_WASM__;
const toolchain = inPage && "Suspending" in WebAssembly && "promising" in WebAssembly ? __SLOPPY_TOOLCHAIN__ : null;

// Whether an edit can be checked, and whether a program or a file of tests can be run, and if so whether that's in the page.
export const checks = inPage || import.meta.env.DEV;
export const isTest = (file: string) => file.endsWith("_test.slop");
export const runsInPage = toolchain !== null;
// Run writes a program as LLVM IR (`sloppy emit-ll`) where the compiler can, which needs the toolchain's `sigs`, and as C where it can't.
// With `?c` in the page's address, it's always C, as it was before. See build.ts.
const viaText = toolchain?.sigs !== undefined && !(typeof location !== "undefined" && new URLSearchParams(location.search).has("c"));
export const runs = import.meta.env.DEV || runsInPage;

async function server<T>(what: object): Promise<T> {
  const answer = await fetch("/_sloppy", { method: "POST", body: JSON.stringify(what) });
  if (!answer.ok) throw new Error(await answer.text());
  return answer.json();
}

// The worker is started by the first question, so a page that's only read never fetches the compiler.
let worker: Worker | undefined;
let asked = 0;
const waiting = new Map<number, { done: (answer: never) => void; failed: (why: Error) => void }>();

// An answer, and the questions the compiler left for the page about rules that call a function: see worker.ts.
type Said<T> = { answer: T; pending: Pending[] };

function said<T>(what: object): Promise<Said<T>> {
  if (worker === undefined) {
    worker = new Worker(new URL("./worker.ts", import.meta.url), { type: "module" });
    worker.onmessage = (event: MessageEvent<{ id?: number; answer?: never; pending?: Pending[]; error?: string }>) => {
      const { id, answer, pending, error } = event.data;
      if (id === undefined) return;
      const one = waiting.get(id);
      waiting.delete(id);
      if (error !== undefined) one?.failed(new Error(error));
      else one?.done({ answer, pending: pending ?? [] } as never);
    };
  }
  // A worker that couldn't start, as when the compiler can't be fetched, answers nobody: everyone waiting hears why.
  worker.onerror = event => {
    for (const one of waiting.values()) one.failed(new Error(event.message || "the compiler couldn't start"));
    waiting.clear();
  };
  const id = ++asked;
  worker.postMessage({ id, ...what });
  return new Promise<Said<T>>((done, failed) => waiting.set(id, { done: done as never, failed }));
}

const page = <T,>(what: object): Promise<T> => said<T>(what).then(one => one.answer);

// `file` is the program's name, which says whether it's a file of tests: those are run by `sloppy test`. A check only asks a program's rules
// once something has been run, as that's what fetches the C compiler: until then they wait for Run, which asks them first.
// A package the program names that isn't made yet is made whenever it's checked, as there's no program without it.
export const check = (code: string, file: string, has: With = {}) =>
  inPage ? settled<Answer>({ what: "ask", code, file, ...has }, has, builder !== undefined) : server<Answer>({ code, file, run: false, beside: has.beside });

// The C compiler's worker, which is started by the first program, and fetches its toolchain then.
let builder: Worker | undefined;
const building = new Map<number, (said: Built | Error) => void>();

type Building = Extract<Built, { fetched: number } | { compiling: true }>;

function build(c: string, heard: (said: Building) => void, ll = false): Promise<{ wasm: ArrayBuffer } | { failed: string }> {
  if (builder === undefined) {
    const started = (builder = new Worker(new URL("./build.ts", import.meta.url), { type: "module" }));
    started.onmessage = (event: MessageEvent<Built>) => {
      // The toolchain arrives once, for whoever is waiting.
      if ("fetched" in event.data) for (const hear of building.values()) hear(event.data);
      else building.get(event.data.id)?.(event.data);
    };
    started.onerror = event => {
      for (const hear of building.values()) hear(new Error(event.message || "the C compiler couldn't start"));
      started.terminate();
      builder = undefined;
    };
  }
  const id = ++asked;
  builder.postMessage({ id, c, ll, toolchain });
  return new Promise((done, failed) =>
    building.set(id, said => {
      if (!(said instanceof Error) && ("fetched" in said || "compiling" in said)) return heard(said);
      building.delete(id);
      if (said instanceof Error) failed(said);
      else done(said);
    }),
  );
}

// How long a program of rules has for all it's asked, where the native compiler gives each answer two seconds: a rule that never ends
// would otherwise hold a check for ever.
const RULES_PATIENCE = 5000;
const escaped = (text: string) => text.replaceAll("\\", "\\\\").replaceAll("\n", "\\n").replaceAll("\r", "\\r").replaceAll("\t", "\\t");

// One run of a program the compiler asked for, over what it reads: what it printed, how it ended, and whether it was still going when
// time was up.
function asks(wasm: ArrayBuffer, stdin: string, files: Record<string, string> = {}): Promise<{ output: string; late: boolean; exit: number }> {
  const program = new Worker(new URL("./program.ts", import.meta.url), { type: "module" });
  return new Promise(done => {
    let output = "";
    const over = (late: boolean, exit: number) => {
      clearTimeout(timer);
      program.terminate();
      done({ output, late, exit });
    };
    const timer = setTimeout(() => over(true, 1), RULES_PATIENCE);
    program.onmessage = (event: MessageEvent<Ran>) => {
      if ("out" in event.data) output += event.data.out;
      else if ("exit" in event.data) over(false, event.data.exit);
      else over(false, 1);
    };
    program.onerror = event => {
      output += event.message ?? "";
      over(false, 1);
    };
    program.postMessage({ wasm, stdin, files });
  });
}

/*
What `KEY.answers` holds for the questions the compiler left: a line each, `=` and an answer, or `x` and what the program said as it
ended, which is a rule that panicked. An answer is a line that starts with the byte the program marks its own with, as a page has one
stream for everything a program writes. After a question that ended it, the program is started again for the rest, as the native
compiler does. Nothing if the program didn't build, and the rules then wait for when the program itself runs.
*/
async function answersTo(one: Extract<Pending, { kind: "rules" }>, heard: (said: Building) => void): Promise<string | undefined> {
  const built = await build(one.c, heard, one.ll === true);
  if ("failed" in built) return undefined;
  const questions = one.asks.split("\n").filter(line => line !== "");
  const lines: string[] = [];
  while (lines.length < questions.length) {
    const { output, late } = await asks(built.wasm.slice(0), questions.slice(lines.length).join("\n") + "\n");
    const written = output.split("\n");
    const marked = written.filter(line => line.startsWith("\x1e")).slice(0, questions.length - lines.length);
    for (const line of marked) lines.push("=" + line.slice(1));
    if (lines.length === questions.length) break;
    const rest = written.filter(line => !line.startsWith("\x1e")).join("\n").trim();
    lines.push("x" + escaped(late || rest === "" ? `it didn't answer in ${RULES_PATIENCE / 1000} seconds` : rest));
  }
  return lines.join("\n") + "\n";
}

/*
A package the program names with a top-level `let`, made here: the compiler writes the program that makes it as C, which may itself
leave rules to answer, and that's built and run with the program's files beside it. What it prints is the package's source. If it
doesn't build, or ends with anything but 0, what it said is why the package couldn't be made.
*/
async function make(one: Extract<Pending, { kind: "make" }>, has: With, heard: (said: Building) => void): Promise<{ source?: string; failed?: string }> {
  const sigs = viaText ? toolchain?.sigs : undefined;
  const maker = await settled<{ c?: string; ll?: string; failed?: string }>({ what: "maker", key: one.key, sigs }, has, true, heard);
  const source = maker.ll ?? maker.c;
  if (source === undefined) return { failed: maker.failed ?? "the program that makes it wasn't written" };
  const built = await build(source, heard, maker.ll !== undefined);
  if ("failed" in built) return { failed: built.failed.trim() };
  const ran = await asks(built.wasm, "", has.beside);
  if (ran.late) return { failed: `making it didn't end in ${RULES_PATIENCE / 1000} seconds` };
  if (ran.exit !== 0) return { failed: ran.output.trim().replace(/^error: /, "") };
  return { source: ran.output };
}

// A question of the compiler, asked again once the page has done what it left: answered its rules' questions, if `rules`, and made the
// packages it names. Each can leave more of the other, so it's asked until nothing's left, a few times at most.
async function settled<T>(what: object, has: With, rules: boolean, heard: (said: Building) => void = () => {}): Promise<T> {
  let now = await said<T>(what);
  for (let round = 0; round < 4 && toolchain !== null; round++) {
    const left = now.pending.filter(one => one.kind === "make" || rules);
    if (left.length === 0) break;
    for (const one of left) {
      if (one.kind === "rules") await said({ what: "answered", key: one.key, answers: await answersTo(one, heard) });
      else await said({ what: "made", key: one.key, name: one.name, ...(await make(one, has, heard)) });
    }
    now = await said<T>(what);
  }
  return now.answer;
}

// A run that's under way: its answer, and a way to end it early, which leaves what it had printed.
export type Run = { answer: Promise<Answer>; stop(): void };

function here(code: string, file: string, at: (stage: Stage) => void, has: With): Run {
  let stop = () => {};
  const going = async (): Promise<Answer> => {
    // Since Run was pressed, or since the toolchain arrived, if this is the run that fetched it.
    let since = performance.now();
    at({ at: "compiling", since });
    const heard = (said: Building) => {
      if ("compiling" in said) return at({ at: "compiling", since: (since ||= performance.now()) });
      since = 0;
      at({ at: "fetching", done: said.fetched, of: said.of });
    };
    const sigs = viaText ? toolchain?.sigs : undefined;
    const { answer, c, ll } = await settled<{ answer: Answer; c?: string; ll?: string }>({ what: "emit", code, file, sigs, ...has }, has, true, heard);
    if (c === undefined && ll === undefined) return answer;
    // Started now, to be ready by the time there's something to run. Ending it is how a program is stopped.
    const program = new Worker(new URL("./program.ts", import.meta.url), { type: "module" });
    try {
      const built = await build((ll ?? c)!, heard, ll !== undefined);
      if ("failed" in built) return { ...answer, output: built.failed.trimEnd(), exit: 1 };
      return await new Promise<Answer>(done => {
        let output = "";
        at({ at: "running", output });
        stop = () => done({ ...answer, output: output.trimEnd() });
        program.onmessage = (event: MessageEvent<Ran>) => {
          if ("exit" in event.data) return done({ ...answer, output: output.trimEnd(), exit: event.data.exit, ms: event.data.ms });
          if ("full" in event.data) return stop();
          output += event.data.out;
          at({ at: "running", output });
        };
        program.onerror = event => done({ ...answer, output: (output + (event.message ?? "")).trimEnd(), exit: 1 });
        program.postMessage({ wasm: built.wasm, stdin: "", files: has.beside ?? {} }, [built.wasm]);
      });
    } finally {
      program.terminate();
    }
  };
  return { answer: going(), stop: () => stop() };
}

// `at` hears how far a run in the page has got. One on the dev server says nothing until it's over, and can't be stopped.
export const run = (code: string, file: string, at: (stage: Stage) => void, has: With = {}): Run =>
  runsInPage ? here(code, file, at, has) : { answer: server<Answer>({ code, file, run: true, beside: has.beside }), stop() {} };
// What's at a place in the program, as an editor shows it: `let rows: List<{ title: string, year: int? }>`. Nothing where there's nothing to say.
export const hover = (code: string, file: string, line: number, column: number, has: With = {}) =>
  inPage
    ? page<{ text?: string; doc?: string }>({ what: "hover", code, file, line, column, ...has })
    : server<{ text?: string; doc?: string }>({ code, file, hover: { line, column }, beside: has.beside });
// The code as `sloppy fmt` writes it, or nothing if it doesn't parse.
export const format = (code: string) => (inPage ? page<{ code?: string }>({ what: "format", code }) : server<{ code?: string }>({ code, format: true }));
