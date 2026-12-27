# Cross-Platform Desktop Support Plan (Windows & Linux)

This document maps every macOS-specific dependency in `app/` and lays out a phased plan to bring
Minerva's desktop experience to **Linux** and **Windows** alongside **macOS** and **Android**,
without regressing macOS or Android.

---

## 1. Current Audit Summary

### 1.1 Pure Dart & Plugin Compatibility (`app/pubspec.yaml`)

| Dependency | macOS | Android | Windows | Linux | Notes |
|---|---|---|---|---|---|
| `sherpa_onnx` (`^2.0.3`) | ✅ | ✅ | ✅ | ✅ | Local Silero VAD, Parakeet TDT v3 STT, Supertonic 3 TTS, 3D-Speaker CAM++ ship native libs for all four platforms. |
| `sqlite3` (`^3.9.2`) | ✅ | ✅ | ✅ | ✅ | Native FFI works on all platforms (Linux needs `libsqlite3-dev` at build / `libsqlite3` at runtime). |
| `path_provider` (`^2.1.6`) | ✅ | ✅ | ✅ | ✅ | `path_provider_windows` / `path_provider_linux` already resolve `%APPDATA%` / `~/.local/share`. |
| `cryptography`, `http`, `mcp_dart`, `genui`, `a2ui_core`, `qr_flutter` | ✅ | ✅ | ✅ | ✅ | Pure Dart. |
| `video_player` (`^2.14.1`) | ✅ | ✅ | ✅ (`video_player_win`) | ❌ | Needs a Linux video backend (e.g. `media_kit` or `video_player_media_kit`) or clean fallback. |
| `webview_flutter` + `webview_flutter_wkwebview` | ✅ | ✅ | ❌ | ❌ | Used by `DisplayHtml` and `DisplayGraph`. Guarded in Dart with a safe fallback panel when `WebViewController` has no backend; needs WebView2 (Windows) and WebKitGTK (Linux). |
| `mobile_scanner`, `camera` | ✅ | ✅ | — | — | Only used by the Android remote; desktop runners ignore them cleanly. |

### 1.2 Dart Host Primitives (`lib/app/host_platform.dart`) — **Completed (Phase 0)**

All hardcoded POSIX/macOS CLI assumptions in Dart have been abstracted behind `HostPlatform`:

