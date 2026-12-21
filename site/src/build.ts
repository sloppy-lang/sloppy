// A C compiler in the page, in a worker of its own so that checking goes on while it works: clang and wasm-ld as one WebAssembly module,
// over a file system that's only in memory. It's given a program as the C `sloppy emit-c` wrote, or as the LLVM IR `sloppy emit-ll`
// wrote (`ll`), and gives back a WebAssembly module, linked against the runtime, the scheduler, SQLite and libc, which `toolchain.sh`
// compiled ahead of time. Nothing is fetched until the first program arrives.
import { ConsoleStdout, Directory, File, OpenFile, PreopenDirectory, WASI, type Inode } from "@bjorn3/browser_wasi_shim";
import "./files";

// Each file is in pieces, as toolchain.sh cut it, and `bytes` is its whole size.
export type Toolchain = { llvm: { files: string[]; bytes: number }; sysroot: { files: string[]; bytes: number }; sigs?: string };
export type Built = { id: number } & ({ fetched: number; of: number } | { compiling: true } | { wasm: ArrayBuffer } | { failed: string });

const text = new TextDecoder();

// A tar as `toolchain.sh` writes one: directories before what's in them, and names that fit a ustar header.
function unpack(tar: Uint8Array): Map<string, Inode> {
  const root = new Map<string, Inode>();
  const directories = new Map([["", root]]);
  const field = (at: number, length: number) => text.decode(tar.subarray(at, at + length)).replace(/\0[^]*$/, "");
  for (let at = 0; at + 512 <= tar.length && tar[at] !== 0; ) {
    const before = field(at + 345, 155);
    const name = ((before === "" ? "" : before + "/") + field(at, 100)).replace(/\/$/, "");
    const size = parseInt(field(at + 124, 12), 8);
    const cut = name.lastIndexOf("/");
    const parent = directories.get(name.slice(0, Math.max(cut, 0)))!;
    if (tar[at + 156] === 53) {
      const held = new Map<string, Inode>();
      directories.set(name, held);
      parent.set(name.slice(cut + 1), new Directory(held));
    } else {
      parent.set(name.slice(cut + 1), new File(tar.subarray(at + 512, at + 512 + size), { readonly: true }));
    }
    at += 512 + Math.ceil(size / 512) * 512;
  }
  return root;
}

// The pieces of one file as one stream, in order.
function joined(bodies: ReadableStream<Uint8Array>[]) {
  const readers = bodies.map(body => body.getReader());
  let at = 0;
  return new ReadableStream<Uint8Array>({
    async pull(to) {
      for (; at < readers.length; at++) {
        const { done, value } = await readers[at].read();
        if (!done) return to.enqueue(value);
      }
      to.close();
    },
  });
}

// Both files at once, saying how far along they are. What's counted is what arrives, which a host that compresses has already made
// bigger, so it's scaled to the size the host said it was sending.
async function fetched(toolchain: Toolchain, progress: (done: number, of: number) => void) {
  const parts = await Promise.all(
    [toolchain.llvm, toolchain.sysroot].map(async part => {
      const answers = await Promise.all(
        part.files.map(async file => {
          const answer = await fetch(`/toolchain/${file}`);
          if (!answer.ok || answer.body === null) throw new Error(`/toolchain/${file}: ${answer.status}`);
          return answer;
        }),
      );
      const lengths = answers.map(answer => Number(answer.headers.get("content-length")));
      const sent = lengths.every(length => length > 0) ? lengths.reduce((sum, length) => sum + length, 0) : part.bytes;
      return { body: joined(answers.map(answer => answer.body!)), bytes: part.bytes, sent, got: 0 };
    }),
  );
  const of = parts.reduce((sum, part) => sum + part.sent, 0);
  let said = 0;
  const counted = (part: (typeof parts)[number]) =>
    part.body.pipeThrough(
      new TransformStream<Uint8Array, Uint8Array>({
        transform(chunk, to) {
          part.got += chunk.length;
          to.enqueue(chunk);
          if (performance.now() - said < 50) return;
          said = performance.now();
          progress(parts.reduce((sum, each) => sum + each.sent * Math.min(each.got / each.bytes, 1), 0), of);
        },
      }),
    );
  progress(0, of);
  // Compiled as it arrives. The type is said here, as not every host calls a `.wasm` one.
  const [llvm, sysroot] = await Promise.all([
    WebAssembly.compileStreaming(new Response(counted(parts[0]), { headers: { "content-type": "application/wasm" } })),
    new Response(counted(parts[1])).arrayBuffer(),
  ]);
  progress(of, of);
  return { llvm, root: unpack(new Uint8Array(sysroot)) };
}

