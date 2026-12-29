import { bindings, defineConfig, triggers } from "cf/config";
import * as entrypoint from "./worker.mjs" with { type: "cf-worker" };
import { name, compatibilityDate, schedule, databaseId } from "./settings.mjs";

export default defineConfig({
  name,
  compatibilityDate,
  workersDev: false,
  previewUrls: false,
  entrypoint,
  env: {
    PUSH_KEY: bindings.secret(),
    DB: bindings.d1({ id: databaseId }),
    AI: bindings.ai(),
  },
  triggers: [triggers.scheduled({ schedule })],
});
