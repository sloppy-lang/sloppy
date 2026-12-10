// The library's pages, made of what `sloppy doc` prints each time the site is built, so they say what this compiler has and nothing else.
// What's in a package, with each signature and comment, is `doc --machine NAME`. A package's own few paragraphs, and the list of
// packages, are only in what `doc` prints for a reader, so those are read from that, and a shape this doesn't know is an error.
import { printed } from "./native";

// What a package says of itself before what's in it, and what a comment says: prose, and code it shows.
export type Block = { code: boolean; text: string };
// A parameter or a field that says what it's for, as its own line of `--machine` has it: `checks: List<Check> = []` and what's said of it.
export type Part = { kind: "param" | "field"; name: string; signature: string; comment: string };
export type Entry = { kind: string; name: string; signature: string; comment: Block[]; members: Entry[]; parts: Part[] };
export type Package = { name: string; summary: string; first: string; intro: Block[]; entries: Entry[] };

let listed: { name: string; summary: string }[] | undefined;

// `sloppy doc`: what's always there, as `Always there, with no import (`sloppy doc prelude`):`, and then a line for each library, by its name after
// `std/`, which for one under another's is a path, as `queue/admin`.
export function packages(): { name: string; summary: string }[] {
  if (listed) return listed;
  const found: { name: string; summary: string }[] = [];
  for (const line of printed(["doc"]).split("\n")) {
    const always = /^(\S.*) \(`sloppy doc (\w+)`\):$/.exec(line);
    const library = /^  (\w+(?:\/\w+)*): (.+)$/.exec(line);
    if (always) found.push({ name: always[2], summary: always[1] });
    else if (library && !/^(types|functions|methods on)$/.test(library[1])) found.push({ name: library[1], summary: library[2] });
  }
  if (found.length < 3) throw new Error("`sloppy doc` doesn't list its packages the way src/library.ts reads them");
  return (listed = found);
}

// A field of `--machine`, which writes a line break as `\n` and a backslash as two.
const plain = (text: string) => text.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));

// What `doc` prints has only the line breaks that are meant: an empty line between paragraphs, and a line for each line of a sample,
// which starts with two spaces, and for each item of a list. So nothing here joins lines or guesses which to keep.
function blocks(lines: string[]): Block[] {
  const found: Block[] = [];
  let gap = false;
  for (const line of lines) {
    if (line === "") {
      gap = true;
      continue;
    }
    const code = line.startsWith("  ");
    const text = code ? line.slice(2) : line;
    const last = found.at(-1);
    // A blank line ends a paragraph, and is only a blank line in code.
    if (last && last.code === code && (code || !gap)) last.text += (gap ? "\n\n" : "\n") + text;
    else found.push({ code, text });
    gap = false;
  }
  return found;
}

// What a comment says, as sentences. Many are written as what follows the name, `writes the text and a line break to stdout`, which is
// right beside the name at a terminal and reads as a scrap under a signature on a page. So each paragraph starts with a capital, unless
// it starts with code, and ends with a full stop, unless it ends with something already or leads into the code under it.
function sentences(comment: Block[]): Block[] {
  return comment.map(block => {
    if (block.code) return block;
    let text = block.text.replace(/^[a-z]/, first => first.toUpperCase());
    if (/[\w`)\]"']$/.test(text)) text += ".";
    return { code: false, text };
  });
}

const made = new Map<string, Package>();

// What a program calls a package, and what its things are named with: the last part of its name, as `admin` for `queue/admin`.
export const calledAs = (pkg: string) => pkg.slice(pkg.lastIndexOf("/") + 1);

export function library(name: string): Package {
  const had = made.get(name);
  if (had) return had;
  const summary = packages().find(each => each.name === name)?.summary ?? "";
  const entries: Entry[] = [];
  const owners = new Map<string, Entry>();
  // Everything by its whole name, members too, for what a parameter's or a field's line is under.
  const named = new Map<string, Entry>();
  for (const line of printed(["doc", "--machine", name]).split("\n")) {
    const [doc, kind, full, signature, , , , comment = ""] = line.split("\t");
    if (doc !== "doc") continue;
    if (kind === "param" || kind === "field") {
      const owner = named.get(full.slice(0, full.lastIndexOf(".")));
      if (!owner) throw new Error(`\`sloppy doc --machine ${name}\` has a ${kind} line for ${full} before what it's in`);
      owner.parts.push({ kind, name: full.slice(full.lastIndexOf(".") + 1), signature: plain(signature), comment: plain(comment) });
      continue;
    }
    const entry: Entry = { kind, name: full, signature: plain(signature), comment: sentences(blocks(plain(comment).split("\n"))), members: [], parts: [] };
    named.set(full, entry);
    // `time.Instant.parse` is under `time.Instant`, and `string.slice` under `string`, whose own line comes before it.
    const called = calledAs(name) + ".";
    const within = full.startsWith(called) ? full.slice(called.length) : full;
    const owner = within.includes(".") ? full.slice(0, full.lastIndexOf(".")) : undefined;
    if (owner === undefined) {
      entries.push(entry);
      owners.set(full, entry);
      continue;
    }
    // A type the compiler has built in is on its line by its bare name, as `Decimal`, and its methods by the package's, as
    // `decimal.Decimal.parse`.
    let under = owners.get(owner) ?? (owner.startsWith(called) ? owners.get(owner.slice(called.length)) : undefined);
    if (under === undefined) {
      under = { kind: "builtin", name: owner, signature: "", comment: [], members: [], parts: [] };
      entries.push(under);
      owners.set(owner, under);
    }
    under.members.push(entry);
    // A type under a namespace, as `fs.Info` under `fs`, has members of its own.
    if (kind === "type") owners.set(full, entry);
  }
  // What comes before the first thing in it, in what `doc NAME` prints: a first line, then paragraphs, with code indented by two. A
  // package with nothing of its own to list, as `gherkin`, whose `step` is the compiler's, is only that.
  const lines = printed(["doc", name]).split("\n");
  if (entries.length === 0 && lines.filter(line => line.trim() !== "").length < 2) throw new Error(`\`sloppy doc ${name}\` has nothing in it`);
  const end = entries.length === 0 ? lines.length : lines.findIndex(line => line !== "" && entries[0].signature !== "" && line.startsWith(entries[0].signature.split("\n")[0].slice(0, 40)));
  const whole = { name, summary, first: lines[0], intro: blocks(lines.slice(1, end < 0 ? 1 : end)), entries };
  made.set(name, whole);
  return whole;
}