let ready: ReturnType<typeof fetched> | undefined;

// One command of LLVM's, as `clang` or `wasm-ld`, over `files` as `/`. Each is a new instance, as a command line tool never frees.
function llvm(module: WebAssembly.Module, files: Map<string, Inode>, args: string[]) {
  const said: string[] = [];
  const hear = ConsoleStdout.lineBuffered(line => said.push(line));
  const wasi = new WASI(args, [], [new OpenFile(new File([])), hear, hear, new PreopenDirectory("/", files)], { debug: false });
  const exit = wasi.start(new WebAssembly.Instance(module, { wasi_snapshot_preview1: wasi.wasiImport }) as never);
  return { exit, said: said.join("\n") };
}

// What `clang` would run for a command, which is the compiler proper and then the linker. It can't start them itself, having no
// processes, so it's asked what they'd be (`-###`), once for each set of objects, and they're run from here.
const steps = new Map<string, string[][]>();

function commands(module: WebAssembly.Module, files: Map<string, Inode>, args: string[]): string[][] {
  const key = args.join(" ");
  let found = steps.get(key);
  if (found === undefined) {
    // Over a /tmp of its own, as asking makes the file the object would go in, and the compiler proper won't write over that.
    const asked = llvm(module, new Map([...files, ["tmp", new Directory(new Map())]]), ["clang", ...args, "-###"]);
    found = asked.said
      .split("\n")
      .filter(line => line.startsWith(' "'))
      .map(line => [...line.matchAll(/ "((?:[^"\\]|\\.)*)"/g)].map(word => word[1].replace(/\\(.)/g, "$1")).filter(word => word !== ""));
    if (asked.exit !== 0 || found.length !== 2) throw new Error(asked.said);
    steps.set(key, found);
  }
  return found;
}

// A program as LLVM IR: what it links besides the runtime is on its first line, `; sloppy-link: NAME...`, by the names the compiler
// has for them (backend_lab_ll_build.odin), and its `main` is C's. A library that isn't here fails the link, which says what's missing.
function buildText(module: WebAssembly.Module, root: Map<string, Inode>, ll: string) {
  const named: Record<string, string> = {
    unicode: "sl_unicode.o",
    cut: "cut.o",
    decimal: "decimal.o",
    tasks: "tasks_ir.o",
    tests: "tests.o",
    words: "words.o",
    rules: "rules.o",
    "sqlite-extension": "sl_sqlite_decimal.o",
  };
  const links = (/^; sloppy-link:(.*)$/m.exec(ll)?.[1] ?? "").split(" ").filter(name => name !== "");
  // SQLite and its driver (sqlite3, sqlite-tasks-decimal...) by their own names, and a library by its C's.
  const objects = ["/sloppy/sloppy.o", ...links.map(name => `/sloppy/${named[name] ?? (name.startsWith("sqlite") ? `${name}.o` : `sl_${name}.o`)}`)];
  const work = new Map<string, Inode>([["main.ll", new File(new TextEncoder().encode(ll))]]);
  const files = new Map<string, Inode>([...root, ["work", new Directory(work)], ["tmp", new Directory(new Map())]]);
  const args = ["--target=wasm32-wasip1", "-w", "-O0", "/work/main.ll", ...objects];
  args.push("-lwasi-emulated-getpid", "-lsetjmp", "-Wl,-z,stack-size=8388608", "-Wl,--max-memory=536870912", "-lm", "-o", "/work/main.wasm");
  for (const step of commands(module, files, args)) {
    const ran = llvm(module, files, step);
    if (ran.exit !== 0) return { failed: ran.said };
  }
  return { wasm: (work.get("main.wasm") as File).data };
}

