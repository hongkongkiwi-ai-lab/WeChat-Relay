#!/usr/bin/env bash
set -euo pipefail

# Installs and loads a macOS LaunchAgent that keeps `wechat-relay` running in the background.
#
# Usage:
#   ./scripts/install-launchagent.sh [--bind 0.0.0.0:8765] [--token SECRET] [--uninstall]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL="com.hongkongkiwi.wechat-relay"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
BIN_DIR="$HOME/.local/bin"
BIN_PATH="$BIN_DIR/wechat-relay"
LOG_DIR="$HOME/Library/Logs/WeChatRelay"

BIND_ADDR="127.0.0.1:8765"
RELAY_TOKEN=""
UNINSTALL=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bind)
      [[ $# -ge 2 ]] || { echo "Error: --bind requires a value" >&2; exit 1; }
      BIND_ADDR="$2"; shift 2 ;;
    --token)
      [[ $# -ge 2 ]] || { echo "Error: --token requires a value" >&2; exit 1; }
      RELAY_TOKEN="$2"; shift 2 ;;
    --uninstall) UNINSTALL=true; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

xml_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  s="${s//\"/&quot;}"
  s="${s//\'/&apos;}"
  printf '%s' "$s"
}

if [[ "$UNINSTALL" == "true" ]]; then
  echo "==> Unloading and removing $PLIST_PATH..."
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$PLIST_PATH"
  echo "==> Uninstalled."
  exit 0
fi

echo "==> Building wechat-relay (release)..."
(cd "$ROOT_DIR" && cargo build --release --bin wechat-relay)
mkdir -p "$BIN_DIR" "$LOG_DIR" "$HOME/Library/LaunchAgents"
cp "$ROOT_DIR/target/release/wechat-relay" "$BIN_PATH"
chmod +x "$BIN_PATH"

ESCAPED_BIND="$(xml_escape "$BIND_ADDR")"
TOKEN_ENV=""
if [[ -n "$RELAY_TOKEN" ]]; then
  ESCAPED_TOKEN="$(xml_escape "$RELAY_TOKEN")"
  TOKEN_ENV="        <key>WECHAT_RELAY_TOKEN</key>
        <string>${ESCAPED_TOKEN}</string>"
fi

cat > "$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
        <string>--bind</string>
        <string>${ESCAPED_BIND}</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>RUST_LOG</key>
        <string>wechat_relay=info,wechat_core=info</string>
${TOKEN_ENV}
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/stdout.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/stderr.log</string>
</dict>
</plist>
PLIST
chmod 600 "$PLIST_PATH"

echo "==> Loading LaunchAgent $LABEL..."
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
sleep 1
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
echo "==> wechat-relay is now running on http://${BIND_ADDR}"
echo "    Logs: ${LOG_DIR}/stdout.log"
