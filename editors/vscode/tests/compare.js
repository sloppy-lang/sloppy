// Checks the TextMate grammar against the compiler's lexer, as the editor in the apps repository does for its own highlighter. test.sh runs it.
//
//     compare.js DUMP GRAMMAR
//
// DUMP is dump_tokens's output for each file. Every character the lexer puts in a token needs a scope of a matching class, and every character
// it skips must have no scope or a comment's.
const fs = require("fs");
const path = require("path");
const oniguruma = require("vscode-oniguruma");
const textmate = require("vscode-textmate");

const [dumpPath, grammarPath] = process.argv.slice(2);

function has(scopes, prefix) {
  return scopes.some((scope) => scope.startsWith(prefix));
}

// Blocks can be inside a string's `${ }`, so it's the innermost scope that counts.
function inBlock(s, language) {
  const block = s.findLastIndex((scope) => scope.startsWith("meta.embedded.block." + language));
  const interpolation = s.findLastIndex((scope) => scope.startsWith("meta.interpolation") || scope.startsWith("punctuation.section.interpolation"));
  return block > interpolation;
}
const isName = (s) => has(s, "entity.name") || has(s, "variable.") || has(s, "support.");
const isKeyword = (s) => has(s, "keyword.") && !has(s, "keyword.operator");

// Words that are only keywords to the parser, and only in one place.
const CONTEXTUAL = new Set(["component", "alias", "link", "defines", "test", "schema", "as", "where", "sqlite", "fixture", "step", "provide", "skip", "scope", "cases", "view", "changes", "inline", "comptime", "into"]);

const AGREES = {
  K: (s) => isKeyword(s) || has(s, "storage.") || has(s, "constant.language") || isName(s), // `event.type` and `E { type: 1 }` are fields, and `event.match()` a method
  I: (s, word) => isName(s) || (CONTEXTUAL.has(word) && (isKeyword(s) || has(s, "storage.") || has(s, "support."))),
  N: (s) => has(s, "constant.numeric"),
  C: (s) => has(s, "string.quoted.single.char"),
  E: (s) => has(s, "invalid."),
  O: (s) => has(s, "keyword.operator"),
  P: (s) => has(s, "punctuation.") && !has(s, "punctuation.definition.sql") && !has(s, "punctuation.definition.literal"),
  S: (s) => has(s, "string."),
  D: (s) => has(s, "punctuation.section.interpolation"),
  Q: (s) => inBlock(s, "sql"),
  L: (s) => inBlock(s, "literal"),
  A: (s) => has(s, "punctuation.definition.literal"),
  B: (s) => has(s, "punctuation.definition.sql"),
};

function skippedIsFine(scopes, ch) {
  return ch.trim() === "" || has(scopes, "comment.") || has(scopes, "invalid.") || scopes.every((s) => s === "source.sloppy" || s.startsWith("meta."));
}

function splitDump(text) {
  const files = new Map();
  let current = null;
  for (const line of text.split("\n")) {
    if (line.startsWith("F ")) {
      current = [];
      files.set(line.slice(2), current);
    } else if (line !== "") {
      const [cls, from, to] = line.split(" ");
      current.push({ cls, from: Number(from), to: Number(to) });
    }
  }
  return files;
}

// JavaScript's strings count in UTF-16 and the lexer in bytes.
function utf16OffsetsOf(bytes) {
  const offsets = new Int32Array(bytes.length + 1);
  let unit = 0;
  for (let i = 0; i < bytes.length; i++) {
    offsets[i] = unit;
    const b = bytes[i];
    if ((b & 0xc0) !== 0x80) unit += b >= 0xf0 ? 2 : 1;
  }
  offsets[bytes.length] = unit;
  return offsets;
}

function compare(grammar, text, bytes, pieces) {
  const offsets = utf16OffsetsOf(bytes);
  const classes = new Array(text.length).fill(null);
  const words = new Array(text.length).fill("");
  for (const piece of pieces) {
    const from = offsets[piece.from];
    const to = offsets[piece.to];
    const word = text.slice(from, to);
    for (let i = from; i < to; i++) {
      classes[i] = piece.cls;
      words[i] = word;
    }
  }
  let state = textmate.INITIAL;
  let start = 0;
  for (const line of text.split("\n")) {
    const result = grammar.tokenizeLine(line, state);
    for (const token of result.tokens) {
      for (let i = token.startIndex; i < Math.min(token.endIndex, line.length); i++) {
        const at = start + i;
        const cls = classes[at];
        const fine = cls === null ? skippedIsFine(token.scopes, line[i]) : AGREES[cls](token.scopes, words[at]);
        if (!fine) {
          const lineNumber = text.slice(0, at).split("\n").length;
          const what = cls === null ? "skips" : `says ${cls} for \`${words[at].slice(0, 40)}\``;
          return `line ${lineNumber}, column ${i + 1}: the lexer ${what}, and the grammar says ${token.scopes.slice(1).join(" ")}`;
        }
      }
    }
    state = result.ruleStack;
    start += line.length + 1;
  }
  return null;
}

async function main() {
  const wasm = fs.readFileSync(path.join(path.dirname(require.resolve("vscode-oniguruma")), "onig.wasm"));
  await oniguruma.loadWASM(wasm.buffer.slice(wasm.byteOffset, wasm.byteOffset + wasm.byteLength));
  const registry = new textmate.Registry({
    onigLib: Promise.resolve({
      createOnigScanner: (patterns) => new oniguruma.OnigScanner(patterns),
      createOnigString: (s) => new oniguruma.OnigString(s),
    }),
    loadGrammar: async (scope) => {
      if (scope === "source.sloppy") return JSON.parse(fs.readFileSync(grammarPath, "utf8"));
      return null;
    },
  });
  const grammar = await registry.loadGrammar("source.sloppy");

  let files = 0;
  let notText = 0;
  let failed = false;
  for (const [file, pieces] of splitDump(fs.readFileSync(dumpPath, "utf8"))) {
    const bytes = fs.readFileSync(file);
    let text;
    try {
      text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
    } catch {
      notText++; // tests/err has invalid UTF-8 on purpose
      continue;
    }
    files++;
    const finding = compare(grammar, text, bytes, pieces);
    if (finding) {
      failed = true;
      console.log(`FAILED ${file}: ${finding}`);
    }
  }
  console.log(`${files} files, ${notText} not text`);
  process.exit(failed ? 1 : 0);
}

main();
