// What the page wants to know of a program, worked out from what the compiler's commands say. It's the same whichever compiler answers:
// the native one, for a build and under `astro dev`, or the one that's WebAssembly, in a worker in the page.
import type { Answer, Field, Problem, Query, Table, Types } from "./compiler";

// A compiler. `sloppy` is one command over some files, by name, and gives back what it wrote to standard output, and to standard error
// if it keeps that. `run` is there only for one that can run a program: what it printed on both streams, in order.
export type Tool = {
  sloppy(args: string[], files: Record<string, string>, stdin?: string): { out: string; err?: string; exit: number };
  run?(file: string, code: string, beside?: Files): { out: string; exit: number };
};

// What's beside a program, by name: a file it reads, or that a package is made from when it's built.
export type Files = Record<string, string>;

// A file of tests, which `sloppy test` runs and `sloppy run` has nothing to do with.
export const isTest = (file: string) => file.endsWith("_test.slop");

// What `hover --machine` says of one place: `hover`, a kind, a name, what an editor shows as code, and then what its comment says. A
// line break in either is written `\n`, as an answer is one line.
function hoveredWith(tool: Tool, files: Record<string, string>, file: string, line: number, column: number): { text?: string; doc?: string } {
  const [kind, , , text, doc] = tool.sloppy(["hover", "--machine", `${file}:${line}:${column}`], files).out.split("\n")[0].split("\t");
  return kind === "hover" ? { text: text.replaceAll("\\n", "\n"), doc: doc ? doc.replaceAll("\\n", "\n") : undefined } : {};
}

const hovered = (tool: Tool, files: Record<string, string>, file: string, line: number, column: number) => hoveredWith(tool, files, file, line, column).text;

// A line of `check --machine` is: severity, file, line, column, length, message, help, kind, fix. The file is a whole path, and only
// one beside the program is named.
function problems(text: string, program: string): Problem[] {
  return text
    .split("\n")
    .filter(line => line.startsWith("error\t") || line.startsWith("warning\t"))
    .map(line => {
      const [, path, at, column, length, message, help] = line.split("\t");
      const file = path.split("/").pop();
      return { line: Number(at), column: Number(column), length: Number(length), message, help, ...(file && file !== program ? { file } : {}) };
    });
}

/*
What a program's queries take and give, and its tables' columns. The compiler has no command for this yet, so it's put together from what
it has: `hover` inside a query says its type, and on a `${...}` value says that value's. A table's column types are a query's too, a
`select *` in a function added after the program. Where queries and tables are is found by reading the text, which a `}` in a string
inside a query, or an `alter table`, would get wrong. A command of the compiler's own should replace all of it.
*/
const position = (code: string, offset: number) => {
  const before = code.slice(0, offset).split("\n");
  return { line: before.length, column: before[before.length - 1].length + 1 };
};

function closing(code: string, open: number, pair: string): number {
  let depth = 0;
  for (let at = open; at < code.length; at++) {
    if (code[at] === pair[0]) depth++;
    else if (code[at] === pair[1] && --depth === 0) return at;
  }
  return -1;
}

function parts(text: string): string[] {
  const found: string[] = [];
  let depth = 0;
  let from = 0;
  for (let at = 0; at < text.length; at++) {
    if ("{<(".includes(text[at])) depth++;
    else if ("}>)".includes(text[at])) depth--;
    else if (text[at] === "," && depth === 0) {
      found.push(text.slice(from, at));
      from = at + 1;
    }
  }
  found.push(text.slice(from));
  return found.map(part => part.trim()).filter(part => part !== "");
}

// `Result<List<{ title: string, year: int? }>, DbError>` is rows of `title` and `year`, and `Result<int, DbError>` is one value.
function gives(type: string): Field[] {
  let inner = type.trim();
  if (inner.startsWith("Result<")) inner = parts(inner.slice(7, -1))[0];
  if (inner.startsWith("List<")) inner = inner.slice(5, -1).trim();
  const record = inner.endsWith("?") ? inner.slice(0, -1) : inner;
  if (!record.startsWith("{")) return [{ name: "", type: inner }];
  return parts(record.slice(1, -1)).map(field => {
    const colon = field.indexOf(":");
    return { name: field.slice(0, colon).trim(), type: field.slice(colon + 1).trim() };
  });
}

