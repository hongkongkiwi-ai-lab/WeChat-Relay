import Foundation

// MARK: - Protocol Models (mirrors wechat-protocol Rust structs)

struct WeChatInstance: Codable, Identifiable, Hashable {
    var id: Int32 { pid }
    let pid: Int32
    let window_id: UInt32
    let title: String
    let is_frontmost: Bool
    let active_chat: String?
}

struct ChatSession: Codable, Identifiable, Hashable {
    var id: String { name }
    let name: String
    let unread: Bool
    let unread_count: UInt32?
    let muted: Bool
    let pinned: Bool
    let mentioned_me: Bool
    let has_draft: Bool
    let time: String?
    let preview: String?
    let is_active: Bool
}

struct ChatMessage: Codable, Identifiable, Hashable {
    var id: String { "\(sender)_\(sender_name ?? "")_\(time ?? "")_\(text.prefix(48))_\(voice_duration_sec ?? 0)_\(quoted_text?.prefix(16) ?? "")" }
    let sender: String // "SELF", "OTHER", "SYSTEM"
    let sender_name: String?
    let text: String
    let time: String?
    let msg_type: String?
    let is_voice: Bool
    let voice_transcribed: Bool?
    let voice_duration_sec: UInt32?
    let quoted_text: String?
    let forwarded_messages: [ChatMessage]?

    var isVoiceMessage: Bool {
        if is_voice || msg_type == "voice" { return true }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasSuffix("\"") && t.count <= 8 && t.dropLast().allSatisfy(\.isNumber)
    }

    var isImageMessage: Bool {
        let lower = text.lowercased()
        return msg_type == "image"
            || lower.contains("[image]")
            || lower.contains("[photo]")
            || text.contains("[图片]")
    }

    var isStickerMessage: Bool {
        let lower = text.lowercased()
        return msg_type == "sticker"
            || lower.contains("[sticker]")
            || text.contains("[动画表情]")
            || text.contains("[表情]")
    }

    var isFileMessage: Bool {
        let lower = text.lowercased()
        return msg_type == "file"
            || lower.contains("[file]")
            || text.contains("[文件]")
    }

    var isVideoMessage: Bool {
        let lower = text.lowercased()
        return msg_type == "video"
            || lower.contains("[video]")
            || text.contains("[视频]")
    }

    var isLinkMessage: Bool {
        let lower = text.lowercased()
        return msg_type == "link"
            || lower.contains("[link]")
            || text.contains("[链接]")
            || lower.contains("http://")
            || lower.contains("https://")
    }
}

struct CacheStats: Codable {
    let db_path: String
    let total_chats: Int
    let total_messages: Int
}

struct UnreadDelta: Codable, Hashable {
    let name: String
    let previous_unread: UInt32
    let current_unread: UInt32
    let mentioned_me: Bool
    let preview: String?
}

struct ContactEntry: Codable, Identifiable, Hashable {
    var id: String { "\(section)_\(name)" }
    let name: String
    let section: String
    let wechat_id: String?
    let is_starred: Bool
}

struct FriendRequest: Codable, Identifiable, Hashable {
    var id: String { name }
    let name: String
    let message: String?
    let status: String
}

struct MomentComment: Codable, Identifiable, Hashable {
    var id: String { "\(author)_\(text.prefix(24))" }
    let author: String
    let reply_to: String?
    let text: String
}

struct MomentItem: Codable, Identifiable, Hashable {
    var id: String { "\(author)_\(text.prefix(24))_\(time ?? "")" }
    let author: String
    let text: String
    let time: String?
    let media_count: UInt32
    let likes: [String]
    let comments: [MomentComment]
}

struct FavoriteItem: Codable, Identifiable, Hashable {
    var id: String { "\(title)_\(time ?? "")" }
    let title: String
    let source: String?
    let time: String?
    let item_type: String?
}

struct SearchHit: Codable, Identifiable, Hashable {
    var id: String { "\(chat_name)_\(time ?? "")_\(text.prefix(24))" }
    let chat_name: String
    let sender: String?
    let text: String
    let time: String?
    let category: String?
}

struct UploadResult: Codable {
    let ok: Bool
    let id: String?
    let filename: String?
    let path: String?
    let size: Int?
    let url: String?
    let error: String?
}

// MARK: - Optimistic Outgoing Message (Pending / Failed with Retry)

enum OutgoingDeliveryStatus: Equatable {
    case sending
    case failed(String)
}

struct PendingOutgoingMessage: Identifiable, Equatable {
    let id: String
    let chatName: String
    let text: String
    let mentionUsers: [String]
    let mentionAll: Bool
    let quoteText: String?
    var status: OutgoingDeliveryStatus
    let createdAt: Date
}

// MARK: - Built-in WeChat Sticker / Emoji Presets

struct WeChatEmojiPreset: Identifiable {
    let id = UUID()
    let glyph: String
    let code: String
    let label: String
}

let builtInWeChatEmojis: [WeChatEmojiPreset] = [
    .init(glyph: "😊", code: "[Smile]", label: "Smile"),
    .init(glyph: "😂", code: "[Joyful]", label: "Joyful"),
    .init(glyph: "🐶", code: "[Doge]", label: "Doge"),
    .init(glyph: "🤦", code: "[Facepalm]", label: "Facepalm"),
    .init(glyph: "👍", code: "[ThumbsUp]", label: "Thumbs Up"),
    .init(glyph: "👌", code: "[OK]", label: "OK"),
    .init(glyph: "❤️", code: "[Heart]", label: "Heart"),
    .init(glyph: "🌹", code: "[Rose]", label: "Rose"),
    .init(glyph: "🎉", code: "[Party]", label: "Party"),
    .init(glyph: "🔥", code: "[Fire]", label: "Fire"),
    .init(glyph: "😎", code: "[Cool]", label: "Cool"),
    .init(glyph: "🤔", code: "[Thinking]", label: "Thinking"),
    .init(glyph: "😭", code: "[Sob]", label: "Sob"),
    .init(glyph: "🙏", code: "[FoldedHands]", label: "Thanks"),
    .init(glyph: "☕️", code: "[Coffee]", label: "Coffee"),
    .init(glyph: "🍺", code: "[Beer]", label: "Beer"),
    .init(glyph: "🤯", code: "[Shocked]", label: "Shocked"),
    .init(glyph: "👋", code: "[Wave]", label: "Wave"),
]
