// The trailers of a response over HTTP/2, for tests/h2/test.sh: `node trailers_of.mjs URL [CA]` prints each as `< name: value`, as `curl -v` does where it
// shows them, which Ubuntu 24.04's curl 8.5 doesn't. Over TLS the certificate is checked against CA. The body is read and dropped.
import fs from "node:fs";
import http2 from "node:http2";

const [url, caFile] = process.argv.slice(2);
const target = new URL(url);
const session = http2.connect(target.origin, caFile ? { ca: fs.readFileSync(caFile), servername: target.hostname } : {});
session.on("error", (err) => {
  console.error(`${err}`);
  process.exit(1);
});
const stream = session.request({ ":path": target.pathname + target.search });
stream.on("trailers", (trailers) => {
  for (const [name, value] of Object.entries(trailers)) console.log(`< ${name}: ${value}`);
});
stream.on("data", () => {});
stream.on("end", () => session.close());
stream.on("error", (err) => {
  console.error(`${err}`);
  process.exit(1);
});
setTimeout(() => {
  console.error("no end in 20 s");
  process.exit(1);
}, 20000).unref();
