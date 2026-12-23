// A sample that can be edited. It takes over each `[data-sample]` card, whose attribute is the sample and what the compiler said of it at
// build time.
import { For, Show } from "solid-js";
import { render } from "@solidjs/web";
import { isTest } from "../compiler";
import type { Sample } from "../samples";
import { pieces, status, title } from "../shown";
import { Problems, Progress, QueryRows, RunButton, TableRows, VimButton, editing, linkTo } from "./sample";

type Break = { label: string; from: string; to: string };

function Editable(props: Sample & { breaks?: Break }) {
  const sample = editing(props);
  return (
    <>
      <header>
        <span class="file">{props.file}</span>
        <Show when={sample.edited()}>
          <span class="edited" />
        </Show>
        <Show when={sample.answer()}>
          {now => (
            <span class={now().problems.length > 0 ? "status bad" : "status"}>
              <i />
              {status(now())}
            </span>
          )}
        </Show>
        <span class="spacer" />
        <Show when={props.breaks !== undefined && sample.code().includes(props.breaks.from) ? props.breaks : undefined}>
          {breaks => (
            <button class="break" onClick={() => sample.write(sample.text().replace(breaks().from, breaks().to))}>
              {breaks().label}
            </button>
          )}
        </Show>
        <Show when={sample.edited()}>
          <button class="quiet" aria-label="Reset" onClick={sample.reset}>
            ↺
          </button>
        </Show>
        <VimButton sample={sample} />
        <a class="quiet" href={`/playground#${props.file.replace(".slop", "")}`} onClick={event => sample.edited() && (event.currentTarget.href = linkTo(sample.text()))}>
          Open in playground
        </a>
        <RunButton sample={sample} />
      </header>
      <div class="body">
        <div class="code" ref={sample.mount} />
        <Show when={sample.answer() !== undefined || sample.types() !== undefined || sample.stage() !== undefined}>
          <aside>
            <Show when={sample.types()}>
              {types => (
                <>
                  <For each={types().queries.filter(query => query.takes.length > 0 || query.gives.some(field => field.name !== ""))}>
                    {query => (
                      <section>
                        <div class="heading">
                          <b>{query.text}</b>
                          <span>line {query.line}</span>
                        </div>
                        <QueryRows query={query} />
                      </section>
                    )}
                  </For>
                  <For each={types().tables}>
                    {table => (
                      <section>
                        <div class="heading">
                          <b>{table.name}</b>
                          <span>schema</span>
                        </div>
                        <TableRows table={table} />
                      </section>
                    )}
                  </For>
                </>
              )}
            </Show>
            <Show when={sample.stage() !== undefined}>
              <section class="said">
                <div class="heading">
                  <b>Output</b>
                </div>
                <Show when={sample.starting() !== undefined} fallback={<pre><For each={pieces(sample.printing() ?? "", isTest(props.file))}>{piece => <span class={piece.as}>{piece.text}</span>}</For></pre>}>
                  <Progress stage={sample.starting()} file={props.file} />
                </Show>
              </section>
            </Show>
            <Show when={sample.stage() === undefined && sample.answer()}>
              {now => (
                <Show when={now().problems.length > 0 || now().output !== undefined}>
                  <section class="said">
                    <div class="heading">
                      <b>{title(now())}</b>
                      <Show when={now().exit !== undefined}>
                        <span>
                          exit {now().exit} · {now().ms} ms
                        </span>
                      </Show>
                    </div>
                    <Show when={now().problems.length > 0} fallback={<pre><For each={pieces(now().output ?? "", isTest(props.file))}>{piece => <span class={piece.as}>{piece.text}</span>}</For></pre>}>
                      <Problems problems={now().problems} goTo={sample.goTo} />
                    </Show>
                  </section>
                </Show>
              )}
            </Show>
          </aside>
        </Show>
      </div>
    </>
  );
}

for (const card of document.querySelectorAll<HTMLElement>("[data-sample]")) {
  const sample: Sample = JSON.parse(card.dataset.sample!);
  card.textContent = "";
  const breaks: Break | undefined = card.dataset.break ? JSON.parse(card.dataset.break) : undefined;
  render(() => <Editable {...sample} breaks={breaks} />, card);
}
