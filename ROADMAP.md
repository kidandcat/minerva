# Minerva roadmap

Ideas, not promises. Discussion and pull requests welcome; see [CONTRIBUTING.md](CONTRIBUTING.md).

## Next

- **Windows and Linux desktops**: cross-platform desktop support (abstracted shell/process/clipboard/
  file-mode primitives, native audio with echo cancellation, window/orb shell, computer use, and CI
  builds for Windows and Linux).
- **Signed and notarized macOS releases**: a Developer ID signature and notarization for the macOS app
  (no more `xattr` step).
- **Easier settings**: a UI for the voice PIN and the relay URL, instead of a CLI script and
  environment variable.
- **Voice calibration**: tune the speaker-ID thresholds on more voices, and let a level-0 voice stop
  cutting Minerva off by talking over it.
- **Tested on Intel Macs**: builds are universal but untested there.

## Later

- iOS phone remote.
- Routines that run while the app is closed.
- More languages for the UI and the wake word.

Done items move to [CHANGELOG.md](CHANGELOG.md).
