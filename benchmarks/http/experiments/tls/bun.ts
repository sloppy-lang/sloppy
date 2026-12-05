// A one-off: /plaintext on Bun.serve, plain on 18092 and TLS on 18093, in one process. BoringSSL through uWebSockets, which is the kind of TLS a native server would have.
const text = { "Content-Type": "text/plain; charset=utf-8" };
const routes = { "/plaintext": () => new Response("Hello, World!", { headers: text }) };
Bun.serve({ hostname: "127.0.0.1", port: 18092, routes, fetch: () => new Response("Not Found\n", { status: 404 }) });
Bun.serve({
  hostname: "127.0.0.1",
  port: 18093,
  tls: { cert: Bun.file("cert.pem"), key: Bun.file("key.pem") },
  routes,
  fetch: () => new Response("Not Found\n", { status: 404 }),
});
