// Dictate: free, private, offline speech-to-text in the browser (Whisper via transformers.js).
// Flow: mic -> MediaRecorder -> decode + resample to 16 kHz mono -> Web Worker (Whisper) -> text.

const $ = (id) => document.getElementById(id);
const els = {
  setup: $("setup"), setupModel: $("setupModel"), downloadBtn: $("downloadBtn"),
  progress: document.querySelector(".progress"), bar: document.querySelector(".bar"),
  progressText: $("progressText"), text: $("text"), status: $("status"), mic: $("micBtn"),
  timer: $("timer"), level: $("level"), history: $("history"), settings: $("settings"),
  model: $("model"), language: $("language"), device: $("device"), autoCopy: $("autoCopy"),
  append: $("append"), coi: $("coi"), diag: $("diag"),
};

const MAX_SECONDS = 300; // keep memory safe on phones
const SAMPLE_RATE = 16000; // Whisper expects 16 kHz mono

// ---------- Settings (persisted in localStorage) ----------
const defaults = {
  model: "onnx-community/whisper-base.en", language: "", device: "wasm",
  autoCopy: true, append: true, coi: true,
};
const settings = { ...defaults, ...JSON.parse(localStorage.getItem("dictate.settings") || "{}") };
const saveSettings = () => localStorage.setItem("dictate.settings", JSON.stringify(settings));
const downloadedKey = () => `dictate.downloaded:${settings.model}`;
const isDownloaded = () => localStorage.getItem(downloadedKey()) === "1";

// ---------- Service worker (offline + multi-thread speed boost) ----------
async function setupServiceWorker() {
  if (!("serviceWorker" in navigator)) return;
  const reg = await navigator.serviceWorker.register("sw.js");
  await navigator.serviceWorker.ready;
  // The first visit isn't controlled by the SW yet, so isolation headers aren't applied. Reload once.
  if (settings.coi && !self.crossOriginIsolated && !sessionStorage.getItem("dictate.reloaded")) {
    sessionStorage.setItem("dictate.reloaded", "1");
    location.reload();
  }
  return reg;
}

function setIsolation(enabled) {
  settings.coi = enabled;
  saveSettings();
  const sw = navigator.serviceWorker?.controller;
  if (!sw) return location.reload();
  navigator.serviceWorker.addEventListener("message", (e) => {
    if (e.data?.type === "coi-set") {
      sessionStorage.removeItem("dictate.reloaded");
      location.reload();
    }
  });
  sw.postMessage({ type: "set-coi", enabled });
}

// ---------- Worker RPC ----------
const worker = new Worker(new URL("./worker.js", import.meta.url), { type: "module" });
const pending = new Map();
let nextId = 1;
const fileProgress = new Map();

worker.onmessage = ({ data }) => {
  if (data.type === "progress") return onProgress(data.data);
  const p = pending.get(data.id);
  if (!p) return;
  pending.delete(data.id);
  data.type === "error" ? p.reject(new Error(data.message)) : p.resolve(data);
};
function call(msg, transfer = []) {
  const id = nextId++;
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject });
    worker.postMessage({ ...msg, id, model: settings.model, device: settings.device }, transfer);
  });
}

function onProgress(p) {
  if (p.status !== "progress" || !p.total) return;
  fileProgress.set(p.file, { loaded: p.loaded, total: p.total });
  let loaded = 0, total = 0;
  for (const f of fileProgress.values()) { loaded += f.loaded; total += f.total; }
  const pct = Math.min(100, (loaded / total) * 100);
  els.progress.hidden = false;
  els.bar.style.width = `${pct.toFixed(1)}%`;
  els.progressText.textContent = `${(loaded / 1e6).toFixed(0)} / ${(total / 1e6).toFixed(0)} MB`;
}

// ---------- Model loading ----------
let modelReady = false;
let loadingPromise = null;
let loadingFor = "";

