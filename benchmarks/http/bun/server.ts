// The benchmark app, on Bun.serve and its native router, with no framework. See ../README.md.
const text = { "Content-Type": "text/plain; charset=utf-8" };
const json = { "Content-Type": "application/json" };

// POST /work, the same steps in every server here: a checksum of the body, then its lines added up by SKU in a hash table, sorted, and written out.
function work(body: string): string {
  let digest = 2166136261;
  for (let pass = 0; pass < 4; pass++) {
    for (let i = 0; i < body.length; i++) {
      digest = Math.imul(digest ^ body.charCodeAt(i), 16777619) >>> 0;
    }
  }
  const tallies = new Map<string, { sku: string; quantity: number; cents: number }>();
  let lines = 0;
  let total = 0;
  for (const line of body.split("\n")) {
    if (line === "") continue;
    const fields = line.split(",");
    const quantity = Number.parseInt(fields[1], 10);
    const cents = Number.parseInt(fields[2], 10);
    let tally = tallies.get(fields[0]);
    if (!tally) {
      tally = { sku: fields[0], quantity: 0, cents: 0 };
      tallies.set(fields[0], tally);
    }
    tally.quantity += quantity;
    tally.cents += quantity * cents;
    lines++;
    total += quantity * cents;
  }
  const sorted = [...tallies.values()].sort((a, b) => b.cents - a.cents || (a.sku < b.sku ? -1 : a.sku > b.sku ? 1 : 0));
  const items = sorted.map((t) => `{"sku":"${t.sku}","quantity":${t.quantity},"cents":${t.cents}}`);
  return `{"lines":${lines},"total":${total},"digest":${digest},"items":[${items.join(",")}]}`;
}

Bun.serve({
  hostname: "127.0.0.1",
  port: 18082,
  reusePort: process.env.REUSEPORT === "1", // so that several copies can share the port
  tls: process.env.TLS_CERT ? { cert: Bun.file(process.env.TLS_CERT), key: Bun.file(process.env.TLS_KEY!) } : undefined,
  routes: {
    "/plaintext": () => new Response("Hello, World!", { headers: text }),
    "/json": () => Response.json({ message: "Hello, World!" }),
    "/users/:id": (req) => Response.json({ id: req.params.id }),
    "/echo": {
      POST: async (req) => new Response(await req.text(), { headers: text }),
    },
    "/work": {
      POST: async (req) => new Response(work(await req.text()), { headers: json }),
    },
  },
  fetch: () => new Response("Not Found\n", { status: 404 }),
});
