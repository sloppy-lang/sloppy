import { defineConfig } from "astro/config";
import { existsSync, readFileSync } from "node:fs";
import mdx from "@astrojs/mdx";
import { satteri } from "@astrojs/markdown-satteri";
import solid from "@solidjs/vite-plugin";
import { checkedCode } from "./src/docs.ts";
import { sloppy, sql } from "./src/grammar.mjs";
import { gherkin } from "./src/gherkin.mjs";
import { dark, light } from "./src/styles/code-themes.mjs";

// What a page needs to compile and link a program: `bun run toolchain` puts it in `public/toolchain/`, and says here what it's called.
const toolchain = new URL("./public/toolchain/toolchain.json", import.meta.url);

// Under `astro dev` only, the page's compiler is the native one: it checks and runs what's typed, on this machine. A built site has no server.
const nativeCompiler = {
  name: "sloppy-native-compiler",
  apply: "serve",
  configureServer(server) {
    server.middlewares.use("/_sloppy", async (request, response) => {
      let body = "";
      for await (const chunk of request) body += chunk;
      try {
        const asked = JSON.parse(body);
        const native = await server.ssrLoadModule("/src/native.ts");
        response.setHeader("content-type", "application/json");
        const file = String(asked.file).replace(/[^\w.]/g, "_");
        const answer = asked.format
          ? native.format(asked.code)
          : asked.hover
            ? native.hover(asked.code, file, Number(asked.hover.line), Number(asked.hover.column), asked.beside)
            : native.ask(asked.code, asked.run, file, asked.beside);
        response.end(JSON.stringify(answer));
      } catch (error) {
        response.statusCode = 500;
        response.end(String(error));
      }
    });
  },
};

export default defineConfig({
  // The library has no page of its own: it starts at what's always there.
  redirects: { "/library": "/library/prelude" },
  // A page of docs is MDX, which is how it holds a sample that runs, and its code is checked as it's built: see src/docs.ts.
  integrations: [mdx()],
  markdown: {
    processor: satteri({ mdastPlugins: [checkedCode] }),
    shikiConfig: { langs: [sloppy, sql, gherkin], themes: { light, dark }, defaultColor: false },
  },
  // Solid 2 for what's interactive. Astro's own Solid integration is for Solid 1, so islands mount themselves from a script.
  vite: {
    plugins: [solid(), nativeCompiler],
    // Whether there's a compiler to serve to the page: `bun run wasm` puts it in `public/`.
    define: {
      __SLOPPY_WASM__: JSON.stringify(existsSync(new URL("./public/sloppy.wasm", import.meta.url))),
      __SLOPPY_TOOLCHAIN__: existsSync(toolchain) ? readFileSync(toolchain, "utf8") : "null",
    },
    worker: { format: "es" },
    server: { fs: { allow: [".."] } },
  },
});
