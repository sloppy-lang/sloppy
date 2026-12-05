// The side menu of the docs: the written pages by their groups, and under Reference the page made of what the compiler prints. The
// library, which is made of it too, is a part of the site of its own.
import { getCollection } from "astro:content";
import { groups } from "./content.config";

export type Link = { href: string; title: string };

const made: Record<string, Link[]> = {
  Reference: [{ href: "/docs/reference", title: "On one page" }],
};

export async function menu(): Promise<{ name: string; pages: Link[] }[]> {
  const all = await getCollection("docs");
  return groups.map(name => ({
    name,
    pages: [
      ...all
        .filter(page => page.data.group === name)
        .sort((a, b) => a.data.order - b.data.order)
        .map(page => ({ href: `/docs/${page.id}`, title: page.data.title })),
      ...(made[name] ?? []),
    ],
  }));
}
