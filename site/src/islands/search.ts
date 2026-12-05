// The search in the bar: every page of docs and its headings, by their names and then the words under them, and every package, type,
// function and method of the library, by name and then what its comment's first line says. What it searches is one file, fetched when the
// search is first focused. At a phone's width the bar has only a button for it, which opens it over the bar.
import type { Found } from "../pages/search.json";

let fetched: Promise<Found[]> | undefined;
const everything = () => (fetched ??= fetch("/search.json").then(response => response.json()));

// Better first: the name itself, then a name whose own last part starts with the last word, then one that has the words in order, then
// one that has them anywhere, and last, what only says them. A page or a package comes before what's in it, and a short name before a long one.
function score(thing: Found, words: string[]): number {
  const name = thing.name.toLowerCase();
  const whole = words.join(thing.where === "Library" ? "." : " ");
  const own = name.slice(name.lastIndexOf(thing.where === "Library" ? "." : " ") + 1);
  const top = thing.where === "Docs" ? !thing.href.includes("#") : thing.pkg === "";
  if (words.every(word => name.includes(word))) {
    let score = name === whole || name.endsWith("." + whole) ? 100 : own.startsWith(words.at(-1)!) ? 80 : name.includes(whole) ? 60 : 40;
    return score + (top ? 5 : 0);
  }
  const said = `${thing.line} ${thing.text ?? ""}`.toLowerCase();
  return words.join("").length >= 3 && words.every(word => name.includes(word) || said.includes(word)) ? 10 : 0;
}

// What's found, by where it is: the docs' at most 6 and the library's at most 24. The docs come first when a page or a heading is named
// so, as there are few and they say the most, and last when it's only in what one says.
function found(all: Found[], query: string): { where: string; things: Found[] }[] {
  const words = query.toLowerCase().split(/[\s.]+/).filter(Boolean);
  if (words.length === 0) return [];
  const groups = (["Docs", "Library"] as const).map(where => {
    const scored = all
      .filter(thing => thing.where === where)
      .map(thing => ({ thing, score: score(thing, words) }))
      .filter(each => each.score > 0)
      .sort((a, b) => b.score - a.score || a.thing.name.length - b.thing.name.length);
    return { where, best: scored[0]?.score ?? 0, things: scored.slice(0, where === "Docs" ? 6 : 24).map(each => each.thing) };
  });
  const [docs, library] = groups;
  return (docs.best >= 40 ? [docs, library] : [library, docs]).filter(group => group.things.length > 0);
}

// A name with the last word marked where it is, and a line with its code as code.
function named(name: string, last: string): Node[] {
  const at = name.toLowerCase().lastIndexOf(last);
  if (!last || at < 0) return [document.createTextNode(name)];
  const mark = document.createElement("mark");
  mark.textContent = name.slice(at, at + last.length);
  return [document.createTextNode(name.slice(0, at)), mark, document.createTextNode(name.slice(at + last.length))];
}

const said = (line: string): Node[] =>
  line.split("`").map((piece, at) => {
    if (at % 2 === 0) return document.createTextNode(piece);
    const code = document.createElement("code");
    code.textContent = piece;
    return code;
  });

const box = document.querySelector<HTMLElement>("[data-search]");
if (box) {
  const input = box.querySelector("input")!;
  const list = box.querySelector<HTMLElement>("[role=listbox]")!;
  const opener = box.querySelector<HTMLButtonElement>("button")!;
  let shown: Found[] = [];
  let active = 0;

  const mark = () => {
    list.querySelectorAll("a").forEach((link, at) => link.setAttribute("aria-selected", at === active ? "true" : "false"));
    list.querySelector('[aria-selected="true"]')?.scrollIntoView({ block: "nearest" });
  };

  const show = async () => {
    const query = input.value.trim();
    const all = await everything();
    if (input.value.trim() !== query) return; // typed on while it came
    const groups = found(all, query);
    shown = groups.flatMap(group => group.things);
    active = 0;
    const last = query.toLowerCase().split(/[\s.]+/).filter(Boolean).at(-1) ?? "";
    list.replaceChildren(
      ...groups.flatMap(group => {
        const heading = document.createElement("b");
        heading.textContent = group.where;
        return [
          heading,
          ...group.things.map(thing => {
            const at = shown.indexOf(thing);
            const link = document.createElement("a");
            link.href = thing.href;
            link.role = "option";
            const name = document.createElement(thing.where === "Library" ? "code" : "strong");
            name.append(...named(thing.name, last));
            const line = document.createElement("span");
            line.append(...said(thing.line));
            link.append(name, line);
            link.addEventListener("mousemove", () => {
              active = at;
              mark();
            });
            return link;
          }),
        ];
      }),
    );
    if (query !== "" && shown.length === 0) {
      const none = document.createElement("p");
      none.textContent = "Nothing found";
      list.append(none);
    }
    list.hidden = query === "";
    input.setAttribute("aria-expanded", String(!list.hidden));
    mark();
  };

  const close = () => {
    list.hidden = true;
    box.classList.remove("open");
    input.setAttribute("aria-expanded", "false");
  };

  opener.addEventListener("click", () => {
    box.classList.add("open");
    input.focus();
  });
  input.addEventListener("focus", () => {
    everything();
    if (input.value.trim() !== "") show();
  });
  input.addEventListener("input", show);
  input.addEventListener("keydown", event => {
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      if (shown.length === 0) return;
      active = (active + (event.key === "ArrowDown" ? 1 : shown.length - 1)) % shown.length;
      mark();
    } else if (event.key === "Enter" && shown[active]) {
      event.preventDefault();
      location.href = shown[active].href;
      close();
      input.blur();
    } else if (event.key === "Escape") {
      input.value = "";
      close();
      input.blur();
    }
  });
  box.addEventListener("focusout", event => {
    if (!box.contains(event.relatedTarget as Node | null)) close();
  });
  // Following a link to elsewhere on the same page closes it.
  list.addEventListener("click", () => {
    close();
    input.blur();
  });

  // `/` anywhere on the page, but in something that's typed into, goes to the search, and Ctrl or ⌘ with K does from there too.
  document.addEventListener(
    "keydown",
    event => {
      const chord = (event.ctrlKey || event.metaKey) && !event.altKey && event.key.toLowerCase() === "k";
      const slash = event.key === "/" && !event.ctrlKey && !event.metaKey && !event.altKey && !(event.target as HTMLElement).closest("input, textarea, select, [contenteditable]");
      if (!chord && !slash) return;
      event.preventDefault();
      event.stopPropagation();
      box.classList.add("open");
      input.focus();
      input.select();
    },
    { capture: true },
  );
}
