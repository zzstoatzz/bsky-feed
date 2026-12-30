import { bindings, defineConfig } from "cf/config";
import * as entrypoint from "./entry.mjs" with { type: "cf-worker" };
import { name, compatibilityDate } from "./settings.mjs";

export default defineConfig({
  name,
  compatibilityDate,
  workersDev: true,
  previewUrls: false,
  entrypoint,
  env: {
    INFERENCE_TOKEN: bindings.secret(),
    TYPESAFE_API_KEY: bindings.secret(),
  },
});
