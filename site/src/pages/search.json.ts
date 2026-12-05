// What the search in the bar goes through, as one file: every page of docs and each of its headings, with the words under it, and
// everything in the library (see src/names.ts). It's fetched the first time the search is used: see src/islands/search.ts.
import { getCollection, getEntry, render, type CollectionEntry } from "astro:content";
import { searchable } from "../names";

export type Found = { name: string; href: string; line: string; where: "Docs" | "Library"; pkg?: string; text?: string };

// A page's words, by what's under each of its headings: the first is what comes before any. Code and markup are left out, as what's
// searched for is said in words, and there's only so much of each that's kept.
function sections(body: string): string[] {
  const prose = body.replace(/^```[^\n]*\n[\s\S]*?^```/gm, " ");
  return prose.split(/^#{2,3} .*$/m).map(part =>
    part
      .replace(/<[^>]+>|\]\([^)]*\)|[`*_[\]#>|]/g, " ")
      .replace(/\s+/g, " ")
      .trim()
      .slice(0, 800),
  );
}

async function page(entry: CollectionEntry<"docs" | "reference">, title: string, href: string, line: string): Promise<Found[]> {
  const { headings } = await render(entry);
  const under = headings.filter(heading => heading.depth === 2 || heading.depth === 3);
  const text = sections(entry.body ?? "");
  if (text.length !== under.length + 1) throw new Error(`src/pages/search.json.ts finds ${text.length - 1} headings in ${href} and Astro ${under.length}`);
  return [
    { name: title, href, line, where: "Docs", text: text[0] },
    ...under.map((heading, at) => ({ name: heading.text, href: `${href}#${heading.slug}`, line: title, where: "Docs" as const, text: text[at + 1] })),
  ];
}

export async function GET() {
  const found: Found[] = [];
  for (const entry of await getCollection("docs")) found.push(...(await page(entry, entry.data.title, `/docs/${entry.id}`, entry.data.group)));
  const reference = (await getEntry("reference", "reference"))!;
  found.push(...(await page(reference, reference.data.title, "/docs/reference", "Reference")));
  for (const each of searchable()) found.push({ ...each, where: "Library" });
  return new Response(JSON.stringify(found), { headers: { "content-type": "application/json" } });
}
