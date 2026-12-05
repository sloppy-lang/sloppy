// The two code themes, as Shiki themes, for Markdown, `<Code>` and the editor. The colours are the goo C boards' in Paper.
const theme = (name, type, c) => ({
  name,
  type,
  colors: { "editor.background": c.ground, "editor.foreground": c.name },
  tokenColors: [
    { scope: ["comment"], settings: { foreground: c.faint } },
    { scope: ["keyword", "storage", "variable.language"], settings: { foreground: c.keyword } },
    { scope: ["entity.name.type", "support.type"], settings: { foreground: c.type } },
    { scope: ["entity.name.function"], settings: { foreground: c.fn } },
    { scope: ["variable.other.property"], settings: { foreground: c.property } },
    { scope: ["string", "constant.character"], settings: { foreground: c.string } },
    { scope: ["constant.numeric", "constant.language"], settings: { foreground: c.number } },
    { scope: ["punctuation", "keyword.operator"], settings: { foreground: c.faint } },
    { scope: ["storage.type.sql"], settings: { foreground: c.type } },
    // What a step takes from its line: `{title}` in a step's text and `<title>` in an outline.
    { scope: ["variable.parameter"], settings: { foreground: c.property } },
  ],
});

export const light = theme("goo-light", "light", {
  ground: "#FFFFFF", name: "#262626", faint: "#8C8C8C", keyword: "#2457B5", type: "#0B7A6C", fn: "#7A5200", property: "#0F6297", string: "#9A5B12", number: "#3D7A2F",
});

export const dark = theme("goo-dark", "dark", {
  ground: "#171A12", name: "#D4D4D4", faint: "#8A8A8A", keyword: "#6FA8E0", type: "#6FCFBF", fn: "#E2DCB0", property: "#9CDCFE", string: "#D6C08E", number: "#B5CEA8",
});
