# Minerva app

The Flutter app behind [Minerva](../README.md): the macOS desktop assistant and, from the same code,
the Android phone remote.

```sh
flutter pub get
flutter run -d macos                 # development
flutter build macos --release        # build/macos/Build/Products/Release/Minerva.app
flutter build apk --release --target-platform android-arm64
flutter analyze && flutter test      # what CI runs
```

| Path | What it is |
|---|---|
| `lib/app/` | The app shell, the `Assistant` (turns, voice gate, tool routing), settings, PIN pad |
| `lib/brain/` | Brain sessions: Claude Code (`claude -p`), Antigravity (`agy acp`), Codex (`codex app-server`), fallbacks, idle compaction |
| `lib/mcp/` | The embedded MCP server, its tools, external MCP servers and their OAuth sign-in |
| `lib/voice/` | Wake word, speaker ID, voice profiles and levels, the PIN |
| `lib/display/` | The A2UI catalog the brain renders views with |
| `lib/remote/`, `android/` | The phone remote and phone control (accessibility service) |
| `macos/Runner/` | Native macOS code: audio with echo cancellation, biometrics, computer use |
| `shaders/presence.frag` | The presence orb |
| `tool/` | Install scripts (`install_macos_service.sh`, `reinstall_detached.sh`), the PIN tool (`voice_pin.dart`) and manual smoke tests against the real CLIs (`*_smoke.dart`) |
| `test/` | Unit and widget tests |

The design, with the reasons behind it, is in [docs/design.md](../docs/design.md).

`lib/store/legacy_data.dart` moves the data of the project's old name (DisplAI) on first launch; it does
nothing on a fresh install.
