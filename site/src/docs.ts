// What a page of docs says of its code, held to the compiler as the page is built. A ```slop fence's first line says what the block is:
//
//   ```slop                       a whole program: it checks, and it runs and exits with 0
//   ```slop fragment              part of one, with no `main`: it checks as it is
//   ```slop from books.slop       lines of `src/samples/books.slop`, which is where they're checked
//   ```slop from shop/main.slop   lines of a file of `src/samples/shop/`, a program of several files, which is checked as the one it is.
//                                 Its other files are quoted the same way, whatever they are: ```sql from shop/db/001_orders.sql
//   ```slop fails "has no"        a mistake: the compiler refuses it, in words that include these, and what it says is put under it.
//                                 A fence can't have a backquote on its first line, so the words are ones without
//
// There's no way to say a block isn't checked. Anything else after `slop` is an error, and so is a block that isn't what it says.
import { readFileSync } from "node:fs";
import { relative } from "node:path";
import { fileURLToPath } from "node:url";
import { defineMdastPlugin } from "satteri";
import { ask, checkAll } from "./native";
import { sample } from "./samples";
import { said } from "./shown";

// The lines of a block, with what they're all indented by taken off, as they have to be found in a sample.
function within(file: string, code: string): boolean {
  const flat = (text: string) => text.split("\n").map(line => line.trim());
  const all = flat(readFileSync(`src/samples/${file}`, "utf8"));
  const wanted = flat(code);
  return all.some((_, at) => wanted.every((line, nth) => all[at + nth] === line));
}

export const checkedCode = defineMdastPlugin({
  name: "sloppy-checked-code",
  options: { position: true },
  code(node, ctx) {
    const kind = (node.meta ?? "").trim();
    const part = /^from (\w+)\/[\w/]+\.\w+$/.exec(kind);
    if (node.lang !== "slop" && !part) return;
    const page = ctx.fileURL ? relative(process.cwd(), fileURLToPath(ctx.fileURL)) : "a page";
    const wrong = (why: string) => new Error(`${page}:${node.position?.start.line ?? 0}: this \`${node.lang}\` block ${why}`);
    const fails = /^fails "(.+)"$/.exec(kind);
    const from = /^from (\w+\.slop)$/.exec(kind);

    if (part) {
      const file = kind.slice(5);
      if (!within(file, node.value)) throw wrong(`says it's from src/samples/${file}, which has no such lines`);
      const said = checkAll(`src/samples/${part[1]}`);
      if (said !== "") throw wrong(`is from src/samples/${part[1]}/, which doesn't check:\n${said}`);
      return;
    }
    if (from) {
      if (!within(from[1], node.value)) throw wrong(`says it's from src/samples/${from[1]}, which has no such lines`);
      const whole = sample(from[1]).answer;
      if (whole.problems.length > 0) throw wrong(`is from src/samples/${from[1]}, which doesn't check:\n${said(whole)}`);
      return;
    }
    if (kind !== "" && kind !== "fragment" && !fails) throw wrong(`says \`${kind}\`, and it's \`fragment\`, \`from FILE.slop\`, \`fails "words of the message"\` or nothing`);

    const answer = ask(node.value, kind === "", "main.slop");
    if (fails) {
      if (answer.problems.length === 0) throw wrong(`is there for its mistake, and it checks`);
      if (!answer.problems.some(problem => problem.message.includes(fails[1]))) throw wrong(`should fail with \`${fails[1]}\`, and the compiler says:\n${said(answer)}`);
      // In place of the block: the code with the place marked, and under it what the compiler said, as it put it, so a page can't
      // show a message it no longer gives.
      ctx.replaceNode(node, {
        type: "mdxJsxFlowElement",
        name: "Mistake",
        attributes: [
          { type: "mdxJsxAttribute", name: "code", value: node.value },
          { type: "mdxJsxAttribute", name: "problems", value: JSON.stringify(answer.problems) },
          { type: "mdxJsxAttribute", name: "says", value: said(answer) },
        ],
        children: [],
      } as never);
      return;
    }
    if (answer.problems.length > 0) throw wrong(`doesn't check:\n${said(answer)}`);
    if (kind === "" && answer.exit !== 0) throw wrong(`is a whole program, and it ended with ${answer.exit}:\n${answer.output}\nA part of one is \`\`\`slop fragment.`);
  },
});
