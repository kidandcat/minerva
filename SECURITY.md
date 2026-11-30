# Security policy

Minerva runs shell commands, reads files and controls the Mac and the phone **without asking for
confirmation**, on what a speech recognizer heard. Security bugs here can matter a lot, so reports are
very welcome.

## Supported versions

Only the [latest release](https://github.com/kidandcat/minerva/releases/latest) and `master` get
fixes. Versions before 1.1.0 lack the fixes of the November 2026 security audit (pairing confirmation,
signed webhooks, voice gate, PIN lockout and more): please update.

## Reporting a vulnerability

Please **do not open a public issue**. Report it privately through
[GitHub's private vulnerability reporting](https://github.com/kidandcat/minerva/security/advisories/new).

Include what an attacker needs (on the same network, a voice in the room, a crafted webhook or email,
a malicious MCP server, a compromised relay…), the steps to reproduce, and the impact. You should get
an answer within a week. Fixes are released as soon as they are ready, and you are credited in the
advisory unless you prefer otherwise.

## Scope

In scope, for example:

- Anything that lets someone other than the owner make Minerva act: voices below level 3, the phone
  link and its pairing, webhooks, Telegram, third-party text (emails, web pages, MCP results) reaching
  the brain as instructions.
- Secrets leaking out of the vault, the data directory or the log, or into prompts and tool results.
- The relay: reading or tampering with the end-to-end-encrypted phone link, or with webhook TLS.

Out of scope: the brain doing what the owner asked in their own voice (Minerva acts without
confirmations by design), attacks that need the owner's unlocked Mac account, and the providers' own
CLIs and services (report those to Anthropic, OpenAI or Google).

The design and threat model are in [docs/design.md](docs/design.md) (§3.5, §3.7, §3.9, §3.10).
