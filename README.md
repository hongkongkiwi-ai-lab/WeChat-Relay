# WeChat-Relay (Rust + SwiftUI Monorepo)

Native Rust rewrite & expansion of WeChat automation for macOS, plus a **2-way Multi-Instance Relay Server with SQLite Cache** and a **native SwiftUI macOS WeChat 4.x Desktop Clone** so you can run WeChat + MCP across multiple computers from one official WeChat host Mac.

```
┌───────────────────────── Official WeChat (macOS Host) ─────────────────────────┐
│  Apple Vision OCR + SkyLight/CGEvent background routing + AX API               │
│  Supports multiple concurrent WeChat macOS instances (isolated by PID)         │
│     ▲                                                                          │
│  wechat-core (native Rust + Objective-C bridge, 31 operations)                 │
│     ▲                                                                          │
│  wechat-relay (2-way HTTP + WebSocket + SQLite Cache + Media + /mcp HTTP)      │
└─────┬────────────────────────────────────────────────────────────────────┬─────┘
      │ WS + HTTP (LAN / Tailscale)                                        │ Stdio / HTTP
      ▼                                                                    ▼
┌────────────────────────────────────────┐   ┌───────────────────────────────────┐
│  WeChatDesktop.app (SwiftUI macOS 14+) │   │  wechat-mcp (31-tool MCP server)  │
│  Official WeChat 4.x UI: Dark Rail,    │   │  Claude Code, Codex, Cursor,      │
│  Pointed Bubbles, Inline Audio/Images, │   │  Antigravity (local or --relay,   │
│  Slide-Over Drawer, Contacts, Moments, │   │  pin to instance with --pid)      │
│  Favorites, Instant SQLite Search      │   └───────────────────────────────────┘
└────────────────────────────────────────┘
```

## Workspace Targets

| Path | Language / Target | Role |
|---|---|---|
| `crates/wechat-protocol` | Rust lib | Shared 2-way wire protocol: 31 `WeChatCommand` RPCs (all PID-aware), `RelayEvent` (`NewMessages`, `UnreadUpdate`, `StatusChanged`, etc.), `WsClientMessage`/`WsServerMessage`, `ToolResponse` |
| `crates/wechat-core` | Rust + Obj-C lib | Native macOS WeChat engine (Vision OCR, `CGEventPostToPid`, `SLPSPostEventRecordTo`, AX, `FairGuiLock`, per-PID unread baselines, all 31 ops) |
| `crates/wechat-relay` | Rust bin (`wechat-relay`) | 2-way HTTP + WebSocket relay server with **SQLite message & chat cache** (`~/Library/Application Support/WeChatRelay/cache.db`), live active-chat message push, multi-instance PID routing & WS subscription filtering, `POST /api/v1/media/upload`, `GET /api/v1/media/{id}`, `POST /mcp` Streamable HTTP MCP, and Web UI |
| `crates/wechat-mcp` | Rust bin (`wechat-mcp`) | Stdio JSON-RPC 2.0 MCP server exposing all **31 tools** (local macOS or remote `--relay http://<host>:8765`, optional `--pid <PID>` / `WECHAT_PID`) |
| `apps/WeChatDesktop` | **Swift 5.9 / SwiftUI macOS 14+** | Native macOS **WeChat 4.x Desktop Clone** matching the official macOS WeChat interface: 60pt dark icon rail, adaptive Light/Dark `#07C160`/`#95EC69` theme, pointed chat bubbles, inline `AVAudioPlayer` voice playback, inline image/sticker rendering & lightbox, slide-over Chat Info drawer with Mute/Sticky toggles, 2-pane Contacts profile cards, Moments cover banner & inline commenting, categorized Favorites, Instant SQLite + Live Search, Multi-Instance PID Switcher, Dock Badge & Native Notifications |
| `scripts/bundle-desktop-app.sh` | Bash + Swift | Builds `dist/WeChatDesktop.app` with `Info.plist` (`NSMicrophoneUsageDescription`), generated `.icns` icon, ad-hoc codesign, and optional `--dmg` / `--install` |
| `scripts/install-launchagent.sh` | Bash | Installs a macOS LaunchAgent (`com.hongkongkiwi.wechat-relay`) so `wechat-relay` runs automatically on login |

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
# Local only:
./target/release/wechat-relay

# LAN / Tailscale (with bearer token & custom SQLite cache path):
./target/release/wechat-relay --bind 0.0.0.0:8765 --token my-secret-token

