// Everything the library has, by the name it's written with, and where on the site it's described: for links from a signature or a comment
// to what they name, for a package's page in parts, and for the search, which is sent all of it as one file.
import type { ShikiTransformer } from "shiki";
import type { Element, ElementContent } from "hast";
import { calledAs, library, packages, type Entry } from "./library";

export const pageOf = (pkg: string) => `/library/${pkg}`;

// What a thing is called on its package's page, and its anchor there: `time.Instant` is `Instant`, and `time.Instant.parse` is `Instant.parse`. A package
// under another's is written with the last part of its name, as `admin.reads` for `queue/admin`'s.
export const shortName = (pkg: string, entry: Entry) => (entry.name.startsWith(calledAs(pkg) + ".") ? entry.name.slice(calledAs(pkg).length + 1) : entry.name);

// A comment's first sentence, for a line in a list: up to the first full stop that ends one, or all of a first line that has none, less
// a colon at its end that led to what's under it.
export function firstSentence(comment: string): string {
  const line = comment.split("\n")[0];
  const end = /\.(\s|$)/.exec(line);
  return end ? line.slice(0, end.index + 1) : line.replace(/:$/, "");
}

// A package's page, in the order it's read: what's drawn, then what's called, then the types it takes and gives, and the values it names.
export type Part = { title: string; id: string; entries: Entry[] };