function loadModel() {
  const key = `${settings.model}|${settings.device}`;
  if (loadingPromise && loadingFor === key) return loadingPromise;
  loadingFor = key;
  modelReady = false;
  els.mic.disabled = true;
  fileProgress.clear();
  setStatus(isDownloaded() ? "Loading model…" : "Downloading model…");
  loadingPromise = call({ type: "load" })
    .then(() => {
      localStorage.setItem(`dictate.downloaded:${key.split("|")[0]}`, "1");
      localStorage.removeItem("dictate.coiAuto");
      if (loadingFor !== key) return; // user switched model meanwhile
      modelReady = true;
      els.setup.hidden = true;
      els.mic.disabled = false;
      setStatus("Ready. Tap the mic.");
      navigator.storage?.persist?.(); // ask the browser not to evict the cached model
    })
    .catch((err) => {
      if (loadingFor !== key) return;
      // A network that blocks downloads under cross-origin isolation: turn it off and retry once.
      const netErr = /fetch|network|load failed/i.test(err.message);
      if (netErr && navigator.onLine && self.crossOriginIsolated) {
        localStorage.setItem("dictate.coiAuto", "1");
        setStatus("Retrying without speed boost…");
        return setIsolation(false);
      }
      // Retry without isolation also failed, so isolation wasn't the cause: restore speed boost.
      if (localStorage.getItem("dictate.coiAuto")) {
        localStorage.removeItem("dictate.coiAuto");
        settings.coi = els.coi.checked = true;
        saveSettings();
        navigator.serviceWorker?.controller?.postMessage({ type: "set-coi", enabled: true });
      }
      if (netErr) err.message = "No internet. Connect once to download the model.";
      setStatus(`Model failed to load: ${err.message}`);
      els.downloadBtn.disabled = false;
      els.setup.hidden = false;
    });
  const mine = loadingPromise;
  mine.finally(() => { if (loadingPromise === mine) loadingPromise = null; });
  return mine;
}

function showSetupIfNeeded() {
  const label = els.model.querySelector(`option[value="${settings.model}"]`)?.textContent || settings.model;
  els.setupModel.textContent = `Model: ${label}. Use Wi-Fi for the first download.`;
  const retrying = localStorage.getItem("dictate.coiAuto"); // auto-retry after isolation fallback
  if (isDownloaded() || retrying) {
    els.setup.hidden = !retrying;
    loadModel();
  } else {
    els.setup.hidden = false;
    els.mic.disabled = true;
    setStatus("Download the model to begin.");
  }
}

// ---------- Recording ----------
let audioCtx, stream, recorder, chunks = [], startedAt = 0, tick, raf, analyser, copyDeferred;

function ensureAudioContext() {
  audioCtx ??= new (window.AudioContext || window.webkitAudioContext)();
  if (audioCtx.state === "suspended") audioCtx.resume().catch(() => {});
  return audioCtx;
}

