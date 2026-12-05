// Node's `http2` sending bodies that tests/h2/server.slop reads a piece at a time: `node pieces.mjs PORT`, against a server started with MAX_BUFFERED=4000000.
// Each line is `ok` or `FAILED`, then what.
import http2 from "node:http2";

const [port] = process.argv.slice(2);
let failed = 0;
const check = (what, good, seen) => {
  if (good) {
    console.log(`ok ${what}`);
  } else {
    failed++;
    console.log(`FAILED ${what}: ${seen}`);
  }
};
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

// A request whose body goes as `pieces`, each written once the one before has been taken, with `gap` ms between: its status, headers and body.
function send(session, path, pieces, gap = 0) {
  return new Promise((resolve) => {
    const req = session.request({ ":path": path, ":method": "POST" });
    const chunks = [];
    let head = {};
    req.on("response", (h) => (head = h));
    req.on("data", (d) => chunks.push(d));
    req.on("end", () => resolve({ status: head[":status"], head, body: Buffer.concat(chunks) }));
    req.on("error", (e) => resolve({ error: e.code || String(e) }));
    (async () => {
      for (const p of pieces) {
        if (!req.write(p)) await new Promise((r) => req.once("drain", r));
        if (gap) await wait(gap);
      }
      req.end();
    })();
  });
}

const counted = (session) =>
  new Promise((resolve) => {
    const req = session.request({ ":path": "/count" });
    const chunks = [];
    req.on("data", (d) => chunks.push(d));
    req.on("end", () => resolve(JSON.parse(Buffer.concat(chunks).toString())));
  });

async function main() {
  const session = http2.connect(`http://127.0.0.1:${port}`);

  // Pieces of many sizes, some with time between them so they're read apart.
  const sizes = [1, 7, 100, 16383, 16384, 16385, 65535, 65536, 65537, 100000, 3, 300000, 1];
  let seed = 7;
  const pieces = sizes.map((n) => Buffer.from(Array.from({ length: n }, () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) & 0xff)));
  const whole = Buffer.concat(pieces);
  const quick = await send(session, "/pieces", pieces);
  check("pieces of many sizes", quick.status === 200 && quick.body.equals(whole), `${quick.status} ${quick.body.length} of ${whole.length}`);
  const spaced = await send(session, "/pieces", pieces, 20);
  check("and with time between them, read as they come", spaced.status === 200 && spaced.body.equals(whole) && Number(spaced.head["x-pieces"]) >= sizes.length, `${spaced.status} ${spaced.head["x-pieces"]} pieces`);

  // A client that stops sending: the route's `wait` of 500 ms, not the server's `readTimeout`.
  const before = Date.now();
  const stalled = await new Promise((resolve) => {
    const req = session.request({ ":path": "/stall", ":method": "POST" });
    let head = {};
    req.on("response", (h) => (head = h));
    req.on("data", () => {});
    req.on("end", () => resolve(head));
    req.on("error", (e) => resolve({ error: e.code }));
    req.write(Buffer.alloc(10000, 1));
  });
  check("a client that stops sending gets a 408", stalled[":status"] === 408 && stalled["x-read"] === "10000" && Date.now() - before < 3000, `${JSON.stringify(stalled)} after ${Date.now() - before} ms`);

  // A client that goes in the middle of a body: the handler's `read` says it was cut short. (Node's `close` ends the body before its reset, so hostile.c
  // sends a reset alone.)
  const cutBefore = (await counted(session)).cut;
  const going = http2.connect(`http://127.0.0.1:${port}`);
  const reset = going.request({ ":path": "/pieces?ms=10", ":method": "POST" });
  reset.on("error", () => {});
  reset.write(Buffer.alloc(100000, 2));
  await wait(200);
  going.destroy();
  let cut = cutBefore;
  for (let i = 0; i < 100 && cut === cutBefore; i++) {
    await wait(20);
    cut = (await counted(session)).cut;
  }
  check("a client that goes in the middle of a body is CutShort", cut === cutBefore + 1, `${cutBefore} then ${cut}`);

  // Both ways at once: each piece is answered by an event before the next is sent, on the one stream.
  const chat = session.request({ ":path": "/chat", ":method": "POST" });
  let events = "";
  let wake = null;
  chat.on("data", (d) => {
    events += d.toString();
    if (wake) wake();
  });
  const ended = new Promise((r) => chat.on("end", r));
  const heard = (want) =>
    new Promise((resolve) => {
      const look = () => (events.includes(want) ? resolve(true) : (wake = look));
      look();
    });
  let rounds = 0;
  for (let i = 1; i <= 10; i++) {
    chat.write(`hello ${i}`);
    const got = await Promise.race([heard(`data: ${i}: hello ${i}\n`), wait(3000).then(() => false)]);
    if (!got) break;
    rounds++;
  }
  chat.end();
  await Promise.race([ended, wait(3000)]);
  const total = Array.from({ length: 10 }, (_, i) => `hello ${i + 1}`.length).reduce((a, b) => a + b);
  check("both ways at once: an event for each piece before the next is sent", rounds === 10 && events.includes(`data: end 10 ${total}\n`), `${rounds} rounds: ${JSON.stringify(events.slice(-80))}`);

  // The cap on what all of a connection's streams hold: with 4,000,000 bytes, twelve of 900,000 at once can't all be held, and the rest get a 503.
  const held = http2.connect(`http://127.0.0.1:${port}`);
  const body = Buffer.alloc(900000, 3);
  const many = await Promise.all(Array.from({ length: 12 }, () => send(held, "/hold?ms=1500", [body])));
  const ok = many.filter((m) => m.status === 200 && m.body.toString() === "held 900000\n").length;
  const busy = many.filter((m) => m.status === 503).length;
  check("past maxBuffered, a 503", ok >= 1 && ok <= 5 && busy >= 7 && ok + busy === 12, `${ok} held, ${busy} 503, ${JSON.stringify(many.map((m) => m.status ?? m.error))}`);
  const after = await send(held, "/hold?ms=1", [body]);
  check("and once they're done, there's room again", after.status === 200, after.status);
  held.close();

  session.close();
  process.exit(failed ? 1 : 0);
}

main().catch((e) => {
  console.log(`FAILED ${e.stack}`);
  process.exit(1);
});
