// A row of pills that shows one of the panels already on the page. Each `[data-tabs]` has `[data-panel]` children, named by `data-label`.
import { For, createEffect, createSignal } from "solid-js";
import { render } from "@solidjs/web";

function Tabs(props: { panels: HTMLElement[] }) {
  const [shown, setShown] = createSignal(0);
  createEffect(shown, index => {
    props.panels.forEach((panel, at) => (panel.hidden = at !== index));
    window.dispatchEvent(new Event("resize")); // an editor that was hidden measures itself again
  });
  return (
    <div class="switcher" role="tablist">
      <For each={props.panels}>
        {(panel, at) => (
          <button role="tab" aria-selected={shown() === at() ? "true" : "false"} onClick={() => setShown(at())}>
            {panel.dataset.label}
          </button>
        )}
      </For>
    </div>
  );
}

for (const group of document.querySelectorAll<HTMLElement>("[data-tabs]")) {
  const panels = [...group.querySelectorAll<HTMLElement>("[data-panel]")];
  const row = document.createElement("div");
  group.prepend(row);
  render(() => <Tabs panels={panels} />, row);
}
