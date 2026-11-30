# Contributing to Minerva

Thanks for helping. Minerva is small and moves fast, so a short issue before a large change saves
everyone time.

## Setup

You need macOS with Xcode, [Flutter](https://flutter.dev) stable (CI uses 3.47.1), Go ≥ 1.25 for the
relay and the webhook helper, and at least one brain CLI signed in (Claude Code, Codex or Antigravity)
to try the app for real. See [Build and run](README.md#build-and-run).

```sh
cd app && flutter pub get && flutter run -d macos
```

Debug builds honour `MINERVA_DATA_DIR` and `MINERVA_MODELS_DIR`, so you can keep a test profile apart
from your real one.

## Before you open a pull request

```sh
cd app && flutter analyze && flutter test
cd relay && go test ./...
```

CI runs the same. Also:

- Keep changes focused; one change per pull request.
- Match the surrounding code: naming, comment density, and doc comments that say why, not what.
- Update [docs/design.md](docs/design.md) when behavior changes, and add a line under "Unreleased" in
  [CHANGELOG.md](CHANGELOG.md) for anything a user would notice.
- Tool descriptions are sent to the model on every turn and Antigravity drops tools past a shared
  budget: `test/mcp/tool_budget_test.dart` keeps them small. Keep new descriptions short.
- Never commit models, tokens, keystores, voice profiles, logs or personal data. The repo is public.

## Reporting bugs and ideas

Use the issue templates. For security issues, see [SECURITY.md](SECURITY.md).

## License

By contributing you agree that your contributions are licensed under the [MIT License](LICENSE).
