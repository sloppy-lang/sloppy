// What a card and the playground share: one program being edited, what the compiler last said of it, and how its types are shown.
// With a compiler to ask, an edit is checked as it's typed and Run runs it. Without one, an edit only loses the old answer.
import { For, Show, createEffect, createSignal, onCleanup } from "solid-js";
import { minimalSetup } from "codemirror";
import { indentLess, indentMore } from "@codemirror/commands";
import { lintGutter, setDiagnostics, type Diagnostic } from "@codemirror/lint";
import { Compartment, EditorSelection, Prec, RangeSetBuilder, type Extension } from "@codemirror/state";
import { Decoration, EditorView, closeHoverTooltips, hoverTooltip, keymap, lineNumbers, type Command } from "@codemirror/view";
import { createHighlighterCore } from "shiki/core";
import { createJavaScriptRegexEngine } from "shiki/engine/javascript";
import grammar from "../../../editors/vscode/syntaxes/sloppy.tmLanguage.json";
import { coded } from "../shown";
import { gherkin } from "../gherkin.mjs";
import { checks, isTest, runs, runsInPage, check, format, hover, run, type Answer, type Problem, type Query, type Run, type Stage, type Table, type Types } from "../compiler";
import type { Sample } from "../samples";
import { dark, light } from "../styles/code-themes.mjs";

// The grammar an editor uses and the themes the built pages use, so code looks the same before and after this takes over.
const highlighter = await createHighlighterCore({
  themes: [light, dark],
  langs: [{ ...grammar, name: "slop" } as never, gherkin as never],
  engine: createJavaScriptRegexEngine(),
});

function colours(code: string, lang = "slop") {
  const marks = new RangeSetBuilder<Decoration>();
  for (const line of highlighter.codeToTokensWithThemes(code, { lang, themes: { light: "goo-light", dark: "goo-dark" } })) {
    for (const token of line) {
      if (token.content.trim() === "") continue;
      const style = `--shiki-light:${token.variants.light.color};--shiki-dark:${token.variants.dark.color}`;
      marks.add(token.offset, token.offset + token.content.length, Decoration.mark({ class: "token", attributes: { style } }));
    }
  }
  return marks.finish();
}

// What the compiler says of a place, coloured as code is, and under it what its comment says, with the comment's code as code.
function said(text: string, doc?: string) {
  const box = document.createElement("div");
  box.className = "hover";
  highlighter.codeToTokensWithThemes(text, { lang: "slop", themes: { light: "goo-light", dark: "goo-dark" } }).forEach((line, at) => {
    if (at > 0) box.append("\n");
    for (const token of line) {
      const piece = box.appendChild(document.createElement("span"));
      piece.className = "token";
      piece.style.cssText = `--shiki-light:${token.variants.light.color};--shiki-dark:${token.variants.dark.color}`;
      piece.textContent = token.content;
    }
  });
  if (doc) {
    const says = box.appendChild(document.createElement("p"));
    doc.split("`").forEach((piece, at) => {
      if (at % 2 === 0) says.append(piece);
      else says.appendChild(document.createElement("code")).textContent = piece;
    });
  }
  return box;
}

// Tab with lines selected indents them, and otherwise puts spaces in up to the next step of two, which is what `sloppy fmt` indents by.
// Escape and then Tab leaves the editor. In Vim only Insert takes Tab for typing.
const tab: Command = view => {
  const { state } = view;
  if (state.selection.ranges.some(range => !range.empty)) return indentMore(view);
  view.dispatch(
    state.changeByRange(range => {
      const column = range.head - state.doc.lineAt(range.head).from;
      const insert = " ".repeat(2 - (column % 2));
      return { changes: { from: range.head, insert }, range: EditorSelection.cursor(range.head + insert.length) };
    }),
    { scrollIntoView: true, userEvent: "input" },
  );
  return true;
};

