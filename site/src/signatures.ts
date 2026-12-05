// A signature as a library page shows it. A short one stays on its line. A long one, or one whose parameters or fields say what they're for,
// has one to a line, as a long one is written, and each that says something has that beside it, or under it where there's no room: see the
// library's part of site.css. `sloppy doc` prints a signature on one line, so the lines are made here, and an `Entry`'s parts are what's said.
import type { ShikiTransformer } from "shiki";
import type { ElementContent } from "hast";
import type { Part } from "./library";
import { hrefOf } from "./names";

// Longer than this and it's one to a line, as it wouldn't fit across the page in one.
const LONG = 90;

// Where the list in a signature is: the parameters of a function or a component, or the fields of a record type, and nothing else's,
// as a union's variants have brackets of their own, and `variants` lays those out. A `>` in `=>` is part of an arrow, and what's in a string is left alone.
function list(signature: string, kind: string): { open: number; close: number } | undefined {
  const brace = /^(opaque |mutable )?type [^=]+= \{/.exec(signature);
  const open = kind === "type" ? (brace ? brace[0].length - 1 : -1) : kind === "fn" || kind === "component" ? signature.indexOf("(") : -1;
  if (open < 0) return undefined;
  let depth = 0;
  let quoted = false;
  for (let at = open; at < signature.length; at++) {
    const char = signature[at];
    if (char === '"' && signature[at - 1] !== "\\") quoted = !quoted;
    if (quoted) continue;
    if ("([{<".includes(char)) depth++;
    else if (")]}".includes(char) || (char === ">" && signature[at - 1] !== "=")) depth--;
    if (depth === 0) return { open, close: at };
  }
  return undefined;
}

// What's between commas at the top of the list, each as it's written.
function split(inside: string): string[] {
  const items: string[] = [];
  let depth = 0;
  let quoted = false;
  let from = 0;
  for (let at = 0; at < inside.length; at++) {
    const char = inside[at];
    if (char === '"' && inside[at - 1] !== "\\") quoted = !quoted;
    if (quoted) continue;
    if ("([{<".includes(char)) depth++;
    else if (")]}".includes(char) || (char === ">" && inside[at - 1] !== "=")) depth--;
    else if (char === "," && depth === 0) {
      items.push(inside.slice(from, at).trim());
      from = at + 1;
    }
  }
  items.push(inside.slice(from).trim());
  return items.filter(item => item !== "");
}

// A union's variants, one to a line, each after its `|`, as a long one is written. A `|` inside a variant's brackets is part of it.
function variants(signature: string): string | undefined {
  const head = /^(opaque |mutable )?type [^=]+= \| /.exec(signature);
  if (!head) return undefined;
  const lines: string[] = [];
  let depth = 0;
  let quoted = false;
  let from = head[0].length;
  for (let at = from; at < signature.length; at++) {
    const char = signature[at];
    if (char === '"' && signature[at - 1] !== "\\") quoted = !quoted;
    if (quoted) continue;
    if ("([{<".includes(char)) depth++;
    else if (")]}".includes(char) || (char === ">" && signature[at - 1] !== "=")) depth--;
    else if (depth === 0 && signature.startsWith(" | ", at)) {
      lines.push(signature.slice(from, at));
      from = at + 3;
    }
  }
  lines.push(signature.slice(from));
  return `${signature.slice(0, head[0].length - 3)}\n${lines.map(line => `  | ${line}`).join("\n")}`;
}

export function laidOut(signature: string, parts: Part[], kind: string): string {
  if (parts.length === 0 && signature.length <= LONG) return signature;
  const union = kind === "type" ? variants(signature) : undefined;
  if (union) return union;
  const found = list(signature, kind);
  if (!found) return signature;
  const items = split(signature.slice(found.open + 1, found.close));
  if (items.length < 2 && parts.length === 0) return signature;
  return `${signature.slice(0, found.open + 1)}\n${items.map(item => `  ${item},`).join("\n")}\n${signature.slice(found.close)}`;
}

// How wide the code is beside what's said: as wide as its longest line, up to a point, as what's said wants the room.
export const codeWidth = (laid: string) => `${Math.min(Math.max(...laid.split("\n").map(line => line.length)), 34) + 2}ch`;

// What's said of a part, as nodes in the signature's code: its words, with what's between backquotes as code, which links to what it names.
function said(text: string, pkg: string): ElementContent[] {
  return text.split("`").map((piece, at): ElementContent => {
    if (at % 2 === 0) return { type: "text", value: piece };
    const code: ElementContent = { type: "element", tagName: "code", properties: {}, children: [{ type: "text", value: piece }] };
    const href = hrefOf(piece, pkg);
    return href ? { type: "element", tagName: "a", properties: { href }, children: [code] } : code;
  });
}

const textOf = (nodes: ElementContent[]): string =>
  nodes.map(node => (node.type === "text" ? node.value : node.type === "element" ? textOf(node.children as ElementContent[]) : "")).join("");

// Each line that's a part that says something gets what it says after its code. Every line's code is in a span of its own, so the two can
// be laid out side by side.
export function woven(parts: Part[], pkg: string): ShikiTransformer {
  return {
    name: "sloppy-woven-parts",
    line(line) {
      const name = /^\s+(?:var\s+)?(\w+)\s*:/.exec(textOf(line.children as ElementContent[]))?.[1];
      const part = name ? parts.find(each => each.name === name) : undefined;
      const code: ElementContent = { type: "element", tagName: "span", properties: { class: "code" }, children: line.children as ElementContent[] };
      line.children = part ? [code, { type: "element", tagName: "span", properties: { class: "said" }, children: said(part.comment, pkg) }] : [code];
    },
  };
}
