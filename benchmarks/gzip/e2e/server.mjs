// The same as server.slop, for Node and Bun: each row encoded by itself and written in 64 KiB pieces, each flushed through zlib.
import http from "node:http";
import zlib from "node:zlib";

const statuses = ["draft", "paid", "shipped", "refunded"];

function written(stream, data) {
  return new Promise((resolve) => {
    if (stream.write(data)) resolve();
    else stream.once("drain", resolve);
  });
}

async function send(res, n, compress) {
  res.setHeader("Content-Type", "application/json");
  let out = res;
  let gz = null;
  if (compress) {
    res.setHeader("Content-Encoding", "gzip");
    gz = zlib.createGzip();
    gz.pipe(res);
    out = gz;
  }
  const flush = async (text) => {
    await written(out, text);
    if (gz) await new Promise((resolve) => gz.flush(resolve));
  };
  let piece = [];
  let held = 0;
  for (let i = 0; i < n; i++) {
    const who = i % 1000;
    const text = JSON.stringify({ id: i, name: `Customer ${who}`, email: `customer${who}@example.com`, status: statuses[i % 4], totalCents: (i * 7) % 100000, note: i % 3 === 0 ? null : "left at the door", active: i % 2 === 0 });
    piece.push(i === 0 ? "[" : ",", text);
    held += text.length + 1;
    if (held >= 65536) {
      await flush(piece.join(""));
      piece = [];
      held = 0;
    }
  }
  piece.push("]");
  await flush(piece.join(""));
  out.end();
}

http.createServer((req, res) => {
  const url = new URL(req.url, "http://x");
  send(res, Number(url.searchParams.get("n")), url.pathname === "/rows");
}).listen(Number(process.argv[2]), "127.0.0.1");
