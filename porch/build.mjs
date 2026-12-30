import { name, compatibilityDate, schedule, databaseId } from "./settings.mjs";
// Emit cf's prebuilt format with one bundled ES module.
import { mkdirSync, writeFileSync } from "node:fs";
const root = ".cloudflare/output/v0";
const dir = root + "/workers/default";
mkdirSync(dir + "/bundle", { recursive: true });
writeFileSync(root + "/config.json", JSON.stringify({ buildContext: { isPreview: false } }));
writeFileSync(
  dir + "/worker.config.json",
  JSON.stringify({
    name,
    compatibilityDate,
    workersDev: false,
    previewUrls: false,
    env: {
      PUSH_KEY: { type: "secret" },
      DB: { type: "d1", id: databaseId },
      AI: { type: "ai" },
    },
    triggers: [{ type: "scheduled", schedule }],
    manifest: {
      type: "complete",
      mainModule: "worker.mjs",
      modules: { "worker.mjs": { type: "esm" } },
    },
  }),
);
import { execFileSync } from "node:child_process";
execFileSync(
  "bun",
  [
    "build",
    "entry.mjs",
    "--target=browser",
    "--conditions=workerd",
    "--outfile=" + dir + "/bundle/worker.mjs",
  ],
  { stdio: "inherit" },
);
