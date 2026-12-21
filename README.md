# Minerva

<p align="center"><img src="docs/orb.gif" width="220" alt="Minerva's presence orb"></p>

<p align="center">
  <a href="https://github.com/kidandcat/minerva/actions/workflows/ci.yml"><img src="https://github.com/kidandcat/minerva/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/kidandcat/minerva/releases/latest"><img src="https://img.shields.io/github/v/release/kidandcat/minerva" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT license"></a>
  <a href="https://kidandcat.github.io/minerva/">Website</a>
</p>

A voice-first assistant for macOS. You talk; it answers with a short spoken sentence and shows the
rest on screen. There is no chat window: when nothing is shown, the window is an audio-reactive
"presence" orb.

The brain is a coding agent you already pay for, run headless underneath the app on your own install
and login: **Claude Code** (Claude), **Google Antigravity** (Gemini) or **OpenAI Codex**. Minerva gives it a display,
your Mac's tools and its own long-term memory through an MCP server embedded in the app. You can
connect several of them and set a fallback order: when one hits its usage limit, Minerva carries on
with the next and comes back when the limit resets. Speech recognition and synthesis run locally.

The same Flutter app on Android turns your phone into Minerva's mic, speaker and screen (supporting
one or multiple Minerva computers at once, plus a frameless digital assistant overlay), and lets the
brain use the phone too. Everything is still processed on the Mac.

> Status: under active development by one maintainer. macOS (Apple Silicon tested) and Android today
> (Windows and Linux desktop support planned). UI and voice in English and Spanish. See
> [CHANGELOG.md](CHANGELOG.md) for what changed.

## Quick start

1. **Install a brain.** Minerva runs on an agent CLI you already have a subscription for. Install
   at least one and sign in once in a terminal:
   - Claude Code: `npm i -g @anthropic-ai/claude-code`, then `claude` and `/login`.
   - Codex: `brew install --cask codex` (or `npm i -g @openai/codex`), then `codex login`.
   - Antigravity: install the `agy` CLI from [antigravity.google](https://antigravity.google), then
     run `agy` and sign in with Google.

   The CLI must be on your login shell's `PATH` (check with `which claude`, `which codex` or
   `which agy`).
