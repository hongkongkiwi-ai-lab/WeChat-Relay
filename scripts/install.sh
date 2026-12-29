#!/usr/bin/env bash
set -euo pipefail

# One-line macOS installer for WeChat-Relay (wechat-relay, wechat-mcp, WeChatDesktop.app)
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/hongkongkiwi-ai-lab/WeChat-Relay/main/scripts/install.sh | bash
#   ./scripts/install.sh [--bin-dir ~/.local/bin] [--skip-app] [--install-mcp]

REPO="hongkongkiwi-ai-lab/WeChat-Relay"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
SKIP_APP=0
INSTALL_MCP=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin-dir) BIN_DIR="$2"; shift 2 ;;
    --skip-app) SKIP_APP=1; shift ;;
    --install-mcp) INSTALL_MCP=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

mkdir -p "$BIN_DIR"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if [[ -f "$ROOT_DIR/Cargo.toml" && -d "$ROOT_DIR/apps/WeChatDesktop" ]]; then
  echo "==> Building WeChat-Relay from local checkout ($ROOT_DIR)..."
  (cd "$ROOT_DIR" && cargo build --release --workspace)
  cp "$ROOT_DIR/target/release/wechat-relay" "$BIN_DIR/wechat-relay"
  cp "$ROOT_DIR/target/release/wechat-mcp" "$BIN_DIR/wechat-mcp"
  chmod +x "$BIN_DIR/wechat-relay" "$BIN_DIR/wechat-mcp"
  echo "✅ Installed wechat-relay & wechat-mcp to $BIN_DIR"

  if [[ "$SKIP_APP" -eq 0 ]]; then
    echo "==> Building & installing /Applications/WeChatDesktop.app..."
    (cd "$ROOT_DIR" && bash scripts/bundle-desktop-app.sh --install)
  fi
else
  echo "==> Fetching latest release from github.com/$REPO..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT

  RELEASE_JSON="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest")"
  CLI_URL="$(printf '%s' "$RELEASE_JSON" | python3 -c 'import sys,json; assets=json.load(sys.stdin).get("assets",[]); print(next((a["browser_download_url"] for a in assets if a["name"].endswith(".tar.gz")), ""))')"
  DMG_URL="$(printf '%s' "$RELEASE_JSON" | python3 -c 'import sys,json; assets=json.load(sys.stdin).get("assets",[]); print(next((a["browser_download_url"] for a in assets if a["name"].endswith(".dmg")), ""))')"

  if [[ -n "$CLI_URL" ]]; then
    curl -fsSL "$CLI_URL" -o "$TMP_DIR/wechat-relay.tar.gz"
    tar -xzf "$TMP_DIR/wechat-relay.tar.gz" -C "$TMP_DIR"
    cp "$TMP_DIR/wechat-relay" "$BIN_DIR/wechat-relay"
    cp "$TMP_DIR/wechat-mcp" "$BIN_DIR/wechat-mcp"
    chmod +x "$BIN_DIR/wechat-relay" "$BIN_DIR/wechat-mcp"
    echo "✅ Installed wechat-relay & wechat-mcp to $BIN_DIR"
  else
    echo "⚠️  No CLI tarball found in latest GitHub release yet; clone the repo and run ./scripts/install.sh to build from source." >&2
  fi

  if [[ "$SKIP_APP" -eq 0 && -n "$DMG_URL" ]]; then
    echo "==> Downloading WeChatDesktop.dmg..."
    curl -fsSL "$DMG_URL" -o "$TMP_DIR/WeChatDesktop.dmg"
    MOUNT_POINT="$(hdiutil attach -nobrowse "$TMP_DIR/WeChatDesktop.dmg" | awk '/Volumes/ {print $NF; exit}')"
    if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT/WeChatDesktop.app" ]]; then
      rm -rf /Applications/WeChatDesktop.app
      cp -R "$MOUNT_POINT/WeChatDesktop.app" /Applications/WeChatDesktop.app
      hdiutil detach "$MOUNT_POINT" >/dev/null 2>&1 || true
      echo "✅ Installed /Applications/WeChatDesktop.app"
    fi
  fi
fi

if [[ "$INSTALL_MCP" -eq 1 ]]; then
  "$BIN_DIR/wechat-mcp" install --claude --cursor
fi

echo ""
echo "🎉 WeChat-Relay installation complete!"
echo "   Ensure $BIN_DIR is in your PATH."
echo "   Start relay:  wechat-relay --bind 127.0.0.1:8765"
echo "   Auto-wire MCP: wechat-mcp install --all --relay http://127.0.0.1:8765"
