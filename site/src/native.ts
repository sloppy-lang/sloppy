// The native compiler as a `Tool`: for a build, which asks it of each sample, and for `astro dev`, which has it run what's typed.
// Paths are from the site's directory, where both run.
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import * as answers from "./answers";
import type { Files, Tool } from "./answers";

const sloppy = process.env.SLOPPY ?? resolve("../compiler/build/sloppy");

// A build with no compiler stops here, saying how to get one, rather than at whatever first went without it.
function ran<T extends { error?: Error }>(result: T): T {
  if ((result.error as NodeJS.ErrnoException | undefined)?.code === "ENOENT")
    throw new Error(`there's no compiler at ${sloppy}: build it with \`odin build src -out:build/sloppy -debug\` in compiler/, or name another with SLOPPY`);
  if (result.error) throw result.error;
  return result;
}

function scratch<T>(files: Record<string, string>, work: (dir: string) => T): T {
  mkdirSync(resolve(".astro/play"), { recursive: true });
  const dir = mkdtempSync(resolve(".astro/play/p-"));
  try {
    for (const [name, text] of Object.entries(files)) writeFileSync(resolve(dir, name), text);
    return work(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const tool: Tool = {
  // What it wrote to standard output only, which is what `--machine` means: a warning on the other can't be taken for an answer.
  sloppy: (args, files, stdin) =>
    scratch(files, dir => {
      const said = ran(spawnSync(sloppy, args, { cwd: dir, input: stdin, encoding: "utf8", timeout: 20_000, stdio: ["pipe", "pipe", "ignore"] }));
      return { out: said.stdout, exit: said.status ?? 1 };
    }),
  // Both streams as one, in the order they were written: a test run says a run-wide fixture's lines on one and the tests' on the other.
  run: (file, code, beside = {}) =>
    scratch({ ...beside, [file]: code }, dir => {
      const command = answers.isTest(file) ? "test" : "run";
      const said = ran(spawnSync("sh", ["-c", 'exec "$0" "$@" 2>&1', sloppy, command, file], { cwd: dir, encoding: "utf8", timeout: 20_000 }));
      return { out: said.stdout, exit: said.status ?? 1 };
    }),
};

export const ask = (code: string, run: boolean, file?: string, beside?: Files) => answers.ask(tool, code, run, file, beside);
export const hover = (code: string, file: string, line: number, column: number, beside?: Files) => answers.hover(tool, code, file, line, column, beside);

// A package a program's top-level `let` names, as the compiler made it when it checked the program: `pub let people = csv.table("people.csv")`.
// `key` is what the compiler knows it by, which is the same in a page for the same call and the same file.
export type Made = { key: string; name: string; source: string };

// The packages made for a program, which a page starts out with, so that it needn't make them again before anything of them changes.
export function made(code: string, file: string, beside: Files): Made[] {
  return scratch({ ...beside, [file]: code }, dir => {
    const kept = resolve(dir, ".made");
    mkdirSync(kept);
    ran(spawnSync(sloppy, ["check", file], { cwd: dir, env: { ...process.env, SLOPPY_RULES_DIR: kept }, encoding: "utf8", timeout: 60_000, stdio: "ignore" }));
    const found: Made[] = [];
    for (const key of readdirSync(kept, { withFileTypes: true })) {
      if (!key.isDirectory()) continue;
      for (const name of readdirSync(resolve(kept, key.name))) {
        const source = resolve(kept, key.name, name, `${name}.slop`);
        if (existsSync(source)) found.push({ key: key.name, name, source: readFileSync(source, "utf8") });
      }
    }
    return found;
  });
}
export const format = (code: string) => answers.format(tool, code);

// What's wrong with a program of several files, as the compiler says it, or nothing. It's checked where it is, as a check writes nothing there.
export function checkAll(dir: string): string {
  const said = ran(spawnSync(sloppy, ["check", "."], { cwd: dir, encoding: "utf8", timeout: 20_000 }));
  return said.status === 0 ? "" : said.stdout + said.stderr;
}

// What one of the compiler's commands prints, for the pages that are made of it: `reference`, and `doc`.
export function printed(args: string[]): string {
  const said = tool.sloppy(args, {});
  if (said.exit !== 0) throw new Error(`\`sloppy ${args.join(" ")}\` ended with ${said.exit}`);
  return said.out;
}
