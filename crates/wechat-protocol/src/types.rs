use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// Standard structured response envelope shared across Core, Relay, MCP, and Desktop.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolResponse {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hint: Option<String>,
    #[serde(flatten)]
    pub fields: Map<String, Value>,
}

impl ToolResponse {
    pub fn ok(fields: Map<String, Value>) -> Self {
        Self {
            ok: true,
            error_code: None,
            error: None,
            hint: None,
            fields,
        }
    }

    pub fn ok_value(val: Value) -> Self {
        match val {
            Value::Object(map) => Self::ok(map),
            other => {
                let mut map = Map::new();
                map.insert("result".to_string(), other);
                Self::ok(map)
            }
        }
    }

    pub fn err(error_code: impl Into<String>, error: impl Into<String>) -> Self {
        Self {
            ok: false,
            error_code: Some(error_code.into()),
            error: Some(error.into()),
            hint: None,
            fields: Map::new(),
        }
    }

    pub fn with_hint(mut self, hint: impl Into<String>) -> Self {
        self.hint = Some(hint.into());
        self
    }

    pub fn with_field(mut self, key: impl Into<String>, value: Value) -> Self {
        self.fields.insert(key.into(), value);
        self
    }

    pub fn to_json_value(&self) -> Value {
        serde_json::to_value(self).unwrap_or_else(|_| {
            serde_json::json!({
                "ok": false,
                "error_code": "serialization_error",
                "error": "Failed to serialize tool response"
            })
        })
    }
}

/// Logical rectangle in window-local or screen coordinates (top-left origin).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    pub fn right(&self) -> f64 {
        self.x + self.width
    }

    pub fn bottom(&self) -> f64 {
        self.y + self.height
    }

    pub fn center(&self) -> (f64, f64) {
        (self.x + self.width / 2.0, self.y + self.height / 2.0)
    }

    pub fn contains_point(&self, px: f64, py: f64) -> bool {
        px >= self.x && px <= self.right() && py >= self.y && py <= self.bottom()
    }

    pub fn intersection_area(&self, other: &Rect) -> f64 {
        let ix0 = self.x.max(other.x);
        let iy0 = self.y.max(other.y);
        let ix1 = self.right().min(other.right());
        let iy1 = self.bottom().min(other.bottom());
        if ix1 <= ix0 || iy1 <= iy0 {
            0.0
        } else {
            (ix1 - ix0) * (iy1 - iy0)
        }
    }

    pub fn iou(&self, other: &Rect) -> f64 {
        let inter = self.intersection_area(other);
        if inter <= 0.0 {
            return 0.0;
        }
        let union = self.width * self.height + other.width * other.height - inter;
        if union > 0.0 {
            inter / union
        } else {
            0.0
        }
    }

    pub fn clamp(&self, max_w: f64, max_h: f64) -> Rect {
        let x0 = self.x.clamp(0.0, max_w);
        let y0 = self.y.clamp(0.0, max_h);
        let x1 = self.right().clamp(x0, max_w);
        let y1 = self.bottom().clamp(y0, max_h);
        Rect::new(x0, y0, x1 - x0, y1 - y0)
    }

    pub fn union(&self, other: &Rect) -> Rect {
        let x0 = self.x.min(other.x);
        let y0 = self.y.min(other.y);
        let x1 = self.right().max(other.right());
        let y1 = self.bottom().max(other.bottom());
        Rect::new(x0, y0, (x1 - x0).max(0.0), (y1 - y0).max(0.0))
    }
}

/// Running WeChat process & main window summary (supports multiple WeChat instances).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatInstance {
    pub pid: i32,
    pub window_id: u32,
    pub title: String,
    pub bounds: Rect,
    pub is_frontmost: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active_chat: Option<String>,
}

/// Diagnostics & permissions status for the host Mac running WeChat.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatStatus {
    pub accessibility_trusted: bool,
    pub screen_recording_granted: bool,
    pub screen_locked: bool,
    pub dark_mode: Option<bool>,
    pub ui_language: Option<String>,
    pub instances: Vec<WeChatInstance>,
    pub active_chat: Option<String>,
    /// Login state of the WeChat host window: "logged_in", "qr_login", "locked", or "not_running".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub login_state: Option<String>,
}

/// Single chat row in WeChat's left sidebar.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ChatSession {
    pub name: String,
    #[serde(default)]
    pub unread: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unread_count: Option<u32>,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub mentioned_me: bool,
    #[serde(default)]
    pub has_draft: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<String>,
    #[serde(default)]
    pub is_active: bool,
}

/// Sender role for a message bubble in a chat.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum MessageSender {
    #[serde(rename = "SELF")]
    SelfUser,
    #[serde(rename = "OTHER")]
    Other,
    #[serde(rename = "SYSTEM")]
    System,
}

/// A single message in a WeChat conversation.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChatMessage {
    pub sender: MessageSender,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sender_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub msg_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_voice: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub voice_transcribed: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub voice_duration_sec: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quoted_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub forwarded_messages: Option<Vec<ChatMessage>>,
}

/// Unread delta returned by `poll_unread_updates` and broadcast over WebSocket.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UnreadDelta {
    pub name: String,
    pub previous_unread: u32,
    pub current_unread: u32,
    pub mentioned_me: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time: Option<String>,
}

/// Search hit from `search_chat_messages` or `search_chat_history`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SearchHit {
    pub chat_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sender: Option<String>,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
}

/// Contact or group metadata from `get_chat_info`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChatInfo {
    pub chat_name: String,
    pub is_group: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub member_count: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group_notice: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group_remark: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub my_alias: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub members: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wechat_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nickname: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remark: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
}

/// A comment on a Moment post.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MomentComment {
    pub author: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    pub text: String,
}

/// A single Moment post.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MomentItem {
    pub author: String,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time: Option<String>,
    #[serde(default)]
    pub media_count: u32,
    #[serde(default)]
    pub likes: Vec<String>,
    #[serde(default)]
    pub comments: Vec<MomentComment>,
}

/// A contact entry from the Contacts tab.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContactEntry {
    pub name: String,
    pub section: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wechat_id: Option<String>,
    #[serde(default)]
    pub is_starred: bool,
}

/// An incoming friend request from New Friends.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FriendRequest {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    pub status: String,
}

/// A saved item in WeChat Favorites.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FavoriteItem {
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_type: Option<String>,
}
