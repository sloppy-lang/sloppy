// The compiler in the page: `sloppy.wasm`, which is `compiler/build/sloppy.wasm`, run in this worker as a `Tool`. Each command is a new
// instance over files that are only in memory, as the compiler keeps what it knows in globals and never frees. It checks, formats and
// answers an editor's questions. It can't build or run a program, but it writes one as C, which build.ts compiles.
import { ConsoleStdout, Directory, File, OpenFile, PreopenDirectory, WASI, type Inode } from "@bjorn3/browser_wasi_shim";
import * as answers from "./answers";
import type { Tool } from "./answers";

// Read whole and then compiled, as compiling it while it arrives needs the host to call it `application/wasm`, and not every one does.
// It's a promise, and not awaited here, so that the first question, which is already on its way, finds someone listening.
const compiler = fetch("/sloppy.wasm").then(async fetched => {
  if (!fetched.ok) throw new Error(`/sloppy.wasm: ${fetched.status}`);
  return WebAssembly.compile(await fetched.arrayBuffer());
});
const text = new TextEncoder();
const decoder = new TextDecoder();

/*
A rule that calls a function is asked while a program is built, in a program made of the rules, which this compiler can't run. It leaves
`KEY.c` and `KEY.asks` here, the program and its standard input, and reads `KEY.answers` if it's there: see rule_asks.odin in the compiler.
`emit-ll` leaves its program of rules as LLVM IR, `KEY.ll`, and says it's waiting for the answers.
The page builds and runs that program and gives back what it printed, and the question is then asked again. This directory is the one thing
kept from one command to the next.
*/
const rules = new Map<string, Inode>();

// What the runtime's C takes on wasm32, for `emit-ll`, fetched the first time it's asked for: see build.ts.
let sigsText: Promise<string> | undefined;
const sigsOf = (name: string) =>
  (sigsText ??= fetch(`/toolchain/${name}`).then(async fetched => {
    if (!fetched.ok) throw new Error(`/toolchain/${name}: ${fetched.status}`);
    return fetched.text();
  }));
// And a package that a top-level `let` names, which the compiler can't make either: it leaves `KEY.make.slop`, the program that prints the
// package's source, and reads `KEY/NAME/NAME.slop`, or `KEY.failed`. See mapped.odin.
export type Pending = { kind: "rules"; key: string; c: string; ll?: boolean; asks: string } | { kind: "make"; key: string; name: string };
export type Made = { key: string; name: string; source: string };

function pending(): Pending[] {
  const found: Pending[] = [];
  for (const [name, asks] of rules) {
    if (name.endsWith(".make.name")) {
      const key = name.slice(0, -10);
      if (!rules.has(key) && !rules.has(`${key}.failed`) && asks instanceof File) found.push({ kind: "make", key, name: decoder.decode(asks.data) });
      continue;
    }
    if (!name.endsWith(".asks")) continue;
    const key = name.slice(0, -5);
    const ll = rules.get(`${key}.ll`);
    const c = ll ?? rules.get(`${key}.c`);
    if (rules.has(`${key}.answers`) || !(asks instanceof File) || !(c instanceof File)) continue;
    found.push({ kind: "rules", key, c: decoder.decode(c.data), ...(ll === undefined ? {} : { ll: true }), asks: decoder.decode(asks.data) });
  }
  return found;
}

// A package as made, or why it couldn't be, where the compiler looks for it.
function made(key: string, name: string, source?: string, failed?: string) {
  for (const part of ["slop", "from", "name"]) rules.delete(`${key}.make.${part}`);
  if (source !== undefined) rules.set(key, new Directory(new Map([[name, new Directory(new Map([[`${name}.slop`, new File(text.encode(source))]]))]])));
  else rules.set(`${key}.failed`, new File(text.encode(failed ?? "it couldn't be made here")));
}

// With no answer, the questions go too, so that they aren't handed to the page again, and are asked afresh by the next check.
function answered(key: string, answers?: string) {
  rules.delete(`${key}.c`);
  rules.delete(`${key}.ll`);
  rules.delete(`${key}.asks`);
  if (answers !== undefined) rules.set(`${key}.answers`, new File(text.encode(answers)));
  // What was asked before the last few edits isn't asked again.
  for (const name of [...rules.keys()].slice(0, Math.max(0, rules.size - 64))) rules.delete(name);
}