const tabs = (typing: (view: EditorView) => boolean) =>
  keymap.of([
    { key: "Tab", run: view => typing(view) && tab(view) },
    { key: "Shift-Tab", run: view => typing(view) && indentLess(view) },
  ]);

// All the editors share the choice of keys, but each has its own mode and cursor. Only fetch Vim if it's wanted.
const bindings = new Compartment();
const plain = tabs(() => true);
const [keys, setKeys] = createSignal<Extension>(plain);
const [load, setLoad] = createSignal<"loading" | "failed">();

async function loadVim() {
  setLoad("loading");
  try {
    const { vim, getCM } = await import("@replit/codemirror-vim");
    setLoad(undefined);
    return [vim({ status: true }), tabs(view => !!getCM(view)?.state.vim?.insertMode)];
  } catch {
    setLoad("failed");
  }
}

try {
  if (localStorage.getItem("vim") === "on") setKeys((await loadVim()) ?? plain);
} catch {}

export function VimButton(props: { sample: ReturnType<typeof editing> }) {
  const toggle = async () => {
    const next = keys() === plain ? await loadVim() : plain;
    if (!next) return;
    setKeys(next);
    try {
      localStorage.setItem("vim", next === plain ? "off" : "on");
    } catch {}
    props.sample.focus();
  };
  return (
    <button
      class="quiet"
      title="Vim keys in all editors (i to insert, Esc for normal mode)"
      aria-pressed={keys() === plain ? "false" : "true"}
      disabled={load() === "loading"}
      onClick={toggle}
    >
      {load() === "failed" ? "Retry Vim" : "Vim"}
    </button>
  );
}

// A program in a link: the playground opens what's after `#code=`.
export const linkTo = (code: string) => {
  const bytes = new TextEncoder().encode(code);
  let text = "";
  for (const byte of bytes) text += String.fromCharCode(byte);
  return "/playground#code=" + btoa(text).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
};

export const linked = (): string | undefined => {
  if (!location.hash.startsWith("#code=")) return undefined;
  try {
    const text = atob(location.hash.slice(6).replaceAll("-", "+").replaceAll("_", "/"));
    return new TextDecoder().decode(Uint8Array.from(text, char => char.charCodeAt(0)));
  } catch {
    return undefined;
  }
};

