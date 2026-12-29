use serde::{Deserialize, Serialize};

/// Unified command enum for all 29 WeChat tools across Core, Relay, MCP, and Desktop.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "tool", content = "args", rename_all = "snake_case")]
pub enum WeChatCommand {
    // ── Diagnostics & Multi-Instance ──
    WechatStatus {
        #[serde(default)]
        pid: Option<i32>,
    },
    ListWechatInstances {},
    GetLoginQr {
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Inbox, Reading & Polling ──
    ListRecentChats {
        #[serde(default = "default_recent_limit")]
        limit: usize,
        #[serde(default)]
        unread_only: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    PollUnreadUpdates {
        #[serde(default)]
        reset_baseline: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    FetchMessagesByChat {
        chat_name: String,
        #[serde(default = "default_msg_limit")]
        limit: usize,
        #[serde(default)]
        offset: usize,
        #[serde(default = "default_true")]
        expand_forwarded: bool,
        #[serde(default = "default_true")]
        transcribe_voice: bool,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Search ──
    SearchChatMessages {
        query: String,
        #[serde(default)]
        chat_name: Option<String>,
        #[serde(default = "default_search_limit")]
        limit: usize,
        #[serde(default)]
        offset: usize,
        #[serde(default = "default_max_chats")]
        max_chats: usize,
        #[serde(default)]
        pid: Option<i32>,
    },
    SearchChatHistory {
        chat_name: String,
        #[serde(default = "default_all_category")]
        category: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        date_from: Option<String>,
        #[serde(default)]
        date_to: Option<String>,
        #[serde(default = "default_search_limit")]
        limit: usize,
        #[serde(default)]
        offset: usize,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Sending, Replying, Forwarding, Recall, Delete ──
    ReplyToMessagesByChat {
        chat_name: String,
        #[serde(default)]
        messages: Vec<String>,
        #[serde(default)]
        file_paths: Vec<String>,
        #[serde(default)]
        quote_message: Option<String>,
        #[serde(default)]
        quote_sender: Option<String>,
        #[serde(default = "default_one")]
        quote_occurrence: usize,
        #[serde(default)]
        mention_users: Vec<String>,
        #[serde(default)]
        mention_all: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    ForwardMessageByChat {
        to_chat_name: Vec<String>,
        #[serde(default)]
        from_chat_name: Option<String>,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        message_type: Option<String>,
        #[serde(default = "default_one")]
        occurrence: usize,
        #[serde(default)]
        leave_message: Option<String>,
        #[serde(default)]
        confirm_forward: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    RecallMessage {
        chat_name: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default = "default_one")]
        occurrence: usize,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    DeleteMessage {
        chat_name: String,
        query: String,
        #[serde(default = "default_one")]
        occurrence: usize,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Media & Links ──
    DownloadChatMedia {
        chat_name: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        media_type: Option<String>,
        #[serde(default = "default_one")]
        occurrence: usize,
        #[serde(default)]
        output_dir: Option<String>,
        #[serde(default)]
        forwarded_query: Option<String>,
        #[serde(default)]
        sub_index: Option<usize>,
        #[serde(default)]
        pid: Option<i32>,
    },
    ReadChatLink {
        chat_name: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default = "default_one")]
        occurrence: usize,
        #[serde(default)]
        forwarded_query: Option<String>,
        #[serde(default)]
        sub_index: Option<usize>,
        #[serde(default = "default_true")]
        include_content: bool,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Chat Session Management ──
    ManageChatSession {
        chat_name: String,
        /// pin | unpin | mute | unmute | mark_read | mark_unread | hide | delete
        action: String,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Chat / Contact / Group Info & Editing ──
    GetChatInfo {
        chat_name: String,
        #[serde(default)]
        pid: Option<i32>,
    },
    EditContactInfo {
        chat_name: String,
        #[serde(default)]
        remark: Option<String>,
        #[serde(default)]
        description: Option<String>,
        #[serde(default)]
        pid: Option<i32>,
    },
    EditGroupChatInfo {
        chat_name: String,
        #[serde(default)]
        group_remark: Option<String>,
        #[serde(default)]
        my_alias_in_group: Option<String>,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Group Management (NEW) ──
    CreateGroupChat {
        members: Vec<String>,
        #[serde(default)]
        group_name: Option<String>,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    ManageGroupChat {
        chat_name: String,
        /// invite_members | remove_members | rename_group | edit_notice | leave_group
        action: String,
        #[serde(default)]
        members: Vec<String>,
        #[serde(default)]
        new_name: Option<String>,
        #[serde(default)]
        notice: Option<String>,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Contacts & Friend Requests ──
    AddContactByWechatId {
        wechat_id: String,
        #[serde(default)]
        greeting: Option<String>,
        #[serde(default)]
        remark: Option<String>,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    ListContacts {
        #[serde(default)]
        query: Option<String>,
        #[serde(default = "default_contacts_limit")]
        limit: usize,
        #[serde(default)]
        pid: Option<i32>,
    },
    ListFriendRequests {
        #[serde(default = "default_recent_limit")]
        limit: usize,
        #[serde(default)]
        pid: Option<i32>,
    },
    HandleFriendRequest {
        name: String,
        /// accept | ignore
        action: String,
        #[serde(default)]
        remark: Option<String>,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    ManageContact {
        chat_name: String,
        /// star | unstar | block | unblock | delete
        action: String,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Moments ──
    ReadMoments {
        #[serde(default)]
        chat_name: Option<String>,
        #[serde(default = "default_timeline_scope")]
        scope: String,
        #[serde(default = "default_moments_limit")]
        limit: usize,
        #[serde(default)]
        offset: usize,
        #[serde(default = "default_true")]
        include_interactions: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    InteractMoment {
        /// like | unlike | comment | reply_comment
        action: String,
        #[serde(default)]
        chat_name: Option<String>,
        #[serde(default = "default_timeline_scope")]
        scope: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        author: Option<String>,
        #[serde(default)]
        comment_text: Option<String>,
        #[serde(default)]
        reply_to_author: Option<String>,
        #[serde(default)]
        reply_to_query: Option<String>,
        #[serde(default)]
        comment_index: Option<usize>,
        #[serde(default)]
        confirm: bool,
        #[serde(default)]
        pid: Option<i32>,
    },
    PublishMoment {
        #[serde(default)]
        content: Option<String>,
        #[serde(default)]
        media_paths: Vec<String>,
        #[serde(default)]
        publish: bool,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Favorites (NEW) ──
    FavoriteMessage {
        chat_name: String,
        query: String,
        #[serde(default = "default_one")]
        occurrence: usize,
        #[serde(default)]
        pid: Option<i32>,
    },
    ListFavorites {
        #[serde(default)]
        query: Option<String>,
        #[serde(default = "default_recent_limit")]
        limit: usize,
        #[serde(default)]
        pid: Option<i32>,
    },

    // ── Stickers & Voice Audio (NEW) ──
    SendSticker {
        chat_name: String,
        /// Optional path to a local GIF/PNG/WEBP sticker file to send directly via WeChat composer.
        #[serde(default)]
        file_path: Option<String>,
        /// Optional WeChat built-in emoji code (e.g. "[Smile]", "[Doge]", "[Heart]") or search term.
        #[serde(default)]
        emoji_code: Option<String>,
        /// Optional 1-based index inside WeChat's Custom/Favorite Stickers tab.
        #[serde(default)]
        favorite_index: Option<usize>,
        #[serde(default)]
        pid: Option<i32>,
    },
    TranscribeVoice {
        chat_name: String,
        /// Optional OCR query or duration like "5\"" to target a specific voice bubble.
        #[serde(default)]
        query: Option<String>,
        #[serde(default = "default_one")]
        occurrence: usize,
        #[serde(default)]
        pid: Option<i32>,
    },
}

impl WeChatCommand {
    pub fn tool_name(&self) -> &'static str {
        match self {
            Self::WechatStatus { .. } => "wechat_status",
            Self::ListWechatInstances {} => "list_wechat_instances",
            Self::GetLoginQr { .. } => "get_login_qr",
            Self::ListRecentChats { .. } => "list_recent_chats",
            Self::PollUnreadUpdates { .. } => "poll_unread_updates",
            Self::FetchMessagesByChat { .. } => "fetch_messages_by_chat",
            Self::SearchChatMessages { .. } => "search_chat_messages",
            Self::SearchChatHistory { .. } => "search_chat_history",
            Self::ReplyToMessagesByChat { .. } => "reply_to_messages_by_chat",
            Self::ForwardMessageByChat { .. } => "forward_message_by_chat",
            Self::RecallMessage { .. } => "recall_message",
            Self::DeleteMessage { .. } => "delete_message",
            Self::DownloadChatMedia { .. } => "download_chat_media",
            Self::ReadChatLink { .. } => "read_chat_link",
            Self::ManageChatSession { .. } => "manage_chat_session",
            Self::GetChatInfo { .. } => "get_chat_info",
            Self::EditContactInfo { .. } => "edit_contact_info",
            Self::EditGroupChatInfo { .. } => "edit_group_chat_info",
            Self::CreateGroupChat { .. } => "create_group_chat",
            Self::ManageGroupChat { .. } => "manage_group_chat",
            Self::AddContactByWechatId { .. } => "add_contact_by_wechat_id",
            Self::ListContacts { .. } => "list_contacts",
            Self::ListFriendRequests { .. } => "list_friend_requests",
            Self::HandleFriendRequest { .. } => "handle_friend_request",
            Self::ManageContact { .. } => "manage_contact",
            Self::ReadMoments { .. } => "read_moments",
            Self::InteractMoment { .. } => "interact_moment",
            Self::PublishMoment { .. } => "publish_moment",
            Self::FavoriteMessage { .. } => "favorite_message",
            Self::ListFavorites { .. } => "list_favorites",
            Self::SendSticker { .. } => "send_sticker",
            Self::TranscribeVoice { .. } => "transcribe_voice",
        }
    }

    /// Return whether this command is strictly read-only (safe for read-only scoped tokens).
    pub fn is_read_only(&self) -> bool {
        matches!(
            self,
            Self::WechatStatus { .. }
                | Self::ListWechatInstances {}
                | Self::GetLoginQr { .. }
                | Self::ListRecentChats { .. }
                | Self::PollUnreadUpdates { .. }
                | Self::FetchMessagesByChat { .. }
                | Self::SearchChatMessages { .. }
                | Self::SearchChatHistory { .. }
                | Self::DownloadChatMedia { .. }
                | Self::ReadChatLink { .. }
                | Self::GetChatInfo { .. }
                | Self::ListContacts { .. }
                | Self::ListFriendRequests { .. }
                | Self::ReadMoments { .. }
                | Self::ListFavorites { .. }
                | Self::TranscribeVoice { .. }
        )
    }

    /// Return the explicitly targeted WeChat PID, if any.
    pub fn pid(&self) -> Option<i32> {
        match self {
            Self::ListWechatInstances {} => None,
            Self::WechatStatus { pid }
            | Self::GetLoginQr { pid }
            | Self::ListRecentChats { pid, .. }
            | Self::PollUnreadUpdates { pid, .. }
            | Self::FetchMessagesByChat { pid, .. }
            | Self::SearchChatMessages { pid, .. }
            | Self::SearchChatHistory { pid, .. }
            | Self::ReplyToMessagesByChat { pid, .. }
            | Self::ForwardMessageByChat { pid, .. }
            | Self::RecallMessage { pid, .. }
            | Self::DeleteMessage { pid, .. }
            | Self::DownloadChatMedia { pid, .. }
            | Self::ReadChatLink { pid, .. }
            | Self::ManageChatSession { pid, .. }
            | Self::GetChatInfo { pid, .. }
            | Self::EditContactInfo { pid, .. }
            | Self::EditGroupChatInfo { pid, .. }
            | Self::CreateGroupChat { pid, .. }
            | Self::ManageGroupChat { pid, .. }
            | Self::AddContactByWechatId { pid, .. }
            | Self::ListContacts { pid, .. }
            | Self::ListFriendRequests { pid, .. }
            | Self::HandleFriendRequest { pid, .. }
            | Self::ManageContact { pid, .. }
            | Self::ReadMoments { pid, .. }
            | Self::InteractMoment { pid, .. }
            | Self::PublishMoment { pid, .. }
            | Self::FavoriteMessage { pid, .. }
            | Self::ListFavorites { pid, .. }
            | Self::SendSticker { pid, .. }
            | Self::TranscribeVoice { pid, .. } => *pid,
        }
    }

    /// Apply a default PID if the command did not explicitly specify one.
    pub fn set_default_pid(&mut self, default_pid: i32) {
        match self {
            Self::ListWechatInstances {} => {}
            Self::WechatStatus { pid }
            | Self::GetLoginQr { pid }
            | Self::ListRecentChats { pid, .. }
            | Self::PollUnreadUpdates { pid, .. }
            | Self::FetchMessagesByChat { pid, .. }
            | Self::SearchChatMessages { pid, .. }
            | Self::SearchChatHistory { pid, .. }
            | Self::ReplyToMessagesByChat { pid, .. }
            | Self::ForwardMessageByChat { pid, .. }
            | Self::RecallMessage { pid, .. }
            | Self::DeleteMessage { pid, .. }
            | Self::DownloadChatMedia { pid, .. }
            | Self::ReadChatLink { pid, .. }
            | Self::ManageChatSession { pid, .. }
            | Self::GetChatInfo { pid, .. }
            | Self::EditContactInfo { pid, .. }
            | Self::EditGroupChatInfo { pid, .. }
            | Self::CreateGroupChat { pid, .. }
            | Self::ManageGroupChat { pid, .. }
            | Self::AddContactByWechatId { pid, .. }
            | Self::ListContacts { pid, .. }
            | Self::ListFriendRequests { pid, .. }
            | Self::HandleFriendRequest { pid, .. }
            | Self::ManageContact { pid, .. }
            | Self::ReadMoments { pid, .. }
            | Self::InteractMoment { pid, .. }
            | Self::PublishMoment { pid, .. }
            | Self::FavoriteMessage { pid, .. }
            | Self::ListFavorites { pid, .. }
            | Self::SendSticker { pid, .. }
            | Self::TranscribeVoice { pid, .. } => {
                if pid.is_none() {
                    *pid = Some(default_pid);
                }
            }
        }
    }
}

fn default_recent_limit() -> usize {
    20
}
fn default_msg_limit() -> usize {
    20
}
fn default_search_limit() -> usize {
    20
}
fn default_max_chats() -> usize {
    5
}
fn default_contacts_limit() -> usize {
    50
}
fn default_moments_limit() -> usize {
    10
}
fn default_one() -> usize {
    1
}
fn default_true() -> bool {
    true
}
fn default_all_category() -> String {
    "all".to_string()
}
fn default_timeline_scope() -> String {
    "timeline".to_string()
}
