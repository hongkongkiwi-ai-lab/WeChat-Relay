#!/usr/bin/env bash
set -euo pipefail

# Installs and loads a macOS LaunchAgent that keeps `wechat-relay` running in the background
# with automatic self-updates enabled by default.
#
# Usage:
#   ./scripts/install-launchagent.sh [--bind 0.0.0.0:8765] [--token SECRET] [--tls] \
#     [--tls-cert PATH --tls-key PATH] [--public-url URL] [--heartbeat-secs 25] \
#     [--auto-update | --no-auto-update] [--update-interval-mins 60] [--from-release] [--uninstall]

ROOT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
  ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd || true)"
fi
REPO="hongkongkiwi-ai-lab/WeChat-Relay"
LABEL="com.hongkongkiwi.wechat-relay"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
BIN_DIR="$HOME/.local/bin"
BIN_PATH="$BIN_DIR/wechat-relay"
LOG_DIR="$HOME/Library/Logs/WeChatRelay"

BIND_ADDR="0.0.0.0:8765"
RELAY_TOKEN=""
ENABLE_TLS=false
TLS_CERT=""
TLS_KEY=""
PUBLIC_URL=""
HEARTBEAT_SECS="25"
AUTO_UPDATE=true
UPDATE_INTERVAL_MINS="60"
FROM_RELEASE=false
UNINSTALL=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bind)
      [[ $# -ge 2 ]] || { echo "error: --bind requires a value" >&2; exit 1; }
      BIND_ADDR="$2"; shift 2 ;;
    --token)
      [[ $# -ge 2 ]] || { echo "error: --token requires a value" >&2; exit 1; }
      RELAY_TOKEN="$2"; shift 2 ;;
    --tls)
      ENABLE_TLS=true; shift ;;
    --tls-cert)
      [[ $# -ge 2 ]] || { echo "error: --tls-cert requires a value" >&2; exit 1; }
      TLS_CERT="$2"; ENABLE_TLS=true; shift 2 ;;
    --tls-key)
      [[ $# -ge 2 ]] || { echo "error: --tls-key requires a value" >&2; exit 1; }
      TLS_KEY="$2"; ENABLE_TLS=true; shift 2 ;;
    --public-url)
      [[ $# -ge 2 ]] || { echo "error: --public-url requires a value" >&2; exit 1; }
      PUBLIC_URL="$2"; shift 2 ;;
    --heartbeat-secs)
      [[ $# -ge 2 ]] || { echo "error: --heartbeat-secs requires a value" >&2; exit 1; }
      HEARTBEAT_SECS="$2"; shift 2 ;;
    --auto-update)
      AUTO_UPDATE=true; shift ;;
    --no-auto-update)
      AUTO_UPDATE=false; shift ;;
    --update-interval-mins)
      [[ $# -ge 2 ]] || { echo "error: --update-interval-mins requires a value" >&2; exit 1; }
      UPDATE_INTERVAL_MINS="$2"; shift 2 ;;
    --from-release)
      FROM_RELEASE=true; shift ;;
    --uninstall)
      UNINSTALL=true; shift ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1 ;;
  esac
done

if [[ "$UNINSTALL" == "true" ]]; then
  echo "==> Unloading and removing $LABEL"
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$PLIST_PATH"
  echo "✅ Uninstalled"
  exit 0
fi

if [[ ( -n "$TLS_CERT" && -z "$TLS_KEY" ) || ( -z "$TLS_CERT" && -n "$TLS_KEY" ) ]]; then
  echo "error: --tls-cert and --tls-key must be specified together" >&2
  exit 1
fi

mkdir -p "$BIN_DIR" "$LOG_DIR" "$HOME/Library/LaunchAgents"

if [[ "$FROM_RELEASE" == "false" && -n "$ROOT_DIR" && -f "$ROOT_DIR/Cargo.toml" ]]; then
  echo "==> Building wechat-relay (release) from local checkout"
  (cd "$ROOT_DIR" && cargo build --release --bin wechat-relay)
  cp "$ROOT_DIR/target/release/wechat-relay" "$BIN_PATH"
  chmod +x "$BIN_PATH"
elif [[ ! -x "$BIN_PATH" || "$FROM_RELEASE" == "true" ]]; then
  echo "==> Downloading latest wechat-relay release from github.com/$REPO"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  ARCH="$(uname -m)"
  RELEASE_JSON="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest")"
  CLI_URL="$(printf '%s' "$RELEASE_JSON" | ARCH="$ARCH" python3 -c 'import os,sys,json; arch=os.environ["ARCH"]; assets=json.load(sys.stdin).get("assets",[]); print(next((a["browser_download_url"] for a in assets if a["name"].endswith(".tar.gz") and arch in a["name"]), ""))')"
  CLI_SHA_URL="$(printf '%s' "$RELEASE_JSON" | ARCH="$ARCH" python3 -c 'import os,sys,json; arch=os.environ["ARCH"]; assets=json.load(sys.stdin).get("assets",[]); print(next((a["browser_download_url"] for a in assets if a["name"].endswith(".tar.gz.sha256") and arch in a["name"]), ""))')"
  if [[ -z "$CLI_URL" ]]; then
    echo "error: no macOS ($ARCH) tarball found in latest GitHub release" >&2
    exit 1
  fi
  if [[ -z "$CLI_SHA_URL" ]]; then
    echo "error: missing .sha256 checksum asset for macOS ($ARCH) tarball" >&2
    exit 1
  fi
  curl -fsSL "$CLI_URL" -o "$TMP_DIR/wechat-relay.tar.gz"
  EXPECTED_SHA="$(curl -fsSL "$CLI_SHA_URL" | awk '{print tolower($1); exit}')"
  ACTUAL_SHA="$(shasum -a 256 "$TMP_DIR/wechat-relay.tar.gz" | awk '{print tolower($1)}')"
  if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
    echo "error: SHA-256 checksum mismatch for wechat-relay.tar.gz (expected $EXPECTED_SHA, got $ACTUAL_SHA)" >&2
    exit 1
  fi
  tar -xzf "$TMP_DIR/wechat-relay.tar.gz" -C "$TMP_DIR"
  cp "$TMP_DIR/wechat-relay" "$BIN_PATH"
  chmod +x "$BIN_PATH"
  if [[ -f "$TMP_DIR/wechat-mcp" ]]; then
    cp "$TMP_DIR/wechat-mcp" "$BIN_DIR/wechat-mcp"
    chmod +x "$BIN_DIR/wechat-mcp"
  fi
  codesign --force --sign - "$BIN_PATH" 2>/dev/null || true
fi

xml_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  s="${s//\"/&quot;}"
  s="${s//\'/&apos;}"
  printf '%s' "$s"
}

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
EXTRA_ENV="${EXTRA_ENV}
    <key>WECHAT_RELAY_HEARTBEAT_SECS</key>
    <string>$(xml_escape "$HEARTBEAT_SECS")</string>"
if [[ "$AUTO_UPDATE" == "true" ]]; then
  EXTRA_ENV="${EXTRA_ENV}
    <key>WECHAT_RELAY_AUTO_UPDATE</key>
    <string>true</string>
    <key>WECHAT_RELAY_UPDATE_INTERVAL_MINS</key>
    <string>$(xml_escape "$UPDATE_INTERVAL_MINS")</string>"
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

echo "==> Loading LaunchAgent $LABEL"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
sleep 1
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
launchctl kickstart -k "gui/$(id -u)/$LABEL"

echo ""
echo "✅ LaunchAgent installed & running!"
echo "   Binary:      $BIN_PATH"
echo "   Plist:       $PLIST_PATH"
echo "   Bind:        $BIND_ADDR (TLS: $ENABLE_TLS)"
echo "   Auto-Update: $AUTO_UPDATE (every ${UPDATE_INTERVAL_MINS}m from github.com/$REPO)"
echo "   Logs:        $LOG_DIR/stdout.log"
echo "   Manage:      launchctl kickstart -k gui/$(id -u)/$LABEL"
echo "   Uninstall:   $0 --uninstall"
echo ""
echo "⚠️  macOS Permissions (one-time on the WeChat host Mac):"
echo "   Grant Screen Recording + Accessibility to $BIN_PATH in:"
echo "   System Settings -> Privacy & Security -> Screen & System Audio Recording / Accessibility"
echo "   Then restart: launchctl kickstart -k gui/$(id -u)/$LABEL"
