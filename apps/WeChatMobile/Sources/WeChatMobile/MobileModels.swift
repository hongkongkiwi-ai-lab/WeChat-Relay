import SwiftUI
#if canImport(UIKit)
import UIKit
public typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
public typealias PlatformImage = NSImage
#endif

// MARK: - WhatsApp / WeChat Authentic Mobile Theme

public enum MobileTheme {
    public static let green = Color(red: 0.03, green: 0.76, blue: 0.38)       // #07C160 / WhatsApp #25D366 blend
    public static let whatsappTeal = Color(red: 0.07, green: 0.55, blue: 0.49)
    public static let badgeRed = Color(red: 0.98, green: 0.32, blue: 0.32)
    public static let linkBlue = Color(red: 0.22, green: 0.48, blue: 0.84)

    public static let chatCanvas = Color(light: Color(red: 0.94, green: 0.93, blue: 0.90),
                                         dark: Color(red: 0.05, green: 0.08, blue: 0.10))
    public static let selfBubble = Color(light: Color(red: 0.85, green: 0.99, blue: 0.83),
                                         dark: Color(red: 0.00, green: 0.36, blue: 0.29))
    public static let otherBubble = Color(light: Color.white,
                                          dark: Color(red: 0.13, green: 0.17, blue: 0.20))
    public static let surface = Color(light: Color.white,
                                      dark: Color(red: 0.11, green: 0.12, blue: 0.14))
    public static let subtleSurface = Color(light: Color(red: 0.95, green: 0.95, blue: 0.96),
                                            dark: Color(red: 0.16, green: 0.18, blue: 0.21))
}

extension Color {
    init(light: Color, dark: Color) {
        #if canImport(UIKit)
        self.init(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(light)
        })
        #elseif canImport(AppKit)
        self.init(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(dark) : NSColor(light)
        })
        #else
        self = light
        #endif
    }
}

public extension Image {
    init(platformImage: PlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: platformImage)
        #elseif canImport(AppKit)
        self.init(nsImage: platformImage)
        #endif
    }
}

// MARK: - Multi-Account Remote Relay Configuration

public struct RelayAccount: Codable, Identifiable, Equatable, Hashable {
    public var id: UUID
    public var name: String
    public var serviceLabel: String // e.g. "WhatsApp Relay", "WeChat Relay", "Personal HK Mac"
    public var relayURL: String     // HTTPS/WSS URL (Cloudflare Tunnel / Tailscale / Direct TLS)
    public var token: String        // Bearer / X-Relay-Token
    public var tlsPinnedFingerprint: String // Optional SHA-256 leaf pin for self-signed TLS
    public var preferredPid: Int32?

    public init(
        id: UUID = UUID(),
        name: String,
        serviceLabel: String = "Remote Relay",
        relayURL: String,
        token: String = "",
        tlsPinnedFingerprint: String = "",
        preferredPid: Int32? = nil
    ) {
        self.id = id
        self.name = name
        self.serviceLabel = serviceLabel
        self.relayURL = relayURL
        self.token = token
        self.tlsPinnedFingerprint = tlsPinnedFingerprint
        self.preferredPid = preferredPid
    }
}

// MARK: - Shared Relay Protocol Models

public struct MobileWeChatInstance: Codable, Identifiable, Equatable {
    public var id: Int32 { pid }
    public let pid: Int32
    public let window_id: UInt32
    public let title: String
    public let is_frontmost: Bool
    public let active_chat: String?
}

public struct MobileChatSession: Codable, Identifiable, Equatable, Hashable {
    public var id: String { name }
    public let name: String
    public let unread: Bool
    public let unread_count: UInt32?
    public let muted: Bool
    public let pinned: Bool
    public let mentioned_me: Bool
    public let has_draft: Bool
    public let time: String?
    public let preview: String?
    public let is_active: Bool

    public var isGroupLike: Bool {
        name.contains("群") || name.contains("Group") || name.contains("Team") || name.contains("Family")
    }
}

public struct MobileChatMessage: Codable, Identifiable, Equatable {
    public var id: String {
        "\(sender)-\(sender_name ?? "")-\(time ?? "")-\(text)"
    }
    public let sender: String
    public let sender_name: String?
    public let text: String
    public let time: String?
    public let msg_type: String?
    public let is_voice: Bool?
    public let voice_duration_sec: UInt32?
    public let quoted_text: String?

    public var isSelf: Bool { sender == "SELF" }
    public var isSystem: Bool { sender == "SYSTEM" }
    public var isVoiceMessage: Bool {
        is_voice == true || msg_type == "voice" || text.hasPrefix("[Voice") || text.hasPrefix("[语音")
    }
    public var isImageMessage: Bool {
        msg_type == "image" || text.hasPrefix("[Image") || text.hasPrefix("[图片") || text.hasPrefix("[Photo")
    }
    public var isStickerMessage: Bool {
        msg_type == "sticker" || text.hasPrefix("[Sticker") || text.hasPrefix("[动画表情") || text.hasPrefix("[表情")
    }
    public var isVideoMessage: Bool {
        msg_type == "video" || text.hasPrefix("[Video") || text.hasPrefix("[视频")
    }
    public var isFileMessage: Bool {
        msg_type == "file" || text.hasPrefix("[File") || text.hasPrefix("[文件")
    }
    public var isMediaMessage: Bool {
        isImageMessage || isStickerMessage || isVideoMessage || isFileMessage
    }
}

