import { defineConfig, type Plugin } from "vite";
import solid from "@solidjs/vite-plugin";
import openapiTS, { astToString } from "openapi-typescript";
import { readFile, writeFile } from "node:fs/promises";
import { resolve } from "node:path";

// The server writes its OpenAPI document each time `sloppy run --watch` starts it, and this makes the page's types from it, so they follow the server.
function apiTypes(): Plugin {
  const document = resolve(import.meta.dirname, "openapi.json");
  const types = resolve(import.meta.dirname, "src/api.d.ts");
  const make = async () => {
    const made = astToString(await openapiTS(JSON.parse(await readFile(document, "utf8"))));
    const before = await readFile(types, "utf8").catch(() => "");
    if (made !== before) await writeFile(types, made);
  };
  return {
    name: "api-types",
    configureServer(server) {
      const remake = () => make().catch(error => server.config.logger.error(`api types: ${error}`));
      server.watcher.add(document);
      server.watcher.on("add", path => path === document && remake());
      server.watcher.on("change", path => path === document && remake());
      remake();
    },
  };
}

export default defineConfig({
  plugins: [solid(), apiTypes()],
  // The API and the login are the server's. On the same origin as the page, its cookie and its check of where a request comes from need nothing more.
  server: {
    host: "127.0.0.1",
    port: 5173,
    strictPort: true,
    // Without `changeOrigin`, the server sees the page's own `Host`, which a browser's `Origin` matches.
    proxy: { "/api": { target: "http://127.0.0.1:8000" }, "/auth": { target: "http://127.0.0.1:8000" } },
  },
});
