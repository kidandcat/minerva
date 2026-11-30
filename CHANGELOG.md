# Changelog

All notable changes to Minerva. Versions follow [Semantic Versioning](https://semver.org); dates are
UTC. The full history is in the git log.

## [Unreleased]

### Changed

- The worker cards at the right of the orb get denser the same way: full cards while they fit, then
  two-line cards (title, status icon and time, then the project and the latest note on one line), then
  one-line rows, so 16–27 workers fit instead of 4. A running worker's card always keeps its two lines.
- The mouse cursor hides after resting 3 seconds over Minerva's full view and comes back as soon as
  it moves. Clicks, the orb and other apps are not affected.
- The orb no longer draws three fixed rings (the gyroscope orbits with comets) around the shell: they
  looked like background workers that did not exist. Only real workers get a ring now.

- The project cards at the left of the orb get denser when there are many: full cards while they fit,
  then two-line cards (name, status and time, one line of what is going on), then one-line rows, so
  10–25 projects fit instead of 6. A running worker's card always keeps its two lines.
- Idle compaction runs after 4 quiet minutes instead of 5, so `/compact` reads the conversation while
  Anthropic's 5-minute prompt cache is still warm instead of paying a full cold read. When something is
  still going on it retries every 5 s until 15 s before the cache expires, then waits for new activity.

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

[Unreleased]: https://github.com/kidandcat/minerva/compare/v1.1.0...HEAD
[1.1.0]: https://github.com/kidandcat/minerva/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/kidandcat/minerva/releases/tag/v1.0.0