export function editing(first: Sample) {
  const [base, setBase] = createSignal(first);
  const [code, setCode] = createSignal(first.code);
  const [answer, setAnswer] = createSignal<Answer | undefined>(first.answer);
  const [types, setTypes] = createSignal<Types | undefined>(first.answer.types);
  const [busy, setBusy] = createSignal(false);
  // How far a run has got, while there is one that says.
  const [stage, setStage] = createSignal<Stage>();
  let going: Run | undefined;
  // What `base` is now, for what runs before a signal's new value can be read.
  let current = first;
  // The program whose types are shown.
  let typed = first.code;
  let view!: EditorView;
  let asked = 0;
  let waiting: ReturnType<typeof setTimeout> | undefined;
  // The files beside the program, by name, and which of them all the editor is showing: the program, or one of those. The editor has
  // one text at a time, so the program's own is kept here while another is shown.
  // Each is kept twice: as what it is now, for what runs before a signal's new value can be read, and as a signal, for what's drawn.
  let files: Record<string, string> = first.beside ?? {};
  let showing = first.file;
  const [beside, drawBeside] = createSignal(files);
  const [shown, drawShown] = createSignal(showing);
  const setBeside = (next: Record<string, string>) => drawBeside((files = next));
  const setShown = (name: string) => drawShown((showing = name));
  let program = first.code;
  let swapping = false;
  let last: Answer | undefined = first.answer;
  const onProgram = () => showing === current.file;
  const text = () => (onProgram() ? view.state.doc.toString() : program);
  // What goes with the program to whatever checks or runs it. The packages made when the site was built are the page's to start with.
  const has = () => ({ beside: files, known: current.made });

  // A program that doesn't check can leave the compiler with nothing to say of its types: what was known stays, as it's what's being edited.
  const show = (now: Answer | undefined) => {
    last = now;
    setAnswer(now);
    if (now === undefined) setTypes(undefined);
    else if (now.types !== undefined) setTypes(now.types);
    if (now?.types !== undefined) typed = text();
    const doc = view.state.doc;
    // What's wrong is marked in the file it's in, while that file is what's shown: mostly the program, or a `.feature` file beside it.
    const marks: Diagnostic[] = (now?.problems ?? []).filter(problem => (problem.file ?? current.file) === showing).map(problem => {
      const from = Math.min(doc.line(Math.min(problem.line, doc.lines)).from + problem.column - 1, doc.length);
      const message = problem.help ? `${problem.message}\n${problem.help}` : problem.message;
      // What's shown over the place: what's wrong, and under it the compiler's line on what to write instead.
      const renderMessage = () => {
        const box = document.createElement("div");
        box.appendChild(document.createElement("p")).textContent = problem.message;
        if (problem.help) box.appendChild(document.createElement("small")).textContent = problem.help;
        return box;
      };
      return { from, to: Math.min(from + Math.max(problem.length, 1), doc.length), severity: problem.severity, message, renderMessage };
    });
    view.dispatch(setDiagnostics(view.state, marks));
  };

  const same = (a: Record<string, string>, b: Record<string, string>) => Object.keys(a).length === Object.keys(b).length && Object.entries(a).every(([name, text]) => b[name] === text);

  const changed = (written: string) => {
    // The editor being given another file's text isn't anyone typing.
    if (swapping) return;
    if (onProgram()) {
      program = written;
      setCode(written);
    } else {
      setBeside({ ...files, [showing]: written });
    }
    clearTimeout(waiting);
    const mine = ++asked;
    if (program === current.code && same(files, current.beside ?? {})) return show(current.answer);
    if (!checks) return show(undefined);
    waiting = setTimeout(() => check(program, current.file, has()).then(now => mine === asked && show(now)), 150);
  };

  const put = (written: string) => view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: written } });

  // Shows another of the files: the program, or one beside it.
  const showFile = (name: string) => {
    if (name === showing) return;
    if (onProgram()) program = view.state.doc.toString();
    swapping = true;
    setShown(name);
    put(name === current.file ? program : (files[name] ?? ""));
    swapping = false;
    show(last);
  };

  // The program's text, whichever file is shown.
  const write = (written: string) => {
    showFile(current.file);
    put(written);
  };

  const runNow = () => {
    if (!runs || busy()) return true;
    clearTimeout(waiting);
    const mine = ++asked;
    setBusy(true);
    const running = text();
    going = run(running, current.file, setStage, has());
    // A run in the page doesn't stop to work out the types, and Run may have been pressed before the check that would have.
    if (runsInPage && running !== typed) {
      check(running, current.file, has()).then(about => {
        if (mine !== asked || about.types === undefined) return;
        setTypes(about.types);
        typed = running;
      });
    }
    going.answer
      .catch((error): Answer => ({ problems: [], output: String(error instanceof Error ? error.message : error), exit: 1 }))
      .then(now => mine === asked && show(now))
      .finally(() => {
        going = undefined;
        setStage(undefined);
        setBusy(false);
      });
    return true;
  };

  const stopNow = () => {
    going?.stop();
    return going !== undefined;
  };

  const mount = (parent: HTMLElement) => {
    view = new EditorView({
      parent,
      doc: first.code,
      extensions: [
        bindings.of(keys()),
        minimalSetup,
        lineNumbers(),
        lintGutter(),
        Prec.highest(keymap.of([{ key: "Mod-Enter", run: runNow }, { key: "Mod-.", run: stopNow }])),
        hoverTooltip(async (view, at) => {
          if (!checks || !onProgram()) return null;
          const line = view.state.doc.lineAt(at);
          const found = await hover(view.state.doc.toString(), current.file, line.number, at - line.from + 1, has());
          // `<error>` is all there is to say of a type where the program is wrong, and the problem there says the rest.
          if (found.text === undefined || found.text.includes("<error>")) return null;
          const word = view.state.wordAt(at);
          const { text, doc } = found;
          return { pos: word?.from ?? at, end: word?.to, above: true, create: () => ({ dom: said(text, doc) }) };
        }),
        // The program is Sloppy, and a `.feature` file beside it is Gherkin: any other file is shown as it is.
        EditorView.decorations.compute(["doc"], state =>
          onProgram() ? colours(state.doc.toString()) : showing.endsWith(".feature") ? colours(state.doc.toString(), "gherkin") : Decoration.none,
        ),
        EditorView.updateListener.of(update => update.docChanged && changed(update.state.doc.toString())),
      ],
    });
    createEffect(keys, next => {
      if (bindings.get(view.state) !== next) view.dispatch({ effects: bindings.reconfigure(next) });
    });
    // What's shown over a place is set against the window, so when the page or the card scrolls under it, it would be left where it
    // was, over something else. It goes instead. Scrolling doesn't bubble, so this listens on the way down.
    window.addEventListener("scroll", () => view.dispatch({ effects: closeHoverTooltips }), { capture: true, passive: true });
    // What the compiler said when the site was built is marked from the start: a sample that's there for its mistake shows it.
    show(first.answer);
  };

  return {
    base,
    code,
    answer,
    types,
    busy,
    stage,
    // A run that hasn't started yet, and what one that has started has printed so far.
    starting: () => {
      const now = stage();
      return now !== undefined && now.at !== "running" ? now : undefined;
    },
    printing: () => {
      const now = stage();
      return now?.at === "running" ? now.output : undefined;
    },
    mount,
    focus: () => view.focus(),
    runNow,
    stopNow,
    write,
    // The files there are to show, the program first, and which is shown.
    files: () => [base().file, ...Object.keys(beside())],
    shown,
    showFile,
    edited: () => code() !== base().code || !same(beside(), base().beside ?? {}),
    reset: () => {
      setBeside(current.beside ?? {});
      const back = showing;
      write(current.code);
      // With what's beside it as it was too, and the file that was shown still shown.
      changed(current.code);
      if (back in (current.beside ?? {})) showFile(back);
    },
    load: (sample: Sample) => {
      showFile(current.file);
      current = sample;
      setBase(sample);
      setShown(sample.file);
      setBeside(sample.beside ?? {});
      setTypes(sample.answer.types);
      if (view.state.doc.toString() === sample.code) {
        program = sample.code;
        show(sample.answer);
      } else put(sample.code);
    },
    formatNow: () => {
      if (!onProgram()) return;
      const before = view.state.doc.toString();
      format(before).then(now => now.code !== undefined && now.code !== before && onProgram() && view.state.doc.toString() === before && put(now.code));
    },
    text,
    // To a problem's place, with what it's about selected, and the typing there.
    goTo: (problem: Problem) => {
      showFile(problem.file !== undefined && problem.file in files ? problem.file : current.file);
      const doc = view.state.doc;
      const from = Math.min(doc.line(Math.min(problem.line, doc.lines)).from + problem.column - 1, doc.length);
      view.dispatch({ selection: { anchor: from, head: Math.min(from + Math.max(problem.length, 1), doc.length) }, scrollIntoView: true });
      view.focus();
    },
  };
}

