import { copyFile, mkdir } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { build } from "esbuild";

const { values } = parseArgs({
  options: { outDir: { type: "string", default: "dist/native-embeds" } },
});
const source = fileURLToPath(new URL(".", import.meta.url));
const outdir = resolve(values.outDir);
const tools = ["graph", "terminal", "topology"];

// Each page loads one classic script from the app's custom URL scheme. No
// module loader, dev server, shared chunks or runtime asset lookup is needed.
await mkdir(outdir, { recursive: true });
await build({
  absWorkingDir: source,
  entryPoints: tools.map((name) => name === "topology" ? "./topology.tsx" : `./${name}.ts`),
  outdir,
  bundle: true,
  format: "iife",
  target: "safari26",
  minify: true,
  legalComments: "eof",
  logLevel: "info",
});
await Promise.all(tools.map((name) => copyFile(resolve(source, name + ".html"), resolve(outdir, name + ".html"))));
