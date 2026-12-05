import { defineCollection } from "astro:content";
import { glob } from "astro/loaders";
import { z } from "astro/zod";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { printed } from "./native";

// The side menu's headings, in the order they're shown. A page says which it's under, and where in it.
export const groups = ["Start", "Language", "SQL", "Tests", "Servers", "Libraries", "Reference"] as const;

// Only MDX: a page's code is checked each time it's built, and a plain Markdown page is kept from one build to the next.
const docs = defineCollection({
  loader: glob({ pattern: "*.mdx", base: "./src/content/docs" }),
  schema: z.object({ title: z.string(), group: z.enum(groups), order: z.number() }),
});

// What `sloppy reference` prints, each time the site is built, as Markdown like any other: its code goes through the same check, so a
// block there that doesn't run stops the build, and is the compiler's to fix. It's named as that command where the check says where.
const reference = defineCollection({
  loader: {
    name: "sloppy-reference",
    load: async ({ store, renderMarkdown }) => {
      const whole = printed(["reference"]);
      const title = /^# (.+)\n/.exec(whole)?.[1] ?? "Reference";
      // Its heading is the page's, and its line stays, empty, so the lines after it are numbered as the compiler's are.
      const body = whole.replace(/^# .+\n/, "\n");
      store.clear();
      store.set({ id: "reference", data: { title }, body, rendered: await renderMarkdown(body, { fileURL: pathToFileURL(resolve("sloppy reference")) }) });
    },
  },
  schema: z.object({ title: z.string() }),
});

export const collections = { docs, reference };
