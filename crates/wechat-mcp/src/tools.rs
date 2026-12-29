use serde_json::{json, Value};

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

/// Complete MCP tool catalog (all 29 tools: 15 upstream + 14 new).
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
            true,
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
    ]
}
