// A sample and what the compiler says of it, asked at build time, so a page can't show output a program doesn't give.
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { resolve } from "node:path";
import type { Answer, Problem } from "./compiler";
import { ask, made } from "./native";
import type { Made } from "./native";

// `beside` is what's in `NAME.files/` for `NAME.slop`: the files a program has beside it, as one that a package is made from. `made` is
// those packages, as the compiler made them here.
export type Sample = { file: string; code: string; answer: Answer; beside?: Record<string, string>; made?: Made[] };

// Asked once for each text a file has had: several pages show the same sample, and each asking is a dozen runs of the compiler.
const asked = new Map<string, Sample>();

export function sample(file: string): Sample {
  const code = readFileSync(resolve("src/samples", file), "utf8").trimEnd();
  const dir = resolve("src/samples", file.replace(/\.slop$/, ".files"));
  const beside = existsSync(dir) ? Object.fromEntries(readdirSync(dir).map(name => [name, readFileSync(resolve(dir, name), "utf8")])) : undefined;
  const key = file + "\n" + code + "\n" + JSON.stringify(beside ?? {});
  let found = asked.get(key);
  if (found === undefined) {
    found = beside === undefined ? { file, code, answer: ask(code, true, file) } : { file, code, answer: ask(code, true, file, beside), beside, made: made(code, file, beside) };
    asked.set(key, found);
  }
  return found;
}

// A few lines of a sample, from the first that starts with `from`, with what they're indented by taken off. The lines are the file's
// own, so a card can't show code the sample doesn't have: it's an error here if the line has gone.
export function excerpt(file: string, from: string, count: number): string {
  return excerptWith(file, from, count).code;
}

// The same, with what the compiler said of those lines, placed where they are in the excerpt: a card that's there for a mistake shows
// it as one.
export function excerptWith(file: string, from: string, count: number): { code: string; problems: Problem[] } {
  const lines = readFileSync(resolve("src/samples", file), "utf8").split("\n");
  const first = lines.findIndex(line => line.trimStart().startsWith(from));
  if (first < 0) throw new Error(`src/samples/${file} has no line that starts with \`${from}\``);
  const taken = lines.slice(first, first + count);
  const indent = Math.min(...taken.filter(line => line.trim() !== "").map(line => line.length - line.trimStart().length));
  const problems = sample(file)
    .answer.problems.filter(problem => problem.line > first && problem.line <= first + count)
    .map(problem => ({ ...problem, line: problem.line - first, column: problem.column - indent }));
  return { code: taken.map(line => line.slice(indent)).join("\n"), problems };
}
