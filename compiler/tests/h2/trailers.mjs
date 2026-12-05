// A second server for fetch to read trailers from, as tests/h2/test.sh runs it: `node trailers.mjs CERT KEY`. Node's `http2` over TLS and its `http` over plain
// HTTP/1.1, where the body goes chunked, each send a body and then two trailers. It prints `tlsport N` and `port N`, and runs until it's killed.
import fs from "node:fs";
import http from "node:http";
import http2 from "node:http2";

const [certFile, keyFile] = process.argv.slice(2);
const trailers = { "grpc-status": "0", "grpc-message": "from node" };

const secure = http2.createSecureServer({ cert: fs.readFileSync(certFile), key: fs.readFileSync(keyFile) });
secure.on("stream", (stream) => {
  stream.respond({ ":status": 200, "content-type": "text/plain" }, { waitForTrailers: true });
  stream.on("wantTrailers", () => stream.sendTrailers(trailers));
  stream.end("node says hi\n");
});

const plain = http.createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/plain", trailer: "grpc-status, grpc-message" });
  res.write("node says hi\n");
  res.addTrailers(trailers);
  res.end();
});

secure.listen(0, "127.0.0.1", () => {
  plain.listen(0, "127.0.0.1", () => {
    console.log(`tlsport ${secure.address().port}`);
    console.log(`port ${plain.address().port}`);
  });
});
