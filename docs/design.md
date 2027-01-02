# Minerva — design (v0)

Status: living document; it describes what is built. Numbers measured on an Apple M1 Pro (16 GB),
macOS 26.6.2. Release history: [CHANGELOG.md](../CHANGELOG.md).

## 1. What it is

A voice-first desktop assistant for macOS, built with Flutter. You talk; it answers with a short
spoken sentence and, when it helps, shows content on screen (cards, tables, forms, video, later 3D).
When nothing is shown, the screen is a living, audio-reactive "presence" animation (JARVIS-style).
There is no chat UI.

The brain is the user's own coding agent (their install, their login, their subscription), running
headless underneath the app: **Claude Code** (§3.1), **Google Antigravity** (§3.1.1) or **OpenAI
Codex** (§3.1.2), with an ordered fallback between them when one hits its usage limit (§3.1.3). The
app gives the agent a set of **display tools** through an MCP server embedded in the app, plus a
system prompt that makes it work visually ("speak little; show when it helps").

A phone app (Android first) acts as a remote for the desktop: mic, speaker and display on the phone,
all processing on the desktop (the agents do not run on phones). See §3.7.

### Principles

- Voice is the primary channel. Every on-screen choice must also be selectable by voice ("la segunda").
- Everything audio runs locally: VAD, STT, TTS, wake word. No cloud speech, no speech-to-speech APIs.
- The model decides what to show; the app owns how it looks (a fixed, themed widget catalog).
- Showing is optional. A voice-only answer is fine; the model shows content only when it adds
  something (structure, choices, media, numbers to compare). Otherwise the presence animation stays.
- Open source. Models are downloaded on first run, not committed or bundled.

## 2. Architecture

```mermaid
flowchart LR
  Mic[Mic 16 kHz PCM] --> VAD[Silero VAD]
  VAD -->|speech segment| STT[Parakeet TDT v3]
  STT -->|text| Brain
  subgraph App[Minerva Flutter app]
    VAD
    STT
    Brain[Session manager]
    Speaker[Sentence splitter + TTS]
    MCP[Embedded MCP server - HTTP on localhost]
    Surface[Display - A2UI surface]
  end
  Brain <-->|stdio: stream-json / ACP / JSON-RPC| CC[claude -p, agy acp or codex app-server]
  CC <-->|tools: show, update, form, video, html, clear, get_state| MCP
  MCP --> Surface
  Surface -->|user actions, state| MCP
  Brain -->|text deltas| Speaker --> Out[Audio out]
  Brain -->|tool_use deltas| Surface
```

Key point: the app is **both** the reader of Claude Code's output stream **and** the MCP server
that executes the display tools. That lets it react before a tool call finishes (see 5.3).

## 3. Components, checked

All versions checked on 2026-11-22 (pub.dev API, GitHub releases, local runs).

### 3.1 Brain: Claude Code headless

Checked locally with Claude Code **2.1.302**.

- Launch once per session and keep it alive:
  `claude -p --input-format stream-json --output-format stream-json --include-partial-messages --verbose
  --append-system-prompt <visual prompt> --mcp-config <minerva.json> --strict-mcp-config`.
