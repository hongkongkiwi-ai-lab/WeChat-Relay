#!/usr/bin/env bash
set -euo pipefail

# Installs and loads a macOS LaunchAgent that keeps `wechat-relay` running in the background.
#
# Usage:
#   ./scripts/install-launchagent.sh [--bind 0.0.0.0:8765] [--token SECRET] [--tls] [--tls-cert PATH --tls-key PATH] [--public-url URL] [--heartbeat-secs 25] [--uninstall]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL="com.hongkongkiwi.wechat-relay"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
BIN_DIR="$HOME/.local/bin"
BIN_PATH="$BIN_DIR/wechat-relay"
LOG_DIR="$HOME/Library/Logs/WeChatRelay"

BIND_ADDR="127.0.0.1:8765"
RELAY_TOKEN=""
ENABLE_TLS=false
TLS_CERT=""
TLS_KEY=""
PUBLIC_URL=""
HEARTBEAT_SECS=""
UNINSTALL=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bind)
      [[ $# -ge 2 ]] || { echo "Error: --bind requires a value" >&2; exit 1; }
      BIND_ADDR="$2"; shift 2 ;;
    --token)
      [[ $# -ge 2 ]] || { echo "Error: --token requires a value" >&2; exit 1; }
      RELAY_TOKEN="$2"; shift 2 ;;
    --tls)
      ENABLE_TLS=true; shift ;;
    --tls-cert)
      [[ $# -ge 2 ]] || { echo "Error: --tls-cert requires a value" >&2; exit 1; }
      TLS_CERT="$2"; ENABLE_TLS=true; shift 2 ;;
    --tls-key)
      [[ $# -ge 2 ]] || { echo "Error: --tls-key requires a value" >&2; exit 1; }
      TLS_KEY="$2"; ENABLE_TLS=true; shift 2 ;;
    --public-url)
      [[ $# -ge 2 ]] || { echo "Error: --public-url requires a value" >&2; exit 1; }
      PUBLIC_URL="$2"; shift 2 ;;
    --heartbeat-secs)
      [[ $# -ge 2 ]] || { echo "Error: --heartbeat-secs requires a value" >&2; exit 1; }
      HEARTBEAT_SECS="$2"; shift 2 ;;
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
EXTRA_ENV=""
if [[ -n "$RELAY_TOKEN" ]]; then
  ESCAPED_TOKEN="$(xml_escape "$RELAY_TOKEN")"
  EXTRA_ENV="${EXTRA_ENV}
        <key>WECHAT_RELAY_TOKEN</key>
        <string>${ESCAPED_TOKEN}</string>"
fi
if [[ "$ENABLE_TLS" == "true" ]]; then
  EXTRA_ENV="${EXTRA_ENV}
        <key>WECHAT_RELAY_TLS</key>
        <string>true</string>"
fi
if [[ -n "$TLS_CERT" ]]; then
  EXTRA_ENV="${EXTRA_ENV}
        <key>WECHAT_RELAY_TLS_CERT</key>
        <string>$(xml_escape "$TLS_CERT")</string>"
fi
if [[ -n "$TLS_KEY" ]]; then
  EXTRA_ENV="${EXTRA_ENV}
        <key>WECHAT_RELAY_TLS_KEY</key>
        <string>$(xml_escape "$TLS_KEY")</string>"
fi
if [[ -n "$PUBLIC_URL" ]]; then
  EXTRA_ENV="${EXTRA_ENV}
        <key>WECHAT_RELAY_PUBLIC_URL</key>
        <string>$(xml_escape "$PUBLIC_URL")</string>"
fi
if [[ -n "$HEARTBEAT_SECS" ]]; then
  EXTRA_ENV="${EXTRA_ENV}
        <key>WECHAT_RELAY_HEARTBEAT_SECS</key>
        <string>$(xml_escape "$HEARTBEAT_SECS")</string>"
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
        <string>wechat_relay=info,wechat_core=info</string>${EXTRA_ENV}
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
