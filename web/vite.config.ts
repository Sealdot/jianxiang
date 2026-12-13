import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { defineConfig, type Plugin } from "vite";

function offlineShell(): Plugin {
  return {
    name: "jianxiang-offline-shell",
    apply: "build",
    enforce: "post",
    generateBundle(_options, bundle) {
      const files = Object.keys(bundle).filter(
        file => file === "index.html" || file.startsWith("assets/"),
      ).sort();
      const index = bundle["index.html"];
      if (!index || index.type !== "asset") this.error("Missing offline entry point index.html");
      const worker = readFileSync(new URL("./src/offline-shell.js", import.meta.url), "utf8");
      const version = createHash("sha256").update(JSON.stringify(files))
        .update(index.source).update(worker).digest("hex").slice(0, 16);
      this.emitFile({
        type: "asset",
        fileName: "offline-shell.js",
        source: worker.replace("__JX_PUBLIC_FILES__", JSON.stringify(files))
          .replace("__JX_BUILD_ID__", version),
      });
    },
  };
}

export default defineConfig({
  plugins: [offlineShell()],
  server: {
    host: "127.0.0.1",
    port: 5173,
    strictPort: true,
    proxy: { "/api": "http://127.0.0.1:8765" },
  },
});
