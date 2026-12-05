// The benchmark app, on node:http with no framework. See ../README.md.
import { readFileSync } from "node:fs";
import http from "node:http";
import https from "node:https";

// Not writeHead, which would commit to chunked encoding before knowing the length.
function send(res, type, body) {
  res.setHeader("Content-Type", type);
  res.end(body);
}

// POST /work, the same steps in every server here: a checksum of the body, then its lines added up by SKU in a hash table, sorted, and written out.
function work(body) {
  let digest = 2166136261;
  for (let pass = 0; pass < 4; pass++) {
    for (let i = 0; i < body.length; i++) {
      digest = Math.imul(digest ^ body.charCodeAt(i), 16777619) >>> 0;
    }
  }
  const tallies = new Map();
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

const users = /^\/users\/([^/]+)$/;

function answer(req, res) {
    if (req.method === "GET" && req.url === "/plaintext") {
      send(res, "text/plain; charset=utf-8", "Hello, World!");
    } else if (req.method === "GET" && req.url === "/json") {
      send(res, "application/json", JSON.stringify({ message: "Hello, World!" }));
    } else if (req.method === "GET" && users.test(req.url)) {
      send(res, "application/json", JSON.stringify({ id: decodeURIComponent(users.exec(req.url)[1]) }));
    } else if (req.method === "POST" && req.url === "/echo") {
      const chunks = [];
      req.on("data", (chunk) => chunks.push(chunk));
      req.on("end", () => send(res, "text/plain; charset=utf-8", Buffer.concat(chunks)));
    } else if (req.method === "POST" && req.url === "/work") {
      const chunks = [];
      req.on("data", (chunk) => chunks.push(chunk));
      req.on("end", () => send(res, "application/json", work(Buffer.concat(chunks).toString())));
    } else {
      res.statusCode = 404;
      res.end("Not Found\n");
    }
}

// With TLS_CERT and TLS_KEY it's TLS.
const server = process.env.TLS_CERT
  ? https.createServer({ cert: readFileSync(process.env.TLS_CERT), key: readFileSync(process.env.TLS_KEY) }, answer)
  : http.createServer(answer);
server.listen(18083, "127.0.0.1");