// What's wrong with a program, a row for each problem: where it is, which goes there in the editor, what's wrong, with its code as code,
// and under that the compiler's line on what to write instead. A warning's row is marked as one. SampleCard.astro writes the same rows for a page as it's built.
export function Problems(props: { problems: Problem[]; goTo: (problem: Problem) => void }) {
  const line = (text: string) => <For each={coded(text)}>{piece => (piece.code ? <code>{piece.text}</code> : piece.text)}</For>;
  return (
    <ol class="problems">
      <For each={props.problems}>
        {problem => (
          <li class={problem.severity === "warning" ? "warning" : undefined}>
            <button onClick={() => props.goTo(problem)}>
              {problem.file ? `${problem.file}:` : ""}
              {problem.line}:{problem.column}
            </button>
            <p>{line(problem.message)}</p>
            <Show when={problem.help}>{help => <p class="help">{line(help())}</p>}</Show>
          </li>
        )}
      </For>
    </ol>
  );
}

export function Play() {
  return (
    <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true">
      <path d="M3 1.8v8.4c0 .4.4.6.7.4l6.6-4.2c.3-.2.3-.6 0-.8L3.7 1.4c-.3-.2-.7 0-.7.4z" />
    </svg>
  );
}

// The keys that run a program, as the reader's keyboard has them: see the editor's keymap, whose `Mod` is the same choice.
const chord = /Mac|iPhone|iPad/.test(navigator.platform) ? "⌘ ↵" : "Ctrl ↵";