const tool = (module: WebAssembly.Module): Tool => ({
  sloppy(args, files, stdin = "") {
    const out: Uint8Array[] = [];
    const err: Uint8Array[] = [];
    const held = () => new Map<string, Inode>([...Object.entries(files).map(([name, code]): [string, Inode] => [name, new File(text.encode(code))]), [".rules", new Directory(rules)]]);
    // The directory twice, as `.` and under a whole name that PWD says, which is how the compiler knows where it is.
    const wasi = new WASI(["sloppy", ...args], ["PWD=/work", "SLOPPY_RULES_DIR=/work/.rules"], [
      new OpenFile(new File(text.encode(stdin))),
      new ConsoleStdout(bytes => out.push(bytes.slice())),
      new ConsoleStdout(bytes => err.push(bytes.slice())),
      new PreopenDirectory(".", held()),
      new PreopenDirectory("/work", held()),
    ], { debug: false });
    const instance = new WebAssembly.Instance(module, { wasi_snapshot_preview1: wasi.wasiImport });
    const exit = wasi.start(instance as never);
    const said = (parts: Uint8Array[]) => parts.map(bytes => decoder.decode(bytes, { stream: true })).join("") + decoder.decode();
    return { out: said(out), err: said(err), exit };
  },
});

// `beside` is the files a program has beside it, and `known` the packages already made for it, which a page has from when the site was built.
type Program = { code: string; file: string; beside?: Record<string, string>; known?: Made[] };
type Asked =
  | ({ id: number; what: "ask" } & Program)
  | ({ id: number; what: "emit"; sigs?: string } & Program)
  | ({ id: number; what: "hover"; line: number; column: number } & Program)
  | { id: number; what: "format"; code: string }
  | { id: number; what: "answered"; key: string; answers?: string }
  | { id: number; what: "maker"; key: string; sigs?: string }
  | { id: number; what: "made"; key: string; name: string; source?: string; failed?: string };

self.onmessage = async (event: MessageEvent<Asked>) => {
  const asked = event.data;
  try {
    if (asked.what === "answered") {
      answered(asked.key, asked.answers);
      return self.postMessage({ id: asked.id, answer: {}, pending: [] });
    }
    if (asked.what === "made") {
      // A check as one types and a Run can both be making the same package. The first to finish has it, and the other's is dropped, as what it
      // read may have gone while it was making it.
      if (rules.has(`${asked.key}.make.slop`)) made(asked.key, asked.name, asked.source, asked.failed);
      return self.postMessage({ id: asked.id, answer: {}, pending: [] });
    }
    const sloppy = tool(await compiler);
    if (asked.what === "maker") {
      // The program that makes a package, as C, or with `sigs` as LLVM IR where the compiler can write it so, for the page to build and run.
      const answer = answers.maker(sloppy, `.rules/${asked.key}.make.slop`, asked.sigs === undefined ? undefined : await sigsOf(asked.sigs));
      return self.postMessage({ id: asked.id, answer, pending: pending().filter(one => one.kind === "rules") });
    }
    if (asked.what !== "format") {
      for (const one of asked.known ?? []) if (!rules.has(one.key) && !rules.has(`${one.key}.failed`)) made(one.key, one.name, one.source);
    }
    const answer =
      asked.what === "ask"
        ? answers.ask(sloppy, asked.code, false, asked.file, asked.beside)
        : asked.what === "emit"
          ? answers.emit(sloppy, asked.code, asked.file, asked.beside, asked.sigs === undefined ? undefined : await sigsOf(asked.sigs))
          : asked.what === "hover"
            ? answers.hover(sloppy, asked.code, asked.file, asked.line, asked.column, asked.beside)
            : answers.format(sloppy, asked.code);
    self.postMessage({ id: asked.id, answer, pending: pending() });
  } catch (error) {
    self.postMessage({ id: asked.id, error: String(error) });
  }
};
