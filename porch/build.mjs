import { name, compatibilityDate, schedule, databaseId } from "./settings.mjs";
// Emit cf's prebuilt format without installing a JS toolchain in the Zig project.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
const root = ".cloudflare/output/v0";
const dir = root + "/workers/default";
mkdirSync(dir + "/bundle", { recursive: true });
writeFileSync(
  root + "/config.json",
  JSON.stringify({ buildContext: { isPreview: false } }),
);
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
const source = readFileSync("worker.mjs", "utf8");
const bundle = source.replace(
  /^import prompt .*?;$/m,
  () => "const prompt = " + readFileSync("prompt.json", "utf8") + ";",
);
if (source === bundle) throw Error("prompt import missing");
// Only expose the default Worker handler. Named exports are for Node tests.
writeFileSync(
  dir + "/bundle/worker.mjs",
  bundle.replace(/^export (?!default )/gm, ""),
);
