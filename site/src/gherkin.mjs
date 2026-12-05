// A `.feature` file, as far as `import std/gherkin` reads one: its headers, the words a step starts with, tags, comments, tables,
// an outline's `<name>` and text between `"""` or three backquotes. English only, as the compiler's reading is.
export const gherkin = {
  name: "gherkin",
  scopeName: "source.gherkin",
  patterns: [
    { name: "comment.line.number-sign.gherkin", match: "^[ \\t]*#.*$" },
    { name: "string.quoted.triple.gherkin", begin: '^[ \\t]*"""', end: '^[ \\t]*"""' },
    { name: "string.quoted.triple.raw.gherkin", begin: "^[ \\t]*```", end: "^[ \\t]*```" },
    { match: "^[ \\t]*(@.*)$", captures: { 1: { patterns: [{ name: "entity.name.type.tag.gherkin", match: "@[^ \\t@#]+" }, { name: "comment.line.number-sign.gherkin", match: "#.*$" }] } } },
    {
      match: "^[ \\t]*(Feature|Rule|Background|Scenario Outline|Scenario Template|Scenarios|Scenario|Examples|Example)(:)",
      captures: { 1: { name: "keyword.other.gherkin" }, 2: { name: "punctuation.separator.gherkin" } },
    },
    {
      begin: "^[ \\t]*(?:(Given|When|Then|And|But)(?=[ \\t])|(\\*)(?=[ \\t]))",
      beginCaptures: { 1: { name: "keyword.control.gherkin" }, 2: { name: "keyword.control.gherkin" } },
      end: "$",
      patterns: [
        { include: "#placeholder" },
        // Text in quotes is taken whole. An apostrophe inside a word, as in `the order's city`, isn't one.
        { name: "string.quoted.double.gherkin", match: '(?<=[ \\t])"[^"]*"(?=[ \\t]|$)' },
        { name: "string.quoted.single.gherkin", match: "(?<=[ \\t])'[^']*'(?=[ \\t]|$)" },
      ],
    },
    {
      begin: "^[ \\t]*(?=\\|)",
      end: "$",
      patterns: [
        { name: "constant.character.escape.gherkin", match: "\\\\[|n\\\\]" },
        { name: "punctuation.separator.table.gherkin", match: "\\|" },
        { include: "#placeholder" },
      ],
    },
  ],
  repository: {
    placeholder: { name: "variable.parameter.gherkin", match: "<[^<>|\\n]+>" },
  },
};
