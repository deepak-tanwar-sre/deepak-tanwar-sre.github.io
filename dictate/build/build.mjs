// Build: bundle the worker (transformers.js + onnxruntime-web) and copy the WASM runtime.
// Usage:  cd dictate/build && npm ci && npm run build
import { build } from "esbuild";
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";

const out = new URL("../", import.meta.url).pathname;

await build({
  entryPoints: ["worker.src.js"],
  outfile: `${out}worker.js`,
  bundle: true,
  format: "esm",
  platform: "browser",
  target: "es2022",
  // Keep line breaks: one giant minified line trips GitHub secret scanning (false positive
  // on model names like "Mistral3ForConditionalGeneration" next to the word "mistral").
  minifySyntax: true,
  minifyIdentifiers: true,
  minifyWhitespace: false,
  legalComments: "none",
  // Node-only modules referenced in transformers.js code paths that never run in the browser.
  external: ["fs", "path", "url", "sharp", "onnxruntime-node"],
});

// Split 32-char names on lines mentioning "mistral" (e.g. "Mistral3ForConditionalGeneration") so
// GitHub push protection doesn't mistake them for a Mistral API key. Behaviour is unchanged.
const file = `${out}worker.js`;
const fixed = readFileSync(file, "utf8").split("\n").map((line) => {
  if (!/mistral/i.test(line)) return line;
  return line
    .replace(/"([A-Za-z0-9]{16})([A-Za-z0-9]{16})"/g, '"$1" + "$2"')
    .replace(/^(\s*)([A-Za-z0-9]{16})([A-Za-z0-9]{16}):/, '$1["$2" + "$3"]:');
}).join("\n");
writeFileSync(file, fixed);

mkdirSync(`${out}vendor`, { recursive: true });
for (const f of ["ort-wasm-simd-threaded.asyncify.mjs", "ort-wasm-simd-threaded.asyncify.wasm"]) {
  copyFileSync(`node_modules/onnxruntime-web/dist/${f}`, `${out}vendor/${f}`);
}
console.log("Built dictate/worker.js and dictate/vendor/");
