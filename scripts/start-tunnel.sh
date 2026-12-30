#!/usr/bin/env bash
set -euo pipefail

# Quick encrypted tunnel launcher for WeChat Relay.
# Exposes your local wechat-relay over HTTPS + WSS with zero port forwarding.
#
# Usage:
#   ./scripts/start-tunnel.sh cloudflare [PORT] [--tls]   # Cloudflare Quick Tunnel (trycloudflare.com)
#   ./scripts/start-tunnel.sh tailscale  [PORT] [--tls]   # Tailscale Serve (https://<host>.<tailnet>.ts.net)

MODE="${1:-cloudflare}"
PORT="${2:-8765}"
ORIGIN_TLS="${3:-}"

case "$MODE" in
  cloudflare|cf)
    if ! command -v cloudflared >/dev/null 2>&1; then
      echo "cloudflared not found. Install with: brew install cloudflared" >&2
      exit 1
    fi
    if [[ "$ORIGIN_TLS" == "--tls" ]]; then
      echo "==> Starting Cloudflare Tunnel -> https://127.0.0.1:${PORT} (--no-tls-verify for local self-signed TLS)"
      echo "    Make sure wechat-relay is running with --tls --token <SECRET>!"
      exec cloudflared tunnel --no-tls-verify --url "https://127.0.0.1:${PORT}"
    fi
    echo "==> Starting Cloudflare Tunnel -> http://127.0.0.1:${PORT}"
    echo "    Make sure wechat-relay is running with --token <SECRET>!"
    exec cloudflared tunnel --url "http://127.0.0.1:${PORT}"
    ;;
  tailscale|ts)
    if ! command -v tailscale >/dev/null 2>&1; then
      echo "tailscale CLI not found. Install Tailscale from https://tailscale.com/download" >&2
      exit 1
    fi
    if [[ "$ORIGIN_TLS" == "--tls" ]]; then
      echo "==> Exposing https+insecure://127.0.0.1:${PORT} over Tailscale HTTPS (tailscale serve)..."
      exec tailscale serve --bg "https+insecure://127.0.0.1:${PORT}"
    fi
    echo "==> Exposing http://127.0.0.1:${PORT} over Tailscale HTTPS (tailscale serve)..."
    exec tailscale serve --bg "http://127.0.0.1:${PORT}"
    ;;
  *)
    echo "Usage: $0 {cloudflare|tailscale} [PORT] [--tls]" >&2
    exit 1
    ;;
esac
