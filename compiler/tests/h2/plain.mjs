// Servers for `import std/fetch` speaking HTTP/2 without TLS, as tests/h2/test.sh runs it: `node plain.mjs`. Node's `http2.createServer`, which is HTTP/2 by prior knowledge
// only, an HTTP/1.1 server, and one that takes connections and says nothing. It prints `port N`, `oldport N` and `silentport N`, and runs until it's killed.
import http from "node:http";
import http2 from "node:http2";
import net from "node:net";

let sessions = 0;
const server = http2.createServer();
server.on("session", () => sessions++);
server.on("stream", (stream, headers) => {
  const path = headers[":path"];
  if (path === "/sessions") {
    stream.respond({ ":status": 200 });
    stream.end(String(sessions));
  } else if (path === "/trailers") {
    stream.respond({ ":status": 200, "content-type": "text/plain" }, { waitForTrailers: true });
    stream.on("wantTrailers", () => stream.sendTrailers({ "grpc-status": "0", "grpc-message": "from node" }));
    stream.end("node says hi\n");
  } else if (path === "/echo") {
    // Each piece back as it comes, so the response is going before the request has ended.
    stream.respond({ ":status": 200 });
    let length = 0;
    stream.on("data", (d) => {
      length += d.length;
      stream.write(d);
    });
    stream.on("end", () => stream.end());
  } else if (path === "/drip") {
    // Pieces with a pause between them, so a client reads them as they come.
    stream.respond({ ":status": 200 });
    let left = 5;
    const next = () => {
      if (left-- === 0) return stream.end();
      stream.write(`piece ${4 - left}\n`);
      setTimeout(next, 30);
    };
    next();
  } else if (path === "/goaway") {
    // The answer, then a GOAWAY that says this stream was the last.
    stream.respond({ ":status": 200 });
    stream.end("bye\n", () => stream.session.goaway(0, stream.id));
  } else {
    stream.respond({ ":status": 200 });
    stream.end(`hello ${path}\n`);
  }
});

const old = http.createServer((req, res) => res.end("only HTTP/1.1 here\n"));
const silent = net.createServer(() => {});

server.listen(0, "127.0.0.1", () => {
  old.listen(0, "127.0.0.1", () => {
    silent.listen(0, "127.0.0.1", () => {
      console.log(`oldport ${old.address().port}`);
      console.log(`silentport ${silent.address().port}`);
      console.log(`port ${server.address().port}`);
    });
  });
});