// The prelude's types by what they're for, as it has more of them than a page can list as one part: it's every type there is without an
// import. `sloppy doc` doesn't say what each is for, so it's said here, as a package's shelf is in src/shelves.ts, and a type of the
// prelude that's in none of these stops the build.
const prelude = [
  { title: "Text and numbers", types: ["string", "Char", "Chars", "Graphemes", "NormalForm", "Bytes", "MutBytes", "bool", "int", "float", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32"] },
  { title: "Optionals and errors", types: ["Option", "Result", "Error", "Refusal"] },
  { title: "Collections", types: ["List", "MutList", "Range"] },
  { title: "Tasks", types: ["Scope", "Task", "Channel", "Recv"] },
  { title: "Time", types: ["Duration", "RoundingMode"] },
  { title: "Templates", types: ["StringTemplate", "RenderedTemplate", "TemplatePart", "HtmlTemplate"] },
  { title: "What a type can do", types: ["Marshal", "Ord", "Arithmetic", "Shown"] },
];

const slug = (title: string) => title.toLowerCase().replaceAll(" ", "-");

export function parts(pkg: string): Part[] {
  const entries = library(pkg).entries;
  const has = (entry: Entry) => entry.members.length > 0 || entry.kind === "type" || entry.kind === "interface" || entry.kind === "builtin";
  const types = entries.filter(has);
  const grouped =
    pkg === "prelude"
      ? prelude.map(group => ({ title: group.title, id: slug(group.title), entries: group.types.flatMap(name => types.filter(entry => entry.name === name)) }))
      : [{ title: "Types", id: "types", entries: types }];
  const all = [
    { title: "Components", id: "components", entries: entries.filter(entry => entry.kind === "component") },
    { title: "Functions", id: "functions", entries: entries.filter(entry => entry.kind === "fn" && !has(entry)) },
    ...grouped,
    { title: "Values", id: "values", entries: entries.filter(entry => entry.kind === "let") },
  ];
  if (pkg === "prelude") {
    const placed = new Set(prelude.flatMap(group => group.types));
    const missing = types.filter(entry => !placed.has(entry.name)).map(entry => entry.name);
    if (missing.length > 0) throw new Error(`src/names.ts puts ${missing.join(", ")} of the prelude in none of its parts`);
    const unknown = [...placed].filter(name => !types.some(entry => entry.name === name));
    if (unknown.length > 0) throw new Error(`src/names.ts has ${unknown.join(", ")}, which the prelude doesn't`);
  }
  const placed = all.reduce((sum, part) => sum + part.entries.length, 0);
  if (placed !== entries.length) throw new Error(`src/names.ts puts ${placed} of ${pkg}'s ${entries.length} things on its page: a kind it doesn't know`);
  return all.filter(part => part.entries.length > 0);
}

let everything: Map<string, string> | undefined;
// The names of types, which are all a bare name in a signature can be: one that isn't a type is a parameter's, as `text` in `fn html(text: string)`.
const types = new Set<string>();

// What a library names that's the prelude's underneath, as `html` names `Html`, and is written bare in a signature, as `collections`' and `sql`'s are.
const bare = new Set(["Html", "Redacted", "FieldChange", "NestedChange", "FieldPath", "Located"]);
const writtenBare = (pkg: string, entry: Entry) => pkg === "collections" || pkg === "sql" || pkg === "tasks" || pkg === "uuid" || bare.has(shortName(pkg, entry).split(".")[0]);

// Every name to its page and anchor. The prelude's, `collections`' and `sql`'s are written bare, and a package's own are written with it, as `time.Instant`.
function all(): Map<string, string> {
  if (everything) return everything;
  everything = new Map();
  for (const { name: pkg } of packages()) {
    everything.set(pkg, pageOf(pkg));
    for (const entry of library(pkg).entries)
      for (const each of [entry, ...entry.members]) {
        // `collections`' and `sql`'s are written bare too, as `Map<K, V>` and `Db`, wherever a signature has one, and so is the rest of what's the prelude's.
        // One of a package under another's is also by its whole path, as `queue/admin.Job`, as another package can end in the same word.
        const whole = calledAs(pkg) === pkg ? [] : [`${pkg}.${shortName(pkg, each)}`];
        for (const name of writtenBare(pkg, each) ? [each.name, shortName(pkg, each), ...whole] : [each.name, ...whole]) {
          if (!everything.has(name)) everything.set(name, `${pageOf(pkg)}#${shortName(pkg, each)}`);
          if (each.kind !== "fn" && each.kind !== "let") types.add(name);
        }
      }
  }
  return everything;
}

// Where what a comment in `pkg` writes as code is described, if it names something: `Instant` in time's page is `time.Instant`.
export function hrefOf(code: string, pkg: string): string | undefined {
  if (!/^[\w.]+$/.test(code)) return undefined;
  // `admin.Job` in a comment of `queue/admin` is its own.
  const own = code.startsWith(calledAs(pkg) + ".") ? all().get(`${pkg}.${code.slice(calledAs(pkg).length + 1)}`) : undefined;
  return all().get(`${pkg}.${code}`) ?? own ?? all().get(code);
}

// A signature's names as links to what they name, past its head: `fn time.Instant.until(self, other: time.Instant)` links the second
// `Instant` and not the first. A name is in a token of its own and what qualifies it ends the text before it, as `, other: time.`. A bare
// name is the package's own, as `Instant` is in time's, or else the prelude's or `sql`'s.
export function linkNames(pkg: string): ShikiTransformer {
  return {
    name: "sloppy-library-links",
    line(line) {
      all();
      let before = "";
      let head = true;
      line.children = line.children.map((child): ElementContent => {
        const text = textOf(child);
        const word = /^\s*([A-Za-z_]\w*)$/.exec(text)?.[1];
        const qualifier = /(\w+)\.$/.exec(before)?.[1];
        before += text;
        if (head) {
          head = !/[(=:{<]/.test(text);
          return child;
        }
        if (!word) return child;
        const isPackage = (name: string) => packages().some(each => calledAs(each.name) === name);
        // A type under one of the prelude's namespaces, as `fs.Info`, is written with it too.
        // `admin.Job` in a signature of `queue/admin` is its own, though another package ends in `admin` too.
        const own = `${pkg}.${word}`;
        const named = qualifier
          ? qualifier === calledAs(pkg) && types.has(own)
            ? own
            : isPackage(qualifier) || types.has(`${qualifier}.${word}`)
              ? `${qualifier}.${word}`
              : undefined
          : [own, word].find(name => types.has(name));
        const href = named && types.has(named) ? all().get(named) : undefined;
        return href ? { type: "element", tagName: "a", properties: { href }, children: [child] } : child;
      });
    },
  };
}

const textOf = (node: ElementContent): string =>
  node.type === "text" ? node.value : node.type === "element" ? (node as Element).children.map(textOf).join("") : "";

// What the search has to go on for the library: for each package and each thing in one, its name, its package, where it is, and a line
// of what it is. A package's own `pkg` is empty. See src/pages/search.json.ts for the rest of the site.
export function searchable(): { name: string; pkg: string; href: string; line: string }[] {
  const found = packages().map(each => ({ name: each.name, pkg: "", href: pageOf(each.name), line: firstSentence(each.summary) }));
  for (const { name: pkg } of packages())
    for (const entry of library(pkg).entries)
      for (const each of [entry, ...entry.members])
        found.push({ name: each.name, pkg, href: `${pageOf(pkg)}#${shortName(pkg, each)}`, line: firstSentence(each.comment.find(block => !block.code)?.text ?? "") });
  return found;
}