async function startRecording() {
  ensureAudioContext();
  try {
    stream = await navigator.mediaDevices.getUserMedia({
      audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true },
    });
  } catch (err) {
    setStatus("Microphone blocked. Allow mic access in Settings → Safari → Microphone.");
    return;
  }
  chunks = [];
  recorder = new MediaRecorder(stream);
  recorder.ondataavailable = (e) => e.data.size && chunks.push(e.data);
  recorder.onstop = onRecordingStopped;
  recorder.start(250);
  startedAt = Date.now();
  els.mic.classList.add("recording");
  els.mic.setAttribute("aria-label", "Stop dictation");
  setStatus("Listening… tap again to finish.");
  tick = setInterval(() => {
    const s = Math.floor((Date.now() - startedAt) / 1000);
    els.timer.textContent = `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
    if (s >= MAX_SECONDS) stopRecording();
  }, 250);
  drawLevel();
}

function stopRecording() {
  if (!recorder || recorder.state === "inactive") return;
  // iOS only allows clipboard writes inside a tap. Start the write NOW with a promise
  // that resolves later with the transcript (ClipboardItem accepts promises).
  if (settings.autoCopy && window.ClipboardItem && navigator.clipboard?.write) {
    let resolve, reject;
    const p = new Promise((res, rej) => { resolve = res; reject = rej; });
    copyDeferred = { resolve, reject };
    navigator.clipboard
      .write([new ClipboardItem({ "text/plain": p })])
      .then(() => (copyDeferred.copied = true))
      .catch(() => {});
    p.catch(() => {});
  }
  recorder.stop();
  stream.getTracks().forEach((t) => t.stop()); // releases the mic (orange dot goes away)
  clearInterval(tick);
  cancelAnimationFrame(raf);
  analyser = null;
  els.level.getContext("2d").clearRect(0, 0, 240, 240);
  els.timer.textContent = "";
  els.mic.classList.remove("recording");
  els.mic.setAttribute("aria-label", "Start dictation");
}

async function onRecordingStopped() {
  const blob = new Blob(chunks, { type: recorder.mimeType });
  els.mic.classList.add("busy");
  els.mic.disabled = true;
  setStatus("Transcribing on device…");
  try {
    const audio = await toMono16k(await blob.arrayBuffer());
    if (audio.length < SAMPLE_RATE * 0.3 || rms(audio) < 0.002) {
      throw new Error("Didn't hear anything. Try again a bit closer to the mic.");
    }
    if (loadingPromise) await loadingPromise;
    const { text, ms } = await call({ type: "transcribe", audio, language: settings.language }, [audio.buffer]);
    const clean = cleanText(text);
    if (!clean) throw new Error("No speech detected.");
    insertText(clean);
    addHistory(clean);
    copyDeferred?.resolve(new Blob([clean], { type: "text/plain" }));
    setTimeout(() => {
      const copied = copyDeferred?.copied;
      copyDeferred = null;
      setStatus(`Done in ${(ms / 1000).toFixed(1)}s${copied ? " · copied ✓ (paste anywhere)" : ""}`);
    }, 150);
  } catch (err) {
    copyDeferred?.reject(err);
    copyDeferred = null;
    setStatus(err.message);
  } finally {
    els.mic.classList.remove("busy");
    els.mic.disabled = !modelReady;
  }
}

// Decode whatever the browser recorded (mp4/aac on iPhone, webm/opus elsewhere) and resample.
async function toMono16k(arrayBuffer) {
  const decoded = await ensureAudioContext().decodeAudioData(arrayBuffer);
  const length = Math.ceil(decoded.duration * SAMPLE_RATE);
  const offline = new OfflineAudioContext(1, length, SAMPLE_RATE); // 1 channel = auto down-mix
  const src = offline.createBufferSource();
  src.buffer = decoded;
  src.connect(offline.destination);
  src.start();
  const rendered = await offline.startRendering();
  return new Float32Array(rendered.getChannelData(0));
}

function rms(a) {
  let s = 0;
  for (let i = 0; i < a.length; i++) s += a[i] * a[i];
  return Math.sqrt(s / a.length);
}

// Whisper sometimes emits tags like [BLANK_AUDIO] or (music) on silence.
function cleanText(t) {
  return t.replace(/\[(BLANK_AUDIO|MUSIC|NOISE|SILENCE)\]|\((music|silence|noise)\)/gi, "")
    .replace(/\s+/g, " ").trim();
}

function insertText(t) {
  const ta = els.text;
  if (!settings.append || !ta.value.trim()) ta.value = t;
  else ta.value = `${ta.value.replace(/\s+$/, "")} ${t}`;
  ta.scrollTop = ta.scrollHeight;
}

// Animated ring that follows your voice level.
function drawLevel() {
  if (!audioCtx || !stream) return;
  analyser = audioCtx.createAnalyser();
  analyser.fftSize = 512;
  audioCtx.createMediaStreamSource(stream).connect(analyser);
  const buf = new Uint8Array(analyser.fftSize);
  const ctx = els.level.getContext("2d");
  const frame = () => {
    if (!analyser) return;
    analyser.getByteTimeDomainData(buf);
    let peak = 0;
    for (const v of buf) peak = Math.max(peak, Math.abs(v - 128));
    const r = 62 + Math.min(52, peak * 1.2);
    ctx.clearRect(0, 0, 240, 240);
    ctx.beginPath();
    ctx.arc(120, 120, r, 0, Math.PI * 2);
    ctx.fillStyle = "rgba(255,77,94,0.22)";
    ctx.fill();
    raf = requestAnimationFrame(frame);
  };
  frame();
}

// ---------- History ----------
const history = JSON.parse(localStorage.getItem("dictate.history") || "[]");
function addHistory(text) {
  history.unshift({ text, at: Date.now() });
  history.length = Math.min(history.length, 50);
  localStorage.setItem("dictate.history", JSON.stringify(history));
  renderHistory();
}
function renderHistory() {
  els.history.replaceChildren(
    ...history.map((h) => {
      const li = document.createElement("li");
      const time = document.createElement("time");
      time.textContent = new Date(h.at).toLocaleString();
      li.append(time, document.createTextNode(h.text));
      li.onclick = () => copy(h.text);
      return li;
    })
  );
  if (!history.length) els.history.innerHTML = '<li class="muted small">Nothing yet.</li>';
}

// ---------- Helpers ----------
function setStatus(s) { els.status.textContent = s; }

async function copy(text) {
  try {
    await navigator.clipboard.writeText(text);
    setStatus("Copied ✓");
  } catch {
    els.text.focus();
    els.text.select();
    setStatus("Select the text and tap Copy.");
  }
}

// ---------- Wire up UI ----------
els.mic.onclick = () => (recorder?.state === "recording" ? stopRecording() : startRecording());
els.downloadBtn.onclick = () => { els.downloadBtn.disabled = true; loadModel(); };
$("copyBtn").onclick = () => els.text.value && copy(els.text.value);
$("clearBtn").onclick = () => { els.text.value = ""; setStatus(""); };
$("shareBtn").onclick = async () => {
  if (!els.text.value) return;
  if (navigator.share) navigator.share({ text: els.text.value }).catch(() => {});
  else copy(els.text.value);
};
$("settingsBtn").onclick = () => {
  els.diag.textContent = [
    `Speed boost: ${self.crossOriginIsolated ? "active" : "off"}`,
    `CPU threads: ${self.crossOriginIsolated ? Math.min(4, navigator.hardwareConcurrency || 2) : 1}`,
    `GPU available: ${"gpu" in navigator ? "yes" : "no"}`,
  ].join(" · ");
  els.settings.showModal();
};
$("clearHistoryBtn").onclick = () => { history.length = 0; localStorage.removeItem("dictate.history"); renderHistory(); };

for (const key of ["model", "language", "device"]) {
  els[key].value = settings[key];
  els[key].onchange = () => {
    settings[key] = els[key].value;
    saveSettings();
    if (key !== "language") showSetupIfNeeded();
  };
}
for (const key of ["autoCopy", "append"]) {
  els[key].checked = settings[key];
  els[key].onchange = () => { settings[key] = els[key].checked; saveSettings(); };
}
els.coi.checked = settings.coi;
els.coi.onchange = () => setIsolation(els.coi.checked);
if (!("gpu" in navigator)) els.device.querySelector('[value="webgpu"]').disabled = true;
if (settings.device === "webgpu" && !("gpu" in navigator)) { settings.device = "wasm"; els.device.value = "wasm"; }

renderHistory();
setupServiceWorker().catch(() => {});
showSetupIfNeeded();

// Opened from a shortcut such as iPhone Back Tap: ?auto=1 starts listening right away.
if (new URLSearchParams(location.search).has("auto") && isDownloaded()) {
  loadingPromise?.then(() => modelReady && startRecording());
}