# Or install as a background macOS LaunchAgent:
./scripts/install-launchagent.sh --bind 0.0.0.0:8765 --token my-secret-token
```

### 3. Launch the Native SwiftUI macOS WeChat Clone (on any Mac!)
Open `/Applications/WeChatDesktop.app` (or `dist/WeChatDesktop.app`) and enter your Host Mac's Relay URL + Bearer Token in **Settings**, or launch via env vars:
```bash
WECHAT_RELAY_URL="http://<host-mac>:8765" WECHAT_RELAY_TOKEN="my-secret-token" \
  open dist/WeChatDesktop.app
```

### 4. Connect MCP Clients (Claude Code, Codex, Cursor, Antigravity)
- **Local Stdio**: `./target/release/wechat-mcp`
- **Remote Stdio via Relay**: `./target/release/wechat-mcp --relay http://<host-mac>:8765 --token my-secret-token`
- **Pin to a Specific WeChat Instance**: add `--pid <PID>` (or `WECHAT_PID=<PID>`)
- **Direct Streamable HTTP MCP**: `POST http://<host-mac>:8765/mcp` (with `Authorization: Bearer my-secret-token`)

## Relay HTTP & WebSocket API
- `GET /health` — Relay health & subscriber count
- `GET /api/v1/instances` — List all running WeChat instances on the host Mac (with PID, window title, active chat)
- `GET /api/v1/status?pid=<PID>` — Permissions, Dark/Light mode, and active chat
- `GET /api/v1/chats?pid=<PID>&limit=20` — Live sidebar chats (also synced to SQLite)
- `GET /api/v1/messages?chat_name=<NAME>&pid=<PID>&limit=20` — Live chat messages (also synced to SQLite)
- `GET /api/v1/cache/stats` — SQLite cache statistics (cached chats, messages, DB path)
- `GET /api/v1/cache/chats?pid=<PID>` — Instant cached sidebar chats from SQLite
- `GET /api/v1/cache/messages?chat_name=<NAME>&pid=<PID>&limit=50` — Instant cached message history from SQLite
- `GET /api/v1/cache/search?q=<QUERY>&pid=<PID>` — Instant full-text search across cached messages
- `POST /api/v1/invoke` — Execute any of the 31 `WeChatCommand` RPCs
- `POST /api/v1/media/upload` & `GET /api/v1/media/{id}` — Binary media upload & download for remote clients
- `GET /ws?pid=<PID>&token=<TOKEN>` — 2-way WebSocket (supports live `subscribe` to switch PIDs dynamically, `unread_update`, `new_messages`, `message_sent`, `status_changed`)

## All 31 MCP / Relay Tools
- **Diagnostics & Multi-Instance**: `wechat_status`, `list_wechat_instances`
- **Inbox, Reading & Polling**: `list_recent_chats`, `poll_unread_updates`, `fetch_messages_by_chat`
- **Search**: `search_chat_messages`, `search_chat_history`
- **Messaging, Audio & Stickers**: `reply_to_messages_by_chat` (text/images/files/audio/quotes/@mentions), `send_sticker` (emoji code, favorite sticker index, or GIF/PNG/WEBP file), `transcribe_voice` (Audio-to-Text `转文字`), `forward_message_by_chat`, `recall_message`, `delete_message`
- **Media & Links**: `download_chat_media` (native Save As + hi-res crop fallback), `read_chat_link`
- **Session Management**: `manage_chat_session` (`pin`/`unpin`/`mute`/`unmute`/`mark_read`/`mark_unread`/`hide`/`delete`)
- **Chat & Group Management**: `get_chat_info`, `edit_contact_info`, `edit_group_chat_info`, `create_group_chat`, `manage_group_chat`
- **Contacts & Friends**: `add_contact_by_wechat_id`, `list_contacts`, `list_friend_requests`, `handle_friend_request`, `manage_contact`
- **Moments**: `read_moments`, `interact_moment`, `publish_moment`
- **Favorites**: `favorite_message`, `list_favorites`

### 5. Remote Access over HTTPS (Tailscale Serve)
For encrypted remote access from other Macs over Tailscale without managing TLS certificates manually:
```bash
# On the Host Mac running wechat-relay on port 8765:
tailscale serve --bg https / http://127.0.0.1:8765
```
Then point `WeChatDesktop.app` or `wechat-mcp --relay` at `https://<your-mac>.<tailnet>.ts.net` with your Bearer Token.

## License
MIT
