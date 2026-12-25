import { copyFile, mkdir, rm, writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { AstroIntegration } from "astro";
import { defineConfig } from "astro/config";
import { parseBase } from "./src/lib/base.ts";
import { PLACES, relations } from "./src/lib/queries.ts";

/** Put the published Parquet files beside the pages, for the reader's own queries. */
const publishParquet: AstroIntegration = {
  name: "publish-parquet",
  hooks: {
    "astro:config:setup": async ({ command, config }) => {
      if (command !== "build" && command !== "dev") return;
      const data = resolve(fileURLToPath(config.publicDir), "data");
      const names = await relations(PLACES.curated);
      await rm(data, { recursive: true, force: true });
      await mkdir(data, { recursive: true });
      await Promise.all(names.map((n) => copyFile(resolve(PLACES.curated, `${n}.parquet`), resolve(data, `${n}.parquet`))));
      await writeFile(resolve(data, "index.json"), JSON.stringify(names));
    },
  },
};

export default defineConfig({
  site: "https://mrbisonte.github.io",
  // The one place the base path is set. SITE_BASE=flightdeck/next builds the preview.
  base: parseBase(process.env.SITE_BASE),
  integrations: [publishParquet],
  devToolbar: { enabled: false },
});
