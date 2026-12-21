// Programs run in the built site, in a headless Chrome: dist/ served as plain files on loopback, and the playground driven as a reader
// would drive it. Run it through run.sh, which gives it a clean environment. Every check either passes or is counted, and the sizes and
// times it measured are printed at the end.
//
// What the page prints is held to the native compiler: for the examples and the samples in the docs, to what it printed when the site
// was built, which is in the page, and for the programs written here, to `compiler/build/sloppy run` on this machine, or `sloppy test` for a file of tests.
//
//   tests/run.sh                         every check
//   tests/run.sh --sizes                 and what a first visit fetches, compressed, which takes a few minutes
//   tests/run.sh --gzip                  with a host that compresses what it sends
//   tests/run.sh --rules                 only the rules that call a function, which the page asks before a run as the native compiler does
//   tests/run.sh --table                 only the program with a file beside it, which a package is made from
//   tests/run.sh --gherkin               only the steps with a `.feature` file beside them
//   tests/run.sh --vim                   Vim keys in the playground and on cards
//   tests/run.sh --warnings              only a program with warnings, of what `build` can't make yet
//   tests/run.sh --programs FILE...      only these programs, each run in the page and natively, which have to agree. One named
//                                        `_test.slop` is a file of tests
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { brotliCompressSync, constants, gzipSync } from "node:zlib";
import { chromium } from "playwright-core";
import { serve } from "./serve.mjs";

const site = resolve(import.meta.dirname, "..");
const scratch = resolve(site, ".astro/tests");
const sloppy = resolve(site, "../compiler/build/sloppy");
const sizes = process.argv.includes("--sizes");
const programs = process.argv.includes("--programs") ? process.argv.slice(process.argv.indexOf("--programs") + 1) : [];

let failed = 0;
const pass = what => console.log(`ok    ${what}`);
const fail = (what, why) => (failed++, console.log(`FAIL  ${what}\n      ${String(why).replaceAll("\n", "\n      ")}`));
const same = (what, got, wanted) => (got === wanted ? pass(what) : fail(what, `got    ${JSON.stringify(got)}\nwanted ${JSON.stringify(wanted)}`));
const holds = (what, good, why = "") => (good ? pass(what) : fail(what, why));

