// Runs the same commands with the native compiler and with the one that's WebAssembly, and says where what they print or their exit codes differ.
//
//   node compare.mjs NATIVE SCRATCH < cases
//
// SCRATCH is a directory below the one this is run in, for what the two print and for the library files that `doc --machine` and `library-files` write out.
//
// A case is a line: a name for the kind of thing it is, a tab, the file to give as standard input or nothing, a tab, and the arguments with tabs between them.
// Paths are from the directory this is run in. For each kind there's a line back, `same`, the kind and how many, or for each case that differed `differs`,
// the kind, the command and what differed first.
//
// The native ones each have a process, several at a time. The others share this one, a new instance each, since most of what a run costs here is starting Node.
import { spawn } from "node:child_process"
import { closeSync, ftruncateSync, mkdirSync, openSync, readFileSync } from "node:fs"
import { availableParallelism } from "node:os"
import { resolve } from "node:path"
import { setFlagsFromString } from "node:v8"
import { runInNewContext } from "node:vm"
import { loadCompiler, runCompiler } from "./run.mjs"

const [native, scratch] = process.argv.slice(2)
// A rule that calls a function is asked while a program is built, in a program of the rules. The native compiler runs that itself, and this one
// leaves its questions in SLOPPY_RULES_DIR for whoever runs it to answer, which a page does with what it has of its own. Here the native compiler
// answers: given the table (`--c-sigs`), it writes what it was told there too. So a case with such a rule only comes out the same once the native
// one has run, and is run again then. Without the table, the native compiler asks through its kit and this one leaves the rules waiting, so
// test.sh compares those programs only with it.
const env = { XDG_CACHE_HOME: resolve(scratch, "cache"), SLOPPY_RULES_DIR: resolve(scratch, "rules") }
const cases = readFileSync(0, "utf8").split("\n").filter(Boolean).map((line) => {
	const [kind, stdin, ...args] = line.split("\t")
	return { kind, stdin, args }
})

function runNative({ stdin, args }) {
	return new Promise((done) => {
		const child = spawn(native, args, { env: { ...process.env, ...env }, stdio: [stdin ? openSync(stdin, "r") : "ignore", "pipe", "pipe"] })
		const out = [], err = []
		child.stdout.on("data", (data) => out.push(data))
		child.stderr.on("data", (data) => err.push(data))
		child.on("error", (error) => done({ code: `can't start: ${error.message}`, out: "", err: "" }))
		child.on("close", (code, signal) => done({ code: signal ?? code, out: Buffer.concat(out).toString(), err: Buffer.concat(err).toString() }))
	})
}

async function allNative() {
	const results = new Array(cases.length)
	let next = 0
	const lane = async () => {
		while (next < cases.length) {
			const i = next++
			results[i] = await runNative(cases[i])
		}
	}
	await Promise.all(Array.from({ length: Math.max(2, availableParallelism() >> 3) }, lane)) // test.sh runs a few of this at once
	return results
}

mkdirSync(env.SLOPPY_RULES_DIR, { recursive: true })
const module = loadCompiler()
// Opened to append, so that what's written after the file is emptied starts at its start, and not where the run before left off.
const outFd = openSync(`${scratch}/stdout`, "a+")
const errFd = openSync(`${scratch}/stderr`, "a+")

function runWasm({ stdin, args }) {
	ftruncateSync(outFd, 0)
	ftruncateSync(errFd, 0)
	const inFd = openSync(stdin || "/dev/null", "r")
	let code
	try {
		code = runCompiler(module, args, { env, stdin: inFd, stdout: outFd, stderr: errFd })
	} catch (error) {
		code = `stopped: ${error.message}` // a trap, which is the compiler crashing
	}
	closeSync(inFd)
	return { code, out: readFileSync(`${scratch}/stdout`, "utf8"), err: readFileSync(`${scratch}/stderr`, "utf8") }
}

function firstDifference(a, b) {
	const as = a.split("\n"), bs = b.split("\n")
	for (let i = 0; i < Math.max(as.length, bs.length); i++) {
		if (as[i] !== bs[i]) return `line ${i + 1}: native \`${(as[i] ?? "(nothing)").slice(0, 160)}\`, WebAssembly \`${(bs[i] ?? "(nothing)").slice(0, 160)}\``
	}
}

// An instance's memory is only given back when the collector gets to it, which it's in no hurry to do for something so small on its own heap.
setFlagsFromString("--expose-gc")
const collect = runInNewContext("gc")

const natives = allNative()
const wasms = []
for (const one of cases) {
	wasms.push(runWasm(one))
	if (wasms.length % 16 === 0) collect()
	await new Promise(setImmediate) // which lets the native ones be started and heard from meanwhile
}
// Where the libraries are written out is named for the native compiler's file, and for what's in them in WebAssembly, which has no file to look at.
const unnamed = (text) => text.replace(/\/source-[0-9a-f]+/g, "/source-")
function difference(want, got) {
	if (want.code !== got.code) return `exit code: native ${want.code}, WebAssembly ${got.code}${got.err ? `, which said: ${got.err.split("\n")[0].slice(0, 160)}` : ""}`
	if (unnamed(want.out) !== unnamed(got.out)) return `standard output, ${firstDifference(want.out, got.out)}`
	if (unnamed(want.err) !== unnamed(got.err)) return `standard error, ${firstDifference(want.err, got.err)}`
}

const same = new Map()
let differing = 0
for (const [i, want] of (await natives).entries()) {
	const { kind, args } = cases[i]
	let how = difference(want, wasms[i])
	// With the rules' answers there now, if that's what it was.
	if (how !== undefined) how = difference(want, runWasm(cases[i]))
	if (!same.has(kind)) same.set(kind, 0)
	if (how === undefined) {
		same.set(kind, same.get(kind) + 1)
		continue
	}
	differing++
	console.log(`differs\t${kind}\t${args.join(" ")}\t${how}`)
}
for (const [kind, count] of same) console.log(`same\t${kind}\t${count}`)
process.exitCode = differing > 0 ? 1 : 0