// Run, which is Stop while a program is running. A file of tests has Test, where there's something to run them.
export function RunButton(props: { sample: ReturnType<typeof editing> }) {
  const file = () => props.sample.base().file;
  return (
    <Show when={runs}>
      <Show
        when={props.sample.stage()?.at === "running"}
        fallback={
          <button class="run" disabled={props.sample.busy()} onClick={props.sample.runNow}>
            <Play />
            {isTest(file()) ? "Test" : "Run"}
            <kbd>{chord}</kbd>
          </button>
        }
      >
        <button class="run" onClick={props.sample.stopNow}>
          <i />
          Stop
        </button>
      </Show>
    </Show>
  );
}

// A run that hasn't started yet: the toolchain arriving, the first time, and then the program being compiled.
export function Progress(props: { stage: Stage | undefined; file: string }) {
  const [now, setNow] = createSignal(performance.now());
  const tick = setInterval(() => setNow(performance.now()), 100);
  onCleanup(() => clearInterval(tick));
  const megabytes = (bytes: number) => (bytes / 1e6).toFixed(1);
  const fetching = () => (props.stage?.at === "fetching" ? props.stage : undefined);
  const since = () => (props.stage?.at === "compiling" ? props.stage.since : now());
  const amount = () => {
    const part = fetching();
    return part !== undefined ? `${megabytes(part.done)} / ${megabytes(part.of)} MB` : `${(Math.max(now() - since(), 0) / 1000).toFixed(1)} s`;
  };
  const width = () => {
    const part = fetching();
    return part !== undefined ? `${(100 * part.done) / part.of}%` : undefined;
  };
  return (
    <div class="progress">
      <div>
        <b>{fetching() !== undefined ? "Getting the compiler toolchain" : `Compiling ${props.file}`}</b>
        <span>{amount()}</span>
      </div>
      <div class={fetching() !== undefined ? "bar" : "bar going"}>
        <i style={{ width: width() }} />
      </div>
    </div>
  );
}

// What a query takes and gives. One that gives a single value has it on the `out` line, with no name.
export function QueryRows(props: { query: Query }) {
  return (
    <div class="rows">
      <For each={props.query.takes}>
        {(field, at) => (
          <div>
            <i>{at() === 0 ? "in" : ""}</i>
            <span title={field.name}>{field.name}</span>
            <em>{field.type}</em>
          </div>
        )}
      </For>
      <For each={props.query.gives}>
        {(field, at) => (
          <div>
            <i>{at() === 0 ? "out" : ""}</i>
            <Show when={field.name !== ""}>
              <span title={field.name}>{field.name}</span>
            </Show>
            <em>{field.type}</em>
          </div>
        )}
      </For>
    </div>
  );
}

export function TableRows(props: { table: Table }) {
  return (
    <div class="rows">
      <For each={props.table.columns}>
        {column => (
          <div>
            <span title={column.name}>{column.name}</span>
            <u>{column.sql}</u>
            <em>{column.type}</em>
          </div>
        )}
      </For>
    </div>
  );
}
