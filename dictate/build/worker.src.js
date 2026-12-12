// Speech-to-text worker: runs Whisper fully on-device (WebAssembly / WebGPU).
// Bundled by build.mjs into ../worker.js. Runs off the main thread so the UI stays smooth.
import { pipeline, env } from "@huggingface/transformers";

// Models are fetched once from the Hugging Face Hub, then served from the browser cache (offline).
env.allowLocalModels = false;
env.useBrowserCache = true;

// Self-host the ONNX Runtime WebAssembly binary instead of pulling it from a CDN.
env.backends.onnx.wasm.wasmPaths = {
  mjs: new URL("./vendor/ort-wasm-simd-threaded.asyncify.mjs", import.meta.url).href,
  wasm: new URL("./vendor/ort-wasm-simd-threaded.asyncify.wasm", import.meta.url).href,
};
// Multi-threading needs cross-origin isolation (enabled by sw.js); fall back to 1 thread otherwise.
env.backends.onnx.wasm.numThreads = self.crossOriginIsolated
  ? Math.min(4, navigator.hardwareConcurrency || 2)
  : 1;

// Per-model precision. The encoder is sensitive to quantization, so keep it fp32 on small models.
const DTYPES = {
  "onnx-community/whisper-tiny.en": { encoder_model: "fp32", decoder_model_merged: "q8" },
  "onnx-community/whisper-tiny": { encoder_model: "fp32", decoder_model_merged: "q8" },
  "onnx-community/whisper-base.en": { encoder_model: "fp32", decoder_model_merged: "q8" },
  "onnx-community/whisper-base": { encoder_model: "fp32", decoder_model_merged: "q8" },
  "onnx-community/whisper-small": { encoder_model: "q8", decoder_model_merged: "q8" },
};

let current = { key: null, promise: null };

function getPipeline(model, device) {
  const key = `${model}|${device}`;
  if (current.key === key) return current.promise;
  // Free the previous model's memory before loading a new one (important on iPhone).
  if (current.promise) current.promise.then((p) => p.dispose?.()).catch(() => {});
  current = {
    key,
    promise: pipeline("automatic-speech-recognition", model, {
      device,
      dtype: DTYPES[model] ?? "q8",
      progress_callback: (p) => self.postMessage({ type: "progress", data: p }),
    }),
  };
  current.promise.catch(() => (current = { key: null, promise: null }));
  return current.promise;
}

self.onmessage = async ({ data }) => {
  const { id, type, model, device = "wasm", audio, language } = data;
  try {
    if (type === "load") {
      await getPipeline(model, device);
      self.postMessage({ id, type: "ready" });
      return;
    }
    if (type === "transcribe") {
      const asr = await getPipeline(model, device);
      const t0 = performance.now();
      const multilingual = !model.endsWith(".en");
      const out = await asr(audio, {
        // Long recordings are split into 30s windows with overlap.
        chunk_length_s: 30,
        stride_length_s: 5,
        ...(multilingual ? { task: "transcribe", language: language || null } : {}),
      });
      self.postMessage({
        id,
        type: "result",
        text: (out.text || "").trim(),
        ms: Math.round(performance.now() - t0),
      });
    }
  } catch (err) {
    self.postMessage({ id, type: "error", message: String(err?.message || err) });
  }
};
