use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::commands::WeChatCommand;
use crate::types::{ChatMessage, ChatSession, ToolResponse, UnreadDelta, WeChatInstance};

/// Relay wire protocol version.
/// v2 adds monotonic event `seq` numbers, server-side event replay, `sync` /
/// `sync_snapshot` catch-up, `idempotency_key` deduplication, and active
/// heartbeat metadata for Cloudflare Tunnels / Tailscale / LAN resilience.
pub const RELAY_PROTOCOL_VERSION: u32 = 2;

fn default_protocol_version() -> u32 {
    1
}

/// Events pushed from `wechat-relay` to all connected clients (WeChat Desktop clones & MCP servers).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RelayEvent {
    Connected {
        relay_version: String,
        #[serde(default = "default_protocol_version")]
        protocol_version: u32,
        host_name: String,
        instances: Vec<WeChatInstance>,
        #[serde(default)]
        latest_seq: u64,
        #[serde(default)]
        heartbeat_interval_ms: u64,
        timestamp: DateTime<Utc>,
    },
    Subscribed {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pid: Option<i32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        active_chat: Option<String>,
        #[serde(default)]
        latest_seq: u64,
        timestamp: DateTime<Utc>,
    },
    SyncSnapshot {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pid: Option<i32>,
        #[serde(default)]
        latest_seq: u64,
        instances: Vec<WeChatInstance>,
        chats: Vec<ChatSession>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        active_chat: Option<String>,
        #[serde(default)]
        messages: Vec<ChatMessage>,
        #[serde(default)]
        total_unread: u32,
        #[serde(default)]
        replayed_from_gap: bool,
        timestamp: DateTime<Utc>,
    },
    UnreadUpdate {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pid: Option<i32>,
        chats: Vec<ChatSession>,
        deltas: Vec<UnreadDelta>,
        total_unread: u32,
        timestamp: DateTime<Utc>,
    },
    NewMessages {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pid: Option<i32>,
        chat_name: String,
        messages: Vec<ChatMessage>,
        timestamp: DateTime<Utc>,
    },
    MessageSent {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pid: Option<i32>,
        chat_name: String,
        messages: Vec<String>,
        file_count: usize,
        timestamp: DateTime<Utc>,
    },
    ToolExecuted {
        request_id: String,
        tool: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pid: Option<i32>,
        ok: bool,
        timestamp: DateTime<Utc>,
    },
    StatusChanged {
        active_chat: Option<String>,
        screen_locked: bool,
        instances: Vec<WeChatInstance>,
        timestamp: DateTime<Utc>,
    },
    Heartbeat {
        #[serde(default)]
        latest_seq: u64,
        #[serde(default)]
        uptime_secs: u64,
        timestamp: DateTime<Utc>,
    },
}

impl RelayEvent {
    /// Return the WeChat PID associated with this event, if instance-scoped.
    pub fn pid(&self) -> Option<i32> {
        match self {
            Self::Subscribed { pid, .. }
            | Self::SyncSnapshot { pid, .. }
            | Self::UnreadUpdate { pid, .. }
            | Self::NewMessages { pid, .. }
            | Self::MessageSent { pid, .. }
            | Self::ToolExecuted { pid, .. } => *pid,
            Self::Connected { .. } | Self::StatusChanged { .. } | Self::Heartbeat { .. } => None,
        }
    }

    /// Whether this event belongs in the server-side replay ring buffer.
    pub fn is_replayable(&self) -> bool {
        !matches!(
            self,
            Self::Connected { .. }
                | Self::Subscribed { .. }
                | Self::SyncSnapshot { .. }
                | Self::Heartbeat { .. }
        )
    }
}

/// An event paired with its monotonic relay sequence number.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SequencedEvent {
    pub seq: u64,
    #[serde(flatten)]
    pub event: RelayEvent,
}

/// Client -> Relay WebSocket frame.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WsClientMessage {
    Invoke {
        request_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        idempotency_key: Option<String>,
        command: WeChatCommand,
    },
    /// Filter pushed events to a specific WeChat PID (`None` = receive all instances),
    /// optionally hint the client's focused chat and request replay since `last_seq`.
    Subscribe {
        #[serde(default)]
        pid: Option<i32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        active_chat: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        last_seq: Option<u64>,
    },
    /// Explicitly request missed events since `since_seq` and/or a full state snapshot.
    Sync {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request_id: Option<String>,
        #[serde(default)]
        pid: Option<i32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        active_chat: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        since_seq: Option<u64>,
        #[serde(default)]
        force_refresh: bool,
    },
    Ping,
}

/// Relay -> Client WebSocket frame.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WsServerMessage {
    Event {
        #[serde(default)]
        seq: u64,
        #[serde(flatten)]
        event: RelayEvent,
    },
    Result {
        request_id: String,
        response: ToolResponse,
    },
    Pong {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        server_time: Option<DateTime<Utc>>,
        #[serde(default)]
        latest_seq: u64,
    },
    Error {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request_id: Option<String>,
        message: String,
    },
}

/// HTTP POST /api/v1/invoke request body.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InvokeRequest {
    #[serde(default)]
    pub request_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idempotency_key: Option<String>,
    #[serde(flatten)]
    pub command: WeChatCommand,
}
