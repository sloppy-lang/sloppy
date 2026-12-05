// Node's `http2` against tests/h2/server.slop: `node node.mjs PLAIN_PORT TLS_PORT CERT`. Each line is `ok` or `FAILED`, then what.
import fs from "node:fs";
import http2 from "node:http2";

const [plainPort, tlsPort, certFile] = process.argv.slice(2);
const ca = fs.readFileSync(certFile);
let failed = 0;
const check = (what, good, seen) => {
  if (good) {
    console.log(`ok ${what}`);
  } else {
    failed++;
    console.log(`FAILED ${what}: ${seen}`);
  }
};

// One request: its status, headers, body and trailers, or what went wrong.
function ask(session, headers, body) {
  return new Promise((resolve) => {
    const req = session.request(headers, { endStream: body === undefined });
    const chunks = [];
    let head = {};
    let trailers = null;
    req.on("response", (h) => (head = h));
    req.on("trailers", (t) => (trailers = t));
    req.on("data", (d) => chunks.push(d));
    req.on("end", () => resolve({ status: head[":status"], head, body: Buffer.concat(chunks), trailers }));
    req.on("error", (e) => resolve({ error: e.code || String(e) }));
    if (body !== undefined) req.end(body);
  });
}

const counted = async (session) => JSON.parse((await ask(session, { ":path": "/count" })).body.toString());
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

async function main() {
  const plain = http2.connect(`http://127.0.0.1:${plainPort}`);
  const r = await ask(plain, { ":path": "/?q=node" });
  check("prior knowledge", r.status === 200 && r.body.toString() === `hello 127.0.0.1:${plainPort} node\n`, JSON.stringify(r));

  const secure = http2.connect(`https://localhost:${tlsPort}`, { ca });
  const s = await ask(secure, { ":path": "/" });
  check("over TLS, chosen by ALPN", s.status === 200 && secure.alpnProtocol === "h2", `${s.status} ${secure.alpnProtocol}`);

  // Trailers, as gRPC needs them.
  const t = await ask(plain, { ":path": "/trailers" });
  check("trailers", t.body.toString() === "with trailers\n" && t.trailers && t.trailers["grpc-status"] === "0" && t.trailers["grpc-message"] === "all good", JSON.stringify(t.trailers));
  const only = await ask(plain, { ":path": "/trailers-only" });
  check("trailers with no body", only.status === 200 && only.body.length === 0 && only.trailers && only.trailers["grpc-status"] === "5", JSON.stringify(only.trailers));

  // More streams at once than the server takes: node holds the rest back, as SETTINGS say, and all are answered.
  const many = await Promise.all(Array.from({ length: 300 }, (_, i) => ask(plain, { ":path": `/slow?ms=${20 + (i % 50)}` })));
  check("300 at once, past maxStreams", many.every((m, i) => m.status === 200 && m.body.toString() === `slept ${20 + (i % 50)}\n`), many.filter((m) => m.status !== 200).length);

  // Small windows on the client's side: the server sends no more than they allow, and waits for more.
  const narrow = http2.connect(`http://127.0.0.1:${plainPort}`, { settings: { initialWindowSize: 1000 } });
  const big = await ask(narrow, { ":path": "/big?n=2000000" });
  check("a big response through a window of 1000", big.status === 200 && big.body.length === 2000000, `${big.status} ${big.body.length}`);
  const upload = Buffer.alloc(900000, 7);
  const echoed = await Promise.all([1, 2, 3].map(() => ask(narrow, { ":path": "/echo", ":method": "POST" }, upload)));
  check("three big bodies both ways at once", echoed.every((e) => e.status === 200 && Buffer.compare(e.body, upload) === 0), echoed.map((e) => `${e.status} ${e.body && e.body.length}`).join(","));
  narrow.close();

  // Over maxBody: a 413, and the connection carries on.
  const tooBig = await ask(plain, { ":path": "/echo", ":method": "POST" }, Buffer.alloc(1100000, 1));
  check("over maxBody", tooBig.status === 413, JSON.stringify(tooBig.status ?? tooBig.error));
  const after = await ask(plain, { ":path": "/" });
  check("and the connection goes on", after.status === 200, after.status);

  // A stream cancelled in the middle: its handler's `req.gone` is cancelled, and nothing else is.
  const before = await counted(plain);
  const req = plain.request({ ":path": "/slow?ms=4000" });
  req.on("error", () => {});
  await wait(300);
  req.close(http2.constants.NGHTTP2_CANCEL);
  let seen = before;
  for (let i = 0; i < 100 && seen.gone === before.gone; i++) {
    await wait(20);
    seen = await counted(plain);
  }
  check("a reset stream's req.gone is cancelled", seen.gone === before.gone + 1 && seen.finished === before.finished + 1, JSON.stringify(seen));

  // An event stream, read for a while and then left.
  const events = await new Promise((resolve) => {
    const ev = plain.request({ ":path": "/events?every=5" });
    let text = "";
    ev.on("response", (h) => (ev.contentType = h["content-type"]));
    ev.on("data", (d) => {
      text += d;
      if ((text.match(/data: /g) || []).length >= 5) {
        ev.close(http2.constants.NGHTTP2_CANCEL);
        resolve({ text, type: ev.contentType });
      }
    });
    ev.on("error", () => {});
  });
  check("an event stream", events.type === "text/event-stream" && events.text.startsWith("data: event 0\n\ndata: event 1\n\n"), JSON.stringify(events));
  let streaming = await counted(plain);
  for (let i = 0; i < 100 && streaming.events !== 0; i++) {
    await wait(20);
    streaming = await counted(plain);
  }
  check("and its handler ends when the client leaves", streaming.events === 0, JSON.stringify(streaming));

  const head = await ask(plain, { ":path": "/", ":method": "HEAD" });
  check("HEAD", head.status === 200 && head.body.length === 0 && head.head["content-length"] === `${`hello 127.0.0.1:${plainPort} \n`.length}`, JSON.stringify(head.head));

  plain.close();
  secure.close();
  console.log(failed ? `${failed} FAILED` : "all ok");
  process.exit(failed ? 1 : 0);
}

main().catch((e) => {
  console.log(`FAILED with ${e.stack}`);
  process.exit(1);
});
