use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::commands::WeChatCommand;
use crate::types::{ChatMessage, ChatSession, ToolResponse, UnreadDelta, WeChatInstance};

/// Events pushed from `wechat-relay` to all connected clients (WeChat Desktop clones & MCP servers).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RelayEvent {
    Connected {
        relay_version: String,
        host_name: String,
        instances: Vec<WeChatInstance>,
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
        timestamp: DateTime<Utc>,
    },
}

impl RelayEvent {
    /// Return the WeChat PID associated with this event, if instance-scoped.
    pub fn pid(&self) -> Option<i32> {
        match self {
            Self::UnreadUpdate { pid, .. }
            | Self::NewMessages { pid, .. }
            | Self::MessageSent { pid, .. }
            | Self::ToolExecuted { pid, .. } => *pid,
            Self::Connected { .. } | Self::StatusChanged { .. } | Self::Heartbeat { .. } => None,
        }
    }
}

/// Client -> Relay WebSocket frame.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WsClientMessage {
    Invoke {
        request_id: String,
        command: WeChatCommand,
    },
    /// Filter pushed events to a specific WeChat PID (`None` = receive all instances).
    Subscribe {
        #[serde(default)]
        pid: Option<i32>,
    },
    Ping,
}

/// Relay -> Client WebSocket frame.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WsServerMessage {
    Event(RelayEvent),
    Result {
        request_id: String,
        response: ToolResponse,
    },
    Pong,
    Error {
        message: String,
    },
}

/// HTTP POST /api/v1/invoke request body.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InvokeRequest {
    #[serde(default)]
    pub request_id: Option<String>,
    #[serde(flatten)]
    pub command: WeChatCommand,
}