// The flags `sloppy build --target wasm32-wasi` gives clang for a debug build, in compiler/src/main.odin, without debugging information.
// One thing is the page's own: a program's memory stops at 512 MiB, where it would otherwise grow until the tab's is gone.
function build(module: WebAssembly.Module, root: Map<string, Inode>, c: string) {
  const sloppy = (root.get("sloppy") as Directory).contents;
  const objects = ["/sloppy/sloppy.o"];
  const flags: string[] = [];
  if (c.includes('#include "sloppy_sqlite.h"')) objects.push("/sloppy/sqlite3.o");
  // SQLite's decimal extension, which the compiler links only for a schema with a decimal column, as `sqlite_decimal` in codegen.odin says.
  if (/^#define SL_SQLITE_DECIMAL$/m.test(c)) objects.push("/sloppy/sl_sqlite_decimal.o");
  // The prelude's Unicode text, which the compiler links only for a program that calls it, as `needs_unicode` in codegen.odin says.
  if (/\bsl_(unicode|grapheme)_\w+\(/.test(c)) objects.push("/sloppy/sl_unicode.o");
  if (/^#define SLOPPY_USES_TASKS$/m.test(c)) {
    objects.push("/sloppy/tasks.o");
    flags.push("-Dmain=sl_program_main");
  }
  // A library with C of its own. One that isn't here has no header either, and clang says so.
  for (const [, name] of c.matchAll(/^#include "(\w+)\.h"$/gm)) {
    if (!name.startsWith("sloppy") && name !== "tasks" && sloppy.has(`${name}.o`)) objects.push(`/sloppy/${name}.o`);
  }
  const work = new Map<string, Inode>([["main.c", new File(new TextEncoder().encode(c))]]);
  const files = new Map<string, Inode>([...root, ["work", new Directory(work)], ["tmp", new Directory(new Map())]]);
  const args = ["--target=wasm32-wasip1", "-D_WASI_EMULATED_GETPID", "-mllvm", "-wasm-enable-sjlj"];
  args.push("-std=gnu11", "-w", "-g0", "-O0", "-D_GNU_SOURCE", "-fwrapv", "-I/sloppy", "-I/work", ...flags, "/work/main.c", ...objects);
  args.push("-lwasi-emulated-getpid", "-lsetjmp", "-Wl,-z,stack-size=8388608", "-Wl,--max-memory=536870912", "-lm", "-o", "/work/main.wasm");
  for (const step of commands(module, files, args)) {
    const ran = llvm(module, files, step);
    if (ran.exit !== 0) return { failed: ran.said };
  }
  return { wasm: (work.get("main.wasm") as File).data };
}

// One at a time, in the order they were asked for.
let last: Promise<unknown> = Promise.resolve();

self.onmessage = (event: MessageEvent<{ id: number; c: string; ll?: boolean; toolchain: Toolchain }>) => {
  const { id, c, ll, toolchain } = event.data;
  const say = (what: object, move: Transferable[] = []) => self.postMessage({ id, ...what }, { transfer: move });
  last = last.then(async () => {
    try {
      // A fetch that failed is tried again by the next program.
      ready ??= fetched(toolchain, (done, of) => say({ fetched: done, of }));
      const { llvm: module, root } = await ready.catch(error => {
        ready = undefined;
        throw error;
      });
      say({ compiling: true });
      const built = ll ? buildText(module, root, c) : build(module, root, c);
      if (built.wasm === undefined) return say(built);
      const wasm = built.wasm.slice().buffer;
      say({ wasm }, [wasm]);
    } catch (error) {
      say({ failed: String(error instanceof Error ? error.message : error) });
    }
  });
};
