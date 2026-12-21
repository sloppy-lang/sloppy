// node tests/page/run.mjs PROGRAM.wasm [--stdin FILE] [--beside DIR]: runs a program as the page does, through src/program.ts in a worker, with
// what it prints on both streams, in order, on standard output, and its exit code as this process's. It needs a Node with JavaScript Promise
// Integration (WebAssembly.Suspending and WebAssembly.promising), as the page does a browser with it: Node 25 and later have it as they come.
// --beside DIR gives the program the files in DIR, as the page gives a sample the files it has beside it.
import { readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { Worker } from "node:worker_threads";

if (typeof WebAssembly.Suspending !== "function" || typeof WebAssembly.promising !== "function") {
  console.error(`this Node (${process.version}) has no JavaScript Promise Integration, which a program in the page runs on`);
  process.exit(125);
}
const args = process.argv.slice(2);
const option = name => {
  const at = args.indexOf(name);
  return at < 0 ? undefined : args.splice(at, 2)[1];
};
const stdin = option("--stdin");
const beside = option("--beside");
const files = {};
if (beside !== undefined) {
  for (const name of readdirSync(beside)) if (statSync(join(beside, name)).isFile()) files[name] = readFileSync(join(beside, name), "utf8");
}
const bytes = readFileSync(args[0]);
const wasm = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
const worker = new Worker(new URL("./worker.mjs", import.meta.url));
worker.on("message", said => {
  if ("out" in said) process.stdout.write(said.out);
  else if ("exit" in said) {
    process.exitCode = said.exit;
    worker.terminate();
  }
});
worker.on("error", error => {
  console.error(error);
  process.exitCode = 124;
});
worker.postMessage({ wasm, stdin: stdin === undefined ? "" : readFileSync(stdin, "utf8"), files }, [wasm]);
