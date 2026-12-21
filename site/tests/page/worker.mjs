// The worker run.mjs starts: src/program.ts as the page's worker runs it, with what it reads of a worker's `self` here.
import { register } from "node:module";
import { parentPort } from "node:worker_threads";

// The page's TypeScript names a module without `.ts`, as a bundler finds it, and Node wants the whole name.
register("./resolve.mjs", import.meta.url);
globalThis.self = globalThis;
globalThis.postMessage = message => parentPort.postMessage(message);
parentPort.on("message", data => globalThis.onmessage({ data }));
await import("../../src/program.ts");
