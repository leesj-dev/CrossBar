import { svelte } from "@sveltejs/vite-plugin-svelte";
import { defineConfig } from "vitest/config";
import { mock } from "./dev/mock.js";

const api = process.env.API ?? "http://127.0.0.1:8080";

export default defineConfig(({ mode }) => ({
  plugins: [svelte(), mode === "mock" ? mock() : undefined],
  resolve: { conditions: ["browser"] },
  server: {
    proxy: {
      "/api": {
        target: api,
        // The server answers only to its own host and origin.
        changeOrigin: true,
        configure(proxy) {
          proxy.on("proxyReq", (request) => {
            // Stands in for Tailscale; script/fake_app.py takes this login for the Mac's user.
            request.setHeader("tailscale-user-login", "dev@localhost");
            if (request.hasHeader("origin")) request.setHeader("origin", new URL(api).origin);
          });
        },
      },
    },
  },
  build: {
    // The fonts go into the style sheet, so text first shows in its own face.
    assetsInlineLimit: (file) => (file.endsWith(".woff2") ? true : undefined),
    rolldownOptions: {
      output: { entryFileNames: "app.js", assetFileNames: "app[extname]" },
    },
  },
  test: {
    environment: "jsdom",
    setupFiles: ["./src/vitest-setup.ts"],
    // Without Node's own localStorage, tests get the one of jsdom.
    execArgv: ["--no-experimental-webstorage"],
  },
}));
