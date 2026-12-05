// A second opinion on tests/yaml/conformance.tsv and whole documents, from the `yaml` package for Node, which reads YAML 1.2 by its core schema and passes
// the yaml-test-suite. Run as `node cross.mjs PATH/TO/node_modules/yaml conformance.tsv conformance.expect FILE...`: it reads each case and file, and says
// where that differs from what `conform.slop` made of it, which is the line in conformance.expect. A case with a fifth column is one where the two are
// known to differ, and is left out. A sixth is for a YAML 1.1 reader, which this isn't.
//
// Its other use is on what `conform rewrite` writes, which has no such columns: whatever `import std/yaml` writes has to read back the same here.
import { readFileSync } from "node:fs";
import { basename, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [, , module, casesPath, expectPath, ...files] = process.argv;
const YAML = await import(pathToFileURL(resolve(module, "dist/index.js")).href);

function unescaped(text) {
  const out = [];
  text = Array.from(text); // by character, not by half of one
  for (let at = 0; at < text.length; ) {
    const c = text[at];
    if (c !== "\\") {
      out.push(...Buffer.from(c));
      at += 1;
    } else if (text[at + 1] === "x") {
      out.push(parseInt(text[at + 2] + text[at + 3], 16));
      at += 4;
    } else {
      out.push(...Buffer.from({ n: "\n", r: "\r", t: "\t", "\\": "\\" }[text[at + 1]]));
      at += 2;
    }
  }
  return Buffer.from(out).toString("utf8");
}

// A number as something to compare: one JSON has, or the name of one it hasn't.
function plain(value) {
  if (typeof value === "number" && !Number.isFinite(value)) return { "!!float": Number.isNaN(value) ? ".nan" : value > 0 ? ".inf" : "-.inf" };
  if (typeof value === "bigint") return Number(value);
  if (Array.isArray(value)) return value.map(plain);
  if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, plain(item)]));
  return value;
}

function theirs(text) {
  const documents = YAML.parseAllDocuments(text, { version: "1.2", schema: "core", merge: true, uniqueKeys: true, strict: true });
  if (documents.empty) return [];
  if (documents.some((d) => d.errors.length > 0)) return null;
  return documents.map((d) => plain(d.toJS({ maxAliasCount: -1 })));
}

function same(a, b) {
  if (typeof a === "number" && typeof b === "number") return a === b || Math.abs(a - b) <= 1e-9 * Math.abs(a);
  if (Array.isArray(a) || Array.isArray(b)) return Array.isArray(a) && Array.isArray(b) && a.length === b.length && a.every((item, i) => same(item, b[i]));
  if (a && b && typeof a === "object" && typeof b === "object") {
    const keys = Object.keys(a);
    return keys.length === Object.keys(b).length && keys.every((key) => key in b && same(a[key], b[key]));
  }
  return a === b;
}

const expected = new Map();
for (const line of readFileSync(expectPath, "utf8").split("\n")) {
  const colon = line.indexOf(": ");
  if (colon > 0) expected.set(line.slice(0, colon), line.slice(colon + 2));
}

let read = 0;
let refused = 0;
let skipped = 0;
let differ = 0;
function compare(name, text) {
  const ours = expected.get(name);
  if (ours === undefined) {
    console.log(`${name}: isn't in ${expectPath}`);
    differ += 1;
    return;
  }
  let said;
  try {
    said = theirs(text);
  } catch (e) {
    said = null;
  }
  const oursRead = ours.startsWith("ok ");
  if (said === null && !oursRead) {
    refused += 1;
  } else if (said !== null && oursRead && same(JSON.parse(ours.slice(3)), said)) {
    read += 1;
  } else {
    differ += 1;
    console.log(`${name}: DIFFERS\n  ours:   ${ours}\n  theirs: ${said === null ? "invalid" : "ok " + JSON.stringify(said)}`);
  }
}

for (const line of readFileSync(casesPath, "utf8").split("\n")) {
  if (line === "" || line.startsWith("#")) continue;
  const cells = line.split("\t");
  if (cells[4]) {
    skipped += 1;
    continue;
  }
  compare(cells[1], unescaped(cells[3]));
}
for (const file of files) compare(basename(file), readFileSync(file, "utf8"));
console.log(`${read} read as the same documents, ${refused} refused by both, ${skipped} left out as known differences, ${differ} differ`);
process.exit(differ > 0 ? 1 : 0);
