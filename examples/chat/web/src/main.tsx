// The whole client. `src/api.d.ts` is made from the server's own document: `npm run types`.
import { For, createSignal, onSettled } from "solid-js";
import { render } from "@solidjs/web";
import createClient from "openapi-fetch";
import type { paths } from "./api";

const api = createClient<paths>();
type Message = paths["/api/messages/stream"]["get"]["responses"][200]["content"]["text/event-stream"];

function App() {
  const [messages, setMessages] = createSignal<Message[]>([]);
  const [author, setAuthor] = createSignal("");
  const [text, setText] = createSignal("");

  // Loads the messages already there, then streams what comes after. The stream reconnects by itself and sends the last id it saw.
  onSettled(() => {
    api.GET("/api/messages").then(({ data }) => {
      const loaded = data ?? [];
      setMessages(loaded);
      const stream = new EventSource(`/api/messages/stream?after=${loaded.at(-1)?.id ?? 0}`);
      stream.onmessage = event => {
        const message: Message = JSON.parse(event.data);
        setMessages(all => [...all, message]);
      };
    });
  });

  const send = async (event: SubmitEvent) => {
    event.preventDefault();
    await api.POST("/api/messages", { body: { author: author() || "anonymous", text: text() } });
    setText("");
  };

  return (
    <main>
      <h1>Chat</h1>
      <ul>
        <For each={messages()}>
          {message => (
            <li>
              <b>{message.author}</b> {message.text}
            </li>
          )}
        </For>
      </ul>
      <form onSubmit={send}>
        <input placeholder="Name" value={author()} onInput={e => setAuthor(e.currentTarget.value)} />
        <input placeholder="Say something" required value={text()} onInput={e => setText(e.currentTarget.value)} />
        <button>Send</button>
      </form>
    </main>
  );
}

render(() => <App />, document.body);