function types(tool: Tool, code: string, as: string, beside: Files): Types | undefined {
  const tables: Table[] = [];
  // The database each table is in, by the name of its type: `Db` for a schema with none.
  const on: string[] = [];
  // `schema sqlite {`, or with a name, `schema Notes sqlite {`, which is then the type its queries are asked of.
  for (const schema of code.matchAll(/^(?:pub\s+)?schema\s+(?:([A-Z]\w*)\s+)?sqlite\b[^{"]*\{/gm)) {
    const end = closing(code, schema.index + schema[0].length - 1, "{}");
    const body = code.slice(schema.index, end);
    for (const table of body.matchAll(/create\s+table\s+(?:if\s+not\s+exists\s+)?(\w+)\s*\(/gi)) {
      const open = schema.index + table.index + table[0].length - 1;
      const columns = parts(code.slice(open + 1, closing(code, open, "()")))
        .filter(column => !/^(primary|foreign|unique|check|constraint)\b/i.test(column))
        .map(column => {
          // Its name, then its type up to what constrains it: `price text(10, 2) collate decimal not null` is `text(10, 2) collate decimal`.
          const name = column.split(/\s+/, 1)[0];
          const rest = ` ${column.slice(name.length).trim()}`;
          const cut = rest.search(/\s(?:constraint|primary|not|null|unique|check|default|references|generated|as)\b/i);
          return { name, sql: (cut < 0 ? rest : rest.slice(0, cut)).trim().replace(/\s+/g, " "), type: "" };
        });
      tables.push({ name: table[1], line: position(code, schema.index + table.index).line, columns });
      on.push(schema[1] ?? "Db");
    }
  }

  const probes = tables.map((table, at) => `\nfn __types_${at}(db: ${on[at]}) {\n  return db.sql { select * from ${table.name} }\n}\n`);
  // Named as the program is, so a file of tests is still one, and alone in its directory: two files with no `main` there are one
  // package to an editor's questions, and the program beside its own copy is everything declared twice.
  const probed = "types_" + as;
  const files = { ...beside, [probed]: code + "\n" + probes.join("") };
  const hover = (line: number, column: number) => {
    const text = hovered(tool, files, probed, line, column);
    // `<error>` is the type of a query with a mistake in it.
    return text !== undefined && !text.includes("<error>") ? text : undefined;
  };

  let at = code.split("\n").length + 1;
  for (const table of tables) {
    const text = hover(at + 2, 22);
    if (text === undefined) return undefined;
    const found = gives(text.replace(/^query: /, ""));
    for (const column of table.columns) column.type = found.find(field => field.name === column.name)?.type ?? "";
    at += 4;
  }

  const queries: Query[] = [];
  for (const query of code.matchAll(/\.sql\s*\{/g)) {
    const open = query.index + query[0].length - 1;
    const end = closing(code, open, "{}");
    if (end < 0) return undefined;
    const body = code.slice(open + 1, end);
    const start = open + 1 + body.search(/\S/);
    const here = position(code, start);
    const text = hover(here.line, here.column);
    if (text === undefined) return undefined;
    const takes: Field[] = [];
    for (const value of body.matchAll(/\$\{\s*([^}]+?)\s*\}/g)) {
      const where = position(code, open + 1 + value.index + value[0].indexOf(value[1]));
      const said = hover(where.line, where.column) ?? "";
      takes.push({ name: value[1], type: said.includes(": ") ? said.slice(said.lastIndexOf(": ") + 2) : said });
    }
    const words = body.trim().split(/\s+/);
    const table = body.match(/\b(?:from|into|update)\s+(\w+)/i)?.[1] ?? "";
    const verb = words[0].toLowerCase();
    const short = verb === "select" ? `select … from ${table}` : verb === "insert" ? `insert into ${table}` : verb === "delete" ? `delete from ${table}` : `${verb} ${table}`;
    queries.push({ text: short.trim(), line: position(code, query.index).line, takes, gives: gives(text.replace(/^query: /, "")) });
  }
  return { queries, tables };
}

// A check, and whether the program is one that can be run: no mistakes, and no warnings either.
function checked(tool: Tool, code: string, file: string, beside: Files) {
  const said = tool.sloppy(["check", "--machine", file], { ...beside, [file]: code });
  const found = problems(said.out, file);
  return { found, good: found.length === 0 && said.exit === 0 };
}

export function ask(tool: Tool, code: string, run: boolean, file = "main.slop", beside: Files = {}): Answer {
  const { found, good } = checked(tool, code, file, beside);
  const about = { problems: found, types: types(tool, code, file, beside) };
  if (!good || !run || tool.run === undefined) return about;
  const started = performance.now();
  const ran = tool.run(file, code, beside);
  return { ...about, output: ran.out.trimEnd(), exit: ran.exit, ms: Math.round(performance.now() - started) };
}

// The same check, and then the program as C, or its tests as the program that runs them, for a page that compiles and runs it itself. Without `c`, the answer is all there is to show.
// It says nothing of the program's types, which is several more runs of the compiler and is what `ask` is for: this is between Run and
// the output.
// With `sigs`, the program as LLVM IR where the compiler can write it so (`ll`), and as C where it says it can't yet.
export function emit(tool: Tool, code: string, file: string, beside: Files = {}, sigs?: string): { answer: Answer; c?: string; ll?: string } {
  const { found, good } = checked(tool, code, file, beside);
  if (!good) return { answer: { problems: found } };
  if (sigs !== undefined) {
    const text = tool.sloppy(["emit-ll", "--c-sigs", ".c-sigs.ll", ...(isTest(file) ? ["--tests"] : []), file], { ...beside, [file]: code, ".c-sigs.ll": sigs });
    if (text.exit === 0) return { answer: { problems: found }, ll: text.out };
    // It left a program of rules for the page to run (EMIT_LL_WAITING), and is asked again once that's answered.
    if (text.exit === EMIT_LL_WAITING) return { answer: { problems: found } };
    if (!(text.err ?? "").includes("unsupported")) return { answer: { problems: found, output: (text.err ?? "").trimEnd(), exit: text.exit } };
  }
  const made = tool.sloppy(isTest(file) ? ["emit-c", "--tests", file] : ["emit-c", file], { ...beside, [file]: code });
  if (made.exit === 0) return { answer: { problems: found }, c: made.out };
  return { answer: { problems: found, output: (made.err ?? "").trimEnd(), exit: made.exit } };
}

// What `emit-ll` ends with when it has left a program of rules to run first: see emit_ll.odin.
const EMIT_LL_WAITING = 3;

// The program that makes a package, which `path` is in the rules' directory: as LLVM IR with `sigs`, where the compiler can write it so,
// and otherwise as C.
export function maker(tool: Tool, path: string, sigs?: string): { c?: string; ll?: string; failed?: string } {
  if (sigs !== undefined) {
    const text = tool.sloppy(["emit-ll", "--c-sigs", ".c-sigs.ll", path], { ".c-sigs.ll": sigs });
    if (text.exit === 0) return { ll: text.out };
    if (text.exit === EMIT_LL_WAITING) return {};
    if (!(text.err ?? "").includes("unsupported")) return { failed: (text.err ?? "").trim() || "the program that makes it didn't compile" };
  }
  const emitted = tool.sloppy(["emit-c", path], {});
  return emitted.exit === 0 ? { c: emitted.out } : { failed: (emitted.err ?? "").trim() || "the program that makes it didn't compile" };
}

export function hover(tool: Tool, code: string, file: string, line: number, column: number, beside: Files = {}): { text?: string; doc?: string } {
  return hoveredWith(tool, { ...beside, [file]: code }, file, line, column);
}

export function format(tool: Tool, code: string): { code?: string } {
  const formatted = tool.sloppy(["fmt", "-"], {}, code);
  return formatted.exit === 0 ? { code: formatted.out } : {};
}
