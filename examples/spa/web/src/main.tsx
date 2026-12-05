// The whole page. `src/api.d.ts` is made from the server's own document: `bun run types`, or by `bun run dev` whenever the server starts again.
import { For, Show, createSignal } from "solid-js";
import { render } from "@solidjs/web";
import createClient from "openapi-fetch";
import type { components, paths } from "./api";

type Card = components["schemas"]["Card"];
type User = components["schemas"]["User"];
type FirstPage = components["schemas"]["FirstPage"];

const api = createClient<paths>();

// The server puts what the page shows first in the page itself, as `/api/first-page` would answer. Vite's own server doesn't, so then it's asked for.
async function firstPage(): Promise<FirstPage> {
  const sent = document.getElementById("first-page");
  if (sent) return JSON.parse(sent.textContent ?? "");
  return (await api.GET("/api/first-page")).data ?? { cards: [] };
}

function Board(props: { user: User; cards: Card[] }) {
  const [cards, setCards] = createSignal<Card[]>(() => props.cards);
  const [problem, setProblem] = createSignal("");
  const [title, setTitle] = createSignal("");

  // Each answer replaces the card it was about, or says what went wrong.
  const settle = (answer: { data?: Card; error?: { title?: string; code?: string } }, id?: string) => {
    if (answer.error || !answer.data) return setProblem(answer.error?.title ?? "That didn't work.");
    const card = answer.data;
    setProblem("");
    setCards(all => (id ? all.map(c => (c.id === id ? card : c)) : [...all, card]));
  };
  const add = async (event: SubmitEvent) => {
    event.preventDefault();
    settle(await api.POST("/api/cards", { body: { title: title() } }));
    setTitle("");
  };
  const toggle = async (card: Card) => settle(await api.PATCH("/api/cards/{id}", { params: { path: { id: card.id } }, body: { done: !card.done } }), card.id);
  const remove = async (card: Card) => {
    const { error } = await api.DELETE("/api/cards/{id}", { params: { path: { id: card.id } } });
    if (error) return setProblem(error.title ?? "That didn't work.");
    setCards(all => all.filter(c => c.id !== card.id));
  };

  return (
    <main>
      <header>
        <h1>Board</h1>
        <form method="post" action="/auth/logout">
          {props.user.name} <button>Log out</button>
        </form>
      </header>
      <ul>
        <For each={cards()}>
          {card => (
            <li class={{ done: card.done }}>
              <input type="checkbox" checked={card.done} disabled={card.owner !== props.user.name} onChange={() => toggle(card)} />
              <span class="title">{card.title}</span>
              <span class="owner">{card.owner}</span>
              <Show when={props.user.roles.includes("board-admin")}>
                <button onClick={() => remove(card)}>Remove</button>
              </Show>
            </li>
          )}
        </For>
      </ul>
      <form onSubmit={add}>
        <input name="title" placeholder="Something to do" required maxlength={200} value={title()} onInput={e => setTitle(e.currentTarget.value)} />
        <button>Add</button>
      </form>
      <p role="alert">{problem()}</p>
    </main>
  );
}

const first = await firstPage();
render(() => (first.user ? <Board user={first.user} cards={first.cards} /> : <p><a href="/auth/login">Log in</a> to see the board.</p>), document.body);
