# Changelog

All notable changes to Minerva. Versions follow [Semantic Versioning](https://semver.org); dates are
UTC. The full history is in the git log.

## [Unreleased]

### Added

- **Explicit MCP tool annotations on all Minerva tools**: added `McpToolAnnotations` (`app/lib/mcp/tool_annotations.dart`) requiring all four MCP behavioral hints (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`) as explicit booleans, wired through `DisplayToolSpec`, `McpTool`, and `DisplayMcpServer.registerTool` for all 77 unique Minerva MCP tools (78 definitions across display, loader, host, workers, Mac/phone computer use, plus `spike/fake_display_mcp.py`). Verified on live `tools/list` JSON-RPC wire responses and unaffected internal permissions / client configs. Added `app/test/mcp/tool_annotations_test.dart` covering all tools plus functional MCP tests for `show` and `get_state`.
- **Detach >30 s busy conversation turns to background via session forking**: when a foreground turn stays busy past `Assistant.defaultTurnDetachAfter` (30 s) and a new user message arrives (voice, Telegram—including queued messages once the 30 s timer fires—or `[display]`), Minerva keeps the running session alive as a background worker (`Workers.adoptDetachedSession`, capped at `defaultMaxDetachedTurns = 3`, zero new MCP tools) and immediately forks the foreground session onto a pre-warmed `DisplayMcpServer` pair (`--resume --fork-session` on Claude Code, `session/fork` on Antigravity, `thread/fork` on Codex, completed-history clone on oMLX). Preserves origin-channel single delivery, webhook/voice-level restrictions, compaction ordering, foreground display isolation, `remember` deduplication, explicit cancel semantics, and restart recovery (`JobLocks.typeDetachedReport`, never auto-replaying detached turns). Added unit and integration tests (`app/test/app/detached_turns_test.dart` and provider session fork tests).
- **Native `minerva/keychain` for Windows and Linux**: implemented the `minerva/keychain` method channel on Windows using Windows Credential Manager sealed with DPAPI (`app/windows/runner/keychain*`) and on Linux using async `libsecret` / Secret Service (`app/linux/runner/keychain*`), keeping macOS `Keychain.swift` unchanged. `SecretStore.platform` now uses OS-specific display names and falls back to `FileSecrets` when a host explicitly reports `unavailable` (such as headless Linux without `org.freedesktop.secrets`) while still failing closed on locked keyrings. Added Dart unit tests (`app/test/store/secrets_test.dart`) and standalone native CI tests (`keychain_test`) on Linux and Windows.

### Removed

- **Pre-v0 Python display MCP mock (`spike/fake_display_mcp.py` and `spike/e2e.py`)**: removed the throwaway 2-tool (`show`, `get_state`) Python stdio mock server and its recorded-utterance spike harness so external static MCP scanners do not confuse the early prototype mock with Minerva's real embedded Dart MCP server (`app/lib/mcp/display_mcp_server.dart`), while keeping the standalone audio and latency scripts in `spike/`.

### Fixed

- **Worker recovery from refused Antigravity native tools and empty/cancelled turns**: `AntigravitySession` now records denied native tool calls, clears pre-tool preamble text on refusal, explicitly instructs the model in `toolsSection` (and `exit_plan_mode` plans) never to call native `edit_file`/`write_file`/`run_command`, and automatically sends up to `maxRefusedToolRetries` (2) continuation prompts redirecting to `mcp_minerva_write_file` / `mcp_minerva_run_command` when `agy acp` cancels the cascade on `reject_once` (failing clearly once retries run out). `Workers` now guards against unrequested cancellations and empty reports across all providers (Claude, Antigravity, Codex, oMLX, Gemini direct), retrying up to `maxIncompleteTurnRetries` (2) times before marking the worker `failed` with the reason, while preserving `routine_no_update`, immediate `stop_worker`, and `message_worker` steering. `OmlxSession` also treats whitespace-only `length`-truncated replies as truncation errors. Added unit and end-to-end tests in `antigravity_session_test.dart` and `worker_turn_recovery_test.dart`.
- **Telegram replies, quotes, albums and queued message batching**: Minerva now parses `reply_to_message`, `quote.text`, and `external_reply` in `Telegram`, prepending a clear `[replying to …]` context block (author, timestamp, attachment label, and head+tail trimmed text) before text, commands, voice-note transcripts, photos, documents, and coalesced `media_group_id` albums. Recovers full multi-chunk bot messages from a bounded sent-message cache or from assistant history in `Store` across restarts, preserves proactive proposal metadata via `telegram_message_id`, wraps third-party/forwarded/`external_reply` content in `Untrusted.quote`, coalesces queued Telegram messages in order while releasing all `JobLocks.typeTelegramMessage` locks, strips reply blocks in `Assistant.detachedTurnTitle`, and instructs the brain in `system_prompt.dart` to honor quoted replies and ask when unquoted replies are ambiguous. Added unit and integration tests in `telegram_test.dart`, `detached_turns_test.dart`, and `system_prompt_test.dart`.

## [1.7.0] - 2026-12-22

### Added

- **Local contacts directory, deferred `contact` MCP tool, and Android `phone_contacts` lookup**:
  added the SQLite `contacts` table (DB v16) with accent- and phone-separator-insensitive
  multi-token search, the deferred `contact` tool (`list`, `search`, `add`, `update`, `delete`,
  `phone_search`) integrated with `phone_call`, and on-demand Android `READ_CONTACTS` lookup via
  the `minerva/contacts` channel.
- **Cross-platform desktop foundation (Windows & Linux Phase 1)**: centralized OS-specific
  primitives in `HostPlatform` across core modules, added Flutter `app/windows/` and `app/linux/`
  runners, Windows `icacls` file/directory ACL hardening, OS-aware prompts and tool descriptions,
  portable tests (`stat`/`sips`/PowerShell), Linux and Windows desktop CI jobs with
  `minerva-webhooks` cross-compilation, and the phased native plan in
  `docs/cross-platform-plan.md`.
- **Vertical scrolling for opened project views (Mac and phone)**: `DisplayView` now scrolls
  vertically with a pinned header, fixed status bar, and subtle desktop scrollbar when opening
  saved `project_view` cards, while live `show` views keep their fixed single-screen layout.

### Changed

- **Voice calibration and level-0 barge-in protection**: calibrated `SpeakerId` thresholds across 10
  natural voices (`shortForeignScore = 0.30`, `windowForeignScore = 0.28`, `ambiguousMargin = 0.06`,
  and barge-in probe thresholds `bargeInMinSeconds = 0.55`, `bargeInMatchScore = 0.52`,
  `bargeInForeignScore = 0.30`). Added mid-speech `SpeechVoice` probes in `Listener` and deferred
  barge-in verification in `Assistant` so unknown/background (level 0) voices no longer cut Minerva
  off or pause queued speech while she talks, while authorized speakers keep smooth barge-in.
- **Product-focused proactive planner**: refocused `TelegramProactive` prompts and context
  extraction on concrete product milestones, UX/gameplay, and shippable roadmap work
  (`ROADMAP.md`, `PARITY_MATRIX.md`, `PLAN.md`, `TODO.md`, `*_GAPS.md`), prioritizing roadmap and
  next-step sections over changelogs, avoiding low-value maintenance filler, and treating dismissed
  proposals as negative signal.
- **Gemini Live (`gemini-live-1`) as the exclusive phone-call provider**: removed the ElevenLabs
  Conversational AI provider from `phone_call` and the `hardware/minerva-hfp` runner
  (`minerva_call.py`), standardizing outbound and auto-answered incoming calls on Gemini Live.
- **Default behavioral rules and trailing action buttons in prompts**: added 9 default behavioral
  rules with explicit user-instruction/memory precedence to brain and worker prompts (end-to-end
  execution, `project_view` hygiene, visual verification, concise replies, git worktree isolation),
  required a trailing `buttons` node in `project_view` / `show(project: ...)` views, and updated
  `README.md` and `ROADMAP.md`.

### Fixed

- **Android audio kept on the call channel across mute/unmute**: unified `VoiceAudio.kt` audio
  attributes and focus on `USAGE_VOICE_COMMUNICATION` / `STREAM_VOICE_CALL` (with
  `volumeControlStream = STREAM_VOICE_CALL` in `MainActivity` and `AssistActivity`), keeping
  `MODE_IN_COMMUNICATION` in foreground standby when muting the mic (closing `AudioRecord` to turn
  off the mic indicator) while still releasing cleanly on incoming cellular/VoIP calls, focus loss,
  background idle mute, or app close.

## [1.6.0] - 2026-12-18

### Added

- **Bluetooth HFP phone-call bridge, ElevenLabs Conversational AI, and incoming call auto-answer**:
  added the `hardware/minerva-hfp` ESP32/LilyGO T-Display Bluetooth HFP bridge (with ST7789V TFT
  status UI), the hardware-gated `phone_call` background worker tool, and the `minerva-call` runner
  supporting both Gemini Live and ElevenLabs Conversational AI, plus incoming HFP call auto-answer
  with hot-reloaded prompts.
- **Frameless transparent Android assistant overlay with real shader and perimeter glow**: redesigned
  the Android digital assistant overlay (`AssistActivity` / `AssistOverlayScreen`) to float directly
  over any app or the lock screen using Minerva's real Flutter presence shader (`PresenceView`) and
  screen perimeter glow (`MinervaEdgeGlow`), expanding automatically into the full app for display
  views and hiding out of the way during `phone_*` actions.
- **Primary Minerva selector for the Android digital assistant**: persisted a designated `Primary`
  desktop host in `remote.json` with star controls in `RemoteHostsPage` and `RemoteSettingsPage` so
  invoking the Android digital assistant always connects to and exclusively unmutes the preferred
  desktop.
- **Persistent silent Android listening notification and exclusive mobile microphone**: added a
  low-importance silent `FOREGROUND_SERVICE_TYPE_MICROPHONE` notification (`LinkService`) showing
  live listening/wake status with a one-tap Mute action, and replaced automatic multi-Minerva blue
  mode with strict exclusive microphone ownership (at most one unmuted Minerva at a time on mobile).
- **In-app proactive task suggestions with global and per-project lightbulb triggers (Mac and
  phone)**: added centered expandable `ProactiveProposalCard` cards (hover on macOS, tap on mobile)
  with one-tap worker launch and dismiss, a status-bar lightbulb button (`ProactiveTriggerButton`)
  for on-demand suggestions, a discrete per-project lightbulb button on every `ProjectCard`, and a
  zero-token local gate (`pendingProposals`) that pauses automatic rounds while suggestions are
  still pending, keeping proactivity strictly inside the app.
- **Pending interactive `show` views on `ProjectCard` (Mac and phone)**: added SQLite DB v15
  `project_views`, the `project_view` tool for Minerva and background workers, and an optional
  `project` parameter on `show`. Project cards display compact one-line rows (`ProjectViewRow`)
  that open full interactive `show` views with one-tap dismiss on both macOS and mobile.
- **Red cancel-listening button**: added a quick red cancel action on the macOS overlay orb,
  desktop `MainView`, and Android assistant overlay to abort active listening/thinking/speaking or
  foreign-voice wake mode immediately.

### Changed

- **Full worker and project card expansion on mobile**: removed the 3-line truncation cap on
  expanded mobile worker and project cards so full status, progress, and pending views remain
  readable.

### Fixed

- **Android audio yielding on incoming cellular/VoIP calls and mic mute**: updated `VoiceAudio.kt`
  to use `AudioFocusRequest` (`OnAudioFocusChangeListener`) and Android 12+ `OnModeChangedListener`
  to immediately stop `AudioRecord`/`AudioTrack` and release `MODE_IN_COMMUNICATION` back to
  `MODE_NORMAL` on incoming phone or VoIP (WhatsApp/Telegram) calls and whenever the microphone is
  muted, resuming cleanly after the call unless manually muted.

## [1.5.0] - 2026-12-16

### Added

- **Direct Gemini API `computer_use` session, action batching, and `auto_tree`**: added
  `GeminiComputerSession` to talk directly to `generativelanguage.googleapis.com` using
  `gemini.api_key` from the vault (eliminating CLI spawn and MCP HTTP overhead, sending inline JPEG
  screenshots with pruned image history, using a hybrid fast-first flow from `gemini-3.5-flash-lite`
  to `gemini-4-hydrogen` on errors/`zoom`/retries, filtering Mac vs. phone screen tools dynamically,
  and falling back transparently to Antigravity CLI). Added `batch` (Mac) and `phone_batch`
  (Android) for multi-step turns (up to 12 actions) and `tree: true` on action tools to return
  refreshed accessibility trees inline, plus faster chunked background typing in
  `ComputerControl.swift`.
- **Generic and per-project to-do lists with warning-amber badges (Mac and phone)**: added the
  SQLite `todos` table (DB v13), reactive `Todos` service, and the `todo` brain tool (`add`, `done`,
  `delete`, `list`). Project cards display a high-contrast Minerva warning-amber numeric pill when
  open to-dos exist and show interactive checkboxes when expanded; generic open to-dos appear in a
  compact `GenericTodosCard` (hidden when empty), with live bidirectional sync and optimistic
  check-off from the Android remote (`todo_done`).
- **Barge-in awareness of said vs. unsaid TTS text**: `SpeechTracker` tracks scheduled audio
  playback windows across queued sentences, pauses, and held turns so when the user interrupts
  Minerva, the next user turn receives a compact one-shot note of what was already heard versus cut
  off (`[interrupted before speaking; unsaid: …]` / `[interrupted while speaking after "…";
  unsaid: …]`).
- **Auto blue (wake-word) mode when multiple Minervas are unmuted on mobile**: whenever more than
  one connected Minerva is unmuted in `AudioFloor`, every listening Minerva automatically switches
  to blue wake-word mode (`multi_wake {on: true}`)—requiring its name at the start of an utterance
  without modifying the user's saved `wakeMode`—and clears automatically when down to one unmuted
  host or on phone disconnect; solo-mic switching mutes peers first to prevent transient spikes.
- **Richer project cards with separated `stats` and `status`, per-project icons, and single-card
  accordion expansion (Mac and phone)**: DB v11/v12 add per-project icons (`project_status` curated
  catalog) and a separate `stats` field independent of worker `status`. Project cards render Unicode
  emoji, `:icon:` shortcodes, and inline `[color]` markup, permanently keep 2 collapsed lines
  (`stats` when set, else `status`) across densities, and smoothly expand one card at a time on
  hover/tap to show full `status` and open to-dos.

### Changed

- **Voice pre-check before starting TTS and randomized `3–6 s` retry backoff (Mac and phone)**:
  `SpeechHold` and `Assistant` check live incoming voice energy (via `NoiseFloorGate`) and Silero
  VAD right before starting or resuming playback in all modes so Minerva waits instead of starting
  to talk for an instant over someone already speaking. Replaced fixed `4.5 s` retry waits with
  randomized `3–6 s` CSMA/CD backoff across `SpeechHold`, `Assistant`, and `AudioFloor` so multiple
  Minervas in the same room do not retry in lockstep.
- **Stopped speaking automatic activity status fillers via TTS**: removed automatic spoken status
  announcements (`"Pensando…"`, `"Mirando la pantalla…"`, `"Usando el ordenador…"`, `"Buscando en la
  web…"`, etc.) while keeping real replies, orb presence states, and silent visual activity intact.
- **Idle project sorting by latest worker activity (Mac and phone)**: idle project cards now sort by
  their latest worker timestamp (falling back to `project_status.updated` only when no worker has
  run, then by name) so daily metric refreshes do not push inactive projects to the top.

### Fixed

- **Status bar focus retention and Space bar mic-mute priority (macOS)**: wrapped `StatusBar` and
  its desktop action buttons in `ExcludeFocus` so buttons never retain keyboard focus rings after
  clicks or Tab traversal, and registered early key-event handling so Space (outside editable text)
  and `⌘⇧M` always toggle mic mute ahead of the focus tree.

## [1.4.1] - 2026-12-10

### Added

- **Voice picker on macOS status bar and per-host phone settings**: restored selecting Minerva's
  Supertonic 3 voice (`F1`–`F5` / `M1`–`M5`, default `F2`) from the macOS bottom bar next to the
  language picker and per-host in Android settings, applied live and synced across desktop and
  phone so each Minerva in multi-Minerva setups can have a distinct voice.

### Changed

- **Multi-Minerva user-voice priority and `4.5 s` interruption hold**: while one Minerva speaks in
  multi-Minerva mode, `AudioFloor` buffers the last `450 ms` of echo-cancelled mic audio and, on
  sustained user speech or desktop pause/barge-in, pauses the active speaker, flushes the pre-roll
  and live mic to peer Minervas so the target Minerva hears the full phrase from the first word,
  holds interrupted and queued Minervas for at least `4.5 s` after speech ends, and yields
  immediately when an unheld Minerva answers. Raised the mic-muted polite silence wait from `1.8 s`
  to `4.5 s` (normal unmuted wake-word silence stays `0.6 s`) and adjusted Android `VoiceAudio`
  pause tracking so `4.5 s` pauses do not trigger premature `idle`.
- **Per-tile Projects access in multi-Minerva view (Android)**: removed the redundant global
  Projects button from the multi-Minerva bottom bar and made the per-tile Projects button (with an
  active-worker badge when running) always available directly on every Minerva tile.
- **Persistent Android release signing**: Android release APKs are now signed with a persistent
  release keystore in CI (`ANDROID_KEYSTORE_*` secrets) and locally (`android/key.properties` or
  `~/.config/minerva/key.properties`) instead of a throwaway debug key, enabling in-place upgrades
  for future releases (uninstall `v1.4.0` or earlier once before installing `v1.4.1`).

## [1.4.0] - 2026-12-10

### Added

- **Multi-Minerva support on Android**: connect the phone remote to multiple Minerva computers at
  once (`remote.json` v2 with automatic migration from single-host configs). Two or more computers
  render in a split-orb view (2-up / 2×2 / scrollable grid) with per-orb tap-to-mute, solo-mic
  button, per-host settings, combined Limits and Projects pages, a Computers manager (add via QR or
  link, rename, remove), automatic full-screen display focus with one-tap return to all orbs, and
  shared `AudioFloor` FIFO speech/mic arbitration so Minervas never talk over or hear each other.
- **Adaptive ambient noise floor gate before Silero VAD (Mac and phone)**: `NoiseFloorGate`
  continuously tracks ambient room RMS on non-speech frames and gates steady background noise with
  soft hysteresis and word-ending hangover before Silero VAD (whose threshold is raised from `0.5`
  to `0.55`), keeping raw audio intact for pre-roll so steady room noise or macOS AGC boosts no
  longer hold VAD open after speech ends.

### Changed

- **Longer silence wait while mic is muted (`1.8 s`)**: raised the mic-muted polite silence wait
  from `0.6 s` to `1.8 s` before starting to speak or resuming after a pause so Minerva does not
  jump into natural mid-sentence pauses during conversations (normal unmuted wake-word silence
  remains `0.6 s`).

### Fixed

- **Antigravity usage dial tracks Gemini only (Mac and phone)**: scoped third-party model groups
  (`Claude/GPT`) no longer tint the Antigravity usage dial's rings; the dial reflects Gemini usage
  only while hovering or tapping still shows the full breakdown.

## [1.3.1] - 2026-12-09

### Changed

- **Polite voice behavior while mic is muted (Mac and phone)**: while muted (amber orb, output
  still audible), Minerva runs Silero VAD only—without running STT or dispatching commands—so it
  waits for silence before speaking ready replies or notices, and pauses playback if someone starts
  speaking instead of cancelling the turn, resuming automatically after 0.6 s of silence.
- **Individual cards for concurrent project workers (Mac and phone)**: when a project has multiple
  workers running at the same time, each running worker renders on its own card with its own
  elapsed time, model, title, and progress note instead of collapsing behind `+N más`.

### Fixed

- **Flush in-progress speech on mic mute (Mac and phone)**: muting the microphone (space bar,
  `⌘⇧M`, orb click/tap, or menu) now flushes any utterance currently buffered in the VAD instead of
  resetting and discarding it, preserving armed wake-word and barge-in state for that utterance and
  sending nothing on silence.

## [1.3.0] - 2026-12-09

### Added

- **Richer display views and auto-fit**: views that do not fit shrink smoothly (down to 62%) before
  clipping. Added six display node types (`steps`, `checklist`, `callout`, `code`, `chart`, and
  `metric`), sparklines in `stats`, and bulleted/numbered lists in `text`.
- **Direct-to-project webhooks and deterministic filters**: webhooks can route directly to a project
  worker (`project`), filter payloads on host with JSON Pointer rules before waking any LLM
  (0 tokens), and dry-run payloads with the `test` action. Webhook workers run with restricted tools
  and secret-file isolation.
- **Silent routines**: routines support a `check_script` pre-check (skipping the LLM at 0 tokens
  when there is nothing to report) and `routine_no_update` so project routine workers can finish
  quietly without interrupting voice chat.
- **Workers can ask the user**: background workers can pause and ask a question with `ask_user`,
  which the brain passes along and answers through `message_worker`; worker cards indicate when a
  worker is waiting for an answer.
- **Blue-mode fingerprint button (Mac and phone)**: one-tap "It's me" / fingerprint button while in
  automatic wake-word blue mode to confirm the owner via biometrics/PIN and restore owner level 3.

### Changed

- **Orb click toggles mic-only mute**: clicking the central orb, corner orb, or floating overlay orb
  toggles mic-only mute (double-clicking the floating orb opens the full view). Tapping the orb or
  the mic-muted note on the phone now toggles desktop mic mute as well. Mic-muted state uses an
  amber tint; red is reserved for output muted.
- **Floating widgets removed**: showing a view while minimized to the floating orb brings back the
  full window instead of floating widget panels; dropped the `at` parameter from `show`, `html`, and
  `graph`.

### Fixed

- **Telegram stall and interrupted turns**: native macOS audio now recovers from
  `AVAudioEngineConfigurationChange` and adds a Dart playback-idle watchdog so a stopped engine can
  no longer leave `isPlaying` stuck and hold Telegram messages or notices. Interrupted Telegram
  turns now send their partial reply instead of dropping it.
- **Phone mode voice checks**: fixed false blue-orb wake-word activations and spurious fingerprint
  prompts while using phone mode.
- **Display layout**: fixed grid-card badges overlapping titles, natural table column widths and
  markdown rendering in cells, chip/button overflow on phone screens, and equal-height `stats` rows.

## [1.2.0] - 2026-12-04

### Added

- **Graph display node and tool**: `graph` renders layered (dagre), tree, and force-directed
  diagrams with ports, highlights, and animated steps.
- **Dedicated computer-use worker and background input**: computer use runs as its own worker with a
  configurable model, can be delegated to by plain workers, and posts clicks/keys/scrolls to
  background apps without stealing focus.
- **Deferred tool loading**: Claude and Antigravity load core tools upfront and the rest on demand,
  cutting per-turn input tokens significantly.
- **Phone projects and workers page**: view projects and running workers directly from the phone
  remote.
- **Settings and voice**: configurable assistant name, wake-word aliases, and wake mode in Settings;
  language-aware local STT with wake-word hotword boosting; `vault_save` tool; Telegram video,
  video note, and animation support; Home button in the status bar.

### Changed

- **Mic-only mute**: space bar (while the full view is open), `⌘⇧M`, and the menu bar toggle
  mic-only mute while Minerva keeps speaking.
- **Denser project and worker cards**: cards step down from full cards to two-line cards and
  one-line rows as more projects/workers are added (running workers keep two lines).
- **Orb and cursor**: cursor hides after 3 s resting over the full view; fixed gyroscope orbits
  removed from the orb so only running workers draw rings.
- **Idle compaction**: runs after 4 quiet minutes (while Anthropic's 5-minute prompt cache is still
  warm) with retries when busy.
- **Smaller tool images**: screen captures and snapshots sent as ≤1024 px JPEG.

### Fixed

- Fixed main-thread hangs on very large command output with bounded output capture and single-pass
  Aho-Corasick secret scrubbing.
- Fixed Chrome `SIGTRAP` crashes during background computer use, `html` CSP blocking inline styles,
  `vault_request` cast error, usage projection edge cases, and Antigravity image reading.

## [1.1.0] - 2026-11-30

The first release after a full security audit. **Everyone on 1.0.0 should update.** The Android APK is
still signed with a throwaway key: uninstall 1.0.0 from the phone before installing this one, and pair
again.

### Security

- Pairing the phone needs a yes on both screens; the phone's keys live in the Keychain.
- Webhooks check their sender's signature (Standard Webhooks/Svix such as Resend, or GitHub-style
  HMAC), drop replays, and a flood waits in the inbox. A webhook's turn only gets safe tools.
- Third-party text (webhooks, emails, MCP results) reaches the brain quoted, marked as untrusted.
- Secrets outside the vault are scrubbed from tool results, encoded forms too; the file tools keep off
  Minerva's own secret files.
- The embedded MCP server's secret is 128 bits and stays out of `ps` and the log.
- Telegram takes only the owner's private chat; the chat id lives in the vault.
- The data directory, the log and downloads are owner-only, and the log rotates.
- Relay: caps per source address; a full relay evicts a flooder's half-open rooms.
- Speech model downloads are pinned by SHA-256; CI actions are pinned by commit.
- Environment overrides of data, models and the helper work in debug builds only.

### Added

- **Voice levels**: every utterance is checked against the owner's voice and the other voices
  Minerva learns. Other voices get anonymous profiles you name and level by voice ("that voice is Ana,
  level 2"): 0 ignored, 1 talk and web search, 2 a configurable list of tools, 3 everything. A tool
  beyond the speaker's level asks the owner for a fingerprint.
- **Confirming the owner's voice**, always on: when Minerva isn't sure an order is yours it asks for
  the phone's biometrics, Touch ID or a PIN (`dart run tool/voice_pin.dart`), and learns from it. A
  voice gauge on the orb shows how sure it was.
- **Wake word**: while another voice is around (or always), Minerva only answers what starts with
  "Minerva", matched loosely on the transcript; a short beep and a flash of the orb when it hears it.
- **External MCP servers** for every provider (`mcp_add`, `mcp_list`, `mcp_tools`, `mcp_call`,
  `mcp_remove`), with **OAuth sign-in** for HTTP servers (discovery, dynamic registration, PKCE in the
  browser; tokens in the vault, renewed automatically).
- **Phone control** is back: with its accessibility service on, the brain reads and operates the
  phone's apps (`phone_*` tools).
- **Camera**: the brain takes a photo with the Mac's camera or the phone's.
- **Routines**: run history, missed runs (Mac asleep or app closed) handed to the brain to run or skip,
  and routines that belong to a project and start a worker there.
- **Workers**: choose the provider and model per worker; one amber ring per running worker on the orb.
- **Idle compaction**: a long Claude conversation is compacted after a few quiet minutes.
- **Usage dials**: one per provider in the status bar, colored by where the spending is heading.
- Resend inbound email arrives whole (fetched from the Resend API before the brain hears of it).
- Telegram: the brain can send you files and photos.
- Mute by volume: muting the Mac (or volume 0) mutes Minerva.

### Changed

- Smaller settings UI: credentials, webhooks, the voice and the mute key are managed by voice (vault,
  webhook tools); voice fixed to F2.
- Antigravity (Gemini) as the conversation brain works again: tool schemas are valid for Gemini, and
  the tool descriptions fit Antigravity's shared tool budget, so all tools load.
- `tool/install_macos_service.sh` signs ad-hoc by default; `APPLE_TEAM_ID` (or
  `~/.config/minerva/apple_team_id`) or `MINERVA_SIGN_IDENTITY` selects an Apple Development identity.
- The window and the orb: the full view at the left edge, the orb on the right edge; projects and
  workers around the orb on the idle screen.

### Docs

- README: voices and levels, configuration without UI, self-hosting the relay, FAQ.
- New SECURITY.md, CONTRIBUTING.md, issue and pull request templates, CI for analyzer and tests, a
  landing page at <https://kidandcat.github.io/minerva/>.

## [1.0.0] - 2026-11-25

First public release.

- Voice-first macOS assistant with local speech (Silero VAD, Parakeet TDT v3, Supertonic 3) and
  full-duplex, echo-cancelled audio with barge-in.
- Three brain providers on their own subscriptions: Claude Code, Antigravity and Codex, with an ordered
  fallback when one hits its usage limit.
- AI-controlled display (A2UI cards, tables, forms, video, HTML) and the presence orb.
- Computer use: commands, files, screenshots, accessibility tree, mouse and keyboard.
- Android phone remote through an end-to-end-encrypted relay.
- Telegram, webhooks with TLS ending on the Mac, credential vault, memory, skills, workers, routines
  and projects.

[Unreleased]: https://github.com/kidandcat/minerva/compare/v1.7.0...HEAD
[1.7.0]: https://github.com/kidandcat/minerva/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/kidandcat/minerva/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/kidandcat/minerva/compare/v1.4.1...v1.5.0
[1.4.1]: https://github.com/kidandcat/minerva/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/kidandcat/minerva/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/kidandcat/minerva/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/kidandcat/minerva/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/kidandcat/minerva/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/kidandcat/minerva/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/kidandcat/minerva/releases/tag/v1.0.0