public struct MobilePendingMessage: Identifiable, Equatable {
    public enum DeliveryState: Equatable {
        case sending
        case sent
        case failed(String)
    }
    public let id: String
    public let chatName: String
    public let text: String
    public let filePaths: [String]
    public let mentionUsers: [String]
    public let mentionAll: Bool
    public let quotedText: String?
    public let quoteSender: String?
    public let createdAt: Date
    public var state: DeliveryState

    public init(
        id: String,
        chatName: String,
        text: String,
        filePaths: [String] = [],
        mentionUsers: [String] = [],
        mentionAll: Bool = false,
        quotedText: String? = nil,
        quoteSender: String? = nil,
        createdAt: Date = Date(),
        state: DeliveryState = .sending
    ) {
        self.id = id
        self.chatName = chatName
        self.text = text
        self.filePaths = filePaths
        self.mentionUsers = mentionUsers
        self.mentionAll = mentionAll
        self.quotedText = quotedText
        self.quoteSender = quoteSender
        self.createdAt = createdAt
        self.state = state
    }
}

public struct MobileContactEntry: Codable, Identifiable, Equatable {
    public var id: String { "\(section)-\(name)" }
    public let name: String
    public let section: String
    public let wechat_id: String?
    public let is_starred: Bool
}

public struct MobileFriendRequest: Codable, Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let message: String?
    public let status: String
}

public struct MobileMomentComment: Codable, Identifiable, Equatable {
    public var id: String { "\(author)-\(reply_to ?? "")-\(text)" }
    public let author: String
    public let reply_to: String?
    public let text: String
}

public struct MobileMomentItem: Codable, Identifiable, Equatable {
    public var id: String { "\(author)-\(time ?? "")-\(text.prefix(24))" }
    public let author: String
    public let text: String
    public let time: String?
    public let media_count: Int
    public let likes: [String]
    public let comments: [MobileMomentComment]
}

public struct MobileSearchHit: Codable, Identifiable, Equatable {
    public var id: String { "\(chat_name)-\(time ?? "")-\(text.prefix(24))" }
    public let chat_name: String
    public let sender: String?
    public let text: String
    public let time: String?
    public let category: String?
}

public struct MobileCacheStats: Codable, Equatable {
    public let total_chats: Int
    public let total_messages: Int
    public let db_path: String
}

public struct MobileFavoriteItem: Codable, Identifiable, Equatable {
    public var id: String { "\(title)-\(source ?? "")-\(time ?? "")" }
    public let title: String
    public let source: String?
    public let time: String?
    public let item_type: String?
}

public struct MobileChatInfo: Codable, Equatable {
    public let chat_name: String
    public let is_group: Bool
    public let member_count: UInt32?
    public let group_notice: String?
    public let group_remark: String?
    public let my_alias: String?
    public let members: [String]
    public let wechat_id: String?
    public let nickname: String?
    public let remark: String?
    public let region: String?
    public let description: String?
    public let tags: [String]

    enum CodingKeys: String, CodingKey {
        case chat_name, is_group, member_count, group_notice, group_remark, my_alias
        case members, wechat_id, nickname, remark, region, description, tags
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chat_name = try c.decode(String.self, forKey: .chat_name)
        is_group = try c.decodeIfPresent(Bool.self, forKey: .is_group) ?? false
        member_count = try c.decodeIfPresent(UInt32.self, forKey: .member_count)
        group_notice = try c.decodeIfPresent(String.self, forKey: .group_notice)
        group_remark = try c.decodeIfPresent(String.self, forKey: .group_remark)
        my_alias = try c.decodeIfPresent(String.self, forKey: .my_alias)
        members = try c.decodeIfPresent([String].self, forKey: .members) ?? []
        wechat_id = try c.decodeIfPresent(String.self, forKey: .wechat_id)
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname)
        remark = try c.decodeIfPresent(String.self, forKey: .remark)
        region = try c.decodeIfPresent(String.self, forKey: .region)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
    }
}

public struct MobileUnreadDelta: Codable, Equatable {
    public let name: String
    public let previous_unread: UInt32
    public let current_unread: UInt32
    public let mentioned_me: Bool
    public let preview: String?
    public let time: String?
}

public struct MobileDiscoveredRelay: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
    public let useTLS: Bool

    public var urlString: String {
        let scheme = useTLS ? "https" : "http"
        return "\(scheme)://\(host):\(port)"
    }
}

public struct MobileOfflineCachePayload: Codable {
    public var chats: [MobileChatSession]
    public var messagesByChat: [String: [MobileChatMessage]]
    public var updatedAt: Date

    public init(
        chats: [MobileChatSession] = [],
        messagesByChat: [String: [MobileChatMessage]] = [:],
        updatedAt: Date = Date()
    ) {
        self.chats = chats
        self.messagesByChat = messagesByChat
        self.updatedAt = updatedAt
    }
}
