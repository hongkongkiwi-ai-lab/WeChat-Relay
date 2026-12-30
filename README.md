# WeChat-Relay (Rust + SwiftUI Monorepo)

Native Rust rewrite & expansion of WeChat automation for macOS, plus a **2-way Multi-Instance Relay Server with SQLite Cache** and a **native SwiftUI macOS WeChat 4.x Desktop Clone** so you can run WeChat + MCP across multiple computers from one official WeChat host Mac.

```
┌───────────────────────── Official WeChat (macOS Host) ─────────────────────────┐
│  Apple Vision OCR + SkyLight/CGEvent background routing + AX API               │
│  Supports multiple concurrent WeChat macOS instances (isolated by PID)         │
│     ▲                                                                          │
│  wechat-core (native Rust + Objective-C bridge, 32 operations)                 │
│     ▲                                                                          │
│  wechat-relay (2-way HTTP + WebSocket + SQLite Cache + Media + /mcp HTTP)      │
└─────┬────────────────────────────────────────────────────────────────────┬─────┘
      │ WS + HTTP (LAN / Tailscale)                                        │ Stdio / HTTP
      ▼                                                                    ▼
┌────────────────────────────────────────┐   ┌───────────────────────────────────┐
│  WeChatDesktop.app (SwiftUI macOS 14+) │   │  wechat-mcp (35-tool MCP server)  │
│  Official WeChat 4.x UI: Dark Rail,    │   │  Claude Code, Codex, Cursor,      │
│  Pointed Bubbles, Inline Audio/Images, │   │  Antigravity (local or --relay,   │
│  Slide-Over Drawer, Contacts, Moments, │   │  pin to instance with --pid)      │
│  Favorites, Instant SQLite Search      │   └───────────────────────────────────┘
└────────────────────────────────────────┘
```

## Workspace Targets

| Path | Language / Target | Role |
|---|---|---|
| `crates/wechat-protocol` | Rust lib | Shared 2-way wire protocol: 32 `WeChatCommand` RPCs (all PID-aware), `RelayEvent` (`NewMessages`, `UnreadUpdate`, `StatusChanged`, etc.), `WsClientMessage`/`WsServerMessage`, `ToolResponse` |
| `crates/wechat-core` | Rust + Obj-C lib | Native macOS WeChat engine (Vision OCR, `CGEventPostToPid`, `SLPSPostEventRecordTo`, AX, `FairGuiLock`, per-PID unread baselines, all 32 ops) |
| `crates/wechat-relay` | Rust bin (`wechat-relay`) | 2-way **TLS 1.3** HTTPS + WSS relay server with **Protocol v2** monotonic event replay/snapshot sync, **SQLite FTS5** cache (`~/Library/Application Support/WeChatRelay/cache.db`), brute-force auth rate limiter, `POST /api/v1/media/upload`, `GET /api/v1/media/{id}`, **Streamable HTTP MCP** (`/mcp` with 35 tools, resources, prompts, SSE `Last-Event-ID`), and built-in **Web Client UI** (`/` — responsive desktop & mobile browser client) |
| `crates/wechat-mcp` | Rust bin (`wechat-mcp`) | Stdio JSON-RPC 2.0 MCP server (2025-06-18 / 2025-03-26 / 2024-11-05) exposing **35 tools** (32 live + 3 instant SQLite cache), **MCP Resources** (`wechat://status`, `wechat://chats`, `wechat://cache/stats`, `wechat://chats/{name}/messages`, `wechat://search/{query}`), **4 workflow Prompts**, inline image blocks, `--tls-ca` / `--tls-pin` / `--print-config` / `install --all` |
| `apps/WeChatDesktop` | **Swift 5.9 / SwiftUI macOS 14+** | Native macOS **WeChat 4.x Desktop Clone** matching the official macOS WeChat interface: 60pt dark icon rail, adaptive Light/Dark `#07C160`/`#95EC69` theme, pointed chat bubbles, inline `AVAudioPlayer` voice playback, inline image/sticker rendering & lightbox, slide-over Chat Info drawer, 2-pane Contacts, Moments, Favorites, Instant SQLite + Live Search, Multi-Instance PID Switcher, **TLS SHA-256 certificate pinning**, and Protocol v2 sync |
| `apps/WeChatMobile` | **Swift 5.9 / SwiftUI iOS 17+ / iPadOS** | Multi-account iOS/iPadOS SwiftUI companion app (`WeChatMobileKit` + `project.yml`) with QR pairing, TLS SHA-256 pinning, Face ID lock, and offline cache |
| `Formula/wechat-relay.rb` | Ruby / Homebrew | Homebrew formula & `brew services` definition for `wechat-relay` + `wechat-mcp` |
| `scripts/install.sh` | Bash | One-line installer for CLI binaries, `WeChatDesktop.app`, LaunchAgent, and MCP client configs |
| `scripts/bundle-desktop-app.sh` | Bash + Swift | Builds `dist/WeChatDesktop.app` with `Info.plist` (`NSMicrophoneUsageDescription`), generated `.icns` icon, ad-hoc codesign, and optional `--dmg` / `--install` |
| `scripts/install-launchagent.sh` | Bash | Installs a macOS LaunchAgent (`com.hongkongkiwi.wechat-relay`) with `--bind`, `--token`, `--tls`, `--tls-cert/--tls-key`, `--public-url`, `--heartbeat-secs`, `--auto-update/--no-auto-update`, `--uninstall` |
| `scripts/start-tunnel.sh` | Bash | One-command encrypted HTTPS/WSS tunnel via **Cloudflare Tunnel** (`cloudflared`) or **Tailscale Serve** (supports `--tls` for local TLS origin) |

