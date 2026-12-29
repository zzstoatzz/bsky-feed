import { bindings, defineConfig, triggers } from "cf/config";
import * as entrypoint from "./worker.mjs" with { type: "cf-worker" };
import { name, compatibilityDate, schedule } from "./settings.mjs";

export default defineConfig({
  name,
  compatibilityDate,
  workersDev: true,
  entrypoint,
  env: { DB: bindings.d1({ name }), AI: bindings.ai() },
  triggers: [triggers.scheduled({ schedule })],
});
