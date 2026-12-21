// The playground: the examples, one program being edited, what it said, and what the compiler worked out of its queries and tables.
// `#playground` carries the examples with what the compiler said of each at build time, and the samples that aren't in the list.
// `#name` in the address opens one of either, and `#code=...` a program from a link.
import { For, Show, createSignal } from "solid-js";
import { render } from "@solidjs/web";
import { checks, isTest } from "../compiler";
import type { Sample } from "../samples";
import { pieces, showsProblems, status, tone } from "../shown";
import { Problems, Progress, QueryRows, RunButton, TableRows, VimButton, editing, linkTo, linked } from "./sample";

type Group = { name: string; examples: { label: string; sample: Sample }[] };

const name = (sample: Sample) => sample.file.replace(".slop", "");

function Playground(props: { groups: Group[]; others: Sample[] }) {
  const all = [...props.groups.flatMap(group => group.examples.map(example => example.sample)), ...props.others];
  const first = all.find(sample => "#" + name(sample) === location.hash) ?? all[0];
  const sample = editing(first);
  // Which of Output and Problems was asked for, until the next answer chooses again.
  const [picked, setPicked] = createSignal<{ tab: string; of: unknown }>();
  const [copied, setCopied] = createSignal(false);

  // How tall the tray under the code is: it's pulled by its top edge, or moved with the arrows, and the next visit has it as it was left.
  const usual = 176;
  let kept = usual;
  try {
    kept = Number(localStorage.getItem("tray")) || usual;
  } catch {}
  const [tall, setTall] = createSignal(kept);
  const resize = (grip: HTMLElement, to: number) => {
    // Never shorter than its tabs, and never so tall that there's no code left.
    const most = grip.parentElement!.parentElement!.clientHeight - 46 - 84;
    const now = Math.round(Math.max(36, Math.min(most, to)));
    setTall(now);
    try {
      localStorage.setItem("tray", String(now));
    } catch {}
  };
  const pull = (down: PointerEvent) => {
    const grip = down.currentTarget as HTMLElement;
    const from = down.clientY + tall();
    const move = (now: PointerEvent) => resize(grip, from - now.clientY);
    const done = () => grip.removeEventListener("pointermove", move);
    down.preventDefault();
    grip.setPointerCapture(down.pointerId);
    grip.addEventListener("pointermove", move);
    grip.addEventListener("pointerup", done, { once: true });
    grip.addEventListener("pointercancel", done, { once: true });
  };
  const nudge = (event: KeyboardEvent) => {
    if (event.key !== "ArrowUp" && event.key !== "ArrowDown") return;
    event.preventDefault();
    resize(event.currentTarget as HTMLElement, tall() + (event.key === "ArrowUp" ? 24 : -24));
  };

  const problems = () => sample.answer()?.problems.length ?? 0;
  const tab = () => {
    const chosen = picked();
    if (sample.stage() !== undefined) return "output";
    const now = sample.answer();
    return chosen !== undefined && chosen.of === now ? chosen.tab : now !== undefined && showsProblems(now) ? "problems" : "output";
  };

  // Run by its keys from anywhere on the page. In the editor they're the editor's own: see its keymap.
  document.addEventListener("keydown", event => {
    if (event.key !== "Enter" || !(event.ctrlKey || event.metaKey) || event.altKey || event.shiftKey) return;
    if (event.target instanceof Element && event.target.closest(".cm-editor, input, textarea")) return;
    event.preventDefault();
    sample.runNow();
  });

  const open = (next: Sample) => {
    history.replaceState(null, "", "#" + name(next));
    sample.load(next);
  };

  const share = () => {
    const link = linkTo(sample.text());
    history.replaceState(null, "", link);
    // The link is in the address bar either way: a browser can refuse the clipboard.
    navigator.clipboard?.writeText(location.href).then(
      () => {
        setCopied(true);
        setTimeout(() => setCopied(false), 1200);
      },
      () => {},
    );
  };

  const mount = (parent: HTMLElement) => {
    sample.mount(parent);
    const code = linked();
    if (code !== undefined) sample.write(code);
  };

  return (
    <>
      <div class="work">
        <nav class="examples">
          <For each={props.groups}>
            {group => (
              <div>
                <b>{group.name}</b>
                <For each={group.examples}>
                  {example => (
                    <button aria-current={sample.base() === example.sample ? "true" : undefined} onClick={() => open(example.sample)}>
                      {example.label}
                    </button>
                  )}
                </For>
              </div>
            )}
          </For>
        </nav>
        <div class="editing">
          <div class="files">
            <For each={sample.files()}>
              {(file, at) => (
                <span class={sample.shown() === file ? "file" : "file other"} onClick={() => sample.showFile(file)}>
                  {file}
                  <Show when={at() === 0 && sample.edited()}>
                    <i class="edited" />
                    <button
                      aria-label="Reset"
                      onClick={event => {
                        event.stopPropagation();
                        sample.reset();
                      }}
                    >
                      ↺
                    </button>
                  </Show>
                </span>
              )}
            </For>
            <span class="spacer" />
            <div class="tools">
              <Show when={sample.answer()}>
                {now => (
                  <span class={`status ${tone(now())}`.trim()}>
                    <i />
                    {status(now())}
                  </span>
                )}
              </Show>
              <VimButton sample={sample} />
              <Show when={checks}>
                <button onClick={sample.formatNow}>Format</button>
              </Show>
              <button onClick={share}>{copied() ? "Copied" : "Share"}</button>
              <RunButton sample={sample} />
            </div>
          </div>
          <div class="code" ref={mount} />
          <div class="panel" style={{ height: `${tall()}px` }}>
            <div class="grip" role="separator" aria-orientation="horizontal" aria-label="Resize" tabindex="0" onPointerDown={pull} onKeyDown={nudge} onDblClick={event => resize(event.currentTarget, usual)} />
            <div class="tabs">
              <button aria-selected={tab() === "output" ? "true" : "false"} onClick={() => setPicked({ tab: "output", of: sample.answer() })}>
                Output
              </button>
              <button aria-selected={tab() === "problems" ? "true" : "false"} onClick={() => setPicked({ tab: "problems", of: sample.answer() })}>
                Problems
                <Show when={problems() > 0}>
                  <i class={tone(sample.answer()!)}>{problems()}</i>
                </Show>
              </button>
              <span class="spacer" />
              <Show when={sample.stage() === undefined && sample.answer()?.exit !== undefined}>
                <span class="meta">
                  exit {sample.answer()?.exit} · {sample.answer()?.ms} ms
                </span>
              </Show>
            </div>
            <Show when={sample.stage() !== undefined}>
              <Show when={sample.starting() !== undefined} fallback={<pre><For each={pieces(sample.printing() ?? "", isTest(sample.base().file))}>{piece => <span class={piece.as}>{piece.text}</span>}</For></pre>}>
                <Progress stage={sample.starting()} file={sample.base().file} />
              </Show>
            </Show>
            <Show when={sample.stage() === undefined && sample.answer()}>
              {now => (
                <Show when={tab() === "problems"} fallback={<pre><For each={pieces(now().output ?? "", isTest(sample.base().file))}>{piece => <span class={piece.as}>{piece.text}</span>}</For></pre>}>
                  <Problems problems={now().problems} goTo={sample.goTo} />
                </Show>
              )}
            </Show>
          </div>
        </div>
        <aside class="inspector">
          <div class="title">Types</div>
          <Show when={sample.types()}>
            {types => (
              <>
                <Show when={types().queries.length > 0}>
                  <div class="group">
                    <b>Queries</b>
                    <For each={types().queries}>
                      {query => (
                        <section>
                          <div class="heading">
                            <span>{query.text}</span>
                            <span>{query.line}</span>
                          </div>
                          <QueryRows query={query} />
                        </section>
                      )}
                    </For>
                  </div>
                </Show>
                <Show when={types().tables.length > 0}>
                  <div class="group">
                    <b>Schema</b>
                    <For each={types().tables}>
                      {table => (
                        <section>
                          <div class="heading">
                            <span>{table.name}</span>
                            <span>{table.line}</span>
                          </div>
                          <TableRows table={table} />
                        </section>
                      )}
                    </For>
                  </div>
                </Show>
              </>
            )}
          </Show>
        </aside>
      </div>
    </>
  );
}

const root = document.getElementById("playground")!;
const groups: Group[] = JSON.parse(root.dataset.groups!);
const others: Sample[] = JSON.parse(root.dataset.others ?? "[]");
root.textContent = "";
root.classList.remove("waiting");
render(() => <Playground groups={groups} others={others} />, root);