## Quick Start

### 1. Build Rust Workspace + Native `.app` Bundle
```bash
# Build Rust crates (wechat-relay, wechat-mcp)
cargo build --release --workspace

# Build signed native macOS WeChatDesktop.app (pass --install to copy to /Applications, --dmg for DMG)
./scripts/bundle-desktop-app.sh --install
```

### 2. Run the 2-Way Relay on the Host Mac (running official WeChat)
```bash
# One-line setup on your dedicated Host / AI Mac (downloads latest release + installs auto-updating LaunchAgent):
curl -fsSL https://raw.githubusercontent.com/hongkongkiwi-ai-lab/WeChat-Relay/main/scripts/install.sh | bash -s -- \
  --relay-service --bind 0.0.0.0:8765 --token my-secret-token --tls --skip-app

# Or run manually with native TLS 1.3 + background auto-updates:
./target/release/wechat-relay --bind 0.0.0.0:8765 --token my-secret-token --tls --auto-update

# Check / apply an update manually anytime:
./target/release/wechat-relay --self-update
```

### 3. Launch the Native SwiftUI macOS WeChat Clone (or Built-in Web Client!)
- **Native macOS App**: Open `/Applications/WeChatDesktop.app` and enter your Relay URL (`https://<host-mac>:8765`), Bearer Token, and (for self-signed LAN TLS) the SHA-256 fingerprint printed on startup.
- **Built-in Web Client**: Open `https://<host-mac>:8765/` in any browser (Mac, Windows, Linux, iPad, iPhone) — full 2-way real-time WeChat Web UI served directly from `wechat-relay`.

### 4. Connect MCP Clients (Claude Desktop, Claude Code, Cursor, Codex, Antigravity)
Print ready-to-paste client configs for all major MCP clients:
```bash
./target/release/wechat-mcp --relay https://<host-mac>:8765 --token my-secret-token --print-config
```
- **Local Stdio**: `./target/release/wechat-mcp`
- **Remote Stdio over Encrypted TLS**: `./target/release/wechat-mcp --relay https://<host-mac>:8765 --token my-secret-token --tls-ca ~/Library/Application\ Support/WeChatRelay/tls/cert.pem`
- **Direct Streamable HTTP MCP**: `POST https://<host-mac>:8765/mcp` (with `Authorization: Bearer <TOKEN>` or `X-Relay-Token: <TOKEN>`)

### 5. Remote Access over Encrypted HTTPS (Cloudflare Tunnel or Tailscale Serve)
```bash
# Option A: Cloudflare Tunnel (works from anywhere over the internet, zero port forwarding; pass --tls if relay uses --tls)
./scripts/start-tunnel.sh cloudflare 8765

# Option B: Tailscale Serve (zero-config Let's Encrypt HTTPS on your private tailnet; pass --tls if relay uses --tls)
./scripts/start-tunnel.sh tailscale 8765
```

