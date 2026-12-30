use serde_json::{Value, json};

fn tool(name: &str, description: &str, schema: Value, read_only: bool, destructive: bool) -> Value {
    json!({
        "name": name,
        "description": description,
        "inputSchema": schema,
        "annotations": {
            "readOnlyHint": read_only,
            "destructiveHint": destructive,
            "idempotentHint": read_only,
            "openWorldHint": !read_only
        }
    })
}

/// Supported MCP protocol versions, ordered newest to oldest.
pub const SUPPORTED_MCP_PROTOCOL_VERSIONS: &[&str] = &["2025-06-18", "2025-03-26", "2024-11-05"];

/// Negotiate the MCP protocol version with the client per spec.
/// Echoes the client's requested version if supported; otherwise falls back to `2025-03-26`.
pub fn negotiate_mcp_protocol_version(requested: Option<&str>) -> &'static str {
    if let Some(req) = requested {
        for &supported in SUPPORTED_MCP_PROTOCOL_VERSIONS {
            if req == supported {
                return supported;
            }
        }
    }
    "2025-03-26"
}

/// Complete MCP tool catalog (32 live GUI tools + 3 instant SQLite cache tools = 35 tools).
pub fn all_mcp_tools() -> Vec<Value> {
    vec![
        // ── Diagnostics & Multi-Instance ──
        tool(
            "wechat_status",
            "Check macOS Accessibility/Screen Recording permissions, screen lock state, dark mode, active chat, and all running WeChat instances.",
            json!({
                "type": "object",
                "properties": {
                    "pid": { "type": "integer", "description": "Optional WeChat process PID when multiple instances are running." }
                }
            }),
            true,
            false,
        ),
        tool(
            "list_wechat_instances",
            "List all running WeChat macOS instances with their PID, window_id, bounds, and frontmost state.",
            json!({ "type": "object", "properties": {} }),
            true,
            false,
        ),
        tool(
            "get_login_qr",
            "Capture the macOS WeChat login/QR window as a base64 PNG so remote clients can scan to re-login WeChat.",
            json!({
                "type": "object",
                "properties": {
                    "pid": { "type": "integer", "description": "Optional WeChat process PID." }
                }
            }),
            false,
            false,
        ),
        // ── Inbox, Reading & Polling ──
        tool(
            "list_recent_chats",
            "List recent WeChat sidebar chats with unread counts, @mentions, drafts, timestamps, and message previews without clicking or clearing unread state.",
            json!({
                "type": "object",
                "properties": {
                    "limit": { "type": "integer", "default": 20 },
                    "unread_only": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        tool(
            "poll_unread_updates",
            "Poll WeChat sidebar for newly arrived unread messages since the last poll, returning deltas and updated chat list.",
            json!({
                "type": "object",
                "properties": {
                    "reset_baseline": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        tool(
            "fetch_messages_by_chat",
            "Read messages from a chat in pages with timestamps, sender classification (SELF/OTHER/SYSTEM), voice detection, and pagination.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "limit": { "type": "integer", "default": 20 },
                    "offset": { "type": "integer", "default": 0 },
                    "expand_forwarded": { "type": "boolean", "default": true },
                    "transcribe_voice": { "type": "boolean", "default": true },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        // ── Search ──
        tool(
            "search_chat_messages",
            "Search WeChat's local full-text chat history across all chats or within a specific chat.",
            json!({
                "type": "object",
                "required": ["query"],
                "properties": {
                    "query": { "type": "string" },
                    "chat_name": { "type": "string" },
                    "limit": { "type": "integer", "default": 20 },
                    "offset": { "type": "integer", "default": 0 },
                    "max_chats": { "type": "integer", "default": 5 },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        tool(
            "search_chat_history",
            "Filter a chat's history by category (all/files/media/links/music/mini_programs/channels), keyword, or date range.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "category": { "type": "string", "default": "all" },
                    "query": { "type": "string" },
                    "date_from": { "type": "string" },
                    "date_to": { "type": "string" },
                    "limit": { "type": "integer", "default": 20 },
                    "offset": { "type": "integer", "default": 0 },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        // ── Sending, Replying, Forwarding, Recall, Delete ──
        tool(
            "reply_to_messages_by_chat",
            "Send text messages, images/files, quoted replies, and @mentions to a WeChat chat.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "messages": { "type": "array", "items": { "type": "string" }, "default": [] },
                    "file_paths": { "type": "array", "items": { "type": "string" }, "default": [] },
                    "quote_message": { "type": "string" },
                    "quote_sender": { "type": "string" },
                    "quote_occurrence": { "type": "integer", "default": 1 },
                    "mention_users": { "type": "array", "items": { "type": "string" }, "default": [] },
                    "mention_all": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "forward_message_by_chat",
            "Forward a message or media bubble to 1-9 chats. Dry-runs by default unless confirm_forward=true.",
            json!({
                "type": "object",
                "required": ["to_chat_name"],
                "properties": {
                    "to_chat_name": { "type": "array", "items": { "type": "string" } },
                    "from_chat_name": { "type": "string" },
                    "query": { "type": "string" },
                    "message_type": { "type": "string" },
                    "occurrence": { "type": "integer", "default": 1 },
                    "leave_message": { "type": "string" },
                    "confirm_forward": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "recall_message",
            "Recall a recently sent message (within WeChat's 2-minute recall window). Dry-runs unless confirm=true.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "query": { "type": "string" },
                    "occurrence": { "type": "integer", "default": 1 },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            true,
        ),
        tool(
            "delete_message",
            "Delete a message locally from a chat. Dry-runs unless confirm=true.",
            json!({
                "type": "object",
                "required": ["chat_name", "query"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "query": { "type": "string" },
                    "occurrence": { "type": "integer", "default": 1 },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            true,
        ),
        // ── Media & Links ──
        tool(
            "download_chat_media",
            "Save a chat image or media bubble crop to disk and return its path and dimensions.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "query": { "type": "string" },
                    "media_type": { "type": "string" },
                    "occurrence": { "type": "integer", "default": 1 },
                    "output_dir": { "type": "string" },
                    "forwarded_query": { "type": "string" },
                    "sub_index": { "type": "integer" },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "read_chat_link",
            "Extract URLs and link card details from a chat conversation.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "query": { "type": "string" },
                    "occurrence": { "type": "integer", "default": 1 },
                    "forwarded_query": { "type": "string" },
                    "sub_index": { "type": "integer" },
                    "include_content": { "type": "boolean", "default": true },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        // ── Chat Session Management ──
        tool(
            "manage_chat_session",
            "Pin/unpin, mute/unmute, mark read/unread, hide, or delete a chat session from the sidebar.",
            json!({
                "type": "object",
                "required": ["chat_name", "action"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "action": { "type": "string", "enum": ["pin", "unpin", "mute", "unmute", "mark_read", "mark_unread", "hide", "delete"] },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        // ── Chat / Contact / Group Info ──
        tool(
            "get_chat_info",
            "Read contact profile or group chat metadata (member count, notice, alias, drawer lines).",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        tool(
            "edit_contact_info",
            "Set or update a 1-on-1 contact's remark and/or description.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "remark": { "type": "string" },
                    "description": { "type": "string" },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "edit_group_chat_info",
            "Set or update your private group remark and/or your alias in a group chat.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "group_remark": { "type": "string" },
                    "my_alias_in_group": { "type": "string" },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        // ── Group Management ──
        tool(
            "create_group_chat",
            "Create a new WeChat group chat with 2+ members. Dry-runs unless confirm=true.",
            json!({
                "type": "object",
                "required": ["members"],
                "properties": {
                    "members": { "type": "array", "items": { "type": "string" } },
                    "group_name": { "type": "string" },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "manage_group_chat",
            "Invite/remove group members, rename group, edit group notice, or leave group. Dry-runs unless confirm=true.",
            json!({
                "type": "object",
                "required": ["chat_name", "action"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "action": { "type": "string", "enum": ["invite_members", "remove_members", "rename_group", "edit_notice", "leave_group"] },
                    "members": { "type": "array", "items": { "type": "string" }, "default": [] },
                    "new_name": { "type": "string" },
                    "notice": { "type": "string" },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            true,
        ),
        // ── Contacts & Friend Requests ──
        tool(
            "add_contact_by_wechat_id",
            "Send a friend request by WeChat ID or phone number. Dry-runs unless confirm=true.",
            json!({
                "type": "object",
                "required": ["wechat_id"],
                "properties": {
                    "wechat_id": { "type": "string" },
                    "greeting": { "type": "string" },
                    "remark": { "type": "string" },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "list_contacts",
            "Browse or search the WeChat Contacts address book.",
            json!({
                "type": "object",
                "properties": {
                    "query": { "type": "string" },
                    "limit": { "type": "integer", "default": 50 },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        tool(
            "list_friend_requests",
            "List pending incoming friend requests from New Friends.",
            json!({
                "type": "object",
                "properties": {
                    "limit": { "type": "integer", "default": 20 },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        tool(
            "handle_friend_request",
            "Accept or ignore an incoming friend request. Dry-runs unless confirm=true.",
            json!({
                "type": "object",
                "required": ["name", "action"],
                "properties": {
                    "name": { "type": "string" },
                    "action": { "type": "string", "enum": ["accept", "ignore"] },
                    "remark": { "type": "string" },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "manage_contact",
            "Star/unstar, block/unblock, or delete a contact. Dry-runs unless confirm=true.",
            json!({
                "type": "object",
                "required": ["chat_name", "action"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "action": { "type": "string", "enum": ["star", "unstar", "block", "unblock", "delete"] },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            true,
        ),
        // ── Moments ──
        tool(
            "read_moments",
            "Read the global Moments timeline, a contact's album, or your own Moments album.",
            json!({
                "type": "object",
                "properties": {
                    "chat_name": { "type": "string" },
                    "scope": { "type": "string", "default": "timeline" },
                    "limit": { "type": "integer", "default": 10 },
                    "offset": { "type": "integer", "default": 0 },
                    "include_interactions": { "type": "boolean", "default": true },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        tool(
            "interact_moment",
            "Like, unlike, comment, or reply to a comment on a Moment. Dry-runs unless confirm=true.",
            json!({
                "type": "object",
                "required": ["action"],
                "properties": {
                    "action": { "type": "string", "enum": ["like", "unlike", "comment", "reply_comment"] },
                    "chat_name": { "type": "string" },
                    "scope": { "type": "string", "default": "timeline" },
                    "query": { "type": "string" },
                    "author": { "type": "string" },
                    "comment_text": { "type": "string" },
                    "reply_to_author": { "type": "string" },
                    "reply_to_query": { "type": "string" },
                    "comment_index": { "type": "integer" },
                    "confirm": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "publish_moment",
            "Publish a new Moment with text and/or up to 9 images or 1 video. Dry-runs unless publish=true.",
            json!({
                "type": "object",
                "properties": {
                    "content": { "type": "string" },
                    "media_paths": { "type": "array", "items": { "type": "string" }, "default": [] },
                    "publish": { "type": "boolean", "default": false },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        // ── Favorites ──
        tool(
            "favorite_message",
            "Save a chat message into WeChat Favorites.",
            json!({
                "type": "object",
                "required": ["chat_name", "query"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "query": { "type": "string" },
                    "occurrence": { "type": "integer", "default": 1 },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "list_favorites",
            "List or search saved items in WeChat Favorites.",
            json!({
                "type": "object",
                "properties": {
                    "query": { "type": "string" },
                    "limit": { "type": "integer", "default": 20 },
                    "pid": { "type": "integer" }
                }
            }),
            true,
            false,
        ),
        // ── Stickers & Voice Audio (NEW) ──
        tool(
            "send_sticker",
            "Send a sticker or emoji to a WeChat chat via local GIF/PNG/WEBP file, built-in emoji code (e.g. '[Smile]', '[Doge]'), or Favorite Sticker grid index.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "file_path": { "type": "string" },
                    "emoji_code": { "type": "string" },
                    "favorite_index": { "type": "integer" },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        tool(
            "transcribe_voice",
            "Trigger WeChat's native Audio-to-Text ('转文字') on a voice message bubble and return the updated chat messages.",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string" },
                    "query": { "type": "string" },
                    "occurrence": { "type": "integer", "default": 1 },
                    "pid": { "type": "integer" }
                }
            }),
            false,
            false,
        ),
        // ── Instant SQLite Cache Tools (Zero GUI Disruption / Works While Locked) ──
        tool(
            "list_cached_chats",
            "Instantly list recently cached WeChat sidebar chats from the local SQLite cache (<5ms, zero GUI interaction, works even when the Mac screen is locked).",
            json!({
                "type": "object",
                "properties": {
                    "pid": { "type": "integer", "description": "Optional WeChat PID filter." },
                    "unread_only": { "type": "boolean", "default": false, "description": "If true, return only chats marked unread in the cache." },
                    "limit": { "type": "integer", "default": 50, "description": "Maximum number of cached chats to return." }
                }
            }),
            true,
            false,
        ),
        tool(
            "get_cached_messages",
            "Instantly fetch cached message history for a chat from the local SQLite cache (<5ms, zero GUI interaction, works even when the Mac screen is locked).",
            json!({
                "type": "object",
                "required": ["chat_name"],
                "properties": {
                    "chat_name": { "type": "string", "description": "Exact chat or group name." },
                    "limit": { "type": "integer", "default": 50, "description": "Maximum number of messages to return." },
                    "offset": { "type": "integer", "default": 0, "description": "Pagination offset from most recent message." },
                    "pid": { "type": "integer", "description": "Optional WeChat PID filter." }
                }
            }),
            true,
            false,
        ),
        tool(
            "search_cached_messages",
            "Instantly search across all cached WeChat messages using SQLite FTS5 full-text + CJK substring search (<5ms, zero GUI interaction, works even when the Mac screen is locked).",
            json!({
                "type": "object",
                "required": ["query"],
                "properties": {
                    "query": { "type": "string", "description": "Search query (supports English prefix matching and CJK substrings)." },
                    "limit": { "type": "integer", "default": 30, "description": "Maximum number of hits to return." },
                    "pid": { "type": "integer", "description": "Optional WeChat PID filter." }
                }
            }),
            true,
            false,
        ),
    ]
}

/// Static MCP resources exposed by both `wechat-mcp` and `wechat-relay /mcp`.
pub fn all_mcp_resources() -> Vec<Value> {
    vec![
        json!({
            "uri": "wechat://status",
            "name": "WeChat Relay Status",
            "description": "Live health, protocol version, cache stats, and running WeChat instances.",
            "mimeType": "application/json"
        }),
        json!({
            "uri": "wechat://chats",
            "name": "Cached WeChat Chats",
            "description": "Recently cached WeChat sidebar chats with unread counts, timestamps, and message previews (zero GUI interaction).",
            "mimeType": "application/json"
        }),
        json!({
            "uri": "wechat://cache/stats",
            "name": "WeChat SQLite Cache Stats",
            "description": "SQLite FTS5 cache database path, total cached chats, and total cached messages.",
            "mimeType": "application/json"
        }),
    ]
}

/// Parameterized MCP resource templates exposed by both `wechat-mcp` and `wechat-relay /mcp`.
pub fn all_mcp_resource_templates() -> Vec<Value> {
    vec![
        json!({
            "uriTemplate": "wechat://chats/{chat_name}/messages",
            "name": "Cached Chat Messages",
            "description": "Chronological cached message history for a specific WeChat chat or group (URL-encode chat_name if it contains spaces or '/').",
            "mimeType": "application/json"
        }),
        json!({
            "uriTemplate": "wechat://search/{query}",
            "name": "Cached Message Search",
            "description": "Instant SQLite FTS5 + CJK substring search results across all cached WeChat messages.",
            "mimeType": "application/json"
        }),
    ]
}

/// Built-in MCP prompts for common WeChat workflows.
pub fn all_mcp_prompts() -> Vec<Value> {
    vec![
        json!({
            "name": "triage_unread",
            "description": "Scan unread WeChat chats, summarize urgent items by priority, and draft suggested replies without sending anything until confirmed.",
            "arguments": [
                {
                    "name": "limit",
                    "description": "Max unread chats to inspect (default: 10).",
                    "required": false
                }
            ]
        }),
        json!({
            "name": "summarize_chat",
            "description": "Fetch recent messages from a specific WeChat chat or group and produce a concise summary with key decisions and action items.",
            "arguments": [
                {
                    "name": "chat_name",
                    "description": "Exact WeChat contact or group name.",
                    "required": true
                },
                {
                    "name": "limit",
                    "description": "Number of recent messages to summarize (default: 30).",
                    "required": false
                }
            ]
        }),
        json!({
            "name": "search_and_answer",
            "description": "Search WeChat message history (cached first, then live if needed) to answer a question with exact quotes and timestamps.",
            "arguments": [
                {
                    "name": "question",
                    "description": "Question to answer from WeChat history.",
                    "required": true
                },
                {
                    "name": "chat_name",
                    "description": "Optional specific chat to scope the search to.",
                    "required": false
                }
            ]
        }),
        json!({
            "name": "draft_reply",
            "description": "Read the latest messages in a WeChat chat and draft a natural reply matching the conversation's language and tone (does not send automatically).",
            "arguments": [
                {
                    "name": "chat_name",
                    "description": "Exact WeChat contact or group name.",
                    "required": true
                },
                {
                    "name": "intent",
                    "description": "What you want to communicate in the reply.",
                    "required": true
                }
            ]
        }),
    ]
}

/// Render a built-in MCP prompt by name and arguments.
pub fn render_mcp_prompt(name: &str, arguments: &Value) -> Option<Value> {
    match name {
        "triage_unread" => {
            let limit = arguments
                .get("limit")
                .and_then(|v| {
                    v.as_str()
                        .and_then(|s| s.parse::<u32>().ok())
                        .or_else(|| v.as_u64().map(|n| n as u32))
                })
                .unwrap_or(10);
            Some(json!({
                "description": "Triage unread WeChat conversations and draft replies safely.",
                "messages": [
                    {
                        "role": "user",
                        "content": {
                            "type": "text",
                            "text": format!(
                                "Please triage my unread WeChat messages:\n\
                                 1. First call `list_cached_chats` with `unread_only: true` (or `list_recent_chats` with `unread_only: true, limit: {limit}` if the cache is empty).\n\
                                 2. For each unread chat, read the latest messages (`get_cached_messages`, falling back to `fetch_messages_by_chat` if needed).\n\
                                 3. Group them by priority (Urgent / Action Needed / FYI) with a 1-2 sentence summary per chat.\n\
                                 4. Draft suggested replies where appropriate, but DO NOT call `reply_to_messages_by_chat` until I explicitly approve."
                            )
                        }
                    }
                ]
            }))
        }
        "summarize_chat" => {
            let chat_name = arguments
                .get("chat_name")
                .and_then(|v| v.as_str())
                .unwrap_or("<chat_name>");
            let limit = arguments
                .get("limit")
                .and_then(|v| {
                    v.as_str()
                        .and_then(|s| s.parse::<u32>().ok())
                        .or_else(|| v.as_u64().map(|n| n as u32))
                })
                .unwrap_or(30);
            Some(json!({
                "description": format!("Summarize recent WeChat messages in '{}'.", chat_name),
                "messages": [
                    {
                        "role": "user",
                        "content": {
                            "type": "text",
                            "text": format!(
                                "Please summarize the WeChat conversation '{chat_name}':\n\
                                 1. Call `get_cached_messages` for `chat_name: \"{chat_name}\", limit: {limit}` (and call `fetch_messages_by_chat` if more recent live messages are needed).\n\
                                 2. Provide: (a) TL;DR summary, (b) Key decisions/facts, (c) Open questions or action items with owners."
                            )
                        }
                    }
                ]
            }))
        }
        "search_and_answer" => {
            let question = arguments
                .get("question")
                .and_then(|v| v.as_str())
                .unwrap_or("<question>");
            let scope = arguments
                .get("chat_name")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .map(|c| format!(" focusing on chat '{c}'"))
                .unwrap_or_default();
            Some(json!({
                "description": "Search WeChat history and answer with citations.",
                "messages": [
                    {
                        "role": "user",
                        "content": {
                            "type": "text",
                            "text": format!(
                                "Answer this question using my WeChat history{scope}: {question}\n\
                                 1. Start with `search_cached_messages` using key terms from the question.\n\
                                 2. If cached results are insufficient, call `search_chat_messages` or `search_chat_history`.\n\
                                 3. Cite the chat name, sender, and timestamp for each relevant message."
                            )
                        }
                    }
                ]
            }))
        }
        "draft_reply" => {
            let chat_name = arguments
                .get("chat_name")
                .and_then(|v| v.as_str())
                .unwrap_or("<chat_name>");
            let intent = arguments
                .get("intent")
                .and_then(|v| v.as_str())
                .unwrap_or("<intent>");
            Some(json!({
                "description": format!("Draft a contextual reply for '{}'.", chat_name),
                "messages": [
                    {
                        "role": "user",
                        "content": {
                            "type": "text",
                            "text": format!(
                                "Draft a WeChat reply for '{chat_name}' with this intent: {intent}\n\
                                 1. Read the last 15 messages via `get_cached_messages` (or `fetch_messages_by_chat` if not cached).\n\
                                 2. Match the conversation's language (English/Chinese/mixed) and casual/formal tone.\n\
                                 3. Show me the drafted message(s) first and DO NOT send until I confirm."
                            )
                        }
                    }
                ]
            }))
        }
        _ => None,
    }
}

/// Build an MCP `tools/call` result object with text JSON, structuredContent,
/// and an optional native MCP `image` content block when the response references
/// a readable local image file (<= 4 MiB).
pub fn build_mcp_tool_result(tool_resp: &crate::ToolResponse) -> Value {
    let text = serde_json::to_string_pretty(tool_resp).unwrap_or_default();
    let mut content = vec![json!({ "type": "text", "text": text })];

    if tool_resp.ok
        && let Some((mime, b64)) = extract_inline_image(&tool_resp.fields)
    {
        content.push(json!({
            "type": "image",
            "data": b64,
            "mimeType": mime
        }));
    }

    let mut result = json!({
        "content": content,
        "isError": !tool_resp.ok
    });
    if let Ok(structured) = serde_json::to_value(tool_resp) {
        result["structuredContent"] = structured;
    }
    result
}

/// Minimal percent-decoder for `wechat://chats/{chat_name}/messages` URIs.
pub fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn extract_inline_image(fields: &serde_json::Map<String, Value>) -> Option<(&'static str, String)> {
    const MAX_INLINE_IMAGE_BYTES: u64 = 4 * 1024 * 1024;
    const MAX_INLINE_BASE64_LEN: usize = (MAX_INLINE_IMAGE_BYTES as usize).div_ceil(3) * 4;

    // 1. Direct base64 image payloads (e.g. `get_login_qr`).
    if let Some(b64) = fields.get("image_base64").and_then(|v| v.as_str())
        && !b64.is_empty()
        && b64.len() <= MAX_INLINE_BASE64_LEN
    {
        let mime = match fields
            .get("mime_type")
            .and_then(|v| v.as_str())
            .unwrap_or("image/png")
            .to_ascii_lowercase()
            .as_str()
        {
            "image/png" => "image/png",
            "image/jpeg" | "image/jpg" => "image/jpeg",
            "image/gif" => "image/gif",
            "image/webp" => "image/webp",
            _ => "image/png",
        };
        return Some((mime, b64.to_string()));
    }

    // 2. Server-generated local media output fields (deliberately excludes caller-echoed `file_path`).
    let candidate_keys = ["saved_path", "path", "image_path", "local_path"];
    for key in candidate_keys {
        if let Some(p) = fields.get(key).and_then(|v| v.as_str()) {
            let lower = p.to_ascii_lowercase();
            let mime = if lower.ends_with(".png") {
                "image/png"
            } else if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
                "image/jpeg"
            } else if lower.ends_with(".gif") {
                "image/gif"
            } else if lower.ends_with(".webp") {
                "image/webp"
            } else {
                continue;
            };
            let Ok(meta) = std::fs::metadata(p) else {
                continue;
            };
            if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_INLINE_IMAGE_BYTES {
                continue;
            }
            let Ok(bytes) = std::fs::read(p) else {
                continue;
            };
            return Some((mime, encode_base64(&bytes)));
        }
    }
    None
}

/// Zero-dependency RFC 4648 standard base64 encoder.
pub fn encode_base64(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((n >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(n & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::commands::WeChatCommand;

    #[test]
    fn catalog_contains_35_unique_tools() {
        let tools = all_mcp_tools();
        assert_eq!(tools.len(), 35);
        let mut names = std::collections::HashSet::new();
        for t in &tools {
            let name = t["name"].as_str().unwrap();
            assert!(names.insert(name), "duplicate tool name: {name}");
        }
    }

    #[test]
    fn read_only_classification_excludes_qr_download_and_transcribe() {
        assert!(!WeChatCommand::GetLoginQr { pid: None }.is_read_only());
        assert!(
            !WeChatCommand::DownloadChatMedia {
                chat_name: "Alice".into(),
                query: None,
                media_type: None,
                occurrence: 1,
                output_dir: None,
                forwarded_query: None,
                sub_index: None,
                pid: None,
            }
            .is_read_only()
        );
        assert!(
            !WeChatCommand::TranscribeVoice {
                chat_name: "Alice".into(),
                query: None,
                occurrence: 1,
                pid: None,
            }
            .is_read_only()
        );
        assert!(WeChatCommand::WechatStatus { pid: None }.is_read_only());
    }

    #[test]
    fn inline_image_ignores_caller_file_path_and_supports_base64() {
        let qr_resp = crate::ToolResponse::ok_value(json!({
            "mime_type": "image/png",
            "image_base64": "iVBORw0KGgo="
        }));
        let mcp_qr = build_mcp_tool_result(&qr_resp);
        let content = mcp_qr["content"].as_array().unwrap();
        assert_eq!(content.len(), 2);
        assert_eq!(content[1]["type"], "image");
        assert_eq!(content[1]["data"], "iVBORw0KGgo=");

        // Caller-supplied `file_path` (e.g. echoed by send_sticker) must never be read from disk.
        let tmp =
            std::env::temp_dir().join(format!("wechat_mcp_test_inline_{}.png", std::process::id()));
        std::fs::write(&tmp, b"fake-png-bytes").unwrap();
        let sticker_resp = crate::ToolResponse::ok_value(json!({
            "file_path": tmp.to_string_lossy().to_string()
        }));
        let mcp_sticker = build_mcp_tool_result(&sticker_resp);
        assert_eq!(mcp_sticker["content"].as_array().unwrap().len(), 1);

        // Server-generated `path` (e.g. download_chat_media) IS inlined.
        let dl_resp = crate::ToolResponse::ok_value(json!({
            "path": tmp.to_string_lossy().to_string()
        }));
        let mcp_dl = build_mcp_tool_result(&dl_resp);
        assert_eq!(mcp_dl["content"].as_array().unwrap().len(), 2);
        assert_eq!(mcp_dl["content"][1]["type"], "image");
        let _ = std::fs::remove_file(&tmp);
    }

    #[test]
    fn percent_decode_and_base64_roundtrip() {
        assert_eq!(percent_decode("Alice%20Smith%2FDev"), "Alice Smith/Dev");
        assert_eq!(percent_decode("bad%ZZ%2"), "bad%ZZ%2");
        assert_eq!(encode_base64(b""), "");
        assert_eq!(encode_base64(b"f"), "Zg==");
        assert_eq!(encode_base64(b"fo"), "Zm8=");
        assert_eq!(encode_base64(b"foo"), "Zm9v");
    }
}
