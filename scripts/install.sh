#!/usr/bin/env bash
set -euo pipefail

# One-line installer for WeChat-Relay (wechat-relay, wechat-mcp, WeChatDesktop.app, and optional AI Mac LaunchAgent)
#
# Usage:
#   # Client Mac (installs CLI + WeChatDesktop.app):
#   curl -fsSL https://raw.githubusercontent.com/hongkongkiwi-ai-lab/WeChat-Relay/main/scripts/install.sh | bash
#
#   # Host / AI Mac (installs CLI + auto-updating LaunchAgent bound to 0.0.0.0:8765):
#   curl -fsSL https://raw.githubusercontent.com/hongkongkiwi-ai-lab/WeChat-Relay/main/scripts/install.sh | bash -s -- \
#     --relay-service --bind 0.0.0.0:8765 --token "YOUR_SECRET" --tls --skip-app

REPO="hongkongkiwi-ai-lab/WeChat-Relay"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
SKIP_APP=0
INSTALL_MCP=0
RELAY_SERVICE=0
BIND_ADDR="0.0.0.0:8765"
RELAY_TOKEN=""
ENABLE_TLS=0
AUTO_UPDATE=1
UPDATE_INTERVAL_MINS="60"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin-dir)
      [[ $# -ge 2 ]] || { echo "error: --bin-dir requires a value" >&2; exit 1; }
      BIN_DIR="$2"; shift 2 ;;
    --skip-app) SKIP_APP=1; shift ;;
    --install-mcp) INSTALL_MCP=1; shift ;;
    --relay-service) RELAY_SERVICE=1; shift ;;
    --bind)
      [[ $# -ge 2 ]] || { echo "error: --bind requires a value" >&2; exit 1; }
      BIND_ADDR="$2"; shift 2 ;;
    --token)
      [[ $# -ge 2 ]] || { echo "error: --token requires a value" >&2; exit 1; }
      RELAY_TOKEN="$2"; shift 2 ;;
    --tls) ENABLE_TLS=1; shift ;;
    --no-auto-update) AUTO_UPDATE=0; shift ;;
    --update-interval-mins)
      [[ $# -ge 2 ]] || { echo "error: --update-interval-mins requires a value" >&2; exit 1; }
      UPDATE_INTERVAL_MINS="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

mkdir -p "$BIN_DIR"

SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
fi
ROOT_DIR=""
if [[ -n "$SCRIPT_DIR" ]]; then
  ROOT_DIR="$(cd "$SCRIPT_DIR/.." 2>/dev/null && pwd || true)"
fi

TMP_DIR=""
LA_TMP=""
MOUNT_POINT=""
cleanup() {
  if [[ -n "$MOUNT_POINT" ]]; then
    hdiutil detach "$MOUNT_POINT" >/dev/null 2>&1 || true
  fi
  [[ -n "$TMP_DIR" ]] && rm -rf "$TMP_DIR"
  [[ -n "$LA_TMP" ]] && rm -f "$LA_TMP"
}
trap cleanup EXIT

verify_sha256() {
  local file_path="$1"
  local sha_url="$2"
  if [[ -z "$sha_url" ]]; then
    echo "error: missing .sha256 checksum asset for $(basename "$file_path")" >&2
    exit 1
  fi
  local expected
  expected="$(curl -fsSL "$sha_url" | awk '{print tolower($1); exit}')"
  local actual
  actual="$(shasum -a 256 "$file_path" | awk '{print tolower($1)}')"
  if [[ -z "$expected" || "$expected" != "$actual" ]]; then
    echo "error: SHA-256 checksum mismatch for $(basename "$file_path") (expected $expected, got $actual)" >&2
    exit 1
  fi
  echo "✅ Verified SHA-256 checksum for $(basename "$file_path")"
}

if [[ -n "$ROOT_DIR" && -f "$ROOT_DIR/Cargo.toml" && -d "$ROOT_DIR/apps/WeChatDesktop" ]]; then
  echo "==> Building WeChat-Relay from local checkout ($ROOT_DIR)"
  (cd "$ROOT_DIR" && cargo build --release --workspace)
  cp "$ROOT_DIR/target/release/wechat-relay" "$BIN_DIR/wechat-relay"
  cp "$ROOT_DIR/target/release/wechat-mcp" "$BIN_DIR/wechat-mcp"
  chmod +x "$BIN_DIR/wechat-relay" "$BIN_DIR/wechat-mcp"
  if [[ "$SKIP_APP" -eq 0 ]]; then
    echo "==> Building & installing /Applications/WeChatDesktop.app"
    (cd "$ROOT_DIR" && bash scripts/bundle-desktop-app.sh --install)
  fi
else
  echo "==> Fetching latest release from github.com/$REPO"
  TMP_DIR="$(mktemp -d)"
  ARCH="$(uname -m)"

  RELEASE_JSON="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest")"
  CLI_URL="$(printf '%s' "$RELEASE_JSON" | ARCH="$ARCH" python3 -c 'import os,sys,json; arch=os.environ["ARCH"]; assets=json.load(sys.stdin).get("assets",[]); print(next((a["browser_download_url"] for a in assets if a["name"].endswith(".tar.gz") and arch in a["name"]), ""))')"
  CLI_SHA_URL="$(printf '%s' "$RELEASE_JSON" | ARCH="$ARCH" python3 -c 'import os,sys,json; arch=os.environ["ARCH"]; assets=json.load(sys.stdin).get("assets",[]); print(next((a["browser_download_url"] for a in assets if a["name"].endswith(".tar.gz.sha256") and arch in a["name"]), ""))')"
  DMG_URL="$(printf '%s' "$RELEASE_JSON" | python3 -c 'import sys,json; assets=json.load(sys.stdin).get("assets",[]); print(next((a["browser_download_url"] for a in assets if a["name"].endswith(".dmg")), ""))')"
  DMG_SHA_URL="$(printf '%s' "$RELEASE_JSON" | python3 -c 'import sys,json; assets=json.load(sys.stdin).get("assets",[]); print(next((a["browser_download_url"] for a in assets if a["name"].endswith(".dmg.sha256")), ""))')"

  if [[ -n "$CLI_URL" ]]; then
    curl -fsSL "$CLI_URL" -o "$TMP_DIR/wechat-relay.tar.gz"
    verify_sha256 "$TMP_DIR/wechat-relay.tar.gz" "$CLI_SHA_URL"
    tar -xzf "$TMP_DIR/wechat-relay.tar.gz" -C "$TMP_DIR"
    cp "$TMP_DIR/wechat-relay" "$BIN_DIR/wechat-relay"
    cp "$TMP_DIR/wechat-mcp" "$BIN_DIR/wechat-mcp"
    chmod +x "$BIN_DIR/wechat-relay" "$BIN_DIR/wechat-mcp"
    codesign --force --sign - "$BIN_DIR/wechat-relay" "$BIN_DIR/wechat-mcp" 2>/dev/null || true
    echo "✅ Installed wechat-relay & wechat-mcp to $BIN_DIR"
  else
    echo "⚠️  No macOS ($ARCH) CLI tarball found in latest GitHub release; clone the repo and run ./scripts/install.sh to build from source." >&2
    exit 1
  fi

  if [[ "$SKIP_APP" -eq 0 && -n "$DMG_URL" ]]; then
    curl -fsSL "$DMG_URL" -o "$TMP_DIR/WeChatDesktop.dmg"
    verify_sha256 "$TMP_DIR/WeChatDesktop.dmg" "$DMG_SHA_URL"
    MOUNT_POINT="$(hdiutil attach -nobrowse -readonly "$TMP_DIR/WeChatDesktop.dmg" | awk '/Volumes/ {print $NF; exit}')"
    if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT/WeChatDesktop.app" ]]; then
      rm -rf /Applications/WeChatDesktop.app
      cp -R "$MOUNT_POINT/WeChatDesktop.app" /Applications/WeChatDesktop.app
      hdiutil detach "$MOUNT_POINT" >/dev/null 2>&1 || true
      MOUNT_POINT=""
      echo "✅ Installed /Applications/WeChatDesktop.app"
    fi
  fi
fi

if [[ "$RELAY_SERVICE" -eq 1 ]]; then
  echo "==> Configuring auto-updating LaunchAgent for wechat-relay"
  LA_ARGS=(--bind "$BIND_ADDR" --update-interval-mins "$UPDATE_INTERVAL_MINS")
  [[ -n "$RELAY_TOKEN" ]] && LA_ARGS+=(--token "$RELAY_TOKEN")
  [[ "$ENABLE_TLS" -eq 1 ]] && LA_ARGS+=(--tls)
  [[ "$AUTO_UPDATE" -eq 0 ]] && LA_ARGS+=(--no-auto-update)
  if [[ -n "$ROOT_DIR" && -f "$ROOT_DIR/scripts/install-launchagent.sh" ]]; then
    bash "$ROOT_DIR/scripts/install-launchagent.sh" "${LA_ARGS[@]}"
  else
    LA_TMP="$(mktemp)"
    curl -fsSL "https://raw.githubusercontent.com/$REPO/main/scripts/install-launchagent.sh" -o "$LA_TMP"
    bash "$LA_TMP" "${LA_ARGS[@]}"
    rm -f "$LA_TMP"
  fi
fi

if [[ "$INSTALL_MCP" -eq 1 ]]; then
  RELAY_PORT="${BIND_ADDR##*:}"
  [[ "$RELAY_PORT" =~ ^[0-9]+$ ]] || RELAY_PORT="8765"
  MCP_SCHEME="http"
  MCP_ARGS=(install --all)
  if [[ "$ENABLE_TLS" -eq 1 ]]; then
    MCP_SCHEME="https"
    MCP_ARGS+=(--tls-ca "$HOME/Library/Application Support/WeChatRelay/tls/cert.pem")
  fi
  MCP_ARGS+=(--relay "${MCP_SCHEME}://127.0.0.1:${RELAY_PORT}")
  if [[ -n "$RELAY_TOKEN" ]]; then
    MCP_ARGS+=(--token "$RELAY_TOKEN")
  fi
  "$BIN_DIR/wechat-mcp" "${MCP_ARGS[@]}"
fi

echo ""
echo "🎉 WeChat-Relay installation complete!"
echo "   Ensure $BIN_DIR is in your PATH."
if [[ "$RELAY_SERVICE" -eq 0 ]]; then
  echo "   Start relay:   wechat-relay --bind 127.0.0.1:8765 --auto-update"
  echo "   Auto-wire MCP: wechat-mcp install --all --relay http://127.0.0.1:8765"
fi