- **Home & paths**: `HOME` vs `USERPROFILE` / `HOMEDRIVE+HOMEPATH`, drive-letter & UNC absolute paths, `~/` & `~\` expansion.
- **Command shell**: `/bin/zsh` (macOS) vs `$SHELL` / `/bin/bash` / `/bin/sh` (Linux) vs `pwsh.exe` / `powershell.exe` (Windows) in `CommandTools` and `Routines._runCheckScript`.
- **Vault env substitution**: `Vault.commandWithEnv(..., powershell: Platform.isWindows)` supports PowerShell `$env:MINERVA_VAULT_N` expansion alongside POSIX `${MINERVA_VAULT_N}`.
- **Executable lookup & login env**: `;` + `PATHEXT` + `%APPDATA%\npm` on Windows; `:` + `/snap/bin` on Linux; login-shell `env -0` on POSIX vs inherited env on Windows.
- **File permissions**: centralized `HostPlatform.restrictFile` / `restrictDirs` / `tightenTree` / `chmodStrict` across 12 modules (replaces 14 hardcoded `/bin/chmod` calls; safe no-op on Windows pending explicit ACL hardening).
- **Process tree kill**: `/bin/ps` + `SIGKILL` on POSIX vs `taskkill /PID <pid> /T /F` on Windows.
- **Clipboard, browser open, SHA-256, `.tar.bz2`, image resize, audio decode**:
  - Clipboard (`vault_save`): `pbpaste` (macOS), `wl-paste` / `xclip` / `xsel` (Linux), `powershell Get-Clipboard -Raw` (Windows).
  - Browser open (MCP OAuth): `/usr/bin/open` (macOS), `xdg-open` (Linux), `rundll32 url.dll,FileProtocolHandler` (Windows).
  - SHA-256 (`ModelStore`): `shasum` (macOS), `sha256sum` (Linux), pure-Dart streaming `Sha256` fallback (Windows / minimal Linux).
  - `.tar.bz2` extraction: `/usr/bin/tar` (macOS) / `tar` (Linux & Windows 10/11 built-in `bsdtar`).
  - Image read (`CommandTools._readImage`): `sips` (macOS), `magick` / `convert` / `ffmpeg` + raw PNG/JPEG fallback (Linux/Windows).
  - Audio file decode (`AudioFile`): `afconvert` guarded to macOS; `ffmpeg` on all desktop OSes.
- **Claude usage**: `/usr/bin/security` Keychain lookup guarded to macOS; Linux and Windows read `~/.claude/.credentials.json` directly.
- **Webhooks & HFP**: `minerva-webhooks.exe` helper resolution on Windows; `ttyACM` prefix for Linux USB-CDC ESP32 boards and `COM*` env override handling on Windows.
- **Graceful channel fallbacks**: `DisplayHtml` renders a fallback card without crashing when no WebView backend exists; `ComputerTools` and `CameraTools` catch `MissingPluginException` cleanly (and connected Android phone camera works without macOS `minerva/camera` `prepare`).
- **Runner scaffolding**: `app/windows/` and `app/linux/` CMake/C++ Flutter runners generated with `com.kidandcat.minerva` / `Minerva` metadata.

### 1.3 Native macOS Channels (`macos/Runner/*.swift`) — **Pending Native Port**

| Channel | Current macOS Implementation | Dart Fallback Today | Windows Target | Linux Target | Complexity |
|---|---|---|---|---|---|
| `minerva/audio` + `minerva/audio_events` | `MainFlutterWindow.swift` (`AVAudioEngine` Voice Processing IO: full-duplex 16 kHz AEC capture + playback queue + idle/mute/interruption) | App boots without local mic/speaker (phone remote, Telegram, workers still work) | WASAPI + Windows AEC (`AudioClient` / WebRTC AEC3) or shared C++ `miniaudio` + WebRTC AEC3 | PipeWire/PulseAudio (`module-echo-cancel` / `webrtc`) or shared C++ `miniaudio` + WebRTC AEC3 | **High (P0)** |
| `minerva/window` | `MainFlutterWindow.swift` + `AppDelegate.swift` + `SkyLight.swift` (transparent click-through overlay, hit-rects, floating orb, menu bar tray, `outputSilent` watcher) | Always-open standard desktop window (`MissingPluginException` caught) | Win32 layered window / `WS_EX_TRANSPARENT` hit-test + `Shell_NotifyIcon` tray + `IAudioEndpointVolume` mute watcher | GTK3 window + system tray (`libayatana-appindicator3` / SNI) + PulseAudio/PipeWire sink mute watcher; overlay orb on X11 (limited on Wayland) | **High (P1)** |
| `minerva/computer` | `ComputerControl.swift` + `GhostCursor.swift` (`ScreenCaptureKit`/`CGWindowList`, `AXUIElement`, `CGEvent` background input) | Returns clear error string | DXGI Desktop Duplication / GDI + UI Automation (`IUIAutomation`) + `SendInput` (note: background input without focus steal is limited on Windows) | X11 (`XGetImage` + `XTest` + AT-SPI2) and Wayland (`xdg-desktop-portal` ScreenCast + RemoteDesktop + AT-SPI2) | **Very High (P2)** |
| `minerva/keychain` | `Keychain.swift` (`SecItem*` login Keychain) | **Implemented** on macOS, Windows & Linux (`FileSecrets` 0600 fallback when unavailable) | **Done:** Credential Manager (`CredReadW`/`CredWriteW`/`CredDeleteW`) + DPAPI (`CryptProtectData`) in `windows/runner/keychain*` | **Done:** `libsecret` (`org.freedesktop.secrets` D-Bus, async) in `linux/runner/keychain*` | **Done** |
| `minerva/auth` | `Biometrics.swift` (`LAContext` Touch ID) | Falls back to phone biometrics or PIN pad | Windows Hello (`UserConsentVerifier`) | `polkit` / `fprintd` (optional; PIN + phone biometrics already cover it) | **Low (P2)** |
| `minerva/camera` | `CameraCapture.swift` (`AVCaptureSession` + CoreImage EXIF prepare) | Returns clear error; phone camera still works | Media Foundation (`IMFSourceReader`) + WIC | V4L2 (`libv4l2` / GStreamer / `ffmpeg`) | **Medium (P2)** |
| `minerva/image` | `ImageCodec.swift` (`CGImageDestination` PNG→JPEG) | Sends PNG as-is (`ToolImages.jpeg` catches exceptions) | WIC (`IWICBitmapEncoder`) or `stb_image_write` | `libjpeg-turbo` or `stb_image_write` | **Low (P1)** |
| `minerva/webview` | `MainFlutterWindow.swift` (WKWebView transparency + snapshot) | Skips transparency & snapshot cleanly | WebView2 (`ICoreWebView2Controller2::put_DefaultBackgroundColor` + `CapturePreview`) | WebKitGTK (`webkit_web_view_set_background_color` + `webkit_web_view_get_snapshot`) | **Medium (P1)** |

---

## 2. Architectural Decisions Needed Before Native C++ Work

Before writing native Windows/Linux runner code, four design calls should be confirmed:

1. **Audio & Echo Cancellation strategy (`minerva/audio`)**:
   - *Option A (Recommended)*: Shared C++ audio engine (`miniaudio` + WebRTC AEC3 / `webrtc-audio-processing`) compiled into both `windows/runner` and `linux/runner`, implementing the exact `minerva/audio` + `minerva/audio_events` channel contract. One DSP codebase, identical barge-in/echo behavior on Windows and Linux.
   - *Option B*: Platform-native AEC (`IAudioClient` + Windows Voice Effects / PipeWire `echo-cancel` node). Lighter binary, but inconsistent echo-cancellation quality across Linux distros and Windows audio drivers.
2. **Desktop Window & Floating Orb UX (`minerva/window`)**:
   - *Option A (Recommended)*: Ship Phase 1–2 as a **standard resizable window + system tray icon** (hide-to-tray, global hotkey to summon/mute, native output-mute watcher), then layer click-through transparent orb mode later where the compositor supports it (Win32 DWM and X11; Wayland restricts global positioning and click-through input regions).
   - *Option B*: Full transparent screen-covering overlay from day one (higher risk on Wayland & multi-monitor DPI scaling on Windows).
3. **Embedded WebView (`DisplayHtml` / `DisplayGraph`)**:
   - *Option A (Recommended)*: Adopt `flutter_inappwebview` (or conditional desktop adapters: `webview_windows` WebView2 on Windows + `flutter_linux_webview` / WebKitGTK on Linux) behind a small `MinervaWebView` wrapper in `lib/display/html_widgets.dart`.
   - *Option B*: Keep `webview_flutter` on macOS/Android and implement a lightweight custom PlatformView for WebView2 (Win32) and WebKitGTK (GTK3) inside `windows/runner` and `linux/runner`.
4. **System Prompt & Tool Copy (`lib/brain/system_prompt.dart`, `lib/workers/workers.dart`)**:
   - Today the system prompt tells the brain `"the user's Mac (zsh, home dir)"` and examples like `osascript` / `open -a`. Parameterizing these by `HostPlatform.currentOs` (while staying within Antigravity's tool-description byte budget) will make `run_command` and computer-use prompts accurate on Linux (bash, `xdg-open`, `pactl`) and Windows (PowerShell, `Start-Process`).

---

## 3. Phased Implementation Roadmap

### Phase 0 — Cross-Platform Dart Foundation & Runner Scaffolding *(Done)*
- `lib/app/host_platform.dart` unifying shell, PATH, home/path resolution, file modes, process-tree kill, clipboard, browser open, SHA-256, tar extraction, image fallback, and webhook binary name.
- Graceful `MissingPluginException` / missing-WebView fallbacks in `DisplayHtml`, `DisplayVideo`, `ComputerTools`, `CameraTools`, `Usage`.
- Generated `app/windows/` and `app/linux/` Flutter CMake runners.
- Unit & widget tests in `app/test/app/host_platform_test.dart`.

### Phase 1 — Linux & Windows Builds, CI, WebView & Prompts *(Core complete; WebView/Linux video move to Phase 2)*
- [x] Update the POSIX-stat test helpers (`file_modes_test`, `vault_test`, `voice_pin_test`, `webhooks_test`, `webhook_filter_test`, plus `external_mcp_test` and `voice_profile_test`) via shared `test/support/file_mode.dart` to support GNU `stat -c %a` on Linux and skip POSIX mode assertions on Windows; guard `sips` in `command_tools_test` and make `echo_server`, `silent_routines_test`, `workers_test` and `antigravity_session_test` portable on Windows.
- [x] Add `ubuntu-latest` (`app-linux`) and `windows-latest` (`app-windows`) jobs to `.github/workflows/ci.yml` (`flutter analyze`, `flutter test`, `flutter build linux --release`, `flutter build windows --release`, plus bundled `minerva-webhooks` builds) and cross-compile `relay/cmd/minerva-webhooks` for `linux/amd64` and `windows/amd64` in the `relay` job. Disabled unused `find_package(JNI)` in `linux/CMakeLists.txt` and `windows/CMakeLists.txt` to avoid the transitive `jni` 1.2.1 desktop build issue.
- [ ] Wire `DisplayHtml` / `DisplayGraph` to WebView2 (Windows) and WebKitGTK (Linux), and add Linux video playback (`media_kit` or fallback).
- [x] Parameterize OS-specific hints in `lib/brain/system_prompt.dart`, `lib/tools/command_tools.dart`, `lib/workers/workers.dart`, `lib/routines/routines.dart`, and `lib/brain/antigravity_session.dart` via `HostPlatform` descriptors (keeping macOS copy verbatim and verifying `test/mcp/tool_budget_test.dart` for macOS, Linux and Windows).
- [x] Add Windows ACL hardening (`icacls.exe`, preferring `%SystemRoot%\System32\` and resolving user SID via `whoami.exe`) inside `HostPlatform.restrictFile` / `restrictDirs` / `chmod` / `chmodStrict` / `tightenTree`.
- [x] Close remaining Phase 1 Dart & runner scaffolding gaps: `HostPlatform.pathValue` / `hasPathSeparator` / `needsShell` / `convertImage`, cross-platform `CommandTools.guard`/`guardCommand` (including `secret-tool`, `cmdkey`, `Get-StoredCredential`, `CredRead`, `PasswordVault`), desktop `SecretStore.platform` probing, `.cmd`/`.bat` `runInShell` across agent CLIs & `minerva-call`, direct 16 kHz PCM WAV fallback in `AudioFile.decode`, `telegram.dart` `HostPlatform.convertImage`/`baseName`, CMake `install(CODE ...)` hooks + `build_webhooks_helper.sh`/`.ps1` for `app/linux/` and `app/windows/`, and Linux/Windows CI fixes (`subosito/flutter-action` v2.24.0, OS-aware `computer_use_test`, realistic `checkTimeout` in `silent_routines_test`).

### Phase 2 — Native Full-Duplex Echo-Cancelled Audio (`minerva/audio`) *(~1–2 weeks)*
- Implement `minerva/audio` (`start`, `shutdown`, `play`, `pause`, `resume`, `stop`, `setMicMuted`) and `minerva/audio_events` (`mic`, `out`, `idle`, `interrupted`) in C++ for Windows and Linux.
- Integrate echo cancellation (recommended: shared `miniaudio` + WebRTC AEC3), matching the 16 kHz mono float32 mic stream and playback queue semantics tested in `native_audio_watchdog_test.dart`.
- Verify full voice loop (Silero VAD → Parakeet STT → Brain → Supertonic 3 TTS → barge-in) on Ubuntu (PipeWire) and Windows 11 (WASAPI).

### Phase 3 — Native Desktop Window, System Tray, Mute Watcher & Secret Store *(~1 week)*
- **Windows (`windows/runner/`)**:
  - `minerva/window`: system tray (`Shell_NotifyIcon`), close-to-tray, global mute shortcut (`RegisterHotKey`), output mute/volume watcher (`IAudioEndpointVolume`), optional floating orb window.
  - [x] `minerva/keychain`: Credential Manager (`CredReadW`/`CredWriteW`/`CredDeleteW`) + DPAPI (`CryptProtectData`) in `app/windows/runner/keychain*`.
  - `minerva/auth`: Windows Hello (`UserConsentVerifier`).
  - `minerva/image`: WIC PNG→JPEG encoder.
- **Linux (`linux/runner/`)**:
  - `minerva/window`: GTK3 tray (`libayatana-appindicator3` / StatusNotifierItem), close-to-tray, PulseAudio/PipeWire sink mute watcher (`pactl` / `libpulse`), X11 floating orb.
  - [x] `minerva/keychain`: `libsecret` async (`secret_password_storev` / `lookupv` / `clearv`) in `app/linux/runner/keychain*`, falling back to `FileSecrets` on `unavailable`.
  - `minerva/image`: `libjpeg-turbo` / `gdk-pixbuf` PNG→JPEG encoder.

### Phase 4 — Native Computer Use & Webcam (`minerva/computer`, `minerva/camera`) *(~2–3 weeks)*
- **Windows**: DXGI Desktop Duplication screenshots (display & window), `IUIAutomation` accessibility tree (`[n]` indexing), `SendInput` mouse/keyboard/scroll, app/window enumeration (`EnumWindows`).
- **Linux**:
  - X11 backend: `XGetImage` / `XComposite`, `XTest` input, AT-SPI2 (`libatspi`) accessibility tree.
  - Wayland backend: `xdg-desktop-portal` (`ScreenCast` + `RemoteDesktop`) + AT-SPI2.
- **Webcam (`minerva/camera`)**: Media Foundation on Windows, V4L2 on Linux.

### Phase 5 — Packaging, Auto-Start Services, HFP Bridge & Release Workflow *(~1 week)*
- **Auto-start & installers**:
  - Windows: MSIX / Inno Setup installer + Startup shortcut or Scheduled Task (`tool/install_windows_service.ps1`).
  - Linux: AppImage / `.deb` / Flatpak + `systemd --user` unit (`tool/install_linux_service.sh`).
- **HFP phone-call bridge (`hardware/minerva-hfp`)**:
  - Port `host/hfp_sys.c` (`termios2` `BOTHER` 1.5 Mbps on Linux; Win32 `DCB` / `COM*` on Windows) and `minerva-call` launcher wrapper.
- **`.github/workflows/release.yml`**: add `windows` (`Minerva-<ver>-windows-x64.zip` / installer) and `linux` (`Minerva-<ver>-linux-x64.tar.gz` / AppImage) artifacts alongside macOS and Android.
