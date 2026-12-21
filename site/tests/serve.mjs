// The built site as plain files on loopback, as a static host would serve it, with a note of everything it sent.
//
//   node tests/serve.mjs [PORT]    serves dist/ until it's stopped
//
// What a real host has to do is what this does: call a `.wasm` file `application/wasm`, let a browser keep what's named for its
// contents (`/_astro/` and the toolchain's pieces) for good, and have it ask again for the rest. `gzip` compresses what it sends,
// with the length said, as a host with files compressed ahead of time does. `pace` is how many bytes of the toolchain it sends in a
// second, as loopback is otherwise done before a page can say how far along it is.
import { createReadStream, existsSync, readFileSync, statSync } from "node:fs";
import { createServer } from "node:http";
import { extname, join, normalize, resolve } from "node:path";
import { Readable, Transform } from "node:stream";
import { gzipSync } from "node:zlib";

const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript",
  ".css": "text/css",
  ".json": "application/json",
  ".wasm": "application/wasm",
  ".tar": "application/x-tar",
  ".woff2": "font/woff2",
  ".webp": "image/webp",
  ".png": "image/png",
  ".svg": "image/svg+xml",
};

// Lets through `pace` bytes a second, a piece every 20 ms.
const paced = pace => {
  const started = performance.now();
  let passed = 0;
  return new Transform({
    transform(chunk, _, done) {
      passed += chunk.length;
      setTimeout(() => done(null, chunk), Math.max((passed / pace) * 1000 - (performance.now() - started), 0));
    },
  });
};

export function serve({ root = resolve(import.meta.dirname, "../dist"), port = 0, gzip = false, pace = 0 } = {}) {
  const sent = []; // { path, status, bytes }
  const compressed = new Map();
  const server = createServer((request, response) => {
    const path = normalize(decodeURIComponent(new URL(request.url, "http://localhost").pathname));
    const file = [path, join(path, "index.html"), path + ".html"].map(each => join(root, each)).find(each => existsSync(each) && statSync(each).isFile());
    const answer = (status, headers, bytes) => {
      sent.push({ path, status, bytes });
      response.writeHead(status, headers);
    };
    if (file === undefined) {
      answer(404, {}, 0);
      return response.end("not found");
    }
    const send = from => (pace > 0 && path.startsWith("/toolchain/") ? from.pipe(paced(pace)) : from).pipe(response);
    const stat = statSync(file);
    const tag = `"${stat.size}-${Math.round(stat.mtimeMs)}"`;
    const forGood = path.startsWith("/_astro/") || /^\/toolchain\/[\w-]+-[0-9a-f]{12}(-\d+)?\.\w+$/.test(path);
    const headers = {
      "content-type": TYPES[extname(file)] ?? "application/octet-stream",
      "cache-control": forGood ? "public, max-age=31536000, immutable" : "no-cache",
      etag: tag,
    };
    if (request.headers["if-none-match"] === tag) {
      answer(304, headers, 0);
      return response.end();
    }
    if (gzip && /gzip/.test(request.headers["accept-encoding"] ?? "") && ![".woff2", ".webp", ".png"].includes(extname(file))) {
      if (!compressed.has(file)) compressed.set(file, gzipSync(readFileSync(file), { level: 6 }));
      const body = compressed.get(file);
      answer(200, { ...headers, "content-encoding": "gzip", "content-length": body.length }, body.length);
      return send(Readable.from(chunks(body), { objectMode: false }));
    }
    answer(200, { ...headers, "content-length": stat.size }, stat.size);
    send(createReadStream(file));
  });
  return new Promise(started =>
    server.listen(port, "127.0.0.1", () =>
      started({ url: `http://127.0.0.1:${server.address().port}`, sent, close: () => new Promise(closed => (server.closeAllConnections(), server.close(closed))) }),
    ),
  );
}

function* chunks(bytes) {
  for (let at = 0; at < bytes.length; at += 65536) yield bytes.subarray(at, at + 65536);
}

if (import.meta.filename === process.argv[1]) console.log("serving", (await serve({ port: Number(process.argv[2] ?? 4321), gzip: process.env.GZIP === "1" })).url);