// What the native compiler makes of a program: both streams as one, as the site's build asks it.
function native(code, file, beside = {}) {
  mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(resolve(scratch, "p-"));
  try {
    for (const [name, text] of Object.entries(beside)) writeFileSync(resolve(dir, name), text);
    writeFileSync(resolve(dir, file), code);
    // A file of tests is run with standard output a line at a time, as it is at a terminal: into a pipe, what a test printed comes after
    // what's said of an assertion it then failed, which is on the other stream. The page has the order they were written in.
    const command = file.endsWith("_test.slop") ? ["stdbuf", "-oL", sloppy, "test", file] : [sloppy, "run", file];
    const ran = spawnSync("sh", ["-c", 'exec "$@" 2>&1', "sh", ...command], { cwd: dir, encoding: "utf8", timeout: 60_000 });
    if (ran.error) throw ran.error;
    return { output: ran.stdout.trimEnd(), exit: ran.status };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const profile = resolve(scratch, "profile");
rmSync(profile, { recursive: true, force: true });
// The toolchain at 40 MB a second, so that there's something to watch arrive. `--gzip` has the host compress what it sends.
const server = await serve({ gzip: process.argv.includes("--gzip"), pace: 40e6 });
const browser = await chromium.launchPersistentContext(profile, { executablePath: process.env.CHROME, headless: true, viewport: { width: 1440, height: 900 } });
// How many files the toolchain is in, as toolchain.sh cut it, and the table of what the runtime's C takes.
const pieces =
  Object.values(JSON.parse(readFileSync(resolve(site, "dist/toolchain/toolchain.json"), "utf8")))
    .filter(part => typeof part === "object")
    .reduce((sum, part) => sum + part.files.length, 0) + 1;
const toolchain = () => server.sent.filter(each => each.path.startsWith("/toolchain/") && each.path !== "/toolchain/toolchain.json");
const complaints = [];

async function open(path, context = browser) {
  const page = await context.newPage();
  page.on("console", said => said.type() === "error" && complaints.push(`${path}: ${said.text()}`));
  page.on("pageerror", error => complaints.push(`${path}: ${error.message}`));
  await page.goto(server.url + path, { waitUntil: "networkidle" });
  await page.waitForSelector(".cm-editor");
  return page;
}

// The playground's parts, as a reader sees them.
const button = page => page.locator(".tools .run");
// What the button says, without the keys that press it (`<kbd>`).
const label = page => button(page).evaluate(run => [...run.childNodes].filter(node => node.nodeName !== "KBD").map(node => node.textContent).join("").trim());
const shown = page =>
  page.evaluate(() => ({
    output: document.querySelector(".panel pre, .panel .problems")?.innerText,
    meta: document.querySelector(".panel .meta")?.innerText,
    status: document.querySelector(".tools .status")?.innerText,
    tab: document.querySelector('.panel .tabs button[aria-selected="true"]')?.innerText,
  }));
const exit = meta => (meta === undefined ? undefined : Number(/^exit (\d+)/.exec(meta)?.[1]));

async function write(page, code) {
  await page.locator(".cm-content").click();
  await page.keyboard.press("Control+a");
  await page.keyboard.insertText(code);
}

// Whether nothing is running: the button is Run again, or Test for a file of tests.
const idle = () => {
  const run = document.querySelector(".tools .run");
  const said = [...(run?.childNodes ?? [])].filter(node => node.nodeName !== "KBD").map(node => node.textContent).join("").trim();
  return /^(Run|Test)$/.test(said) && !run.disabled;
};
const example = (page, label) => page.locator(`.examples button:has-text("${label}")`).click();

// Run, and what's there once it's over. `took` is from the press to the answer being on the page.
async function run(page, { within = 60_000 } = {}) {
  const pressed = performance.now();
  await button(page).click();
  const over = () => page.waitForFunction(idle, null, { timeout: within, polling: 5 });
  await over().catch(async () => {
    fail("a run", `it wasn't over in ${within / 1000} s`);
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector(".cm-editor");
  });
  return { ...(await shown(page)), took: Math.round(performance.now() - pressed) };
}

// A program written here, run in the page and natively, which have to agree.
async function agrees(page, what, code, within) {
  await write(page, code);
  const there = await run(page, { within });
  const wanted = native(code, (await page.locator(".files .file").innerText()).split("\n")[0]);
  same(`${what}: what it printed`, there.output, wanted.output);
  same(`${what}: its exit code`, exit(there.meta), wanted.exit);
  return there;
}

const page = await open("/playground");
const examples = JSON.parse(await page.locator("#playground").getAttribute("data-groups")).flatMap(group => group.examples);
holds("the page has a Run button", (await label(page)) === "Run");
// A schema's panel has each column's whole type, up to what constrains it, which answers.ts works out for the build and the page alike.
const decimals = readFileSync(resolve(site, "dist/docs/decimals/index.html"), "utf8");
same("a schema's panel shows a column's whole type", /<span[^>]*>price<\/span><u>([^<]*)<\/u>/.exec(decimals)?.[1], "text(10, 2) collate decimal");
same("and leaves out what constrains it", /<span[^>]*>id<\/span><u>([^<]*)<\/u>/.exec(decimals)?.[1], "integer");

/*
A rule that calls a function is asked while a program is built, about a value that's written out. The native compiler runs a program of
the rules for that, and the page does the same with its own compiler before a run: the compiler in the page leaves the questions, and
compiler.ts builds and runs what answers them. So a value that breaks such a rule is said in the page in the rule's own words, a rule
that panics is said where the value is, and a program whose values all hold runs as it does natively.
*/
const RULES_HOLD = `import std/regex

fn portProblem(text: string): string? {
  let n = text.toInt() else { return Some("\`\${text}\` isn't a number") }
  if n < 1 || n > 65535 { return Some("\${n} is out of range") }
  return None
}

type Port(string) where portProblem(self)
type Span = { from: int, to: int, tags: List<string> } where spanHolds(self)
fn spanHolds(span: Span): bool { return span.from <= span.to && span.tags.length < 3 }

fn listen(comptime port: Port): string { return "listening on \${port.value}" }

let ADMIN = Port("9000")

fn main() {
  print(listen("8080"))
  print(listen(ADMIN))
  let span = Span { from: 1, to: 4, tags: ["a", "b"] }
  print("\${span.to - span.from}")
  let word = regex.of("[a-z]+")
  print("\${word.isMatch("hello")}")
}
`;
const RULES_BROKEN = RULES_HOLD.replace('listen("8080")', 'listen("http")').replace("to: 4", "to: 0").replace('"[a-z]+"', '"[a-z"');
const RULES_PANIC = `fn pick(at: int): int { return [1, 2][at] }
type Slot(int) where pick(self) > 0

fn main() {
  let far = Slot(7)
  let near = Slot(1)
  print("\${far.value + near.value}")
}
`;

async function rules(page) {
  await example(page, "Rows with types");
  await agrees(page, "rules that call a function, which hold", RULES_HOLD, 120_000);
  await write(page, RULES_BROKEN);
  const broken = await run(page);
  // The page shows what's between backticks as code, without them.
  const said = broken.output ?? "";
  holds("a value that breaks its rule is said in the rule's own words", said.includes("this isn't a valid Port: http isn't a number"), said);
  holds("and one whose rule gives no words, by the rule", said.includes("this isn't a valid Span, which has to satisfy spanHolds(self)"), said);
  holds("and a pattern by what the library's C says of it", said.includes("this isn't a valid Pattern: [a-z: the [ at byte 0 is never closed"), said);
  await write(page, RULES_PANIC);
  const panicked = (await run(page)).output ?? "";
  holds("a rule that panics is said where the value is", panicked.includes("the rule of Slot, pick(self) > 0, didn't say whether this is valid") && panicked.includes("index 7 is out of range for a list of 2 items"), panicked);
  holds("and only for that value", !panicked.includes("Slot(1)") && panicked.split("didn't say").length === 2, panicked);
}

/*
A program with a file beside it, which a top-level `let` makes a package from: `let people = csv.table("people.csv")`. The page starts
with the package as the site's build made it, so the program runs as it is. The file is a second tab, and once it's changed the page
makes the package itself: the compiler leaves the program that makes it, and compiler.ts builds and runs that with the file beside it.
*/
async function table(page) {
  const tab = name => page.locator(`.files .file:has-text("${name}")`);
  await example(page, "A table from a file");
  holds("a program with a file beside it has a tab for each", (await page.locator(".files .file").count()) === 2);
  const first = await run(page, { within: 120_000 });
  holds("it runs with the package the site's build made", (first.output ?? "").includes("Barbara Liskov, born 1939, computing, with a prize"), first.output);
  // Another row in the file is another row of the package, which only the page can have made.
  await tab("people.csv").click();
  holds("the file is shown, as it is", (await page.locator(".cm-content").innerText()).includes("Ada Lovelace,1815,mathematics,"));
  await page.locator(".cm-content").click();
  await page.keyboard.press("Control+End");
  await page.keyboard.insertText("Margaret Hamilton,1936,computing,true\n");
  await tab("table.slop").click();
  holds("and the program is shown again", (await page.locator(".cm-content").innerText()).includes("csv.table"));
  const more = await run(page, { within: 120_000 });
  holds("a row added to the file is in what the page makes of it", (more.output ?? "").includes("Margaret Hamilton, born 1936, computing, with a prize"), JSON.stringify(more));
  // A column that no longer holds what the program reads it as is the program's mistake.
  await tab("people.csv").click();
  await page.locator(".cm-content").click();
  await page.keyboard.press("Control+a");
  await page.keyboard.insertText("name,born,field,prize\nAda Lovelace,long ago,mathematics,\n");
  await tab("table.slop").click();
  const wrong = await run(page, { within: 120_000 });
  holds("a column whose type changed is a mistake in the program", (wrong.output ?? "").includes("expected string, but this is int") && (wrong.tab ?? "").startsWith("Problems"), JSON.stringify(wrong));
  // And a file that isn't a table at all is why the package can't be made.
  await tab("people.csv").click();
  await page.locator(".cm-content").click();
  await page.keyboard.press("Control+a");
  await page.keyboard.insertText("name,name\nAda,Ada\n");
  await tab("table.slop").click();
  const broken = await run(page, { within: 120_000 });
  holds("a file no package can be made from says why", (broken.output ?? "").includes("can't be made") && (broken.output ?? "").includes("would both be the field"), JSON.stringify(broken));
}

/*
Scenarios in a `.feature` file beside a file of steps, which `import std/gherkin` binds when it's checked: the file is a second tab, its
scenarios run as the tests, and an edit to it is what the next Test runs, the same as natively.
*/
async function gherkin(page) {
  const tab = name => page.locator(`.files .file:has-text("${name}")`);
  const feature = "lending_test.feature";
  const lending = examples.find(each => each.sample.file === "lending_test.slop").sample;
  await example(page, "Scenarios in Gherkin");
  holds("steps and their feature file have a tab each", (await page.locator(".files .file").count()) === 2);
  // `step` is coloured as `import` is, its `{title}` by itself, and the feature file's words as Gherkin.
  const colour = text => page.evaluate(text => [...document.querySelectorAll(".cm-content .token")].find(each => each.textContent === text)?.getAttribute("style"), text);
  holds("`step` is coloured as a keyword", (await colour("step")) !== undefined && (await colour("step")) === (await colour("import")), String(await colour("step")));
  holds("a step's `{title}` is coloured by itself", (await colour("{title}")) !== undefined);
  await tab(feature).click();
  holds("the feature file is coloured as Gherkin", (await colour("Given")) !== undefined && (await colour("<title>")) !== undefined && (await colour("Feature")) !== undefined);
  // Tab puts spaces in up to the next step of two, indents the lines selected, and Shift+Tab takes that back.
  const text = () => page.evaluate(() => [...document.querySelectorAll(".cm-content .cm-line")].map(line => line.textContent).join("\n"));
  await page.locator(".cm-content").click();
  await page.keyboard.press("Control+Home");
  await page.keyboard.press("ArrowRight");
  await page.keyboard.press("Tab");
  holds("Tab puts spaces in up to the next step of two", (await text()).startsWith("F eature: Lending\n  Background"), (await text()).slice(0, 30));
  await page.keyboard.press("Tab");
  holds("and two from there", (await text()).startsWith("F   eature: Lending\n"), (await text()).slice(0, 30));
  await page.keyboard.press("Control+z");
  await page.keyboard.press("Control+z");
  await page.keyboard.press("Control+a");
  await page.keyboard.press("Tab");
  holds("Tab indents the lines selected", (await text()).startsWith("  Feature: Lending\n    Background"), (await text()).slice(0, 30));
  await page.keyboard.press("Shift+Tab");
  holds("and Shift+Tab takes it back", (await text()) === lending.beside[feature], (await text()).slice(0, 30));
  await tab("lending_test.slop").click();
  const first = await run(page, { within: 120_000 });
  same("lending_test.slop: what its scenarios printed", first.output, lending.answer.output);
  same("lending_test.slop: its exit code", exit(first.meta), 0);
  // A scenario changed in the page fails as it does natively.
  const failing = lending.beside[feature].replace("the shelf has 2 left", "the shelf has 3 left");
  await tab(feature).click();
  await write(page, failing);
  await tab("lending_test.slop").click();
  const failed = await run(page, { within: 120_000 });
  const wanted = native(lending.code, "lending_test.slop", { [feature]: failing });
  same("a scenario edited to fail: what it printed", failed.output, wanted.output);
  same("a scenario edited to fail: its exit code", exit(failed.meta), wanted.exit);
  // A line no step says is the feature file's mistake, found before anything runs.
  await tab(feature).click();
  await write(page, lending.beside[feature].replace("Then the shelf has 2 left", "Then the shelf is empty"));
  await tab("lending_test.slop").click();
  const unbound = await run(page, { within: 120_000 });
  holds("a line no step matches is a problem, and nothing runs", (unbound.tab ?? "").startsWith("Problems") && unbound.meta === undefined && (unbound.output ?? "").includes("the shelf is empty"), JSON.stringify(unbound));
  holds("which is said to be in the feature file", (unbound.output ?? "").includes(`${feature}:11:`), unbound.output);
  holds("and isn't marked in the steps", (await page.locator(".cm-lintRange").count()) === 0);
  await page.locator(".panel .problems button").first().click();
  holds("going to it shows the feature file, marked there", (await page.locator(".cm-content").innerText()).includes("Feature: Lending") && (await page.locator(".cm-lintRange").count()) === 1);
}

async function vim(page) {
  const toggle = page.getByRole("button", { name: "Vim", exact: true });
  const line = page.locator(".cm-line").first();
  const before = await line.innerText();
  same("Vim starts off", await toggle.getAttribute("aria-pressed"), "false");
  await toggle.click();
  await page.locator(".cm-vim-panel").waitFor();
  await page.keyboard.type("gg0iabc");
  await page.keyboard.press("Escape");
  await page.keyboard.type("0x");
  same("Vim inserts, then deletes in normal mode", await line.innerText(), "bc" + before);
  await page.keyboard.press("Tab");
  holds("Tab leaves the editor in normal mode", !(await page.locator(".cm-content:focus").count()));

  const landing = await open("/");
  const cards = landing.locator(".card[data-sample]");
  same("cards remember the playground's choice", await cards.locator(".cm-vim-panel").count(), await cards.count());
  await cards.first().getByRole("button", { name: "Vim", exact: true }).click();
  same("switching off on one card switches off all of them", await cards.locator(".cm-vim-panel").count(), 0);
  await landing.close();

  await toggle.click();
  await page.keyboard.press("Control+z");
  same("switching off keeps the edit and its undo history", await line.innerText(), "abc" + before);
  await page.keyboard.press("Control+z");
  same("and undo gets back to the original program", await line.innerText(), before);
}

/*
What `build` can't make yet, which `check` warns of: a warning, which isn't a mistake in the program, so it's shown as a warning and
not as a problem, and it doesn't stop Run. The build then refuses, in its own words, as it does natively, and that's what Run shows.
*/
const ARGUMENTS = Array.from({ length: 33 }, (_, at) => at);
const NOT_BUILT = `fn sum(${ARGUMENTS.map(at => `a${at}: int`).join(", ")}): int {
  return a0 + a32
}

fn main() {
  print("\${sum(${ARGUMENTS.join(", ")})}")
}
`;

async function warnings(page) {
  await example(page, "Rows with types");
  await write(page, NOT_BUILT);
  await page.waitForFunction(() => document.querySelector(".tools .status")?.innerText === "2 warnings", null, { timeout: 60_000 }).catch(() => {});
  const warned = await shown(page);
  holds(
    "what `build` can't make yet is a warning, and not counted as a problem",
    warned.status === "2 warnings" && (warned.tab ?? "").startsWith("Problems") && (warned.output ?? "").includes("can't make main yet"),
    JSON.stringify(warned),
  );
  holds("the status says so in a warning's colour", (await page.locator(".tools .status.warned").count()) === 1 && (await page.locator(".tools .status.bad").count()) === 0);
  same("it's marked as a warning in the code", await page.locator(".cm-lintRange-warning").count(), 2);
  same("and not as an error", await page.locator(".cm-lintRange-error").count(), 0);
  same("its rows are a warning's", await page.locator(".panel .problems li.warning").count(), 2);
  const refused = await agrees(page, "Run builds a program with only warnings", NOT_BUILT);
  holds("and what it shows is the build's refusal", /error: `build` can't make `main` yet: it stops at this call to `sum`/.test(refused.output ?? "") && (refused.tab ?? "").startsWith("Output"), JSON.stringify(refused));
  same("the warnings are still counted", refused.status, "2 warnings");
}

if (process.argv.includes("--warnings")) {
  await warnings(page);
  await browser.close();
  await server.close();
  for (const complaint of complaints) fail("the page complained", complaint);
  console.log(failed === 0 ? "\nall passed" : `\n${failed} failed`);
  process.exit(failed === 0 ? 0 : 1);
}

if (process.argv.includes("--gherkin") || process.argv.includes("--vim")) {
  if (process.argv.includes("--vim")) await vim(page);
  else await gherkin(page);
  await browser.close();
  await server.close();
  for (const complaint of complaints) fail("the page complained", complaint);
  console.log(failed === 0 ? "\nall passed" : `\n${failed} failed`);
  process.exit(failed === 0 ? 0 : 1);
}

if (process.argv.includes("--table")) {
  await table(page);
  await browser.close();
  await server.close();
  for (const complaint of complaints) fail("the page complained", complaint);
  console.log(failed === 0 ? "\nall passed" : `\n${failed} failed`);
  process.exit(failed === 0 ? 0 : 1);
}

if (process.argv.includes("--rules")) {
  await rules(page);
  await browser.close();
  await server.close();
  for (const complaint of complaints) fail("the page complained", complaint);
  console.log(failed === 0 ? "\nall passed" : `\n${failed} failed`);
  process.exit(failed === 0 ? 0 : 1);
}

if (programs.length > 0) {
  for (const file of programs) {
    await example(page, file.endsWith("_test.slop") ? "A golden database" : "Rows with types");
    await agrees(page, file.split("/").pop(), readFileSync(resolve(process.env.FROM ?? ".", file), "utf8"), 20_000);
  }
  await browser.close();
  await server.close();
  console.log(failed === 0 ? "\nall passed" : `\n${failed} failed`);
  process.exit(failed === 0 ? 0 : 1);
}
same("nothing of the toolchain is fetched before the first Run", toolchain().length, 0);

// The first Run, watched: what the output area says while the toolchain arrives and the program is compiled.
await page.evaluate(() => {
  window.seen = [];
  const look = () => {
    const text = document.querySelector(".panel .progress")?.innerText.replaceAll("\n", " ");
    if (text !== undefined && text !== window.seen.at(-1)?.text) window.seen.push({ at: performance.now(), text });
  };
  new MutationObserver(look).observe(document.querySelector(".panel"), { subtree: true, childList: true, characterData: true });
});
const first = await run(page, { within: 180_000 });
const books = examples.find(example => example.sample.file === "books.slop").sample;
same("books.slop, the first Run: what it printed", first.output, books.answer.output);
same("books.slop, the first Run: its exit code", exit(first.meta), 0);
const seen = await page.evaluate(() => window.seen);
const fetching = seen.filter(each => each.text.startsWith("Getting the compiler toolchain"));
const amounts = fetching.map(each => /^Getting the compiler toolchain ([\d.]+) \/ ([\d.]+) MB$/.exec(each.text));
holds("the first Run says how much of the toolchain has arrived", amounts.length >= 3 && amounts.every(found => found !== null), JSON.stringify(seen.slice(0, 6)));
// The bar counts the compiler and the sysroot. With `--ll` the table of what the runtime's C takes comes too, which the compiler fetches
// for itself and the bar doesn't count.
const sentMB = toolchain().filter(each => !each.path.startsWith("/toolchain/c-sigs-")).reduce((sum, each) => sum + each.bytes, 0) / 1e6;
holds("and counts up to what the host sent", Math.abs(Number(amounts.at(-1)?.[2]) - sentMB) < 0.06 && Number(amounts[0]?.[1]) < Number(amounts.at(-1)?.[1]), `${amounts.at(-1)?.[0]}, and ${sentMB.toFixed(1)} MB were sent`);
const compiling = seen.filter(each => /^Compiling books\.slop [\d.]+ s$/.test(each.text));
holds("and then that it's compiling", compiling.length > 0 && compiling.at(-1).at > fetching.at(-1).at, JSON.stringify(seen.slice(-4)));
const firstAfterDownload = Math.round((await page.evaluate(() => performance.now())) - compiling.find(each => each.at > fetching.at(-1).at).at);
same("each piece of the toolchain is fetched once", toolchain().map(each => each.status).join(), Array(pieces).fill(200).join());

for (const example of examples) {
  const { file, answer } = example.sample;
  // A file of tests has checks of its own, further down.
  if (file.endsWith("_test.slop")) continue;
  await page.locator(`.examples button:has-text("${example.label}")`).click();
  const there = await run(page);
  same(`${file}: what it printed`, there.output, answer.output);
  same(`${file}: its exit code`, exit(there.meta), answer.exit);
}

// An edit, and how long it is from Run to its output, over a few.
await page.locator('.examples button:has-text("Rows with types")').click();
const edits = [];
for (const title of ["Persuasion", "Zadig", "Middlemarch", "Kim", "Villette"]) {
  await write(page, books.code.replace("Emma", title));
  const there = await run(page);
  same(`an edit changes what's printed (${title})`, there.output, books.answer.output.replace("Emma", title));
  edits.push(there.took);
}
const tasks = examples.find(example => example.sample.file === "tasks.slop").sample;
const taskEdits = [];
for (const path of ["/about", "/a", "/changes"]) {
  await write(page, tasks.code.replace('"/docs"', `"${path}"`));
  const there = await run(page);
  same(`and so does one to a program with tasks (${path})`, there.output, `${1 + path.length + "/playground".length} bytes`);
  taskEdits.push(there.took);
}

// A mistake: the compiler's own words, and nothing is compiled or run.
await write(page, 'fn main() {\n  let n: int = "seven"\n  print("${n}")\n}\n');
const before = await page.evaluate(() => performance.getEntriesByType("resource").length);
const mistake = await run(page);
holds("a mistake is shown as a problem", mistake.tab.startsWith("Problems") && mistake.status === "1 problem" && /int|string/.test(mistake.output ?? ""), JSON.stringify(mistake));
holds("and nothing runs", mistake.meta === undefined && (await page.evaluate(() => performance.getEntriesByType("resource").length)) === before, JSON.stringify(mistake));

await agrees(page, "a panic", 'fn main() {\n  print("before")\n  let xs = [1, 2, 3]\n  var i = 3\n  i += 1\n  print("${xs[i]}")\n}\n');
await agrees(page, "panic() with a message", 'fn main() {\n  print("before")\n  panic("it went wrong")\n}\n');
await agrees(page, "exit with a code", 'fn main() {\n  print("leaving")\n  exit(7)\n}\n');
await agrees(
  page,
  "SQLite in a file",
  `import std/sql { Db }

schema sqlite {
  create table notes (id integer primary key, body text not null);
}

fn main() {
  {
    let db = Db.open("notes.db").expect("opening")
    db.migrate().expect("migrating")
    let _ = db.sql { insert into notes (body) values ('kept'), ('too') }.expect("adding")
  }
  let again = Db.open("notes.db").expect("opening again")
  let rows = again.sql { select id, body from notes order by id }.expect("reading")
  for row in rows { print("\${row.id} \${row.body}") }
}
`,
);
await agrees(
  page,
  "the libraries with C of their own, and JSON",
  `import std/regex
import std/json
import std/time
import std/gzip
import std/crypto
import std/binary

type Point: Marshal = { x: int, y: int }

fn main() {
  let word = regex.compile("[a-z]+").expect("compiling")
  print("\${word.isMatch("abc")} \${word.isMatch("123")}")
  print(json.encode(Point { x: 1, y: 2 }))
  print("\${time.Instant.fromEpochSeconds(0)}")
  let packed = gzip.compress("hello hello hello".toBytes())
  print(gzip.decompress(packed, maxBytes: 100).expect("unpacking").toTextLossy())
  print(crypto.sha256("abc".toBytes()).toHex())
  let w = binary.writer()
  w.u32be(258)
  print("\${w.finish().length}")
}
`,
);
// `import std/system` in the page tells of the page's machine, so it's held to that and not to the native one.
await write(page, 'import std/system\n\nfn main() {\n  print("${system.os} ${system.arch} ${system.tempDir()} ${system.cpus() >= 1} ${system.cwd().isOk()} ${system.hostname().length >= 0}")\n}\n');
const machine = await run(page);
same("import system: what it printed", machine.output, "Wasi Wasm32 /tmp true true true");
same("import system: its exit code", exit(machine.meta), 0);
const slept = await agrees(page, "a sleep", 'fn main() {\n  print("a")\n  sleep(Duration.millis(400))\n  print("b")\n}\n');
holds("a sleep takes its time", Number(/· (\d+) ms/.exec(slept.meta ?? "")?.[1]) >= 400, slept.meta);

// What the page can't give a program: the compiler says so, and nothing hangs.
await write(page, 'import std/http\n\nfn main(): Result<void> {\n  return http.app().get("/", req => "hello").listen("127.0.0.1", 8080)\n}\n');
const sockets = await run(page);
holds("a program that needs sockets fails with the compiler's own words", /`std\/http` isn't available in a build for WebAssembly, as the playground's is: it serves over sockets/.test(sockets.output ?? "") && exit(sockets.meta) === 1, JSON.stringify(sockets));

await warnings(page);

// A declaration its header disagrees with is a mistake in the program, said where it is, in the words a native build says it in, and
// nothing runs.
await write(page, 'extern "string.h" checked {\n  fn strlen(text: string): int\n}\n\nfn main() {\n  print("${strlen("hello")}")\n}\n');
const disagrees = await run(page);
holds(
  "an extern its header disagrees with is a problem at its place, and nothing runs",
  (disagrees.tab ?? "").startsWith("Problems") && disagrees.status === "1 problem" && (disagrees.output ?? "").includes("strlen returns size_t") && disagrees.meta === undefined,
  JSON.stringify(disagrees),
);

// A file of tests, which the page runs as `sloppy test` does: the tests in one instance of the program, and a fixture of the whole
// run in another, which is made once, however many tests ask.
const shelf = examples.find(example => example.sample.file === "shelf_test.slop").sample;
const count = (output, line) => (output ?? "").split("\n").filter(each => each === line).length;
// What a run of shelf_test.slop has to show whatever else it prints: the golden database made once, and a copy for each test.
function fixtures(what, output, tests) {
  same(`${what}: the fixture of the whole run is made once`, count(output, "golden: made"), 1);
  same(`${what}: and each test gets a copy`, count(output, "db: a copy of golden"), tests);
}
await example(page, "A golden database");
same("a file of tests has a Test button", await label(page), "Test");
const testRuns = [];
const testRunning = [];
for (let nth = 0; nth < 5; nth++) {
  const there = await run(page);
  if (nth === 0) {
    // To the line, in order: the host's line can't come after a test's, as a test only goes on once the host has said what it provides.
    same("shelf_test.slop: what it printed", there.output, shelf.answer.output);
    same("shelf_test.slop: its exit code", exit(there.meta), shelf.answer.exit);
    fixtures("shelf_test.slop", there.output, 3);
  } else if (there.output !== shelf.answer.output) {
    fail("shelf_test.slop, again", there.output);
  }
  testRuns.push(there.took);
  testRunning.push(Number(/· (\d+) ms/.exec(there.meta ?? "")?.[1]));
}

const fourth = await agrees(page, "a fourth test", `${shelf.code}\n\ntest "a fourth, after the others" {\n  let db = try use(db)\n  assert try count(db) == 2\n}\n`);
fixtures("a fourth test", fourth.output, 4);
same("a fourth test: the last line", fourth.output.split("\n").at(-1), "4 passed, 0 failed");

const wrong = await agrees(page, "a failing assertion", shelf.code.replace("assert try count(db) == 3", "assert try count(db) == 4"));
fixtures("a failing assertion", wrong.output, 3);
holds(
  "a failing assertion: it says where, and what the two sides were, and the others still run",
  /^shelf_test\.slop:\d+: assertion failed: try count\(db\) == 4\n  left:  3\n  right: 4$/m.test(wrong.output) &&
    count(wrong.output, "FAILED  can add one") === 1 &&
    count(wrong.output, "ok      and nobody else sees it") === 1 &&
    wrong.output.endsWith("2 passed, 1 failed") &&
    exit(wrong.meta) === 1,
  JSON.stringify(wrong),
);

// A fixture of the whole run that fails, and one that panics: each test that asked fails, and a test that didn't ask passes.
const without = '\n\ntest "does without it" {\n  assert 1 + 1 == 2\n}\n';
const failing = await agrees(page, "a fixture whose setup fails", "import std/fs\n" + shelf.code.replace("let db = try Db.open(path)", 'let db = try Db.open(try fs.readText("where.txt"))') + without);
holds(
  "a fixture whose setup fails: the tests that use it fail, with why",
  count(failing.output, "golden: made") === 1 &&
    failing.output.split("\n").filter(line => /^shelf_test\.slop:\d+: test failed with an error: can't read where\.txt: /.test(line)).length === 3 &&
    failing.output.split("\n").filter(line => line.startsWith("FAILED  ")).length === 3 &&
    count(failing.output, "ok      does without it") === 1 &&
    failing.output.endsWith("1 passed, 3 failed") &&
    exit(failing.meta) === 1,
  JSON.stringify(failing),
);
const panicking = await agrees(page, "a fixture whose setup panics", shelf.code.replace('print("golden: made")', 'print("golden: made")\n  let none: List<int> = []\n  print("${none[path.length]}")') + without);
holds(
  "a fixture whose setup panics: the tests that use it fail, and the rest go on",
  count(panicking.output, "golden: made") === 1 && count(panicking.output, "ok      does without it") === 1 && panicking.output.endsWith("1 passed, 3 failed"),
  JSON.stringify(panicking),
);
const leaving = await agrees(page, "a fixture whose host ends before it provides", shelf.code.replace('print("golden: made")', 'print("golden: made")\n  exit(3)') + without);
holds("a fixture whose host ends before it provides: the tests that use it are told so", leaving.output.split("\n").filter(line => line.endsWith("the process for this fixture ended before it said what it provides")).length === 3 && leaving.output.endsWith("1 passed, 3 failed"), leaving.output);

// Two fixtures of the whole run, one using the other, which end the other way around once the last test is over, a fixture for each
// test, a test with a timeout that passes and one that's stopped by it, a skip, and a panic that the tests after it survive.
const ending = await agrees(
  page,
  "fixtures that end with the run, timeouts, a skip and a panic",
  `import std/fs

type Place: Marshal = { path: string, lines: int }

fixture file(lifetime: .Run): string {
  print("file: made")
  try fs.writeText("shared.txt", "one\\ntwo\\n")
  defer print("file: gone")
  defer { let _ = fs.remove("shared.txt") }
  provide "shared.txt"
}

fixture place(lifetime: .Run): Place {
  let path = try use(file)
  print("place: made")
  defer print("place: gone")
  provide Place { path: path, lines: (try fs.readText(path)).split("\\n").length - 1 }
}

fixture text(): string {
  let place = try use(place)
  print("text: read")
  defer print("text: done")
  provide try fs.readText(place.path)
}

test "reads it" {
  assert try use(text) == "one\\ntwo\\n"
}

test "counts it, in time" (timeout: "5s") {
  assert (try use(place)).lines == 2
  assert try use(text) == "one\\ntwo\\n"
}

test "asks the first directly" {
  assert try use(file) == "shared.txt"
}

test "takes too long" (timeout: "200ms") {
  let _ = try use(text)
  sleep(Duration.seconds(10))
}

test "skipped" {
  skip "not today"
}

test "panics, and the rest go on" {
  let _ = try use(text)
  let xs = [1]
  var i = 0
  i += 1
  print("\${xs[i]}")
}

test "last" {
  assert try use(text) == "one\\ntwo\\n"
}
`,
);
holds(
  "the fixtures of the whole run are each made once, and end after the last test, the last made first",
  count(ending.output, "file: made") === 1 && count(ending.output, "place: made") === 1 && ending.output.endsWith("4 passed, 2 failed\nplace: gone\nfile: gone"),
  ending.output,
);
holds("a test that's still going at its timeout fails, and says so", ending.output.includes("this test took longer than its timeout of 200ms\nFAILED  takes too long"), ending.output);

// With no fixture of the whole run: one for each test, tasks, and an assertion that fails after something was printed.
await agrees(
  page,
  "tests with no fixture of the whole run",
  `fixture list(): List<int> {
  print("list: made")
  defer print("list: done")
  provide [1, 2, 3]
}

fn sum(xs: List<int>): int {
  var total = 0
  for x in xs { total += x }
  return total
}

test "sums" {
  assert sum(try use(list)) == 6
}

test "is wrong" {
  let xs = try use(list)
  assert sum(xs) == 7
  assert xs.length == 3
}

test "spawns" {
  let done = Channel.bounded(1)
  scope s {
    s.spawn(() => { done.send(sum([4, 5])) })
    assert done.recv() == 9
  }
}
`,
);
// With no fixtures or tasks at all, a panic ends the run, as it does natively.
await agrees(page, "tests with no fixtures or tasks", 'fn double(n: int): int {\n  return n * 2\n}\n\ntest "doubles" {\n  assert double(2) == 4\n}\n\ntest "is wrong" {\n  assert double(2) == 5\n}\n\ntest "panics" {\n  let xs = [1, 2, 3]\n  var i = 3\n  i += 1\n  print("${xs[i]}")\n}\n\ntest "is never reached" {\n  assert double(0) == 0\n}\n');
await write(page, 'test "a mistake" {\n  let n: int = "seven"\n}\n');
const mistaken = await run(page);
holds("a mistake in a file of tests is shown as a problem, and nothing runs", mistaken.tab.startsWith("Problems") && mistaken.status === "1 problem" && mistaken.meta === undefined, JSON.stringify(mistaken));

// Tests that never end: Stop ends the run, the fixture's host with it, and the next run starts again from nothing. A test that never
// gives way can't be ended by its timeout, as nothing else gets a turn, so Stop is what there is.
for (const [what, body] of [
  ["a test that sleeps for ever", "  let _ = try use(db)\n  while true { sleep(Duration.millis(20)) }"],
  ["a test that never gives way, whatever its timeout", "  var n = 0\n  while true { n = n +% 1 }"],
]) {
  const timeout = what.includes("timeout") ? ' (timeout: "1s")' : "";
  await write(page, `${shelf.code}\n\ntest "never ends"${timeout} {\n${body}\n}\n`);
  await button(page).click();
  await page.waitForFunction(() => document.querySelector(".tools .run")?.textContent === "Stop", null, { timeout: 30_000, polling: 5 });
  await page.waitForTimeout(1500);
  const alive = performance.now();
  same(`${what}: the page answers while it runs`, await page.evaluate(() => 6 * 7), 42);
  holds(`${what}: and quickly`, performance.now() - alive < 200);
  const sofar = await page.locator(".panel pre").innerText();
  holds(`${what}: the tests before it are shown as they go`, count(sofar, "ok      and nobody else sees it") === 1 && !sofar.includes("passed,"), sofar);
  await button(page).click();
  await page.waitForFunction(idle, null, { timeout: 5_000, polling: 5 });
  same(`${what}: Stop gives Test back`, await label(page), "Test");
  same(`${what}: a stopped run has no exit code`, (await shown(page)).meta, undefined);
  await write(page, shelf.code);
  const next = await run(page);
  same(`${what}: and the next run works, with a fixture of its own`, next.output, shelf.answer.output);
}
await example(page, "Rows with types");

// Programs that never end: Stop ends each, and the page is still there for the next. One that prints without a pause is ended for it,
// once it has printed as much as the page keeps.
const lines = async () => (await page.locator(".panel pre").innerText()).split("\n").length;
for (const [what, code] of [
  ["a loop that never ends", "fn main() {\n  var n = 0\n  while true { n = n +% 1 }\n}\n"],
  ["a loop that prints and sleeps", 'fn main() {\n  var n = 0\n  while true {\n    n += 1\n    print("line ${n}")\n    sleep(Duration.millis(20))\n  }\n}\n'],
  ["a loop that never stops printing", 'fn main() {\n  var n = 0\n  while true {\n    n += 1\n    print("line ${n}")\n  }\n}\n'],
]) {
  await write(page, code);
  await button(page).click();
  await page.waitForFunction(() => document.querySelector(".tools .run")?.textContent === "Stop", null, { timeout: 30_000, polling: 5 });
  if (what.includes("never stops")) {
    await page.waitForFunction(idle, null, { timeout: 20_000, polling: 5 });
    const ended = await shown(page);
    holds(`${what}: it's ended once it has printed a megabyte`, ended.meta === undefined && Math.abs(ended.output.length - (1 << 20)) < 64, `${ended.output.length} characters, ${ended.meta}`);
  } else {
    const earlier = what.includes("prints") ? await lines() : 0;
    await page.waitForTimeout(700);
    const alive = performance.now();
    same(`${what}: the page answers while it runs`, await page.evaluate(() => 6 * 7), 42);
    holds(`${what}: and quickly`, performance.now() - alive < 200);
    if (what.includes("prints")) holds(`${what}: what it prints is shown as it goes`, (await lines()) > earlier + 10, `${earlier} lines, and then ${await lines()}`);
    await button(page).click();
    await page.waitForFunction(idle, null, { timeout: 5_000, polling: 5 });
    pass(`${what}: Stop gives Run back`);
    same(`${what}: a stopped program has no exit code`, (await shown(page)).meta, undefined);
  }
  await write(page, books.code);
  const next = await run(page);
  same(`${what}: and the next Run works`, next.output, books.answer.output);
}
same("after all of that, the toolchain was still fetched once", toolchain().length, pieces);

// Another visit: the browser has kept the toolchain, so nothing of it is asked for again.
const again = await open("/playground");
const started = performance.now();
const kept = await run(again);
same("on another visit: what it printed", kept.output, books.answer.output);
same("on another visit: nothing of the toolchain is asked for", toolchain().length, pieces);
const secondVisit = Math.round(performance.now() - started);
await vim(again);
await again.close();

// A card on the landing page runs too.
const landing = await open("/");
const card = landing.locator(".card", { has: landing.locator('.file:text-is("narrow.slop")') });
const narrow = JSON.parse(await card.getAttribute("data-sample"));
await card.locator(".run").click();
await card.locator(".said .heading span").waitFor({ timeout: 60_000 });
same("a card on the landing page: what it printed", await card.locator(".said pre").innerText(), narrow.answer.output);
// It offers an edit that the compiler refuses, and the way back.
await card.locator(".break").click();
await card.locator(".status.bad").waitFor({ timeout: 20_000 });
holds("a card's own mistake is one the compiler names", (await card.locator(".problems").innerText()).includes("string?"));
same("and the offer is gone once it's made", await card.locator(".break").count(), 0);
await card.locator('[aria-label="Reset"]').click();
await card.locator(".status:not(.bad)").waitFor({ timeout: 20_000 });
same("and it's back after a reset", await card.locator(".break").count(), 1);
// A card that's there for a mistake says what the compiler said of it.
holds("a small card for a mistake shows it", (await landing.locator(".also a.refused .says").innerText()).includes("doesn't handle"));
// And the one with tests, which is on another tab.
await landing.locator('[role="tab"]:text-is("Tests")').click();
const fixturesCard = landing.locator(".card", { has: landing.locator('.file:text-is("shelf_test.slop")') });
same("the Tests card on the landing page has a Test button", (await fixturesCard.locator(".run").innerText()).trim(), "Test");
await fixturesCard.locator(".run").click();
await fixturesCard.locator(".said .heading span").waitFor({ timeout: 60_000 });
same("the Tests card on the landing page: what it printed", await fixturesCard.locator(".said pre").innerText(), shelf.answer.output);
same("the Tests card on the landing page: its exit code", (await fixturesCard.locator(".said .heading span").innerText()).split(" ·")[0], "exit 0");
await landing.close();

// Every sample in a page of docs runs there too, and prints what the native compiler printed when the site was built. Which pages and
// which samples is read from what was built: a card carries its sample, and what was said of it.
const docs = readdirSync(resolve(site, "dist/docs"), { recursive: true })
  .filter(file => file.endsWith("index.html"))
  .map(file => "/docs/" + file.replace(/\/?index\.html$/, ""))
  .sort();
let docSamples = 0;
for (const path of docs) {
  if (!readFileSync(resolve(site, "dist" + path, "index.html"), "utf8").includes("data-sample=")) continue;
  const doc = await open(path);
  const cards = doc.locator(".card[data-sample]");
  for (let nth = 0; nth < (await cards.count()); nth++) {
    const card = cards.nth(nth);
    const { file, answer } = JSON.parse(await card.getAttribute("data-sample"));
    await card.locator(".run").click();
    await card.locator(".said .heading span").waitFor({ timeout: 60_000 });
    same(`${path}, ${file}: what it printed`, await card.locator(".said pre").innerText(), answer.output);
    same(`${path}, ${file}: its exit code`, (await card.locator(".said .heading span").innerText()).split(" ·")[0], `exit ${answer.exit}`);
    docSamples++;
  }
  await doc.close();
}
holds("the pages of docs have samples that run", docSamples >= 10, `${docSamples} were found`);

// A page of docs with no sample doesn't load the editor.
const install = await browser.newPage();
await install.goto(server.url + "/docs/install", { waitUntil: "networkidle" });
same("a page of docs with no sample has no editor", await install.locator(".cm-editor").count(), 0);
holds("and fetches none of its script", !(await install.evaluate(() => performance.getEntriesByType("resource").map(each => each.name))).some(name => /Sample\.astro|sample\./.test(name)));
same("the menu marks the page that's open", await install.locator('.docs nav a[aria-current="page"]').innerText(), "Install");
await install.close();

// Credits is a part of the site, in the bar.
const credits = await browser.newPage();
await credits.goto(server.url + "/credits", { waitUntil: "networkidle" });
same("the bar marks Credits when it's open", await credits.locator('.nav a[aria-current="page"]').innerText(), "Credits");
await credits.close();

// A browser that can't switch stacks: no Run, and everything else as it was.
const plain = await browser.newPage();
await plain.addInitScript(() => {
  delete WebAssembly.Suspending;
  delete WebAssembly.promising;
});
await plain.goto(server.url + "/playground", { waitUntil: "networkidle" });
await plain.waitForSelector(".cm-editor");
same("without JSPI there's no Run button", await button(plain).count(), 0);
await write(plain, 'fn main() {\n  let n: int = "seven"\n}\n');
await plain.locator(".tools .status.bad").waitFor({ timeout: 20_000 });
pass("and an edit is still checked");
await plain.close();

// The slime hangs off the bar and over nothing: on every page, at a phone's width, a laptop's and a wide screen's, tall and short, the
// lowest of it, across its whole width and not only what's in the window, is above the first thing of the page's own.
// The library's pages are one layout, so one of them stands for the rest.
for (const path of ["/", ...docs, "/library/prelude", "/playground"]) {
  for (const [width, height] of [[390, 700], [800, 500], [1440, 900], [2600, 620]]) {
    const sized = await browser.newPage({ viewport: { width, height } });
    await sized.goto(server.url + path, { waitUntil: "networkidle" });
    if (path === "/playground") await sized.waitForSelector(".cm-editor");
    const found = await sized.evaluate(() => {
      const picture = document.querySelector("svg.drips");
      const from = picture.getBoundingClientRect().top;
      const lowest = Math.max(...[...picture.children].map(shape => from + shape.getBBox().y + shape.getBBox().height));
      const bar = document.querySelector(".nav").getBoundingClientRect().bottom;
      const own = [...document.querySelectorAll("main > *, #playground .work > *")].map(each => each.getBoundingClientRect().top);
      return { lowest, bar, first: Math.min(...own), shapes: picture.children.length };
    });
    const where = `${path} at ${width} by ${height}`;
    if (found.shapes === 0 || !(found.lowest > found.bar)) fail(`the slime hangs below the bar: ${where}`, JSON.stringify(found));
    else if (found.lowest > found.first) fail(`the slime is over nothing of the page's: ${where}`, JSON.stringify(found));
    else pass(`the slime is over nothing of the page's: ${where}`);
    await sized.close();
  }
}

// The library's search: `/` goes to it, what's typed finds the thing by its name first, and Enter goes there.
const library = await browser.newPage();
library.on("console", said => said.type() === "error" && complaints.push(`/library: ${said.text()}`));
library.on("pageerror", error => complaints.push(`/library: ${error.message}`));
await library.goto(server.url + "/library/http", { waitUntil: "networkidle" });
await library.keyboard.press("/");
await library.keyboard.type("instant parse");
await library.locator("[data-search] .found a").first().waitFor();
same("the library's search finds a method by its type's name and its own", await library.locator("[data-search] .found a > code").first().innerText(), "time.Instant.parse");
await library.keyboard.press("Enter");
await library.waitForURL(/\/library\/time#Instant\.parse$/);
holds("and Enter goes to it, which is on the page", (await library.locator('[id="Instant.parse"]').count()) === 1);
holds("a signature links the types it names", (await library.locator('[id="Instant.parse"] pre a[href="/library/prelude#Result"]').count()) === 1);
await library.close();

const ruled = await open("/playground");
await rules(ruled);
await ruled.close();

const tabled = await open("/playground");
await table(tabled);
await tabled.close();

const featured = await open("/playground");
await gherkin(featured);
await featured.close();

same("nothing complained in the console", complaints.join("\n"), "");

const median = times => [...times].sort((a, b) => a - b)[Math.floor(times.length / 2)];
const fetchedOnce = server.sent.filter(each => each.status === 200);
const firstVisit = ["/playground", "/_astro/", "/sloppy.wasm", "/toolchain/"].map(prefix => [prefix, new Set(fetchedOnce.filter(each => each.path.startsWith(prefix)).map(each => each.path))]);
console.log("\nmeasured");
console.log(`  the first Run, from the press: ${first.took} ms, of which ${firstAfterDownload} ms after the toolchain had arrived`);
console.log(`  from Run to output after an edit, books.slop (SQLite): ${edits.join(", ")} ms, median ${median(edits)} ms`);
console.log(`  from Run to output after an edit, tasks.slop: ${taskEdits.join(", ")} ms, median ${median(taskEdits)} ms`);
console.log(`  from Test to the summary, shelf_test.slop (SQLite, a fixture of the whole run): ${testRuns.join(", ")} ms, median ${median(testRuns)} ms, of which running it, from the first instance to the fixture's host having ended, ${median(testRunning)} ms`);
console.log(`  the first Run on another visit, with the toolchain kept by the browser: ${secondVisit} ms`);
console.log(`  sent for the toolchain: ${toolchain().map(each => `${each.path.split("/").pop()} ${(each.bytes / 1e6).toFixed(1)} MB`).join(", ")}`);
if (sizes) {
  console.log("\nsizes (raw, gzip -9, brotli 11), which takes a few minutes");
  let all = [0, 0, 0];
  for (const [prefix, paths] of firstVisit) {
    const sum = [0, 0, 0];
    for (const path of paths) {
      const file = resolve(site, "dist", "." + (path === "/playground" ? "/playground/index.html" : path));
      const bytes = readFileSync(file);
      const packed = /\.(woff2|webp|png)$/.test(file);
      sum[0] += bytes.length;
      sum[1] += packed ? bytes.length : gzipSync(bytes, { level: 9 }).length;
      sum[2] += packed ? bytes.length : brotliCompressSync(bytes, { params: { [constants.BROTLI_PARAM_QUALITY]: 11, [constants.BROTLI_PARAM_LGWIN]: 24 } }).length;
    }
    all = all.map((total, at) => total + sum[at]);
    console.log(`  ${prefix.padEnd(14)} ${sum.map(bytes => (bytes / 1e6).toFixed(2).padStart(7)).join(" ")} MB`);
  }
  console.log(`  ${"all".padEnd(14)} ${all.map(bytes => (bytes / 1e6).toFixed(2).padStart(7)).join(" ")} MB`);
}

await browser.close();
await server.close();
console.log(failed === 0 ? "\nall passed" : `\n${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
