// How an answer reads, the same on a built page and in the editor.
import type { Answer } from "./compiler";

export const status = (answer: Answer) =>
  answer.problems.length === 0 ? "No problems" : answer.problems.length === 1 ? "1 problem" : `${answer.problems.length} problems`;

export const title = (answer: Answer) => (answer.problems.length > 0 ? "Problems" : "Output");

// What the compiler said, as text: for a block in a page of docs that's there for its mistake.
export const said = (answer: Answer) =>
  answer.problems.length > 0
    ? answer.problems.map(p => `${p.line}:${p.column} ${p.message}` + (p.help ? `\n  help: ${p.help}` : "")).join("\n\n")
    : (answer.output ?? "");

// A line the compiler wrote, in pieces: what's between backquotes is code, and the rest is said of it.
export const coded = (line: string) => line.split("`").map((text, at) => ({ text, code: at % 2 === 1 }));

// What a run printed, in pieces that say what each is, so that a test run reads at a glance: which passed, which didn't, where, and
// the labels of what an assertion saw. It's told by the shape of `sloppy test`'s own lines, so only a file of tests is read this way:
// a program is free to print `ok` and mean nothing by it.
export type Piece = { text: string; as?: "ok" | "bad" | "dim" | "strong" };

export function pieces(output: string, tests: boolean): Piece[] {
  if (!tests) return [{ text: output }];
  const out: Piece[] = [];
  const lines = output.split("\n");
  lines.forEach((line, at) => {
    const end = at < lines.length - 1 ? "\n" : "";
    let found: RegExpMatchArray | null;
    if ((found = line.match(/^(ok)(\s+.*)$/))) out.push({ text: found[1], as: "ok" }, { text: found[2] + end });
    else if ((found = line.match(/^(FAILED)(\s+.*)$/))) out.push({ text: found[1], as: "bad" }, { text: found[2] + end, as: "strong" });
    else if ((found = line.match(/^(\d+ passed)(, )(\d+ failed)(.*)$/)))
      out.push({ text: found[1], as: found[1].startsWith("0 ") ? "dim" : "ok" }, { text: found[2], as: "dim" }, { text: found[3], as: found[3].startsWith("0 ") ? "dim" : "bad" }, { text: found[4] + end });
    else if ((found = line.match(/^(\S+\.slop:\d+: )(assertion failed|panic)(: )(.*)$/)))
      out.push({ text: found[1], as: "dim" }, { text: found[2], as: "bad" }, { text: found[3], as: "dim" }, { text: found[4] + end, as: "strong" });
    else if ((found = line.match(/^(\s+(?:left|right|case):)(.*)$/))) out.push({ text: found[1], as: "dim" }, { text: found[2] + end });
    else out.push({ text: line + end });
  });
  return out;
}