2. **Install Minerva on the Mac.** Download `Minerva-<version>-macos.zip` from
   [Releases](https://github.com/kidandcat/minerva/releases/latest), unzip it and drag `Minerva.app`
   to Applications. Release builds are not notarized, so the first time remove the quarantine flag:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Minerva.app
   ```

   Open Minerva. It downloads the speech models (about 600 MB) and asks for the **Microphone**. For
   computer use, allow it in System Settings → Privacy & Security → **Accessibility** and
   **Screen Recording**, then reopen it. With an unsigned build, macOS may ask again after each update:
   remove Minerva from those lists and add it back.
3. **Pick the brain.** Click the model in the status bar. In **Conversation**, **Workers** and
   **Computer use** choose the provider and model; under **Fallbacks** add the other providers you
   have, in order. The **Providers** tab shows which ones are ready.
4. **Talk.** Just speak; you can interrupt Minerva while it answers. Your first few phrases (1.5 s or
   longer) enroll your voice: from then on Minerva knows the owner from other voices (see
   [Voices](#voices-wake-word-confirmation-and-levels)). Set a PIN for when it isn't sure (from
   source: `cd app && dart run tool/voice_pin.dart`).
5. **Phone (optional).** Download `Minerva-<version>-android-arm64.apk` from the same release on an
   Android phone (arm64) and install it (allow installing from your browser or file manager). Open it
   and scan the QR code from the phone button on the Mac. For phone control, enable Minerva's
   accessibility service from its settings screen (Phone control). Since v1.4.1, release APKs are
   signed with a persistent release key so newer releases install in place (if upgrading from v1.4.0
   or earlier, uninstall the old APK once first).

**From source** instead: install Flutter (stable) and Xcode, and Go for the webhook helper, then

```sh
git clone https://github.com/kidandcat/minerva && cd minerva/app
flutter pub get
flutter build macos --release   # build/macos/Build/Products/Release/Minerva.app
flutter build apk --release --target-platform android-arm64
```

See [Build and run](#build-and-run) for development, the login service and the relay.

## Features

- **Local speech**: Silero VAD (behind an adaptive ambient noise-floor gate), NVIDIA Parakeet TDT v3
  speech recognition (25 European languages, with language-aware wake-word hotword boosting) and
  Supertonic 3 text-to-speech (31 languages, ten selectable voices `F1`–`F5` / `M1`–`M5`) through
  [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx). No cloud speech. Models are downloaded on first
  run, not bundled.
- **Full duplex, polite mute and barge-in**: echo-cancelled audio (macOS voice processing), live voice
  pre-check before speaking, and said-vs-unsaid barge-in tracking so interrupting Minerva tells the
  brain exactly what you already heard and what was cut off. Clicking the orb, pressing `Space` or
  `⌘⇧M` toggles **mic-only mute** (amber orb: flushes any in-progress utterance and stops taking
  commands while still speaking ready replies politely after silence); muting the Mac (or setting
  volume to 0) silences everything (red orb). A red cancel button aborts active listening, thinking,
  speaking or foreign-voice wake mode immediately.
- **Knows your voice**: a local speaker-ID model learns the owner's voice on the Mac (the profile
  never leaves it). Other people's voices get anonymous profiles you can name and give a **level**
  (what they may ask Minerva to do), and while someone else is talking Minerva switches to blue
  wake-word mode and only answers what starts with its name (configurable name and aliases). A one-tap
  "It's me" fingerprint button restores owner level immediately; when unsure it asks for Touch ID, the
  phone's biometrics or a PIN. See [Voices](#voices-wake-word-confirmation-and-levels).
- **AI-controlled display**: the brain renders structured views (`cards`, `table`, `stats` with
  sparklines, `metric`, `steps`, `checklist`, `callout`, `code`, `chart`, forms, `video`), interactive
  `graph` diagrams (layered dagre, tree, force-directed) and custom `html` pages (games, simulations,
  custom charts) from a fixed themed catalog ([A2UI](https://a2ui.org) via Flutter GenUI) with smooth
  auto-fit scaling. Every item gets a number, so "the second one" works by voice.
- **Saved interactive project views (`project_view`)**: Minerva and background workers can leave
  persistent interactive `show` reports and decision views directly on a project card (`project_view`
  or `show` with `project`). Project cards list pending views as compact one-line rows with one-tap
  dismiss on both macOS and mobile. Opening a saved project view renders it with **vertical scrolling**
  (while live `show` views remain fixed-frame) and ends with concrete action buttons to decide or
  launch the next step.
- **Proactive task suggestions (100 % in-app, Mac and phone)**: Minerva suggests concrete next tasks
  as centered expandable cards (`ProactiveProposalCard`, hover on macOS / tap on mobile) with one-tap
  worker launch and dismiss—entirely inside the app, with no Telegram notifications. Trigger
  suggestions on demand anytime via the status-bar lightbulb button or the discrete per-project
  lightbulb button on any `ProjectCard`; automatic idle rounds pause at 0 tokens while pending
  suggestions remain.
- **Computer use**: dedicated computer-use worker (with its own model/fallback config and optional
  direct Gemini API fast-first session via `gemini.api_key` in the vault, falling back to Antigravity
  CLI), shell commands, files, screenshots, accessibility tree (`tree: true`), background clicks/keys
  without stealing focus, and multi-step action batching (`batch` / `phone_batch`). While working in
  other apps, Minerva shrinks to a floating orb.
- **Phone remote (Android)**: pair via QR code (or link) over an end-to-end encrypted relay; supports
  connecting to **multiple Minerva computers at once** (split-orb view, per-host settings/voice/limits/
  projects, exclusive mobile mic ownership, shared `AudioFloor` arbitration, and a designated
  **Primary** desktop). Includes a **frameless transparent digital assistant overlay** (real Flutter
  presence shader + screen perimeter glow over any app or the lock screen), a persistent silent
  listening notification with one-tap Mute, **automatic audio yielding on incoming cellular/VoIP calls
  and mic mute** (keeping the call audio channel while in the foreground and releasing `MODE_IN_COMMUNICATION` cleanly for phone, WhatsApp and Telegram calls, background-muted idle, or close),
  and full accessibility-based phone control (`phone_ui_tree`, `phone_click`, `phone_type`,
  `phone_batch`, `phone_screen`…).
- **Bidirectional phone calls via Bluetooth HFP + Gemini Live (`hardware/minerva-hfp`)**: optional
  ESP32 / LilyGO T-Display Bluetooth Classic HFP 1.7 USB-UART bridge + `minerva-call` runner powered
  exclusively by **Gemini Live** (`gemini-live-1`, default voice `Achernar`, using `gemini.api_key`
  from the vault). Supports hardware-gated outbound calls (`phone_call` background worker tool),
  automatic incoming-call answering (`--listen` with hot-reloaded prompts), DTMF tones, barge-in and
  automatic transcripts. Without the hardware connected, the tool stays hidden.
- **Telegram**: chat with Minerva by text, voice notes, audio or video through your own bot when you
  can't talk. Voice notes and audio files are transcribed locally by the same speech recognizer.
  Answers in a Telegram turn are written, not spoken.
- **Webhooks**: third parties (GitHub, Stripe, home automation…) can call your Mac at a per-webhook
  secret URL; TLS is terminated on the Mac, not on the relay. Supports direct-to-project routing,
  deterministic 0-token JSON Pointer payload filters before waking any LLM, and isolated webhook
  workers.
- **Memory and continuity**: one continuous conversation across restarts, full searchable history,
  memories, and skills (reusable procedures as `SKILL.md` files).
- **Projects, workers and to-dos**: plain folders with a `README.md`, rich project cards with icons,
  separated `stats` and `status`, accordion expansion (hover on macOS, full expansion on mobile),
  pending `project_view` rows, generic open to-dos, and concurrent background workers (on any provider)
  that can pause to ask the user questions mid-task (`ask_user`) and report back when done.
- **Routines**: one-time, daily or interval prompts (reminders, recurring checks), with optional
  0-token local `check_script` pre-checks and silent `routine_no_update` exits for project routines.
- **Credential vault**: the brain uses secrets through `{{vault:name.field}}` placeholders without ever
  seeing their values; tool results are scrubbed, and `vault_save` can store tokens straight from the
  clipboard or a file.
- **External MCP servers**: add any stdio or HTTP MCP server by voice (`mcp_add`); its tools work with
  every provider (with deferred tool loading on Claude and Antigravity to keep per-turn token usage
  low). HTTP servers that need OAuth sign in through your browser (discovery, dynamic client
  registration, PKCE); tokens live in the vault and renew automatically.
- **Idle compaction**: after a few quiet minutes a long Claude conversation is compacted between turns,
  so the next answer doesn't wait for it.

## Architecture

```
 mic ─▶ VAD ─▶ STT ─▶ ┌──────────── Minerva (Flutter, macOS) ────────────┐
                      │ session manager ◀──▶ claude -p │ agy acp │ codex app-server
 speaker ◀── TTS ◀────│ embedded MCP server (display, Mac, memory,       │
                      │   workers, routines, vault, webhooks, phone,     │
 display ◀────────────│   project views, proactive, HFP phone calls…)    │
                      └───────┬──────────────────────┬───────────────────┘
                              │ E2E-encrypted        │ TLS passthrough
                         relay (Go) ─────────── minerva-webhooks helper
                              │
                       Android app (mic, speaker, display, overlay, phone control)
```

Minerva is both the reader of the brain's output stream and the MCP server that runs its tools, so it
can speak sentences and render views while they are still streaming. All capabilities live in
Minerva's MCP server, which keeps the brain pluggable.

The full design, with measured latencies and the security model, is in
[docs/design.md](docs/design.md).

| Path | What it is |
|---|---|
| `app/` | The Flutter app: macOS desktop and Android remote (`lib/`, native code in `macos/Runner` and `android/`) |
| `hardware/minerva-hfp/` | Optional Bluetooth Classic HFP ESP32 firmware, Kernite host daemon, and Gemini Live real-time phone-call bridge |
| `relay/` | Go relay that pairs desktop and phone, plus the TLS passthrough for webhooks |
| `relay/cmd/minerva-webhooks` | Webhook helper bundled in the macOS app |
| `docs/design.md` | Design document |
| `spike/` | Throwaway latency and audio experiments |

## Requirements

- macOS 12 or later (developed on Apple Silicon), with Xcode.
- [Flutter](https://flutter.dev) (stable, Dart ≥ 3.13).
- At least one brain provider installed and signed in: Claude Code, the Antigravity CLI or the Codex
  CLI (see [Brain providers](#brain-providers)).
- Go ≥ 1.25 to build the relay and the webhook helper (without Go the app still builds, without
  webhooks).
- About 600 MB of disk for the speech models, downloaded on first run.
- For the phone remote: an Android phone and the Android SDK.
- For optional Bluetooth HFP phone calls: an ESP32 Classic board (e.g. LilyGO T-Display), Python 3
  with `google-genai`, and `gemini.api_key` saved in Minerva's vault (see
  [hardware/minerva-hfp/README.md](hardware/minerva-hfp/README.md)).

## Brain providers

Minerva has no API keys of its own for core chat: each provider is the agent's own CLI, on its own
subscription and login. All three get the same tools, prompt, memory and conversation; pick by
preference, plan or model.

| Provider | CLI | Subscription | Install | Sign in | How Minerva runs it |
|---|---|---|---|---|---|
| **Claude** | [Claude Code](https://docs.claude.com/en/docs/claude-code) (`claude`) | Claude Pro / Max | `npm i -g @anthropic-ai/claude-code` (or the native installer) | `claude`, then `/login` | `claude -p` with stream-json |
| **Antigravity** | Antigravity CLI (`agy`) | Google Antigravity | see [antigravity.google](https://antigravity.google) | `agy`, sign in with Google | `agy acp` (Agent Client Protocol) |
| **Codex** | [Codex CLI](https://developers.openai.com/codex/cli) (`codex`) | ChatGPT Plus / Pro / Business | `brew install --cask codex` or `npm i -g @openai/codex` | `codex login`, sign in with ChatGPT | `codex app-server` (JSON-RPC) |

The CLIs must be on the `PATH` of your login shell. Minerva starts them itself; you only sign in once
in a terminal. Each one keeps its conversation across restarts (session resume).

**Choosing a provider and model.** Click the model in the status bar (or open the phone's settings).
The **Conversation**, **Workers** and **Computer use** tabs each have a provider switch, the models
that provider lists (read from the installed CLI, never hard-coded), the effort and, where the model
has it, fast mode. Conversation, workers and computer use can run on different providers.

**Usage.** The start of the status bar has a dial per provider the conversation and the workers run
on: its logo inside two rings, the plan's five hours outside and its week inside, each full with the
whole limit left and emptying as it is spent. The color is the projection (where the spending leads by
the reset at the pace so far), not what is left: green up to 70 % projected, amber at 85 %, redder as
it nears 100 %, full red from 100 % (it runs out before the reset, or already has). A ring also takes
the worst projection of the provider's limits without a ring (a model's own week), so the dial never
looks better than the worst one. Hovering (or tapping) a dial enlarges it into a card with each
limit's percent left, reset, projection and, when it runs out early, around when. Claude's comes from
Claude Code's sign-in (the same usage endpoint as its `/usage`), Codex's from its app server
(`account/rateLimits/read`) and Antigravity's from `agy -p /usage`. They are read every five minutes,
less often after a failed read; a provider that can't be read is hidden.

**Fallbacks.** Minerva can use several subscriptions at once.
Under each tab, **Fallbacks** is an ordered list of provider and model (one per provider). Minerva runs
on the first one that can answer. When a provider reports a usage limit, rate limit or quota error, or
a lost login, Minerva marks it out (until the reset time the CLI gives, or for a while when it gives
none), says so, and resends the message to the next fallback; a worker hands its task over the same
way. It goes back to your preferred choice once the limit is over. The **Providers** tab shows each
provider's status (ready, not installed, limited until when) and what is running on it. Switching
providers mid-conversation keeps Minerva's own history and memory, but the new agent starts a fresh
context and reads back what it needs from the history.

## Build and run

### macOS app

```sh
cd app
flutter pub get
flutter run -d macos            # development
flutter build macos --release   # build/macos/Build/Products/Release/Minerva.app
```

On first start Minerva downloads the speech models and asks for the microphone. Computer use needs the
**Accessibility** and **Screen Recording** permissions (System Settings → Privacy & Security).

To run it as a login service (hidden at login, menu bar item, restarted after a crash):

```sh
tool/install_macos_service.sh             # installs /Applications/Minerva.app and a LaunchAgent
tool/install_macos_service.sh --uninstall # removes the LaunchAgent
```

Without configuration the script signs the app ad-hoc: it works, but macOS asks again for
Accessibility and Screen Recording after every reinstall. With an Apple Development certificate in
your keychain, tell the script your team so the grants survive rebuilds:

```sh
APPLE_TEAM_ID=ABCDE12345 tool/install_macos_service.sh
# or once, also for tool/reinstall_detached.sh (run by launchd, without your shell's variables):
mkdir -p ~/.config/minerva && echo ABCDE12345 > ~/.config/minerva/apple_team_id
```

`MINERVA_SIGN_IDENTITY` picks a specific codesigning identity instead (its team is read from the
certificate). `tool/reinstall_detached.sh` reinstalls from a process detached from Minerva, so the
brain can reinstall the app it runs in (log: `/tmp/minerva-install.log`). The `tool/*_smoke.dart`
scripts are manual checks against the real CLIs (`dart run tool/brain_smoke.dart`, etc.).

### Android app

```sh
cd app
flutter build apk --release --target-platform android-arm64
```

Install the APK, open it and scan the QR code from the desktop's phone button. For phone control,
enable Minerva's accessibility service from its settings screen (Phone control). To use Minerva as
your phone's floating digital assistant over any app or the lock screen, select Minerva under Android
Settings → Apps → Default apps → Digital assistant app (and star your preferred **Primary** desktop
in Minerva's Computers screen if you pair more than one).

Release builds are signed with the debug key unless `android/key.properties`,
`~/.config/minerva/key.properties` (`storeFile`, `storePassword`, `keyAlias`, `keyPassword`;
git-ignored), or the `ANDROID_KEYSTORE_PATH`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and
`ANDROID_KEY_PASSWORD` environment variables point to a release keystore.

### Relay

The phone remote and the webhooks go through a small Go relay. By default the app uses the
maintainer's public relay at `wss://minerva.kidandcat.com`: it is a free, **best-effort service with no
uptime guarantee**, and it can change or go away. It only sees ciphertext (the phone link is end-to-end
encrypted and webhook TLS ends on your Mac), but it does see who is connected, when, and frame sizes,
and webhook host names (`<id>.minerva.kidandcat.com`) appear in public Certificate Transparency logs.
If that matters to you, run your own; it is one static binary. To try it locally:

```sh
cd relay
go test ./...
go run . -addr 0.0.0.0:8094          # add -tap to log every frame as the relay sees it
```

and start a debug build of the desktop with `MINERVA_RELAY=ws://<host>:8094` (release builds take only a
`wss://` relay, behind TLS).

To self-host it for real:

1. A server with a domain, say `relay.example.com`, and a wildcard DNS record `*.relay.example.com`
   pointing to it too (webhook host names are `<id>.relay.example.com`).
2. Caddy in front for `relay.example.com` (`reverse_proxy 127.0.0.1:8094`). For webhooks, Caddy must
   hand `*.relay.example.com` to the relay still encrypted, by SNI: that needs Caddy built with
   [caddy-l4](https://github.com/mholt/caddy-l4). `relay/deploy/Caddyfile.snippet` has the whole
   configuration.
3. Run the relay with `-addr 127.0.0.1:8094 -tls-addr 127.0.0.1:8444 -tunnel-domain relay.example.com`.
   `relay/deploy/` has a systemd unit (`minerva-relay.service`, edit its flags) and
   `deploy/deploy.sh <ssh-host>`, which tests, cross-compiles and installs it.
4. Point the desktop at it with `MINERVA_RELAY=wss://relay.example.com` in the app's environment
   (for the login service, add it to the LaunchAgent's `EnvironmentVariables`).

### Releases

See [CHANGELOG.md](CHANGELOG.md). Pushing a `v*` tag runs [`.github/workflows/release.yml`](.github/workflows/release.yml): it builds
`Minerva.app` (zipped) on a macOS runner and the arm64 APK on Linux, and publishes both on a GitHub
Release, with the version taken from the tag (`git tag v1.2.3 && git push origin v1.2.3`). Running
the workflow by hand only builds them, as workflow artifacts. It needs no secrets: without them the
app is ad-hoc signed and the APK debug-signed. Optional repository secrets:

| Secret | Effect |
|---|---|
| `MACOS_CERTIFICATE`, `MACOS_CERTIFICATE_PASSWORD` | Developer ID Application certificate (base64 `.p12`) to sign the app |
| `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD` | Notarize and staple the signed app (app-specific password) |
| `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD` | Release keystore (base64 `.jks`) for the APK, so updates install over older versions |

### Tests

```sh
cd app && flutter analyze && flutter test
cd relay && go test ./...
```

[CI](.github/workflows/ci.yml) runs the same on every push and pull request.

## Configuration

The settings UI is compact on purpose: the status bar (and the phone's settings screen) lets you pick
the conversation, worker and computer-use providers and models with effort, speed and fallbacks, the
assistant name, wake-word mode and aliases, the language, the TTS voice (`F1`–`F5` / `M1`–`M5`), and
automatic in-app proactive suggestions. Models are whatever your installed agents offer. Everything
else you ask Minerva for by voice:

- **Credentials and webhooks**: "save my GitHub token", "make a webhook for Stripe" (the `vault_*` and
  `webhook_*` tools). Telegram is set up by saving a vault credential named `telegram` with the bot's
  `token` and your Telegram user id as `chat_id` (messages from other chats are ignored). Optional
  direct Gemini API computer use and HFP phone calls read `gemini.api_key` from the vault.
- **MCP servers**: "add the MCP server at https://example.com/mcp" (`mcp_add`, `mcp_list`, `mcp_remove`).
- **Mute**: click the orb, press `Space` or `⌘⇧M` for mic-only mute (amber orb; Minerva stops listening
  but still speaks ready replies after silence). Mute the Mac or turn its volume to 0 for full mute
  (red orb; Minerva stops listening and speaking until the sound comes back). On the phone, its own
  volume or the listening notification's Mute button controls mute, and incoming phone/VoIP calls
  automatically pause Minerva's audio.

A few advanced settings have no UI and are read from the `kv` table of `minerva.db` in the data
directory at launch (quit Minerva first):

```sh
sqlite3 ~/Library/Application\ Support/com.kidandcat.minerva/minerva.db \
  "INSERT OR REPLACE INTO kv VALUES ('wake_timeout', '2')"
```

| Key | Values |
|---|---|
| `wake_mode` | `auto` (default: wake word only while another voice is around), `on` (always), `off` (also in Settings UI) |
| `wake_timeout` | Minutes another voice counts as around (default 1) |
| `idle_compact_percent` | Context use that triggers idle compaction, 0 turns it off (default 50) |
| `idle_compact_minutes` | Quiet minutes before idle compaction (default 4, under the 5-minute prompt cache) |

The data directory is `~/Library/Application Support/com.kidandcat.minerva/` (the bundle id keeps the
original author's prefix so upgrades keep their data and permissions).

## Voices: wake word, confirmation and levels

Speaker identification (3D-Speaker CAM++, local) is always on once your voice is enrolled; the first
five clear phrases enroll it and later ones keep refining it. The profile (`voice_profile.json`) and
the other voices' profiles (`voice_speakers.json`) stay in the data directory and never leave the Mac.

- **Wake word**: with `wake_mode` `auto`, while another voice has been heard recently Minerva only takes
  what starts with its configured name or aliases (default "Minerva", boosted in local STT and matched
  loosely on the transcript) and ignores the rest; the orb turns blue meanwhile. A short beep and a
  flash of the orb tell you it heard its name.
- **Levels**: every voice turn is judged. Other voices get anonymous profiles at **level 0** (ignored).
  Say "that voice is Ana, level 2" and the brain names and levels the last voice heard.
  Level 1 may talk and search the web; level 2 adds a configurable list of tools (by default the
  display, video and reminders); level 3 is everything (the owner, Telegram, the phone app). A tool
  beyond the speaker's level asks the owner for a fingerprint and runs only if they confirm.
- **Confirming it's you**: always on. When you are alone with Minerva and it isn't sure an order is
  in your voice (far from the mic, a cold), it asks for the phone's biometrics if the phone is
  connected, else Touch ID on the Mac, else a PIN pad, and learns your voice from the confirmed
  phrase. The orb's three outer arcs show for a few seconds how sure it was that it was you.
- **PIN**: 4 to 12 digits, kept only as a salted PBKDF2 hash (`voice_pin.json`); five failures lock it
  for five minutes. Set or check it from a source checkout, then restart Minerva:

  ```sh
  cd app && dart run tool/voice_pin.dart          # set a new PIN
  cd app && dart run tool/voice_pin.dart --check  # test a PIN
  ```

  To start the voice profile over, quit Minerva and delete `voice_profile.json`.

Environment variables (the ones that move data, models or the helper are honoured in debug builds only,
so a line added to a shell profile can't redirect a release build):

| Variable | Effect |
|---|---|
| `MINERVA_DATA_DIR` | Debug builds: data directory (default `~/Library/Application Support/com.kidandcat.minerva/`) |
| `MINERVA_MODELS_DIR` | Debug builds: speech models directory (default `~/Library/Application Support/com.kidandcat.minerva/models`) |
| `MINERVA_RELAY` | Relay URL for the phone remote (`wss://` only in release builds) |
| `MINERVA_NO_MIC` | Keep the Mac's microphone off (tests) |
| `MINERVA_NO_WEBHOOKS` | Don't start the webhook helper |
| `MINERVA_NO_TELEGRAM` | Don't poll Telegram |
| `MINERVA_NO_INCOMING_CALLS` | Don't start the incoming HFP phone-call listener |
| `MINERVA_WEBHOOKS_BIN` | Debug builds: path to the `minerva-webhooks` helper |
| `MINERVA_CALL_BIN` | Path to the `minerva-call` HFP runner (default `~/.local/bin/minerva-call`) |
| `MINERVA_HFP_PORT` | Override serial port for the ESP32 HFP bridge |

## Privacy and security

Read this before you run it.

- **Minerva acts without confirmations.** Every tool (shell commands, files, mouse and keyboard,
  phone control) runs at once. Safety rules live in the system prompt: destructive or irreversible
  actions only when the request is unmistakable, otherwise it asks first. Speech recognition can
  mishear. Run it only on a machine and accounts where you accept that.
- **What leaves your Mac**: your transcribed words, tool results and screenshots go to the brain's
  provider (Anthropic through Claude Code, Google through Antigravity, or OpenAI through Codex), and
  to the next one when a fallback takes over. Audio itself stays local (except during optional
  Bluetooth HFP phone calls, which stream live call audio to the Gemini Live API).
- **Local data**: conversation history, memories, skills, projects, project views and the vault live
  in the data directory, protected by file permissions. The vault is encrypted with AES-256-GCM, with
  its key stored in the macOS login Keychain; it keeps secrets out of prompts, history and logs.
- **Phone link**: the pairing key is only shared through the QR code. Messages and audio are encrypted
  end to end (X25519 + ChaCha20-Poly1305 with forward secrecy); the relay sees who is connected, when,
  and frame sizes.
- **Webhooks**: each webhook URL contains its own random key, which is the secret. Their content is
  marked as third-party for the brain.
- **Telegram**: only your own chat is accepted; messages pass through Telegram's servers.

See [docs/design.md](docs/design.md) §3.5, §3.7, §3.9 and §3.10 for the details and the threat model.
To report a vulnerability, see [SECURITY.md](SECURITY.md).

## FAQ

**What does it cost?** Minerva itself is free and MIT-licensed. The brain runs on the subscription you
already have (Claude Pro/Max, ChatGPT Plus/Pro/Business or Google Antigravity); Minerva uses no API keys
for core chat and adds no fees. Speech runs locally, so there is no per-minute cost. Its use counts
against your plan's limits like any other session of that CLI; the status bar shows how fast you are
using them. Optional direct Gemini API computer use and Bluetooth HFP phone calls use your own
`gemini.api_key` if configured.

**What leaves my Mac?** The text of what you say (transcribed locally), the tool results and any
screenshots the brain takes go to the provider you picked. Audio, voice profiles, the PIN hash, your
history, memories and the vault stay on the Mac (optional HFP phone calls stream live call audio to
Gemini Live). The relay (only with the phone remote or webhooks) forwards end-to-end-encrypted frames.
Telegram messages pass through Telegram. Nothing is sent to the Minerva project itself: there is no
telemetry.

**Apple Silicon or Intel?** Developed and tested on Apple Silicon (M1 Pro and later). Release builds
are universal binaries and should run on Intel Macs with macOS 12+, but nobody has tested them there,
and local speech recognition will be noticeably slower. Reports welcome.

**Windows, Linux, iOS?** Not yet. The desktop app is macOS-only today and the phone remote is Android
only; Windows and Linux desktop support is on the roadmap.

**Can I use it with an API key instead of a subscription?** Minerva drives the official CLIs on their
own logins, so whatever billing the CLI is set up with applies (Claude Code with `ANTHROPIC_API_KEY`
bills your API account, for instance).

**Is it safe?** It runs shell commands and controls your Mac without asking (see
[Privacy and security](#privacy-and-security)). Voice levels and confirmation limit what other voices
can do, but run it only where you accept that risk.

## Contributing

Issues and pull requests are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md). Never commit models,
tokens or personal data.

## License

[MIT](LICENSE) © 2026 kidandcat. Speech models are downloaded from their own sources under their own
licenses (Parakeet: CC-BY-4.0; Supertonic 3: code MIT, weights OpenRAIL-M; Silero VAD: MIT;
3D-Speaker CAM++: Apache-2.0).
