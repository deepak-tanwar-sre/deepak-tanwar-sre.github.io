# Dictate for iPhone: free Wispr Flow-style voice typing in any app (WhatsApp, Notes, Mail…)

Speak, and the text appears in whatever app you're typing in. Whisper runs **on your iPhone**
(via [WhisperKit](https://github.com/argmaxinc/WhisperKit) on the Neural Engine), so it's free,
private, and works offline after the first model download. Same idea as
[Handy](https://github.com/cjpais/handy) on desktop.

## Install (on your Mac, ~10 minutes)
**Needs:** a Mac with **Xcode** (free, App Store), your iPhone + cable, and an Apple ID.

```bash
git clone -b claude/confident-gates-4m1tj8 https://github.com/deepak-tanwar-sre/deepak-tanwar-sre.github.io.git
cd deepak-tanwar-sre.github.io/dictate-ios
./setup.sh            # installs XcodeGen, generates Dictate.xcodeproj, opens Xcode
```
In Xcode:
1. **Xcode → Settings → Accounts → +** and sign in with your Apple ID (skip if done).
2. Click **Dictate** (blue icon, left) → for **both** targets *Dictate* and *DictateKeyboard*:
   **Signing & Capabilities → Team** → pick your name (Personal Team).
3. Plug in the iPhone, unlock it, choose it in the device menu at the top, press **▶︎** (Cmd+R).
   The first build downloads WhisperKit, which takes a few minutes.

On the iPhone, the first time only:
- **Settings → Privacy & Security → Developer Mode → On** (the phone restarts).
- Free Apple ID: **Settings → General → VPN & Device Management →** your Apple ID → **Trust**.
- Open **Dictate** → allow the microphone → wait for **"Ready · works offline"** (model download, use Wi-Fi).
- **Settings → General → Keyboard → Keyboards → Add New Keyboard → Dictate**, then tap it →
  **Allow Full Access** (lets the keyboard talk to the app; audio stays on the phone).

## Use it in WhatsApp
1. Tap a chat box → hold 🌐 → **Dictate**.
2. Tap 🎤. The first time per session, the Dictate app opens and starts listening.
   Tap **◀ WhatsApp** (top-left) to go back.
3. Speak → tap ⏹ on the keyboard → the text is typed into the chat.
4. Next dictations happen without leaving WhatsApp while the session is on (default 15 min idle, configurable).

## How it works
```
 WhatsApp + Dictate keyboard ──GET 127.0.0.1:51789/start──▶ Dictate app (background, mic session)
          ▲                   ──GET /stop (waits)───────▶ Groq Whisper → AI cleanup
          └──────────── reply = transcript ◀──────────────────────────┘   → typed into WhatsApp
```
- iOS **doesn't allow keyboards to use the microphone**, so the keyboard is a remote control for the
  app. Wispr Flow works the same way.
- The app stays alive in the background with an active audio session (orange mic dot) while a session
  is on. Audio is only kept between your start/stop taps.
- Whisper runs on CPU + Neural Engine only, because iOS blocks GPU work from background apps.
- The link is a tiny HTTP server on the phone's loopback address (127.0.0.1) protected by a random
  secret built into both targets. It needs **no App Group**, so a free Apple ID works.

| File | Role |
|---|---|
| `App/DictationEngine.swift` | Model loading, session, record → transcribe → hand-off |
| `App/AudioRecorder.swift` | AVAudioEngine capture, resample to 16 kHz mono |
| `App/ContentView.swift` | App UI: mic, session toggle, model picker, setup steps, history |
| `Keyboard/KeyboardViewController.swift` | The keyboard: mic remote, globe/space/delete/return |
| `Shared/IPC.swift` | Messages between keyboard and app |
| `project.yml` / `setup.sh` | Project definition (XcodeGen) + one-command setup |

## Engines
- **Cloud · Groq (free, recommended):** Whisper Large-v3, usually answers in about 1 s, much better
  Hindi than on-device. Key: https://console.groq.com/keys. For Roman Hinglish it converts the Hindi
  text with a fast Gemini *text* request (optional Gemini key).
- **Cloud · Gemini (free tier):** audio processing was ~40 s per clip in testing, so it's slow. best for Hindi/Hinglish, and lets you choose Roman Hinglish output.
  Get a key at https://aistudio.google.com/apikey and paste it in the app (stored in the iOS Keychain).
  Audio is sent to Google. Uses almost no memory, so iOS keeps the app alive in the background.
- **On-device (WhisperKit):** fully offline and private. Fine for English, weak for Hindi.

## Good to know
- **Free Apple ID:** the app stops opening after **7 days**. Plug in and press ▶︎ again to renew it;
  your settings and model stay. A paid developer account ($99/yr) makes it last a year.
- **Models:** *Base English* is the default and a good fit for an iPhone 12. *Small* is more accurate
  but slower. Use *Multilingual* for Hindi and other languages.
- **Build errors?** Copy the red error text from Xcode's Issue navigator and send it to Claude.