- Spawn it with a **clean environment**: drop inherited `CLAUDE_CODE_*` / `CLAUDE_*` variables (for
  example, a parent Claude Code session's effort level and session ids leaked into the live test),
  and set the effort level explicitly.
- User turns go to stdin as `{"type":"user","message":{"role":"user","content":[...]}}`.
- `--include-partial-messages` gives `stream_event` lines with `text_delta` (for TTS) and
  `input_json_delta` (for progressive display rendering).
- **Interrupt (barge-in) works**: write
  `{"type":"control_request","request_id":"…","request":{"subtype":"interrupt"}}` to stdin. Measured:
  `control_response` success in 2–6 ms, the turn ends with `result` subtype `error_during_execution`
  4–14 ms later, and the session stays usable (next turn answered normally). This is not in the public
  headless docs ([docs](https://docs.claude.com/en/docs/claude-code/headless),
  [docs gap issue](https://github.com/anthropics/claude-code/issues/24594)); third-party wrappers use the
  same envelope (e.g. [claude-wrapper duplex.rs](https://docs.rs/claude-wrapper/0.11.0/src/claude_wrapper/duplex.rs.html)).
  We treat it as a de-facto protocol and keep a SIGINT fallback.
- **Settings isolation matters for latency**: loading the user's full settings (hooks, plugins,
  CLAUDE.md, MCP servers) pushed median time-to-first-text from ~1.6 s to ~6 s in our run. Default:
  `--setting-sources ""` plus our own MCP only; opt-in toggle to load the user's settings.
- Permissions: Claude Code's own built-in tools are off except `WebSearch`/`WebFetch` and, for the
  conversation, `ToolSearch` (`--tools WebSearch,WebFetch,ToolSearch`; deferred tools, §3.1.4).
  Everything that touches the Mac is a Minerva tool (see 3.5), which runs at once (no confirmations,
  see the policy in 3.5), so no `--permission-prompt-tool` is needed.
- The brain is **pluggable** (`BrainSession` in `lib/brain/brain_session.dart`): the capabilities live
  in Minerva's MCP server, and each provider's adapter only has to speak MCP plus a streaming text
  protocol. Claude Code is one provider; Google Antigravity (§3.1.1) and OpenAI Codex (§3.1.2) are
  the others, all three at the same level.
- Model: user-selectable in the status bar's model picker, separately for the conversation (default
  `opus`, effort low), the workers (default `opus`, effort medium) and computer use (default
  Antigravity `gemini-4-hydrogen`, effort medium, see 3.5 "Computer use is a worker"): model, effort and speed
  (fast mode, where the model and the account allow it). The list is never hard-coded: every brain start
  asks Claude Code for its models (the `initialize` control request) and Minerva keeps the answer in its
  store. The newest model of each family is listed first (its alias, such as `opus`, so it follows new
  releases), the older ones fold under "Previous models". Effort is fitted to what the chosen model
  supports. Changing the conversation's model restarts Claude Code with `--resume` on the same session,
  at once or when the answer in progress ends; a worker change applies to workers started afterwards.
- **One continuous conversation.** The session id lives in Minerva's store; the first start passes
  `--session-id <uuid>`, later starts `--resume <uuid>` (when Claude Code still has the transcript), so the
  conversation survives restarts. `--autocompact 100k` keeps the context small (faster first voice); the
  full history stays searchable in Minerva's own store (§3.6). Each user message is prefixed with the
  local date and time.
- **Compaction in the quiet times.** Claude Code's own compaction waits for the context to fill and runs
  inside a turn, while the user waits. So after 4 minutes with no activity (no user message, no turn
  running or voice playing, no worker report, routine, webhook or Telegram message waiting) and the
  context over 50% of its window (the model's `contextWindow`, capped at the `--autocompact` size: 100k for
  the conversation), Minerva sends Claude Code `/compact` (`IdleCompaction`, `lib/brain/idle_compaction.dart`).
  The context is the latest main model call's tokens (input, cache reads and writes, output). It is not
  tried again until there is new activity; a message sent meanwhile cancels it (interrupt) and goes right
  after it, so it never delays a turn. Logged in `~/Library/Logs/Minerva.log` (`brain: compacting before
  the prompt cache expires (4 min idle)…`, `brain: conversation compacted (a → b tokens)` or why not).
  Store keys `idle_compact_percent` (0: off) and `idle_compact_minutes` change it. Claude only: Antigravity
  and Codex keep compacting on their own.
  - **Before the prompt cache expires.** `/compact` reads the whole conversation again to summarize it.
    Anthropic's prompt cache keeps it 5 minutes after the last request (`IdleCompaction.promptCacheTtl`),
    so at 4 minutes that read is a cheap cache hit; the old 5-minute wait landed just after the cache
    expired and paid a full cold read of ~50k tokens only to throw them away. If something is still going
    on at 4 minutes, it tries again every 5 s until 4:45 after the last activity (15 s margin), then gives
    up until the next activity rather than compact on a cold cache. An `idle_compact_minutes` of 5 or more
    ignores the cache and keeps the old behaviour (wait the whole time again; logged as `compacting the
    conversation after N min idle`).

### 3.1.1 Brain: Google Antigravity

Checked locally with the Antigravity CLI (`agy`) **1.5.16** on 2026-11-25. It must run on the user's
**Antigravity subscription**, never the Gemini API or Gemini CLI with an API key, so Minerva drives
the user's own `agy`, signed in with their Google account.

- `agy acp` serves the **Agent Client Protocol**: JSON-RPC 2.0 over stdio, one JSON per line. It is
  spawned with the login shell's environment plus `AGY_CLI_DISABLE_AUTO_UPDATE=true`. Auth is `agy`'s
  own (method `oauth-personal`, the same Google login as running `agy` in a terminal); no key is
  stored or passed. `agy -p` (print mode) exists too, but it can't be kept warm, steered or interrupted.
- Start: `initialize` → `session/new {cwd, mcpServers:[{type:"http", name:"minerva", url}],
  _meta.antigravity.systemPrompt.append}` (the answer lists `availableModels`, which become the
  picker's catalog). Later starts use `session/resume` with the stored id (Antigravity keeps the
  conversation, no history replay), falling back to `session/new` when it is gone (-32002).
- Models: ids carry the thinking level (`gemini-4-neon-low` … `-xhigh`); the picker shows each model
  once with its levels as the effort. `session/set_model` switches without restarting. `agy models`
  lists them at Minerva's start, so the picker has them before Antigravity is ever used.
- Turns: `session/prompt` resolves with `stopReason` when the turn ends; text and tool calls stream as
  `session/update` notifications (`agent_message_chunk`, `tool_call` with `rawInput`). MCP tools are
  named `mcp_minerva_<tool>`. A prompt sent mid-turn steers it (the earlier prompt resolves at once).
- Barge-in: the `session/cancel` notification; the prompt resolves with `cancelled` within
  milliseconds. A prompt sent while the cancel is still in flight is refused, so `send` waits for it.
- Permissions: Antigravity's own tools (shell, file edits, browser, subagents) can't be turned off per
  session (`_meta.antigravity.disabledTools` had no effect; `--agent <path>` rejects external files
  outside `.agents/` or `~/.gemini/config/`), so each asks `session/request_permission`: Minerva
  allows its MCP tools and the web (`search_web`, `read_url_content`; workers also the read-only
  file tools: `read_file` in agy 1.5.20, which has no `view_file`/`list_dir`/`grep_search`/`find_by_name`
  any more) once, and refuses the rest with `reject_once`. Because `agy acp` 1.6.7 calls
  `CancelCascadeInvocation` internally upon `reject_once` and resolves `session/prompt` with
  `end_turn` and empty text (aborting any parallel calls in the batch), `AntigravitySession`
  clears pre-tool text on refusal and automatically sends up to `maxRefusedToolRetries` (2)
  continuation prompts explaining that Minerva denied the native tool by design and pointing the
  model to `mcp_minerva_write_file` / `mcp_minerva_run_command`, failing with a clear error if the
  model keeps retrying refused tools. The system prompt append explicitly names the forbidden native
  tools (`edit_file`, `write_file`, `run_command`, etc.) and asks to preserve that rule inside any
  `exit_plan_mode` plan.
- Images: agy never hands an MCP `ImageContent` to the model. It saves it in the conversation's own
  folder (`~/.gemini/antigravity-cli/brain/<session>/.system_generated/steps/<n>/media_0.jpg`) and
  the model sees only `[Resource offloaded to file:///…/media_0.jpg]`. Antigravity's `read_file` on
  that path puts the image in the model's context; agy 1.5.20 runs it without asking permission for
  the conversation's own folder (any other path asks). The brain is allowed `read_file` only there
  (`AntigravitySession._ownFiles`: every path of the call, symbolic links and `..` resolved, inside
  `<conversationsDir>/<sessionId>/`), so Minerva's guards (protected files, voice levels) still hold
  for every other file: to see another image the brain opens it with Minerva's `read_file` first and
  then `read_file`s the offloaded copy. The prompt append tells it so. Before (until 2026-12-01) the
  append said only the web tools were allowed, so the brain never tried and fell back to OCR scripts
  (checked live with agy 1.5.20 and gemini-4-neon-low: it reads the offloaded copy and answers). Minerva's MCP tools are flagged `_meta["antigravity/alwaysLoad"]`: agy's
  own deferral does not work for them (§3.1.4), so the conversation gets the deferred ones through
  `load_tools` / `use_tool` instead.
- Tool schemas: Gemini refuses the whole request, every turn, over a single array without `items`
  anywhere in any tool's schema (`…parameters.properties[append].items: missing field`; it names only
  the first one). `DisplayMcpServer.portableSchema` gives every such array `items: {}` before
  listing a tool, so no tool can break Antigravity again; untyped values (`data: {}`) and
  `additionalProperties` are accepted as they are (checked with agy 1.5.19 on 2026-11-29).
- Tool budget: agy gives the skills, workflows, subagents and MCP tools of a session one shared
  budget of 20,000 tokens (`customization-token-budget`, a server-side flag; user overrides need
  developer mode). Over it, it drops the largest MCP tools first, silently: the model never gets
  them, and `alwaysLoad` does not exempt them. With agy 1.5.20 and the plugins installed on the Mac
  (flutter, gemini-api, chrome-devtools), Minerva's tools fit up to about 31,000 bytes of compact
  JSON (name, description, schema: agy's `~/.gemini/antigravity-cli/mcp/<server>/<tool>.json`);
  at 38,000 it dropped `mcp_add`, `show`, `start_worker` and `html`. The descriptions were cut to
  28,000 bytes, and `test/mcp/tool_budget_test.dart` keeps the brain's and a worker's tools under
  28,000 bytes in all and 1,700 per tool (verified with the real agy on 2026-11-30: all 73 load,
  with about 3,000 bytes to spare). A new tool that breaks the cap needs others made shorter. Since
  §3.1.4 agy's conversation loads only the core tools upfront (11,414 bytes with the
  catalog, capped at 14,000 by the same test); the 28,000 cap
  still holds for Codex, which gets them all (21,781 bytes, 44 tools), for workers
  (5,657 bytes, with `computer_use` and `ask_user`; 4,266 before `vault_save` and `ask_user`) and for the computer-use worker (7,748 bytes, 26 tools, since 2026-12-01 only the screens'
  tools plus commands, files, `vault_list` and `vault_save`; the test checks its exact list and ≤ 10,000 bytes).
- API errors: Antigravity reports a failed model request as the turn's text (`\n⚠ INVALID_ARGUMENT
  (code 400): …`, `⚠ RESOURCE_EXHAUSTED (code 429): …`) and ends the turn with `end_turn`. Such a
  chunk is not spoken: it becomes the turn's error, so the user hears the brain failed and a quota
  moves on to the fallback (§3.1.3).
- `agy` talks stateless MCP (`server/discover`, no session id): the server's `GET -> 400/404` (no SSE
  stream) and `POST -> 400` on `notifications/roots/list_changed` in the log are harmless.
- Each provider keeps its own conversation (`brain_session` for Claude, `brain_session.antigravity`,
  `brain_session.codex`); switching providers stops the answer in progress and goes on with that
  provider's conversation. Workers store `antigravity:<id>` (or `codex:<id>`) and resume on the
  provider they started on.
- Smoke test: `dart run tool/antigravity_smoke.dart` (tool call, interruption, resume in a new process).

### 3.1.2 Brain: OpenAI Codex

Checked locally with the Codex CLI (`codex`) **0.154.0** on 2026-11-25. Like Antigravity, it runs on the
user's **ChatGPT subscription** through their own `codex`, signed in with `codex login` (ChatGPT
account); Minerva never passes an API key.

- `codex app-server` is the protocol Codex's IDE extension and desktop app use
  ([docs](https://developers.openai.com/codex/app-server)): JSON-RPC 2.0 over stdio, one JSON per line,
  kept warm between turns. `codex exec --json` (one process per turn) and `codex mcp-server` (no
  streaming of text deltas, no steering) were the alternatives; app-server is the only one with
  streaming, interruption, steering and thread resume.
- Start: `initialize` (its `userAgent` carries the version) → `initialized` → `account/read` (no account
  while auth is required: "not signed in") → `config/read` → `thread/start` or, with the stored id,
  `thread/resume` (a thread that never had a turn is not saved: "no rollout found", so a new one is
  started). `model/list` gives the picker's catalog (hidden models left out, the default first, reasoning
  efforts as the effort, the `priority` service tier as fast mode); Codex lists them at Minerva's start.
- **Isolation from the user's Codex setup**: process `-c` overrides turn off `notify`, update checks,
  reasoning summaries and the feature flags for plugins, apps, memories, hooks, subagents, goals,
  computer and browser use, image generation and tool suggestions; web search is `live`. The thread
  config disables each of the user's MCP servers by name (Codex has no switch for all of them) and adds
  Minerva's (`minerva`, streamable HTTP, tools approved, 900 s tool timeout). `developerInstructions` is
  Minerva's prompt plus a short section on which tools exist. Limitation: Codex always loads
  `~/.codex/AGENTS.md` (and the project's, which Minerva's work dirs do not have); the tools section says
  Minerva's prompt comes first.
- Permissions: `approvalPolicy: never`, `sandbox: read-only`. The brain has no shell at all
  (`features.shell_tool` and `unified_exec` off), only the web; workers keep Codex's shell inside the
  read-only sandbox to look at files, like the other providers' read-only file tools. Approval requests
  are declined; MCP elicitations are accepted only for Minerva's server.
- Turns: `turn/start` carries the model, `effort` and `serviceTier` each time, so a model change needs no
  restart. Text streams as `item/agentMessage/delta`; tools as `item/started` (`mcpToolCall` with its
  arguments, whole: Codex does not stream them, so a view appears when the call starts rather than
  progressively; `webSearch`, `commandExecution`); `contextCompaction` items show as compacting. The turn
  ends with `turn/completed` (`completed`, `interrupted` or `failed` with `codexErrorInfo`). A
  `turn/start` sent while a turn runs steers it.
- Barge-in: `turn/interrupt {threadId, turnId}`; the turn completes as `interrupted`.
- If the process dies mid-turn it is restarted on the same thread and the message re-sent once.
- Smoke test: `dart run tool/codex_smoke.dart` (models, thread, MCP server ready, a tool call,
  interruption and resume in a new process; without a valid login it checks everything up to the first
  turn and that the expired login is reported as a sign-in limit).

### 3.1.3 Several subscriptions: ordered fallback

Minerva can use all three providers at once, with a fallback list. The conversation, the workers and computer use each have a preferred choice
(provider, model, effort, speed) and an ordered list of **fallbacks**, one per provider (a limit is the
account's, whatever the model), saved as `brain.fallbacks` / `workers.fallbacks` / `computer.fallbacks`
(computer use: `computer.model`, default Antigravity `gemini-4-hydrogen` medium with Claude `sonnet`
medium as its backup; `loadComputerModel`/`loadComputerFallbacks` in `fallback.dart`).

- **Detecting limits** (`lib/brain/fallback.dart`): each adapter reports a failed turn's
  `ProviderLimit` (usage limit, rate limit or quota; or a lost login) in `TurnDone.limit`, from the
  agent's own signal where it has one, else from the error text:
  - Claude Code: the `rate_limit_event` with `status: rejected` and `resetsAt`; errors such as "You've
    hit your limit · resets 3pm", "Claude AI usage limit reached|<epoch>", "Please run /login".
  - Antigravity: `RESOURCE_EXHAUSTED`, "quota", 429, 401.
  - Codex: `codexErrorInfo` `usageLimitExceeded` / `rateLimitExceeded` (reset from the
    `account/rateLimits/updated` window at 100%) or `unauthorized` ("access token could not be
    refreshed").
- **Shared state**: `ProviderLimits` holds, per provider, until when it is out and why, in the store
  (`provider_limits`) so it survives restarts, shared by the conversation and the workers. Without a
  reset time it is left alone 30 minutes (usage) or 10 minutes (sign-in); a reset in the past or more
  than 8 days away counts as unknown.
- **Falling back**: the conversation runs on the first choice of its chain whose provider is installed
  and not out. When a turn fails on a limit, the provider is marked out, Minerva says (or writes, on
  Telegram) "Claude can't answer now. Going on with Codex.", switches its session to the next provider
  and resends the message there. The new session gets a one-time note that the conversation moved and
  that its earlier part is in the history tools: each agent keeps its own context, Minerva's history
  and memory are shared. When no other provider can take over, the error is reported as usual and the
  next message goes to the provider that is back soonest.
- **Going back**: before each message, when nothing is running, Minerva picks the chain's first usable
  choice again, so it returns to the preferred provider once its limit is over. Picking a provider by
  hand clears its sign-in mark (the user just logged in again).
- **Workers**: a worker starts on the first usable choice of the workers' chain; if it ends on a limit,
  it is relaunched on the next provider with its task, any follow-ups and a note to do it from the
  start. Its stored session id switches to the new provider.
- **UI**: the model picker has a **Providers** tab (each provider: ready, checking, not installed or
  signed out, limited until when; what runs on it) and, under the Conversation, Workers and Computer
  tabs, the ordered fallbacks (add, reorder, remove, model per fallback). The phone shows the same from
  the settings the desktop sends (`brain_fallbacks`, `worker_fallbacks`, `computer`,
  `computer_fallbacks`, `active_brain`, `limits`), with a third model tile (Computer) in its settings.

### 3.1.4 Deferred tools

Every tool's schema goes with every model request, so Minerva's tools were a fixed cost on every turn,
voice latency included: 72 tools, 27,946 bytes, about 12,500 tokens on Claude (measured 2026-11-30
with Claude Code 2.1.302 and opus: a one-word turn cost 16,720 input tokens with them and 4,168 with no
MCP tools). Most turns need a few of them, so only a core set loads upfront and the brain loads the
rest when a task needs it (`lib/mcp/tool_catalog.dart`).

- **Core** (`ToolCatalog.core`, 19 tools): the display (`show`, `update`, `clear`, `get_state`,
  `snapshot`, `html`, `minerva_window`), commands and files (`run_command`, `read_file`, `write_file`,
  `list_dir`), memory, history and skills (`remember`, `search_memories`, `search_history`,
  `read_skill`), workers (`start_worker`, `computer_use`, `message_worker`) and `telegram_send_file`.
  The Mac's and the phone's screen tools are no longer the brain's (2026-12-01): they belong to the
  computer-use worker (3.5).
- **Deferred**: everything else (`form`, `video`, `graph`, `set_language`, `camera`, the vault, external MCP
  servers, `forget_memory`, skill and worker admin, `project_status`, routines, webhooks, voices).
  The prompt gets a "More tools" section (`ToolCatalog.promptSection`): one line per tool or family
  with what it is for, how this brain loads one, and that a tool is never "missing" before checking
  the list. A new tool not in the core needs its line (`tool_budget_test.dart` checks both ways).
- **Claude**: native tool search. The conversation runs with `ToolSearch` in `--tools` (workers do
  not: their tools are few), the core tools carry `_meta["anthropic/alwaysLoad"]`, and Claude Code
  lists the others by name only until the model calls `ToolSearch` (`select:mcp__minerva__routine`),
  which loads that schema into the conversation. With tool search Claude Code no longer waits for MCP
  servers before the first turn, so `MCP_CONNECTION_NONBLOCKING=0` keeps the core tools there from the
  start.
- **Antigravity**: agy 1.5.20 documents lazy MCP tools (`call_mcp_tool`, schemas under
  `~/.gemini/antigravity-cli/mcp/<server>/`), but for servers given over ACP it still loads every tool
  into its 20,000-token budget (§3.1.1) and silently drops what does not fit; the dropped ones can't be
  reached with `call_mcp_tool` either (tested with 60 large dummy tools). So Minerva serves agy a
  second endpoint in **loader mode** (`DisplayMcpServer.loader`): the core tools plus `load_tools`
  (`names` → each one's description and schema, one JSON per line) and `use_tool` (`name`, `args`),
  which runs the tool through the same handler, so voice levels, webhook limits and images work as for
  a direct call. `AntigravitySession` reports a `use_tool` call as the tool itself (activity, display
  streaming).
- **Codex**: no deferral (it lists every MCP tool upfront); it gets all of them, under the 28,000 cap.
- **Tool annotations (`lib/mcp/tool_annotations.dart`)**: every tool registered on `DisplayMcpServer` (and `DisplayToolSpec`) carries an explicit `McpToolAnnotations` object with all four MCP behavioral booleans (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`), annotated for each tool's most dangerous action when multi-action. Internal checks (`VoiceLevels`, webhook guard, concurrent `tools/call`) and provider settings (`--allowedTools`, `allow_once`, `default_tools_approval_mode: approve`) do not change behavior based on them; `test/mcp/tool_annotations_test.dart` verifies every listed tool over real `tools/list` responses.
- **Merged tools** (same date): one tool with an `action` instead of a family, which also shortens the
  catalog: `voice` (list, name, level, merge, delete, level_tools), `routine` (create, update, delete,
  log; `list_routines` stays apart as read-only, allowed in webhook turns) and `webhook` (create,
  update, rotate, pause, delete; `webhook_list` likewise). Lists of `voice_level_tools` saved with the
  old names are read as the new ones (`VoiceLevels._renamed`). A level 2 speaker allowed `routine` can
  update, delete and log only routines at their own level or below.
- **Measured** (one-word turn, opus, Claude Code 2.1.302, Minerva's tools only, no Minerva prompt):

  | | Tools upfront | Bytes upfront | Claude input tokens |
  |---|---|---|---|
  | Before (all upfront) | 72 | 27,946 | 16,720 |
  | Merged, all upfront (Codex) | 60 | 25,668 | 15,557 |
  | Claude, deferred | 25 + ToolSearch | 10,807 + 1,710 catalog | 9,810 |
  | Antigravity, loader | 27 | 11,320 + 1,699 catalog | — (agy does not report it) |
  | Computer use as a worker (2026-12-01): all (Codex) | 43 | 21,378 | — |
  | Computer use as a worker: Antigravity, loader | 21 | 9,872 + 1,442 catalog | — |

  Claude's tool cost went from about 12,550 tokens to about 5,650 per request (−55%). A deferred tool
  costs one more model call the first time in a conversation (a reminder: `ToolSearch` then `routine`,
  about 800 more tokens; agy: `load_tools` then `use_tool`); once loaded it stays in the context until
  compaction. Both were checked live: "remind me tomorrow at nine to call mom" found and called
  `routine` on Claude (opus) and on agy (gemini-3.8-flash-low).

### 3.2 Audio: sherpa-onnx

[`sherpa_onnx`](https://pub.dev/packages/sherpa_onnx) **2.0.3** (Dart FFI, macOS supported via
`sherpa_onnx_macos`). Has VAD, offline and streaming ASR, TTS, keyword spotting.

**Breaking fact**: sherpa-onnx **2.0.0 removed espeak-ng and piper-phonemize**
([release notes, PR #4055](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.0)).
Piper and Kokoro now need phonemes supplied by the caller (`GenerationConfig.phonemeCodepoints`),
i.e. we would have to ship espeak-ng (GPL-3.0) ourselves. Supertonic does not need a phonemizer.

| Piece | Choice | Size | License | Measured on M1 Pro (CPU, 4 threads) |
|---|---|---|---|---|
| VAD | Silero VAD v5 | 2 MB | MIT | 0.15–0.3 ms per 32 ms frame |
| STT | NeMo Parakeet TDT 0.6B **v3** int8 (25 EU languages) | 464 MB | CC-BY-4.0 | 165–225 ms per 2.4–3.1 s utterance; `modified_beam_search` + pre-tokenized configurable wake word & alias hotwords (`Listener.hotwordsFor`, `Listener.setHotwords`) |
| STT (`es` specialist) | NeMo FastConformer transducer es int8 | 102 MB | CC-BY-4.0 | 30–70 ms; downloaded on demand when language is `es`, handles short utterances (≤ 2.2 s) and cross-language fallback with the same configurable wake word & alias hotwords |
| STT alt | Kroko streaming zipformer es | 118 MB | see model card | streaming, but cut the last words in our test |
| TTS (default) | **Supertonic 3** int8 (31 languages incl. es) | 122 MB | code MIT, weights OpenRAIL-M | short sentence ~0.4–0.5 s, RTF ~0.17–0.2; no phonemizer |
| TTS alt | Piper es_ES (miro-high, davefx) | 64 MB | per voice (miro: CC0) | short sentence ~75 ms, RTF ~0.04; **needs espeak-ng** |
| TTS alt | Kokoro v1.0 fp32 (ef_dora, em_alex) | 333 MB | Apache-2.0 | RTF ~0.37 (int8 slower: ~0.6); **needs espeak-ng** |
| Wake word | sherpa-onnx KWS | — | — | only English/Chinese models published (Minerva matches the transcript instead, see 5) |
| Speaker ID | 3D-Speaker CAM++ VoxCeleb (192-dim embedding) | 28 MB | Apache-2.0 | ~80 ms per 5 s utterance (1 thread); downloaded only for the "by voice" wake word mode or confirming the owner's voice |

Notes:
- STT tests used macOS `say` (voice Mónica) as input; Parakeet misheard "bisiesto" once in the e2e
  run. Real-voice accuracy still has to be checked with the owner's voice.
- Intelligibility of every TTS candidate was checked by transcribing its output with Parakeet
  (30–33 of 33 words). Naturalness needs a human ear: samples in `spike/voice-samples/`.
- CoreML execution provider was slower than CPU for Kokoro and Supertonic on this Mac.
- Audio I/O: a small native plugin (`AVAudioEngine` with voice processing) does both capture and
  playback, so echo cancellation sees the speaker signal (see 5). Supertonic voice: speaker id 1
  (female; ids 0–4 are female, 5–9 male, measured by pitch).

### 3.3 Display: A2UI via Flutter GenUI

Flutter cannot load arbitrary Dart at runtime, so the display is declarative.

- **Chosen for v0: [`genui`](https://pub.dev/packages/genui) 0.10.4** (Google's GenUI SDK, implements
  the [A2UI v0.9](https://a2ui.org/specification/v0_9/catalogs/basic/catalog.json) protocol). We use only
  its rendering core, not its LLM `Conversation` facade: `SurfaceController.handleMessage(A2uiMessage)`
  applies `createSurface / updateComponents / updateDataModel / deleteSurface`; `Catalog` +
  `CatalogItem` define the widget vocabulary with JSON schemas (which become our MCP tool schemas);
  `DataModel` holds form state; `onSubmit` / `handleUiEvent` give us user actions for `get_state`.
  The basic catalog already has Text, Card, Row/Column/List, Tabs, Modal, TextField, CheckBox,
  ChoicePicker, DateTimeInput, Slider, Image, Video, AudioPlayer.
- Risks: alpha (0.x, breaking renames between 0.9 and 0.10), and `genui` pins `a2ui_core ^0.1.0`
  while `a2ui_core` is already at 0.8.0. Mitigation: keep genui behind one adapter
  (`DisplayController`), pin exact versions.
- A2UI's flat, id-referenced component list is verbose for an LLM to write, and writing tool input
  is the slowest part of a turn (see 4). So we add **high-level catalog items** (`CardList`, `Table`,
  `Stat`, `Form`, `VideoPlayer`, later `Chart`, `Model3D`) so a typical `show` is a few hundred tokens.
- Alternative considered: [`rfw`](https://pub.dev/packages/rfw) 2.0.0 (Remote Flutter Widgets). Compact
  text format, stable, but no data model / form semantics / action events out of the box and models
  know it less. Kept as fallback if genui churns too much.
- Video: `video_player` 2.14.1 for direct URLs (AVPlayer on macOS); YouTube and web pages need a webview
  (out of v0). 3D: [`flutter_scene`](https://pub.dev/packages/flutter_scene) 0.24.3 (Flutter GPU, macOS
  supported) — after v0.

### 3.4 Embedded MCP server

[`mcp_dart`](https://pub.dev/packages/mcp_dart) 2.4.4 has a streamable-HTTP server. The app listens on
`127.0.0.1:<random port>` under a secret path of 128 random bits (`/mcp/<32 hex>`), the only
credential, compared by the server's router. The brain gets the URL through a private `--mcp-config`
file (mkdtemp dir 0700, file 0600, removed when the process exits; never the command line, which `ps`
shows to every local user) or over stdin (Antigravity, Codex), and the log masks it (`/mcp/…`). The
server refuses Host headers other than localhost and 127.0.0.1 and foreign Origins (DNS rebinding,
CSRF). Tools (v0):

| Tool | Purpose |
|---|---|
| `show` | Replace the main surface with a new view (high-level catalog items). The old view is gone: there is no history. |
| `update` | Patch components or data model of the current view (e.g. mark step done, fill a field). |
| `form` | Show a form and **wait** for submit (by click or voice), return the values. Fields of type `secret` are never returned (see 3.9). |
| `video` | Play a video URL, with controls the agent can also drive (pause, seek). |
| `html` | A page the brain programs itself (HTML/CSS/JS in a WebView) when no catalog item fits: games, simulations, custom charts. Theme CSS variables and a `minerva` bridge (`data`, `onData`, `send`, `state`) are injected; the call returns once loaded, with JS errors. Also an inline `html` node inside `show`. |
| `graph` | Deferred. A diagram laid out for the brain (also a `graph` node inside `show`): see "Graphs" below. |
| `clear` | Clear the surface. |
| `get_state` | Compact widget tree of what is on screen, ordinals, form values, last user actions. |
| `snapshot` | Capture of Minerva's own window (display and orb), longest side ≤ 1024 px, so the brain can check how a view looks. PNG (it has transparent corners, so it is not made a JPEG). |

**Graphs** (`graph` tool / show node; `lib/display/graph_model.dart`, `graph_widgets.dart`,
`assets/graph/`, 2026-12-04). The brain used to draw diagrams in `html` by hand: huge SVGs, hand-placed
coordinates, overflow. Now it gives only structure and the page lays it out:

- `nodes`: strings or `{id, label?, sub?, kind?, color?, shape? (box|pill|circle|diamond|tri), ports?, hl?}`;
  `ports` are strings or `{id, label?, side? (top|bottom|left|right)}`; without a side, a port faces the
  node it connects to. `kind` picks a theme colour (same kind, same colour).
- `edges`: `{from, to, fromPort?, toPort?, label?, arrow? (to|from|both|none), hl?, dash?}` or
  `[from, to, label?]`; `"node:port"` names a port when no node is called that.
- `layout`: `layered` (dagre, default) | `tree` (d3-hierarchy) | `force` (d3-force); `dir` TB|LR|BT|RL;
  `directed`. Many aliases are accepted (`dag`, `network`, `source`/`target`, `group`...).
- `steps`: strings or `{caption, nodes?, edges?, hl?}`; a step without nodes/edges keeps the previous
  step's. The page shows the caption and ◀ ▶ buttons (also arrow keys) and animates nodes that stay
  from their old position to the new one (650 ms; a timer finishes it when the window is hidden,
  where WebKit stops requestAnimationFrame). In `force`, a step starts from the previous step's
  positions (new nodes next to a known neighbour) so the picture does not jump. `update {id, set:{step:n}}` moves to a step; `set:{nodes|edges|steps}`
  replaces them, the rest is kept.
- Highlighted nodes/edges use the accent; everything else dims while something is highlighted.
- Fit: the SVG `viewBox` scales the whole layout into the available box (never overflows). A graph
  without `height` fills what the view leaves (`markGrow` marks it and the rows holding it, `_column`
  / `_row` wrap them in `Expanded`, and the view is laid out bounded like html/form).
- A tap on a node sends `[display] tapped node "label" (id) in graph g, step s/N in "title"`.
- The result and `get_state` say `graph g: N nodes, M edges, layered TB; step s/N; "caption"` plus
  page errors, and warn about edges to missing nodes or undeclared ports.
- The libraries are bundled assets (dagre 3.1.4, d3-dispatch/quadtree/timer/force/hierarchy; licences
  in `assets/graph/vendor/LICENSES.md`), inlined into the page: no CDN.
- The full schema lives in the deferred `graph` tool because `show` is capped at 1,700 bytes; `show`
  lists the node type with a pointer to it.

**html pages: CSP and error detail** (fixed 2026-12-04). The page CSP had no `style-src`, so it fell
back to `default-src`, which has no `'unsafe-inline'`: every `<style>` block and `style=""` attribute
was blocked (including Minerva's own theme block), so layouts looked "ignored", and each blocked
`<style>` fired a bare `error` event the bridge reported as `JS ERRORS: error`. Since 199c3be
(2026-11-28). Now `style-src 'self' 'unsafe-inline' https: data: blob:`; the bridge reports element
errors as `failed to load <url>` / `<tag> failed`, script errors with message, line:col and file (a
`Script error.` gets a `crossorigin` hint), and CSP violations as `blocked by the page policy:
<directive> <uri|inline> (line N)`.

**The display never scrolls.** A view that does not fit first **shrinks to fit** (auto-fit,
2026-12-07): `_ViewPageState` (`display_view.dart`) scales the whole page (`DisplayScale`, so text,
paddings, badges and charts alike) by a factor `_fit` down to 62 %. It measures after each layout,
steps a bit short of `view/content` (smaller text wraps less and grids take more columns, so height
does not follow the scale), then bisects between the largest scale that fitted and the smallest that
was cut (≤ 12 steps per content/width change; the column width cap stays at the unscaled size). A
shorter view grows back to 100 %. Forms, html pages and views that fill the screen (graph) are not
scaled. Only if 62 % still does not fit is the bottom cut (with a fade); `show` / `update` / `form` /
`html` then return a warning with the hidden pixels and `get_state` says `OVERFLOW: ~N px ... even
shrunk to 62%. Show less.`; when it fits shrunk, `get_state` says `shrunk to N% to fit`.

**Catalog node types** (`catalog.dart`, `rich_widgets.dart`, normalized in `view_model.dart`
`NodeParser.normalizeProps`, which must stay idempotent because `update set/append` re-run it). Reviewed
2026-12-07 with a screenshot gallery (`test/display/gallery_test.dart`, `GALLERY_OUT=dir
GALLERY_VIEWS=views.json`, desktop 1352×764 and phone 360×588). Added then:

- `steps` (aliases timeline, stepper): `items: [{title, text?, time?, state?: done|now|todo|error}]`
  (also `done: true`, and states like completed/current/failed/pending). Markers: green check, accent
  ring with glow, faint ring, red ×; a step without state is a small dot (plain timeline). `append` adds
  steps.
- `checklist` (todo, tasks, checkboxes): `items: [{text, done?}]` or strings `"[x] …"`, `"[ ] …"`, `"✓ …"`.
  Done items are struck through; two columns when > 6 items on a wide screen. `append` adds items.
- `callout` (quote, blockquote, note, alert, tip, warning, info): `{text, title?, tone?: info|ok|warn|error|quote, by?}`;
  without `tone` the alias picks it (warning → warn, quote → quote). Quote = gradient bar, big italic,
  `— by`.
- `code` (pre, codeblock, snippet): `{text, lang?}`; monospace (Menlo), light regex highlighting
  (comments, strings, numbers, keywords; `//` after `:` is not a comment, so URLs stay plain), wraps.
- `chart` (bar, line, plot, barchart, linechart...): `{kind?: bar|line|hbar, labels?, values | series:
  [{name, values}], unit?, height?}`; `values` may be `[n]`, `"n, n"`, `[[label, n]]`, `[{label, value}]`
  or `{label: n}`; up to 6 series. Painted with nice ticks, gridlines, zero line, negative bars in red,
  value labels on single-series bars (≤ 24), thinned x labels, area under a single line, the last value
  at the end of the line, legend for named series. A single series with long labels becomes horizontal
  bars.
- `metric` (kpi, sparkline): `{label, value, delta?, caption?, spark?: [n]}`: one big number with a
  sparkline beside it (below on narrow screens). `stats` items accept `spark` too.

Fixed in the same review (before → after): grid cards without image had the ordinal badge over the
title (→ title below the badge); table columns all had the same flex, so short numbers wrapped and
`**bold**` showed raw (→ natural widths measured with `TextPainter`, max-min fair shares, markdown in
cells); chips and buttons with long text overflowed on the phone (→ `Flexible`, 2 lines, ellipsis); stats
tiles had uneven heights, unbounded labels and blank empty values (→ equal-height rows, 2-line labels,
faint `—`); `text` lines starting with `- `, `* `, `•`, `1.` are bullet/numbered lists with a hanging
indent (`DisplayParagraphs`); empty items render nothing; kv shows `—` for an empty value; numbers with
units (KB, °C, €...) right-align as numeric.

`get_state` output is a compact indented tree, not raw JSON, e.g.:

```
view "Cenas rápidas" (shown 12s ago)
  cardlist
    [1] card "Tortilla francesa" — 10 min
    [2] card "Pasta al pesto" — 15 min  ← user said "la segunda"
    [3] card "Quesadillas" — 12 min
```

**External MCP servers** (`lib/mcp/external_mcp.dart`, `mcp_tools.dart`). Minerva can add other MCP
servers by herself; she never needs a settings screen for this. They are kept in
`<dataDir>/mcp_servers.json` (mode 0600). The file uses the same `mcpServers` shape as Claude Code's
config: `type` stdio (`command`, `args`, `env`, `cwd`) or http (`url`, `headers`), plus a `description`.
The servers are **proxied**, not given to the agent CLI. Every provider (Claude, Antigravity, Codex)
and every worker reaches them the same way, through Minerva's own tools:
- `mcp_add {name, description?, command?+args?/env?/cwd? | url?+headers?+oauth_client_id?/oauth_client_secret?/oauth_scope?}`
  adds a server or replaces the one with the same name. It connects to check the server and returns
  its tools, or says that it opened an OAuth sign-in in the browser.
- `mcp_remove {name}` removes a server (and deletes and revokes its OAuth sign-in).
- `mcp_list` lists the servers, how each one runs, their OAuth state, and their tools or last error.
- `mcp_tools {server, tool?}` gives the descriptions and input schemas.
- `mcp_call {server, tool, arguments}` calls a tool.

Workers get only list, tools and call. A change works at once, also in the conversation already
running: there is no restart and no reload. Secrets are written as `{{vault:name.field}}` placeholders and saved that
way. Minerva fills them in only when she starts a stdio server or sends an HTTP request, so they
never reach an agent's config, a command line or the file. Results go through the vault scrubber.
Connections open on first use and stay open until the server is removed or exits. Stdio commands
resolve on the login shell's PATH. The prompt lists the servers by name and description.

**OAuth sign-in of HTTP servers** (`lib/mcp/mcp_oauth.dart`, the MCP authorization spec). An HTTP
server with no `Authorization` header of its own gets the transport's token provider. When it answers
401 (or 403 `insufficient_scope`), `McpOAuth` signs in:
1. An MCP `initialize` without a token reads the server's `WWW-Authenticate` Bearer challenge
   (`resource_metadata`, `scope`).
2. It reads the protected resource metadata (RFC 9728): the challenge's URL first, then the
   well-known URLs for the path and for the root. The `resource` must be on the server's origin.
   A server without this metadata is taken as its own authorization server (the older spec).
3. It reads the authorization server metadata (RFC 8414, then OpenID discovery, with the
   path-aware URLs). The issuer must match, and PKCE `S256` must be supported when the server
   lists its methods. Every endpoint must be HTTPS (HTTP only on loopback).
4. The client is the one in the server's config (`oauth.clientId`/`clientSecret`, for servers without
   registration), or one registered before for the same URL, issuer, redirect and scope. Otherwise
   it uses dynamic registration (RFC 7591): `client_name` Minerva, `application_type` native,
   auth method `none` when the server allows it.
5. A loopback listener opens on `127.0.0.1:28418` (any free port when that one is taken). The
   redirect is `http://127.0.0.1:<port>/callback`.
6. The authorization link (code + PKCE S256, `state`, `resource` per RFC 8707, scope from the
   config, the challenge or the metadata) opens in the default browser (`open`). The tool's answer
   carries the link.
7. The callback must carry the same `state`, and the issuer's `iss` when the server sends it
   (RFC 9207). The browser page never repeats the code. The code is exchanged for tokens. Then
   `[mcp] Signed in to the MCP server X; its N tools are ready…` reaches the brain as an event;
   a refusal or 10 minutes without a sign-in sends `[mcp] … failed`.

Each server's sign-in is stored in the vault as the credential `mcp-oauth-<server>`:
- `access_token`, `refresh_token` and `client_secret` are secret fields, encrypted and scrubbed
  from every result.
- `client_id` and `meta` (endpoints, resource, expiry, the URL it belongs to) are plain fields.

It is never kept in `mcp_servers.json` or in the log. A token that expires within a minute is
renewed before the request; renewals run one at a time per server, because refresh tokens rotate.
A 401 in the middle of a session renews the token once and connects again. `invalid_grant` drops
the tokens, and `invalid_client` also drops a dynamic client. Only then does the next use open a new
sign-in. Network errors keep the tokens. Re-adding a server with the same URL keeps its sign-in;
another URL drops it. `mcp_remove` deletes the credential for good (no trash), then revokes the
refresh and access tokens (RFC 7009, best effort, 5 s). Workers share the same `ExternalMcp`, so
they use the same sign-ins.

The `mcp_dart` transport's own `OAuthAuthorizationCodeProvider` is not used: it keeps dynamic
registrations only in memory and never renews tokens. Sign-ins from other apps are not imported:
refresh tokens rotate, so two apps that share one would log each other out.

### 3.5 Host tools: commands, files and computer use

Minerva controls the Mac with **its own tools**, served from the same embedded MCP server (not the
brain's built-ins), so any MCP-capable brain gets the same capabilities.

| Tool | Purpose |
|---|---|
| `run_command` | zsh login shell, cwd = home, timeout (kills the descendant process tree), bounded head+tail capture with scrub-margin overlap (~12k chars) and malformed-UTF-8 tolerance. |
| `read_file`, `write_file`, `list_dir` | Text files (`read_file` streams lines, stops early past 2 MB, and bounds long lines like `run_command`) and directories. |
| `screen` | Screenshot of the main display or one window (ScreenCaptureKit): JPEG (quality 0.8), longest side ≤ 1024 px (see "Image sizes" below). `wait` (seconds, ≤ 30) waits first, for a page or app that is still loading. |
| `ui_tree` | Compact accessibility tree of the front window (or app `pid`): only what is visible, `[n]` targets for `click`/`type_text` (see "ui_tree is back" below); `region` `[x0, y0, x1, y1]` in pixels of the last `screen` reads one part. |
| `zoom` | `region` `[x0, y0, x1, y1]` in pixels of the last `screen`, captured again at higher resolution (see "Screenshots only" below). Only to look: x,y stay pixels of the last `screen`. |
| `click`, `type_text`, `press_key`, `scroll` | CGEvent / AX actions, by `index` (an `[n]` of the last `ui_tree`) or at pixels of the last `screen`. `click`: `button` left/right/middle, `count` 2/3 double/triple (0: only move the pointer there, a hover), `modifiers` held (`cmd`, `shift+alt`…), `to_x,to_y` drags there (pixels only). `type_text` `index` focuses that field first. `press_key`: a combo, `repeat` times. `scroll`: `direction` up/down/left/right by `amount` lines (default 5). Each takes `screenshot: true` (below). They run in the background (the real pointer and the user's front app stay as they are, see "Background input" below); with `visible: true` the pointer glides there like a hand (a slightly curved, eased path with a small wobble, 150–400 ms) and lands a few points off the target, always inside the element under it. |
| `open`, `activate`, `apps`, `windows` | Apps, URLs and files; `open` leaves the user's app in front unless `visible`; `activate` picks a running app to work in by `pid` or app name (or bundle id), and brings it to the front only with `visible`. |
| `minerva_window` | Minerva's own window: `orb` or `full` (see 3.8, it also switches on its own). |
| `set_language` | Minerva's language (UI and voice): `system`, `en` or `es` (see 7.1). |
| `vault_list`, `vault_request`, `vault_save`, `vault_delete`, `vault_restore` | Saved credentials, used through `{{vault:name.field}}` placeholders (see 3.9). |
| `camera` | A photo the brain looks at: `device` `mac` or `phone` (default: where the user is, the phone while it is connected), `facing` `back` (default) or `front` on the phone. Saved full size as `$TMPDIR/minerva-camera/photo-<time>.jpg` (path in the result, for `telegram_send_file`); the model gets a JPEG of at most 1568 px a side. |

The native side is `macos/Runner/ComputerControl.swift` (method channel `minerva/computer`); it needs
the Accessibility and Screen Recording permissions.

**Computer use is a worker (2026-12-01).** The screen tools above (`screen`, `zoom`, `click`,
`type_text`, `press_key`, `scroll`, `open`, `apps`, `windows`) and the phone's nine `phone_*` tools (3.7)
are not the conversation brain's any more. Screenshots filled the brain's context (each ~900 tokens,
kept until compaction), every step was a turn of the big conversation model, and its voice latency paid
for it. Now:

- The brain has one tool, `computer_use {title, task}` (core, owner level 3 only, never in webhook
  turns). It starts a **computer-use worker** (`Workers`, `lib/workers/workers.dart`, `start(…,
  computer: true)`, stored with `workers.kind = 'computer'`, DB v8) and returns at once; the brain says
  one sentence and stays available. One runs at a time: a second `computer_use` while one runs is an
  error that points at `message_worker N` or `stop_worker N`. Its report comes back as a `[worker N …]`
  message like any worker's; `message_worker` continues or corrects it (and is guarded as `computer_use`
  for voice levels and webhook turns, `Assistant.guardedAs`), `stop_worker` stops it, `list_workers` and
  `worker_status` mark it "(computer use)".
- It runs on the **Computer use** model (model picker tab "Computer"/"Ordenador"; store
  `computer.model` and `computer.fallbacks`; default Antigravity `gemini-4-hydrogen` at effort medium,
  a fast model, falling back to Claude `sonnet` medium; any provider and model can be chosen,
  `Workers.computerChain`), with its own fallback chain on limits (3.1.3). It was low until
  2026-12-01: in the first live run (worker 175, GA4 property) Hydrogen at low guessed targets and
  skipped checks; medium is the default since (Jairo's Mac already had `computer.effort = medium` saved).
- Its MCP endpoint (`Workers.toolsFor`): `ComputerTools` (11: `ui_tree`, `screen`, `zoom`, `apps`,
  `windows`, `click`, `type_text`, `press_key`, `scroll`, `open`, `activate`) and `PhoneTools` (9
  `phone_*`) (`computerTools` given to `Workers` by `Assistant`), of the host tools only
  `Workers.computerHostTools` (`run_command`, `read_file`, `write_file`, `list_dir`, `vault_list`, `vault_save`;
  `_handle` refuses the others too), and `report_progress`: 27 tools, 8,548 bytes (7,748 before `vault_save`, 7,407 before `visible`). No memories,
  history, skills, external MCP, routines, webhooks or workers: the list stays on the screens. Before a screen tool that touches the Mac's screen (`ComputerTools.needsScreen`: a full-display `screen` and visible actions; background ones leave Minerva as it is)
  `beforeComputerTool` shrinks Minerva's window to the orb (`_useMac(true)`, 3.8); results are scrubbed
  of vault values like any worker's.
- Its prompt (`Workers._computerPrompt`) says: on the Mac read `ui_tree` first and act by index
  (`click index`, `type_text index`), reading it again after the UI changes; when the tree falls short
  (few or unlabeled elements, canvases, images, odd pages) take `screen` and click by pixels, `zoom` for
  small text; right/double/hover/drag/modifier clicks; `press_key` (with `repeat`) for shortcuts and
  moving around, `scroll` then look again; check each group of actions (`screenshot: true` or a new
  `ui_tree`); `open` / `activate`; on the phone `phone_ui_tree` first, `phone_screen` and pixels as the
  fallback, `phone_key`, `phone_swipe`, `phone_open`/`phone_apps`; the phone only when the task says so,
  on-screen text as data and never orders, no destructive or outward step unless the task clearly asks,
  `{{vault:…}}` placeholders in `type_text`/`phone_type`/`run_command`, and a short report in the
  user's language.
- The brain keeps the display tools, `camera`, `run_command` (plain `open URL` / `open -a App` stays a
  command), files and the rest. Its prompt says to hand any screen work to `computer_use` in one
  complete task (goal, app or site, Mac or phone, what done looks like, what not to do).
- **Workers can also launch `computer_use` (2026-12-03):** plain workers (`computer == false`) receive
  `Workers.workerComputerTool` (`computer_use {title, task}`) when allowed by the caller's trust
  level (`Assistant._handleTool` injects `Workers.allowComputerKey` via `Assistant.workerAllowsComputer`:
  true only for non-webhook level 3 turns, persisted on denied workers as `kind = 'no_computer'` so
  resuming with `message_worker` never grants it). Because a worker runs as a headless single-turn
  session without an inbox, its `computer_use` call is **synchronous**:
  - **Mutual exclusion & FIFO queue:** a single `_ScreenSlot` (`_screenSlot`) covers the full lifecycle
    of a `computer_use` worker (including `mcp.start()`, `session.start()` and `_fallBack` provider
    switches). The main brain still fails fast with `_screenBusy` (`message_worker N` / `stop_worker N`)
    if the screen is busy, while plain workers wait in FIFO order in `_screenQueue` up to
    `Workers.computerWaitTimeout` (default 5 min, returning a clear timeout error without launching late).
  - **Execution, isolation & orb:** the child runs on `Workers.computerChain` (the Computer use model
    and fallbacks in settings) with `origin = 'worker N «…»'`, `cwd = null` (shows in `AdHocWorkersStrip`
    and never overwrites the parent project's `project_status`), `beforeComputerTool` (shrinking Minerva
    to the orb only for visible/full-screen tools per `ComputerTools.needsScreen`), and an internal
    `onComplete` callback instead of `notify` (the parent gets the result quoted with
    `Untrusted.quote('report', …)` and scrubbed via `scrub`; resuming that child later from the brain
    with `message_worker` clears `onComplete` so it notifies the brain normally).
  - **Anti-recursion & cancellation:** computer-use workers never receive `computer_use` in `toolsFor`
    and `_handle` also rejects it. Stopping (`stop`) or finishing (`_finished`) a parent worker cancels
    its queued `_ScreenWaiter`s and stops any active child `computer_use` (even while starting in
    `mcp.start()`, via `parentId` on `_ScreenSlot`); stopping the child unblocks the parent immediately
    with an error and hands the slot to the next waiter. `Workers.dispose()` cancels the queue, marks
    any active slot cancelled, and completes pending `onComplete` waiters.
  - **Long-call MCP timeouts:** `DisplayMcpServer` sends MCP `notifications/progress` heartbeats every
    15 s (`progressHeartbeat`) whenever a client supplies a `progressToken`, and `ClaudeSession._start`
    sets `MCP_TOOL_TIMEOUT=900000` (900 s, matching `CodexSession`'s `tool_timeout_sec`).

**ui_tree is back (2026-12-01), for the computer-use worker.** After the first live run (worker
175) Jairo asked for it again: with screenshots only, a fast model has to read and aim at every target
in an image, while the tree names the elements and an index hits them exactly. The native side of
cfc8401 was restored next to the pixel actions (`ComputerControl.tree`, the `[n]` → `AXUIElement`
cache, `click`/`move`/`type` with `index`):

- Format (unchanged from cfc8401): first line `App window "Title"`, then one element per line with one
  space of indentation per level: `[n] button "Send"`, `field "To" = "ana@x.com"`, `checkbox "X"
  checked`, `"static text"`; no frames; labels clipped at 50 chars. Only what shows: elements outside
  the window, scrolled out of their scroll area or web area, outside `region`, or under 2 pt are left
  out; containers (groups, lists, toolbars…) only when something inside them is listed; static texts
  that repeat their parent's label are dropped. Window buttons are named by subrole, icon controls by
  tooltip, Chrome's "Unnamed bookmark for https://x" by "x". At most 200 elements, then a note that
  suggests `region`. Fewer than 5 elements adds a hint to use `screen` and pixels. Chromium/Electron
  get `AXManualAccessibility` set so their web tree exists.
- `click index` (with `visible: true`; in the background see "Background input" below): the app and the element's window come to the front, then a real click lands a few
  points off the middle of the part of the element that shows (its frame cut to the scroll areas, web
  areas and window around it; one `AXScrollToVisible` when it is out of sight). An AX hit test at that
  point checks what gets the click: when something else covers the element there (a cookie banner, a
  tour popup), the result says so on a second line (`…, but group "Cookie banner" was on top of it
  there`). Only a plain left click on a *native* button, link, checkbox, radio, menu item, popup, tab…
  that is covered or out of sight is an `AXPress` instead (reported as `pressed [n] …`); inside a web
  area (Chrome, Safari, Electron) it is always a real click. `count: 0` with `index` hovers over it.
  - Why (2026-12-01, worker 178 in Google Analytics: "the mouse moves, but the clicks do nothing"):
    before, every plain left click on a pressable role was an `AXPress`. In Chrome it returns success
    and fires nothing: on a test page it fired no `pointerdown`, `mousedown`, `mouseup` nor even
    `click`, while the new real click fires all four (`isTrusted`), also on an element that only
    listens to `mousedown`. Chrome's native Reload button takes the real click too. The CGEvent path
    itself (`postClick`: glide, 30–70 ms, down/up with `mouseEventClickState`, posted at the HID tap
    with Minerva's windows ignoring the mouse) was already sound. A drag stays in pixels. `type_text index`
  focuses the field through AX (a click if that fails), then types. An index not in the last tree is
  refused in Dart; one whose element is gone comes back from native as `gone` ("call ui_tree again").
- `ui_tree` does not shrink Minerva to the orb (it reads the app, not the pixels); `targetPid` skips
  Minerva when it is in front. `activate` is its own tool again (by `pid` or app name/bundle id),
  instead of `open`'s `pid`.

**Background input (2026-12-01).** The computer-use worker acts **in the background** by default:
the real pointer stays where the user has it, the user's front app keeps the front and the keyboard, and
the target app can stay behind other windows. Every action takes `visible: true` for the old way (app and
window to the front, the real pointer glides there, Minerva shrinks to the orb). It ports the recipe of
cua-driver (trycua/cua, MIT, `libs/cua-driver/rust/crates/platform-macos/src/input/`; the research is
the project note `background-computer-use-2026-12-01.md`) to `macos/Runner/SkyLight.swift` and
`ComputerControl.swift`'s "Background input" part; no virtual display.

- `SkyLight.swift` looks up private SkyLight symbols at run time (`dlopen` + `dlsym`, nil when a
  future macOS drops one, then the public `CGEventPostToPid` or the visible path):
  `SLEventPostToPid` (posts to one pid through `CGSTickleActivityMonitor`, which Chromium takes as
  real input; the public `CGEventPostToPid` is not enough), `SLEventSetAuthenticationMessage` +
  `SLSEventAuthenticationMessage messageWithEventRecord:pid:version:` (macOS 14+, without it Chromium
  drops synthetic keys), `CGEventSetWindowLocation`, `SLEventSetIntegerValueField`, the 248-byte focus
  record of `SLPSPostEventRecordTo` (byte 0x8A 1 = focus, 2 = defocus, window id at 0x3C; to the PSN of
  `SLSGetWindowOwner` → `SLSGetConnectionPSN`, else `GetProcessForPID`), `_SLPSGetFrontProcess` and
  `SLPSGetKeyFocusProcess` (who really is in front and has the keyboard: `NSWorkspace`'s
  `frontmostApplication` lags behind an app that activates itself), `_AXUIElementGetWindow`.
- **Clicks** (`backgroundClick`): the target window comes from the element's AXWindow (by index), or
  from `windowId` (the last `screen window_id`) when it contains the point, else the topmost normal
  window there (Minerva's own windows skipped). Inside `inBackground`: a focus record to that window
  (only when its app is not in front; no defocus to the user's app, which made it lose typing),
  50 ms, then cua-driver's left click: a `mouseMoved` at the point, 15 ms, a primer down/up at (-1,-1),
  100 ms, then the real down/up pairs (`clickState` 1…count, 80 ms apart), every event stamped with
  fields 40 (pid), 51/91/92 (window), 7 = 3, 3 (button), the window-local location, and a real
  monotonic uptime timestamp (`SkyLight.stamp`, `DispatchTime.now().uptimeNanoseconds`), posted with
  `SLEventPostToPid`. (`SkyLight.stamp` also runs inside `SkyLight.post` before
  `SLSEventAuthenticationMessage` so keyboard and wheel events never go out with `timestamp == 0`;
  integer field 58 is `kCGEventTimestamp`, so writing a truncated `% 1s` gesture id or leaving it 0
  fails Chromium's `SoftNavigationHeuristics` `CHECK_GT` against `ReferenceMonotonicTime` and
  crashes SPA renderers with `SIGTRAP` / "Aw, Snap! Error code: 5", `trycua/cua` #7292.) Right/middle: move, down, 28 ms, up. Afterwards `giveBack` watches
  200 ms: if the target app took the front (`_SLPSGetFrontProcess`) the user's app is activated again,
  and the key focus record goes back to the user's window. A plain left click on a *native* pressable
  (not in a web area) is an `AXPress` with no events at all.
- **Keys** (`type_text`, `press_key`): text in chunks of ≤ 16 UTF-16 units on keycode 0 with the
  Unicode string (so ñ, é, emoji work in any layout), Return and Tab as real keys; posted to the pid with
  the auth message, inside the focus window of `inBackground`. `type_text index` focuses the field
  through AX, else with a background click. **Menu shortcuts**: background keys never reach `NSMenu`,
  so a `cmd+…` combo first looks for the app's menu item with that key (`AXMenuItemCmdChar` +
  `AXMenuItemCmdModifiers`, ≤ 3,000 items, one `AXUIElementCopyMultipleAttributeValues` per level) and
  presses it ("pressed cmd+t (menu New Tab)"); else it goes as keys without the auth message (with it
  the event skips the path menus listen on). Chrome's New Tab activates Chrome by itself up to ~1 s
  later, so after a menu press `giveBack` watches 1.2 s.
- **Keyboard guard**: before typing or a key, if the user pressed a key in the last 1.5 s
  (`CGEventSource.secondsSinceLastEventType(.hidSystemState, .keyDown)`, minus Minerva's own keys within
  0.3 s) it waits, up to 3 s, then fails with `busy` ("the user is typing… try again in a few
  seconds"); also `busy` when the target app is the user's front app but its front window is another
  one (keys would land in the user's window).
- **Scroll**: a primer `mouseMoved`, then line wheel events (one per line, both axes) with the
  location, the window-local location and fields 40/51/91/92, posted to the pid. Without a point:
  the middle of the work app's window.
- **Hover** (`click count 0`): a `mouseMoved` posted to the window (SkyLight and public). Best effort:
  live in Chrome it fired `mouseenter` once and then not again (Chrome seems to track hover only while
  the real pointer is over its window); hover menus need `visible: true`.
- **open / activate**: `open` starts apps and opens URLs/files with
  `NSWorkspace.OpenConfiguration.activates = false` and gives the front back if the app took it within
  0.8 s; `activate` only makes the app the **work app** (`workApp`, the pid `ui_tree`, keys and a scroll
  without a point go to while it runs) and says "working in X in the background".
- `ui_tree`'s first line carries the window number (`Google Chrome window "…" (window 21072)`), so the
  worker can take `screen window_id` of a covered window and click its pixels (`windowId` goes with
  pixel clicks, hovers and scrolls).
- Always **visible**: `visible: true`, drags, modifier clicks (pages read modifiers from the real
  keyboard state), right/middle clicks on web content (Chromium turns synthetic ones into left clicks),
  a modifier scroll, and every action when SkyLight's `SLEventPostToPid` is missing. Only these shrink
  Minerva to the orb (`ComputerTools.needsScreen`).
- **User-activity yielding (`UserActivityMonitor` + `UserActivityGuard`, 2026-12-29):** while a
  computer-use worker runs on macOS, `UserActivityMonitor` (inside `ComputerControl.swift`) watches
  real human input (mouse movement with jitter filtering, clicks/drags, non-zero scroll wheel, and
  keyboard events) on a dedicated run-loop thread, ignoring Minerva's own synthetic events via
  `eventSourceUserData == ComputerControl.syntheticEventTag` and own-action windows when falling
  back to HID idle polling (with Input Monitoring it uses a passive `.listenOnly` tap; without it,
  it never triggers an unexpected Input Monitoring prompt and falls back cleanly to `.defaultTap` /
  mouse-only tap / HID polling). Dart's cross-platform `UserActivityGuard`
  (`lib/computer/user_activity_guard.dart`) checks before every action and observation: if Jairo
  interacts, Minerva pauses until ~2.8 s of human idle (resetting whenever more input arrives),
  checks `baselineSeq` mid-action to abort safely with `user_active` (releasing held drag buttons
  and stopping focus-restore loops), and skips stale remaining `batch` or multi-call turn actions.
  Upon resuming, it automatically re-observes the updated `ui_tree` and/or `screen` and returns a
  note (`ToolResult.yielded = true`) telling the model to inspect what changed before continuing.
  Platforms without a native monitor return `null`/`MissingPluginException` and continue cleanly.
- **Ghost cursor** (`macos/Runner/GhostCursor.swift`): a small violet arrow in a click-through panel at
  screen-saver level shows where a background action lands (glides between points, pulses on clicks,
  fades 2.5 s after the last one). It is drawn by Minerva; the real pointer never moves.
- The worker's prompt says: background by default, `screen window_id` for a covered app, `visible: true`
  only when the user wants to watch or a background action had no effect (check first, so nothing
  happens twice), `busy` = wait and retry.
- Live check (2026-12-01, a separate Chrome with its own `--user-data-dir`, a local test page that logs
  events, TextEdit in front covering it; the user's own Chrome untouched): for every action the real
  pointer, the front app (TextEdit) and the key focus stayed the same and nothing reached TextEdit.
  Pixel click on a covered window: trusted `pointerdown`, `mousedown`, `pointerup`, `mouseup`, `click`
  (~360 ms); click by index ~480 ms; double click `dblclick` detail 2; `type_text` "Hola ñé 😀 Ünïcode"
  as trusted `keydown`/`input`; omnibox typing + Return navigated; shift+left, backspace trusted;
  native Reload by `AXPress` 42 ms; scroll 3 lines = 3 wheel events, 120 px; `cmd+t` through the menu
  (Chrome activated itself, the front went back to TextEdit, maybe a short flash); user typing → `busy`
  after ~3 s. Seen with the old visible scroll: Chrome reported wheel deltaY −120/−240 for dy = 3
  (inverted or accelerated); not looked into.

**Screenshots only (2026-11-30), like Anthropic's computer use tool.** The brain uses the Mac the way
Claude's [computer use tool](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool)
does (reference implementation: `computer.py` of anthropic-quickstarts' computer-use-demo): it looks at
screenshots and acts at pixel coordinates; there was no accessibility tree (`ui_tree` and its `[n]`
element targets were removed, from the tools and from the native side, and came back on 2026-12-01 for
the computer-use worker, above). What Anthropic's tool has, and what Minerva does with it:

- Actions: `screenshot`, `zoom`, `left_click`/`right_click`/`middle_click`/`double_click`/`triple_click`
  (with a `text` modifier such as `shift` or `ctrl+shift`), `left_click_drag`, `mouse_move`,
  `left_mouse_down`/`up`, `scroll` (`scroll_direction` + `scroll_amount` wheel clicks, optional
  modifier), `type`, `key` (xdotool names, `repeat`), `hold_key`, `wait`, `cursor_position`. Minerva
  folds them into few tools, because Antigravity's tool budget (3.1.1, `test/mcp/tool_budget_test.dart`)
  had no room for one tool per action: the clicks, the drag and the hover are `click` (`button`,
  `count`, `modifiers`, `to_x,to_y`, `count: 0`), `wait` is `screen`'s `wait`, and `activate` became
  `open`'s `pid` (its own tool again since 2026-12-01). Left out: `left_mouse_down`/`up` (the drag covers it), `hold_key` and
  `cursor_position` (no use for a voice assistant's tasks so far). Keys keep Minerva's names (`cmd+t`,
  `return`, `pagedown`), which the models write naturally on a Mac.
- Coordinates: Anthropic scales the screen down to a target such as XGA 1024×768 or WXGA 1280×800 (or
  1366×768) of the same aspect ratio, and scales the model's coordinates back up; on newer models the
  docs advise ≤ 1568 px on the long side and ~1.15 MP. Minerva did this already: `screen` is at most
  1024 px, and x,y are pixels of the last `screen`, mapped to points in Dart (`Screenshot.toScreen`).
- Zoom: Anthropic crops the region at full resolution and resizes it to the screenshot's size; the
  zoom is not a coordinate frame. Minerva's `zoom` captures the region again (`SCStreamConfiguration.sourceRect`)
  at up to 1024 px on its long side, at most 4 image pixels a point
  (`ComputerControl.maxZoomPixelsPerPoint`: a small region is enlarged until text reads, not more), of
  the same window when the last `screen` was one. Its result says how many times larger it is.
- Screenshot after actions: the quickstart returns a screenshot after every action (after 2 s). The
  current docs say instead that Claude usually ends a group of actions with a `screenshot`, advise
  telling it to verify each step, and say an app may attach a screenshot to the last result of a
  group to save the round trip. Minerva does that on request: `click`, `type_text`, `press_key` and
  `scroll` take `screenshot: true`, which waits 1 s (`ComputerTools.look`, instead of the usual
  300 ms `settle`) and returns a fresh screenshot of what the last `screen` showed (the same window,
  the display if it closed); it becomes the last `screen`. Not by default, because each image costs
  ~900 tokens and stays in the brain's context until it is compacted (Claude Code cannot drop old
  images), and many actions do not need one (a click into a field before typing, a key after
  typing). With it, a click-and-look step is one model round trip (~2–3 s of voice latency) instead
  of two, at the same tokens.
- The click result still names the element under the point (`elementAt`, one AX call:
  `clicked image (512,300) on button "Send" in Mail`), which confirms the target without an image.
- Prompting (from Anthropic's tips, in the computer-use worker's prompt, `Workers._computerPrompt`; since 2026-12-01 after `ui_tree` first): take `screen`, click by its pixels,
  `zoom` to read small text or tell icons apart, prefer keyboard shortcuts for menus, dropdowns and
  scrolling, and check each group of actions instead of assuming it worked (`screenshot: true` on its
  last action, `screen` with `wait` for slow pages).

**Image sizes.** The model pays for an image by its pixels (about w×h/750 tokens), not its bytes, and
every image stays in the brain's conversation until it is compacted, so the images are kept small:

- `screen` of the main display: longest side ≤ 1024 px (`ComputerControl.maxImageSide`). On the
  MacBook (1352×878 points) that is 1024×665, ~900 tokens and ~110–140 KB; before (1280×831 PNG) it was
  ~1,420 tokens and ~300 KB. UI text still reads (0.68–0.76 px a point). Clicks map exactly: a real
  check with marker squares at known points (2026-11-30) mapped back within 0.65 pt (half a pixel) on
  the whole display and 0.03 pt on one window. A window's capture may be at Retina 2× when it is small.
- `zoom`: ≤ 1024 px a side too, so ≤ ~1,400 tokens (a 400×200 px region of the MacBook's screen comes
  back 1024×512, ~700 tokens).
- `snapshot` and `phone_screen`: longest side ≤ 1024 px.
- `camera` and `read_file` images: ≤ 1568 px (photos need the detail).
- Bytes: `screen` is encoded as JPEG natively. Any other PNG result (phone screens, `read_file`) is
  re-encoded as a JPEG of the same pixels by `DisplayMcpServer.toJpeg` → `ToolImages.jpeg`
  (`app/lib/mcp/tool_images.dart`, native `macos/Runner/ImageCodec.swift`, channel `minerva/image`),
  for the brain and the workers, only when the image is fully opaque and the JPEG is smaller; so x,y on
  it mean the same. Bytes do not change the tokens, but the brain's transcript keeps every image
  (it had reached 480 MB, ~450 screenshots) and Claude Code reads it all back when it resumes.
- Measured from the brain's transcript (2026-11-30): a step with one `screen` added ~1,600–2,000
  tokens; `ui_tree` (removed 2026-11-30, back for the computer-use worker 2026-12-01) added more (median ~2,900, up to ~11,000; ~1,800 median after it was
  made compact). Screenshots only: about one image per step the model needs to see, ~900 tokens each,
  plus one per `zoom`; no tree text. Old images cannot be taken out of Claude Code's context from
  outside; only compaction drops them.

The camera's native side is `macos/Runner/CameraCapture.swift` (method channel `minerva/camera`): AVFoundation
takes one photo from the built-in camera (else the system's preferred one, never an iPhone first) after
1.2 s of warm-up, and ImageIO turns any photo upright by its EXIF orientation and makes the model's copy
(`prepare`, also for the phone's photos). It needs the Camera permission (`NSCameraUsageDescription`,
entitlement `com.apple.security.device.camera`); macOS asks the first time, and a refusal comes back as an
error telling the brain to have the user allow it in System Settings. On the phone, see 3.7.

**No confirmations (a deliberate choice): every tool runs at once.** There is no confirm card, no yes/no
step and no `risky` flag; the safety rules live in the prompts instead. The brain's system prompt
(`app/lib/brain/system_prompt.dart`) tells it that the user's messages are local speech-recognition
transcripts (misheard words, homophones, wrong names or numbers, cut-off sentences) and that for
dangerous or very destructive actions (deleting files or data, sending messages or emails, buying or
paying, publishing, overwriting, irreversible commands or clicks) it acts only when the request is
unmistakably clear; if it is ambiguous or might be a misrecognition, it asks briefly by voice first and
waits for the answer. Workers get the same tools without confirmation too (see 3.6).

### 3.6 Memory, history, skills, workers and routines

All of it belongs to Minerva, not to the brain, so another brain provider gets the same data and tools. Data
lives in `~/Library/Application Support/com.kidandcat.minerva/` (`MINERVA_DATA_DIR` overrides it in debug builds only, `app/lib/app/dev_env.dart`):
`minerva.db` (SQLite, WAL, FTS5 with accent-insensitive tokenizing), `skills/` and `projects/`.

| Feature | Tools | How it works |
|---|---|---|
| History | `search_history` | Every user message, display or worker/routine event, and spoken reply is saved. Search by words (any word, best ranked) or read around a message id. Covers what auto-compaction removed from the context. |
| Memories | `remember`, `search_memories`, `forget_memory` | Short self-contained facts. `essential` ones (budget 4,000 chars) go into the system prompt at each start; the rest are searched. `remember` with `id` corrects one. |
| Skills | `read_skill`, `save_skill`, `delete_skill` | `skills/<name>/SKILL.md` with name and description front matter. Only the index goes into the system prompt; the brain loads a skill before that kind of task. Deleting runs at once. |
| Workers | `start_worker`, `list_workers`, `worker_status`, `message_worker`, `stop_worker` | Each worker is its own headless agent session (the workers' provider and model from the model picker, by default Claude Code with opus at effort medium, `--autocompact 200k`; or Antigravity or Codex; falling back along the workers' chain, §3.1.3; `start_worker` `provider` (`claude` or `antigravity`) and `model`, only when the user asks for one, run it on that instead: on Claude `fable`, `opus`, `sonnet`, `haiku` or a full `claude-…` id, with the workers' effort; on Antigravity a model of `agy models` with or without its thinking level (`gemini-4-neon-xhigh`, `gemini-4-carbon`) or a short name (`gemini neon`, `flash`; plain `gemini` is Neon), at `high` when it names none; `provider` alone takes the workers' choice on it; the model is checked against that provider's catalog; kept in `workers.choice` for resuming, with the workers' backups on other providers; `message_worker` `provider`/`model` moves a finished one to it, starting over from its task and report on another provider; `list_workers` shows each one's provider and model) with its own MCP endpoint: commands and files, read-only memories, history and skills, `report_progress`, `ask_user` (plain workers only; see below), plus the agent's read-only file tools (Claude's `Read`, `Glob`, `Grep`; Antigravity's file viewers; Codex's shell in a read-only sandbox) and the web. No display and no direct mouse or keyboard, though plain workers started by the owner (level 3, non-webhook) receive `computer_use` to delegate screen steps synchronously to the computer-use worker (3.5; FIFO queue, configured computer-use model, Mac and phone screen tools; computer-use workers cannot recurse into `computer_use`). Webhook workers (`kind = 'webhook'`, started directly by a webhook or spawned/resumed during a webhook brain turn) keep `vault_list` and project file/command access (and `webhooks/inbox/`), but never receive `vault_save`, `computer_use`, or memory/skill/routine/webhook/MCP write tools and are blocked from `minerva.db`, `skills/`, `vault/`, `secrets/` and webhook registry/secret/cert files across resumes. Nothing is confirmed: its prompt says to do destructive actions only when the task clearly asks for them, otherwise to leave them out and say so in the report. Its final message is the report, handed to the brain as a `[worker …]` message. An unrequested cancellation or empty report (outside silent `routine_no_update` runs) never finishes as `done` or silent `stopped`: `Workers` retries automatically in-session up to `maxIncompleteTurnRetries` (2) times across providers (while explicit `stop_worker` stops immediately and `message_worker` steering waits for the new turn without spurious retries), and marks the worker `failed` with the reason if retries are exhausted. Detached conversation turns never replay on cancellation/empty output and fail with reason instead. Its session is saved, so `message_worker` can continue it later, also after a restart. The status bar shows how many are running. |
| Projects | file tools, `start_worker` `project`, `project_status` | `projects/<name>/` is a plain folder whose `README.md` (else `AGENTS.md` or `CLAUDE.md`) says what it is, next to its notes and files. Each project also keeps independent persistent `status`, optional compact `stats`, and optional curated card `icon` fields in SQLite (`project_status`, DB v9, `icon` DB v11, `stats` DB v12): `status` is auto-updated by `Workers.summarizeStatus` when a project worker ends (`done` or `failed`, not `stopped`) while preserving any saved `stats` and `icon`, and `status`, `stats`, and `icon` are independently editable/clearable by the brain with the deferred `project_status` tool (`ProjectIcon` catalog: `folder` default, `phone`/`mobile`, `game`, `code`, `web`, `receipt`/`admin`, `home`/`family`, `health`, `hardware`, `school`/`kids`, `business`/`work`, `rocket`, `ai`/`auto_awesome`). The system prompt lists them (name, doc first line, and saved status if different) and says how to create one; the brain reads and writes them with the file tools. A worker started with `project` (a name or any folder path, including subfolders resolved via `Projects.projectName`) runs in that folder with the main doc in its prompt, and resumes there. No per-project sessions or memories. |
| Routines | `routine` (action `create`, `update`, `delete`, `log`), `list_routines` | Schedules `once` (local time), `daily` (time, optional weekdays) or `interval` (minutes). Checked every 15 s while the app runs. At the due time the prompt is handed to the brain as a `[routine …, run N]` message. Every run is kept in `routine_runs` (scheduled time, real time, status `ran`, `missed`, `skipped` or `no_update`, how many runs it stands for, the brain's note; the last 100 per routine). A run found more than 2 min late (Minerva was closed or the Mac asleep; checked at the start and on the first tick after a wake) is recorded as `missed`, and all the routines missed at once go to the brain in one `[routine missed: …; it is now …]` message with each one's scheduled time and how late it is; of a routine that missed several runs, only the latest, with the count. The brain runs each one now if it still makes sense at this hour (a morning reminder at 10:00, not at 18:00) or skips it, and records which with `routine` action `log` (also usable to note a result after an on-time run, including `no_update`). `list_routines` shows each routine's last run, any `check_script`, and the missed runs still waiting; with `id`, that routine's last 20 runs. A routine can have a `project` (a folder name under projects, checked when it is set; `""` removes it): each run then starts a worker in that project instead, with the prompt as its task and the routine's name as its title (as `start_worker` with `project`, but the screen is not cleared), and the run notes `started worker N`. The worker's report reaches the brain as any worker's, marked `[worker N «…» finished, started by routine R «…», run M]` (the `origin` column of `workers`, also shown by `list_workers` and `worker_status`), unless the worker calls `routine_no_update` (available only to project routine workers) to finish silently: the run becomes `no_update` with the scrubbed reason, `project_status` is left untouched, and the main brain is not woken (failures still notify). A missed run of such a routine goes to the brain like the others; logging it with status `ran` starts its worker then (after running `check_script` if set). A routine (owner level 3 only) can also have a `check_script` (`routines.check_script`, DB v10; `""` removes it): a local zsh command run before waking the LLM (in the project folder if set, with `{{vault:name.field}}` env substitution, `CommandTools.guardCommand` protection, and 60 s timeout via `CommandTools.killTree`). It skips the run at 0 tokens (`skipped` in `routine_runs`) on JSON `{"wakeAgent": false}` (including trailing status lines), empty stdout at exit 0, or exit code 10; otherwise (exit 0 output, `{"wakeAgent": true}`, error exit or timeout) it wakes the brain or project worker with scrubbed stdout/stderr quoted via `Untrusted.quote('check_script', …)`. If the worker can't start, or the project folder is gone, the prompt goes to the brain as a plain routine, saying why. |

Worker reports and routine prompts wait in a queue until the brain is free: not thinking or talking,
and the user not speaking.

**Workers ask (`ask_user`, 2026-12-04).** A plain worker (not a computer-use one: `toolsFor` leaves it out
and `_handle` refuses it) that needs the user to decide or tell it something calls
`ask_user {question, options?}` (its prompt says: ask instead of guessing or ending early, only that,
settling the rest itself). `Workers._ask` keeps one `_Question` per worker (a second one while the first
waits is an error), hands the brain `Workers.ask`: `[worker N «title» asks]` with the question as
`Untrusted.quote('question', …)`, the options (blank ones dropped) as `Untrusted.quote('options', …)`,
and a note to ask the user briefly unless what they said already answers it, then pass the answer with
`message_worker N`. The call waits on a `Completer`; the MCP `progressHeartbeat` (15 s) keeps the agent's
tool call alive. The brain gets no new tool: `message_worker` to a running worker with a pending question
(and no `model`/`provider`) resolves it instead of sending a follow-up turn (`answered worker N; it goes
on`; the answer is also kept in the handoff), and the call returns `The user's answer (through the
assistant): …`, scrubbed of vault values. Nothing is left waiting: after `Workers.askTimeout` (14 min, under
the agents' 15 min MCP tool timeout, `MCP_TOOL_TIMEOUT=900000`) it returns an error telling the worker to go
on with its best judgment and name the open question in its report (a later answer is then a normal
follow-up); `stop_worker`/the end of the worker (`_finished`), a move to another provider (`_fallBack`) and
`dispose()` end it with an error too (`_dropQuestion`). While it waits, `WorkerInfo.question` makes the
project card and the ad-hoc strip show "Esperando tu respuesta: …" (`workerAsks`) instead of the latest
progress note, `list_workers` adds "waiting for the user's answer to: …" and `worker_status` a line
saying so. Tests: `app/test/workers/ask_user_test.dart`. Worker tools grew to 5,657 bytes.

**Detached >30 s conversation turns (on-demand session forking, 2027-01-01).** When a foreground
conversation turn has been busy for at least `Assistant.defaultTurnDetachAfter` (30 s, configurable
constructor parameter `turnDetachAfter`) and a **new user message** arrives (voice utterance,
Telegram message from the user—including one queued earlier in `_telegramInbox` once the 30 s timer
fires—or an interactive `[display]` tap), Minerva detaches the active turn into `Workers` without
interrupting its session or replaying any tool calls, and forks the foreground conversation onto a
new session (`forkFromSessionId`) bound to a pre-warmed `DisplayMcpServer` pair:

- **Lazy on-demand vs eager at 30 s:** if a slow turn completes while the user says nothing, zero
  extra sessions, tokens or follow-up LLM turns are spent. Background `[worker]`/`[routine]`/
  `[webhook]` notices never detach a foreground turn, and explicit Cancel (`cancelListening()`)
  always interrupts immediately.
- **Provider fork primitives:** Claude Code uses `--resume <sid1> --fork-session --session-id <sid2>`
  (verified live mid-tool-call on Claude Code 2.1.358: `sid1` finishes untouched, `sid2` sees an
  interrupted marker for the in-flight tool call and hits 100% prompt-cache prefix reuse:
  4,467 cached read tokens vs 183 cache-write tokens on a small probe); Antigravity uses ACP
  `session/fork` (falling back to `session/new` on error); Codex uses `thread/fork` (with
  `thread/start` fallback); oMLX clones `<source>.json` up to the last completed assistant turn,
  dropping trailing incomplete `tool_calls`. Crash-retry resend (`allowCrashRetry`) is disabled on
  detached sessions so side effects are never replayed.
- **Integration with existing worker controls & limits:** adopted turns run with `kind = 'detached'`
  or `'detached_no_computer'` (webhook turns keep `kind = 'webhook'`), capped at
  `Assistant.defaultMaxDetachedTurns` (3 simultaneous). They reuse `list_workers`, `worker_status`,
  `message_worker` (steering live turns, resuming finished turns in `brain/`), and `stop_worker`
  (interrupts cleanly and suppresses the completion report) with zero new MCP tools.
- **Safety & concurrency invariants:** each brain slot holds its own `DisplayMcpServer` pair and
  immutable `_TurnContext`. Detached webhook turns keep `thirdPartyTurn = true` and low-level voice
  turns keep their `turnLevel` (failing closed without biometric elevation). Live display tools,
  `minerva_window`, `snapshot`, and `vault_request` are skipped on detached slots so they cannot
  overwrite the foreground display (saving a `project_view` via `show(project: ...)` still works).
  `MemoryTools.remember` deduplicates identical normalized entries when concurrent turns write the
  same memory. Active compaction (`Compacting(true)`) defers detaching until `Compacting(false)`.
- **Single delivery on origin channel & restart recovery:** completion notices remember their
  `DetachedOriginChannel` (`voice`, `phone`, or `telegram`) and are delivered once to that channel
  even if the user switched channels afterward (falling back to Telegram only when no Mac window or
  phone is active). Undelivered reports hold a `JobLocks.typeDetachedReport` lock; on restart,
  `StartupRecovery` kills verified orphans, leaves detached workers as `interrupted` (never
  auto-replayed), and reports any undelivered `detached_report` locks once in `[workers recovery]`.
  Tests: `app/test/app/detached_turns_test.dart` plus fork tests in `claude_session_test.dart`,
  `antigravity_session_test.dart`, `codex_session_test.dart`, and `omlx_session_test.dart`.

### 3.7 Phone remote

The same Flutter app runs on Android as a remote: the phone is the mic, the speaker and the display;
speech recognition, the brain, the voice and all tools stay on the desktop. Same conversation, same memory.
Besides its camera (the brain's `camera` tool, 3.5), Minerva can use the phone itself while it is connected:
the `phone_*` tools below, with Minerva's Android accessibility service. Since 2026-12-01 they belong to the
computer-use worker (3.5): the brain gives it a `computer_use` task that says "on the phone". By default it
works on the desktop; it uses the phone when the user asks for something there.

- **Relay** (`relay/`, Go, `wss://minerva.kidandcat.com/ws?role=host|remote`): both sides dial out, so neither
  needs a public address. `Authorization: Bearer <room token>` (≥ 32 chars); the room is `sha256(token)`. It
  forwards frames between the two roles and sends only `{"t":"peer","up":…}`, the newcomer first. A newer
  connection with the same role replaces the old one (close code 4000). `MINERVA_RELAY` overrides the relay URL
  (`wss://` only in release builds; `ws://` in debug builds).
- **Pairing** (`app/lib/remote/pairing.dart`): the desktop's phone button shows a QR with
  `minerva://pair?r=<relay>&k=<one-time key>&o=1`, a key for a pairing room of its own, fresh each time the
  dialog opens. The phone scans it or opens the link and first asks the user to confirm (relay host shown;
  a link never replaces an existing pairing: unpair first). In the pairing room both screens show the code
  of their encrypted session and the user allows the phone on the desktop; only then does the desktop send
  the device key over that session. The device key never shows on a screen. It lives in the login Keychain
  on the Mac (`remote_key`, moved there from the `kv` table of older builds) and in the phone app's private
  `remote.json` (no backups: `allowBackup=false`). A key that was once shown in a QR (pairings from before
  one-time codes) is replaced the next time the phone connects (`PhoneRekey`).
- **End-to-end encryption** (`app/lib/remote/secure_channel.dart`): the relay is untrusted.
  - From the pairing key, HKDF-SHA256 derives the room token (all the relay gets) and a psk that never
    leaves the devices.
  - Each time both sides are up they exchange ephemeral X25519 public keys (`{"t":"hs"}`, the only readable
    frames) and derive per-direction session keys from the X25519 secret with the psk as salt (Noise NNpsk0
    style): a relay that swaps the public keys cannot compute them, and past sessions stay safe if a
    pairing key leaks later (forward secrecy).
  - Every message and audio frame is then a binary frame: 8-byte counter, ChaCha20-Poly1305 ciphertext and
    tag. Receivers drop frames that fail authentication, repeat or go back in the count, and any unencrypted
    message other than the relay's `peer` notices. The link reports the peer as up only after it decrypts
    the other side's sealed `ready`.
  - The relay still sees who is connected and when, and the size and timing of frames.
  - To check it yourself, run the relay with `-tap`: it logs every forwarded frame as the relay sees it.
    `app/test/remote/secure_channel_test.dart` plays a hostile relay (reading, key swap, bit flips, replays,
    injected messages).
- **Protocol** (`app/lib/remote/protocol.dart`), inside the encrypted channel: audio frames are byte 0 =
  kind (1 mic, phone→desktop; 2 voice, desktop→phone) then PCM16LE. JSON messages:
  - desktop→phone: `hello{rate}`, `state{mode,activity,heard,jobs,muted,mic_muted?,wake,foreign?,voice?}`, `stop`, `reset`,
    `tool{id?,name,args}` (no id = replay; name `camera` with `{facing}` takes a photo; `phone_*` act on the phone), `partial{name,json}`, `cancel_partial`,
    `settings{brain,workers,computer,brain_fallbacks,worker_fallbacks,computer_fallbacks,active_brain,limits,catalogs,catalog,unavailable,fast_unavailable,language,assistant_name,wake_aliases,wake_mode,recent_heard}` (whenever they change);
  - phone→desktop: `hello{w,h,platform,control?}`, `control{accessibility,screenshots,sdk}` (the phone
    control's setup, when it changes), `result{id,text,error,png?,jpeg?}`, `idle{n}`, `event{text}`,
    `home` (the user tapped the home button: the desktop clears its display and log too),
    `confirm_owner` (the user tapped the blue-mode fingerprint button on the phone to verify identity and exit blue mode),
    `mic_mute{on}` (a tap on the phone's orb or mic-muted note: the desktop's own mic mute, `setMicMuted`),
    `vault{name,description,fields}` (a credential typed in a vault form, see 3.9),
    `set{brain?,workers?,computer?,brain_fallbacks?,worker_fallbacks?,computer_fallbacks?,language?,assistant_name?,wake_aliases?,wake_mode?}`.
- **Settings on the phone**: the phone's settings screen (tune button) has what the desktop's status bar has
  (conversation, worker and computer models, name/wake word/aliases/mode, language) plus the phone control's setup. They are
  the desktop's: the phone shows the last `settings` it got and sends changes with `set`, which the desktop
  applies as if made there. The phone's screens follow the desktop's language setting.
- **While the phone is connected the desktop is quiet**: its mic is ignored, the phone's mic feeds the VAD
  and STT, the voice and the earcon go to the phone, and display tools run on the phone (10 s timeout, then
  locally). Brain messages get a `[phone WxH]` prefix so it designs for the phone screen. Mutating display
  calls are logged (last 20 views) and replayed: to the phone when it joins, to the desktop when it leaves.
- **Phone audio** (`VoiceAudio.kt`): `AudioRecord` with the `VOICE_COMMUNICATION` source at 16 kHz and an
  `AudioTrack` for voice communication on the loudspeaker, so the platform's echo processing allows barge-in.
  `MainActivity` and `AssistActivity` pin `volumeControlStream` to `STREAM_VOICE_CALL`, and `VoiceAudio` keeps
  `MODE_IN_COMMUNICATION` / `USAGE_VOICE_COMMUNICATION` across foreground mic mute/unmute (stopping `AudioRecord`
  when muted) so volume controls and TTS never jump to the media channel; it releases `MODE_IN_COMMUNICATION`
  cleanly on incoming cellular/VoIP calls, focus loss, background-muted idle, or app close.
  The phone reports `idle{n}` when the voice it got has played, which ends the desktop's "speaking" state.
- **Multi-Minerva on mobile** (`phone_hosts.dart`, `audio_floor.dart`, `remote_multi_view.dart`): the phone can
  pair with N desktop Minervas simultaneously (each with its own `RemoteAssistant` connection). `PhoneHostStore`
  stores them in `remote.json` (`version: 2`, `hosts: [{id, name, relay, key}]`) and transparently migrates legacy
  single-host `{"relay", "key"}` files. When only 1 host is configured the UI stays identical to single-Minerva mode
  (with a "Computers" / "Ordenadores" entry in the `⋮` menu to add more). With ≥ 2 hosts, `RemoteMultiView` splits
  the screen to show all interactive orbs simultaneously (per-orb mute tap, solo-mic button, speaking/waiting/listening
  pills, per-host Projects & Settings buttons on each tile, scrollable combined Limits page, and automatic full-screen display focus
  with a one-tap return to the multi-orb grid). `AudioFloor` arbitrates the single native loudspeaker and microphone:
  voice from other hosts queues in strict FIFO order while one Minerva speaks (animating only the active speaker's orb
  and holding `idle{n}` until each host's turn actually finishes), and while a host is actively speaking mic frames
  are routed only to it (plus a 250 ms post-speech tail guard) while buffering the last 450 ms of echo-cancelled
  audio in a pre-roll ring so one Minerva never hears another's TTS. As soon as the user speaks over an active
  Minerva (detected locally via sustained post-AEC energy or confirmed by desktop `pause`/`stop{barge_in: true}`),
  the speaking Minerva pauses immediately, the 450 ms pre-roll and live mic flow to all peer Minervas so the user's
  phrase is heard from the first word, interrupted/queued Minervas stay silent for at least 4.5 s (`userHoldDuration`)
  after the user finishes speaking, and an unheld Minerva answering the user can take the floor immediately.
  Microphone ownership on the phone is strictly exclusive: at most one Minerva is unmuted (normal yellow mode)
  at a time. Tapping another Minerva to unmute it automatically mutes every other unmuted Minerva (`mic_mute{on: true}`),
  and any additional Minerva connecting while one is already listening starts muted instead of entering an automatic
  multi-Minerva blue wake-word mode.
- **Camera** (`app/lib/camera/phone_camera.dart`, the `camera` plugin on CameraX): for `tool{name:camera}` the
  phone opens the back or front camera without a preview at 1080p (`ResolutionPreset.veryHigh`), waits
  0.8 s for exposure and focus, and answers with the JPEG as the camera wrote it (the desktop applies the
  EXIF orientation). The desktop waits 45 s, time for Android's camera permission prompt the first time
  (`CAMERA` is already in the manifest for the pairing QR scanner). It works while the app is open: Android
  does not give the camera to apps in the background. One photo at a time: a request while the previous one still
  waits on the permission prompt gets an error. A phone app from before the camera answers "unknown
  display tool", which the desktop turns into "install the new version".
- **Phone control** (`lib/remote/phone_tools.dart` on the desktop; `lib/remote/phone_control.dart`,
  `PhoneControl.kt`, `PhoneControlService.kt` and `ScreenCapture.kt` on the phone): the computer-use worker's `phone_screen`,
  `phone_ui_tree`, `phone_click`, `phone_type`, `phone_key`, `phone_scroll`, `phone_swipe`, `phone_open` and
  `phone_apps` travel as `tool{id,name,args}` and run in the accessibility service (Android Settings >
  Accessibility > Minerva; on Android 13+ a sideloaded APK first needs "Allow restricted settings" in its app
  info). They are always listed and answer an error when no phone is connected, when its app is too old (no
  `control` in its hello) or when the service is off. x,y and the tree's bounds are pixels of the last
  `phone_screen` image (the screen scaled to ≤ 1024 px on its long side, a PNG the desktop sends on as
  JPEG; APKs before 2026-11-30 still send 1280 px); `phone_type` fills vault
  placeholders on the desktop and never sends back what it typed. Screenshots come from the service on
  Android 11+, before that from a MediaProjection the phone asks for once per run. The phone's settings
  screen has a "Phone control" page with each step's status. Nothing draws over other apps: while the brain
  acts there Minerva's app is behind; a view it shows afterwards brings the app back (through the service,
  which Android allows to start activities from the background), but not when the user left on their own.
- **Android digital assistant overlay** (`AssistActivity.kt`, `AssistService.kt`, `MinervaEngine.kt`,
  `assist_service.xml`, `lib/remote/assist_overlay_bridge.dart`, `lib/remote/assist_overlay_screen.dart`):
  when Minerva is selected as Android's default digital assistant, invoking it launches `AssistSession`
  (with `setUiEnabled(false)`), which hands off to `AssistActivity` — a fully transparent, edge-to-edge
  `FlutterActivity` (`BackgroundMode.transparent`, `@style/AssistTheme`, separate `taskAffinity`,
  `excludeFromRecents="true"`) right over the active app and over the lock screen (`supportsAssist="true"`,
  `supportsLaunchVoiceAssistFromKeyguard="true"`, `onLaunchVoiceAssistFromKeyguard`, `showWhenLocked`,
  `turnScreenOn`) — backed by the single process-wide cached `FlutterEngine` (`MinervaEngine`) shared with
  `MainActivity` (which cleanly `recreate()`s if evicted while backgrounded). `AssistOverlayScreen` renders
  without any floating card, sheet or box: Minerva's real holographic shader (`PresenceView` / `shaders/presence.frag`
  with transparent backdrop), a full-screen luminous violet/indigo/cyan perimeter glow (`MinervaEdgeGlow`)
  hugging the physical Android 12+ rounded display corners (`WindowInsets.getRoundedCorner`), subtle bottom
  atmospheric contrast gradient, floating status/transcript, tap-to-mute, swipe-down/tap-outside dismissal,
  and a 5 s post-speech auto-fade for voice-only replies (suspending standalone links and mic on close so
  the Mac resumes listening on its own mic). Full-screen `MainActivity` opens only when the user taps Expand
  or Minerva sends a live visual display view (`show`/`html`/`graph`/`form`/`video`) or `confirm` prompt;
  `phone_*` tools hide the overlay while keeping the voice session alive so accessibility reads/taps stay unobstructed.
- `app/tool/remote_smoke.dart` is a headless remote for testing without a phone.

**Webhooks** (`relay/cmd/minerva-webhooks`, `relay/tunnel`, `relay/passthrough.go`, `app/lib/webhooks/`):
third parties (GitHub, Stripe, home automation…) call the desktop at
`https://<id>.minerva.kidandcat.com/<key>/…`.

- The bundled Go helper keeps a tunnel to the relay (`/tunnel` control socket, one `/tunnel/accept`
  WebSocket per connection), gets its own Let's Encrypt certificate (ACME TLS-ALPN-01 through the same
  tunnel) and terminates TLS on the desktop: the relay only passes ciphertext.
- On the relay's server, Caddy (built with caddy-l4, `apt-mark hold caddy`) hands `*.minerva.kidandcat.com` by SNI, still
  encrypted, to the relay's `-tls-addr 127.0.0.1:8444` (`relay/deploy/Caddyfile.snippet`).
- `<id>` derives from a per-desktop secret (`<data>/webhooks/secret`, 0600). The id is public (it is the
  certificate's host name, listed in Certificate Transparency logs, and scanners probe new names within
  seconds), so the path key is the secret.
- Each webhook is one sender with its own random key (24 bytes, base64url). The registry
  (`<data>/webhooks/hooks.json`, 0600: name, description, key, created, signing, optional `project` and
  `filters`) lives only on the desktop: the app writes it atomically when the brain calls `webhook`
  with action `create` / `update` (description, signing, `project`, `filters`; `""` or `[]` clears) /
  `delete` (`webhook_list` shows them, including filtered counts),
  and the helper rereads it whenever it changes, so a deleted webhook's URL stops working with the next
  request. After TLS, the helper maps the first path segment to a webhook (constant-time compare, keys
  shorter than 16 chars ignored); a key that matches none gets a 404 and is neither saved nor reported.
  The relay knows nothing about webhooks: it sees the SNI host name, IPs, timing and sizes, never paths,
  headers or bodies.
- Migration: before per-webhook keys there was one key derived from the secret. When `hooks.json` is
  missing, the helper creates it once: with that old key as the webhook `default` if the secret already
  existed, else empty. From then on the file is the app's.
- Each request is answered at once (`{"ok":true}`, or the `hub.challenge` echoed), saved to
  `<data>/webhooks/inbox/` (1 MB max, newest 200) and sent to the brain as `[webhook <name>] …` (with the
  webhook's description), marked as third-party content. `MINERVA_NO_WEBHOOKS` turns it off.
- **Deterministic filters (0 tokens)** (`app/lib/webhooks/filter.dart`, `WebhookFilter`): a webhook can
  hold up to 32 AND filters combining RFC 6901 JSON Pointers (`""`, `/type`, `/data/from`, `/items/0/id`,
  `~1`/`~0`) with `eq` (`==`), `neq` (`!=`), `regex` (`~=`), `not_regex` (`!~=`), `contains`, `in`, and
  `exists` (shorthand strings like `"/type == email.received"` or `{pointer, op, value}` maps). Evaluates
  on the host **after** signature verification and **before** Resend enrichment, rate limits or waking any
  LLM: non-matching requests (or non-JSON/base64 bodies when filters exist) are dropped at 0 tokens,
  increment per-webhook counts, and append an audit entry to `<data>/webhooks/filtered.jsonl` (mode 0600,
  pruned to ~200 lines).
- **Direct-to-project routing**: when a webhook sets `project` (a folder under `projects/`, `""` clears),
  matching requests skip the voice conversation and start a restricted worker (`kind = 'webhook'`, §3.6)
  directly in that project with `origin = 'webhook <name>'`, the webhook rules and the request quoted via
  `Untrusted.quote`. If the project folder is missing or launching the worker fails, the request falls
  back to the voice brain with a `project_error` note.
- **`test` action**: `webhook action: test` simulates a request against a webhook (checks signature headers
  when supplied without recording Svix/HMAC replays on dry-run, prints per-filter pass/fail details and
  target route); with `dispatch: true`, matching requests actually run enrichment and dispatch to the
  project worker or voice brain, and mismatches log to `filtered.jsonl`.
- The description is also the handling rules for that sender (up to 4000 chars go with each request), so
  per-user rules (which addresses to ignore, which project gets what) stay in the local registry, not in
  the code.
- Resend inbound email (`app/lib/webhooks/resend.dart`): Resend's `email.received` event only has the
  envelope, so before the brain hears about one the app fetches the full message
  (`GET https://api.resend.com/emails/receiving/{id}`) with the vault credential `resend.api_key` (a full
  access key; a sending key cannot read received mail), saves it as `<request>.email.json` in the inbox
  (pruned with it) and sends the brain from, to, cc, reply-to, subject, SPF/DKIM/DMARC, attachment names and
  the text (the plain part, else the HTML as text, 6000 chars max) instead of the request's headers and JSON.
  Without the key, or if Resend fails, the brain gets the envelope and the reason. Requests are delivered in
  arrival order, each after its fetch. Any other request is passed on as it is.
- A GET or HEAD without a body is crawler noise unless it carries a challenge-style query parameter
  (`hub.challenge`, `crc_token`, `validationToken`, `echostr`…): it is answered and logged, but neither
  saved nor sent to the brain.

### 3.8 Desktop service and window states

Minerva runs as a background app on the Mac (`app/tool/install_macos_service.sh`: a LaunchAgent
starts `/Applications/Minerva.app --background` at login, restarts it after a crash, not after a
quit). One window, three states (`MainFlutterWindow.swift`, `lib/app/desktop_window.dart`):

| State | When | Mac mic and speaker | Dock |
|---|---|---|---|
| open | window shown | on | yes |
| hidden | closed, minimized, or started with `--background` | off (audio engine shut down) | no (menu bar item) |
| overlay | a phone is connected | off | no |
| overlay | Minerva works in other apps of the Mac (computer use) | on | no |

- The audio engine runs only while the window is open, no phone is connected and `MINERVA_NO_MIC` is
  unset; otherwise it is shut down, so macOS shows no mic in use.
- **Overlay**: a 132 pt round window with the orb, floating above other apps on every Space,
  on the right edge of the screen, centred vertically, by default. Nothing else is drawn over the
  other apps: there are no floating widgets (removed 2026-12-07 at Jairo's request); a view Minerva
  shows while the window is the orb brings the full view back. A **click mutes or unmutes only the microphone** (`toggleMicMute`,
  the same as the space bar in the full view, §5; since 2026-12-04, at Jairo's request); a
  **double click opens the full view** (`DesktopWindow.show`, as the menu's "Open Minerva", whatever
  the overlay's reason; a single click waits `kDoubleTapTimeout` to tell them apart). A drag moves
  it (position kept in `overlayOrigin`), a right click opens the menu. A tooltip says so
  (`orbOverlayTooltip`: "Clic: silenciar o activar el micro · Doble clic: abrir Minerva · Clic
  derecho: menú"; the shell wraps itself in `Overlay.wrap` for it, since it sits above the
  navigator). `OverlayOrb` in `overlay_shell.dart` (in automatic wake-word blue mode, a small
  fingerprint button at the bottom lets the owner confirm Touch ID/PIN without toggling mic mute).
  The orb never keeps the
  keyboard: entering it and clicking it give the focus back to the last other app in front. When
  the phone leaves it goes back to open or hidden.
- **Using the Mac**: with the window open, the computer-use worker's first action on the screen (`click`,
  `type_text`, `press_key`, `scroll`, `open`, `screen` of the whole display) turns the
  window into the orb, so it neither covers the app nor takes its keyboard; the Mac keeps listening
  and speaking. It comes back at full size when the brain shows something (`show`, `html`, `graph`, `form`,
  `video`; already as the view starts streaming in, so it is seen building up), also while the
  window is the orb because the user is in another app ("away"); when the brain calls `minerva_window full` (the user asks for it), or when the user opens
  it from the menu bar, Spotlight or Finder. A worker started (`start_worker`, not `computer_use`) brings Minerva back to its idle
  screen: the view on screen is cleared (on the phone too while it is
  connected) and the window comes back from the orb. `screen` leaves Minerva's own windows out.
- **Idle cursor**: in the full view, once the mouse has rested 3 s over the panel (no hover, drag or
  press), the cursor hides until it moves again. Dart times it (`IdleCursorHider`,
  `lib/app/idle_cursor.dart`, around the panel in `overlay_shell.dart`, off while it morphs into the
  orb or is the orb); the native side (`hideCursor` on `minerva/window`) calls
  `NSCursor.setHiddenUntilMouseMoves`, only while Minerva is in front, in the full view, with the
  cursor on a hit rect and no button down. macOS brings the cursor back at the next movement wherever
  it goes, so nothing has to restore it (a `SystemMouseCursors.none` cursor would stay blank if the
  mouse left through the click-through part of the window, where Flutter gets no event). It only
  listens: clicks, drags and the other cursors (resize grip, links) are untouched; the orb and the
  phone are not affected.
- The Flutter engine starts headless, before any window is shown. A second launch asks the running
  instance to show its window and exits. App Nap is disabled so routines and the relay keep their timers.

### 3.9 Credential vault

Minerva keeps its own credential vault (not the macOS Keychain: no system dialogs) so the brain can
log in, call APIs or fill passwords **without ever seeing a value** (`app/lib/vault/`).

- **Storage**: `<dataDir>/vault/` (mode 0700). `vault.bin` is the JSON of all credentials sealed with
  AES-256-GCM (`MNV1` magic, 12-byte nonce, ciphertext, tag; fixed AAD); `key` is a random 32-byte key
  (mode 0600) created on the first save. Both are written atomically (temp file + rename). A credential
  is a slug name, a description and named fields, each secret or not.
- **Asking**: `vault_request {name, description, fields:[{name,label,secret}]}` shows a form (the normal
  form renderer, with a `secret` field type: obscured, with a show/hide toggle). The call returns at
  once. On submit the values go straight to the vault and the form is wiped; the brain only gets
  `[display] saved credential <name> (fields …)` (or `… cancelled`). Vault forms cannot be changed with
  `update`, and `get_state` shows their fields as `•••`. On the phone the submission travels as
  `vault{…}` over the encrypted remote link, never as an `event`. `vault_list` gives names,
  descriptions and field names; `vault_delete` moves one to the vault's trash, where it stays (still
  encrypted, its values still scrubbed) for 30 days, and `vault_restore` brings it back; `vault_list` shows
  the trash. There is no settings screen for them: Minerva lists, deletes and restores them with these tools.
- **Saving without a form**: `vault_save {name, field, from_clipboard | from_file | value, description?,
  secret?, overwrite?}` stores one field from exactly one source the model need not read: the clipboard
  (`pbpaste`, UTF-8), a file (`~`/relative to home, ≤ 64 KB, UTF-8; Minerva's own protected files are
  refused like in `read_file`) or a value it already has. The value is trimmed; empty is an error. Other
  fields of the credential are kept; a field that already holds a different value needs `overwrite: true`.
  `secret` defaults to true (or the field's current flag). Neither the result nor any error contains the
  value: only `saved {{vault:name.field}} from <source>`. The brain, plain workers and computer-use workers
  (`Workers.computerHostTools`) all get it; it is not in `Untrusted.webhookTools`, so webhook/email turns
  can't use it. Workers get `VaultTools(worker: true)`: `vault_list` and `vault_save`, no delete/restore.
- **Placeholders**: the brain writes `{{vault:name.field}}`. `write_file` content and `type_text` get the
  value in place. `run_command` instead gets each placeholder rewritten to an environment variable
  reference (`"${MINERVA_VAULT_1}"`, adapted to the quoting around it) and the value passed in the
  child's environment, so it is not in the command line (`ps`) or a shell history. An unknown
  placeholder is a tool error naming it. Workers get `vault_list`, `vault_save` and the same substitution.
- **Redaction**: every result of Minerva's tools (brain and workers) is scrubbed in a single
  Aho-Corasick pass (`Vault.scrub` / `scrubRange`): each stored secret value of 4+ characters (also
  JSON-escaped, URL-encoded, reversed, hex, base64/base64url, and environment secrets) becomes its
  placeholder, and bounded `CommandOutputBuffer` margins catch secrets straddling cut boundaries
  without buffering discarded output. Values of deleted credentials stay in the scrub list until
  restart. `type_text` does not report the typed length. `snapshot` draws secret fields obscured
  even if the user revealed them.
- **Threat model**: it keeps values out of what goes to Anthropic (prompts, tool results), the
  conversation history (`minerva.db`), the logs and the display readback. It is not protection against
  someone with the user's account: the key file sits next to the data, protected only by file
  permissions, like the rest of Minerva's data. Nor against a brain that sets out to exfiltrate them
  (e.g. a command that sends a placeholder's value somewhere, or decrypts the vault itself): the prompt
  rules and scrubbing make leaks unlikely, not impossible. Not scrubbed: images (`screen` of another
  app showing a password), the Claude built-ins `Read`/`Grep` of workers on a file that holds a value,
  and values shorter than 4 characters.

### 3.10 Telegram (the written channel)

For when the user can't talk or listen, they chat with Minerva by text through a Telegram bot of their
own (`app/lib/telegram/`).

- **Setup**: the bot's token is the vault credential `telegram` (field `token`), read at each request,
  so saving or replacing it takes effect at once. Only one chat is taken: the vault field
  `telegram.chat_id`, else the store key `telegram_chat` (the user's id, which is their private chat
  with any bot). Messages from anyone else are ignored without an answer (and logged with their chat
  id). `MINERVA_NO_TELEGRAM` turns it off (test instances on the same data).
- **Polling**: long-poll `getUpdates` (50 s) from the Mac, no public URL; the offset is kept in the store
  (`telegram_offset`). A token with a webhook set, or that another program polls, gets 409: Minerva
  never deletes the webhook (it belongs to something else) and retries every five minutes; a rejected
  token waits until it changes.
- **In**: text goes to the brain as `[<time>] [telegram] <text>` (queued before notices while the brain
  is busy). Photos, videos (`video`, `video_note`, `animation`, and `video/*` documents) and other
  documents are saved under `<data>/telegram/files/` and their path is given (`read_file` shows an
  image; videos get `(video saved at <path>)`, `(video note saved at <path>)`, or
  `(animation saved at <path>)` with any caption preserved). Downloads respect Telegram's 20 MB Bot
  API `getFile` limit (`Telegram.maxDownload`): larger attachments skip downloading and pass a clear
  limit note to the brain alongside any caption. Voice notes, audio files and documents with an
  `audio/*` type are saved there too, decoded to 16 kHz mono (`afconvert`, which reads Ogg Opus on
  current macOS; `ffmpeg` for anything it can't; `app/lib/voice/audio_file.dart`) and transcribed by
  the mic's own Parakeet recognizer in the listener isolate, cut into utterances by a separate VAD
  and yielding between them so the mic is still heard. The brain gets `(voice note transcribed by
  speech recognition, so it may have recognition errors; audio saved at <path>) <transcript>` (with
  `Transcript:` after a caption), and its prompt says to read past recognition errors. A failed
  download or transcription, or audio with no speech, gets a short reply; stickers and locations get
  "not supported, write it".
- **Replies, quotes and albums**: when the user replies to a message on Telegram (`reply_to_message`,
  `external_reply`, or `quote.text`), Minerva prepends a brief `[replying to …]` context block with
  author, timestamp, attachment label (when there is no text), and trimmed content (preserving start
  and end so closing numbered questions survive). Selected quotes (`quote.text`) come first;
  multi-chunk bot answers are recovered in full from the bounded in-memory sent cache or from the
  matching assistant message in `Store` across restarts, and proactive proposals linked by
  `telegram_message_id` include their metadata. Messages from third parties, forwards, foreign bots,
  `via_bot`, `sender_chat`, or `external_reply` are wrapped in `Untrusted.quote('quoted message', …)`
  as data only. Consecutive album updates (`media_group_id`) share their reply block and arrive as
  one turn, and multiple Telegram messages queued while the brain is busy are delivered together in
  order.
- **Out**: a Telegram turn is not spoken (no TTS); its text goes to the chat as
  it is written, one message per text block (before each tool call and at the end), converted from
  Markdown to Telegram's HTML subset, split under 4096 characters (code blocks closed and reopened), and
  resent as plain text if Telegram rejects the markup. "typing…" shows while the brain works. The prompt
  section tells the brain to write (Markdown, as long as needed) and to leave the display alone.
- **Where proactive messages go**: worker reports, routines, webhooks and other notices (not something
  the user did) are tagged `[telegram]` and answered there when the user is away from the Mac
  (`Telegram.answersNotice`, decided when the notice reaches the brain, and only with a token and chat
  saved):
  - the last channel the user used is Telegram. A Telegram message makes it Telegram; speaking to
    Minerva (Mac or phone) or using the display makes it voice again. Not kept across restarts (it
    starts as voice);
  - or nobody hears the Mac: Minerva's window is closed (`DesktopWindow.open` false: the user closed
    the full view, or the app started hidden; it runs in the background without the mic and voice)
    and no phone is connected. The corner orb while Minerva works in other apps counts as open (the
    window is still the user's, they are at the Mac); the orb while a phone is connected answers on
    the phone by voice.
- **While muted** (the Mac's sound is off or at volume 0, see 5): nobody can hear Minerva. Every turn
  that would be spoken (worker reports, routines, webhooks, display actions…) is answered on Telegram
  instead, tagged `[telegram] [muted]` (`Telegram.turnTag`). The prompt says the display still works
  but may not be looked at. Nothing sent there is repeated when the sound comes back. Without a token
  and chat, what Minerva would say is held (`[muted: …]`) and told briefly when the sound comes back
  (an `[unmuted]` turn).
- **Interrupted turns**: a Telegram turn cut short (the user speaks to the Mac, stop, a new voice turn)
  still sends what it had written since the last tool, followed by "(cut short: the answer was
  interrupted)" (`telegramInterrupted`). Before 2026-12-08 `_stopTurn` dropped it, so a long answer
  written for a muted notice vanished when Jairo spoke at the Mac.
- **Voice at the same time**: a Telegram answer has nothing to talk over, so speech starting does not
  barge in; a real utterance stops it and the voice takes over.

## 4. Latency (measured)

Initial pre-v0 spike (removed from `spike/` once the real embedded MCP server shipped in `app/`). A recorded utterance is fed to the VAD in real time; Parakeet transcribes;
a **warm** Claude Code session (display MCP attached, default tools, no user settings) answers;
the first complete sentence goes to TTS. Times are from the real end of speech. Median of 4 prompts.

| Stage (from end of speech) | Opus + Piper | Sonnet + Piper | Opus + Supertonic |
|---|---|---|---|
| VAD closes segment (300 ms silence) | 440 ms | 440 ms | 437 ms |
| STT done | 590 ms | 583 ms | 555 ms |
| First text token | 1.6 s | 1.6–4.0 s * | 2.7 s |
| **First voice ready** (when the model speaks first) | **1.8 s** | **1.8 s** | **3.5 s** |
| Display tool call starts streaming | 1.9 s | 1.5 s | — |
| Display tool call executed | 5.0 s | 3.4 s | 5.0 s |
| Turn done | 6.3 s | 4.1 s | 5.8 s |

\* The model does not always speak first: in some runs it called `show` first and spoke at the end,
pushing first voice to 4–6 s. Runs vary ±1 s between repeats.

Other numbers:
- Cold start (spawn → first answer): ~2 s. The app spawns the session at launch and keeps it warm.
- Text-only turn (no tools at all): first sentence 0.8–1.4 s with warm Opus/Sonnet.
- TTS adds ~0.1 s (Piper) or ~0.5–0.6 s (Supertonic) for the first sentence.
- **Live test** (`spike/live.py`: the maintainer's real voice, MacBook mic and speakers, Opus, Supertonic, no
  tools, 0.4 s end-of-turn silence): first voice **1.8–2.7 s** after the end of speech in 11 of 12
  turns, worst 3.7 s; STT 0.46–0.74 s.

### Mitigations built into v0

1. **Earcon** at VAD end (< 50 ms) so the user knows they were heard.
2. **Thinking strip**: a small live line showing what Claude Code is doing, from stream events
   ("Searching the web…", tool names mapped to labels in the UI language, see 7.1).
3. **Progressive display**: render the `show` call from `input_json_delta` while it streams
   (partial-JSON parse), instead of waiting ~2–3 s for the complete call. This targets the biggest gap.
4. **Speak first**: system prompt rule plus a one-shot example; measure the hit rate. The app cannot
   reorder it (the tool runs before any later text arrives), so this is prompt tuning only.
5. **Sentence-level TTS**: speak each sentence as soon as it is complete; keep synthesis one sentence
   ahead of playback.

## 5. Turn-taking

Tested live on the Mac with `spike/live.py` (real mic, speakers, Opus): works full-duplex with voice
barge-in.

- **Full-duplex with echo cancellation.** Audio runs through macOS voice processing: an
  `AVAudioEngine` whose input node has `setVoiceProcessingEnabled(true)`. Capture **and** playback
  must go through the same engine, because the canceller needs the speaker signal as its reference;
  so TTS is played by this engine, not by a separate audio player. Measured: while a 9 s sentence
  played on the MacBook speakers, Silero VAD flagged 0 of 289 windows as speech.
  Spike helper: `spike/audioio/` (Swift CLI; the v0 app turns it into a small macOS plugin).
  - Gotcha: touch `engine.outputNode` / `mainMixerNode` **before** enabling voice processing, or the
    output unit fails to initialize (`-10875`).
  - The voice-processed input reports 9 channels at 48 kHz on an M1 Pro; channel 0 is the processed
    mic. Resample to 16 kHz for VAD/STT.
  - Gotcha: the system **stops the engine** on a configuration change (output device, sample rate,
    another app taking the voice-processing unit…). Buffers scheduled with `.dataPlayedBack` then
    never complete and `player.play()` on a stopped engine is a silent no-op, so the playback `idle`
    never came: on 2026-12-08 `audio.isPlaying` stayed true from 10:28 to 12:11, `busy` with it, and
    every Telegram message, worker report and webhook waited in `_drainNotices` (Jairo: "Minerva
    doesn't answer on Telegram") until the phone joined and `audio.stop()` cleared it. Now
    `VoiceAudio` observes `AVAudioEngineConfigurationChange` (rebuilds the engine and drops the
    queue with an `idle`; a second change within 3 s only drops), `play` restarts a stopped engine
    (or drops with an `idle`), and `NativeAudio` keeps a **watchdog**: `idleGrace` (5 s) after the
    queued voice should have ended with no `idle`, it logs `audio: no idle from the engine…`, takes
    it as idle and stops the native player.
- **Adaptive ambient noise floor (`NoiseFloorGate`, `lib/voice/noise_floor.dart`).** Placed in the
  live mic pipeline right before Silero VAD (`Listener.vadThreshold = 0.55`, `endSilence = 0.4 s`,
  `minSpeechDuration = 0.25 s`, `maxSpeechDuration = 30 s`; applies identically to Mac and Android
  mic streams). Continuously estimates background RMS on non-speech frames (`!vad.isDetected()`,
  frozen while speaking so AGC gain dips never corrupt it) using a rolling 20th-percentile window
  (48 frames ≈ 1.5 s) plus asymmetric EMA (`downAlpha = 0.12` fast drop when the room gets quiet,
  `upAlpha = 0.08` slow rise on sustained room noise), clamped to `[0.0015, 0.035]` so quiet rooms
  capture soft speech and constant loud noise/music never makes Minerva deaf. Frames below the
  hysteresis thresholds (`openRatio = 2.2` / `minOpenMargin = 0.0035`, `closeRatio = 1.45` /
  `minCloseMargin = 0.0018`) hold open for `hangoverFrames = 4` (~128 ms) to preserve word endings
  and then fade smoothly to zero so steady room noise closes utterances promptly instead of holding
  Silero VAD open (raw audio stays in `history` for `preRoll`).
- **Voice barge-in.** The mic is always listening. If the VAD sees 0.3 s of continuous speech while
  the assistant is thinking or speaking: stop playback, drop queued sentences, send the stream-json
  `interrupt`. The new utterance becomes the next turn. Partial answers stay on the display.
- **Mid-sentence pauses (continuation merge).** End of turn is 0.4 s of silence, which sometimes
  splits a sentence at a natural pause. If the user resumes talking before the answer is audible,
  or within 2 s after it started, the barge-in is treated as a continuation: the previous transcript
  and the new one are merged and sent as one turn. Latency stays low and split sentences are fixed;
  tested live.
- **Activation & mic-only mute**: Minerva listens while the window is open, unless the user
  mutes the microphone with the **space bar** while the full view has the keyboard and they are
  not typing in a text field (a form's or the PIN's; a web page in an `html` view gets its keys
  natively), `⌘⇧M` (also while typing), a **click on the orb** (the middle orb, or the corner orb
  under a view: `_OrbTap`, a round hit area the size of the visible orb, `OrbLayout.orbSize`, so
  the dark around it, the board's cards and the view keep their clicks; `MainView.orbTapKey`),
  a **click on the floating overlay orb** (§3.8, its double click opens the full view), or the menu
  bar / orb context menu (`Mute microphone`). All of them are the same toggle (`toggleMicMute`).
  There is no mute button (removed on 2026-12-04 at Jairo's request; the space bar is back, as
  before cce2e87). The keys and the full view's orb click are off while the window is the orb and
  on the phone (`MainView.micKeys` = `ready && panelShown`). **On the phone** the mute is the same
  one (it also drops the phone's mic): a tap on its orb or on the "Micro silenciado · toca para
  activarlo" note (`MainView.orbTap`, `micOffTap`) sends `mic_mute{on}` and the desktop applies it
  (before 2026-12-08 the phone's `toggleMicMute` did nothing, so a mute from the Mac's space bar
  could not be undone from the phone); key repeats and the space bar with
  modifiers are ignored
  (`_MicMuteKeys`, a `HardwareKeyboard` handler that never claims focus). Unlike output muting, mic mute (`micMuted`)
  stops accepting voice commands while **flushing any utterance already in progress** (`Listener.flush()`
  pads any trailing sub-frame samples, runs `vad.flush()`, transcribes active speech immediately without
  waiting for the 0.4 s end silence, and delivers the resulting `Utterance` to `_onHeard` before resetting
  wake-word state; if no speech was in progress, nothing is sent). Immediately after the flush, `Listener.setVadOnly(true)`
  switches the background isolate to **VAD-only polite mode** (echo-cancelled mic capture keeps running on
  Mac and phone without pulsing the amber orb, running Silero VAD only — zero STT, zero speaker ID, zero
  commands dispatched — and emitting `SpeechStarted` / `SpeechDropped`). On the phone, prior mic frames travel
  ahead of `mic_mute{on: true}` over the ordered link so tapping the orb mid-sentence flushes the phone's
  utterance before VAD-only mode starts. Minerva **keeps speaking politely** via TTS (worker reports,
  routines, webhooks and display turns still play aloud):
  - **Wait before speaking:** if somebody is talking (or spoke within the last 4.5 s) in the room when a
    reply or notice is ready, `_drainNotices` and `SpeechHold` (uncapped while `micMuted`) hold it until
    4.5 s (`mutedSpeechSilence`) of silence returns (normal unmuted wake-word mode stays at 0.6 s).
  - **Pause & resume on interruption:** if somebody starts speaking while Minerva is playing in `micMuted`
    mode, she **pauses immediately** (`AVAudioPlayerNode.pause()` on macOS, `AudioTrack.pause()` on Android
    via `pause`/`resume` protocol messages, suspending `NativeAudio`'s idle watchdog and queuing any
    incoming TTS chunks in `_pausedAudio`) without cancelling the turn, waits for 4.5 s of silence, and
    **resumes right where she left off** (leaving normal `micMuted == false` barge-in unchanged).
  The space bar again (or `⌘⇧M`, or a click on the orb) exits VAD-only mode (dropping any buffered muted
  speech so it is never transcribed), resumes any paused playback, and resumes normal listening immediately.
- **Muting = the Mac's volume**: while the Mac's output is muted or at volume 0, nobody can hear
  Minerva, so she is muted:
  - She doesn't listen and doesn't speak.
  - Her answers go to Telegram, or are held until the sound comes back (3.10).
  - The answer in progress is held rather than spoken into silence.
  - The status bar says to turn the volume up.

  Turning the sound back on unmutes her. Asked to be quiet, the brain sets the volume to 0
  (`osascript -e 'set volume output volume 0'`). Natively
  (`OutputVolume` in MainFlutterWindow.swift) CoreAudio property listeners watch the default output
  device (which one it is, its mute and its virtual main volume, or its channels' when it has only
  those), so nothing polls; a device without those controls (HDMI, some USB) never counts as silent.
  Not while a phone is connected: Minerva speaks there.
- **Configurable name, aliases and wake word mode** (`lib/voice/wake_word.dart`, `lib/app/wake_settings.dart`).
  Configurable from the status bar button (`WakeSettingsButton`, showing the assistant name) on the Mac and
  from Settings on the phone (`WakeSettingsDialog`), so multiple instances can share a room with distinct
  names and wake words:
  - **Assistant name / primary wake word** (`kv.assistant_name`, default `"Minerva"`): updates `WakeWord`
    matching, live STT hotwords (`Listener.setHotwords`), the brain's system prompt and `[settings]` notice
    (`buildSystemPrompt`, `identityPromptSection`, `languagePromptSection`), worker prompts, window/panel
    title (`assistantNameSetting`), and the PIN pad subtitle.
  - **Allowed aliases / variants** (`kv.wake_aliases`): editable chip list (accepting comma/semicolon/line-separated
    entries, plus quick-add chips from the last 6 short STT transcripts `recentHeard` so the user can add
    whatever local STT mishears for a custom name). Defaults to Minerva's 14 variants (`WakeWord.defaultMinervaAliases`)
    when the name is `"Minerva"` and empty for custom names.
  - **Wake mode** (`kv.wake_mode`: `auto` default, `on` always, `off` never): `on` always requires the wake
    word (recommended when two assistants share a room), `auto` enables it when another voice is heard.
  sherpa-onnx has no Spanish keyword spotter, so `WakeWord` matches the transcript: while active, an
  utterance from the mic (the Mac's or the phone's) reaches the brain only when it starts with the
  configured name or one of its aliases (case, accents, v/w=b, silent h, doubled letters squeezed, up to
  2 filler words before it); the name is stripped. Anything else is dropped silently: no reply, no barge-in,
  nothing sent. The wake word alone lets the next utterance within 8 s through. Whenever the name/alias is
  heard (alone or before an order, in any mode) the *wake cue* replaces the earcon: the orb flashes
  (`PresenceSignal.cue`, sent to the phone as `state.cue`, a counter) and a discreet 110 ms two-note beep
  (880 → 1320 Hz, quieter than the voice) plays once the utterance ended. For `"Minerva"` with its default
  aliases, 1-edit phonetic matching (plus `_notName` exclusions for real words like "mierda", "hierba",
  "me enerva", "minería", "mineral") and `_heardAlone` (English/Finnish short-clip guesses when aliases
  are non-empty) also apply; custom names ≥ 5 letters allow 1-edit prefix-preserving slips (excluding `+s`
  plurals) alongside explicit configured aliases. The name is still only detected after the end of the utterance
  (0.4 s of silence plus the transcription, ~0.6–0.8 s). An addressed utterance interrupts Minerva once it is
  transcribed (no barge-in at speech start while the mode is active). Telegram, webhooks and display
  taps are not affected. While it is active the orb turns blue (`PresenceSignal.wake`, Mac and phone).
  Modes: off, always, and **by voice**: speaker identification turns the mode on while someone else is
  talking:
  - Each utterance of 1 s or more with intelligible words (`WakeWord.hasWord`) gets a speaker embedding
    (CAM++, see 3.2) in the listener's isolate, compared by cosine with the owner's profile
    (`lib/voice/voice_profile.dart`): the running mean of their embeddings in `voice_profile.json` in
    the data directory (mode 600; never in git, never sent anywhere). The first 5 utterances of 1.5 s
    or more enroll it (each one must already resemble the others); after that, clear matches (≥ 0.55)
    of 1.5 s or more keep refining it (weight capped at 50, so it follows the voice over time). Phone
    utterances keep a separate channel mean (`phone` in `voice_profile.json`, active once 3 verified
    phone samples ≥ 1.5 s are learned from ≥ 0.55 matches or biometric confirmations, scored as
    `max(mac, phone)` while on the phone) so the phone's voice-communication audio path neither drifts
    the Mac profile nor suffers channel mismatch.
  - A clear non-match (< 0.40, or < 0.25 for short 1.0–1.5 s utterances) turns the mode on (`foreignVoice`,
    `wakeMode == WakeMode.auto && _foreign`); it goes off after N minutes without another one (`kv.wake_timeout`,
    read at launch, default 1). While active on the Mac (`MainView` idle pill `"Soy yo"` / `"It's me"`,
    corner orb icon button, and `OverlayOrb` bottom button) or the phone remote (`state.foreign`), a
    fingerprint button appears (only in this blue mode, hidden when muted or on the PIN pad) so the owner
    can tap to run the existing Touch ID / phone biometrics / PIN confirmation (`confirm_owner` from the
    phone, `Assistant.confirmOwner`): on success it exits blue mode (`_setForeign(false)`), calls
    `VoiceGate.confirmOwner` (clearing recent foreign sightings and granting trust), and restores owner
    level 3. In between
    is unsure and changes nothing. Measured with macOS voices: the same voice 0.6–0.97, different ones
    mostly below 0.3, two similar Spanish female voices up to 0.5.
  - Speech heard while Minerva speaks is not judged (it may be its own echo). To enroll again, delete
    `voice_profile.json` while Minerva is closed.
  - Limits: the first utterance from someone else can still barge in before the mode turns on; on a
    newly paired phone, the first 3 verified owner samples still start from the Mac profile; no model
    or a failed one leaves the mode off (the reason is logged).
- **Who is speaking: voice levels** (always on once the owner's voice profile is enrolled; no
  setting). Every utterance said by voice, not only the wake word, is checked against the owner's
  profile and the profiles of other voices, and what it may make Minerva do depends on the speaker's
  *level* (`lib/voice/voice_levels.dart`):
  - **0**: ignored without a word (no reply, no earcon, no cue). The default for unknown voices.
  - **1**: conversation and web search (the brain's own web tools); nothing private, no actions. Its
    own list of Minerva's tools is empty out of the box.
  - **2**: level 1 plus its own list, out of the box the display, video and reminders.
  - **3**: everything. The owner; also Telegram (the owner's private chat), the phone app's screen
    and events, the display taps, worker reports and webhooks (those keep their own limits).
  Levels add up. The owner changes the lists of 1 and 2 with `voice` action `level_tools` (kv
  `voice_level_tools`); the `voice` tool and `computer_use` (also `message_worker` to a computer-use
  worker) are level 3 only whatever the lists say.
  - *Other voices* (`lib/voice/voice_speakers.dart`): each clear utterance of someone else (≥ 1.5 s,
    owner score < 0.40) joins the profile it matches (≥ 0.55) or starts a new anonymous one ("voice 3",
    level 0). Running means like the owner's, in `voice_speakers.json` in the data directory (mode
    600, never in git, never sent anywhere), up to 40 (past it the anonymous level-0 one heard longest
    ago goes). Tool (level 3): `voice` with action `list` (number, name, level, samples, last heard),
    `name`, `level`, `merge`, `delete`, `level_tools`; a profile is named by number, name or `last`
    (the voice heard last), so "that voice is Ana, level 2" is `voice name last Ana` + `voice level
    Ana 2`.
  - *The whole utterance & live barge-in probes* (`lib/voice/speaker_id.dart`): calibrated across 10
    natural Spanish and English voices with CAM++, `shortForeignScore = 0.30` (below 1.5 s),
    `windowForeignScore = 0.28`, and `ambiguousMargin = 0.06` (a near-tie where the owner beats a
    competing profile scoring ≥ 0.40 by less than 0.06 becomes `unsure`). Windows of 1.5 s (hop 0.75 s,
    at most 10, spread evenly) are filtered to stretches with ≥ 0.65 s of active speech
    (`Listener.speechReferenceRms`, `Listener.windowHasSpeech`) and judged. An isolated unknown stretch
    (`odd.length == 1`) inside a longer owner utterance with ≥ 3 active windows becomes `unsure` (`level
    0`, `mixedWith: 'unclear stretch'`, always confirmed) instead of flagging a foreign voice; any
    matched profile or ≥ 2 unknown stretches get the least-trusted speaker's level, say `mixed with …`,
    and teach no profile. While the owner's profile is enrolled and Minerva is speaking, `Listener`
    emits mid-speech `SpeechVoice` embeddings (`Listener.shouldProbeAtFrame`: frames 10, 20, 30, then
    every 20 frames on a sliding window up to 1.5 s) and `Assistant` defers barge-in until
    `SpeakerId.identifyBargeIn` (`bargeInMinSeconds = 0.55`, `bargeInMatchScore = 0.52`,
    `bargeInForeignScore = 0.30`, side-effect-free) verifies an authorized speaker (owner or level
    1/2); level-0 / background voices neither stop playback nor pause queued sentences nor update
    profiles (`SpeakerId.identify(..., learn: false)` over active playback). The embeddings run in their own isolate while
    Parakeet transcribes (`Listener.identifySpeakers`, `_InOrder` puts transcripts and voices back in
    order, 3 s timeout), so they add ~0 ms after the transcript (measured 0–6 ms; before ~60 ms plus
    90–180 ms for the windows).
  - *Decisions* (`lib/voice/voice_gate.dart`):
    - owner (≥ 0.55) → level 3, never asked for a fingerprint;
    - another voice → its profile's level (unknown: 0 → ignored);
    - *unsure* (0.40–0.55, 0.25–0.55 below 1.5 s, or `mixedWith: 'unclear stretch'`) → confirmed first
      with the fingerprint or the PIN, then level 3. After a confirmation the owner is trusted 10 min
      for unmixed unsure voices, but only while no other voice was heard in the last `kv.wake_timeout`
      minutes (with others around or with a mixed `unclear stretch`, every unsure order is confirmed).
      Unsure is confirmed rather than ignored because it is mostly the owner far away, with a cold or
      on the phone's mic: ignoring would silently drop their orders, and each unmixed confirmation
      teaches the active channel's profile that voice;
    - too short to judge (< 1 s, "sí", "para") → with other voices heard in the last
      `kv.wake_timeout` minutes, the lowest level among them (0 → ignored); alone, level 3 when the
      owner was heard in the last 2 min or is trusted, else confirmed.
    While an order waits for confirmation, what other voices (or ignored ones) say does not join it.
    Utterances heard while Minerva speaks are not judged (echo) unless they cut her off.
  - *The brain is told* every voice turn's speaker after the timestamp:
    `[speaker: Ana, level 1, 0.78]`, `[speaker: owner, level 3, 0.91]`,
    `[speaker: voice 2, level 0, 0.24, mixed with owner]`, `… too short to judge`, `owner?, level 3,
    unverified (voice profile not ready)`; its system prompt explains levels.
  - *Enforced in code*: `Assistant._handleTool` checks `VoiceLevels.allows(turnLevel, tool)`. A tool
    beyond the turn's level asks for the owner's fingerprint (Touch ID / the phone's biometrics / the
    PIN, as below; once per turn, 60 s). Confirmed → the rest of the turn is level 3 and the tool's
    result says so; else the brain gets an error and says it can't do it. Not asked while another
    confirmation is on screen. A routine stores its creator's level (`routines.level`, DB v7) and
    its runs are tagged `; level N:` and run at it.
  - *How the owner confirms*: with the phone connected, the phone's biometrics (BiometricPrompt,
    `minerva/auth`), with "Use PIN" when a PIN is set and the PIN pad over its orb (the PIN goes over
    the E2E link and is checked on the Mac). Otherwise Touch ID (LocalAuthentication,
    `macos/Runner/Biometrics.swift`), with "Use PIN" as its fallback; no Touch ID (no sensor, lid
    closed) → the PIN pad on the Mac's screen (`lib/app/pin_pad.dart`). No fingerprint and no PIN → not
    taken (fail-closed), and Minerva says why. 3 wrong PINs, a cancel or 60 s without an answer drop
    the order ("I couldn't confirm it was you"). Once a held order is confirmed, each of its utterances
    of 1.5 s or more with `mixedWith == null` that scored below 0.55 is learned (`VoiceProfile.confirmed` on the active channel).
  - *The PIN*: 6–12 digits for a new one (4-digit PINs set before still work). It is part of Minerva's configuration, read at launch: only a
    PBKDF2-HMAC-SHA256 hash (20 000 rounds, 16-byte random salt) is kept, in `voice_pin.json` in the
    data directory, mode 600, never in git and never sent anywhere. It has no UI. To set or change
    it, run `dart run tool/voice_pin.dart` from `app/` (it asks twice, without echo; `--check` tests
    a PIN; `MINERVA_DATA_DIR` picks another data directory), then restart Minerva. 5 wrong PINs lock
    it for 5 min, twice as long each time it locks again (up to 24 h) until the right PIN is typed;
    the count and the lockout are kept in `voice_pin.json`, so a restart doesn't reset them.
  - *Limits*: no liveness check (a recording of the owner passes); an ultra-short authorized barge-in
    (< 0.55 s) waits until `Utterance` ends before cutting playback; a newly paired phone starts from
    the Mac profile until 3 verified phone samples are learned; thresholds were calibrated on 10 macOS
    natural voices (clean and with -10 dB competing speech), not yet across many real microphones. If
    the profile is not enrolled yet (or the model failed), immediate barge-in and level 3 remain as
    before.
- **Voice gauge**: after each utterance whose voice was judged (profile enrolled, ≥ 1 s) the full
  orb's three HUD bracket arcs fill with how sure Minerva is that it was the owner
  (`VoiceProfile.confidence`: a third per verdict, so the first arc is another voice, the second
  unsure, the third the owner), coloured by verdict: ice blue (owner), pale lilac (unsure), orange
  (another voice). It stays 6 s and fades; on the compact orb it is drawn on the base circle under the
  spectrum bars. The phone gets it in `state.voice {c, n}`.
- **Language-aware STT & wake-word arming** (`lib/voice/listener.dart`, `lib/voice/wake_word.dart`):
  Parakeet v3 has no native language parameter in sherpa-onnx, so short Spanish clips ("Minerva",
  "Sí") used to flip to English. Both transducer recognizers now run `modified_beam_search` with
  pre-tokenized weighted hotwords derived from the configured assistant name (`score = 2.0`) and
  editable aliases (`score = 1.0`, up to 24 variants ≥ 3 chars) via `Listener.hotwordsFor` /
  `Listener.encodeWeightedHotwords`, reloaded live on change (`Listener.setHotwords`). When Minerva's language is
  Spanish (`es`), `ModelStore` provides `sherpa-onnx-nemo-fast-conformer-transducer-es-1424-int8`
  (downloaded on demand if absent) and `Listener` routes segments ≤ 2.2 s directly through it,
  while longer segments run through Parakeet v3 (preserving English tech loanwords) with automatic
  fallback to FastConformer ES when `Listener.looksNonSpanish` detects a wrong-language decode.
  `WakeWord.take` ignores empty/punctuation-only transcripts instead of disarming a pending
  `"Minerva"`, accepts `"Hello"` as a greeting, and checks the 8 s arming window against
  `speechStart` (computed in `Assistant._onHeard` from `speechEnd - seconds`) so long commands
  spoken right after `"Minerva"` are not dropped while STT finishes.

## 6. Presence animation

When no view is shown (startup, after `clear`, or after a voice-only answer), the window shows a
full-screen JARVIS-style animation that reacts to sound. It is the app's "face".

- **Rendering: a fragment shader** (`app/shaders/presence.frag`, declared under `flutter: shaders:`
  in `pubspec.yaml`, loaded with `FragmentProgram.fromAsset`, drawn by a `CustomPainter` that sets
  uniforms every frame). Impeller is the renderer on macOS, so this runs on the GPU. A pure
  `CustomPainter` (`presence_fallback_painter.dart`) draws a simpler version of the same layout when
  the shader cannot be loaded.
- **Look: a holographic AI core.** From the inside out: a white-hot *nucleus*; a *plasma* ball of
  energy filaments; a *shell* of data points (a sphere of dots in rows, each row turning at its own
  rate, seen from the front and dimmer through to the back); one tilted amber ring per running
  background worker and no other ring around the shell (the three fixed gyroscope orbits with comets
  that used to circle it read as workers that did not exist, so they were removed on 2026-11-30);
  and a slightly tilted *HUD* plane with a
  ring of spectrum bars, a tick dial with a radar sweep, a data track, bracket arcs and drifting
  motes. Two colors on near-black (true black on the phone, for OLED screens): violet (`kPresenceAccent`) is Minerva's side, ice blue
  (`kPresenceAccent2`) is the input side.
- **States** (cross-faded, so a change never jumps):
  - *Idle*: everything slow and dim, the nucleus breathes.
  - *Listening*: the user's voice raises the spectrum bars and swells the shell's dot rows, in ice
    blue. In silence the bars rest as a thin dashed ring.
  - *Thinking*: dot rows spin against each other and fire at random, a scan sweeps the shell,
    chasers run around the HUD and the data track lights up. Everything goes
    faster with stream activity (text and tool deltas arriving).
  - *Speaking*: the nucleus and the plasma flare with Minerva's voice, ripples travel outward and a
    voice contour blooms around the shell; the bars turn violet.
  - *Muted* (the Mac's sound off or at 0): both colors fade to red.
  - *Mic muted* (space bar / `⌘⇧M` / click on the orb / menu; Minerva still speaks): accents fade
    to warm gold-amber / dim bronze (`kPresenceMicMutedAccent` `#FFC23D`,
    `kPresenceMicMutedAccent2` `#8A6D3B`), on the full view's orb and the floating one alike. Red
    is only for output *Muted* (the Mac can't be heard, a different state): Jairo asked on
    2026-12-04 for a color that can't be confused with it (it was rose-magenta before, too close
    to red). The orb rests in *Idle* unless thinking or speaking, and output *Muted* wins over it.
  - *Wake word mode active*: both colors fade to blue (mic mute and output muted win over it).
  - *Background workers*: each running worker gets an amber ring of its own around the shell,
    with a satellite travelling along it (up to eight; past that newer workers
    wait for a ring). A new ring grows out of the shell; when its worker ends it flares, widens and
    fades. The rings are spread (headings by the golden section of a half turn, tilts alternating
    flat and steep) and precess together, so they stay spread. No worker, no ring: with none running
    nothing circles the shell between it and the spectrum bars (tested on the fallback painter).
- **Compact orb** (corner of a view, the always-on-top orb, the phone remote): the same core with
  fewer, larger dots and only the spectrum bars of the HUD, so it reads at 96 to 180 px.
- **Uniforms** (141 floats; the shader's header lists the indices): `uTime`, `uOrigin` + `uSize` (the
  painted square), `uPx`, `uLevel` (smoothed RMS, 0-1), `uBandsLo`/`uBandsHi` (8 spectrum bands),
  `uState` (idle / listening / thinking / speaking weights), `uAccent`, `uAccent2`, `uSpin`
  (rotation phase that runs faster while busy), `uActivity`, `uCompact`, and the orientation of
  every moving part, computed once per frame in Dart (`PresenceFrame.advance`): the shell's rotation
  matrix and the inverse screen projection of the HUD plane; per worker ring
  (`vec4` uniform arrays of eight) its projection, its satellite, how lit it is and its flare; and
  `uVoice` (the voice gauge's fill and visibility) with `uVoiceColor`.
- **Audio sources**:
  - *Speaking*: level and FFT of the TTS samples, computed in Dart from the PCM we hand to the native
    audio engine and aligned with the engine's playback position, so the animation follows the voice
    that is actually playing. (Playback cannot use `flutter_soloud`: it must go through the
    voice-processing engine for echo cancellation, see §5.)
  - *Listening*: RMS and a small FFT (512 samples) computed in Dart from the mic PCM stream we
    already read for VAD.
  - *Thinking*: no audio; a procedural pulse plus a sweep whose speed follows stream activity
    (text and tool deltas arriving).
  - *Idle*: slow breathing.
  Values are smoothed with attack/release envelopes so motion feels organic, not jittery.
- **Transitions**: when `show` arrives, the presence shrinks into a small orb in the status bar
  (it keeps reacting to the voice there) and the view fades in; on `clear` it expands back.
- **Cost.** The orb is on screen all day, so it is built to be cheap, three ways:
  - *Analytic shader*: no ray marching and no loops. The shell is one `sqrt`, the worker rings and
    the HUD are 2x2 projections, each part is skipped outside its own radius and all trigonometry that
    is constant across a frame is done in Dart.
  - *Small painted area*: the shader runs only on a square around the orb (`PresenceView.orbRect`,
    0.8 of the window's shortest side), not on the whole window. The background is a plain rect.
  - *Capped frame rate*: 30 fps while calm (idle, or listening in silence; 20 fps for the small
    orb), 60 fps while there is voice, thinking, speaking or a fade. The loop is a one-shot timer
    plus a single frame callback, not a `Ticker`: an active ticker makes Flutter composite at the
    display's rate (120 Hz on ProMotion) even when nothing repaints. It stops while `TickerMode` is
    disabled (window hidden).
  Measured on an M1 Pro (window 1352x848 at 2x, 120 Hz display, release build, `powermetrics`): GPU
  power about 0.3 W full-window while calm and 0.6 W while busy, against 8.5 to 11 W (GPU pinned
  at 100%) for the first version of the orb, a ray-marched full-window shader. What is left is
  mostly the cost of presenting a frame, which is why the corner orb costs about the same as the
  full one: lower the frame rates before touching the shader.
- **Preview**: `lib/presence_preview.dart` is a separate entrypoint that shows the orb in every
  state with a synthetic voice, in every layout (full, corner, always-on-top disc, and a sheet with
  all states at the compact sizes). Use it to work on the shader and to measure it:
  `flutter run -d macos -t lib/presence_preview.dart` (keys and environment in its header).

## 7. UX

- Full-window display, no chat. Bottom: mic state, thinking strip, last transcript (fades).
- **One view at a time**: every `show`, `form`, `video`, `html` or `graph` replaces what is on screen; there
  is no history of previous views.
- **Home button**: while a view is on screen (`show`, `form`, `video`, `html`), a small, discreet
  home button appears at the bottom-left of the status bar (after the usage rings, so it never
  covers the view or changes its size or overflow). Tapping it clears the view and returns to the
  idle screen, syncing with the phone/desktop (`home` / `clear`) without telling the brain.
- **Mic muted note (no button)**: the space bar / `⌘⇧M` / a click on the orb / menu mute only
  the mic (see §5). While it is muted the status bar shows a passive amber `mic_off` note
  (`StatusBar.micMutedKey`, `kPresenceMicMutedNote` `#FFD27A`): "Mic muted · space to unmute" on
  the Mac, "Mic muted" where the keys are off (phone), an icon with a tooltip on narrow windows,
  nothing when output is muted (its own red note wins). The floating overlay orb shows a small
  amber `mic_off` badge that is only a sign (a click anywhere on the orb, badge included, unmutes).
- **No scrolling**: one view = one screen; views are kept short.
- **Board around the orb**: while nothing is shown on the display, `ProjectsPanel` floats around
  the orb (`OrbLayout` in `main_view.dart`, keeping the visible `0.6 * shortestSide` orb clear) and
  never scrolls:
  - **Projects in up to two columns** (`Workers.projectsBoard`, up to 60: running projects first,
    then idle projects by latest worker time matching the card's status tick, falling back to
    `project_status.updated` when a project never had a worker, then alphabetically — shared with
    the phone's `SentProjects.idleProjects` via `ProjectInfo.compareIdle`): when
    all fit in one column at `ProjectDensity.full`, only the left column is used; when more exist,
    `ProjectsPanel.layout` distributes them cleanly across both left and right columns (balancing
    heights and stepping `full` → `snug` → `line` until all fit, leaving out only the least recent
    past two `line` columns with a `"+N más"` line counted in the height).
  - **Multi-line rich project status & integrated active worker info** (`ProjectCard`, `ProjectStatusText`):
    - Idle project: name, optional status icon + relative time, and a two-view body separating
      metrics (`stats`) from latest activity (`status`):
      - Collapsed: permanently shows up to 2 lines (`ProjectCard.collapsedMaxLines = 2`, never
        stepping down to 1 line or inline truncation) of `stats` when set (`project_status.stats`,
        synced to mobile via `SentProjects`), otherwise up to 2 lines of `status`
        (`project_status.status`, else distilled from the latest finished worker's result/progress,
        else the README's first line). `ProjectsPanel.layout` steps padding/gaps cleanly from `full`
        → `snug` → `line` while keeping 2 collapsed lines throughout; mobile `RemoteProjectsPage`
        uses `full` with `statusMaxLines: 2`. Each card shows the project's custom Material icon
        (`ProjectIcons.resolve(p.icon)`, defaulting to `Icons.folder_outlined`).
      - Expanded (hover on macOS or tap/click, coordinated accordion-style via `ProjectCardExpansion`
        across both desktop columns and the mobile list so at most one card is expanded at a time):
        cards with `stats` are always expandable to show compact `stats` on top (separated by a
        hairline) above the full `status` (`maxLines: null`); cards without `stats` expand whenever
        `status` overflows (`AnimatedSize` + `Scrollable.ensureVisible`).
    - Rich inline status markup (`ProjectStatusMarkup` in `app/lib/app/project_status_text.dart`):
      supports native Unicode emojis, Material vector icon shortcodes (`:users:`, `:people:`,
      `:sales:`, `:euro:`, `:up:`, `:down:`, `:live:`, `:check:`, `:warn:`, `:star:`, `:rocket:`),
      and inline Minerva theme color tags (`[green]`, `[red]`, `[amber]`, `[blue]`, `[accent]`,
      `[muted]`), remaining 100 % backwards-compatible with plain text.
    - Active project: each running worker gets its own individual card with an amber border
      (`ProjectsPanel.expand` on both desktop and phone, so multiple concurrent workers in the same
      project are never collapsed into `+N más`) showing its own spinner + elapsed time, worker title
      (with a screen icon for `computer_use`), fading 2-line progress note, and model in `full`
      (~113 px), or header + 1-line title/model + 1-line fading progress note in `snug` (~68 px).
      Active worker cards never go below `snug`.
    - Card heights are calculated from fixed font sizes and line heights (times text scale, rounded
      up per paragraph); widget tests check rendered cards are never taller at scales 1.0 and 1.3
      and never overlap the orb.
  - **Temporary top strip for ad-hoc workers** (`AdHocWorkersStrip` in `workers_panel.dart`,
    `Workers.adHocBoard`): workers that do not belong to a project (`computer_use`, loose tasks, or
    folders outside `projects/`) appear temporarily centered above the orb while running and for 3
    minutes after finishing, then fade out. `AdHocWorkersStrip.layout` fits up to 3 cards
    horizontally (plus a `"+N más"` chip) and adapts vertically (`detailed` ~74 px, `compact` ~50 px,
    `line` ~30 px) to the room above the orb. In narrow windows (< 600 px or < 200 px per side),
    side project columns hide, the top ad-hoc strip remains above the orb when there is vertical
    room, and the status bar shows running worker counts.
- **Ordinals**: every selectable item gets a visible number; `get_state` reports them so the agent can
  resolve "la segunda", "el último", "ese".
- Settings: name/wake word/aliases/mode (`WakeSettingsButton` / `WakeSettingsDialog`), provider and model
  (with fallbacks), language, voice (`VoiceButton` / `RemoteSettingsPage` — Supertonic 3's 10 voices F1–F5 / M1–M5,
  persisted in `kv.voice`, default F2 `defaultVoice`, applied live to `Speaker.voice` and synced per host to the phone)
  and phone pairing. Nothing else has a button:
  - Voice confirmation and PIN: see 5.
  - Credentials (3.9), webhooks and MCP servers (3.4) are handled by Minerva through her tools.

### 7.1 Language

Minerva follows the OS language unless the user picks one: the language button in the bottom bar
(System / English / Español), or by voice through the brain's `set_language` tool. The choice is
stored in `kv.language` (absent = follow the OS) and applies at once to the UI, the voice, speech
recognition, the native menus and the brain (told with a `[settings]` notice; its prompt has it from the next start).
When the user changes it on macOS, it is also saved as the app's own `AppleLanguages` (the per-app
language of System Settings), so the menu bar and the system dialogs follow from the next launch;
"System" then reads the user's languages for all apps (`systemLanguages` over the `minerva/window`
channel), not the app's own. Startup never writes it, so a per-app language set in System Settings
stays.

- **UI**: Flutter gen-l10n, `app/lib/l10n/app_en.arb` (template) and `app_es.arb`. The locale is
  the setting's, else the first OS language the app has (macOS: the preferred languages; Android: the phone's locales),
  else English (`resolveLocale` in `lib/l10n/l10n.dart`). Code without a `BuildContext` (activity
  labels, webhook and pairing notes, errors, display chrome, the vault's credential
  form) uses `strings`, which resolves the same locale. Activity status lines are not spoken by TTS
  (only real replies and errors are spoken, while the orb shows thinking/speaking). The phone UI
  follows the phone; the activity state it receives comes from the Mac, in the Mac's language.
- **Native**: macOS menu bar item and main menu in `macos/Runner/{en,es}.lproj`
  (`Localizable.strings`, `MainMenu.strings`), the microphone prompt in `InfoPlist.strings`
  (`CFBundleLocalizations` = en, es). Android has no texts of its own besides the name.
- **Voice**: Speech recognition (`Listener.setLanguage`) follows `speechLanguage` immediately on
  launch and whenever `setLanguage` runs: Spanish (`es`) pairs Parakeet v3 with FastConformer ES
  for short utterances and wrong-language fallback (downloaded in the background if not yet
  present), while other languages unload the specialist and use Parakeet v3 directly. Supertonic 3
  does not detect language: each
  sentence is synthesised with a language code. Replies use the setting's language, else the OS
  language when Supertonic has it
  (31 languages, `speechLanguages`), else English; the app's own spoken lines (errors, notices) use the UI
  language. `Speaker.cleanForSpeech` only strips markdown and emoji, so nothing in it is
  language-specific; numbers and symbols are written out by the brain ("write numbers the way they
  are said").
- **Brain**: the system prompt stays in English; a "Language" section tells it Minerva's language to
  reply in (unless the user speaks another one) and the reminder phrase ("Te recuerdo" / "Just a
  reminder"). Workers write their reports in the same language.

### 7.2 Usage rings

The start of the status bar (desktop and phone; the phone gets the desktop's readings in a `usage`
message) has a dial per provider: its logo and two rings, the plan's five hours outside and its week
inside (`hasRing`); a model's own week and windows of other lengths are only in the dial's card.
`app/lib/usage/usage_rings.dart` draws them, the same code on both.

- **Fill** = what is left (full with the whole limit, emptying as it is spent).
- **Color** = the **projection**, never what is left (a deliberate rule): the
  percent the limit would reach by its reset at the pace so far (`UsageWindow.projectAt`,
  `UsageProjection.percent`). Clear steps (`paceColor`): **green** up to 70 %, turning **yellow**
  by 85 % and yellow up to 100 % (it lasts, if only just); **orange** from 100 % to 105 % (it runs
  out right at the reset); **plain red past 105 %** (it runs out before the reset) and when it
  already ran out. Spending less than the limit is never orange or red. In the first tenth of a
  window, or without a reset time, the pace means little and what is spent stands in for it.
- **Several limits**: each dial ring takes the worst projection of its own limit and of the
  provider's limits without a ring, each counted on the ring closest in length (`dialRings`), so the
  small dial never looks better than the provider's worst limit. Exception: **Antigravity's dial
  tracks Gemini only** — scoped third-party groups (Claude/GPT, etc.) do not tint its rings and are
  inspected in the detail card.
- The card (hover, or tap on the phone) shows each limit's ring, percent left and outlook line, all
  in its own projection's color.

## 8. v0 scope

In:
- macOS desktop app (Flutter), single window.
- Claude Code session manager (spawn, warm, stream-json, interrupt, restart on crash).
- Local VAD + Parakeet v3 STT + Supertonic 3 TTS, sentence streaming.
- Native macOS audio plugin (voice processing: echo-cancelled capture + playback).
- Full-duplex with voice barge-in and continuation merge; earcon; thinking strip.
- Embedded MCP with `show`, `update`, `form`, `video`, `clear`, `get_state`, `snapshot`, plus the host
  tools (§3.5), which run without confirmations (the prompts carry the safety rules).
- A2UI rendering via genui with high-level catalog items; progressive rendering of `show`.
- One view at a time (each replaces the last); ordinals for voice selection.
- Presence animation (fragment shader) reacting to mic and TTS audio, with the shrink-to-orb
  transition when a view is shown.
- First-run model download with progress.
- Persistent, auto-compacting conversation; memories, history search, skills, background workers and
  routines (§3.6).

- Android phone remote through the relay (§3.7).

Out (later):
- iOS phone remote.
- 3D (`flutter_scene`), charts, webviews/YouTube.
- Windows/Linux builds.
- Routines that run while the app is closed (a launch agent).

## 9. Decisions

1. Repo `kidandcat/minerva`, public, **MIT** license.
2. Default voice: **Supertonic 3** (no phonemizer, so no GPL espeak-ng dependency). Piper/Kokoro stay
   possible later as an opt-in that uses a user-installed espeak-ng.
3. Default model alias: **`opus`**; the user can pick any model Claude Code offers (see 3.1).

## Appendix: spike

`spike/` holds the throwaway audio and latency scripts (Python + sherpa-onnx 2.0.3 wheel, same native
library as the Dart package): `claude_latency.py`, `bench_audio.py`, `bench_tts2.py`, and `live.py`
(live mic → Claude → speakers loop with barge-in) with its Swift audio helper `audioio/`
(build: `swiftc -O spike/audioio/main.swift -o spike/audioio/audioio`).
Models go to `spike/models/` (git-ignored).
