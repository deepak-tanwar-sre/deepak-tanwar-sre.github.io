# Dictate — free, offline speech-to-text (Wispr Flow-style) for iPhone, Android, Mac, Windows

A Progressive Web App (PWA) that runs OpenAI's **Whisper** model *on your own device*, in the
same way [Handy](https://github.com/cjpais/handy) does on desktop. It's free, private and works
offline once the model is downloaded. Nothing is sent to a server.

Live: https://deepak-tanwar-sre.github.io/dictate/

## Install on iPhone
1. Open the link above in **Safari** → tap **Share** → **Add to Home Screen**.
2. Open **Dictate** from the home screen → **Download model** (on Wi-Fi, one time).
3. Tap the mic, speak, tap again. The text is copied automatically, so paste it in any app.

**Wispr-style shortcut:** Shortcuts app → new shortcut → *Open URLs* →
`https://deepak-tanwar-sre.github.io/dictate/?auto=1`. Then Settings → Accessibility → Touch →
**Back Tap** → Double Tap → choose that shortcut. Double-tap the back of the phone to start dictating.

## How it works
| Piece | File | Job |
|---|---|---|
| UI | `index.html`, `style.css`, `app.js` | Mic recording (MediaRecorder), resample to 16 kHz mono, clipboard, history |
| Engine | `worker.js` (built from `build/worker.src.js`) | transformers.js + ONNX Runtime run Whisper in a Web Worker |
| Runtime | `vendor/*.wasm` | Self-hosted ONNX Runtime WebAssembly (no third-party CDN) |
| Offline + speed | `sw.js` | Caches the app; adds COOP/COEP headers so multi-threaded WASM can run |

Models (from the Hugging Face Hub, cached in the browser after the first download):
Tiny/Base English, Tiny/Base/Small multilingual (Hindi, Punjabi, Urdu…).

## Rebuild the engine
```bash
cd dictate/build && npm ci && npm run build
```
Bump `VERSION` in `sw.js` when you change files, so phones pick up the update.

## Limits (iOS rules, not bugs)
- iOS doesn't let any app listen for a global hotkey or use the mic inside a keyboard, so the flow is
  *dictate → auto-copy → paste*. Wispr Flow uses the same app-switch trick.
- First load needs internet. After that it's fully offline.
