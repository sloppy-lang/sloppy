import { defineConfig } from "vite";
import solid from "@solidjs/vite-plugin";

export default defineConfig({
  plugins: [solid()],
  server: { proxy: { "/api": "http://127.0.0.1:8000" } }, // for `npm run dev`, next to the server
});
