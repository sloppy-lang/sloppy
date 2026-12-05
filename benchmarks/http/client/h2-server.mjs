// A server over TLS with both HTTP/2 and HTTP/1.1, for `h2.sh`: `node h2-server.mjs KEY CERT`. It prints `port N`, and answers anything with the same few bytes.
import { createSecureServer } from 'node:http2';
import { readFileSync } from 'node:fs';

const body = 'Hello, World!';
const server = createSecureServer({ key: readFileSync(process.argv[2]), cert: readFileSync(process.argv[3]), allowHTTP1: true });
server.on('request', (_, res) => {
  res.writeHead(200, { 'content-type': 'text/plain', 'content-length': body.length });
  res.end(body);
});
server.listen(0, '127.0.0.1', () => console.log(`port ${server.address().port}`));