## Relay HTTP & WebSocket API
- `GET /health` — Relay health, version, auto-update status, & subscriber count
- `GET /metrics` — Prometheus metrics (full-access token required)
- `GET /api/v1/audit` — Recent audit log entries (full-access token required)
- `GET /api/v1/update/status` — Auto-update status (`current_version`, `latest_version`, `update_available`, `last_checked_at`)
- `POST /api/v1/update/check?apply=true` — Trigger an on-demand update check (or apply & restart with `apply=true`)
- `GET /api/v1/sync?since_seq=<N>&pid=<PID>` — Protocol v2 delta event replay / snapshot sync
- `GET /api/v1/instances` — List all running WeChat instances on the host Mac (with PID, window title, active chat)
- `GET /api/v1/status?pid=<PID>` — Permissions, Dark/Light mode, and active chat
- `GET /api/v1/chats?pid=<PID>&limit=20` — Live sidebar chats (also synced to SQLite)
- `GET /api/v1/messages?chat_name=<NAME>&pid=<PID>&limit=20` — Live chat messages (also synced to SQLite)
- `GET /api/v1/cache/stats` — SQLite cache statistics (cached chats, messages, DB path)
- `GET /api/v1/cache/chats?pid=<PID>` — Instant cached sidebar chats from SQLite
- `GET /api/v1/cache/messages?chat_name=<NAME>&pid=<PID>&limit=50` — Instant cached message history from SQLite
- `GET /api/v1/cache/search?q=<QUERY>&pid=<PID>` — Instant full-text search across cached messages
- `POST /api/v1/invoke` — Execute any of the 32 `WeChatCommand` RPCs
- `POST /api/v1/media/upload`, `GET /api/v1/media/{id}`, `GET /api/v1/media/file?path=<PATH>`, `GET /api/v1/avatars?name=<NAME>` — Media upload, download, and avatar serving
- `POST /mcp`, `GET /mcp`, `DELETE /mcp` — Streamable HTTP MCP endpoint (JSON-RPC 2.0 + SSE event stream + session termination)
- `GET /ws?pid=<PID>` — 2-way WebSocket (`Authorization: Bearer <TOKEN>` / `X-Relay-Token: <TOKEN>`, live `subscribe` to switch PIDs dynamically, `unread_update`, `new_messages`, `message_sent`, `status_changed`)

## All 35 MCP / Relay Tools (32 Live + 3 Instant SQLite Cache)
- **Diagnostics & Multi-Instance**: `wechat_status`, `list_wechat_instances`, `get_login_qr`
- **Inbox, Reading & Polling**: `list_recent_chats`, `poll_unread_updates`, `fetch_messages_by_chat`
- **Instant SQLite Cache (Zero GUI Disruption)**: `list_cached_chats`, `get_cached_messages`, `search_cached_messages`
- **Search**: `search_chat_messages`, `search_chat_history`
- **Messaging, Audio & Stickers**: `reply_to_messages_by_chat` (text/images/files/audio/quotes/@mentions), `send_sticker` (emoji code, favorite sticker index, or GIF/PNG/WEBP file), `transcribe_voice` (Audio-to-Text `转文字`), `forward_message_by_chat`, `recall_message`, `delete_message`
- **Media & Links**: `download_chat_media` (native Save As + hi-res crop fallback), `read_chat_link`
- **Session Management**: `manage_chat_session` (`pin`/`unpin`/`mute`/`unmute`/`mark_read`/`mark_unread`/`hide`/`delete`)
- **Chat & Group Management**: `get_chat_info`, `edit_contact_info`, `edit_group_chat_info`, `create_group_chat`, `manage_group_chat`
- **Contacts & Friends**: `add_contact_by_wechat_id`, `list_contacts`, `list_friend_requests`, `handle_friend_request`, `manage_contact`
- **Moments**: `read_moments`, `interact_moment`, `publish_moment`
- **Favorites**: `favorite_message`, `list_favorites`

## License
MIT
