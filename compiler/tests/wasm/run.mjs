#!/usr/bin/env node
// Runs the compiler as WebAssembly under Node's WASI, as `sloppy` would be run: its arguments, standard input and output, and exit code.
//
//   node tests/wasm/run.mjs check hello.slop
//
// It sees the directory it's run in and nothing above or beside it, and none of the environment. It's given that directory twice, as `.` and under its
// whole name, and PWD says which name that is, so a whole path is the one the native compiler would have, in what it prints and in the names in the C it
// writes. SLOPPY_WASM names another module than build/sloppy.wasm.
import { readFileSync } from "node:fs"
import { resolve } from "node:path"

// Node says WASI is experimental each time it's loaded, on standard error, where the compiler's own errors go.
const warn = process.emitWarning
process.emitWarning = (warning, ...rest) => (String(rest[0]?.type ?? rest[0]) === "ExperimentalWarning" ? undefined : warn.call(process, warning, ...rest))
const { WASI } = await import("node:wasi")

export function loadCompiler(path = process.env.SLOPPY_WASM ?? new URL("../../build/sloppy.wasm", import.meta.url)) {
	return new WebAssembly.Module(readFileSync(path))
}

// One run, which is a new instance each time, as the compiler keeps what it knows in globals and never frees. Returns its exit code.
export function runCompiler(module, args, { dir = ".", env = {}, stdin = 0, stdout = 1, stderr = 2 } = {}) {
	const here = resolve(dir)
	const wasi = new WASI({ version: "preview1", args: ["sloppy", ...args], env: { ...env, PWD: here }, preopens: { ".": here, [here]: here }, stdin, stdout, stderr, returnOnExit: true })
	return wasi.start(new WebAssembly.Instance(module, wasi.getImportObject()))
}

if (import.meta.filename === process.argv[1]) process.exitCode = runCompiler(loadCompiler(), process.argv.slice(2))
