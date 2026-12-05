// The grammar the VS Code extension uses, so code reads the same here as in an editor. Read from the site's directory, where the build runs.
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

// SQL by itself reads as it does in a block.
export const sql = { name: "sql", scopeName: "source.sloppy.sql", patterns: [{ include: "source.sloppy#sql" }] };

export const sloppy = { ...JSON.parse(readFileSync(resolve("../editors/vscode/syntaxes/sloppy.tmLanguage.json"), "utf8")), name: "slop" };
