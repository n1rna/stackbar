#!/usr/bin/env bash
# Build StackBar, install it to ~/.local/bin and start it at login via a LaunchAgent.
#   ./install.sh            build + install + (re)start
#   ./install.sh uninstall  stop it and remove the binary, LaunchAgent and saved state
#   STACKBAR_ARGS=--pinned ./install.sh   install with a daemon flag (--pinned or --always)
set -euo pipefail
cd "$(dirname "$0")"

BIN="$HOME/.local/bin/stackbar"
LABEL="dev.stackbar"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
STATE="$HOME/Library/Application Support/StackBar"
DOMAIN="gui/$(id -u)"

if [[ "${1:-}" == "uninstall" ]]; then
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  rm -f "$BIN" "$PLIST" "$STATE/state.json"
  rmdir "$STATE" 2>/dev/null || true
  echo "StackBar removed. Remove the stackbar bindings from your AeroSpace config yourself."
  exit 0
fi

command -v aerospace >/dev/null || { echo "AeroSpace not found: brew install --cask nikitabobko/tap/aerospace"; exit 1; }

mkdir -p "$(dirname "$BIN")" "$(dirname "$PLIST")"
swiftc -O main.swift -o "$BIN"
echo "built $BIN"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string>${STACKBAR_ARGS:+<string>$STACKBAR_ARGS</string>}</array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST

if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  launchctl kickstart -k "$DOMAIN/$LABEL"
else
  launchctl bootstrap "$DOMAIN" "$PLIST"
fi
echo "StackBar running. Hold ⌥ on a workspace with stacked windows."
