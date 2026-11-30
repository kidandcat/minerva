#!/bin/zsh
# Installs Minerva as a login service for the current user: the app goes to /Applications and a
# LaunchAgent starts it hidden (--background) at login. Hidden, the Mac does not listen; the phone
# remote, workers and routines keep working. Open the window from the menu bar item, Spotlight or
# Finder to talk to the Mac. "Salir de Minerva" quits until the next login (or `open -a Minerva`).
#
# Usage: tool/install_macos_service.sh [path/to/Minerva.app]   (default: the release build)
#        tool/install_macos_service.sh --uninstall              (removes the LaunchAgent, keeps the app)
set -euo pipefail

label=com.kidandcat.minerva
plist="$HOME/Library/LaunchAgents/$label.plist"
dest=/Applications/Minerva.app
domain="gui/$(id -u)"

stop_service() {
  launchctl bootout "$domain/$label" 2>/dev/null || true
  # A copy started by hand (not by launchd) would keep the new one from starting.
  osascript -e 'if application id "com.kidandcat.minerva" is running then tell application id "com.kidandcat.minerva" to quit' 2>/dev/null || true
  for _ in {1..20}; do
    pgrep -f "$dest/Contents/MacOS/Minerva" >/dev/null || break
    sleep 0.5
  done
}

if [[ "${1:-}" == "--uninstall" ]]; then
  stop_service
  rm -f "$plist"
  echo "LaunchAgent removed; $dest is still installed."
  exit 0
fi

repo="$(cd "$(dirname "$0")/.." && pwd)"
src="${1:-$repo/build/macos/Build/Products/Release/Minerva.app}"
[[ -d "$src/Contents/MacOS" ]] || { echo "No app at $src (run: flutter build macos --release)" >&2; exit 1; }

# TCC keys Screen Recording and Accessibility on the designated requirement. An ad-hoc signature's
# requirement is its cdhash, so every rebuild loses both grants. With an Apple Development identity
# the app is signed under a requirement that names the team and not the certificate, so it stays the
# same across builds and across certificate renewals.
#   APPLE_TEAM_ID          your team (else read from ~/.config/minerva/apple_team_id, which also
#                          works from tool/reinstall_detached.sh, run by launchd without your shell)
#   MINERVA_SIGN_IDENTITY  a codesigning identity (hash or name); its team is read from the certificate
# Neither set, or no Apple Development identity of that team: ad-hoc signing (works, but macOS asks
# for Screen Recording and Accessibility again after every reinstall).
team="${APPLE_TEAM_ID:-}"
team_file="$HOME/.config/minerva/apple_team_id"
[[ -z "$team" && -r "$team_file" ]] && team=$(tr -d '[:space:]' < "$team_file")
identity="${MINERVA_SIGN_IDENTITY:-}"
if [[ -n "$identity" && -z "$team" ]]; then
  team=$(security find-certificate -c "$identity" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null \
    | sed -nE 's/.*OU ?= ?([A-Z0-9]{10}).*/\1/p' || true)
fi
if [[ -z "$identity" && -n "$team" ]]; then
  security find-identity -v -p codesigning | grep '"Apple Development:' | while read -r _ hash name; do
    security find-certificate -c "${${name#\"}%\"}" -p | openssl x509 -noout -subject | grep -qE "OU ?= ?$team(,|/|$)" && echo "$hash"
  done | head -1 | read -r identity || true
  [[ -n "$identity" ]] || echo "No Apple Development identity of team $team in the keychain: signing ad-hoc." >&2
fi
if [[ -n "$identity" && -n "$team" ]]; then
  requirement="designated => identifier \"$label\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.1] exists and certificate leaf[subject.OU] = \"$team\""
  sign() { codesign --force --timestamp=none --options runtime --sign "$identity" "$@"; }
  sign_app() { sign --entitlements "$repo/macos/Runner/Release.entitlements" -r="$requirement" "$@"; }
else
  if [[ -n "$identity" ]]; then
    echo "Team of $identity unknown (set APPLE_TEAM_ID): signing with the certificate's own requirement." >&2
  else
    [[ -n "$team" ]] || echo "No APPLE_TEAM_ID or MINERVA_SIGN_IDENTITY: signing ad-hoc (Screen Recording and Accessibility must be granted again after each reinstall)." >&2
    identity=-
  fi
  sign() { codesign --force --timestamp=none --options runtime --sign "$identity" "$@"; }
  sign_app() { sign --entitlements "$repo/macos/Runner/Release.entitlements" "$@"; }
fi

stop_service
rm -rf "$dest"
ditto "$src" "$dest"

# Inside out: nested code first, then the app with its entitlements.
for f in "$dest"/Contents/Frameworks/*(N); do sign "$f"; done
[[ -f "$dest/Contents/MacOS/minerva-webhooks" ]] && sign --identifier "$label.webhooks" "$dest/Contents/MacOS/minerva-webhooks"
sign_app "$dest"
codesign --verify --deep --strict "$dest"

mkdir -p "$(dirname "$plist")"
# The log holds every utterance heard: the user's alone (Minerva also rotates it past 20 MB).
mkdir -p "$HOME/Library/Logs"
touch "$HOME/Library/Logs/Minerva.log"
chmod 600 "$HOME/Library/Logs/Minerva.log"
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$dest/Contents/MacOS/Minerva</string>
    <string>--background</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <!-- Restart after a crash, not after "Salir de Minerva". -->
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$HOME/Library/Logs/Minerva.log</string>
  <key>StandardErrorPath</key>
  <string>$HOME/Library/Logs/Minerva.log</string>
</dict>
</plist>
EOF

launchctl bootstrap "$domain" "$plist"
echo "Installed $dest and started it in the background (log: ~/Library/Logs/Minerva.log)."
